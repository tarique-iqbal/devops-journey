#!/usr/bin/env bash
# Upgrades and rollbacks - change a release safely, read its history, and recover from failed upgrades.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    uninstall the release, delete the namespace and .helm/ (Step 11)
#
# Needs the cluster from ../../kubernetes/cluster-setup. Every command is printed before it
# runs; every helm command passes --kube-context and every kubectl command --context, so
# nothing can act on another cluster. Helm's config, cache and data go to .helm/ in this
# directory. Steps 6-8 wait for upgrades that fail on purpose: about four minutes in all.
set -euo pipefail

# ---- Configuration (keep in sync with README.md, namespace.yaml and the charts) ----
CLUSTER_NAME="lab-k8s"
CONTEXT="kind-$CLUSTER_NAME"
NAMESPACE="lab-helm-upgrades"
LAB_LABEL="lab=helm-upgrades-rollbacks"
RELEASE="lab-web"
CHART_V1="./chart-v1"                    # lab-web 0.1.0
CHART_V2="./chart-v2"                    # lab-web 0.2.0, adds the value theme.color
BAD_IMAGE="nginx:1.99-no-such-tag"       # a tag that doesn't exist, to make upgrades fail
FAIL_TIMEOUT="60s"                       # how long Helm waits before it calls an upgrade failed

# Run from the lab directory so the charts are found whatever the caller's directory is.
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

# Fetch the page through the Service from inside a pod, to see which version is served.
page() { kn exec "deploy/$RELEASE" -- wget -qO- "http://$RELEASE"; }

# Print the number of the newest revision with status 'deployed'.
last_deployed() {
  helm --kube-context "$CONTEXT" -n "$NAMESPACE" history "$RELEASE" -o json \
    | jq -r '[.[] | select(.status == "deployed")] | last | .revision'
}

# Return success if the given command is on PATH.
have() { command -v "$1" >/dev/null 2>&1; }

# Return success if the kind cluster exists.
cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

# Return success if the release exists in the lab's namespace (in any state).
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
# Stops if helm, kind, kubectl or jq is missing, if the cluster from the Kubernetes
# cluster-setup lab does not exist, if kube-proxy or CoreDNS isn't ready, or if the release
# lab-web is left over from an unfinished run: the steps refer to revision numbers, which only
# match on a fresh release (cleanup removes it).
check_cluster() {
  step "Step 1: Check the tools and the cluster"
  have helm || { echo "helm not found, install it first" >&2; exit 1; }
  have kind || { echo "kind not found, install it first" >&2; exit 1; }
  have kubectl || { echo "kubectl not found, install it first" >&2; exit 1; }
  have jq || { echo "jq not found, install it first (Step 8 reads the history with it)" >&2; exit 1; }
  cluster_exists || { echo "cluster $CLUSTER_NAME not found, run ../../kubernetes/cluster-setup/run.sh first" >&2; exit 1; }
  show helm version
  kc get nodes
  check_system_pods
  if release_exists; then
    echo "Release $RELEASE already exists in $NAMESPACE (left from an earlier run). Run './run.sh cleanup' first." >&2
    exit 1
  fi
  show mkdir -p "$HELM_CONFIG_HOME" "$HELM_CACHE_HOME" "$HELM_DATA_HOME"
}

# Step 2: Install with 'upgrade --install'.
# 'helm upgrade --install' installs the release if it doesn't exist and upgrades it if it
# does, so the same command works on the first and every later run: the form scripts and CI
# use. Revision 1 is the install. The page shows the chart version and the revision it was
# rendered for.
install_release() {
  step "Step 2: Install with 'upgrade --install'"
  show cat namespace.yaml
  kc apply -f namespace.yaml
  show cat "$CHART_V1/values.yaml"
  hn upgrade --install "$RELEASE" "$CHART_V1" --wait --timeout 2m
  hn history "$RELEASE"
  page
}

# Step 3: Upgrade, and see which values an upgrade keeps.
# Every upgrade renders the chart again and adds a revision. Revision 2 sets a message. For
# revision 3 only replicas is set: when an upgrade is given any -f or --set, Helm starts from
# the chart's defaults again, so the message from revision 2 is gone. Revision 4 passes no
# values at all, and then Helm reuses the last release's values. 'helm get values --revision'
# shows what each revision was given.
upgrade_values() {
  step "Step 3: Upgrade, and see which values an upgrade keeps"
  hn upgrade "$RELEASE" "$CHART_V1" --set message="Hello from revision 2" --wait --timeout 2m
  page
  hn upgrade "$RELEASE" "$CHART_V1" --set replicas=3 --wait --timeout 2m
  page
  hn get values "$RELEASE"
  hn upgrade "$RELEASE" "$CHART_V1" --wait --timeout 2m
  hn get values "$RELEASE"
  hn get values "$RELEASE" --revision 2
  hn history "$RELEASE"
}

# Step 4: Roll back to revision 2.
# A rollback doesn't rewind: it takes the chart and values stored in revision 2, applies them
# again and records the result as a new revision (5), whose description says 'Rollback to 2'.
# Revisions 3 and 4 stay in the history and can be rolled back to as well. The page now shows
# revision 2's message again (rendered for revision 2, since the stored manifest is reused).
rollback_release() {
  step "Step 4: Roll back to revision 2"
  hn rollback "$RELEASE" 2 --wait --timeout 2m
  hn history "$RELEASE"
  hn get values "$RELEASE"
  page
}

# Step 5: Upgrade to a new chart version that adds a value.
# Chart 0.2.0 adds theme.color and its template uses it. --reuse-values takes the last
# release's values and drops the new chart's defaults, so theme is missing and rendering fails
# with a nil pointer before anything is applied (no new revision). --reset-values would start
# from the new defaults but lose the message. --reset-then-reuse-values takes the new defaults,
# then the last release's values over them: theme comes from 0.2.0, the message is kept.
upgrade_chart() {
  step "Step 5: Upgrade to a new chart version that adds a value"
  show diff "$CHART_V1/values.yaml" "$CHART_V2/values.yaml" || true
  hn upgrade "$RELEASE" "$CHART_V2" --reuse-values --wait --timeout 2m || echo "(failed, as expected: theme is missing)"
  hn history "$RELEASE" --max 2
  hn upgrade "$RELEASE" "$CHART_V2" --reset-then-reuse-values --wait --timeout 2m
  hn get values "$RELEASE" --all
  page
  hn list
}

# Step 6: A failed upgrade, and a manual rollback.
# An upgrade to an image that doesn't exist is applied, then --wait watches the new pods; they
# never become ready, and after --timeout the revision is marked failed. The Deployment's
# rolling update kept the old pods (maxUnavailable rounds down to 0 for 2 replicas), so the
# page is still served. 'helm rollback' with no revision goes back to the previous one.
failed_upgrade() {
  step "Step 6: A failed upgrade, and a manual rollback"
  hn upgrade "$RELEASE" "$CHART_V2" --reuse-values --set image="$BAD_IMAGE" --wait --timeout "$FAIL_TIMEOUT" || echo "(failed, as expected)"
  hn status "$RELEASE"
  kn get pods -l app.kubernetes.io/instance="$RELEASE"
  page
  hn rollback "$RELEASE" --wait --timeout 2m
  hn history "$RELEASE" --max 3
  kn get pods -l app.kubernetes.io/instance="$RELEASE"
}

# Step 7: Roll back automatically with --rollback-on-failure.
# --rollback-on-failure (Helm 4's name for Helm 3's --atomic) turns on --wait and, if the
# upgrade fails, rolls back to the last good revision on its own: the history shows the failed
# revision followed by the rollback, and the release ends deployed. --cleanup-on-fail would
# also delete objects the failed upgrade created; a rollback removes them anyway.
auto_rollback() {
  step "Step 7: Roll back automatically with --rollback-on-failure"
  hn upgrade "$RELEASE" "$CHART_V2" --reuse-values --set image="$BAD_IMAGE" --rollback-on-failure --timeout "$FAIL_TIMEOUT" || echo "(failed and rolled back, as expected)"
  hn history "$RELEASE" --max 3
  hn status "$RELEASE"
}

# Step 8: Recover from an upgrade that was interrupted.
# Helm marks a revision pending-upgrade while it works and records the outcome at the end. If
# helm itself dies in between (here killed with SIGKILL 10 seconds in, like a closed laptop or
# a cancelled CI job), the revision stays pending and every later upgrade is refused with
# 'another operation (install/upgrade/rollback) is in progress'. Rolling back to the last
# deployed revision clears it.
interrupted_upgrade() {
  step "Step 8: Recover from an upgrade that was interrupted"
  echo "\$ helm --kube-context $CONTEXT -n $NAMESPACE upgrade $RELEASE $CHART_V2 --reuse-values --set image=$BAD_IMAGE --wait --timeout 5m &   (killed after 10 s)"
  helm --kube-context "$CONTEXT" -n "$NAMESPACE" upgrade "$RELEASE" "$CHART_V2" --reuse-values --set image="$BAD_IMAGE" --wait --timeout 5m &
  local pid=$!
  sleep 10
  show kill -KILL "$pid"
  wait "$pid" 2>/dev/null || true
  hn history "$RELEASE" --max 2
  hn upgrade "$RELEASE" "$CHART_V2" --reuse-values --wait --timeout 2m || echo "(refused, as expected: the release is pending)"
  local good
  good=$(last_deployed)
  echo "Last deployed revision: $good"
  hn rollback "$RELEASE" "$good" --wait --timeout 2m
  hn history "$RELEASE" --max 3
  kn get pods -l app.kubernetes.io/instance="$RELEASE"
}

# Step 9: Keep the history short.
# Every revision is a Secret holding the whole chart and manifest, so Helm prunes old ones:
# --history-max (default 10, 0 for no limit) keeps that many revisions per release and
# deletes older records on the next upgrade. With 3, only the three newest remain, and you
# can no longer roll back further than that.
history_max() {
  step "Step 9: Keep the history short"
  kn get secrets -l owner=helm,name="$RELEASE" -L version,status
  hn upgrade "$RELEASE" "$CHART_V2" --reuse-values --history-max 3 --wait --timeout 2m
  hn history "$RELEASE"
  kn get secrets -l owner=helm,name="$RELEASE" -L version,status
}

# Step 10: Uninstall the release.
# Deletes the Deployment, Service and ConfigMap and every remaining revision record. The
# namespace stays until cleanup.
uninstall_release() {
  step "Step 10: Uninstall the release"
  hn uninstall "$RELEASE" --wait
  hn list
}

# Step 11: Clean up (uninstalls the release, deletes the namespace and .helm/).
# Uninstalls lab-web by exact name if it is still there (in any state, a pending one too),
# deletes the namespace lab-helm-upgrades by its lab label, and removes .helm/. Safe to run
# when none of it exists.
cleanup() {
  step "Step 11: Clean up (uninstalls $RELEASE, deletes the namespace $NAMESPACE and .helm/)"
  if cluster_exists; then
    if release_exists; then
      hn uninstall "$RELEASE" --wait
    else
      echo "Release $RELEASE does not exist"
    fi
    kc delete namespaces -l "$LAB_LABEL" --wait=true
  else
    echo "Cluster $CLUSTER_NAME does not exist, nothing to delete in it"
  fi
  show rm -rf "$HELM_HOME_DIR"
}

# Parse flags, then either run cleanup or execute steps 1-10 in order.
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
  install_release
  upgrade_values
  rollback_release
  upgrade_chart
  failed_upgrade
  auto_rollback
  interrupted_upgrade
  history_max
  uninstall_release

  echo
  echo "Done. Run './run.sh cleanup' to delete the namespace $NAMESPACE and the lab's Helm home .helm/."
}

main "$@"
