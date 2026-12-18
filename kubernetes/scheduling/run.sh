#!/usr/bin/env bash
# Scheduling - decide where pods run: node labels and selectors, node affinity, taints and
# tolerations, pod affinity and anti-affinity, topology spread, and priority with preemption.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    delete the namespace and the PriorityClasses, and undo the node changes (Step 12)
#
# Needs the cluster from ../cluster-setup. Every command is printed before it runs, and every
# kubectl command names the kind context explicitly, so it can never act on another cluster.
# Unlike most labs this one changes the worker nodes (labels, a taint, a cordon and an extended
# resource); cleanup undoes each of them.
set -euo pipefail

# ---- Configuration (keep in sync with README.md and the manifests) ----
CLUSTER_NAME="lab-k8s"
CONTEXT="kind-$CLUSTER_NAME"
NS="lab-scheduling"
WORKER1="$CLUSTER_NAME-worker"         # zone-a, disk=ssd, gets the extended resource
WORKER2="$CLUSTER_NAME-worker2"        # zone-b, dedicated=batch, tainted then cordoned
PREFIX="lab.example.com"               # prefix of every label, taint and resource the lab adds
SLOT="$PREFIX/slot"                    # the made-up extended resource of Step 11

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

# Run kubectl in the lab namespace: kn <kubectl arguments...>.
kn() { kc -n "$NS" "$@"; }

# Return success if the given command is on PATH.
have() { command -v "$1" >/dev/null 2>&1; }

# Return success if the kind cluster exists.
cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

# Show the lab's node labels, taints and cordon state for every node.
show_nodes() {
  kc get nodes -o custom-columns="NODE:.metadata.name,ZONE:.metadata.labels.lab\.example\.com/zone,DISK:.metadata.labels.lab\.example\.com/disk,DEDICATED:.metadata.labels.lab\.example\.com/dedicated,UNSCHEDULABLE:.spec.unschedulable,TAINTS:.spec.taints[*].key"
}

# Count the pods matching a label selector per node, Pending ones as "(Pending)":
# per_node <selector>.
per_node() {
  echo "\$ kubectl --context $CONTEXT -n $NS get pods -l $1 -o jsonpath='{range .items[*]}{.spec.nodeName}{\"\\n\"}{end}' | sort | uniq -c"
  kubectl --context "$CONTEXT" -n "$NS" get pods -l "$1" \
    -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | sed 's/^$/(Pending)/' | sort | uniq -c
}

# Print the scheduler's events for the first Pending pod matching a selector, which say why
# it doesn't fit: why_pending <selector>.
why_pending() {
  local pod
  pod=$(kubectl --context "$CONTEXT" -n "$NS" get pods -l "$1" --field-selector=status.phase=Pending -o name | head -n 1)
  if [[ -n "$pod" ]]; then
    kn events --for "$pod"
  else
    echo "No Pending pod with $1"
  fi
}

# Wait until a Deployment has the given number of Ready pods, without failing when some
# replicas are meant to stay Pending: wait_ready <deployment> <count>.
wait_ready() {
  local i ready
  for i in $(seq 1 60); do
    ready=$(kubectl --context "$CONTEXT" -n "$NS" get deployment "$1" -o jsonpath='{.status.readyReplicas}')
    [[ "${ready:-0}" -ge "$2" ]] && return 0
    sleep 2
  done
  echo "deployment/$1 has ${ready:-0} Ready pods, expected $2" >&2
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
# Stops if kind or kubectl is missing, if the cluster from the cluster-setup lab does not
# exist, or if kube-proxy or CoreDNS isn't ready. The lab needs both workers schedulable, so it
# also stops if one is cordoned (for example by an unfinished run of this lab: run cleanup).
check_cluster() {
  step "Step 1: Check the tools and the cluster"
  local tool node
  for tool in kind kubectl; do
    have "$tool" || { echo "$tool not found, install it first" >&2; exit 1; }
  done
  cluster_exists || { echo "cluster $CLUSTER_NAME not found, run ../cluster-setup/run.sh first" >&2; exit 1; }
  kc get nodes
  for node in "$WORKER1" "$WORKER2"; do
    if [[ "$(kubectl --context "$CONTEXT" get node "$node" -o jsonpath='{.spec.unschedulable}')" == "true" ]]; then
      echo "$node is cordoned; run './run.sh cleanup' (or kubectl uncordon $node) first" >&2
      exit 1
    fi
  done
  check_system_pods
}

# Step 2: Create the namespace and look at the nodes.
# What the scheduler works from: each node's labels (kind sets kubernetes.io/hostname, os and
# arch; clouds add topology.kubernetes.io/zone and instance types), its taints (the
# control-plane node has node-role.kubernetes.io/control-plane:NoSchedule, which is why no lab
# pod has ever run there) and its allocatable resources.
create_namespace() {
  step "Step 2: Create the namespace and look at the nodes"
  kc apply -f namespace.yaml
  kc get nodes -L kubernetes.io/hostname,kubernetes.io/os,kubernetes.io/arch
  kc get nodes -o custom-columns='NODE:.metadata.name,TAINTS:.spec.taints[*].key,EFFECTS:.spec.taints[*].effect,CPU:.status.allocatable.cpu,MEMORY:.status.allocatable.memory'
}

# Step 3: Label the workers.
# Labels are how nodes are told apart. The workers get made-up labels under lab.example.com/,
# as a cloud would label nodes by zone and hardware: lab-k8s-worker zone-a with an SSD,
# lab-k8s-worker2 zone-b and dedicated to batch work. Cleanup removes them.
label_nodes() {
  step "Step 3: Label the workers"
  kc label node "$WORKER1" "$PREFIX/zone=zone-a" "$PREFIX/disk=ssd" --overwrite
  kc label node "$WORKER2" "$PREFIX/zone=zone-b" "$PREFIX/dedicated=batch" --overwrite
  show_nodes
}

# Step 4: Choose nodes with nodeSelector.
# lab-ssd requires disk=ssd and lands on lab-k8s-worker. lab-gpu requires a label no node has
# and stays Pending; its FailedScheduling event counts the nodes and gives each one's reason
# (one has an untolerated taint, two don't match the selector). The pod waits there until a
# node with the label appears.
node_selector() {
  step "Step 4: Choose nodes with nodeSelector"
  show cat pod-node-selector.yaml
  kn apply -f pod-node-selector.yaml
  kn wait --for=condition=Ready pod/lab-ssd --timeout=120s
  sleep 3
  kn get pods lab-ssd lab-gpu -o wide
  kn events --for pod/lab-gpu
}

# Step 5: Require and prefer with node affinity.
# The required term allows only nodes in zone-a or zone-b (In); the preferred term adds
# weight 80 to nodes with disk=ssd, so lab-affinity goes to lab-k8s-worker. Preferences only
# change the score: if lab-k8s-worker were full, the pod would still run on worker2.
node_affinity() {
  step "Step 5: Require and prefer with node affinity"
  show cat pod-node-affinity.yaml
  kn apply -f pod-node-affinity.yaml
  kn wait --for=condition=Ready pod/lab-affinity --timeout=120s
  kn get pod lab-affinity -o wide
}

# Step 6: Dedicate a node with a taint, a toleration and affinity.
# The NoSchedule taint on lab-k8s-worker2 keeps every pod without a matching toleration off
# it, so all 4 lab-plain pods land on lab-k8s-worker. lab-batch tolerates the taint and
# requires the dedicated=batch label, so both its pods land on worker2. DaemonSet pods
# (kube-proxy, kindnet) tolerate every taint, so they keep running there.
taint_node() {
  step "Step 6: Dedicate a node with a taint, a toleration and affinity"
  kc taint node "$WORKER2" "$PREFIX/dedicated=batch:NoSchedule" --overwrite
  show_nodes
  show cat deploy-taints.yaml
  kn apply -f deploy-taints.yaml
  kn rollout status deployment/lab-plain --timeout=120s
  kn rollout status deployment/lab-batch --timeout=120s
  per_node app=lab-plain
  per_node app=lab-batch
}

# Step 7: Remove the taint: running pods stay where they are.
# The scheduler places a pod once; nothing moves it afterwards (the descheduler project does
# that, it isn't part of Kubernetes). So removing the taint leaves all lab-plain pods on
# lab-k8s-worker. Scaling up schedules new pods, and those go to worker2: the scheduler scores
# nodes, preferring the less loaded one and, by its default spreading, the one with fewer pods
# of the same Deployment.
remove_taint() {
  step "Step 7: Remove the taint: running pods stay where they are"
  kc taint node "$WORKER2" "$PREFIX/dedicated=batch:NoSchedule-"
  per_node app=lab-plain
  kn scale deployment/lab-plain --replicas=8
  kn rollout status deployment/lab-plain --timeout=120s
  per_node app=lab-plain
}

# Step 8: Keep replicas apart with pod anti-affinity.
# Required anti-affinity on kubernetes.io/hostname allows one lab-web pod per node: two run,
# the third stays Pending (the control-plane node is tainted). Switching to preferred starts a
# rolling update, and its first new pod stays Pending too: required anti-affinity is
# symmetric, so the old pods' rule keeps any pod labeled app=lab-web off their nodes ("didn't
# satisfy existing pods anti-affinity rules"), and the rollout can't progress. Scaling to 0 and
# back replaces every pod at once; with only the preferred rule left, the pods spread as far
# as they can and then double up, so all three run. Use required for replicas that must not
# share a failure (two database replicas), preferred for most apps.
anti_affinity() {
  step "Step 8: Keep replicas apart with pod anti-affinity"
  show cat deploy-anti-affinity.yaml
  kn apply -f deploy-anti-affinity.yaml
  wait_ready lab-web 2
  sleep 3
  per_node app=lab-web
  why_pending app=lab-web
  show cat deploy-anti-affinity-preferred.yaml
  kn apply -f deploy-anti-affinity-preferred.yaml
  sleep 5
  kn get pods -l app=lab-web -o wide
  echo "\$ kubectl --context $CONTEXT -n $NS get pods -l app=lab-web --field-selector=status.phase=Pending -o jsonpath='<name>: <PodScheduled message>'"
  kubectl --context "$CONTEXT" -n "$NS" get pods -l app=lab-web --field-selector=status.phase=Pending \
    -o jsonpath='{range .items[*]}{.metadata.name}: {.status.conditions[?(@.type=="PodScheduled")].message}{"\n"}{end}'
  kn scale deployment/lab-web --replicas=0
  kn wait --for=delete pod -l app=lab-web --timeout=60s
  kn scale deployment/lab-web --replicas=3
  kn rollout status deployment/lab-web --timeout=120s
  per_node app=lab-web
}

# Step 9: Keep pods together with pod affinity.
# lab-cache runs one pod; lab-app requires a node that runs a pod labeled app=lab-cache, so
# both lab-app pods follow it to the same node. Pod affinity and anti-affinity look at the
# labels of pods (in this namespace unless namespaces or namespaceSelector says otherwise),
# while node affinity looks at the labels of nodes.
pod_affinity() {
  step "Step 9: Keep pods together with pod affinity"
  show cat deploy-pod-affinity.yaml
  kn apply -f deploy-pod-affinity.yaml
  kn rollout status deployment/lab-cache --timeout=120s
  kn rollout status deployment/lab-app --timeout=120s
  kn get pods -l 'app in (lab-cache,lab-app)' -o wide
}

# Step 10: Spread pods over zones with a topology spread constraint.
# Four lab-spread pods go 2 to zone-a and 2 to zone-b (maxSkew 1). Then zone-b's node is
# cordoned (marked unschedulable, as before maintenance in lab 21) and the Deployment scaled to
# 6: zone-a may hold at most one more than zone-b's 2, so one new pod runs and one stays
# Pending rather than breaking the spread. Uncordoning lets it go to zone-b: 3 and 3.
topology_spread() {
  step "Step 10: Spread pods over zones with a topology spread constraint"
  show cat deploy-spread.yaml
  kn apply -f deploy-spread.yaml
  kn rollout status deployment/lab-spread --timeout=120s
  per_node app=lab-spread
  kc cordon "$WORKER2"
  kn scale deployment/lab-spread --replicas=6
  wait_ready lab-spread 5
  sleep 3
  per_node app=lab-spread
  why_pending app=lab-spread
  kc uncordon "$WORKER2"
  kn rollout status deployment/lab-spread --timeout=120s
  per_node app=lab-spread
}

# Step 11: Preempt low-priority pods with a PriorityClass.
# lab-k8s-worker advertises 2 units of the made-up extended resource lab.example.com/slot (a
# PATCH to the node's status, as a device plugin would do for GPUs), and the low-priority
# filler takes both. lab-polite outranks the filler but may not preempt, so it stays Pending.
# lab-urgent may: the scheduler evicts one filler pod and binds lab-urgent in its place, and
# the filler's replacement pod stays Pending, since it outranks nobody.
preemption() {
  step "Step 11: Preempt low-priority pods with a PriorityClass"
  local i slots=""
  kc patch node "$WORKER1" --subresource=status --type=json \
    -p "[{\"op\":\"add\",\"path\":\"/status/capacity/${PREFIX}~1slot\",\"value\":\"2\"}]"
  for i in $(seq 1 30); do
    slots=$(kubectl --context "$CONTEXT" get node "$WORKER1" -o jsonpath='{.status.allocatable.lab\.example\.com/slot}')
    [[ -n "$slots" ]] && break
    sleep 2
  done
  echo "Allocatable $SLOT on $WORKER1: ${slots:-none yet}"
  show cat priorityclasses.yaml
  kc apply -f priorityclasses.yaml
  kc get priorityclasses
  kn apply -f deploy-filler.yaml
  kn rollout status deployment/lab-filler --timeout=120s
  kn apply -f pod-polite.yaml
  sleep 5
  kn get pods -l app=lab-filler -o wide
  kn get pod lab-polite
  kn events --for pod/lab-polite
  show cat pod-urgent.yaml
  kn apply -f pod-urgent.yaml
  kn wait --for=condition=Ready pod/lab-urgent --timeout=120s
  kn get pods -o custom-columns='POD:.metadata.name,CLASS:.spec.priorityClassName,PRIORITY:.spec.priority,STATUS:.status.phase,NODE:.spec.nodeName' \
    -l 'app=lab-filler'
  kn get pods lab-polite lab-urgent \
    -o custom-columns='POD:.metadata.name,CLASS:.spec.priorityClassName,PRIORITY:.spec.priority,STATUS:.status.phase,NODE:.spec.nodeName'
  kn get events --field-selector reason=Preempted
}

# Step 12: Clean up (deletes everything the lab added).
# Deletes the namespace and the PriorityClasses, then undoes every node change: the extended
# resource, the cordon and the taint (each only if present) and the labels. Safe to run when
# nothing exists.
cleanup() {
  step "Step 12: Clean up (namespace $NS, PriorityClasses, node labels, taint, cordon, $SLOT)"
  if ! cluster_exists; then
    echo "Cluster $CLUSTER_NAME does not exist"
    return
  fi
  kc delete namespace "$NS" --ignore-not-found --wait=true
  kc delete priorityclass -l lab=scheduling --ignore-not-found
  if [[ -n "$(kubectl --context "$CONTEXT" get node "$WORKER1" -o jsonpath='{.status.capacity.lab\.example\.com/slot}')" ]]; then
    kc patch node "$WORKER1" --subresource=status --type=json \
      -p "[{\"op\":\"remove\",\"path\":\"/status/capacity/${PREFIX}~1slot\"}]"
  fi
  if [[ "$(kubectl --context "$CONTEXT" get node "$WORKER2" -o jsonpath='{.spec.unschedulable}')" == "true" ]]; then
    kc uncordon "$WORKER2"
  fi
  if kubectl --context "$CONTEXT" get node "$WORKER2" -o jsonpath='{.spec.taints[*].key}' | grep -qw "$PREFIX/dedicated"; then
    kc taint node "$WORKER2" "$PREFIX/dedicated-"
  fi
  # Removing a label a node doesn't have only prints a warning.
  kc label node "$WORKER1" "$WORKER2" "$PREFIX/zone-" "$PREFIX/disk-" "$PREFIX/dedicated-" || true
  show_nodes
}

# Parse flags, then either run cleanup or execute steps 1-11 in order.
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
  label_nodes
  node_selector
  node_affinity
  taint_node
  remove_taint
  anti_affinity
  pod_affinity
  topology_spread
  preemption

  echo
  echo "Done. Run './run.sh cleanup' to delete the namespace and undo the node changes."
}

main "$@"
