#!/usr/bin/env bash
# Persistence - which data in a pod survives what: emptyDir, static and dynamic volumes.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    delete the namespace, the static PV and its directory on the node (Step 12)
#
# Needs the cluster from ../cluster-setup. Every command is printed before it runs, and every
# kubectl command names the kind context explicitly, so it can never act on another cluster.
set -euo pipefail

# ---- Configuration (keep in sync with README.md and the manifests) ----
CLUSTER_NAME="lab-k8s"
CONTEXT="kind-$CLUSTER_NAME"
NAMESPACE="lab-persistence"
STATIC_PV="lab-static-pv"
STATIC_NODE="lab-k8s-worker"                 # in pv-static.yaml (nodeAffinity)
STATIC_DIR="/var/lab-persistence-static"     # in pv-static.yaml (hostPath)
PROVISIONER_DIR="/var/local-path-provisioner"  # where kind's local-path provisioner puts volumes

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

# Run a shell command in a pod's container: in_pod <pod> <container> '<command>'.
in_pod() { kn exec "$1" -c "$2" -- sh -c "$3"; }

# Run a shell command on a kind node, which is a Docker container: on_node <node> '<command>'.
on_node() { show docker exec "$1" sh -c "$2"; }

# Read one field of a lab object without printing the command: field <kind/name> <jsonpath>.
field() { kubectl --context "$CONTEXT" -n "$NAMESPACE" get "$1" -o jsonpath="$2"; }

# Show the events of one object in the lab's namespace: events_for <name>.
events_for() { kn get events --field-selector "involvedObject.name=$1" --sort-by=.lastTimestamp; }

# Delete a pod, if it exists, and wait until it is gone: remove_pod <pod>.
remove_pod() { kn delete pod "$1" --ignore-not-found --wait=true; }

# Return success if the given command is on PATH.
have() { command -v "$1" >/dev/null 2>&1; }

# Return success if the kind cluster exists.
cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

# Return success if the lab's namespace exists.
namespace_exists() { kubectl --context "$CONTEXT" get namespace "$NAMESPACE" >/dev/null 2>&1; }

# Stop if kube-proxy or CoreDNS isn't fully ready. This lab uses neither directly, but a broken
# kube-proxy is the sign of the host problem that also breaks other pods (see Troubleshooting).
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
# Stops if kind, kubectl or docker is missing, or if the cluster from the cluster-setup lab
# does not exist. docker is used to look at the volumes' directories on the nodes. Also shows
# the cluster's StorageClasses: kind comes with one, 'standard', marked default.
check_cluster() {
  step "Step 1: Check the tools and the cluster"
  have kind || { echo "kind not found, install it first" >&2; exit 1; }
  have kubectl || { echo "kubectl not found, install it first" >&2; exit 1; }
  have docker || { echo "docker not found, install it first" >&2; exit 1; }
  cluster_exists || { echo "cluster $CLUSTER_NAME not found, run ../cluster-setup/run.sh first" >&2; exit 1; }
  kc get nodes
  check_system_pods
  kc get storageclass
}

# Step 2: Create the lab's namespace.
# Every claim and pod in this lab goes into lab-persistence. PersistentVolumes are
# cluster-scoped, like nodes, so they live outside any namespace.
create_namespace() {
  step "Step 2: Create the namespace $NAMESPACE"
  show cat namespace.yaml
  kc apply -f namespace.yaml
}

# Step 3: Share an emptyDir between two containers.
# An emptyDir is created empty when the pod starts on a node and is shared by the pod's
# containers. On disk it is a directory under the pod's folder in /var/lib/kubelet on the node.
# With medium Memory it is a tmpfs in RAM instead, faster and counted as the pod's memory.
emptydir_shared() {
  step "Step 3: Share an emptyDir between two containers"
  show cat pod-emptydir.yaml
  kn apply -f pod-emptydir.yaml
  kn wait --for=condition=Ready pod/lab-cache --timeout=120s
  sleep 4
  echo "The writer writes, the reader reads the same file:"
  in_pod lab-cache reader "cat /cache/log.txt"
  in_pod lab-cache writer "df -h /cache /scratch"
  local uid node
  uid=$(field pod/lab-cache '{.metadata.uid}')
  node=$(field pod/lab-cache '{.spec.nodeName}')
  echo "The volume on the node $node:"
  on_node "$node" "ls -l /var/lib/kubelet/pods/$uid/volumes/kubernetes.io~empty-dir/"
}

# Step 4: Restart a container: the emptyDir stays, the container's own files go.
# The writer writes a note to /tmp, which is in its container filesystem, then creates
# /tmp/crash so its loop exits with an error. The kubelet restarts the container from the image:
# /tmp starts clean, but the emptyDir belongs to the pod, so the log keeps its lines.
container_restart() {
  step "Step 4: Restart a container: the emptyDir stays, the container's own files go"
  in_pod lab-cache writer "echo 'written before the restart' > /tmp/note; wc -l /cache/log.txt; touch /tmp/crash"
  local i restarts=0
  for i in $(seq 1 30); do
    restarts=$(field pod/lab-cache '{.status.containerStatuses[?(@.name=="writer")].restartCount}')
    [[ "${restarts:-0}" -ge 1 ]] && break
    sleep 2
  done
  kn wait --for=condition=Ready pod/lab-cache --timeout=60s
  kn get pod lab-cache
  in_pod lab-cache writer "wc -l /cache/log.txt; cat /tmp/note 2>&1 || true"
}

# Step 5: Delete the pod: the emptyDir goes with it.
# An emptyDir lives exactly as long as its pod. Delete the pod and create it again from the
# same manifest, and it gets a new, empty volume, even if it lands on the same node.
pod_delete_emptydir() {
  step "Step 5: Delete the pod: the emptyDir goes with it"
  in_pod lab-cache reader "wc -l /cache/log.txt"
  remove_pod lab-cache
  kn apply -f pod-emptydir.yaml
  kn wait --for=condition=Ready pod/lab-cache --timeout=120s
  in_pod lab-cache reader "wc -l /cache/log.txt"
  remove_pod lab-cache
}

# Step 6: Provision a volume by hand and claim it (static provisioning).
# An administrator creates a PersistentVolume (PV): real storage with a size, access modes and
# a reclaim policy. It starts Available. A PersistentVolumeClaim (PVC) asks for storage by size,
# access mode and class; Kubernetes binds it to a matching PV, one to one, and both turn Bound.
# The pod names only the claim. This PV is a directory on lab-k8s-worker, and its nodeAffinity
# makes the scheduler put the pod there.
static_volume() {
  step "Step 6: Provision a volume by hand and claim it (static provisioning)"
  show cat pv-static.yaml
  kc apply -f pv-static.yaml
  kc get pv "$STATIC_PV"
  show cat pvc-static.yaml
  kn apply -f pvc-static.yaml
  kn wait --for=jsonpath='{.status.phase}'=Bound pvc/lab-static-claim --timeout=60s
  kn get pvc lab-static-claim
  kc get pv "$STATIC_PV" -o jsonpath='{.status.phase}: claimed by {.spec.claimRef.namespace}/{.spec.claimRef.name}{"\n"}'
  kn apply -f pod-static.yaml
  kn wait --for=condition=Ready pod/lab-static-user --timeout=120s
  in_pod lab-static-user app "echo 'written by the first pod' > /data/hello.txt; ls -l /data"
  on_node "$STATIC_NODE" "ls -l $STATIC_DIR"
}

# Step 7: Delete the pod and read the data back.
# The volume and the claim don't belong to the pod, so a new pod using the same claim finds
# the file. The PV's nodeAffinity sends it to the same node, where the directory is.
pod_delete_static() {
  step "Step 7: Delete the pod and read the data back"
  remove_pod lab-static-user
  kn apply -f pod-static.yaml
  kn wait --for=condition=Ready pod/lab-static-user --timeout=120s
  kn get pod lab-static-user -o wide
  in_pod lab-static-user app "cat /data/hello.txt"
}

# Step 8: Delete the claim: protection, Released and Retain.
# A claim still used by a pod is not deleted at once: the kubernetes.io/pvc-protection
# finalizer holds it in Terminating until the pod is gone. Then, because the PV's reclaim policy
# is Retain, the PV stays with its data, Released but not Available: it still points at the old
# claim, so a new claim with the same name stays Pending. An administrator decides what happens
# to the data; removing the PV's claimRef makes it Available again, and the new claim binds.
delete_static_claim() {
  step "Step 8: Delete the claim: protection, Released and Retain"
  kn delete pvc lab-static-claim --wait=false
  kn get pvc lab-static-claim -o jsonpath='{.metadata.name}: deletionTimestamp={.metadata.deletionTimestamp} finalizers={.metadata.finalizers}{"\n"}'
  kn get pvc lab-static-claim
  remove_pod lab-static-user
  kn wait --for=delete pvc/lab-static-claim --timeout=60s
  kc get pv "$STATIC_PV"
  on_node "$STATIC_NODE" "cat $STATIC_DIR/hello.txt"
  echo "A new claim with the same name doesn't get the Released volume:"
  kn apply -f pvc-static.yaml
  sleep 3
  kn get pvc lab-static-claim
  kc patch pv "$STATIC_PV" --type=json -p '[{"op":"remove","path":"/spec/claimRef"}]'
  kn wait --for=jsonpath='{.status.phase}'=Bound pvc/lab-static-claim --timeout=60s
  kc get pv "$STATIC_PV"
}

# Step 9: Let the StorageClass create the volume (dynamic provisioning).
# A claim without storageClassName gets the default class. Its provisioner creates a PV to
# fit each claim, so nobody makes PVs by hand. kind's class uses WaitForFirstConsumer: the claim
# stays Pending until a pod uses it, then the provisioner makes the volume on the node the pod
# was scheduled to, as a directory under /var/local-path-provisioner, and pins the PV to that
# node with nodeAffinity.
dynamic_volume() {
  step "Step 9: Let the StorageClass create the volume (dynamic provisioning)"
  kc get storageclass standard -o jsonpath='{.metadata.name}: provisioner={.provisioner} binding={.volumeBindingMode} reclaim={.reclaimPolicy} expansion={.allowVolumeExpansion}{"\n"}'
  show cat pvc-dynamic.yaml
  kn apply -f pvc-dynamic.yaml
  sleep 2
  kn get pvc lab-data
  events_for lab-data
  kn apply -f pod-dynamic.yaml
  kn wait --for=condition=Ready pod/lab-data-user --timeout=120s
  kn get pvc lab-data
  local pv node
  pv=$(field pvc/lab-data '{.spec.volumeName}')
  kc get pv "$pv"
  kc get pv "$pv" -o jsonpath='path={.spec.hostPath.path}{.spec.local.path}  node={.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0]}{"\n"}'
  in_pod lab-data-user app "echo 'kept by a dynamic volume' > /data/hello.txt"
  node=$(field pod/lab-data-user '{.spec.nodeName}')
  on_node "$node" "ls $PROVISIONER_DIR"
}

# Step 10: Hit the limits of the storage class.
# A StorageClass decides what its volumes can do. local-path volumes are directories on one
# node: ReadWriteOnce only (no ReadWriteMany, which needs network storage such as NFS or EFS),
# and allowVolumeExpansion is false, so a claim can't grow. Both requests fail with a reason:
# one in the claim's events, the other straight from the API server.
storage_limits() {
  step "Step 10: Hit the limits of the storage class"
  show cat pvc-shared.yaml
  kn apply -f pvc-shared.yaml
  sleep 5
  kn get pvc lab-shared
  events_for lab-shared
  kn get pod lab-shared-user
  echo "Grow lab-data from 1Gi to 2Gi:"
  kn patch pvc lab-data -p '{"spec":{"resources":{"requests":{"storage":"2Gi"}}}}' || true
  remove_pod lab-shared-user
  kn delete pvc lab-shared --ignore-not-found
}

# Step 11: Delete the dynamic claim: reclaim policy Delete.
# The default class's reclaim policy is Delete, so deleting the claim deletes the PV and the
# provisioner removes the directory on the node: the data is gone. That is the usual setting
# for dynamic volumes, and why production classes or important PVs often use Retain.
delete_dynamic_claim() {
  step "Step 11: Delete the dynamic claim: reclaim policy Delete"
  local pv node
  pv=$(field pvc/lab-data '{.spec.volumeName}')
  node=$(field pod/lab-data-user '{.spec.nodeName}')
  remove_pod lab-data-user
  kn delete pvc lab-data --wait=true
  kc wait --for=delete "pv/$pv" --timeout=60s || true
  kc get pv
  sleep 3
  on_node "$node" "ls $PROVISIONER_DIR"
  echo
  echo "What survives what:"
  printf '%-32s %-18s %-18s %s\n' "" "container restart" "pod deleted" "claim deleted"
  printf '%-32s %-18s %-18s %s\n' "container filesystem (/tmp)" "lost" "lost" "-"
  printf '%-32s %-18s %-18s %s\n' "emptyDir" "kept" "lost" "-"
  printf '%-32s %-18s %-18s %s\n' "PV, reclaim policy Retain" "kept" "kept" "kept (Released)"
  printf '%-32s %-18s %-18s %s\n' "PV, reclaim policy Delete" "kept" "kept" "lost"
}

# Step 12: Clean up (deletes the namespace, the static PV and its directory).
# Deleting the namespace deletes the claims and pods. The static PV is cluster-scoped and
# Retain, so it is deleted separately, and its directory on lab-k8s-worker is removed by hand,
# which is what Retain leaves to the administrator. The cluster stays for the next labs. Safe to
# run when nothing exists.
cleanup() {
  step "Step 12: Clean up (namespace $NAMESPACE, PV $STATIC_PV and $STATIC_DIR on $STATIC_NODE)"
  if cluster_exists; then
    if namespace_exists; then
      kc delete namespace "$NAMESPACE" --wait=true
    else
      echo "Namespace $NAMESPACE does not exist"
    fi
    kc delete pv -l lab=persistence --ignore-not-found --wait=true
    if docker ps -q --filter "name=^${STATIC_NODE}$" | grep -q .; then
      on_node "$STATIC_NODE" "rm -rf $STATIC_DIR"
    fi
  else
    echo "Cluster $CLUSTER_NAME does not exist"
  fi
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
  emptydir_shared
  container_restart
  pod_delete_emptydir
  static_volume
  pod_delete_static
  delete_static_claim
  dynamic_volume
  storage_limits
  delete_dynamic_claim

  echo
  echo "Done. Run './run.sh cleanup' to delete the namespace $NAMESPACE, the PV $STATIC_PV and its directory."
}

main "$@"
