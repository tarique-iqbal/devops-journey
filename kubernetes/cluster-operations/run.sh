#!/usr/bin/env bash
# Cluster operations - the day-2 work on a cluster: take a node out for maintenance with
# cordon and drain while a PodDisruptionBudget keeps an app up, back up etcd and recover a
# deleted object from the snapshot, check the control plane's certificates, and plan an
# upgrade.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    delete the namespace, the backup and the scratch etcd; uncordon (Step 13)
#
# Needs the cluster from ../cluster-setup. Every command is printed before it runs, and every
# kubectl command names the kind context explicitly, so it can never act on another cluster.
# The drain in Steps 4 and 5 evicts every pod on lab-k8s-worker2, including other labs' pods.
# The live etcd is only read: the restore in Step 10 goes into a separate, throwaway etcd.
set -euo pipefail

# ---- Configuration (keep in sync with README.md and the manifests) ----
CLUSTER_NAME="lab-k8s"
CONTEXT="kind-$CLUSTER_NAME"
NS="lab-ops"
CONTROL_PLANE="$CLUSTER_NAME-control-plane"
DRAIN_NODE="$CLUSTER_NAME-worker2"     # the node taken out for maintenance
ETCD_POD="etcd-$CONTROL_PLANE"         # kubeadm's static etcd pod
PKI="/etc/kubernetes/pki/etcd"         # etcd's certificates on the control-plane node
SNAPSHOT_IN_NODE="/var/lib/etcd/lab-snapshot.db"   # etcd's data volume, so the snapshot can be copied out
BACKUP_DIR="backup"                    # in the lab directory, git-ignored
SCRATCH="lab-etcd-restore"             # the throwaway etcd container of Step 10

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

# Run etcdctl inside the etcd pod with its server certificate; prints the command in short.
# The etcd image has no shell, so pipes run on the host: etcd_ctl <etcdctl arguments...>.
etcd_ctl() {
  echo "\$ kubectl --context $CONTEXT -n kube-system exec $ETCD_POD -- etcdctl <TLS flags for $PKI> $*" >&2
  kubectl --context "$CONTEXT" -n kube-system exec "$ETCD_POD" -- etcdctl \
    --endpoints=https://127.0.0.1:2379 --cacert="$PKI/ca.crt" \
    --cert="$PKI/server.crt" --key="$PKI/server.key" "$@"
}

# Print the etcd image the cluster runs, so the host uses the same etcdctl and etcdutl.
etcd_image() {
  kubectl --context "$CONTEXT" -n kube-system get pod "$ETCD_POD" -o jsonpath='{.spec.containers[0].image}'
}

# Print where the lab's pods run.
placement() {
  kn get pods -o custom-columns='POD:.metadata.name,STATUS:.status.phase,NODE:.spec.nodeName'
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
# Stops if kind, kubectl or docker is missing, if the cluster from the cluster-setup lab does
# not exist, if kube-proxy or CoreDNS isn't ready, or if a worker is already cordoned. Lists
# the pods of other labs on lab-k8s-worker2, which the drain will move; pods bound to a local
# volume on that node (lab 13's or lab 15's Valkey) stay Pending until it is uncordoned.
check_cluster() {
  step "Step 1: Check the tools and the cluster"
  local tool node
  for tool in kind kubectl docker; do
    have "$tool" || { echo "$tool not found, install it first" >&2; exit 1; }
  done
  cluster_exists || { echo "cluster $CLUSTER_NAME not found, run ../cluster-setup/run.sh first" >&2; exit 1; }
  kc get nodes
  for node in "$CLUSTER_NAME-worker" "$DRAIN_NODE"; do
    if [[ "$(kubectl --context "$CONTEXT" get node "$node" -o jsonpath='{.spec.unschedulable}')" == "true" ]]; then
      echo "$node is cordoned; run './run.sh cleanup' (or kubectl uncordon $node) first" >&2
      exit 1
    fi
  done
  check_system_pods
  echo "Pods of other namespaces on $DRAIN_NODE, which Step 4 will evict (DaemonSet pods stay):"
  echo "\$ kubectl --context $CONTEXT get pods -A --field-selector spec.nodeName=$DRAIN_NODE | grep -v -e '^kube-system ' -e '^$NS '"
  kubectl --context "$CONTEXT" get pods -A --field-selector "spec.nodeName=$DRAIN_NODE" \
    | grep -v -e '^kube-system ' -e "^$NS " || true
}

# Step 2: Deploy the app with a PodDisruptionBudget.
# lab-web runs 4 pods, 2 per worker; its budget allows 1 voluntary disruption at a time, which
# the PDB's status shows as ALLOWED DISRUPTIONS. The client is pinned to the other worker.
deploy_app() {
  step "Step 2: Deploy the app with a PodDisruptionBudget"
  show cat app.yaml
  kc apply -f namespace.yaml -f app.yaml -f client.yaml
  kn rollout status deployment/lab-web --timeout=120s
  kn wait --for=condition=Ready pod/lab-client --timeout=120s
  placement
  kn get pdb lab-web
}

# Step 3: Cordon the node: no new pods, running ones stay.
# Cordoning sets spec.unschedulable (and the taint node.kubernetes.io/unschedulable), so the
# scheduler skips the node, but nothing running there is touched. A pod added now goes to
# the other worker. The first half of every maintenance.
cordon_node() {
  step "Step 3: Cordon the node: no new pods, running ones stay"
  kc cordon "$DRAIN_NODE"
  kc get nodes
  kn scale deployment/lab-web --replicas=5
  kn rollout status deployment/lab-web --timeout=120s
  placement
  kn scale deployment/lab-web --replicas=4
}

# Step 4: Drain the node while the app keeps serving.
# A server-side dry run lists what the drain would evict. The drain then evicts the pods
# through the Eviction API, which checks each PodDisruptionBudget: it lets one lab-web pod go,
# refuses the next (kubectl retries every 5 s) until the replacement on the other worker is
# Ready, and so on. DaemonSet pods are skipped (--ignore-daemonsets), emptyDir data is
# accepted as lost (--delete-emptydir-data). Meanwhile the client sends a request every 0.2 s;
# the count of failures shows whether users noticed. Then uncordon, and a rollout restart
# spreads the pods over both workers again (nothing moves back by itself).
drain_node() {
  step "Step 4: Drain the node while the app keeps serving"
  local log pid
  kc drain "$DRAIN_NODE" --ignore-daemonsets --delete-emptydir-data --dry-run=server
  log=$(mktemp)
  echo "\$ kubectl --context $CONTEXT -n $NS exec lab-client -- sh -c 'while true; do wget -q -T 1 -O /dev/null http://lab-web && echo ok || echo fail; sleep 0.2; done' &"
  kubectl --context "$CONTEXT" -n "$NS" exec lab-client -- sh -c \
    'end=$(( $(date +%s) + 180 )); while [ "$(date +%s)" -lt "$end" ]; do wget -q -T 1 -O /dev/null http://lab-web && echo ok || echo fail; sleep 0.2; done' \
    >"$log" 2>&1 &
  pid=$!
  sleep 3
  kc drain "$DRAIN_NODE" --ignore-daemonsets --delete-emptydir-data --timeout=180s
  sleep 3
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  echo "Requests during the drain: $(grep -c '^ok' "$log" || true) ok, $(grep -c '^fail' "$log" || true) failed"
  rm -f "$log"
  placement
  kc get nodes
  kc uncordon "$DRAIN_NODE"
  kn rollout restart deployment/lab-web
  kn rollout status deployment/lab-web --timeout=120s
  placement
}

# Step 5: Watch a PodDisruptionBudget block a drain.
# lab-strict runs 2 pods with minAvailable 2, so its budget allows 0 disruptions. The drain
# evicts everything else, then retries the lab-strict pod until it gives up after 30 s with
# "Cannot evict pod as it would violate the pod's disruption budget". The node stays cordoned
# with that one pod on it. The fix is in the budget (maxUnavailable 1, or more replicas), not
# --disable-eviction, which deletes pods past every budget.
blocked_drain() {
  step "Step 5: Watch a PodDisruptionBudget block a drain"
  show cat strict.yaml
  kn apply -f strict.yaml
  kn rollout status deployment/lab-strict --timeout=120s
  kn get pdb
  kc drain "$DRAIN_NODE" --ignore-daemonsets --delete-emptydir-data --timeout=30s || true
  placement
  kc uncordon "$DRAIN_NODE"
  kn delete -f strict.yaml
}

# Step 6: Look at etcd, where the cluster's state lives.
# etcd is the API server's only database: every object is one key under /registry/<resource>/
# <namespace>/<name>, stored as protobuf. kind runs it as a static pod on the control-plane
# node, with certificates under /etc/kubernetes/pki/etcd. One member, so no quorum to lose,
# but no redundancy either.
look_at_etcd() {
  step "Step 6: Look at etcd, where the cluster's state lives"
  kc -n kube-system get pod "$ETCD_POD" -o wide
  etcd_ctl member list -w table
  etcd_ctl endpoint status -w table
  show cat data.yaml
  kn apply -f data.yaml
  echo "\$ ... get /registry --prefix --keys-only | grep $NS"
  etcd_ctl get /registry --prefix --keys-only | grep "$NS" || true
}

# Step 7: See that Secrets are stored in plain text.
# Base64 in a Secret's manifest is an encoding, not encryption, and kind configures no
# encryption at rest, so the password sits readable in etcd and in every snapshot of it.
# Real clusters set an EncryptionConfiguration on the API server (EKS encrypts with a KMS key)
# and protect backups like the secrets they contain.
secrets_in_etcd() {
  step "Step 7: See that Secrets are stored in plain text"
  echo "\$ ... get /registry/secrets/$NS/lab-db-password --print-value-only | tr -c '[:print:]\\n' '.'"
  etcd_ctl get "/registry/secrets/$NS/lab-db-password" --print-value-only | tr -c '[:print:]\n' '.'
  echo
}

# Step 8: Take an etcd snapshot.
# etcdctl snapshot save writes a consistent copy of the whole keyspace while etcd keeps
# serving. It is written into etcd's data volume on the node, copied to backup/ in the lab
# directory with docker cp, and removed from the node. etcdutl, from the same etcd image on the
# host, checks it: hash, revision, number of keys and size. In production this runs on a
# schedule and the file goes off the cluster (EKS backs up its control plane itself).
snapshot_etcd() {
  step "Step 8: Take an etcd snapshot"
  local image
  image=$(etcd_image)
  etcd_ctl snapshot save "$SNAPSHOT_IN_NODE"
  show mkdir -p "$BACKUP_DIR"
  show docker cp "$CONTROL_PLANE:$SNAPSHOT_IN_NODE" "$BACKUP_DIR/lab-snapshot.db"
  show docker exec "$CONTROL_PLANE" rm -f "$SNAPSHOT_IN_NODE"
  show ls -l "$BACKUP_DIR"
  show docker run --rm --user "$(id -u):$(id -g)" -v "$PWD/$BACKUP_DIR:/backup" "$image" \
    etcdutl snapshot status /backup/lab-snapshot.db -w table
}

# Step 9: Lose an object.
# lab-precious is deleted: gone from the API and from etcd. Kubernetes has no undo; only a
# backup brings it back.
lose_object() {
  step "Step 9: Lose an object"
  kn delete configmap lab-precious
  kn get configmap lab-precious || true
  echo "\$ ... get /registry/configmaps/$NS --prefix --keys-only"
  etcd_ctl get "/registry/configmaps/$NS" --prefix --keys-only
}

# Step 10: Restore the snapshot into a scratch etcd and find the object.
# etcdutl snapshot restore turns the snapshot into a fresh data directory (a new one-member
# cluster); a throwaway etcd container started on it, without TLS, serves the old state, and
# lab-precious is there again, as protobuf. Restoring the real cluster works the same way but
# replaces the data directory of the live etcd with the API server stopped (see README.md),
# which would roll back every object; this lab only proves the backup is good. Recovering a
# single object is what object-level backup tools (Velero) or manifests in Git are for.
restore_scratch() {
  step "Step 10: Restore the snapshot into a scratch etcd and find the object"
  local image
  image=$(etcd_image)
  docker rm -f "$SCRATCH" >/dev/null 2>&1 || true
  rm -rf "$BACKUP_DIR/restored"
  show docker run --rm --user "$(id -u):$(id -g)" -v "$PWD/$BACKUP_DIR:/backup" "$image" \
    etcdutl snapshot restore /backup/lab-snapshot.db --data-dir /backup/restored
  show docker run -d --name "$SCRATCH" --user "$(id -u):$(id -g)" -v "$PWD/$BACKUP_DIR/restored:/data" "$image" \
    etcd --data-dir /data --listen-client-urls http://127.0.0.1:2379 --advertise-client-urls http://127.0.0.1:2379
  sleep 3
  show docker exec "$SCRATCH" etcdctl get "/registry/configmaps/$NS" --prefix --keys-only
  echo "\$ docker exec $SCRATCH etcdctl get /registry/configmaps/$NS/lab-precious --print-value-only | tr -c '[:print:]\\n' '.'"
  docker exec "$SCRATCH" etcdctl get "/registry/configmaps/$NS/lab-precious" --print-value-only | tr -c '[:print:]\n' '.'
  echo
  show docker rm -f "$SCRATCH"
}

# Step 11: Check the control plane's certificates.
# kubeadm issued the cluster's certificates (API server, etcd, front proxy, the admin and
# component kubeconfigs) for one year and its CAs for ten. 'kubeadm certs check-expiration'
# lists when each expires; 'kubeadm certs renew' renews them (and a kubeadm upgrade renews them
# too). Kubelets rotate their own client certificates automatically, as the files on a worker
# show.
check_certificates() {
  step "Step 11: Check the control plane's certificates"
  show docker exec "$CONTROL_PLANE" kubeadm certs check-expiration
  show docker exec "$CLUSTER_NAME-worker" ls -l /var/lib/kubelet/pki/
}

# Step 12: Plan an upgrade.
# The versions in play: kubectl, the API server and each node's kubelet. kubeadm upgrade plan
# (read-only; it looks up the newest releases online) checks the cluster and prints what it
# would upgrade to. The order is always control plane first, then nodes one at a time (drain,
# upgrade kubelet, uncordon), one minor version at a time, within the skew policy. kind can't
# upgrade in place: you recreate the cluster on a newer node image, which is why
# cluster-setup pins its version.
plan_upgrade() {
  step "Step 12: Plan an upgrade"
  kc version
  kc get nodes -o custom-columns='NODE:.metadata.name,KUBELET:.status.nodeInfo.kubeletVersion,RUNTIME:.status.nodeInfo.containerRuntimeVersion,OS:.status.nodeInfo.osImage'
  show docker exec "$CONTROL_PLANE" ls /etc/kubernetes/manifests
  show docker exec "$CONTROL_PLANE" kubeadm upgrade plan || true
}

# Step 13: Clean up (deletes everything the lab added).
# Uncordons lab-k8s-worker2 if a step left it cordoned, deletes the namespace (the app, the
# client, the PDBs and the data), the scratch etcd container, the snapshot copy in the node if
# one is left, and the backup/ directory. Safe to run when nothing exists.
cleanup() {
  step "Step 13: Clean up (namespace $NS, backup/, $SCRATCH; uncordon $DRAIN_NODE)"
  if cluster_exists; then
    if [[ "$(kubectl --context "$CONTEXT" get node "$DRAIN_NODE" -o jsonpath='{.spec.unschedulable}')" == "true" ]]; then
      kc uncordon "$DRAIN_NODE"
    fi
    kc delete namespace "$NS" --ignore-not-found --wait=true
    show docker exec "$CONTROL_PLANE" rm -f "$SNAPSHOT_IN_NODE" || true
  else
    echo "Cluster $CLUSTER_NAME does not exist"
  fi
  if [[ -n "$(docker ps -aq --filter "name=^${SCRATCH}$")" ]]; then
    show docker rm -f "$SCRATCH"
  fi
  show rm -rf "$BACKUP_DIR"
}

# Parse flags, then either run cleanup or execute steps 1-12 in order.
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
  deploy_app
  cordon_node
  drain_node
  blocked_drain
  look_at_etcd
  secrets_in_etcd
  snapshot_etcd
  lose_object
  restore_scratch
  check_certificates
  plan_upgrade

  echo
  echo "Done. Run './run.sh cleanup' to remove everything the lab added."
}

main "$@"
