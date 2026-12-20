#!/usr/bin/env bash
# Values and overrides - layer values files and --set flags, and predict the values a release gets.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    uninstall the release, delete the namespace and .helm/ (Step 10)
#
# Needs the cluster from ../../kubernetes/cluster-setup for Steps 8-9 only: Steps 2-7 render
# the chart with 'helm template' on your machine. Every command is printed before it runs;
# every helm command that talks to the cluster passes --kube-context and every kubectl
# command --context. Helm's config, cache and data go to .helm/ in this directory.
set -euo pipefail

# ---- Configuration (keep in sync with README.md, namespace.yaml and the chart) ----
CLUSTER_NAME="lab-k8s"
CONTEXT="kind-$CLUSTER_NAME"
NAMESPACE="lab-helm-values"
LAB_LABEL="lab=helm-values-overrides"
RELEASE="lab-settings"
CHART="./chart"

# Run from the lab directory so the chart and values files are found whatever the caller's directory is.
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

# Render the chart locally with extra arguments: render <helm template flags...>. The chart
# turns every value into a ConfigMap key, so the output is the result of the overrides.
render() { show helm template "$RELEASE" "$CHART" "$@"; }

# Render a command that the chart's schema should refuse, and say so instead of stopping.
refused() { render "$@" || echo "(refused, as expected)"; }

# Return success if the given command is on PATH.
have() { command -v "$1" >/dev/null 2>&1; }

# Return success if the kind cluster exists.
cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

# Return success if the release exists in the lab's namespace.
release_exists() { helm --kube-context "$CONTEXT" -n "$NAMESPACE" status "$RELEASE" >/dev/null 2>&1; }

# Step 1: Check the tools and the cluster.
# Stops if helm, kind or kubectl is missing, if the cluster from the Kubernetes cluster-setup
# lab does not exist (Step 8 installs into it), or if the release lab-settings is left over
# from an unfinished run (cleanup removes it). This lab creates no pods, so it doesn't check
# kube-proxy and CoreDNS.
check_cluster() {
  step "Step 1: Check the tools and the cluster"
  have helm || { echo "helm not found, install it first" >&2; exit 1; }
  have kind || { echo "kind not found, install it first" >&2; exit 1; }
  have kubectl || { echo "kubectl not found, install it first" >&2; exit 1; }
  cluster_exists || { echo "cluster $CLUSTER_NAME not found, run ../../kubernetes/cluster-setup/run.sh first" >&2; exit 1; }
  show helm version
  kc get nodes
  if release_exists; then
    echo "Release $RELEASE already exists in $NAMESPACE (left from an earlier run). Run './run.sh cleanup' first." >&2
    exit 1
  fi
  show mkdir -p "$HELM_CONFIG_HOME" "$HELM_CACHE_HOME" "$HELM_DATA_HOME"
}

# Step 2: Read the chart's defaults.
# values.yaml is the bottom layer: every key the chart reads has a default there, and 'helm
# show values' prints it for any chart. values.schema.json describes the allowed types and
# ranges, and Helm checks the final, merged values against it on template, install and
# upgrade. The chart's only template writes each value into a ConfigMap key, so rendering it
# shows exactly what the templates receive.
read_defaults() {
  step "Step 2: Read the chart's defaults"
  show helm show values "$CHART"
  show cat "$CHART/values.schema.json"
  show cat "$CHART/templates/configmap.yaml"
  render
}

# Step 3: Layer values files.
# Each -f file is merged over what came before, left to right, so the last file wins where two
# set the same key. Maps merge key by key (labels keeps tier from the chart, gets env from dev
# and team from the team file), but a list is replaced as a whole (the team file's hosts
# replace the chart's). Swapping the two files changes which message wins.
layer_files() {
  step "Step 3: Layer values files"
  show cat values-dev.yaml values-team.yaml
  render -f values-dev.yaml
  render -f values-dev.yaml -f values-team.yaml
  render -f values-team.yaml -f values-dev.yaml --show-only templates/configmap.yaml
}

# Step 4: Override with --set.
# --set is the top layer: it wins over every -f file, whatever the order on the command line.
# A comma separates several keys in one flag, a dot walks into a map, and when the same key is
# set twice the last --set wins. Good for one or two values; anything more belongs in a file,
# which can be reviewed and kept in Git.
set_flags() {
  step "Step 4: Override with --set"
  render -f values-dev.yaml --set app.color=purple
  render -f values-dev.yaml --set app.color=purple,app.replicas=3 --set app.color=orange
}

# Step 5: Control the type of a value.
# --set guesses the type: integers, true, false and null become numbers, booleans and null,
# anything else a string. So app.version=2 is a number and the schema refuses it, and
# app.message=true is a boolean; --set-string keeps them strings. --set-literal takes the
# whole text as one string, commas and equals signs included. --set-json sets any JSON value,
# such as a whole list; --set-file reads a value from a file (a config file, a certificate).
value_types() {
  step "Step 5: Control the type of a value"
  refused --set app.version=2
  render --set-string app.version=2 --set-string app.message=true
  render --set-literal 'app.message=Hi, from --set-literal: a=b'
  render --set-json 'hosts=[{"name":"blog.lab.test","path":"/blog"}]'
  show cat app.conf
  render --set-file config=app.conf
}

# Step 6: Lists, dotted keys and deleting a default.
# hosts[0].name=... with --set builds a new list with one element that has only a name: the
# chart's path is gone, because lists are never merged. A key that contains dots, such as an
# annotation example.com/owner, needs each dot escaped with a backslash. Setting a key to null
# removes it from the merged values, here the chart's default label tier.
lists_and_null() {
  step "Step 6: Lists, dotted keys and deleting a default"
  render --set 'hosts[0].name=docs.lab.test'
  render --set 'annotations.example\.com/owner=team-a'
  render --set labels.tier=null
}

# Step 7: Let the schema catch mistakes.
# Without a schema, a typo in a key is silently ignored and a wrong type renders whatever the
# template makes of it. With values.schema.json, Helm refuses: an unknown key (app.replcas,
# because additionalProperties is false), a number out of range, a value outside an enum, a
# string where a boolean belongs. --skip-schema-validation turns the check off, which is for
# emergencies, not for silencing it.
schema_errors() {
  step "Step 7: Let the schema catch mistakes"
  refused --set app.replcas=3
  refused --set app.replicas=10
  refused --set app.color=red
  refused --set features.metrics=yes
  render --set app.color=red --skip-schema-validation --show-only templates/configmap.yaml
}

# Step 8: Install with layered values and read them back.
# The same layers work for install and upgrade. Helm stores what you supplied (the files and
# flags merged together, without the chart's defaults) in the release: 'helm get values' prints
# that, and '--all' merges in the defaults to give what the templates saw. Saving the supplied
# values to a file is how to reproduce or review a release later.
install_release() {
  step "Step 8: Install with layered values and read them back"
  show cat namespace.yaml
  kc apply -f namespace.yaml
  hn install "$RELEASE" "$CHART" -f values-dev.yaml -f values-team.yaml --set app.color=purple --set-file config=app.conf
  hn get values "$RELEASE"
  hn get values "$RELEASE" --all
  echo "\$ helm --kube-context $CONTEXT -n $NAMESPACE get values $RELEASE -o yaml > $HELM_HOME_DIR/supplied.yaml"
  helm --kube-context "$CONTEXT" -n "$NAMESPACE" get values "$RELEASE" -o yaml > "$HELM_HOME_DIR/supplied.yaml"
  show helm template "$RELEASE" "$CHART" -f "$HELM_HOME_DIR/supplied.yaml" --show-only templates/configmap.yaml
  kn get configmap "$RELEASE" -o yaml
}

# Step 9: Uninstall the release.
# Deletes the ConfigMap and the release records. The namespace stays until cleanup.
uninstall_release() {
  step "Step 9: Uninstall the release"
  hn uninstall "$RELEASE"
  hn list
}

# Step 10: Clean up (uninstalls the release, deletes the namespace and .helm/).
# Uninstalls lab-settings by exact name if it is still there, deletes the namespace
# lab-helm-values by its lab label, and removes .helm/. Safe to run when none of it exists.
cleanup() {
  step "Step 10: Clean up (uninstalls $RELEASE, deletes the namespace $NAMESPACE and .helm/)"
  if cluster_exists; then
    if release_exists; then
      hn uninstall "$RELEASE"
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
  read_defaults
  layer_files
  set_flags
  value_types
  lists_and_null
  schema_errors
  install_release
  uninstall_release

  echo
  echo "Done. Run './run.sh cleanup' to delete the namespace $NAMESPACE and the lab's Helm home .helm/."
}

main "$@"
