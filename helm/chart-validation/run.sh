#!/usr/bin/env bash
# Chart validation - catch a broken chart before it reaches a cluster, one level at a time:
# the values schema, helm lint, the rendered manifests (kubeconform), unit tests
# (helm-unittest) and chart-testing's lint and real install.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    delete the namespace and .helm/ (Step 9)
#
# Needs the cluster from ../../kubernetes/cluster-setup, Docker (kubeconform and chart-testing
# run as containers), git and curl (to install the helm-unittest plugin) and internet access.
# Every command is printed before it runs; every helm command that talks to the cluster passes
# --kube-context and every kubectl command --context. Helm's config, cache, data and plugins go
# to .helm/ in this directory, so your own Helm setup is not touched.
set -euo pipefail

# ---- Configuration (keep in sync with README.md, namespace.yaml and chart/) ----
CLUSTER_NAME="lab-k8s"
CONTEXT="kind-$CLUSTER_NAME"
NAMESPACE="lab-helm-validation"
LAB_LABEL="lab=helm-chart-validation"
RELEASE="lab-catalog"
KUBECONFORM_IMAGE="ghcr.io/yannh/kubeconform:v0.8.0"
CT_IMAGE="quay.io/helmpack/chart-testing:v3.15.0"
UNITTEST_REPO="https://github.com/helm-unittest/helm-unittest"
UNITTEST_VERSION="v1.3.0"
# Where kubeconform finds schemas for CRDs (the community catalog, by group/kind/version).
CRD_SCHEMAS='https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'

# Run from the lab directory so chart/ is found whatever the caller's directory is.
cd "$(dirname "${BASH_SOURCE[0]}")"

# The lab's own Helm home. Exported, so every helm call below uses it; deleted by cleanup.
# HELM_NAMESPACE and HELM_KUBECONTEXT are cleared so a value set in your shell can't win.
HELM_HOME_DIR="$PWD/.helm"
export HELM_CONFIG_HOME="$HELM_HOME_DIR/config"
export HELM_CACHE_HOME="$HELM_HOME_DIR/cache"
export HELM_DATA_HOME="$HELM_HOME_DIR/data"
unset HELM_NAMESPACE HELM_KUBECONTEXT
WORK="$HELM_HOME_DIR/work"                  # the chart copies, broken on purpose
SCHEMA_CACHE="$HELM_HOME_DIR/kubeconform"   # schemas kubeconform downloaded
CT_KUBECONFIG="$HELM_HOME_DIR/kubeconfig"   # only the kind-lab-k8s context, for chart-testing
KUBE_VERSION=""                             # the cluster's version, set in Step 1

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

# Run helm against the lab cluster only, and in the lab's namespace.
hn() { show helm --kube-context "$CONTEXT" -n "$NAMESPACE" "$@"; }

# Render the chart offline: render <chart dir> [helm template flags...].
render() { local dir=$1; shift; show helm template "$RELEASE" "$dir" --namespace "$NAMESPACE" "$@"; }

# Copy the chart for a broken variant: variant <name>; prints the copy's path on stdout and the
# copy command on stderr, so it shows even inside $(...).
variant() {
  echo "\$ cp -r chart $WORK/$1" >&2
  rm -rf "${WORK:?}/$1"
  cp -r chart "$WORK/$1"
  echo "$WORK/$1"
}

# Render a chart and check the output with kubeconform against the cluster's version:
# validate <chart dir> [--kc <kubeconform flag>]... [helm template flags...].
validate() {
  local dir=$1; shift
  local kflags=() hflags=()
  while [[ $# -gt 0 ]]; do
    if [[ "$1" == "--kc" ]]; then kflags+=("$2"); shift 2; else hflags+=("$1"); shift; fi
  done
  echo "\$ helm template $RELEASE $dir ${hflags[*]} | kubeconform -kubernetes-version $KUBE_VERSION -strict -summary ${kflags[*]} -"
  helm template "$RELEASE" "$dir" --namespace "$NAMESPACE" "${hflags[@]}" \
    | docker run -i --rm --user "$(id -u):$(id -g)" -v "$SCHEMA_CACHE:/cache" "$KUBECONFORM_IMAGE" \
      -cache /cache -kubernetes-version "$KUBE_VERSION" -strict -summary "${kflags[@]}" -
}

# Run chart-testing (ct) in its container on the copies in .helm/work:
# chart_testing <ct arguments...>. Extra docker flags (network, kubeconfig) come from CT_DOCKER_ARGS.
CT_DOCKER_ARGS=()
chart_testing() {
  echo "\$ ct $*"
  docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp -v "$WORK:/charts" -w /charts \
    "${CT_DOCKER_ARGS[@]}" "$CT_IMAGE" ct "$@"
}

# Return success if the given command is on PATH.
have() { command -v "$1" >/dev/null 2>&1; }

# Return success if the kind cluster exists.
cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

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

# Read the cluster's Kubernetes version (1.36.1) into KUBE_VERSION.
read_kube_version() {
  KUBE_VERSION=$(kubectl --context "$CONTEXT" get --raw /version | sed -n 's/.*"gitVersion": *"v\([^"]*\)".*/\1/p')
  echo "Cluster version: $KUBE_VERSION"
}

# Step 1: Check the tools and the cluster.
# Stops if helm, kind, kubectl, docker, git or curl is missing, if the cluster from the
# Kubernetes cluster-setup lab does not exist, if kube-proxy or CoreDNS isn't ready, or if the
# namespace lab-helm-validation is left over (cleanup deletes it). Reads the cluster's version
# for kubeconform, starts .helm/ afresh and copies the chart to .helm/work/lab-catalog, the
# copy chart-testing works on.
check_cluster() {
  local tool
  step "Step 1: Check the tools and the cluster"
  for tool in helm kind kubectl docker git curl; do
    have "$tool" || { echo "$tool not found, install it first" >&2; exit 1; }
  done
  cluster_exists || { echo "cluster $CLUSTER_NAME not found, run ../../kubernetes/cluster-setup/run.sh first" >&2; exit 1; }
  show helm version
  kc get nodes
  check_system_pods
  if kubectl --context "$CONTEXT" get namespace "$NAMESPACE" >/dev/null 2>&1; then
    echo "Namespace $NAMESPACE already exists (left from an earlier run). Run './run.sh cleanup' first." >&2
    exit 1
  fi
  read_kube_version
  show rm -rf "$HELM_HOME_DIR"
  show mkdir -p "$HELM_CONFIG_HOME" "$HELM_CACHE_HOME" "$HELM_DATA_HOME" "$WORK" "$SCHEMA_CACHE"
  show cp -r chart "$WORK/lab-catalog"
}

# Step 2: Read the chart and its values schema.
# values.schema.json (JSON Schema) is the chart's contract for its values: types, ranges,
# enums, a pattern, required keys, and additionalProperties: false to refuse unknown keys
# (typos). Helm checks the merged values against it on install, upgrade, template and lint.
read_chart() {
  step "Step 2: Read the chart and its values schema"
  show ls -R chart
  show cat chart/values.schema.json
}

# Step 3: Level 1, the values schema.
# Each wrong value is refused before anything renders, with the path of the bad value. A
# schema's "default" is documentation only: Helm never fills it in, so contact renders as the
# template's own fallback "(none)". --skip-schema-validation turns the check off.
values_schema() {
  local bad
  step "Step 3: Level 1, the values schema"
  for bad in replicaCount=two replicaCount=20 environment=test service.type=Ingress \
    "image.tag=1.27 alpine" replicas=3 image=null; do
    render chart --set "$bad" >/dev/null || echo "(refused, as expected)"
  done
  echo "\$ helm template $RELEASE chart | grep contact"
  helm template "$RELEASE" chart | grep contact
  echo "\$ helm template $RELEASE chart --set environment=test --skip-schema-validation | grep -m1 environment:"
  helm template "$RELEASE" chart --set environment=test --skip-schema-validation | grep -m1 environment:
}

# Step 4: Level 2, helm lint.
# lint checks the chart's structure and renders it with the default values: YAML and template
# errors, Chart.yaml fields, and Kubernetes API versions that are deprecated or removed. Those
# are warnings: plain lint passes, --strict turns warnings into failures. The copy "old-api"
# uses policy/v1beta1 for its PodDisruptionBudget (gone since Kubernetes 1.25). lint does not
# catch a misspelled value: the copy "typo" reads .Values.service.prot, which renders as an
# empty port without any warning.
lint_chart() {
  local old typo
  step "Step 4: Level 2, helm lint"
  show helm lint chart
  old=$(variant old-api)
  show sed -i 's#apiVersion: policy/v1$#apiVersion: policy/v1beta1#' "$old/templates/pdb.yaml"
  show helm lint "$old"
  show helm lint --strict "$old" || echo "(failed, as expected: --strict fails on the deprecation warning)"
  typo=$(variant typo)
  show sed -i 's/.Values.service.port }}$/.Values.service.prot }}/' "$typo/templates/service.yaml"
  show helm lint --strict "$typo"
  render "$typo" --show-only templates/service.yaml
}

# Step 5: Level 3, the rendered manifests with kubeconform.
# kubeconform checks every rendered object against the Kubernetes JSON schemas of the cluster's
# version; -strict also refuses unknown fields. It catches what lint let through: the empty
# port, a misspelled field (replica: in the copy "field"), a removed API (no schema for
# policy/v1beta1 in this version). A CRD kind (the HTTPRoute) has no schema there either, so it
# fails until a second schema location, the CRDs catalog, is added. Schemas are cached in .helm/.
kubeconform_check() {
  local field
  step "Step 5: Level 3, the rendered manifests with kubeconform"
  validate chart
  validate "$WORK/typo" || echo "(invalid, as expected: the port is null)"
  field=$(variant field)
  show sed -i 's/^  replicas:/  replica:/' "$field/templates/deployment.yaml"
  validate "$field" || echo "(invalid, as expected: unknown field)"
  validate "$WORK/old-api" || echo "(failed, as expected: no schema for a removed API)"
  validate chart --set route.enabled=true || echo "(failed, as expected: no schema for the CRD kind)"
  validate chart --kc -schema-location --kc default --kc -schema-location --kc "$CRD_SCHEMAS" --set route.enabled=true
}

# Step 6: Level 4, unit tests with helm-unittest.
# helm-unittest is a Helm plugin, installed into the lab's Helm home only. Helm 4 verifies a
# plugin's signature, which works only for a tarball with a Helm .prov file next to it; this
# plugin publishes GPG .asc files instead, and a git source can't be verified at all, so it is
# installed from its git tag with --verify=false (pinned to a version; its install hook then
# downloads the release binary). Suites in chart/tests/ render the chart with their own values
# and assert on the output, including values the schema must refuse. A copy with a changed
# default makes one test fail and shows the diff.
unit_tests() {
  local changed
  step "Step 6: Level 4, unit tests with helm-unittest"
  show helm plugin install "$UNITTEST_REPO" --version "$UNITTEST_VERSION" --verify=false
  show helm plugin list
  show cat chart/tests/deployment_test.yaml
  show helm unittest chart
  changed=$(variant changed-default)
  show sed -i 's/^replicaCount: 2/replicaCount: 1/' "$changed/values.yaml"
  show helm unittest "$changed" || echo "(a test failed, as expected: the default changed)"
}

# Step 7: Level 5, chart-testing's lint.
# chart-testing (ct) wraps the checks a CI pipeline runs: Chart.yaml against a schema, yamllint
# on Chart.yaml and the values files, and helm lint once per values file in ci/. Here it runs
# on a plain directory, so the checks that need a git remote are off (version increments since
# the target branch, maintainer names). yamllint catches a duplicated key in values.yaml that
# Helm silently accepts (the last one wins). ct bundles its own Helm 3 and kubectl.
ct_lint() {
  local dup
  step "Step 7: Level 5, chart-testing's lint"
  show ls chart/ci
  chart_testing lint --charts lab-catalog --check-version-increment=false --validate-maintainers=false
  dup=$(variant duplicate-key)
  echo "\$ printf 'environment: prod\n' >> $dup/values.yaml"
  printf '\n# A second environment key further down.\nenvironment: prod\n' >>"$dup/values.yaml"
  show helm lint --strict "$dup"
  chart_testing lint --charts duplicate-key --check-version-increment=false --validate-maintainers=false \
    || echo "(failed, as expected: duplicated key)"
}

# Step 8: Level 6, chart-testing's install.
# ct install does what a reviewer would do on a real cluster: install the chart once per ci/
# values file with --wait, run 'helm test', print the pods' logs and events on failure, and
# uninstall. It runs in its container with the host's network (the kind API server listens on
# 127.0.0.1) and a kubeconfig holding only the kind-lab-k8s context, written to .helm/ (it
# holds the cluster's admin key; cleanup deletes it). --namespace makes ct use lab-helm-validation
# instead of creating a namespace per chart; release names are ct's (lab-catalog-<random>).
ct_install() {
  step "Step 8: Level 6, chart-testing's install"
  show cat namespace.yaml
  kc apply -f namespace.yaml
  echo "\$ kubectl config view --minify --flatten --context $CONTEXT > $CT_KUBECONFIG"
  (umask 077 && kubectl config view --minify --flatten --context "$CONTEXT" >"$CT_KUBECONFIG")
  CT_DOCKER_ARGS=(--network host -v "$CT_KUBECONFIG:/kube/config:ro" -e KUBECONFIG=/kube/config)
  chart_testing install --charts lab-catalog --namespace "$NAMESPACE"
  CT_DOCKER_ARGS=()
  hn list
}

# Step 9: Clean up (deletes the namespace and .helm/).
# Uninstalls any release ct left in lab-helm-validation (only if a run was interrupted), deletes
# the namespace by its lab label, and removes .helm/ with the plugin, the chart copies, the
# schema cache and the kubeconfig. Safe to run when none of it exists.
cleanup() {
  local rel
  step "Step 9: Clean up (deletes the namespace $NAMESPACE and .helm/)"
  if cluster_exists; then
    for rel in $(helm --kube-context "$CONTEXT" -n "$NAMESPACE" list -q 2>/dev/null); do
      hn uninstall "$rel" --wait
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
  read_chart
  values_schema
  lint_chart
  kubeconform_check
  unit_tests
  ct_lint
  ct_install

  echo
  echo "Done. Run './run.sh cleanup' to delete the namespace $NAMESPACE and the lab's Helm home .helm/."
}

main "$@"
