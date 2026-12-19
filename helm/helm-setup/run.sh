#!/usr/bin/env bash
# Helm setup - what Helm is, where it keeps its state, and what a release really is.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    uninstall the release, delete the namespace and the lab's Helm home (Step 10)
#
# Needs the cluster from ../../kubernetes/cluster-setup. Every command is printed before it
# runs; every helm command passes --kube-context and every kubectl command --context, so
# nothing can act on another cluster. Helm's config, cache and data go to .helm/ in this
# directory, so your own repositories, registry logins and plugins are never touched.
set -euo pipefail

# ---- Configuration (keep in sync with README.md, namespace.yaml and the chart) ----
CLUSTER_NAME="lab-k8s"
CONTEXT="kind-$CLUSTER_NAME"
NAMESPACE="lab-helm-setup"
RELEASE="lab-hello"
CHART="./chart"

# Run from the lab directory so the chart is found whatever the caller's directory is.
cd "$(dirname "${BASH_SOURCE[0]}")"

# The lab's own Helm home. Exported, so every helm call below uses it; deleted by cleanup.
# HELM_NAMESPACE and HELM_KUBECONTEXT are cleared so a value set in your shell can't win.
HELM_HOME_DIR="$PWD/.helm"
export HELM_CONFIG_HOME="$HELM_HOME_DIR/config"
export HELM_CACHE_HOME="$HELM_HOME_DIR/cache"
export HELM_DATA_HOME="$HELM_HOME_DIR/data"
unset HELM_NAMESPACE HELM_KUBECONTEXT

# Where Step 7 writes the decoded release record.
DECODED="$HELM_HOME_DIR/release-v1.json"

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

# Return success if the release exists in the lab's namespace (in any state, uninstalled too).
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
# lab-hello is left over from an unfinished run (cleanup removes it). 'helm version' shows the
# client version: Helm 4 is a single binary that talks to the API server with your
# kubeconfig, like kubectl, and there is no Helm server to check.
check_cluster() {
  step "Step 1: Check the tools and the cluster"
  have helm || { echo "helm not found, install it first" >&2; exit 1; }
  have kind || { echo "kind not found, install it first" >&2; exit 1; }
  have kubectl || { echo "kubectl not found, install it first" >&2; exit 1; }
  have jq || { echo "jq not found, install it first (Step 7 reads the release record with it)" >&2; exit 1; }
  cluster_exists || { echo "cluster $CLUSTER_NAME not found, run ../../kubernetes/cluster-setup/run.sh first" >&2; exit 1; }
  show helm version
  kc get nodes
  check_system_pods
  if release_exists; then
    echo "Release $RELEASE already exists in $NAMESPACE (left from an earlier run). Run './run.sh cleanup' first." >&2
    exit 1
  fi
}

# Step 2: Give the lab its own Helm home.
# Helm keeps three directories on your machine: config (repositories.yaml, registry logins),
# cache (downloaded charts and repository indexes) and data (plugins). 'helm env' prints where
# they are. This script exports HELM_CONFIG_HOME, HELM_CACHE_HOME and HELM_DATA_HOME pointing
# into .helm/ in the lab directory, so the lab starts with no repositories and no plugins and
# can never change yours. None of this is about the cluster: what is installed in a cluster
# lives in the cluster, as Step 6 shows.
helm_home() {
  step "Step 2: Give the lab its own Helm home"
  show mkdir -p "$HELM_CONFIG_HOME" "$HELM_CACHE_HOME" "$HELM_DATA_HOME"
  show helm env
  show helm repo list
  show helm plugin list
}

# Step 3: Look at the chart and render it.
# A chart is a directory: Chart.yaml (name, version, appVersion), values.yaml (the defaults)
# and templates/ (Kubernetes manifests with {{ }} placeholders). 'helm lint' checks it, and
# 'helm template' renders it on your machine without contacting the cluster: the values and
# the built-in objects (.Release, .Chart) are filled in and plain YAML comes out. That
# rendering is most of what Helm does; installing is rendering plus applying the result and
# recording it. --set changes a value for one command.
render_chart() {
  step "Step 3: Look at the chart and render it"
  show find "$CHART" -type f
  show cat "$CHART/Chart.yaml" "$CHART/values.yaml"
  show cat "$CHART/templates/configmap.yaml"
  show helm lint "$CHART"
  show helm template "$RELEASE" "$CHART" --namespace "$NAMESPACE"
  show helm template "$RELEASE" "$CHART" --namespace "$NAMESPACE" --set message="Rendered but not installed" --show-only templates/configmap.yaml
}

# Step 4: Install the chart as the release lab-hello.
# A release is one installation of a chart under a name, in a namespace; the same chart can be
# installed many times under different names. The namespace comes from namespace.yaml so it
# carries the lab label (--create-namespace would make an unlabeled one that 'helm
# uninstall' never deletes). --wait (the 'watcher' strategy in Helm 4) waits until the
# objects are ready. The notes are the chart's NOTES.txt, rendered like any template.
install_release() {
  step "Step 4: Install the chart as the release $RELEASE"
  show cat namespace.yaml
  kc apply -f namespace.yaml
  hn install "$RELEASE" "$CHART" --wait --timeout 2m
  hn list
  hn status "$RELEASE"
  kn get configmap,deployment,service,pods -l app.kubernetes.io/instance="$RELEASE"
  kn exec "deploy/$RELEASE" -- wget -qO- "http://$RELEASE"
}

# Step 5: See what Helm added to the objects.
# Helm marks every object it installs with the label app.kubernetes.io/managed-by=Helm and the
# annotations meta.helm.sh/release-name and meta.helm.sh/release-namespace; a later install
# that finds an object without them refuses to touch it. Helm 4 applies with server-side
# apply, so the API server records 'helm' as the field manager that owns the fields it set
# (operation Apply), the same mechanism kubectl uses with --server-side. 'helm list -A' shows
# every release in the cluster: other labs' releases may be listed and are left alone.
helm_markers() {
  step "Step 5: See what Helm added to the objects"
  kn get configmap "$RELEASE" -o jsonpath='{.metadata.labels}{"\n"}{.metadata.annotations}{"\n"}'
  kn get configmap "$RELEASE" -o jsonpath='{range .metadata.managedFields[*]}{.manager}{"  "}{.operation}{"\n"}{end}'
  kn get deployment -l app.kubernetes.io/managed-by=Helm
  hc list -A
}

# Step 6: Find the release record.
# Helm keeps no state on your machine and runs nothing in the cluster: each revision of a
# release is stored as a Secret in the release's namespace, named
# sh.helm.release.v1.<release>.v<revision>, of type helm.sh/release.v1 and labeled owner=helm,
# name, status and version. Anyone who can read Secrets in the namespace can read the release,
# and the same release is visible to everyone who uses the cluster, whatever their Helm home.
release_record() {
  step "Step 6: Find the release record"
  kn get secrets -l owner=helm --show-labels
  kn get secret "sh.helm.release.v1.$RELEASE.v1" -o jsonpath='{.type}{"\n"}'
  kn describe secret "sh.helm.release.v1.$RELEASE.v1"
}

# Step 7: Decode the release record.
# The Secret's 'release' key holds the whole release as JSON, gzipped and base64-encoded by
# Helm, then base64-encoded again by the Secret itself: two base64 -d and a gzip -d get it
# back. Inside are the chart (metadata, templates and default values), the values you passed
# (config), the rendered manifest, the notes and info (status, times). 'helm get' reads the
# same record, so 'helm get values' and 'helm get manifest' are just views of this JSON.
decode_record() {
  step "Step 7: Decode the release record"
  echo "\$ kubectl --context $CONTEXT -n $NAMESPACE get secret sh.helm.release.v1.$RELEASE.v1 -o jsonpath='{.data.release}' | base64 -d | base64 -d | gzip -d > $DECODED"
  kubectl --context "$CONTEXT" -n "$NAMESPACE" get secret "sh.helm.release.v1.$RELEASE.v1" -o jsonpath='{.data.release}' \
    | base64 -d | base64 -d | gzip -d > "$DECODED"
  show jq 'keys' "$DECODED"
  show jq '{name, namespace, version, status: .info.status, chart: .chart.metadata.name, chartVersion: .chart.metadata.version}' "$DECODED"
  show jq '[.chart.templates[].name]' "$DECODED"
  show jq '.config' "$DECODED"
  show jq -r '.manifest' "$DECODED"
  hn get values "$RELEASE"
  hn get values "$RELEASE" --all
  hn get metadata "$RELEASE"
}

# Step 8: Upgrade to revision 2.
# An upgrade renders the chart again with the new values and applies the difference, and
# writes a new record: sh.helm.release.v1.lab-hello.v2 has status deployed and v1 changes to
# superseded. Old records stay, which is what 'helm history' lists and what a rollback
# (lab 4) goes back to. The ConfigMap now holds the new message and revision; nginx serves
# it once the kubelet refreshes the mounted file (up to about a minute).
upgrade_release() {
  step "Step 8: Upgrade to revision 2"
  hn upgrade "$RELEASE" "$CHART" --set message="Hello again from revision 2" --set replicas=2 --wait --timeout 2m
  hn history "$RELEASE"
  kn get secrets -l owner=helm,name="$RELEASE" -L status,version
  hn get values "$RELEASE"
  hn get values "$RELEASE" --revision 1
  kn get configmap "$RELEASE" -o jsonpath='{.data.index\.html}'
  kn get pods -l app.kubernetes.io/instance="$RELEASE"
}

# Step 9: Uninstall, keeping the history, then purge it.
# 'helm uninstall --keep-history' deletes every object the release created but keeps the
# records, now with status uninstalled: 'helm list' no longer shows the release, 'helm list
# --uninstalled' and 'helm history' still do. Running 'helm uninstall' again on an uninstalled
# release deletes the records too. Without --keep-history, one uninstall does both. The
# namespace was not created by the release, so it stays until cleanup.
uninstall_release() {
  step "Step 9: Uninstall, keeping the history, then purge it"
  hn uninstall "$RELEASE" --keep-history --wait
  kn get all -l app.kubernetes.io/instance="$RELEASE"
  hn list
  hn list --uninstalled
  hn history "$RELEASE"
  kn get secrets -l owner=helm -L status,version
  hn uninstall "$RELEASE"
  kn get secrets -l owner=helm
}

# Step 10: Clean up (uninstalls the release, deletes the namespace and the lab's Helm home).
# Uninstalls lab-hello by exact name if it is still there (in any state), deletes the
# namespace lab-helm-setup by its lab label, and removes .helm/ with the decoded record. Other
# releases in the cluster are never touched. The cluster stays for the next labs. Safe to run
# when none of it exists.
cleanup() {
  step "Step 10: Clean up (uninstalls $RELEASE, deletes the namespace $NAMESPACE and .helm/)"
  if cluster_exists; then
    if release_exists; then
      hn uninstall "$RELEASE" --wait
    else
      echo "Release $RELEASE does not exist"
    fi
    kc delete namespaces -l lab=helm-setup --wait=true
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
  helm_home
  render_chart
  install_release
  helm_markers
  release_record
  decode_record
  upgrade_release
  uninstall_release

  echo
  echo "Done. Run './run.sh cleanup' to delete the namespace $NAMESPACE and the lab's Helm home .helm/."
}

main "$@"
