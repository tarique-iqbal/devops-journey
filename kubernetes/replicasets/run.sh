#!/usr/bin/env bash
# ReplicaSets - keep a set of identical pods running, and see how Kubernetes tracks who owns what.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    delete the lab's namespace (Step 11)
#
# Needs the cluster from ../cluster-setup. Every command is printed before it runs, and every
# kubectl command names the kind context explicitly, so it can never act on another cluster.
set -euo pipefail

# ---- Configuration (keep in sync with README.md and the manifests) ----
CLUSTER_NAME="lab-k8s"
CONTEXT="kind-$CLUSTER_NAME"
NAMESPACE="lab-replicasets"
FINALIZER="lab.example.com/hold"   # the made-up finalizer used in Step 10

# Pod columns that show which pods the ReplicaSet owns: name, app label, owner and phase.
OWNER_COLUMNS='NAME:.metadata.name,APP:.metadata.labels.app,OWNER:.metadata.ownerReferences[*].name,PHASE:.status.phase'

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

# Run kubectl in the lab's namespace: kn <kubectl arguments...>.
kn() { kc -n "$NAMESPACE" "$@"; }

# Return success if the given command is on PATH.
have() { command -v "$1" >/dev/null 2>&1; }

# Return success if the kind cluster exists.
cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

# Return success if the lab's namespace exists.
namespace_exists() { kubectl --context "$CONTEXT" get namespace "$NAMESPACE" >/dev/null 2>&1; }

# Print the name of the first pod with the label app=lab-web (used to pick a pod to act on).
first_pod() {
  kubectl --context "$CONTEXT" -n "$NAMESPACE" get pods -l app=lab-web \
    -o jsonpath='{.items[0].metadata.name}'
}

# List the pods with their owner, so adoption and release are visible.
owners() { kn get pods -o custom-columns="$OWNER_COLUMNS"; }

# Wait until the ReplicaSet reports the given number of ready pods: wait_ready <count>.
# The short sleep gives the controller time to notice a change before its old status is read.
wait_ready() {
  sleep 2
  kn wait --for=jsonpath='{.status.readyReplicas}'="$1" rs/lab-web --timeout=120s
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
# Stops if kind or kubectl is missing, or if the cluster from the cluster-setup lab does not
# exist. Every later command passes --context kind-lab-k8s, so it is the lab cluster that
# answers, whatever your current kubectl context is.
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

# Step 2: Create the lab's namespace.
# Everything in this lab goes into the namespace lab-replicasets, so cleanup is one command
# and nothing collides with other labs.
create_namespace() {
  step "Step 2: Create the namespace $NAMESPACE"
  show cat namespace.yaml
  kc apply -f namespace.yaml
}

# Step 3: Create a ReplicaSet.
# A ReplicaSet holds a desired number of replicas, a label selector and a pod template. Its
# controller, running in kube-controller-manager, counts the pods that match the selector
# and creates pods from the template until the count matches. The pods get the ReplicaSet's
# name plus a random suffix, and the scheduler spreads them over the two workers.
create_replicaset() {
  step "Step 3: Create a ReplicaSet with three pods"
  show cat replicaset.yaml
  kn apply -f replicaset.yaml
  wait_ready 3
  kn get rs lab-web -o wide
  kn get pods -l app=lab-web -o wide
  kn describe rs lab-web
}

# Step 4: Read the owner references.
# Every pod the ReplicaSet created carries metadata.ownerReferences, which names the owner
# by kind, name and UID, with controller=true marking the one controller that manages it.
# The UID matches the ReplicaSet's own, so a new ReplicaSet with the same name is not the
# owner. Owner references are how Kubernetes knows what to delete with what (Step 9).
owner_references() {
  step "Step 4: Read the owner references"
  local pod
  pod=$(first_pod)
  kn get pod "$pod" -o jsonpath='{range .metadata.ownerReferences[*]}kind={.kind} name={.name} controller={.controller} uid={.uid}{"\n"}{end}'
  kn get rs lab-web -o jsonpath='{"ReplicaSet uid="}{.metadata.uid}{"\n"}'
  owners
}

# Step 5: Delete a pod and watch it come back.
# This is the reconcile loop: the controller compares desired state (3 replicas) with actual
# state (2 running pods) and acts to close the gap. The deleted pod is not restarted; a new
# pod with a new name and IP takes its place. Compare with lab 2, where a deleted bare pod
# stayed gone. The ReplicaSet's events record each pod it created.
self_heal() {
  step "Step 5: Delete a pod and watch it come back"
  local pod
  pod=$(first_pod)
  kn delete pod "$pod" --wait=false
  kn get pods -l app=lab-web
  wait_ready 3
  kn get pods -l app=lab-web
  kn get events --field-selector involvedObject.kind=ReplicaSet,involvedObject.name=lab-web --sort-by=.lastTimestamp
}

# Step 6: Scale the ReplicaSet.
# 'kubectl scale' changes spec.replicas, and the controller creates or deletes pods to match.
# On scale-down it deletes the pods it ranks least useful first: not yet scheduled, not ready,
# then the newest. 'scale' is an imperative change: applying the manifest again sets
# replicas back to 3, because the file is the desired state.
scale_replicaset() {
  step "Step 6: Scale the ReplicaSet"
  kn scale rs lab-web --replicas=5
  wait_ready 5
  kn get pods -l app=lab-web
  kn scale rs lab-web --replicas=2
  wait_ready 2
  kn get pods -l app=lab-web
  kn apply -f replicaset.yaml
  wait_ready 3
  kn get rs lab-web
}

# Step 7: Release a pod by changing its label.
# A ReplicaSet owns exactly the pods its selector matches. Changing one pod's app label to
# lab-debug takes it out of the selection: the controller removes its owner reference
# (releases it) and creates a replacement to get back to 3. The released pod keeps running
# as a bare pod, which is a common way to take a misbehaving pod aside for debugging without
# reducing capacity.
release_pod() {
  step "Step 7: Release a pod by changing its label"
  local pod
  pod=$(first_pod)
  kn label pod "$pod" app=lab-debug --overwrite
  wait_ready 3
  owners
}

# Step 8: Let the ReplicaSet adopt a bare pod.
# The bare pod lab-stray has no owner but carries app=lab-web, so the controller adopts it:
# it adds itself as the pod's owner. Now four pods match where three are wanted, so it deletes
# one, usually the youngest, which may be lab-stray itself. Adoption is why two controllers,
# or a controller and your own pods, must never share a selector.
adopt_pod() {
  step "Step 8: Let the ReplicaSet adopt a bare pod"
  show cat pod-stray.yaml
  kn apply -f pod-stray.yaml
  sleep 3
  owners
  kn wait --for=jsonpath='{.status.replicas}'=3 rs/lab-web --timeout=60s
  kn get pods -l app=lab-web
}

# Step 9: See garbage collection follow the owner references.
# Deleting an owner normally deletes its dependents too: the garbage collector in
# kube-controller-manager finds every object whose owner reference points at the deleted
# UID. --cascade=orphan deletes only the ReplicaSet and strips the pods' owner references,
# so they keep running. Applying the ReplicaSet again creates a new one (new UID) that adopts
# those same pods instead of creating new ones. --cascade=foreground then deletes the pods
# first and the ReplicaSet last. The released lab-debug pod has no owner, so it survives.
garbage_collection() {
  step "Step 9: See garbage collection follow the owner references"
  kn delete rs lab-web --cascade=orphan
  kn get rs
  owners
  kn apply -f replicaset.yaml
  sleep 3
  owners
  kn delete rs lab-web --cascade=foreground
  kn get rs
  owners
}

# Step 10: Hold a deletion with a finalizer.
# A finalizer is a key in metadata.finalizers. While any is present, a delete only sets
# deletionTimestamp and the object stays, shown as Terminating, until whoever owns the
# finalizer does its clean-up work and removes the key. Kubernetes uses them to protect
# volumes still in use and to run foreground deletion; operators use them to clean up outside
# resources (lab 23). Here the finalizer is made up, so you remove it by hand.
finalizers() {
  step "Step 10: Hold a deletion with a finalizer"
  local pod
  pod=$(kubectl --context "$CONTEXT" -n "$NAMESPACE" get pods -l app=lab-debug -o jsonpath='{.items[0].metadata.name}')
  kn patch pod "$pod" --type=merge -p "{\"metadata\":{\"finalizers\":[\"$FINALIZER\"]}}"
  kn delete pod "$pod" --wait=false
  sleep 5
  kn get pod "$pod"
  kn get pod "$pod" -o jsonpath='{"deletionTimestamp: "}{.metadata.deletionTimestamp}{"\nfinalizers: "}{.metadata.finalizers}{"\n"}'
  kn patch pod "$pod" --type=merge -p '{"metadata":{"finalizers":null}}'
  kn wait --for=delete pod/"$pod" --timeout=60s
  kn get pods
}

# Step 11: Clean up (deletes the namespace).
# First removes any finalizers left on the lab's pods (for example if Step 10 was interrupted),
# since a pod held by a finalizer would keep the namespace in Terminating forever. Then
# deleting the namespace deletes everything in it. The cluster stays for the next labs.
# Safe to run when the namespace or the cluster does not exist.
cleanup() {
  step "Step 11: Clean up (deletes the namespace $NAMESPACE)"
  if ! cluster_exists; then
    echo "Cluster $CLUSTER_NAME does not exist, nothing to clean up"
    return
  fi
  if ! namespace_exists; then
    echo "Namespace $NAMESPACE does not exist"
    return
  fi
  local pod
  for pod in $(kubectl --context "$CONTEXT" -n "$NAMESPACE" get pods \
      -o jsonpath='{range .items[?(@.metadata.finalizers)]}{.metadata.name}{" "}{end}'); do
    kn patch pod "$pod" --type=merge -p '{"metadata":{"finalizers":null}}'
  done
  kc delete namespace "$NAMESPACE" --wait=true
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
  create_namespace
  create_replicaset
  owner_references
  self_heal
  scale_replicaset
  release_pod
  adopt_pod
  garbage_collection
  finalizers

  echo
  echo "Done. Run './run.sh cleanup' to delete the namespace $NAMESPACE."
}

main "$@"
