#!/usr/bin/env bash
# StatefulSets - stable names, ordered start-up and one volume per pod, with a replicated Valkey.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    delete the lab's namespace, with its claims and volumes (Step 12)
#
# Needs the cluster from ../cluster-setup. Every command is printed before it runs, and every
# kubectl command names the kind context explicitly, so it can never act on another cluster.
set -euo pipefail

# ---- Configuration (keep in sync with README.md and the manifests) ----
CLUSTER_NAME="lab-k8s"
CONTEXT="kind-$CLUSTER_NAME"
NAMESPACE="lab-statefulsets"
STS="lab-valkey"                 # the StatefulSet, its headless Service and the pod name prefix
KEY="lab:greeting"               # the key written to the primary in Step 6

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

# Run valkey-cli in one of the StatefulSet's pods: vk <pod> <valkey-cli arguments...>.
vk() { local pod=$1; shift; kn exec "$pod" -- valkey-cli "$@"; }

# Run a shell command in a pod: in_pod <pod> '<command>'.
in_pod() { kn exec "$1" -- sh -c "$2"; }

# Read one field of a lab object without printing the command: field <kind/name> <jsonpath>.
field() { kubectl --context "$CONTEXT" -n "$NAMESPACE" get "$1" -o jsonpath="$2"; }

# Return success if the given command is on PATH.
have() { command -v "$1" >/dev/null 2>&1; }

# Return success if the kind cluster exists.
cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

# Return success if the lab's namespace exists.
namespace_exists() { kubectl --context "$CONTEXT" get namespace "$NAMESPACE" >/dev/null 2>&1; }

# Print one line with the state of every StatefulSet pod, e.g.
# "lab-valkey-0:Running/ready lab-valkey-1:Pending lab-valkey-2:Terminating/ready".
pod_states() {
  kubectl --context "$CONTEXT" -n "$NAMESPACE" get pods -l "app=$STS" -o go-template='{{range .items}}{{.metadata.name}}:{{if .metadata.deletionTimestamp}}Terminating{{else}}{{.status.phase}}{{end}}{{range .status.containerStatuses}}/{{if .ready}}ready{{else}}not-ready{{end}}{{end}} {{end}}'
}

# Print the pods' states every time they change, until exactly <count> pods exist and all are
# ready, or <timeout> seconds pass: watch_pods <count> <timeout>. This makes the StatefulSet's
# ordering visible: one pod changes at a time.
watch_pods() {
  local count=$1 timeout=$2 start=$SECONDS last="" now
  echo "Pod states, printed when they change:"
  while (( SECONDS - start < timeout )); do
    now=$(pod_states)
    if [[ "$now" != "$last" ]]; then
      printf '  [%3ss] %s\n' "$((SECONDS - start))" "${now:-(no pods)}"
      last=$now
    fi
    local total ready
    total=$(wc -w <<<"$now")
    ready=$(grep -o ':Running/ready' <<<"$now" | wc -l || true)
    [[ "$total" -eq "$count" && "$ready" -eq "$count" ]] && return 0
    sleep 1
  done
  echo "Timed out after ${timeout}s; see Troubleshooting in README.md" >&2
  return 1
}

# Stop if kube-proxy or CoreDNS isn't fully ready: the replicas find the primary by its DNS
# name, so CoreDNS matters here. The usual cause on this host is running out of inotify
# instances when another kind cluster runs too (see Troubleshooting in README.md).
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
# exist. It also stops if kube-proxy or CoreDNS isn't ready, and shows the default StorageClass
# that will provision one volume per pod.
check_cluster() {
  step "Step 1: Check the tools and the cluster"
  have kind || { echo "kind not found, install it first" >&2; exit 1; }
  have kubectl || { echo "kubectl not found, install it first" >&2; exit 1; }
  cluster_exists || { echo "cluster $CLUSTER_NAME not found, run ../cluster-setup/run.sh first" >&2; exit 1; }
  kc get nodes
  check_system_pods
  kc get storageclass
}

# Step 2: Create the namespace and a client pod.
# Everything goes into lab-statefulsets. The busybox client is used for DNS lookups in Step 5.
create_namespace() {
  step "Step 2: Create the namespace $NAMESPACE and a client pod"
  show cat namespace.yaml
  kc apply -f namespace.yaml
  kn apply -f pod-client.yaml
  kn wait --for=condition=Ready pod/lab-client --timeout=120s
}

# Step 3: Start the StatefulSet and watch the ordered start-up.
# The headless Service comes first: the StatefulSet's serviceName refers to it for the pods'
# DNS names. With podManagementPolicy OrderedReady, lab-valkey-0 is created first, then
# lab-valkey-1 only once 0 is Running and Ready, then 2. Each pod also waits for its own volume
# to be provisioned. A Deployment would start all three at once with random names.
start_statefulset() {
  step "Step 3: Start the StatefulSet and watch the ordered start-up"
  show cat service-headless.yaml statefulset.yaml
  kn apply -f service-headless.yaml -f statefulset.yaml
  watch_pods 3 300
  kn get statefulset "$STS"
}

# Step 4: Look at the stable identity and the per-pod volumes.
# Each pod has a name with an ordinal (0, 1, 2) that is also its hostname, and its own claim
# made from the volumeClaimTemplate, named <template>-<pod>: data-lab-valkey-0 and so on. Each
# claim got its own PV, on the node where its pod first ran.
identity_and_storage() {
  step "Step 4: Look at the stable identity and the per-pod volumes"
  kn get pods -l "app=$STS" -o wide
  local i
  for i in 0 1 2; do
    in_pod "$STS-$i" 'echo "hostname: $(hostname)"'
  done
  kn get pvc
  local columns='PV:.metadata.name,CLAIM:.spec.claimRef.name,NODE:.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0]'
  echo "\$ kubectl --context $CONTEXT get pv -o custom-columns='$columns' | grep -e '^PV' -e 'data-$STS-'"
  kubectl --context "$CONTEXT" get pv -o custom-columns="$columns" | grep -e '^PV' -e "data-$STS-" || true
}

# Step 5: Resolve the headless Service and the per-pod names.
# The Service has no ClusterIP. Its name resolves to every pod's IP, so a client can pick one
# or connect to all, and each pod has its own record, <pod>.<service>.<namespace>.svc.cluster.local.
# That per-pod name is the identity other pods rely on: the replicas reach the primary through
# lab-valkey-0.lab-valkey.
headless_dns() {
  step "Step 5: Resolve the headless Service and the per-pod names"
  kn get service "$STS"
  kn exec lab-client -- nslookup "$STS.$NAMESPACE.svc.cluster.local"
  kn exec lab-client -- nslookup "$STS-0.$STS.$NAMESPACE.svc.cluster.local"
}

# Step 6: Write to the primary and read from the replicas.
# The pod's ordinal decides its role: lab-valkey-0 is the primary, 1 and 2 replicate from it.
# A key written to the primary appears on both replicas; a write to a replica is refused,
# because replicas are read-only.
replication() {
  step "Step 6: Write to the primary and read from the replicas"
  vk "$STS-0" SET "$KEY" "hello from lab-valkey-0"
  in_pod "$STS-0" "valkey-cli INFO replication | grep -E '^(role|connected_slaves|slave[0-9])'"
  sleep 1
  vk "$STS-1" GET "$KEY"
  vk "$STS-2" GET "$KEY"
  vk "$STS-1" SET "$KEY" "written to a replica" || true
}

# Step 7: Delete a replica: same name, same volume, new IP.
# The StatefulSet controller re-creates lab-valkey-1 with the same name and mounts the same
# claim, so it starts with its data. Its IP changes, and its DNS record follows. A Deployment
# would replace it with a pod of a new name and, without a claim per pod, no data.
delete_replica() {
  step "Step 7: Delete a replica: same name, same volume, new IP"
  echo "lab-valkey-1 before: IP $(field "pod/$STS-1" '{.status.podIP}'), claim $(field "pod/$STS-1" '{.spec.volumes[?(@.name=="data")].persistentVolumeClaim.claimName}')"
  kn delete pod "$STS-1" --wait=true
  watch_pods 3 120
  echo "lab-valkey-1 after:  IP $(field "pod/$STS-1" '{.status.podIP}'), claim $(field "pod/$STS-1" '{.spec.volumes[?(@.name=="data")].persistentVolumeClaim.claimName}')"
  vk "$STS-1" GET "$KEY"
}

# Step 8: Delete the primary: the replicas find it again by name.
# lab-valkey-0 comes back with the same name and claim, reloads its data from the append-only
# file on its volume, and gets a new IP. The replicas keep connecting to
# lab-valkey-0.lab-valkey, which now points at the new IP, and their link comes back up.
delete_primary() {
  step "Step 8: Delete the primary: the replicas find it again by name"
  kn delete pod "$STS-0" --wait=true
  watch_pods 3 120
  vk "$STS-0" GET "$KEY"
  echo "Waiting a few seconds for the replicas to reconnect..."
  sleep 8
  in_pod "$STS-1" "valkey-cli INFO replication | grep -E '^(role|master_host|master_link_status)'"
}

# Step 9: Scale down and up: the claims stay.
# Scaling down removes the highest ordinal first, one at a time (2, then 1). The claims stay
# (persistentVolumeClaimRetentionPolicy whenScaled: Retain), so scaling up again re-creates
# lab-valkey-1 and -2 with their old volumes: a file written straight to lab-valkey-2's volume
# before the scale-down is still there.
scale_down_up() {
  step "Step 9: Scale down and up: the claims stay"
  in_pod "$STS-2" "echo 'written to lab-valkey-2 before the scale-down' > /data/lab-marker"
  kn scale statefulset "$STS" --replicas=1
  watch_pods 1 120
  kn get pvc
  kn scale statefulset "$STS" --replicas=3
  watch_pods 3 300
  in_pod "$STS-2" "cat /data/lab-marker"
}

# Step 10: Roll out a change, first to one pod with a partition.
# A StatefulSet updates pods in reverse order, highest ordinal first, one at a time, each
# Ready before the next. A partition limits the rollout to ordinals at or above it: with
# partition 2 only lab-valkey-2 gets the new template, a canary. Setting it back to 0 lets the
# rest follow: 1, then 0. The label controller-revision-hash shows each pod's template revision.
rolling_update() {
  step "Step 10: Roll out a change, first to one pod with a partition"
  kn patch statefulset "$STS" -p '{"spec":{"updateStrategy":{"rollingUpdate":{"partition":2}}}}'
  kn set env statefulset/"$STS" LAB_REVISION=2
  kn rollout status statefulset/"$STS" --timeout=180s
  kn get pods -l "app=$STS" -L controller-revision-hash
  kn patch statefulset "$STS" -p '{"spec":{"updateStrategy":{"rollingUpdate":{"partition":0}}}}'
  kn rollout status statefulset/"$STS" --timeout=300s
  kn get pods -l "app=$STS" -L controller-revision-hash
  kn get controllerrevisions
}

# Step 11: Delete the StatefulSet: the claims stay and come back.
# With whenDeleted: Retain, deleting the StatefulSet deletes its pods but keeps the claims. Applying
# the same manifest again re-creates the pods, which find their claims by name and mount them:
# the key is still on lab-valkey-0. (With whenDeleted: Delete, the claims would go too.)
delete_and_restore() {
  step "Step 11: Delete the StatefulSet: the claims stay and come back"
  kn get statefulset "$STS" -o jsonpath='{.spec.persistentVolumeClaimRetentionPolicy}{"\n"}'
  kn delete statefulset "$STS" --wait=true
  kn wait --for=delete pod -l "app=$STS" --timeout=120s || true
  kn get pods,pvc
  kn apply -f statefulset.yaml
  watch_pods 3 300
  vk "$STS-0" GET "$KEY"
}

# Step 12: Clean up (deletes the namespace).
# Deleting the namespace deletes the StatefulSet, its pods and its claims; the claims' PVs
# have reclaim policy Delete, so the provisioner removes them and their directories. The cluster
# stays for the next labs. Safe to run when nothing exists.
cleanup() {
  step "Step 12: Clean up (deletes the namespace $NAMESPACE and its volumes)"
  if cluster_exists && namespace_exists; then
    kc delete namespace "$NAMESPACE" --wait=true
  else
    echo "Namespace $NAMESPACE (or the cluster $CLUSTER_NAME) does not exist"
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
  start_statefulset
  identity_and_storage
  headless_dns
  replication
  delete_replica
  delete_primary
  scale_down_up
  rolling_update
  delete_and_restore

  echo
  echo "Done. Run './run.sh cleanup' to delete the namespace $NAMESPACE and its volumes."
}

main "$@"
