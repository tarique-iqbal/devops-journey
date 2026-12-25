#!/usr/bin/env bash
# Environments - declare every release of an environment in one file with helmfile (run as a
# container), keep dev and staging apart with layered values, preview with diff, apply only
# what changed, and compare it with a plain script of helm commands.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    uninstall the releases, delete both namespaces and .helm/ (Step 9)
#
# Needs the cluster from ../../kubernetes/cluster-setup, Docker (helmfile runs as a container)
# and internet access. Every command is printed before it runs. helmfile gets a kubeconfig with
# only the kind-lab-k8s context (and helmfile.yaml.gotmpl pins kubeContext too); every helm
# command passes --kube-context and every kubectl command --context. Helm's config, cache and
# data go to .helm/ in this directory, so your own Helm setup is not touched.
set -euo pipefail

# ---- Configuration (keep in sync with README.md, namespaces.yaml and helmfile.yaml.gotmpl) ----
CLUSTER_NAME="lab-k8s"
CONTEXT="kind-$CLUSTER_NAME"
DEV_NS="lab-helm-env-dev"
STAGING_NS="lab-helm-env-staging"
LAB_LABEL="lab=helm-environments"
RELEASES=(lab-frontend lab-backend lab-settings)      # in reverse order of their needs
HELMFILE_IMAGE="ghcr.io/helmfile/helmfile:v1.9.0"     # bundles Helm 4.3.3 and helm-diff

# Run from the lab directory so the helmfile and charts are found whatever the caller's
# directory is.
cd "$(dirname "${BASH_SOURCE[0]}")"

# The lab's own Helm home. Exported, so every helm call below uses it; deleted by cleanup.
# HELM_NAMESPACE and HELM_KUBECONTEXT are cleared so a value set in your shell can't win.
HELM_HOME_DIR="$PWD/.helm"
export HELM_CONFIG_HOME="$HELM_HOME_DIR/config"
export HELM_CACHE_HOME="$HELM_HOME_DIR/cache"
export HELM_DATA_HOME="$HELM_HOME_DIR/data"
unset HELM_NAMESPACE HELM_KUBECONTEXT
HF_KUBECONFIG="$HELM_HOME_DIR/kubeconfig"   # only the kind-lab-k8s context, for helmfile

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

# Run kubectl against the lab cluster only.
kc() { show kubectl --context "$CONTEXT" "$@"; }

# Run helm against the lab cluster only.
hc() { show helm --kube-context "$CONTEXT" "$@"; }

# Run helmfile in a container: the lab directory mounted read-only as the working directory,
# the host network (the kind API server listens on 127.0.0.1) and the one-context kubeconfig.
# Helm's cache and config inside the container are thrown away with it; helm-diff comes with
# the image.
hf() {
  echo "\$ helmfile $*   (docker run $HELMFILE_IMAGE)"
  docker run --rm --network host --user "$(id -u):$(id -g)" \
    -e HOME=/tmp -e HELM_CACHE_HOME=/tmp/cache -e HELM_CONFIG_HOME=/tmp/config \
    -v "$HF_KUBECONFIG:/kube/config:ro" -e KUBECONFIG=/kube/config \
    -v "$PWD:/work:ro" -w /work "$HELMFILE_IMAGE" helmfile "$@"
}

# Same as hf, quietly, for output filtered by the caller.
hf_quiet() {
  docker run --rm --network host --user "$(id -u):$(id -g)" \
    -e HOME=/tmp -e HELM_CACHE_HOME=/tmp/cache -e HELM_CONFIG_HOME=/tmp/config \
    -v "$HF_KUBECONFIG:/kube/config:ro" -e KUBECONFIG=/kube/config \
    -v "$PWD:/work:ro" -w /work "$HELMFILE_IMAGE" helmfile "$@"
}

# Print the revision of each lab release in a namespace: revisions <namespace>.
revisions() {
  echo "\$ helm --kube-context $CONTEXT -n $1 list"
  helm --kube-context "$CONTEXT" -n "$1" list
}

# Return success if the given command is on PATH.
have() { command -v "$1" >/dev/null 2>&1; }

# Return success if the kind cluster exists.
cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

# Return success if release $2 exists in namespace $1.
release_exists() { helm --kube-context "$CONTEXT" -n "$1" status "$2" >/dev/null 2>&1; }

# Stop if kube-proxy or CoreDNS isn't fully ready (the cluster's networking is broken; see
# Troubleshooting in README.md).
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
# Stops if helm, kind, kubectl or docker is missing, if the cluster from the Kubernetes
# cluster-setup lab does not exist, if kube-proxy or CoreDNS isn't ready, or if either
# namespace is left from an earlier run. Then starts .helm/ afresh, writes the one-context
# kubeconfig for the helmfile container (mode 600: it holds the cluster's admin key) and pulls
# the pinned helmfile image.
check_cluster() {
  local tool ns
  step "Step 1: Check the tools and the cluster"
  for tool in helm kind kubectl docker; do
    have "$tool" || { echo "$tool not found, install it first" >&2; exit 1; }
  done
  cluster_exists || { echo "cluster $CLUSTER_NAME not found, run ../../kubernetes/cluster-setup/run.sh first" >&2; exit 1; }
  kc get nodes
  check_system_pods
  for ns in "$DEV_NS" "$STAGING_NS"; do
    if kubectl --context "$CONTEXT" get namespace "$ns" >/dev/null 2>&1; then
      echo "Namespace $ns already exists (left from an earlier run). Run './run.sh cleanup' first." >&2
      exit 1
    fi
  done
  show rm -rf "$HELM_HOME_DIR"
  show mkdir -p "$HELM_CONFIG_HOME" "$HELM_CACHE_HOME" "$HELM_DATA_HOME"
  echo "\$ kubectl config view --minify --flatten --context $CONTEXT > $HF_KUBECONFIG"
  (umask 077 && kubectl config view --minify --flatten --context "$CONTEXT" >"$HF_KUBECONFIG")
  show docker pull -q "$HELMFILE_IMAGE"
  hf version
}

# Step 2: Read the helmfile.
# helmfile.yaml.gotmpl declares three releases (lab-settings from a local chart, lab-backend and
# lab-frontend from podinfo 7.0.0, pinned) and their order (needs). An environment (-e) picks a
# chain of state-values files, common.yaml then the environment's own, later files winning;
# the templates turn them into each release's namespace and chart values. 'list' shows what an
# environment contains, and 'template' renders it without a cluster: dev's frontend runs one
# replica with debug logs, staging's two with info logs, both pointed at their own backend.
read_helmfile() {
  step "Step 2: Read the helmfile"
  show cat helmfile.yaml.gotmpl
  show cat environments/common.yaml environments/dev.yaml environments/staging.yaml
  show cat values/podinfo.yaml.gotmpl values/settings.yaml.gotmpl
  hf -e dev list
  hf -e staging list
  echo "\$ helmfile -e dev -l name=lab-frontend template | grep -E 'replicas:|--level|--backend-url|UI_COLOR' -A1"
  hf_quiet -e dev -l name=lab-frontend template 2>/dev/null | grep -E 'replicas:|--level|--backend-url|UI_COLOR' -A1
  echo "\$ helmfile -e staging -l name=lab-frontend template | grep -E 'replicas:|--level|--backend-url|UI_COLOR' -A1"
  hf_quiet -e staging -l name=lab-frontend template 2>/dev/null | grep -E 'replicas:|--level|--backend-url|UI_COLOR' -A1
}

# Step 3: Preview dev, then apply it.
# 'helmfile diff' runs helm-diff for every release: here every object is new (only the summary
# lines are shown). 'apply' runs the same diff and installs or upgrades only the releases with
# changes, in the order of needs: lab-settings, then lab-backend, then lab-frontend, each
# waiting for the one before. The frontend's /api/echo forwards to the backend it was given.
apply_dev() {
  step "Step 3: Preview dev, then apply it"
  show cat namespaces.yaml
  kc apply -f namespaces.yaml
  echo "\$ helmfile -e dev diff | grep -E '^Comparing|has been added|has changed|has been removed'"
  hf_quiet -e dev diff 2>&1 | grep -E '^Comparing|has been added|has changed|has been removed' || true
  hf -e dev apply --skip-diff-on-install
  revisions "$DEV_NS"
  kc -n "$DEV_NS" get deployments
  kc -n "$DEV_NS" get configmap lab-settings
  kc -n "$DEV_NS" exec deploy/lab-frontend -- curl -s -d 'hello from dev' localhost:9898/api/echo
  echo
}

# Step 4: Apply again, then change one value.
# A second apply with nothing changed finds no differences and upgrades nothing: the
# revisions stay at 1. --state-values-set overrides a state value for one run: switching off
# dev's newCheckout only changes the lab-settings ConfigMap, so only lab-settings gets
# revision 2. The file still says on, so the next plain diff shows the change would be undone:
# the helmfile, not the last command, is the truth.
apply_changes() {
  step "Step 4: Apply again, then change one value"
  hf -e dev apply
  revisions "$DEV_NS"
  hf -e dev --state-values-set features.newCheckout=false diff --context 2
  hf -e dev --state-values-set features.newCheckout=false apply
  revisions "$DEV_NS"
  hf -e dev diff --context 2
}

# Step 5: Staging from the same file.
# The same releases with staging's values, in their own namespace: two replicas, info logs,
# another color, the feature switched off. The two environments differ only where their
# environments/*.yaml files differ.
apply_staging() {
  step "Step 5: Staging from the same file"
  hf -e staging apply --skip-diff-on-install
  revisions "$STAGING_NS"
  kc get deployments -n "$DEV_NS"
  kc get deployments -n "$STAGING_NS"
  echo "\$ kubectl get configmap lab-settings -o jsonpath='{.data}' in both namespaces"
  kubectl --context "$CONTEXT" -n "$DEV_NS" get configmap lab-settings -o jsonpath='dev:     {.data}{"\n"}'
  kubectl --context "$CONTEXT" -n "$STAGING_NS" get configmap lab-settings -o jsonpath='staging: {.data}{"\n"}'
}

# Step 6: Selectors, and sync versus apply.
# -l picks releases by their labels (tier here, or name, namespace, chart). 'sync' upgrades
# every selected release whether it changed or not (no diff), so staging's frontend gets
# revision 2 with nothing different; 'apply' would have done nothing. With a selector, needs
# are not pulled in unless --include-needs is given.
selectors_sync() {
  step "Step 6: Selectors, and sync versus apply"
  hf -e staging -l tier=frontend list
  hf -e staging -l tier=frontend sync
  revisions "$STAGING_NS"
  hc -n "$STAGING_NS" history lab-frontend
}

# Step 7: The same thing as a plain script.
# deploy-plain.sh runs the three 'helm upgrade --install' commands with the values written out
# per environment in a case statement. It reaches the same state (afterwards helmfile diff
# finds nothing to change), but every release gets a new revision whether it changed or not,
# there's no preview, the order is the order of the lines, and nothing removes a release.
plain_script() {
  step "Step 7: The same thing as a plain script"
  show cat deploy-plain.sh
  show ./deploy-plain.sh dev
  revisions "$DEV_NS"
  if hf -e dev diff --detailed-exitcode; then
    echo "(exit code 0: no differences between the helmfile and the cluster)"
  else
    echo "(exit code 2: the cluster differs from the helmfile, see above)"
  fi
}

# Step 8: Destroy staging.
# 'destroy' uninstalls every release of the environment in the reverse order of needs
# (frontend, backend, settings). The namespace stays (helmfile didn't create it); dev keeps
# running until cleanup.
destroy_staging() {
  step "Step 8: Destroy staging"
  hf -e staging destroy
  revisions "$STAGING_NS"
  kc get pods -n "$STAGING_NS"
  revisions "$DEV_NS"
}

# Step 9: Clean up (uninstalls the releases, deletes both namespaces and .helm/).
# Uninstalls each of the lab's releases by exact name in both namespaces if it is still there
# (with the host's helm, so cleanup works without the helmfile image), deletes the namespaces
# by their lab label and removes .helm/ with the kubeconfig copy. Safe to run when none of it
# exists.
cleanup() {
  local ns rel
  step "Step 9: Clean up (uninstalls the releases, deletes $DEV_NS, $STAGING_NS and .helm/)"
  if cluster_exists; then
    for ns in "$DEV_NS" "$STAGING_NS"; do
      for rel in "${RELEASES[@]}"; do
        if release_exists "$ns" "$rel"; then
          hc -n "$ns" uninstall "$rel" --wait
        fi
      done
    done
    kc delete namespaces -l "$LAB_LABEL" --wait=true
  else
    echo "Cluster $CLUSTER_NAME does not exist, nothing to delete in it"
  fi
  show rm -rf "$HELM_HOME_DIR"
}

# Parse flags, then either run cleanup or execute steps 1-8 in order.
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
  read_helmfile
  apply_dev
  apply_changes
  apply_staging
  selectors_sync
  plain_script
  destroy_staging

  echo
  echo "Done. dev is still running in $DEV_NS. Run './run.sh cleanup' to uninstall it and delete both namespaces and the lab's Helm home .helm/."
}

main "$@"
