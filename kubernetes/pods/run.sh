#!/usr/bin/env bash
# Pods - create, inspect, debug and delete the smallest unit Kubernetes runs.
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
NAMESPACE="lab-pods"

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
# answers 'get nodes' here, whatever your current kubectl context is.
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
# Everything in this lab goes into the namespace lab-pods, so cleanup is one command and
# nothing collides with other labs. The namespace comes from a manifest like every other
# object here: 'kubectl apply' creates it, or does nothing if it already exists.
create_namespace() {
  step "Step 2: Create the namespace $NAMESPACE"
  show cat namespace.yaml
  kc apply -f namespace.yaml
}

# Step 3: Create a pod from a manifest.
# A manifest is the desired state written as YAML: apiVersion and kind say what the object is,
# metadata names and labels it, and spec describes the containers. 'kubectl apply' sends it to
# the API server, which stores it; the scheduler then picks a node, and that node's kubelet
# pulls the image and starts the container. The pod goes Pending, then ContainerCreating,
# then Running, and the events show each of those steps.
create_pod() {
  step "Step 3: Create a pod from a manifest"
  show cat pod-web.yaml
  kn apply -f pod-web.yaml
  kn get pod lab-web
  kn wait --for=condition=Ready pod/lab-web --timeout=120s
  kn get pod lab-web -o wide
  kn get events --field-selector involvedObject.name=lab-web --sort-by=.lastTimestamp
}

# Step 4: Inspect the pod.
# 'describe' gives the human summary: node, IP, container state, conditions and events.
# The pod object itself has a spec (what you asked for) and a status (what is true now), and
# jsonpath picks single fields out of it. The conditions (PodScheduled, Initialized,
# ContainersReady, Ready) record each stage the pod passed.
inspect_pod() {
  step "Step 4: Inspect the pod"
  kn describe pod lab-web
  kn get pod lab-web -o jsonpath='{"phase: "}{.status.phase}{"\nnode:  "}{.spec.nodeName}{"\npodIP: "}{.status.podIP}{"\n"}'
  kn get pod lab-web -o jsonpath='{range .status.conditions[*]}{.type}={.status}{"\n"}{end}'
}

# Step 5: Run commands in the pod and read its logs.
# 'kubectl exec' runs a command inside a running container, here a request from nginx to
# itself on localhost. 'kubectl logs' shows what the container wrote to stdout and stderr,
# which is where nginx writes its access log, so the request appears there. These two
# commands are most of everyday pod debugging.
exec_and_logs() {
  step "Step 5: Run commands in the pod and read its logs"
  kn exec lab-web -- hostname
  kn exec lab-web -- curl -s -o /dev/null -w "HTTP %{http_code}\n" http://localhost/
  kn logs lab-web --tail=5
}

# Step 6: See the restart policies at work.
# restartPolicy decides what kubelet does when a container exits. The one-shot pod uses Never
# and exits 0, so it ends as Completed. The crashing pod uses Always (the default) and exits
# 1, so kubelet restarts it with a growing delay (10s, 20s, 40s ... up to 5 minutes), and
# the pod shows Error or CrashLoopBackOff with a rising RESTARTS count. 'logs --previous'
# shows the output of the container that just died, which is where the reason usually is.
restart_policies() {
  step "Step 6: See the restart policies at work"
  show cat pod-oneshot.yaml
  show cat pod-crash.yaml
  kn apply -f pod-oneshot.yaml
  kn apply -f pod-crash.yaml
  kn wait --for=jsonpath='{.status.phase}'=Succeeded pod/lab-oneshot --timeout=120s
  kn logs lab-oneshot
  echo "Waiting 30 seconds so the crashing pod restarts a few times..."
  sleep 30
  kn get pods lab-oneshot lab-crash
  kn logs lab-crash --previous || echo "(no previous container yet, run 'kubectl logs lab-crash --previous' again in a moment)"
  kn get pod lab-crash -o jsonpath='{"last exit code: "}{.status.containerStatuses[0].lastState.terminated.exitCode}{"\n"}'
}

# Step 7: Run two containers in one pod.
# A pod can hold several containers that are scheduled together on one node and share its
# network namespace (they reach each other on localhost) and its volumes. Here a sidecar
# rewrites index.html every 5 seconds in a shared emptyDir volume and nginx serves it. READY
# shows 2/2, and '-c' picks the container for exec and logs.
multi_container() {
  step "Step 7: Run two containers in one pod"
  show cat pod-sidecar.yaml
  kn apply -f pod-sidecar.yaml
  kn wait --for=condition=Ready pod/lab-sidecar --timeout=120s
  kn get pod lab-sidecar
  kn exec lab-sidecar -c web -- curl -s http://localhost/
  echo "Waiting 6 seconds for the sidecar to rewrite the page..."
  sleep 6
  kn exec lab-sidecar -c web -- curl -s http://localhost/
  kn get pod lab-sidecar -o jsonpath='{range .spec.containers[*]}{.name}{"  "}{.image}{"\n"}{end}'
}

# Step 8: Prepare a pod with an init container.
# Init containers run one after another, each to completion, before any main container
# starts. Here one writes the page nginx will serve and then exits. Right after 'apply' the
# pod shows Init:0/1; once the init container has finished, nginx starts and serves the
# prepared page. Init containers are for set-up work: waiting for a dependency, fetching
# config, running a migration.
init_container() {
  step "Step 8: Prepare a pod with an init container"
  show cat pod-init.yaml
  kn apply -f pod-init.yaml
  kn get pod lab-init
  kn wait --for=condition=Ready pod/lab-init --timeout=120s
  kn get pod lab-init
  kn logs lab-init -c prepare
  kn exec lab-init -c web -- curl -s http://localhost/
}

# Step 9: Run lifecycle hooks.
# A postStart hook runs right after the container starts (alongside its main process), and a
# preStop hook runs when the pod is asked to stop, before kubelet sends SIGTERM. Both hooks
# here write to the main process's stdout, so they appear in the logs. 'logs -f' is started
# in the background before the delete, so you see the shutdown order: preStop drains for 3
# seconds, then the app receives SIGTERM and exits within the 15-second grace period.
lifecycle_hooks() {
  step "Step 9: Run lifecycle hooks"
  show cat pod-hooks.yaml
  kn apply -f pod-hooks.yaml
  kn wait --for=condition=Ready pod/lab-hooks --timeout=120s
  kn logs lab-hooks
  echo "Following the logs while the pod is deleted:"
  show kubectl --context "$CONTEXT" -n "$NAMESPACE" logs -f lab-hooks &
  local logs_pid=$!
  sleep 1
  kn delete pod lab-hooks
  wait "$logs_pid" || true
}

# Step 10: Delete a pod and see that nothing brings it back.
# 'kubectl delete' asks the pod to stop: kubelet sends SIGTERM, waits up to the grace period
# (30 seconds by default) and then kills the containers. A pod created directly is not
# managed by anything, so once deleted it is gone for good. Keeping a set of pods running
# is the job of a controller such as a ReplicaSet, the topic of lab 4.
delete_pod() {
  step "Step 10: Delete a pod and see that nothing brings it back"
  kn get pods
  kn delete pod lab-web
  kn get pods
}

# Step 11: Clean up (deletes the namespace).
# Deleting the namespace deletes every pod in it. The cluster itself stays for the next
# labs. Safe to run when the namespace or the cluster does not exist.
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
  create_pod
  inspect_pod
  exec_and_logs
  restart_policies
  multi_container
  init_container
  lifecycle_hooks
  delete_pod

  echo
  echo "Done. Run './run.sh cleanup' to delete the namespace $NAMESPACE."
}

main "$@"
