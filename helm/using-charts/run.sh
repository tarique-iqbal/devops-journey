#!/usr/bin/env bash
# Using charts - find, read and install public charts from a classic repository and an OCI registry.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    uninstall the lab's releases, delete the namespace and .helm/ (Step 10)
#
# Needs the cluster from ../../kubernetes/cluster-setup and internet access (GitHub Pages and
# ghcr.io). Every command is printed before it runs; every helm command passes --kube-context
# and every kubectl command --context, so nothing can act on another cluster. Helm's config,
# cache and data go to .helm/ in this directory, so the repository this lab adds never
# appears in your own 'helm repo list'.
set -euo pipefail

# ---- Configuration (keep in sync with README.md, namespace.yaml and values-green.yaml) ----
CLUSTER_NAME="lab-k8s"
CONTEXT="kind-$CLUSTER_NAME"
NAMESPACE="lab-helm-charts"
LAB_LABEL="lab=helm-using-charts"
REPO_NAME="lab-podinfo"                               # local name for the classic repository
REPO_URL="https://stefanprodan.github.io/podinfo"
OCI_CHART="oci://ghcr.io/stefanprodan/charts/podinfo"
CHART_VERSION="7.0.0"
RELEASE="lab-podinfo"                                 # installed from the OCI registry
RELEASE_GREEN="lab-podinfo-green"                     # installed from the classic repository
GENERATED_PREFIX="podinfo-"                           # --generate-name makes podinfo-<timestamp>

# Run from the lab directory so the files are found whatever the caller's directory is.
cd "$(dirname "${BASH_SOURCE[0]}")"

# The lab's own Helm home. Exported, so every helm call below uses it; deleted by cleanup.
# HELM_NAMESPACE and HELM_KUBECONTEXT are cleared so a value set in your shell can't win.
HELM_HOME_DIR="$PWD/.helm"
export HELM_CONFIG_HOME="$HELM_HOME_DIR/config"
export HELM_CACHE_HOME="$HELM_HOME_DIR/cache"
export HELM_DATA_HOME="$HELM_HOME_DIR/data"
unset HELM_NAMESPACE HELM_KUBECONTEXT
PULL_DIR="$HELM_HOME_DIR/charts"                       # where Step 3 unpacks the chart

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

# Return success if the given command is on PATH.
have() { command -v "$1" >/dev/null 2>&1; }

# Return success if the kind cluster exists.
cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

# Helm 4 has no 'helm list --all': these flags together list releases in every state.
ALL_STATES=(--deployed --failed --pending --superseded --uninstalled --uninstalling)

# Print the names of all releases in the lab's namespace, in any state, one per line.
lab_releases() {
  helm --kube-context "$CONTEXT" -n "$NAMESPACE" list "${ALL_STATES[@]}" -q 2>/dev/null | sort -u || true
}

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
# cluster-setup lab does not exist, if kube-proxy or CoreDNS isn't ready, or if releases from
# an unfinished run are still in the lab's namespace (cleanup removes them).
check_cluster() {
  step "Step 1: Check the tools and the cluster"
  have helm || { echo "helm not found, install it first" >&2; exit 1; }
  have kind || { echo "kind not found, install it first" >&2; exit 1; }
  have kubectl || { echo "kubectl not found, install it first" >&2; exit 1; }
  have jq || { echo "jq not found, install it first (Step 7 filters JSON with it)" >&2; exit 1; }
  cluster_exists || { echo "cluster $CLUSTER_NAME not found, run ../../kubernetes/cluster-setup/run.sh first" >&2; exit 1; }
  show helm version
  kc get nodes
  check_system_pods
  if [[ -n "$(lab_releases)" ]]; then
    echo "Releases from an earlier run are still in $NAMESPACE: $(lab_releases | tr '\n' ' ')" >&2
    echo "Run './run.sh cleanup' first." >&2
    exit 1
  fi
  show mkdir -p "$HELM_CONFIG_HOME" "$HELM_CACHE_HOME" "$HELM_DATA_HOME"
}

# Step 2: Find a chart in a repository and on Artifact Hub.
# Charts are published two ways. A classic repository is a web server with an index.yaml that
# lists every chart and version: 'helm repo add' saves its URL under a local name in
# repositories.yaml and downloads the index into the cache, and 'helm search repo' searches
# those cached indexes (so 'helm repo update' is needed to see new versions). An OCI registry
# (Step 4) needs no 'repo add'. 'helm search hub' asks Artifact Hub, the public catalogue of
# charts; it only finds, it installs nothing.
find_chart() {
  step "Step 2: Find a chart in a repository and on Artifact Hub"
  show helm repo add "$REPO_NAME" "$REPO_URL"
  show helm repo list
  show cat "$HELM_CONFIG_HOME/repositories.yaml"
  show ls "$HELM_CACHE_HOME/repository"
  show helm search repo "$REPO_NAME"
  show helm search repo "$REPO_NAME/podinfo" --versions --max-col-width 40
  show helm search hub podinfo --max-col-width 60 || echo "(Artifact Hub didn't answer; the lab doesn't need it)"
}

# Step 3: Read the chart before installing it.
# 'helm show' prints a chart's parts without installing: chart (Chart.yaml), values (the
# defaults, which are the chart's real interface), readme, or all. It works on a repository
# chart, an OCI reference or a directory, and --jsonpath picks one part of the values.
# 'helm pull --untar' downloads the chart and unpacks it, to read every template: podinfo has
# a values.schema.json, hooks and test pods (Helm labs 3 and 8) and many optional objects
# that only render when a value turns them on.
read_chart() {
  step "Step 3: Read the chart before installing it"
  show helm show chart "$REPO_NAME/podinfo" --version "$CHART_VERSION"
  show helm show values "$REPO_NAME/podinfo" --version "$CHART_VERSION" --jsonpath '{.ui}'
  echo
  show helm show values "$REPO_NAME/podinfo" --version "$CHART_VERSION" --jsonpath '{.image}'
  echo
  echo "\$ helm show readme $REPO_NAME/podinfo --version $CHART_VERSION | head -30"
  helm show readme "$REPO_NAME/podinfo" --version "$CHART_VERSION" | head -30 || true
  show helm pull "$REPO_NAME/podinfo" --version "$CHART_VERSION" --untar --untardir "$PULL_DIR"
  show find "$PULL_DIR/podinfo" -maxdepth 2
  echo "\$ grep -rl helm.sh/hook $PULL_DIR/podinfo/templates"
  grep -rl helm.sh/hook "$PULL_DIR/podinfo/templates" || true
}

# Step 4: Install from an OCI registry, pinned to a version.
# An OCI chart is addressed like a container image, oci://<registry>/<path>/<name>, and
# --version picks the tag; Helm prints the digest it pulled. Without --version, Helm installs
# the newest version, which can change between two runs, so the labs always pin it. The
# namespace comes from namespace.yaml so it carries the lab label. The chart names its objects
# after the release (lab-podinfo), and its notes say how to reach the app.
install_oci() {
  step "Step 4: Install from an OCI registry, pinned to a version"
  show cat namespace.yaml
  kc apply -f namespace.yaml
  hn install "$RELEASE" "$OCI_CHART" --version "$CHART_VERSION" --wait --timeout 3m
  hn list
  kn get deployment,service,pods -l app.kubernetes.io/name="$RELEASE"
}

# Step 5: Call the app.
# podinfo is a small web API that reports where it runs: GET / returns the pod name, the
# version, and the color and message set by the chart's ui values. The request goes to the
# Service on port 9898 from inside the podinfo pod (its image has curl). The defaults give a
# blue color and an empty message.
call_app() {
  step "Step 5: Call the app"
  kn exec "deploy/$RELEASE" -- curl -s "http://$RELEASE:9898/"
  echo
  kn exec "deploy/$RELEASE" -- curl -s "http://$RELEASE:9898/version"
  echo
}

# Step 6: Install the same chart again from the classic repository, with a values file.
# The same chart installed under another name is a separate release with its own objects:
# this one comes from the repository added in Step 2 (<repo name>/<chart>), at the same
# version, and -f values-green.yaml overrides only what it sets (two replicas, a green color,
# a message, small resource requests). Both releases now run side by side in one namespace.
install_repo() {
  step "Step 6: Install the same chart again from the classic repository, with a values file"
  show cat values-green.yaml
  hn install "$RELEASE_GREEN" "$REPO_NAME/podinfo" --version "$CHART_VERSION" -f values-green.yaml --wait --timeout 3m
  hn list
  kn get deployments
  kn exec "deploy/$RELEASE_GREEN" -- curl -s "http://$RELEASE_GREEN:9898/"
  echo
}

# Step 7: Get back everything Helm knows about a release.
# 'helm get' reads the release record: 'values' shows only what you supplied (null for
# lab-podinfo), '--all' merges in the chart's defaults, 'manifest' is the exact YAML that was
# applied, 'notes' the rendered NOTES.txt, 'hooks' the objects Helm runs at set points (here
# podinfo's test pods, which install doesn't create; 'helm test' would), 'metadata' the chart,
# version and status. 'helm status' adds the notes to the last deployment's state, and
# 'helm list -o json' is the form to use in scripts.
get_release() {
  step "Step 7: Get back everything Helm knows about a release"
  hn get values "$RELEASE"
  hn get values "$RELEASE_GREEN"
  echo "\$ helm --kube-context $CONTEXT -n $NAMESPACE get values $RELEASE_GREEN --all -o json | jq '{replicaCount, ui, image}'"
  helm --kube-context "$CONTEXT" -n "$NAMESPACE" get values "$RELEASE_GREEN" --all -o json | jq '{replicaCount, ui, image}'
  echo "\$ helm --kube-context $CONTEXT -n $NAMESPACE get manifest $RELEASE_GREEN | grep -E '^(kind|  name):'"
  helm --kube-context "$CONTEXT" -n "$NAMESPACE" get manifest "$RELEASE_GREEN" | grep -E '^(kind|  name):'
  hn get notes "$RELEASE_GREEN"
  echo "\$ helm --kube-context $CONTEXT -n $NAMESPACE get hooks $RELEASE_GREEN | grep -E '^(kind|  name:|    .helm.sh/hook.:)'"
  helm --kube-context "$CONTEXT" -n "$NAMESPACE" get hooks "$RELEASE_GREEN" | grep -E '^(kind|  name:|    .helm.sh/hook.:)' || true
  hn get metadata "$RELEASE_GREEN"
  hn status "$RELEASE_GREEN"
  echo "\$ helm --kube-context $CONTEXT -n $NAMESPACE list -o json | jq -r '.[] | [.name, .chart, .app_version, .status] | @tsv'"
  helm --kube-context "$CONTEXT" -n "$NAMESPACE" list -o json | jq -r '.[] | [.name, .chart, .app_version, .status] | @tsv'
}

# Step 8: Let Helm generate a release name.
# --generate-name makes a name from the chart name and a timestamp (podinfo-<seconds>), handy
# for throwaway installs but hard to find later: 'helm list --filter' takes a regular
# expression and -q prints only names, which is how the script finds and removes it. Real
# releases get a fixed, meaningful name so upgrades and scripts can refer to them.
generated_name() {
  step "Step 8: Let Helm generate a release name"
  hn install "$OCI_CHART" --version "$CHART_VERSION" --generate-name --set replicaCount=1 --wait --timeout 3m
  hn list
  hn list --filter "^$GENERATED_PREFIX" -q
  local name
  for name in $(helm --kube-context "$CONTEXT" -n "$NAMESPACE" list --filter "^$GENERATED_PREFIX" -q); do
    hn uninstall "$name" --wait
  done
  hn list
}

# Step 9: Uninstall the releases.
# 'helm uninstall' takes several names and deletes every object in each release's manifest,
# then its records (no --keep-history this time, see Helm lab 1). The namespace was not
# created by a release, so it stays until cleanup. The repository and the pulled chart stay in
# .helm/: they are local files, not cluster state.
uninstall_releases() {
  step "Step 9: Uninstall the releases"
  hn uninstall "$RELEASE" "$RELEASE_GREEN" --wait
  hn list "${ALL_STATES[@]}"
  kn get all
  kn get secrets -l owner=helm
  show helm repo list
}

# Step 10: Clean up (uninstalls the lab's releases, deletes the namespace and .helm/).
# Uninstalls every release left in lab-helm-charts (a namespace only this lab uses, so they
# are all the lab's: lab-podinfo, lab-podinfo-green, podinfo-<timestamp>), deletes the
# namespace by its lab label and removes .helm/ with the repository entry, the cache and the
# pulled chart. Releases in other namespaces are never touched. Safe to run when none of it
# exists.
cleanup() {
  step "Step 10: Clean up (uninstalls the releases in $NAMESPACE, deletes the namespace and .helm/)"
  if cluster_exists; then
    local name
    for name in $(lab_releases); do
      hn uninstall "$name" --wait
    done
    kc delete namespaces -l "$LAB_LABEL" --wait=true
  else
    echo "Cluster $CLUSTER_NAME does not exist, nothing to delete in it"
  fi
  show rm -rf "$HELM_HOME_DIR"
}

# Parse flags, then either run cleanup or execute steps 1-9 in order.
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
  find_chart
  read_chart
  install_oci
  call_app
  install_repo
  get_release
  generated_name
  uninstall_releases

  echo
  echo "Done. Run './run.sh cleanup' to delete the namespace $NAMESPACE and the lab's Helm home .helm/."
}

main "$@"
