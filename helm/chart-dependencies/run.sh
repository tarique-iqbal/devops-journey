#!/usr/bin/env bash
# Chart dependencies - build an umbrella chart from local and remote subcharts and a library chart.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    uninstall the release, delete the namespace and .helm/ (Step 11)
#
# Needs the cluster from ../../kubernetes/cluster-setup and internet access (ghcr.io). Every
# command is printed before it runs; every helm command that talks to the cluster passes
# --kube-context and every kubectl command --context. Helm's config, cache and data go to
# .helm/ in this directory, and the charts are copied to .helm/work/ first, because
# 'helm dependency update' writes charts/ and Chart.lock into the chart it updates.
set -euo pipefail

# ---- Configuration (keep in sync with README.md, namespace.yaml and the charts) ----
CLUSTER_NAME="lab-k8s"
CONTEXT="kind-$CLUSTER_NAME"
NAMESPACE="lab-helm-deps"
LAB_LABEL="lab=helm-chart-dependencies"
RELEASE="lab-shop"

# Run from the lab directory so the charts are found whatever the caller's directory is.
cd "$(dirname "${BASH_SOURCE[0]}")"

# The lab's own Helm home. Exported, so every helm call below uses it; deleted by cleanup.
# HELM_NAMESPACE and HELM_KUBECONTEXT are cleared so a value set in your shell can't win.
HELM_HOME_DIR="$PWD/.helm"
export HELM_CONFIG_HOME="$HELM_HOME_DIR/config"
export HELM_CACHE_HOME="$HELM_HOME_DIR/cache"
export HELM_DATA_HOME="$HELM_HOME_DIR/data"
unset HELM_NAMESPACE HELM_KUBECONTEXT
WORK="$HELM_HOME_DIR/work"      # copies of lab-common/, web/ and lab-shop/
UMBRELLA="$WORK/lab-shop"
WEB="$WORK/web"
LIBRARY="$WORK/lab-common"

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

# Render the umbrella chart offline: render [helm template flags...].
render() { show helm template "$RELEASE" "$UMBRELLA" --namespace "$NAMESPACE" "$@"; }

# Render the umbrella chart and list only the Deployments and Services it would create.
objects() {
  echo "\$ helm template $RELEASE $UMBRELLA $* | grep -A3 -E '^kind: (Deployment|Service)$' | grep -E '^(kind|  name):'"
  helm template "$RELEASE" "$UMBRELLA" --namespace "$NAMESPACE" "$@" \
    | grep -A3 -E '^kind: (Deployment|Service)$' | grep -E '^(kind|  name):'
}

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
# lab does not exist, if kube-proxy or CoreDNS isn't ready, or if the release lab-shop is left
# over from an unfinished run (cleanup removes it). Then starts .helm/ afresh and copies the
# three chart directories into .helm/work/, where every later step works.
check_cluster() {
  step "Step 1: Check the tools and the cluster"
  have helm || { echo "helm not found, install it first" >&2; exit 1; }
  have kind || { echo "kind not found, install it first" >&2; exit 1; }
  have kubectl || { echo "kubectl not found, install it first" >&2; exit 1; }
  cluster_exists || { echo "cluster $CLUSTER_NAME not found, run ../../kubernetes/cluster-setup/run.sh first" >&2; exit 1; }
  show helm version
  kc get nodes
  check_system_pods
  if release_exists; then
    echo "Release $RELEASE already exists in $NAMESPACE (left from an earlier run). Run './run.sh cleanup' first." >&2
    exit 1
  fi
  show rm -rf "$HELM_HOME_DIR"
  show mkdir -p "$HELM_CONFIG_HOME" "$HELM_CACHE_HOME" "$HELM_DATA_HOME" "$WORK"
  show cp -r lab-common web lab-shop "$WORK/"
}

# Step 2: Read the three charts.
# lab-common is a library chart (type: library): only named templates, nothing to install.
# web is a normal chart that lists lab-common as a dependency with a file:// path. lab-shop is
# the umbrella: its dependencies are the library, web (with import-values), and podinfo from
# an OCI registry twice, under the aliases backend (switched by a condition) and canary
# (switched by a tag). Versions can be ranges (0.1.x, ~7.0.0); the exact versions get pinned
# in Chart.lock.
read_charts() {
  step "Step 2: Read the three charts"
  show cat "$LIBRARY/Chart.yaml" "$LIBRARY/templates/_helpers.tpl"
  show cat "$WEB/Chart.yaml"
  show cat "$UMBRELLA/Chart.yaml" "$UMBRELLA/values.yaml"
}

# Step 3: Try to render without the dependencies.
# Listing a dependency in Chart.yaml is not enough: Helm renders only what is in the chart's
# charts/ directory, so the render stops and says which dependencies are missing. 'helm
# dependency list' shows each one with its status.
missing_dependencies() {
  step "Step 3: Try to render without the dependencies"
  render || echo "(failed, as expected: charts/ is empty)"
  show helm dependency list "$UMBRELLA"
}

# Step 4: Fetch the dependencies with 'helm dependency update'.
# 'helm dependency update' resolves every version range, downloads remote charts (podinfo from
# ghcr.io), packages file:// charts as they are on disk, and writes them to charts/ plus the
# exact versions and a digest to Chart.lock. A file:// chart is packaged with its own charts/
# only if that was built first, so web is updated before the umbrella: web's package then
# carries its own copy of lab-common. Both aliases share one podinfo package.
update_dependencies() {
  step "Step 4: Fetch the dependencies with 'helm dependency update'"
  show helm dependency update "$WEB"
  show helm dependency update "$UMBRELLA"
  show ls "$UMBRELLA/charts"
  show cat "$UMBRELLA/Chart.lock"
  show tar tzf "$UMBRELLA/charts/web-0.1.0.tgz"
  show helm dependency list "$UMBRELLA"
}

# Step 5: Rebuild from Chart.lock with 'helm dependency build'.
# 'helm dependency build' fetches exactly the versions in Chart.lock, without resolving ranges
# again: the command for CI, where charts/ isn't committed but Chart.lock is. When Chart.yaml
# no longer matches the lock (here podinfo's range changed to ~7.1.0), build refuses and asks
# for an update. The range is then changed back and build succeeds.
build_dependencies() {
  step "Step 5: Rebuild from Chart.lock with 'helm dependency build'"
  show rm -rf "$UMBRELLA/charts"
  show helm dependency build "$UMBRELLA"
  show ls "$UMBRELLA/charts"
  show sed -i 's/version: ~7.0.0/version: ~7.1.0/' "$UMBRELLA/Chart.yaml"
  show helm dependency build "$UMBRELLA" || echo "(refused, as expected: Chart.lock is out of sync)"
  show sed -i 's/version: ~7.1.0/version: ~7.0.0/' "$UMBRELLA/Chart.yaml"
  show helm dependency build "$UMBRELLA"
}

# Step 6: Pass values to subcharts.
# A subchart sees only the parent's values under its own name (or alias): web: in lab-shop's
# values becomes web's .Values, backend: becomes the backend podinfo's. global: is copied into
# every chart, so global.shopName reaches web and the umbrella alike. import-values goes the
# other way: web's service values appear in the umbrella as webService, which its summary
# reads. Subchart objects are named from their (alias) chart name: lab-shop-web,
# lab-shop-backend.
subchart_values() {
  step "Step 6: Pass values to subcharts"
  render --show-only charts/web/templates/configmap.yaml
  render --show-only charts/web/templates/configmap.yaml --set web.title="Opening soon" --set global.shopName="Night Market"
  render --show-only templates/summary.yaml --set global.shopName="Night Market"
  echo "\$ helm template $RELEASE $UMBRELLA --show-only charts/backend/templates/deployment.yaml | grep -A1 PODINFO_UI"
  helm template "$RELEASE" "$UMBRELLA" --namespace "$NAMESPACE" --show-only charts/backend/templates/deployment.yaml | grep -A1 PODINFO_UI
}

# Step 7: Switch subcharts on and off.
# A condition names a value (backend.enabled) that decides whether a dependency renders; tags
# name a group (canary) that tags.<name> turns on or off for every dependency listing it, and a
# condition wins over tags when both are set. By default web and backend render and canary
# doesn't; then backend is turned off and the canary on.
switch_subcharts() {
  step "Step 7: Switch subcharts on and off"
  objects
  objects --set backend.enabled=false --set tags.canary=true
  render --show-only templates/summary.yaml --set tags.canary=true
}

# Step 8: A library chart can't be installed.
# A library chart has no objects of its own: rendering or installing it alone is refused. Its
# named templates become available to every chart that depends on it. Named templates are
# global across a whole chart tree, which is why each one is prefixed with its chart's name
# (lab-common.labels) and why a missing dependency of a subchart can go unnoticed when a
# sibling already brings the same library.
library_chart() {
  step "Step 8: A library chart can't be installed"
  show helm template lab-common "$LIBRARY" || echo "(refused, as expected)"
  hn install lab-common "$LIBRARY" --dry-run=client || echo "(refused, as expected)"
}

# Step 9: Install the umbrella chart as one release.
# One install creates every enabled subchart's objects under a single release: one name, one
# history, one record. 'helm get manifest' shows which chart each object came from (the
# '# Source' comments). The web pod reaches the backend Service by name.
install_release() {
  step "Step 9: Install the umbrella chart as one release"
  show cat namespace.yaml
  kc apply -f namespace.yaml
  hn install "$RELEASE" "$UMBRELLA" --wait --timeout 3m
  hn list
  kn get deployments,services
  echo "\$ helm --kube-context $CONTEXT -n $NAMESPACE get manifest $RELEASE | grep '^# Source'"
  helm --kube-context "$CONTEXT" -n "$NAMESPACE" get manifest "$RELEASE" | grep '^# Source'
  kn exec "deploy/$RELEASE-web" -- wget -qO- "http://$RELEASE-web"
  kn exec "deploy/$RELEASE-web" -- wget -qO- "http://$RELEASE-backend:9898/"
  echo
}

# Step 10: Uninstall the release.
# Removes the objects of every subchart at once, and the release records. The namespace stays
# until cleanup.
uninstall_release() {
  step "Step 10: Uninstall the release"
  hn uninstall "$RELEASE" --wait
  hn list
}

# Step 11: Clean up (uninstalls the release, deletes the namespace and .helm/).
# Uninstalls lab-shop by exact name if it is still there, deletes the namespace lab-helm-deps
# by its lab label, and removes .helm/ with the working copies, charts/ and Chart.lock. Safe
# to run when none of it exists.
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
  read_charts
  missing_dependencies
  update_dependencies
  build_dependencies
  subchart_values
  switch_subcharts
  library_chart
  install_release
  uninstall_release

  echo
  echo "Done. Run './run.sh cleanup' to delete the namespace $NAMESPACE and the lab's Helm home .helm/."
}

main "$@"
