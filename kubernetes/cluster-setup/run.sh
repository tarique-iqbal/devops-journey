#!/usr/bin/env bash
# Cluster setup - create the local kind cluster that every Kubernetes lab uses, and look inside it.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    delete the cluster (Step 8); the later labs need it, so run this last
#
# Every command is printed before it runs, so you can copy it and try it by hand.
# Every kubectl command names the kind context explicitly, so it can never act on another cluster.
set -euo pipefail

# ---- Configuration (keep in sync with README.md and kind-config.yaml) ----
CLUSTER_NAME="lab-k8s"
# kind names the kubectl context "kind-<cluster name>".
CONTEXT="kind-$CLUSTER_NAME"
CONFIG_FILE="kind-config.yaml"
# Namespace and pod for the smoke test in Step 7; both are removed again in that step.
NAMESPACE="lab-cluster-setup"
TEST_POD="lab-hello"
TEST_IMAGE="nginx:1.27"

# Run from the lab directory so kind-config.yaml is found whatever the caller's directory is.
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

# Return success if the given command is on PATH.
have() { command -v "$1" >/dev/null 2>&1; }

# Return success if the kind cluster exists.
cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

# Step 1: Check the tools.
# Stops if Docker, kind or kubectl is missing, or if the Docker daemon is not running:
# kind runs every Kubernetes node as a Docker container, so Docker must be up. It also
# prints your current kubectl context, because creating the cluster switches kubectl to
# the new one; the README shows how to switch back. Finally it checks the inotify limits:
# every node runs its own kubelet and containerd, which watch files through inotify, and
# with the default 128 instances (fewer still when another kind cluster is running) the
# kubelet can fail to start and kubeadm aborts with "The kubelet is not running". It only
# warns and prints the fix, since the commands need sudo.
check_tools() {
  step "Step 1: Check the tools"
  have docker || { echo "docker not found, install Docker first" >&2; exit 1; }
  have kind || { echo "kind not found, see https://kind.sigs.k8s.io/docs/user/quick-start/" >&2; exit 1; }
  have kubectl || { echo "kubectl not found, install it first" >&2; exit 1; }
  docker info >/dev/null 2>&1 || { echo "the Docker daemon is not running (or you lack permission to use it)" >&2; exit 1; }
  show kind version
  show kubectl version --client
  echo "Your current kubectl context (switch back to it later with 'kubectl config use-context <name>'):"
  kubectl config current-context 2>/dev/null || echo "(none)"
  check_inotify
}

# Warn if the inotify limits are below what kind recommends for a multi-node cluster.
check_inotify() {
  local instances watches
  instances=$(sysctl -n fs.inotify.max_user_instances)
  watches=$(sysctl -n fs.inotify.max_user_watches)
  echo "inotify limits: max_user_instances=$instances, max_user_watches=$watches"
  if (( instances < 512 || watches < 524288 )); then
    echo "WARNING: these are below what kind recommends (512 and 524288), so creating the" >&2
    echo "cluster may fail with 'The kubelet is not running'. Raise them first:" >&2
    echo "  sudo sysctl fs.inotify.max_user_instances=512 fs.inotify.max_user_watches=524288" >&2
    echo "See Troubleshooting in README.md to keep them after a reboot." >&2
  fi
}

# Step 2: Create the cluster.
# 'kind create cluster' starts one Docker container per node from kind-config.yaml (one
# control plane, two workers), runs kubeadm inside them to bootstrap Kubernetes, installs
# a CNI plugin (kindnet) and CoreDNS, and writes a kubeconfig entry for the cluster.
# '--wait' blocks until the control plane is ready. The first run pulls the node image
# (about 1 GB), so it takes a few minutes. Skipped if the cluster already exists.
create_cluster() {
  step "Step 2: Create the kind cluster $CLUSTER_NAME"
  if cluster_exists; then
    echo "Cluster $CLUSTER_NAME already exists"
  else
    show kind create cluster --name "$CLUSTER_NAME" --config "$CONFIG_FILE" --wait 120s
  fi
  show kind get clusters
}

# Step 3: Point kubectl at the cluster.
# kubectl reads ~/.kube/config, which holds clusters, users and contexts (a context pairs a
# cluster with a user and a default namespace). kind added the context kind-lab-k8s and
# made it current. 'cluster-info' shows the API server address: a port on localhost that
# Docker forwards to the control-plane container.
use_cluster() {
  step "Step 3: Point kubectl at the cluster"
  show kubectl config get-contexts
  show kubectl config use-context "$CONTEXT"
  kc cluster-info
}

# Step 4: Inspect the nodes.
# Waits until every node reports Ready, then lists them with their roles, Kubernetes
# version, internal IP and container runtime. The same nodes appear in 'docker ps' as
# containers, because in kind a node is a container; on a real cluster each would be a
# machine. 'describe node' shows capacity, conditions and the pods running there.
inspect_nodes() {
  step "Step 4: Inspect the nodes"
  kc wait --for=condition=Ready nodes --all --timeout=120s
  kc get nodes -o wide
  echo "The same nodes, seen as Docker containers:"
  show docker ps --filter "label=io.x-k8s.kind.cluster=$CLUSTER_NAME" --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"
  kc describe node "$CLUSTER_NAME-worker"
}

# Step 5: Look at the control plane.
# The kube-system namespace holds the cluster's own components. The API server, etcd, the
# scheduler and the controller manager run on the control-plane node as static pods:
# kubelet starts them from manifest files in /etc/kubernetes/manifests, not through the
# API. kube-proxy and kindnet run on every node (as DaemonSets), and CoreDNS provides
# service names inside the cluster.
inspect_control_plane() {
  step "Step 5: Look at the control plane"
  kc get pods -n kube-system -o wide
  echo "Static pod manifests on the control-plane node:"
  show docker exec "$CLUSTER_NAME-control-plane" ls /etc/kubernetes/manifests
  kc get daemonsets -n kube-system
}

# Step 6: Talk to the API.
# Everything in Kubernetes is an object behind the API server. 'api-resources' lists the
# kinds of object it serves, '/readyz' is the API server's own health check, and
# 'get namespaces' shows the namespaces a new cluster starts with. kubectl is just an
# API client: every command so far was an HTTPS request to the API server.
talk_to_api() {
  step "Step 6: Talk to the API"
  kc version
  kc get --raw '/readyz?verbose'
  kc api-resources --namespaced=true -o name
  kc get namespaces
}

# Step 7: Run a smoke-test pod.
# Proves the cluster can schedule and run a workload. A pod is created in its own
# namespace, the scheduler picks a worker for it, that worker's kubelet pulls the image and
# starts the container, and the pod becomes Ready. '-o wide' shows the node and the pod IP.
# The namespace is deleted at the end, which deletes the pod, so the cluster is left clean
# for the next labs.
smoke_test() {
  step "Step 7: Run a smoke-test pod"
  if ! kubectl --context "$CONTEXT" get namespace "$NAMESPACE" >/dev/null 2>&1; then
    kc create namespace "$NAMESPACE"
  fi
  if ! kubectl --context "$CONTEXT" -n "$NAMESPACE" get pod "$TEST_POD" >/dev/null 2>&1; then
    kc run "$TEST_POD" -n "$NAMESPACE" --image="$TEST_IMAGE" --restart=Never
  fi
  kc wait -n "$NAMESPACE" --for=condition=Ready "pod/$TEST_POD" --timeout=120s
  kc get pod "$TEST_POD" -n "$NAMESPACE" -o wide
  kc get events -n "$NAMESPACE" --sort-by=.lastTimestamp
  echo "Removing the smoke test:"
  kc delete namespace "$NAMESPACE" --wait=true
}

# Step 8: Clean up (deletes the cluster).
# 'kind delete cluster' removes the node containers and the cluster's kubeconfig entry. Every
# later Kubernetes lab uses this cluster, so run this only when you are done with them all;
# re-running this lab recreates it. Safe to run when the cluster does not exist.
cleanup() {
  step "Step 8: Clean up (deletes the cluster)"
  if cluster_exists; then
    show kind delete cluster --name "$CLUSTER_NAME"
  else
    echo "Cluster $CLUSTER_NAME does not exist"
  fi
  show kind get clusters
  echo "Your kubectl context is now:"
  kubectl config current-context 2>/dev/null || echo "(none: pick one with 'kubectl config use-context <name>')"
}

# Parse flags, then either run cleanup or execute steps 1-7 in order.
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

  check_tools
  create_cluster
  use_cluster
  inspect_nodes
  inspect_control_plane
  talk_to_api
  smoke_test

  echo
  echo "Done. The cluster $CLUSTER_NAME stays running for the next labs."
  echo "Run './run.sh cleanup' only when you are finished with all of them."
}

main "$@"
