#!/usr/bin/env bash
# Labels and namespaces - tag objects, select them by label, and split the cluster into namespaces.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    delete the lab's namespaces and context (Step 10)
#
# Needs the cluster from ../cluster-setup. Every command is printed before it runs, and every
# kubectl command names a context explicitly, so it can never act on another cluster.
set -euo pipefail

# ---- Configuration (keep in sync with README.md and the manifests) ----
CLUSTER_NAME="lab-k8s"
CONTEXT="kind-$CLUSTER_NAME"
NS_DEV="lab-labels-dev"
NS_PROD="lab-labels-prod"
LAB_SELECTOR="lab=labels-namespaces"   # label on both namespaces, used by cleanup
LAB_CONTEXT="lab-labels"               # extra context created in Step 8, default namespace NS_DEV

# Run from the lab directory so the manifests are found whatever the caller's directory is.
cd "$(dirname "${BASH_SOURCE[0]}")"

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

# Run kubectl against the lab cluster only: kc <kubectl arguments...>.
kc() { show kubectl --context "$CONTEXT" "$@"; }

# Run kubectl in the dev or the prod namespace.
kdev() { kc -n "$NS_DEV" "$@"; }
kprod() { kc -n "$NS_PROD" "$@"; }

# Return success if the given command is on PATH.
have() { command -v "$1" >/dev/null 2>&1; }

# Return success if the kind cluster exists.
cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

# Return success if the lab's extra kubectl context exists.
lab_context_exists() { kubectl config get-contexts -o name 2>/dev/null | grep -qx "$LAB_CONTEXT"; }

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
# Stops if kind or kubectl is missing, or if the cluster from the cluster-setup lab does not
# exist. Every later command passes --context kind-lab-k8s (or, in Step 8, the lab's own
# context for the same cluster), whatever your current kubectl context is.
# It also stops if kube-proxy or CoreDNS isn't ready, since every Service and DNS name in the
# labs depends on them.
check_cluster() {
  step "Step 1: Check the tools and the cluster"
  have kind || { echo "kind not found, install it first" >&2; exit 1; }
  have kubectl || { echo "kubectl not found, install it first" >&2; exit 1; }
  cluster_exists || { echo "cluster $CLUSTER_NAME not found, run ../cluster-setup/run.sh first" >&2; exit 1; }
  kc get nodes
  check_system_pods
}

# Step 2: Create two namespaces.
# A namespace is a named scope inside the cluster: names of pods, services and most other
# objects only have to be unique inside one namespace. A new cluster already has four
# (default, kube-system, kube-public, kube-node-lease). This lab adds one for dev and one for
# prod. Namespaces carry labels like any object: 'env' tells them apart, and 'lab' marks both
# as this lab's, so they can be listed and deleted with one selector.
create_namespaces() {
  step "Step 2: Create the namespaces $NS_DEV and $NS_PROD"
  show cat namespaces.yaml
  kc apply -f namespaces.yaml
  kc get namespaces
  kc get namespaces -l "$LAB_SELECTOR" --show-labels
}

# Step 3: Create labeled pods.
# Labels are key/value pairs in metadata.labels. They carry no meaning for Kubernetes itself;
# you choose the keys (app, tier, version here) to describe what an object is. Four pods go
# into dev and one into prod. They run the pause image, which does nothing, because only
# their labels matter in this lab. --show-labels lists all labels; -L turns chosen keys into
# columns.
create_pods() {
  step "Step 3: Create labeled pods"
  show cat pods-dev.yaml
  show cat pods-prod.yaml
  kc apply -f pods-dev.yaml
  kc apply -f pods-prod.yaml
  kdev wait --for=condition=Ready pod --all --timeout=120s
  kprod wait --for=condition=Ready pod --all --timeout=120s
  kdev get pods --show-labels
  kdev get pods -L app,tier,version
}

# Step 4: Select pods by label.
# -l takes a label selector. Equality selectors match a value (app=web) or exclude it
# (app!=web), and a comma means AND. Set-based selectors match one of several values
# (tier in (frontend,backend)), none of them (notin), or only check that a key exists (version)
# or is missing (!version). This is the same selector syntax Services, ReplicaSets and
# Deployments use to find their pods in later labs: they never refer to pods by name.
select_pods() {
  step "Step 4: Select pods by label"
  kdev get pods -l app=web -L version
  kdev get pods -l 'app!=web' -L app
  kdev get pods -l tier=backend,app=api
  kdev get pods -l 'version in (v1,v2)' -L version
  kdev get pods -l 'app notin (web,db)'
  kdev get pods -l version
  kdev get pods -l '!version'
  kdev get pods -l app=web -o name
}

# Step 5: Change labels on a running pod.
# Unlike most of a pod's spec, labels can change at any time, and selectors see the change
# immediately: promoting the canary from v2 to v1 removes it from the v2 selection. Changing
# a key that already has a value needs --overwrite, which guards against typos, and 'key-'
# removes a label. A later 'kubectl apply' resets the labels the manifest sets, since the
# file is the desired state.
change_labels() {
  step "Step 5: Change labels on a running pod"
  kdev get pods -l version=v2
  kdev label pod lab-web-canary version=v1 || echo "(refused: version already has a value, so --overwrite is needed)"
  kdev label pod lab-web-canary version=v1 --overwrite
  kdev get pods -l version=v2
  kdev label pod lab-db version=v1
  kdev get pods -L version
  kdev label pod lab-db version-
  kdev get pods -L version
}

# Step 6: Add annotations.
# Annotations are key/value pairs too, but for information you want to read, not select on:
# descriptions, owners, links, build IDs, or settings read by tools. They can be long and
# hold any text, but -l ignores them. kubectl itself stores the last applied manifest in the
# annotation kubectl.kubernetes.io/last-applied-configuration, which is how 'apply' works out
# what changed.
add_annotations() {
  step "Step 6: Add annotations"
  kdev annotate pod lab-web-canary description="Next release, testing with a little traffic" owner=team-web --overwrite
  kdev get pod lab-web-canary -o go-template='{{range $key, $value := .metadata.annotations}}{{$key}}{{"\n"}}{{end}}'
  kdev get pod lab-web-canary -o jsonpath='{.metadata.annotations.description}{"\n"}'
  kdev get pod lab-web -o jsonpath='{.metadata.annotations.description}{"\n"}'
  kdev get pods -l owner=team-web
}

# Step 7: See what namespaces scope.
# The two lab-web pods share a name but live in different namespaces, so they are different
# objects. Without -n, kubectl uses the context's default namespace, here 'default', which
# holds none of them. -A (--all-namespaces) searches everywhere, and a selector works across
# namespaces too. Some objects are not in any namespace at all: nodes, namespaces themselves,
# and other cluster-wide resources, which 'api-resources --namespaced=false' lists.
namespace_scope() {
  step "Step 7: See what namespaces scope"
  kdev get pod lab-web -L version
  kprod get pod lab-web -L version
  kc get pods
  kc get pods -A -l app=web
  kc get namespaces -l env=prod
  kc api-resources --namespaced=false
}

# Step 8: Give a context a default namespace.
# A kubectl context pairs a cluster, a user and an optional default namespace. This step adds
# a second context, lab-labels, for the same cluster and user as kind-lab-k8s but with
# lab-labels-dev as its namespace, so commands with it need no -n. It does not change your
# current context. (The more common way is 'kubectl config set-context --current
# --namespace=<ns>', which changes the default namespace of the context you are using.)
use_namespace_context() {
  step "Step 8: Give a context a default namespace"
  show kubectl config set-context "$LAB_CONTEXT" --cluster="$CONTEXT" --user="$CONTEXT" --namespace="$NS_DEV"
  show kubectl config get-contexts
  show kubectl --context "$LAB_CONTEXT" get pods
  show kubectl --context "$LAB_CONTEXT" -n "$NS_PROD" get pods
}

# Step 9: Delete pods by label.
# A selector works for any verb, not just get: one command deletes every backend pod in dev,
# however many there are. Run 'get' with the same selector first to see what will go. The
# frontend pods and the prod namespace are untouched.
delete_by_label() {
  step "Step 9: Delete pods by label"
  kdev get pods -l tier=backend
  kdev delete pods -l tier=backend
  kdev get pods --show-labels
}

# Step 10: Clean up (deletes the namespaces and the context).
# Deletes both namespaces with the label selector they share, which deletes every pod in
# them, and removes the lab-labels context from your kubeconfig. The cluster stays for the
# next labs. Safe to run when they do not exist.
cleanup() {
  step "Step 10: Clean up (deletes the namespaces $NS_DEV and $NS_PROD)"
  if cluster_exists; then
    kc get namespaces -l "$LAB_SELECTOR"
    kc delete namespaces -l "$LAB_SELECTOR" --wait=true
  else
    echo "Cluster $CLUSTER_NAME does not exist, no namespaces to delete"
  fi
  if lab_context_exists; then
    show kubectl config delete-context "$LAB_CONTEXT"
  else
    echo "Context $LAB_CONTEXT does not exist"
  fi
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
  create_namespaces
  create_pods
  select_pods
  change_labels
  add_annotations
  namespace_scope
  use_namespace_context
  delete_by_label

  echo
  echo "Done. Run './run.sh cleanup' to delete the namespaces $NS_DEV and $NS_PROD and the context $LAB_CONTEXT."
}

main "$@"
