#!/usr/bin/env bash
# First chart - write a chart from scratch, check it, install it, change it and package it.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    uninstall the release, delete the namespace and .helm/ (Step 10)
#
# Needs the cluster from ../../kubernetes/cluster-setup. Every command is printed before it
# runs; every helm command that talks to the cluster passes --kube-context and every kubectl
# command --context. Helm's config, cache and data go to .helm/ in this directory, and so do
# the generated scaffold, the broken and edited copies of the chart and the package; the
# chart in chart/ is never modified.
set -euo pipefail

# ---- Configuration (keep in sync with README.md, namespace.yaml and the chart) ----
CLUSTER_NAME="lab-k8s"
CONTEXT="kind-$CLUSTER_NAME"
NAMESPACE="lab-helm-first-chart"
LAB_LABEL="lab=helm-first-chart"
RELEASE="lab-site"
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
SCAFFOLD_DIR="$HELM_HOME_DIR/scaffold"       # Step 2: what 'helm create' generates
BROKEN_DIR="$HELM_HOME_DIR/broken/lab-site"   # Step 4: a copy with a template error
V2_DIR="$HELM_HOME_DIR/v2/lab-site"           # Step 7: a copy changed to version 0.2.0
DIST_DIR="$HELM_HOME_DIR/dist"                # Step 8: the packaged charts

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

# Fetch the page through the Service from inside a pod.
page() { kn exec "deploy/$RELEASE" -- wget -qO- "http://$RELEASE"; }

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
# lab does not exist, if kube-proxy or CoreDNS isn't ready, or if the release lab-site is left
# over from an unfinished run (cleanup removes it). Starts the lab's Helm home afresh, since
# later steps copy the chart into it.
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
  show mkdir -p "$HELM_CONFIG_HOME" "$HELM_CACHE_HOME" "$HELM_DATA_HOME"
}

# Step 2: See what 'helm create' generates.
# 'helm create <name>' writes a starter chart: Chart.yaml, values.yaml, .helmignore,
# templates/ with a Deployment, Service, ServiceAccount, optional Ingress, HTTPRoute and HPA,
# _helpers.tpl, NOTES.txt and a test pod. It renders as is (an nginx Deployment), and it shows
# the conventions most public charts follow. It is a lot to start with, so the lab's own chart
# keeps only the parts it needs; this copy goes to .helm/ to compare.
scaffold_chart() {
  step "Step 2: See what 'helm create' generates"
  show mkdir -p "$SCAFFOLD_DIR"
  show helm create "$SCAFFOLD_DIR/lab-site"
  show find "$SCAFFOLD_DIR/lab-site" -type f
  show cat "$SCAFFOLD_DIR/lab-site/Chart.yaml"
  echo "\$ helm template demo $SCAFFOLD_DIR/lab-site | grep -E '^(kind|  name):'"
  helm template demo "$SCAFFOLD_DIR/lab-site" | grep -E '^(kind|  name):'
}

# Step 3: Read the lab's chart.
# Chart.yaml names the chart and carries two versions: version (the chart, SemVer, bumped on
# every change) and appVersion (the app, here also the default image tag), plus kubeVersion,
# the oldest Kubernetes it accepts. values.yaml holds every setting with a default and a
# comment. _helpers.tpl defines named templates (name, fullname, labels, selector labels) that
# the three object templates include, so names and labels are written once. .helmignore lists
# what 'helm package' leaves out. NOTES.txt is printed after install and upgrade.
read_chart() {
  step "Step 3: Read the lab's chart"
  show find "$CHART" -type f
  show cat "$CHART/Chart.yaml" "$CHART/values.yaml"
  show cat "$CHART/templates/_helpers.tpl"
  show cat "$CHART/templates/configmap.yaml" "$CHART/templates/deployment.yaml"
}

# Step 4: Lint and render the chart.
# 'helm lint' checks that Chart.yaml is valid, that every template parses and renders with
# the default values, and that the output is YAML; --strict turns its warnings into failures.
# A copy with one missing '}}' shows what a template error looks like. 'helm template' then
# renders the chart: the fullname helper names objects lab-site for the release lab-site and
# team-a-lab-site for team-a. --kube-version pretends to be an older cluster, and kubeVersion
# in Chart.yaml refuses it.
lint_render() {
  step "Step 4: Lint and render the chart"
  show helm lint "$CHART" --strict
  show mkdir -p "$(dirname "$BROKEN_DIR")"
  show cp -r "$CHART" "$BROKEN_DIR"
  show sed -i 's/{{- range .Values.site.items }}/{{- range .Values.site.items/' "$BROKEN_DIR/templates/configmap.yaml"
  show helm lint "$BROKEN_DIR" || echo "(lint failed, as expected)"
  show helm template "$RELEASE" "$CHART"
  echo "\$ helm template team-a $CHART | grep -E '^(kind|  name):'"
  helm template team-a "$CHART" | grep -E '^(kind|  name):'
  show helm template "$RELEASE" "$CHART" --kube-version 1.27.0 || echo "(refused, as expected: kubeVersion is >=1.29)"
}

# Step 5: Check the chart against the API server.
# 'helm template' never talks to the cluster, so it can't catch a field the API server
# rejects. 'helm install --dry-run=server' renders the chart and sends every object to the API
# server as a dry run: validated and defaulted, nothing stored, no release recorded. It also
# fills .Capabilities from the real cluster. The namespace must exist first.
server_dry_run() {
  step "Step 5: Check the chart against the API server"
  show cat namespace.yaml
  kc apply -f namespace.yaml
  hn install "$RELEASE" "$CHART" --dry-run=server --hide-notes
  hn list
}

# Step 6: Install the chart.
# Installs the release lab-site with the default values and waits for both pods. The notes are
# NOTES.txt rendered with the release's values. The labels from _helpers.tpl are on every
# object, which is how 'kubectl get -l app.kubernetes.io/instance=lab-site' finds them all.
install_release() {
  step "Step 6: Install the chart"
  hn install "$RELEASE" "$CHART" --wait --timeout 2m
  kn get all -l app.kubernetes.io/instance="$RELEASE" --show-labels
  page
}

# Step 7: Change the chart and upgrade.
# A copy of the chart in .helm/ gets a new line in the page template and version 0.2.0 in
# Chart.yaml, as you would edit the real chart and bump its version. 'helm upgrade' with the
# changed chart renders it again; the checksum annotation changes with the page, so the pods
# restart and serve it. 'helm history' and 'helm list' show the chart version of each revision.
change_chart() {
  step "Step 7: Change the chart and upgrade"
  show mkdir -p "$(dirname "$V2_DIR")"
  show cp -r "$CHART" "$V2_DIR"
  show sed -i 's/^version: 0.1.0/version: 0.2.0/' "$V2_DIR/Chart.yaml"
  show sed -i 's|    </ul>|    </ul>\n    <p>Changed in chart 0.2.0</p>|' "$V2_DIR/templates/configmap.yaml"
  show diff -r "$CHART" "$V2_DIR" || true
  show helm lint "$V2_DIR" --strict
  hn upgrade "$RELEASE" "$V2_DIR" --wait --timeout 2m
  hn history "$RELEASE"
  hn list
  page
}

# Step 8: Package the chart.
# 'helm package' turns a chart directory into <name>-<version>.tgz, the file that repositories
# and registries store (Helm lab 10). Files matched by .helmignore stay out: a notes.bak left
# in the chart directory is not in the archive. --version overrides Chart.yaml's version for
# one package. A .tgz installs exactly like a directory.
package_chart() {
  step "Step 8: Package the chart"
  show touch "$V2_DIR/notes.bak"
  show helm package "$V2_DIR" -d "$DIST_DIR"
  show tar tzf "$DIST_DIR/lab-site-0.2.0.tgz"
  show helm package "$CHART" -d "$DIST_DIR" --version 0.1.1
  show ls -l "$DIST_DIR"
  show helm show chart "$DIST_DIR/lab-site-0.1.1.tgz"
}

# Step 9: Uninstall the release.
# Deletes the Deployment, Service and ConfigMap and the release records. The namespace and
# .helm/ stay until cleanup.
uninstall_release() {
  step "Step 9: Uninstall the release"
  hn uninstall "$RELEASE" --wait
  hn list
}

# Step 10: Clean up (uninstalls the release, deletes the namespace and .helm/).
# Uninstalls lab-site by exact name if it is still there, deletes the namespace
# lab-helm-first-chart by its lab label, and removes .helm/ with the scaffold, the copies and
# the packages. Safe to run when none of it exists.
cleanup() {
  step "Step 10: Clean up (uninstalls $RELEASE, deletes the namespace $NAMESPACE and .helm/)"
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
  scaffold_chart
  read_chart
  lint_render
  server_dry_run
  install_release
  change_chart
  package_chart
  uninstall_release

  echo
  echo "Done. Run './run.sh cleanup' to delete the namespace $NAMESPACE and the lab's Helm home .helm/."
}

main "$@"
