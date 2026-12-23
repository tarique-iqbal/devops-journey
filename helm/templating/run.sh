#!/usr/bin/env bash
# Templating - the template language behind every chart: objects, flow control, functions, helpers.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    uninstall the release, delete the namespace and .helm/ (Step 11)
#
# Needs the cluster from ../../kubernetes/cluster-setup for Steps 8-10 only: Steps 2-7 render
# the chart with 'helm template' on your machine, one template file per topic. Every command
# is printed before it runs; every helm command that talks to the cluster passes
# --kube-context and every kubectl command --context. Helm's config, cache and data go to
# .helm/ in this directory.
set -euo pipefail

# ---- Configuration (keep in sync with README.md, namespace.yaml and the chart) ----
CLUSTER_NAME="lab-k8s"
CONTEXT="kind-$CLUSTER_NAME"
NAMESPACE="lab-helm-templating"
LAB_LABEL="lab=helm-templating"
RELEASE="lab-templates"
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
COPY_DIR="$HELM_HOME_DIR/copy/lab-templates"   # Step 5: a copy that uses template instead of include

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

# Render one template file of the chart: render <file> [helm template flags...].
render() {
  local file=$1
  shift
  show helm template "$RELEASE" "$CHART" --namespace "$NAMESPACE" --show-only "templates/$file" "$@"
}

# Print the stored password, decoded.
password() {
  kubectl --context "$CONTEXT" -n "$NAMESPACE" get secret "$RELEASE-password" -o jsonpath='{.data.password}' | base64 -d
  echo
}

# Return success if the given command is on PATH.
have() { command -v "$1" >/dev/null 2>&1; }

# Return success if the kind cluster exists.
cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

# Return success if the release exists in the lab's namespace.
release_exists() { helm --kube-context "$CONTEXT" -n "$NAMESPACE" status "$RELEASE" >/dev/null 2>&1; }

# Step 1: Check the tools and the cluster.
# Stops if helm, kind or kubectl is missing, if the cluster from the Kubernetes cluster-setup
# lab does not exist (Step 8 installs into it), or if the release lab-templates is left over
# from an unfinished run (cleanup removes it). The pods are pause containers with no network
# use, so kube-proxy and CoreDNS aren't checked. Starts the lab's Helm home afresh.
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
  show rm -rf "$HELM_HOME_DIR"
  show mkdir -p "$HELM_CONFIG_HOME" "$HELM_CACHE_HOME" "$HELM_DATA_HOME"
}

# Step 2: Built-in objects.
# Besides .Values, every template gets .Release (name, namespace, revision, IsInstall,
# IsUpgrade), .Chart (Chart.yaml's fields, capitalised: .Chart.AppVersion), .Template (the
# file being rendered), .Files (Step 7) and .Capabilities (the Kubernetes version, the API
# groups the cluster serves, the Helm version). Offline, 'helm template' invents the
# capabilities; --kube-version, --api-versions and --is-upgrade change what it pretends.
builtin_objects() {
  step "Step 2: Built-in objects"
  show cat "$CHART/templates/01-builtins.yaml"
  render 01-builtins.yaml
  render 01-builtins.yaml --kube-version 1.31.0 --api-versions gateway.networking.k8s.io/v1 --is-upgrade
}

# Step 3: Flow control.
# 'if' renders a block when its value is truthy (false, 0, "", nil and empty lists and maps
# are not), with 'else', and the functions and, or, not, eq, ne, lt, gt to combine tests.
# 'with' renders a block only if the value is set and makes it the new '.', so the block
# reads .host instead of .Values.database.host. 'range' repeats a block for each item of a
# list or each key of a map (in sorted order). Inside with and range, '$' is still the root.
flow_control() {
  step "Step 3: Flow control"
  show cat "$CHART/templates/02-control.yaml"
  render 02-control.yaml
  render 02-control.yaml --set features.metrics=false --set features.tracing=true
}

# Step 4: Functions and pipelines.
# A pipeline passes a value through functions left to right: .Values.app.name | upper | quote.
# Helm ships Go's template functions plus the Sprig library (strings, lists, dicts, encoding,
# crypto) and its own (toYaml, toJson, include, required, tpl, lookup). 'required' stops the
# render with a message when a value is empty, 'fail' stops it on any condition you test, and
# 'default' fills in an empty value. Strings in YAML output should be quoted.
functions() {
  step "Step 4: Functions and pipelines"
  show cat "$CHART/templates/03-functions.yaml"
  render 03-functions.yaml
  render 03-functions.yaml --set app.owner=team-a --set app.name=storefront
  render 03-functions.yaml --set app.name=null || echo "(stopped by required, as expected)"
  render deployments.yaml --set replicas=9 || echo "(stopped by fail, as expected)"
}

# Step 5: Named templates: include versus template.
# 'define' in _helpers.tpl names a block. 'include' renders it and returns the text, so the
# text can go through a pipeline: include "x" . | nindent 4 indents every line to fit where it
# goes. The older 'template' action writes the text where it stands and returns nothing to
# pipe: in a copy that uses it, only the first line lands at the right indent (the second one
# breaks the YAML), and adding '| nindent 4' fails, because the pipe applies to template's
# argument (.), not to its output. Use include.
named_templates() {
  step "Step 5: Named templates: include versus template"
  show cat "$CHART/templates/_helpers.tpl" "$CHART/templates/04-include.yaml"
  render 04-include.yaml
  show mkdir -p "$(dirname "$COPY_DIR")"
  show cp -r "$CHART" "$COPY_DIR"
  show sed -i 's/{{- include "lab-templates.owner" . | nindent 4 }}/{{ template "lab-templates.owner" . }}/' "$COPY_DIR/templates/04-include.yaml"
  show helm template "$RELEASE" "$COPY_DIR" --show-only templates/04-include.yaml
  show sed -i 's/{{ template "lab-templates.owner" . }}/{{ template "lab-templates.owner" . | nindent 4 }}/' "$COPY_DIR/templates/04-include.yaml"
  show helm template "$RELEASE" "$COPY_DIR" --show-only templates/04-include.yaml || echo "(template can't be piped, as expected)"
}

# Step 6: Whitespace control.
# The template engine copies everything outside {{ }} as is, including the newline after an
# action that sits on its own line, so each such action leaves an empty line behind. A dash
# inside the braces trims: '{{-' removes whitespace and newlines before the action, '-}}'
# after it. YAML is sensitive to indentation, so most chart actions start with '{{-'. A YAML
# '#' comment is no protection: the engine parses the whole file first, so braces in a comment
# are actions too (use a template comment instead).
whitespace() {
  step "Step 6: Whitespace control"
  show cat "$CHART/templates/05-whitespace.yaml"
  render 05-whitespace.yaml
}

# Step 7: Files and tpl.
# .Files reads files packed in the chart outside templates/: .Files.Get returns one file as a
# string, .Files.Glob matches a pattern and .AsConfig (or .AsSecrets) turns the matches into
# ConfigMap (or Secret) data. 'tpl' renders a string as a template with a given context, so a
# value in values.yaml can itself contain template actions, here the release name and
# namespace.
files_tpl() {
  step "Step 7: Files and tpl"
  show find "$CHART/files" -type f
  show cat "$CHART/templates/06-files-tpl.yaml"
  render 06-files-tpl.yaml
  render 06-files-tpl.yaml --set greeting='Revision {{ .Release.Revision }} of {{ .Chart.Name }}'
}

# Step 8: lookup reads the live cluster.
# 'lookup' fetches an object from the API server while Helm renders an install or upgrade.
# The Secret template uses it to keep a generated password: offline, 'helm template' has no
# cluster, lookup returns an empty map, and every render makes a new password. The install
# creates one; the upgrade finds the existing Secret and writes the same value back.
lookup_cluster() {
  step "Step 8: lookup reads the live cluster"
  show cat "$CHART/templates/07-lookup.yaml"
  render 07-lookup.yaml
  render 07-lookup.yaml
  show cat namespace.yaml
  kc apply -f namespace.yaml
  hn install "$RELEASE" "$CHART" --wait --timeout 2m
  echo "\$ kubectl --context $CONTEXT -n $NAMESPACE get secret $RELEASE-password -o jsonpath='{.data.password}' | base64 -d"
  password
  hn upgrade "$RELEASE" "$CHART" --wait --timeout 2m
  password
  kn get configmap "$RELEASE-builtins" -o jsonpath='{.data.release\.revision} {.data.release\.isUpgrade} {.data.capabilities\.kubeVersion}{"\n"}'
}

# Step 9: Roll pods when their config changes.
# A ConfigMap change never restarts the pods that mount it (files are refreshed in place after
# a while, environment variables never). Both Deployments mount the same ConfigMap; 'rolled'
# carries an annotation with the sha256sum of the rendered ConfigMap template. Changing
# config.logLevel changes that checksum, so rolled's pod template changes and Kubernetes
# replaces its pod; plain keeps its pod with the old name.
checksum_rollout() {
  step "Step 9: Roll pods when their config changes"
  kn get pods -L lab.example.com/variant
  hn upgrade "$RELEASE" "$CHART" --set config.logLevel=debug --wait --timeout 2m
  show sleep 5
  kn get pods -L lab.example.com/variant
  kn get deployment "$RELEASE-rolled" -o jsonpath='{.spec.template.metadata.annotations}{"\n"}'
}

# Step 10: Uninstall the release.
# Deletes the ConfigMaps, the Secret, both Deployments and the release records. The namespace
# stays until cleanup.
uninstall_release() {
  step "Step 10: Uninstall the release"
  hn uninstall "$RELEASE" --wait
  hn list
}

# Step 11: Clean up (uninstalls the release, deletes the namespace and .helm/).
# Uninstalls lab-templates by exact name if it is still there, deletes the namespace
# lab-helm-templating by its lab label, and removes .helm/ with the copied chart. Safe to run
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
  builtin_objects
  flow_control
  functions
  named_templates
  whitespace
  files_tpl
  lookup_cluster
  checksum_rollout
  uninstall_release

  echo
  echo "Done. Run './run.sh cleanup' to delete the namespace $NAMESPACE and the lab's Helm home .helm/."
}

main "$@"
