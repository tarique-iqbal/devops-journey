#!/usr/bin/env bash
# Apply and ownership - how Helm 4 applies objects (server-side apply, field manager helm),
# what happens when someone else changes them, how Helm decides which objects a release owns,
# and how charts ship CRDs.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    uninstall the releases, delete the namespace, the CRDs and .helm/ (Step 11)
#
# Needs the cluster from ../../kubernetes/cluster-setup, Docker (Helm 3 runs as a container in
# Step 7) and internet access. Every command is printed before it runs; every helm command that
# talks to the cluster passes --kube-context and every kubectl command --context. Helm's
# config, cache and data go to .helm/ in this directory, so your own Helm setup is not touched.
set -euo pipefail

# ---- Configuration (keep in sync with README.md, namespace.yaml and the charts) ----
CLUSTER_NAME="lab-k8s"
CONTEXT="kind-$CLUSTER_NAME"
NAMESPACE="lab-helm-apply"
LAB_LABEL="lab=helm-apply-ownership"
HELM3_IMAGE="alpine/helm:3.22.2"
RELEASES=(lab-ssa lab-adopt lab-mover-a lab-mover-b lab-csa lab-widgets lab-gadgets)
CRDS=(widgets.lab.example.com gadgets.lab.example.com)

# Run from the lab directory so the charts are found whatever the caller's directory is.
cd "$(dirname "${BASH_SOURCE[0]}")"

# The lab's own Helm home. Exported, so every helm call below uses it; deleted by cleanup.
# HELM_NAMESPACE and HELM_KUBECONTEXT are cleared so a value set in your shell can't win.
HELM_HOME_DIR="$PWD/.helm"
export HELM_CONFIG_HOME="$HELM_HOME_DIR/config"
export HELM_CACHE_HOME="$HELM_HOME_DIR/cache"
export HELM_DATA_HOME="$HELM_HOME_DIR/data"
unset HELM_NAMESPACE HELM_KUBECONTEXT
WORK="$HELM_HOME_DIR/work"                  # an edited copy of crd-chart (Step 8)
H3_KUBECONFIG="$HELM_HOME_DIR/kubeconfig"   # only the kind-lab-k8s context, for Helm 3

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
hn() { show helm --kube-context "$CONTEXT" -n "$NAMESPACE" "$@"; }

# Run Helm 3 in a container on the host network with a one-context kubeconfig: helm3 <args...>.
# The lab's chart/ is mounted at /chart.
helm3() {
  echo "\$ helm3 $*   (docker run $HELM3_IMAGE)"
  docker run --rm --network host --user "$(id -u):$(id -g)" -e HOME=/tmp \
    -v "$H3_KUBECONFIG:/kube/config:ro" -e KUBECONFIG=/kube/config -v "$PWD/chart:/chart:ro" \
    "$HELM3_IMAGE" --kube-context "$CONTEXT" -n "$NAMESPACE" "$@"
}

# Print who manages an object's fields: managers <kind/name>.
managers() {
  echo "\$ kubectl -n $NAMESPACE get $1 -o jsonpath='{range .metadata.managedFields[*]}{.manager} {.operation} {.subresource}{\"\\n\"}{end}'"
  kubectl --context "$CONTEXT" -n "$NAMESPACE" get "$1" \
    -o jsonpath='{range .metadata.managedFields[*]}{.manager}{"  "}{.operation}{"  "}{.subresource}{"\n"}{end}'
}

# Print the field managers of a cluster-scoped object: managers_cluster <kind/name>.
managers_cluster() {
  echo "\$ kubectl get $1 -o jsonpath='{range .metadata.managedFields[*]}{.manager} {.operation}{\"\\n\"}{end}'"
  kubectl --context "$CONTEXT" get "$1" -o jsonpath='{range .metadata.managedFields[*]}{.manager}{"  "}{.operation}{"\n"}{end}'
}

# Print an object's labels and annotations (where Helm's ownership markers live): markers <kind/name>.
markers() {
  echo "\$ kubectl -n $NAMESPACE get $1 -o jsonpath='{.metadata.labels} {.metadata.annotations}'"
  kubectl --context "$CONTEXT" -n "$NAMESPACE" get "$1" \
    -o jsonpath='labels:      {.metadata.labels}{"\n"}annotations: {.metadata.annotations}{"\n"}'
}

# Return success if the given command is on PATH.
have() { command -v "$1" >/dev/null 2>&1; }

# Return success if the kind cluster exists.
cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

# Return success if the release exists in the lab's namespace.
release_exists() { helm --kube-context "$CONTEXT" -n "$NAMESPACE" status "$1" >/dev/null 2>&1; }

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
# cluster-setup lab does not exist, if kube-proxy or CoreDNS isn't ready, or if the namespace
# lab-helm-apply or one of the lab's CRDs (widgets and gadgets.lab.example.com) is left over
# (cleanup removes them). Then starts .helm/ afresh.
check_cluster() {
  local crd
  step "Step 1: Check the tools and the cluster"
  have helm || { echo "helm not found, install it first" >&2; exit 1; }
  have kind || { echo "kind not found, install it first" >&2; exit 1; }
  have kubectl || { echo "kubectl not found, install it first" >&2; exit 1; }
  have docker || { echo "docker not found, install it first" >&2; exit 1; }
  cluster_exists || { echo "cluster $CLUSTER_NAME not found, run ../../kubernetes/cluster-setup/run.sh first" >&2; exit 1; }
  show helm version
  kc get nodes
  check_system_pods
  if kubectl --context "$CONTEXT" get namespace "$NAMESPACE" >/dev/null 2>&1; then
    echo "Namespace $NAMESPACE already exists (left from an earlier run). Run './run.sh cleanup' first." >&2
    exit 1
  fi
  for crd in "${CRDS[@]}"; do
    if kubectl --context "$CONTEXT" get crd "$crd" >/dev/null 2>&1; then
      echo "CRD $crd already exists (left from an earlier run). Run './run.sh cleanup' first." >&2
      exit 1
    fi
  done
  show rm -rf "$HELM_HOME_DIR"
  show mkdir -p "$HELM_CONFIG_HOME" "$HELM_CACHE_HOME" "$HELM_DATA_HOME" "$WORK"
}

# Step 2: Install with server-side apply, and read the ownership markers.
# Helm 4 sends each object to the API server as a server-side apply with the field manager
# "helm": the server records which fields helm set (managedFields, operation Apply). Helm also
# stamps every object with its ownership markers, even though the chart's templates don't
# contain them: the label app.kubernetes.io/managed-by=Helm and the annotations
# meta.helm.sh/release-name and meta.helm.sh/release-namespace. The other managers listed are
# the controllers writing status.
install_ssa() {
  step "Step 2: Install with server-side apply, and read the ownership markers"
  show cat namespace.yaml
  kc apply -f namespace.yaml
  hn install lab-ssa chart --wait --timeout 3m
  show cat chart/templates/configmap.yaml
  markers configmap/lab-ssa-settings
  managers deployment/lab-ssa-app
  hn get metadata lab-ssa -o yaml
}

# Step 3: Another manager adds a field Helm doesn't set.
# kubectl apply --server-side with its own field manager (lab-team) adds one label to the
# Deployment. That field now belongs to lab-team; Helm never set it, so there is nothing to
# conflict with. The next helm upgrade applies only the fields in the chart and leaves
# lab-team's label alone. (Helm 3's three-way merge also kept it, because the label was in
# neither the old nor the new manifest.)
other_manager() {
  step "Step 3: Another manager adds a field Helm doesn't set"
  show cat team-label.yaml
  kc apply --server-side --field-manager=lab-team -f team-label.yaml
  managers deployment/lab-ssa-app
  hn upgrade lab-ssa chart --set color=green --wait --timeout 3m
  kn get deployment lab-ssa-app --show-labels
}

# Step 4: A conflicting change, and --force-conflicts.
# kubectl patch changes spec.replicas, a field helm manages, from 2 to 4: the patch (operation
# Update, manager kubectl-patch) takes the field over. The next upgrade applies replicas: 2
# again. Server-side apply refuses to overwrite a field another manager owns unless the
# applier forces it, so Helm either reports the conflict (naming the manager and the field) or,
# if it forces by default, silently takes the field back; the script shows which this Helm
# does. --force-conflicts makes Helm the field's owner again and replicas goes back to 2.
conflict() {
  step "Step 4: A conflicting change, and --force-conflicts"
  kn patch deployment lab-ssa-app --type merge -p '{"spec":{"replicas":4}}'
  managers deployment/lab-ssa-app
  hn upgrade lab-ssa chart --reuse-values --wait --timeout 3m \
    || echo "(refused: server-side apply conflict with kubectl-patch on .spec.replicas)"
  kn get deployment lab-ssa-app
  hn upgrade lab-ssa chart --reuse-values --force-conflicts --wait --timeout 3m
  kn get deployment lab-ssa-app
  managers deployment/lab-ssa-app
}

# Step 5: An object that already exists: refused, then adopted.
# Before creating an object, Helm checks whether it already exists; if it does, it must carry
# this release's markers (managed-by=Helm, release-name, release-namespace), otherwise the
# install stops with "invalid ownership metadata". A ConfigMap made with kubectl has none.
# --take-ownership skips that check, but it only concerns Helm's markers, not field ownership:
# kubectl apply made kubectl-client-side-apply the manager of .data.color, so Helm's
# server-side apply then stops on a conflict over that field, and the install is recorded as
# failed. --force-conflicts makes Helm the field's owner: the release now owns the object, its
# markers are stamped on and its data is replaced by the chart's. (upgrade --install upgrades
# the failed revision 1 to revision 2.)
adopt_existing() {
  step "Step 5: An object that already exists: refused, then adopted"
  show cat existing-configmap.yaml
  kc apply -f existing-configmap.yaml
  hn install lab-adopt chart --wait --timeout 3m || echo "(refused, as expected: invalid ownership metadata)"
  hn install lab-adopt chart --take-ownership --wait --timeout 3m \
    || echo "(failed, as expected: kubectl-client-side-apply owns .data.color)"
  managers configmap/lab-adopt-settings
  hn upgrade --install lab-adopt chart --take-ownership --force-conflicts --wait --timeout 3m
  hn history lab-adopt
  markers configmap/lab-adopt-settings
  kn get configmap lab-adopt-settings -o jsonpath='{.data.color}{"\n"}'
}

# Step 6: Move an object from one release to another.
# lab-mover-a renders the ConfigMap lab-shared-config with helm.sh/resource-policy: keep.
# lab-mover-b wants the same object and is refused: the markers name lab-mover-a. Dropping it
# from lab-mover-a (shared.enabled=false) would normally delete it; the keep policy leaves it
# in place, still marked as lab-mover-a's. lab-mover-b then takes it with --take-ownership,
# and the annotations name lab-mover-b. At no point was the object deleted.
move_object() {
  step "Step 6: Move an object from one release to another"
  hn install lab-mover-a chart --set shared.enabled=true --set shared.keep=true --wait --timeout 3m
  markers configmap/lab-shared-config
  hn install lab-mover-b chart --set shared.enabled=true --wait --timeout 3m \
    || echo "(refused, as expected: lab-shared-config belongs to lab-mover-a)"
  hn upgrade lab-mover-a chart --set shared.enabled=false --wait --timeout 3m
  kn get configmap lab-shared-config -o jsonpath='{.metadata.creationTimestamp} owner={.data.owner}{"\n"}'
  hn upgrade --install lab-mover-b chart --set shared.enabled=true --take-ownership --wait --timeout 3m
  markers configmap/lab-shared-config
  kn get configmap lab-shared-config -o jsonpath='{.metadata.creationTimestamp} owner={.data.owner}{"\n"}'
}

# Step 7: A release installed by Helm 3, upgraded by Helm 4.
# Helm 3 (here 3.22 in a container, with a kubeconfig holding only the kind-lab-k8s context)
# applies with client-side three-way merges: managedFields show helm with operation Update. Helm
# 4 reads the same release records. Its upgrade default --server-side=auto keeps the method the
# release was installed with, so the first upgrade is still client-side. --server-side=true
# switches the release to server-side apply (managers then show helm Apply); fields still
# recorded for the old Update entry can conflict, which --force-conflicts resolves.
helm3_release() {
  step "Step 7: A release installed by Helm 3, upgraded by Helm 4"
  echo "\$ kubectl config view --minify --flatten --context $CONTEXT > $H3_KUBECONFIG"
  (umask 077 && kubectl config view --minify --flatten --context "$CONTEXT" >"$H3_KUBECONFIG")
  helm3 version --short
  helm3 install lab-csa /chart --wait --timeout 3m
  hn list
  managers deployment/lab-csa-app
  hn upgrade lab-csa chart --set color=green --wait --timeout 3m
  managers deployment/lab-csa-app
  hn upgrade lab-csa chart --set color=red --server-side=true --wait --timeout 3m \
    || { echo "(conflict with the client-side fields; forcing)"; \
         hn upgrade lab-csa chart --set color=red --server-side=true --force-conflicts --wait --timeout 3m; }
  managers deployment/lab-csa-app
  hn history lab-csa
}

# Step 8: CRDs in crds/: installed once, never upgraded or deleted.
# lab-widgets ships the CRD widgets.lab.example.com in crds/ and a Widget in templates/. Helm
# creates the CRD before rendering the templates, only if it doesn't exist. A copy of the chart
# whose CRD adds a Color column is then upgraded: the CRD in the cluster doesn't change (Helm
# never updates crds/). Updating it is a separate, deliberate step (kubectl apply). Helm 4
# created the CRD with server-side apply, so its fields belong to the manager helm, and a plain
# 'kubectl apply --server-side' stops on a conflict over additionalPrinterColumns;
# --force-conflicts makes kubectl their owner. Uninstall deletes the Widget but leaves the CRD,
# so no one's custom resources vanish with a release.
crds_folder() {
  local copy="$WORK/crd-chart"
  step "Step 8: CRDs in crds/: installed once, never upgraded or deleted"
  hn install lab-widgets crd-chart --wait --timeout 3m
  kn get widgets
  show cp -r crd-chart "$copy"
  show sed -i 's/jsonPath: .spec.size$/jsonPath: .spec.size\n        - name: Color\n          type: string\n          jsonPath: .spec.color/' "$copy/crds/widgets.yaml"
  show sed -i 's/^                size:$/                color:\n                  type: string\n                size:/' "$copy/crds/widgets.yaml"
  hn upgrade lab-widgets "$copy" --wait --timeout 3m
  kc get crd widgets.lab.example.com -o jsonpath='{.spec.versions[0].additionalPrinterColumns[*].name}{"\n"}'
  managers_cluster crd/widgets.lab.example.com
  kc apply --server-side -f "$copy/crds/widgets.yaml" \
    || echo "(conflict, as expected: the field manager helm owns the CRD's fields)"
  kc apply --server-side --force-conflicts -f "$copy/crds/widgets.yaml"
  managers_cluster crd/widgets.lab.example.com
  kc get crd widgets.lab.example.com -o jsonpath='{.spec.versions[0].additionalPrinterColumns[*].name}{"\n"}'
  hn uninstall lab-widgets --wait
  kn get widgets
  kc get crd widgets.lab.example.com
}

# Step 9: CRDs as templates: upgraded, and deleted with the release.
# lab-gadgets ships the CRD gadgets.lab.example.com as a template, so it's an ordinary release
# object: an upgrade can change it (here a Priority column appears). A Gadget made with kubectl
# belongs to no release. Uninstalling lab-gadgets deletes the CRD, and Kubernetes deletes every
# Gadget with it, which is why most charts keep CRDs in crds/ or in a separate CRD chart.
crds_templates() {
  step "Step 9: CRDs as templates: upgraded, and deleted with the release"
  hn install lab-gadgets crd-template-chart --wait --timeout 3m
  kc wait --for=condition=Established crd/gadgets.lab.example.com --timeout=60s
  show cat gadget.yaml
  kc apply -f gadget.yaml
  kn get gadgets
  hn upgrade lab-gadgets crd-template-chart --set priorityColumn=true --wait --timeout 3m
  kn get gadgets
  hn uninstall lab-gadgets --wait
  kn get gadgets || echo "(gone, as expected: the CRD was deleted, and its Gadgets with it)"
}

# Step 10: Uninstall the remaining releases.
# lab-ssa, lab-adopt, lab-mover-a, lab-mover-b and lab-csa. lab-shared-config goes with
# lab-mover-b, which owns it now (its template has no keep policy). The adopted ConfigMap goes
# with lab-adopt. The CRD widgets.lab.example.com is still there until cleanup.
uninstall_releases() {
  step "Step 10: Uninstall the remaining releases"
  hn uninstall lab-ssa lab-adopt lab-mover-a lab-mover-b lab-csa --wait
  kn get configmaps,deployments
  kc get crd -l "$LAB_LABEL"
}

# Step 11: Clean up (uninstalls the releases, deletes the namespace, the CRDs and .helm/).
# Uninstalls each of the lab's releases by exact name if it is still there, deletes the
# namespace lab-helm-apply by its lab label, deletes the lab's CRDs by name (widgets survives
# uninstall by design), and removes .helm/ with the kubeconfig copy. Safe to run when none of
# it exists.
cleanup() {
  local rel
  step "Step 11: Clean up (uninstalls the releases, deletes the namespace $NAMESPACE, the CRDs and .helm/)"
  if cluster_exists; then
    for rel in "${RELEASES[@]}"; do
      if release_exists "$rel"; then
        hn uninstall "$rel" --wait
      fi
    done
    kc delete namespaces -l "$LAB_LABEL" --wait=true
    kc delete crd "${CRDS[@]}" --ignore-not-found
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
  install_ssa
  other_manager
  conflict
  adopt_existing
  move_object
  helm3_release
  crds_folder
  crds_templates
  uninstall_releases

  echo
  echo "Done. Run './run.sh cleanup' to delete the namespace $NAMESPACE, the CRD widgets.lab.example.com and the lab's Helm home .helm/."
}

main "$@"
