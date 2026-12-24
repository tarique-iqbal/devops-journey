#!/usr/bin/env bash
# Hooks and tests - run work at fixed points of a release (pre-install, post-install, a
# pre-upgrade migration, pre-delete), check a release with 'helm test', and keep a PVC
# through uninstall.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    uninstall the release, delete the namespace and .helm/ (Step 12)
#
# Needs the cluster from ../../kubernetes/cluster-setup and internet access (Docker Hub for
# nginx and busybox). Every command is printed before it runs; every helm command passes
# --kube-context and every kubectl command --context. Helm's config, cache and data go to
# .helm/ in this directory, so your own Helm setup is not touched.
set -euo pipefail

# ---- Configuration (keep in sync with README.md, namespace.yaml and chart/) ----
CLUSTER_NAME="lab-k8s"
CONTEXT="kind-$CLUSTER_NAME"
NAMESPACE="lab-helm-hooks"
LAB_LABEL="lab=helm-hooks-tests"
RELEASE="lab-notes"
CHART="chart"

# Run from the lab directory so chart/ is found whatever the caller's directory is.
cd "$(dirname "${BASH_SOURCE[0]}")"

# The lab's own Helm home. Exported, so every helm call below uses it; deleted by cleanup.
# HELM_NAMESPACE and HELM_KUBECONTEXT are cleared so a value set in your shell can't win.
HELM_HOME_DIR="$PWD/.helm"
export HELM_CONFIG_HOME="$HELM_HOME_DIR/config"
export HELM_CACHE_HOME="$HELM_HOME_DIR/cache"
export HELM_DATA_HOME="$HELM_HOME_DIR/data"
unset HELM_NAMESPACE HELM_KUBECONTEXT

# Set to true by -y/--yes to skip the pause before each step.
AUTO_YES=false

# Print a step banner and, unless -y was given, wait for Enter before continuing.
step() {
  echo
  echo "=== $* ==="
  if [[ "$AUTO_YES" == false ]]; then
    read -r -p "Press Enter to run this step (Ctrl+C to abort)... "
  fi
}

# Print a command with a leading '$' and then run it, so the output can be matched to the command.
show() {
  echo "\$ $*"
  "$@"
}

# Run kubectl against the lab cluster only, and in the lab's namespace.
kc() { show kubectl --context "$CONTEXT" "$@"; }
kn() { kc -n "$NAMESPACE" "$@"; }

# Run helm against the lab cluster only, and in the lab's namespace.
hc() { show helm --kube-context "$CONTEXT" "$@"; }
hn() { hc -n "$NAMESPACE" "$@"; }

# Read a file nginx serves from the PVC: served <path>.
served() { kn exec "deploy/$RELEASE" -- wget -qO- "http://localhost/$1"; }

# Return success if the given command is on PATH.
have() { command -v "$1" >/dev/null 2>&1; }

# Return success if the kind cluster exists.
cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

# Return success if the release exists in the lab's namespace.
release_exists() { helm --kube-context "$CONTEXT" -n "$NAMESPACE" status "$RELEASE" >/dev/null 2>&1; }

# Stop if kube-proxy or CoreDNS isn't fully ready: without kube-proxy no Service IP works, and
# without CoreDNS no Service name resolves. The usual cause on this host is running out of
# inotify instances when another kind cluster runs too (see Troubleshooting in README.md).
check_system_pods() {
  local want ready
  want=$(kubectl --context "$CONTEXT" -n kube-system get daemonset kube-proxy -o jsonpath='{.status.desiredNumberScheduled}')
  ready=$(kubectl --context "$CONTEXT" -n kube-system get daemonset kube-proxy -o jsonpath='{.status.numberReady}')
  if [[ "$ready" != "$want" ]]; then
    echo "kube-proxy is ready on ${ready:-0} of $want nodes, so Services won't work." >&2
    echo "Check: kubectl --context $CONTEXT -n kube-system get pods; see Troubleshooting in README.md" >&2
    exit 1
  fi
  want=$(kubectl --context "$CONTEXT" -n kube-system get deployment coredns -o jsonpath='{.spec.replicas}')
  ready=$(kubectl --context "$CONTEXT" -n kube-system get deployment coredns -o jsonpath='{.status.readyReplicas}')
  if [[ "$ready" != "$want" ]]; then
    echo "CoreDNS has ${ready:-0} of $want pods ready, so Service names won't resolve." >&2
    echo "Check: kubectl --context $CONTEXT -n kube-system get pods; see Troubleshooting in README.md" >&2
    exit 1
  fi
  echo "kube-proxy and CoreDNS are ready"
}

# Step 1: Check the tools and the cluster.
# Stops if helm, kind or kubectl is missing, if the cluster from the Kubernetes cluster-setup
# lab does not exist, or if kube-proxy or CoreDNS isn't ready. Also stops if the namespace
# lab-helm-hooks is left over: the kept PVC and leftover hook objects from an earlier run
# would change what the steps show (cleanup deletes it). Then starts .helm/ afresh.
check_cluster() {
  step "Step 1: Check the tools and the cluster"
  have helm || { echo "helm not found, install it first" >&2; exit 1; }
  have kind || { echo "kind not found, install it first" >&2; exit 1; }
  have kubectl || { echo "kubectl not found, install it first" >&2; exit 1; }
  cluster_exists || { echo "cluster $CLUSTER_NAME not found, run ../../kubernetes/cluster-setup/run.sh first" >&2; exit 1; }
  show helm version
  kc get nodes
  check_system_pods
  if kubectl --context "$CONTEXT" get namespace "$NAMESPACE" >/dev/null 2>&1; then
    echo "Namespace $NAMESPACE already exists (left from an earlier run, with its kept PVC). Run './run.sh cleanup' first." >&2
    exit 1
  fi
  show rm -rf "$HELM_HOME_DIR"
  show mkdir -p "$HELM_CONFIG_HOME" "$HELM_CACHE_HOME" "$HELM_DATA_HOME"
}

# Step 2: Read the hooks in the chart.
# A hook is an ordinary manifest with the annotation helm.sh/hook naming the point it runs at.
# helm.sh/hook-weight orders hooks of the same point (lowest first: the scripts ConfigMap at
# -10 before the preflight Job at 0), and helm.sh/hook-delete-policy says when Helm deletes it
# (before-hook-creation, hook-succeeded, hook-failed). Tests are hooks too (helm.sh/hook: test).
# 'helm template' renders hooks with the rest, so the list shows every object and its hook.
read_hooks() {
  step "Step 2: Read the hooks in the chart"
  show cat "$CHART/values.yaml"
  echo "\$ helm template $RELEASE $CHART | grep -E '^kind:|^  name:|helm.sh/hook'"
  helm template "$RELEASE" "$CHART" --namespace "$NAMESPACE" | grep -E '^kind:|^  name:|helm.sh/hook'
  show cat "$CHART/templates/hook-migrate.yaml"
}

# Step 3: Install, and watch the hooks run in order.
# install runs: pre-install hooks by weight (the scripts ConfigMap, then the preflight Job,
# which Helm waits for and then deletes because of hook-succeeded), the release objects (PVC,
# Service, Deployment; with --wait until ready), then post-install hooks (the seed Job writes
# the first page to the PVC). Helm waits for each hook Job to complete. The Job events show
# the order; each hook that mounts the PVC also writes a line to hooks.log there.
install_release() {
  step "Step 3: Install, and watch the hooks run in order"
  show cat namespace.yaml
  kc apply -f namespace.yaml
  hn install "$RELEASE" "$CHART" --wait --timeout 3m
  kn get configmaps,jobs,pods,pvc
  kn get events --field-selector involvedObject.kind=Job --sort-by=.lastTimestamp
  kn logs "job/$RELEASE-seed"
  served index.html
  served hooks.log
}

# Step 4: See what Helm tracks and what it doesn't.
# The release record's manifest holds only the release objects; hooks are stored separately
# ('helm get hooks') and Helm doesn't manage their lifecycle after they ran: no upgrade, no
# diff, no deletion on uninstall unless a delete policy says so. That is why the scripts
# ConfigMap and the seed Job are still there, but the preflight Job isn't.
what_helm_tracks() {
  step "Step 4: See what Helm tracks and what it doesn't"
  echo "\$ helm --kube-context $CONTEXT -n $NAMESPACE get manifest $RELEASE | grep '^# Source'"
  helm --kube-context "$CONTEXT" -n "$NAMESPACE" get manifest "$RELEASE" | grep '^# Source'
  echo "\$ helm --kube-context $CONTEXT -n $NAMESPACE get hooks $RELEASE | grep -E '^# Source|helm.sh/hook:'"
  helm --kube-context "$CONTEXT" -n "$NAMESPACE" get hooks "$RELEASE" | grep -E '^# Source|helm.sh/hook:'
  hn status "$RELEASE"
}

# Step 5: Run the tests with 'helm test'.
# 'helm test' creates the test pods and waits for each to finish: exit 0 passes. --logs prints
# their output, --filter picks tests by name. The result is stored in the release (TEST SUITE
# in 'helm status') but never changes its status. Then the app is scaled to 0 behind Helm's
# back: the page test fails, the release still says deployed, and scaling back fixes it.
run_tests() {
  step "Step 5: Run the tests with 'helm test'"
  hn test "$RELEASE" --logs
  kn get pods -l app.kubernetes.io/component=test
  hn status "$RELEASE"
  kn scale "deployment/$RELEASE" --replicas=0
  kn wait --for=delete pod -l "app.kubernetes.io/name=lab-notes" --timeout=60s
  hn test "$RELEASE" --filter "name=$RELEASE-test-page" --logs --timeout 1m || echo "(failed, as expected: no pod behind the Service)"
  hn list
  kn scale "deployment/$RELEASE" --replicas=1
  kn rollout status "deployment/$RELEASE" --timeout=120s
  hn test "$RELEASE" --filter "name=$RELEASE-test-page"
}

# Step 6: Upgrade with a pre-upgrade migration.
# pre-upgrade hooks run after the new revision is rendered but before any of it is applied:
# the place for a schema migration. The scripts ConfigMap is replaced (before-hook-creation),
# then the migrate Job moves the data from schema 1 to 2 (the page gains a hooks.log link).
# The tests now expect schema 2 and pass.
upgrade_migrate() {
  step "Step 6: Upgrade with a pre-upgrade migration"
  hn upgrade "$RELEASE" "$CHART" --set schemaVersion=2 --wait --timeout 3m
  kn logs "job/$RELEASE-migrate"
  served index.html
  hn test "$RELEASE" --logs
}

# Step 7: A failing hook blocks the upgrade.
# Schema 3 has no migration, so the migrate Job exits 1 (backoffLimit 0: no retries). Helm
# stops the upgrade there: revision 3 is marked failed and none of it is applied, so the new
# title never reaches the page. The failed Job stays (no hook-failed policy) for its logs.
# The fix is a working upgrade: the next run replaces the Job (before-hook-creation).
failing_hook() {
  step "Step 7: A failing hook blocks the upgrade"
  hn upgrade "$RELEASE" "$CHART" --set schemaVersion=3 --set title="Never shipped" --wait --timeout 1m \
    || echo "(failed, as expected: the pre-upgrade hook failed)"
  hn history "$RELEASE"
  kn get jobs
  kn logs "job/$RELEASE-migrate"
  served schema-version
  hn upgrade "$RELEASE" "$CHART" --set schemaVersion=2 --wait --timeout 3m
  hn history "$RELEASE"
}

# Step 8: Wait for a Job in the release with --wait-for-jobs.
# Hook Jobs are always waited for. A Job that is a normal release object isn't: --wait counts it
# as ready once it runs. With warmup.enabled the chart adds a 20-second Job (named after the
# revision, because a Job's pod template can't change). The first upgrade returns while it is
# still running; the second, with --wait-for-jobs, returns only after the new Job completed.
wait_for_jobs() {
  local start
  step "Step 8: Wait for a Job in the release with --wait-for-jobs"
  start=$SECONDS
  hn upgrade "$RELEASE" "$CHART" --reuse-values --set warmup.enabled=true --wait --timeout 2m
  echo "upgrade took $((SECONDS - start)) s"
  kn get jobs -l app.kubernetes.io/component=warmup
  start=$SECONDS
  hn upgrade "$RELEASE" "$CHART" --reuse-values --wait --wait-for-jobs --timeout 2m
  echo "upgrade took $((SECONDS - start)) s"
  kn get jobs -l app.kubernetes.io/component=warmup
}

# Step 9: Uninstall, and keep the PVC.
# uninstall runs the pre-delete hook first (goodbye writes its line to hooks.log, then is
# deleted by hook-succeeded), then deletes the release objects except the PVC with
# helm.sh/resource-policy: keep, which it lists as kept. The hook objects it never tracked stay
# too, and the release Secrets are gone.
uninstall_keep() {
  step "Step 9: Uninstall, and keep the PVC"
  hn uninstall "$RELEASE" --wait --timeout 2m
  kn get pvc,configmaps,jobs,pods
  kn get secrets -l owner=helm
  kn get pvc "$RELEASE-data" -o jsonpath='{.metadata.annotations}'
  echo
}

# Step 10: Install again: the data is still there.
# A release of the same name in the same namespace adopts the kept PVC (its Helm labels and
# annotations still name lab-notes). The hooks that run again replace their leftovers
# (before-hook-creation); the seed finds a page and keeps it. The data is schema 2, so this
# install asks for schema 2; with the default 1 the schema test would fail, because post-install
# doesn't migrate. hooks.log holds the whole history, including the goodbye line.
reinstall_release() {
  step "Step 10: Install again: the data is still there"
  hn install "$RELEASE" "$CHART" --set schemaVersion=2 --wait --timeout 3m
  kn logs "job/$RELEASE-seed"
  served hooks.log
  hn test "$RELEASE"
}

# Step 11: Uninstall without hooks.
# --no-hooks skips the pre-delete hook (no goodbye line this time), the escape hatch when a
# broken hook blocks an uninstall. The PVC is kept again; cleanup deletes it with the namespace.
uninstall_no_hooks() {
  step "Step 11: Uninstall without hooks"
  hn uninstall "$RELEASE" --no-hooks --wait --timeout 2m
  kn get pvc,jobs
}

# Step 12: Clean up (uninstalls the release, deletes the namespace and .helm/).
# Uninstalls lab-notes by exact name with --no-hooks if it is still there (its hooks may be the
# thing that's broken), then deletes the namespace lab-helm-hooks by its lab label, which takes
# the kept PVC (and its volume), the leftover hook objects and the test pods with it, and
# removes .helm/. Safe to run when none of it exists.
cleanup() {
  step "Step 12: Clean up (uninstalls $RELEASE, deletes the namespace $NAMESPACE and .helm/)"
  if cluster_exists; then
    if release_exists; then
      hn uninstall "$RELEASE" --no-hooks --wait
    else
      echo "Release $RELEASE does not exist"
    fi
    kc delete namespaces -l "$LAB_LABEL" --wait=true
  else
    echo "Cluster $CLUSTER_NAME does not exist, nothing to delete in it"
  fi
  show rm -rf "$HELM_HOME_DIR"
}

# Parse flags, then either run cleanup or execute steps 1-11 in order.
main() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      -y|--yes) AUTO_YES=true ;;
      cleanup) ;;
      *) echo "Unknown argument: $arg" >&2; exit 1 ;;
    esac
  done

  if [[ " $* " == *" cleanup "* ]]; then
    cleanup
    exit 0
  fi

  check_cluster
  read_hooks
  install_release
  what_helm_tracks
  run_tests
  upgrade_migrate
  failing_hook
  wait_for_jobs
  uninstall_keep
  reinstall_release
  uninstall_no_hooks

  echo
  echo "Done. Run './run.sh cleanup' to delete the namespace $NAMESPACE (with the kept PVC) and the lab's Helm home .helm/."
}

main "$@"
