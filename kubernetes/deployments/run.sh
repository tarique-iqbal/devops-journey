#!/usr/bin/env bash
# Deployments - roll out new versions with no downtime, follow the history, and roll back.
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
NAMESPACE="lab-deployments"
IMAGE_V1="nginx:1.27"              # the image in the manifests
IMAGE_V2="nginx:1.28"              # the image rolled out in Step 5
IMAGE_BAD="nginx:1.99-no-such-tag" # an image that does not exist, for the failed rollout in Step 7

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

# Record why the Deployment changed; 'rollout history' shows it: change_cause <deployment> <text>.
change_cause() { kn annotate deployment "$1" kubernetes.io/change-cause="$2" --overwrite; }

# Show the image each ReplicaSet of a Deployment runs, with its counts: replicasets <app label>.
replicasets() {
  kn get rs -l app="$1" \
    -o custom-columns='NAME:.metadata.name,IMAGE:.spec.template.spec.containers[0].image,DESIRED:.spec.replicas,READY:.status.readyReplicas,REVISION:.metadata.annotations.deployment\.kubernetes\.io/revision'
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
# Everything in this lab goes into the namespace lab-deployments, so cleanup is one command
# and nothing collides with other labs.
create_namespace() {
  step "Step 2: Create the namespace $NAMESPACE"
  show cat namespace.yaml
  kc apply -f namespace.yaml
}

# Step 3: Create a Deployment.
# A Deployment does not create pods itself: it creates a ReplicaSet from its pod template, and
# the ReplicaSet creates the pods (lab 4). 'rollout status' waits until every replica is
# updated and available. The ReplicaSet's name is the Deployment's name plus a hash of the
# pod template, and the pods carry that hash as the label pod-template-hash, which keeps
# the pods of different versions apart.
create_deployment() {
  step "Step 3: Create a Deployment"
  show cat deployment.yaml
  kn apply -f deployment.yaml
  kn rollout status deployment/lab-web --timeout=180s
  kn get deployment,rs,pods -l app=lab-web
  kn get pods -l app=lab-web --show-labels
}

# Step 4: Follow the ownership chain.
# Each pod is owned by a ReplicaSet, and that ReplicaSet is owned by the Deployment, so the
# garbage collector removes all three levels when the Deployment is deleted. 'describe'
# shows the strategy and its settings, the current ReplicaSet (NewReplicaSet) and the
# events of the Deployment controller scaling ReplicaSets.
inspect_deployment() {
  step "Step 4: Follow the ownership chain"
  local pod rs
  pod=$(kubectl --context "$CONTEXT" -n "$NAMESPACE" get pods -l app=lab-web -o jsonpath='{.items[0].metadata.name}')
  rs=$(kubectl --context "$CONTEXT" -n "$NAMESPACE" get pod "$pod" -o jsonpath='{.metadata.ownerReferences[0].name}')
  kn get pod "$pod" -o jsonpath='{"pod "}{.metadata.name}{" is owned by "}{.metadata.ownerReferences[0].kind}{" "}{.metadata.ownerReferences[0].name}{"\n"}'
  kn get rs "$rs" -o jsonpath='{"rs  "}{.metadata.name}{" is owned by "}{.metadata.ownerReferences[0].kind}{" "}{.metadata.ownerReferences[0].name}{"\n"}'
  kn describe deployment lab-web
}

# Step 5: Roll out a new image.
# Changing anything in the pod template (here the image, with 'set image') starts a rollout.
# The Deployment creates a new ReplicaSet and moves pods over one at a time: with maxSurge 1
# and maxUnavailable 0 it adds one new pod, waits until it has been ready for minReadySeconds,
# then removes one old pod, and repeats. There are always at least four ready pods. The old
# ReplicaSet is kept, scaled to 0, so it can be rolled back to.
rolling_update() {
  step "Step 5: Roll out a new image ($IMAGE_V1 to $IMAGE_V2)"
  kn set image deployment/lab-web web="$IMAGE_V2"
  change_cause lab-web "Update to nginx 1.28"
  kn rollout status deployment/lab-web --timeout=180s
  replicasets lab-web
  kn get pods -l app=lab-web -o custom-columns='NAME:.metadata.name,IMAGE:.spec.containers[0].image,HASH:.metadata.labels.pod-template-hash'
}

# Step 6: Read the rollout history.
# Every pod template the Deployment has run is a revision, kept as a ReplicaSet (up to
# revisionHistoryLimit, 5 here). The CHANGE-CAUSE column comes from the
# kubernetes.io/change-cause annotation, which this lab sets after every change. --revision
# shows the full pod template of one revision.
rollout_history() {
  step "Step 6: Read the rollout history"
  kn rollout history deployment/lab-web
  kn rollout history deployment/lab-web --revision=1
  replicasets lab-web
}

# Step 7: Watch a rollout get stuck.
# An image tag that does not exist can never be pulled. The rollout creates one new pod,
# which stays in ErrImagePull or ImagePullBackOff, and because maxUnavailable is 0 it removes
# no old pod while waiting: all four old pods keep serving. After progressDeadlineSeconds
# (30 here) the Deployment's Progressing condition turns False with ProgressDeadlineExceeded
# and 'rollout status' exits with an error. Kubernetes does not roll back by itself.
failed_rollout() {
  step "Step 7: Watch a rollout get stuck ($IMAGE_BAD does not exist)"
  kn set image deployment/lab-web web="$IMAGE_BAD"
  change_cause lab-web "Update to a tag that does not exist"
  kn rollout status deployment/lab-web --timeout=60s || echo "(the rollout failed, as expected)"
  replicasets lab-web
  kn get pods -l app=lab-web
  kn get deployment lab-web -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
}

# Step 8: Roll back.
# 'rollout undo' sets the pod template back to the previous revision. It is an ordinary
# rollout in the other direction: the ReplicaSet of that revision is scaled up again and the
# broken one down to 0, and the revision is renumbered as the newest. --to-revision picks
# an older one, here revision 1 (nginx 1.27).
rollback() {
  step "Step 8: Roll back"
  kn rollout undo deployment/lab-web
  kn rollout status deployment/lab-web --timeout=180s
  kn rollout history deployment/lab-web
  kn rollout undo deployment/lab-web --to-revision=1 \
    || echo "(revision 1 is no longer in the history; run './run.sh cleanup' first for a fresh history)"
  kn rollout status deployment/lab-web --timeout=180s
  kn rollout history deployment/lab-web
  replicasets lab-web
}

# Step 9: Batch changes with pause and resume.
# Every change to the pod template normally starts its own rollout. 'rollout pause' stops the
# Deployment from acting on changes, so several can be made (here a new image and an
# environment variable) and then rolled out together as one revision after 'rollout resume'.
pause_and_resume() {
  step "Step 9: Batch changes with pause and resume"
  kn rollout pause deployment/lab-web
  kn set image deployment/lab-web web="$IMAGE_V2"
  kn set env deployment/lab-web GREETING=hello
  change_cause lab-web "nginx 1.28 and GREETING=hello, in one rollout"
  replicasets lab-web
  kn rollout resume deployment/lab-web
  kn rollout status deployment/lab-web --timeout=180s
  kn rollout history deployment/lab-web
}

# Step 10: Update with the Recreate strategy.
# With strategy Recreate the Deployment scales the old ReplicaSet to 0, waits until every old
# pod is gone, and only then scales up the new one. There is a short gap with no running pods,
# but two versions never run side by side, which some apps (for example ones holding an
# exclusive lock or migrating a database) need. Listing the pods every 2 seconds shows the
# old ones Terminating while no new ones exist yet.
recreate_strategy() {
  step "Step 10: Update with the Recreate strategy"
  show cat deployment-recreate.yaml
  kn apply -f deployment-recreate.yaml
  kn rollout status deployment/lab-recreate --timeout=180s
  kn set image deployment/lab-recreate web="$IMAGE_V2"
  local i
  for i in 1 2 3 4 5; do
    kn get pods -l app=lab-recreate -o custom-columns='NAME:.metadata.name,IMAGE:.spec.containers[0].image,PHASE:.status.phase,DELETING:.metadata.deletionTimestamp'
    sleep 2
  done
  kn rollout status deployment/lab-recreate --timeout=180s
  replicasets lab-recreate
}

# Step 11: Clean up (deletes the namespace).
# Deleting the namespace deletes the Deployments, their ReplicaSets and pods. The cluster
# stays for the next labs. Safe to run when the namespace or the cluster does not exist.
cleanup() {
  step "Step 11: Clean up (deletes the namespace $NAMESPACE)"
  if ! cluster_exists; then
    echo "Cluster $CLUSTER_NAME does not exist, nothing to clean up"
    return
  fi
  if namespace_exists; then
    kc delete namespace "$NAMESPACE" --wait=true
  else
    echo "Namespace $NAMESPACE does not exist"
  fi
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
  create_deployment
  inspect_deployment
  rolling_update
  rollout_history
  failed_rollout
  rollback
  pause_and_resume
  recreate_strategy

  echo
  echo "Done. Run './run.sh cleanup' to delete the namespace $NAMESPACE."
}

main "$@"
