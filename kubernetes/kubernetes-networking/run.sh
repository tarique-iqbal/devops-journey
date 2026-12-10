#!/usr/bin/env bash
# Kubernetes networking - open up a kind node and find the Linux pieces behind pods and Services.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    delete the lab's namespace (Step 12)
#
# Needs the cluster from ../cluster-setup. Every command is printed before it runs, and every
# kubectl command names the kind context explicitly, so it can never act on another cluster.
# The node commands run inside the kind node containers with 'docker exec' and only read state.
set -euo pipefail

# ---- Configuration (keep in sync with README.md and the manifests) ----
CLUSTER_NAME="lab-k8s"
CONTEXT="kind-$CLUSTER_NAME"
NAMESPACE="lab-networking"
CLIENT_NODE="lab-k8s-worker"   # pinned in pod-client.yaml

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

# Run a shell command in the client pod: client '<command>'.
client() { kn exec lab-client -- sh -c "$1"; }

# Run a shell command on a kind node, which is a Docker container: on_node <node> '<command>'.
on_node() { show docker exec "$1" sh -c "$2"; }

# Read one field of a lab object without printing the command: field <kind/name> <jsonpath>.
field() { kubectl --context "$CONTEXT" -n "$NAMESPACE" get "$1" -o jsonpath="$2"; }

# Return success if the given command is on PATH.
have() { command -v "$1" >/dev/null 2>&1; }

# Return success if the kind cluster exists.
cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

# Return success if the lab's namespace exists.
namespace_exists() { kubectl --context "$CONTEXT" get namespace "$NAMESPACE" >/dev/null 2>&1; }

# Print the name of the network namespace that holds a pod, as 'ip netns list' on its node shows
# it: pod_netns <node> <pod>. crictl gives the pod sandbox's process ID, and 'ip netns identify'
# finds the named namespace that process is in.
pod_netns() {
  local id pid
  id=$(docker exec "$1" crictl pods --namespace "$NAMESPACE" --name "^$2\$" --state ready -q | head -n 1)
  pid=$(docker exec "$1" crictl inspectp --output go-template --template '{{.info.pid}}' "$id")
  docker exec "$1" ip netns identify "$pid"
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
# Stops if kind, kubectl or docker is missing, or if the cluster from the cluster-setup lab does
# not exist. docker is how this lab gets inside the nodes: each kind node is a container, and
# 'docker exec' runs ip, iptables, conntrack and crictl in it. It also stops if kube-proxy or
# CoreDNS isn't ready, since Steps 8-10 look at what they do.
check_cluster() {
  step "Step 1: Check the tools and the cluster"
  have kind || { echo "kind not found, install it first" >&2; exit 1; }
  have kubectl || { echo "kubectl not found, install it first" >&2; exit 1; }
  have docker || { echo "docker not found, install it first" >&2; exit 1; }
  cluster_exists || { echo "cluster $CLUSTER_NAME not found, run ../cluster-setup/run.sh first" >&2; exit 1; }
  kc get nodes -o wide
  check_system_pods
}

# Step 2: Create the lab's namespace.
# Everything in this lab goes into the namespace lab-networking, so cleanup is one command and
# nothing collides with other labs.
create_namespace() {
  step "Step 2: Create the namespace $NAMESPACE"
  show cat namespace.yaml
  kc apply -f namespace.yaml
}

# Step 3: Start pods on both workers and a Service.
# Two agnhost pods, one per worker, a busybox client pinned to lab-k8s-worker, and a ClusterIP
# Service. Each node owns a /24 slice of the pod range 10.244.0.0/16 (its podCIDR), and every
# pod gets its IP from its node's slice, so a pod IP already tells you which node it is on.
start_pods() {
  step "Step 3: Start pods on both workers and a Service"
  show cat deployment.yaml
  kn apply -f deployment.yaml -f pod-client.yaml -f service.yaml
  kn rollout status deployment/lab-web --timeout=180s
  kn wait --for=condition=Ready pod/lab-client --timeout=120s
  kn get pods -o wide
  kc get nodes -o custom-columns='NODE:.metadata.name,NODE-IP:.status.addresses[?(@.type=="InternalIP")].address,POD-CIDR:.spec.podCIDR'
}

# Step 4: Look inside the client pod's network namespace.
# A pod is a network namespace (networking lab 2): its own interfaces, routes and loopback,
# shared by all its containers. From inside, the pod sees eth0 with its IP and a default route.
# On the node, 'ip netns list' shows one cni-<id> namespace per pod; crictl gives the pod's
# process ID and 'ip netns identify' names its namespace, so 'ip netns exec' shows the same view
# from outside. eth0@ifN says the other end of eth0 is interface number N on the node.
pod_namespace() {
  step "Step 4: Look inside the client pod's network namespace"
  client "ip addr show eth0; ip route"
  on_node "$CLIENT_NODE" "ip netns list"
  local ns
  ns=$(pod_netns "$CLIENT_NODE" lab-client)
  echo "lab-client is in the network namespace $ns on $CLIENT_NODE"
  on_node "$CLIENT_NODE" "ip netns exec $ns ip -br addr"
}

# Step 5: Find the pod's veth on the node.
# The pod's eth0 is one end of a veth pair (networking lab 3); the other end sits in the node's
# namespace. Its index is in /sys/class/net/eth0/iflink inside the pod. kind's CNI plugin,
# kindnet, uses the 'ptp' plugin: no bridge (contrast networking labs 4 and 7). The node end of
# every veth gets the same address, the first IP of the node's /24, which is each pod's gateway,
# and the node gets one /32 route per pod pointing at that pod's veth.
find_veth() {
  step "Step 5: Find the pod's veth on the node"
  local idx ip
  idx=$(kubectl --context "$CONTEXT" -n "$NAMESPACE" exec lab-client -- cat /sys/class/net/eth0/iflink | tr -d '\r')
  ip=$(field pod/lab-client '{.status.podIP}')
  echo "lab-client's eth0 is paired with interface $idx on $CLIENT_NODE"
  on_node "$CLIENT_NODE" "ip -o link show | grep '^$idx:'"
  on_node "$CLIENT_NODE" "ip -br addr show type veth"
  on_node "$CLIENT_NODE" "ip route | grep '^$ip '"
  echo "No bridge on the node (empty list):"
  on_node "$CLIENT_NODE" "ip -br link show type bridge"
  echo "The CNI configuration the kubelet's container runtime used to wire the pod:"
  on_node "$CLIENT_NODE" "cat /etc/cni/net.d/10-kindnet.conflist"
}

# Step 6: Follow a request to a pod on the other node.
# Each node has one route per other node: that node's pod /24 via that node's IP (networking
# lab 5), written by kindnet. The nodes share one Docker network, so plain routes are enough and
# there is no overlay; on networks where nodes can't route pod IPs, CNIs wrap packets in VXLAN
# (networking lab 9). ip_forward is on, so a node forwards packets between pods and eth0. The
# request goes straight to the pod's IP, and agnhost's /clientip shows the source it saw: the
# client pod's own IP, so pod-to-pod traffic is not NATed.
cross_node() {
  step "Step 6: Follow a request to a pod on the other node"
  local remote_pod remote_ip remote_node
  remote_pod=$(kubectl --context "$CONTEXT" -n "$NAMESPACE" get pods -l app=lab-web \
    --field-selector "spec.nodeName!=$CLIENT_NODE" -o jsonpath='{.items[0].metadata.name}')
  remote_ip=$(field "pod/$remote_pod" '{.status.podIP}')
  remote_node=$(field "pod/$remote_pod" '{.spec.nodeName}')
  echo "Target: $remote_pod, IP $remote_ip, on $remote_node"
  on_node "$CLIENT_NODE" "ip route"
  on_node "$CLIENT_NODE" "ip route get $remote_ip"
  on_node "$CLIENT_NODE" "sysctl net.ipv4.ip_forward"
  echo "Client pod IP: $(field pod/lab-client '{.status.podIP}'); the source the remote pod saw:"
  client "wget -qO- http://$remote_ip:8080/clientip; echo"
}

# Step 7: See when traffic leaving a pod is masqueraded.
# kindnet adds a KIND-MASQ-AGENT chain to the nat table's POSTROUTING (networking lab 6):
# packets to another pod IP (10.244.0.0/16) RETURN unchanged, everything else leaving the
# cluster is MASQUERADEd to the node's IP, because the outside world has no route back to pod
# IPs. Docker then masquerades the node's IP again on its way out of the host.
masquerade_rules() {
  step "Step 7: See when traffic leaving a pod is masqueraded"
  on_node "$CLIENT_NODE" "iptables -V"
  on_node "$CLIENT_NODE" "iptables-save -t nat | grep -e KIND-MASQ-AGENT"
  on_node "$CLIENT_NODE" "ip route get 1.1.1.1"
}

# Step 8: Read kube-proxy's rules for the Service.
# In iptables mode kube-proxy writes nat rules on every node. KUBE-SERVICES (jumped to from
# PREROUTING and OUTPUT) matches the ClusterIP and port and jumps to the Service's KUBE-SVC
# chain. That chain picks an endpoint at random with the 'statistic' match: the first rule
# takes 1/n of new connections, the next 1/(n-1) of the rest, and the last takes what is left.
# Each KUBE-SEP chain DNATs to one pod IP and port. Scaling to three rewrites the chain.
service_rules() {
  step "Step 8: Read kube-proxy's rules for the Service"
  local ip svc_chain
  ip=$(field service/lab-web '{.spec.clusterIP}')
  echo "ClusterIP of lab-web: $ip"
  on_node "$CLIENT_NODE" "iptables-save -t nat | grep -e '$NAMESPACE/lab-web'"
  svc_chain=$(docker exec "$CLIENT_NODE" sh -c "iptables-save -t nat | grep -e '-A KUBE-SERVICES -d $ip/32' | grep -o 'KUBE-SVC-[A-Z0-9]*'")
  on_node "$CLIENT_NODE" "iptables -t nat -L $svc_chain -n"
  kn scale deployment lab-web --replicas=3
  kn rollout status deployment/lab-web --timeout=120s
  sleep 3
  echo "With three endpoints the probabilities become 1/3, then 1/2 of the rest, then the rest:"
  on_node "$CLIENT_NODE" "iptables -t nat -L $svc_chain -n"
  kn apply -f deployment.yaml
  kn rollout status deployment/lab-web --timeout=120s
}

# Step 9: Watch the DNAT in the connection tracking table.
# DNAT happens once, for the first packet of a connection; conntrack remembers the mapping and
# rewrites the rest of the connection and its replies. Each entry shows the original direction
# (client to ClusterIP:80) and the reply direction (pod:8080 back to the client). A request from
# a pod keeps its source IP. A request from the node itself comes from outside the pod range,
# so KUBE-SVC marks it and KUBE-POSTROUTING masquerades it: the pod sees the node's IP.
conntrack_dnat() {
  step "Step 9: Watch the DNAT in the connection tracking table"
  local ip
  ip=$(field service/lab-web '{.spec.clusterIP}')
  client "for i in 1 2 3 4; do wget -qO- http://$ip/clientip; echo; done"
  on_node "$CLIENT_NODE" "conntrack -L -p tcp -d $ip 2>/dev/null"
  echo "The same request from the node $CLIENT_NODE instead of a pod:"
  on_node "$CLIENT_NODE" "curl -s --max-time 5 http://$ip/clientip; echo"
}

# Step 10: Follow a DNS query to CoreDNS.
# The kubelet writes each pod's /etc/resolv.conf: nameserver is the kube-dns Service's ClusterIP
# (10.96.0.10), the search domains complete short names, and ndots:5 makes the resolver try the
# search domains first for any name with fewer than five dots. The query goes through the same
# kind of kube-proxy rules as Step 8 (UDP 53) to a CoreDNS pod. CoreDNS's Corefile answers
# cluster.local from the Kubernetes API and forwards everything else to the node's resolver.
coredns_path() {
  step "Step 10: Follow a DNS query to CoreDNS"
  client "cat /etc/resolv.conf"
  kc -n kube-system get service kube-dns
  kc -n kube-system get pods -l k8s-app=kube-dns -o wide
  on_node "$CLIENT_NODE" "iptables-save -t nat | grep 'kube-system/kube-dns:dns[ \"]' | grep udp"
  kc -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}'
  local dns_pod_ip
  dns_pod_ip=$(kubectl --context "$CONTEXT" -n kube-system get pods -l k8s-app=kube-dns -o jsonpath='{.items[0].status.podIP}')
  echo "The same name, asked through the Service and then from one CoreDNS pod directly:"
  client "nslookup lab-web.$NAMESPACE.svc.cluster.local"
  client "nslookup lab-web.$NAMESPACE.svc.cluster.local $dns_pod_ip"
}

# Step 11: Map it to the networking labs.
# Prints each piece found in Steps 4-10 next to the networking lab that built the same thing by
# hand, with this cluster's own values, so the whole path of a request is in one place.
map_to_labs() {
  step "Step 11: Map it to the networking labs"
  local client_ip ns idx svc_ip
  client_ip=$(field pod/lab-client '{.status.podIP}')
  ns=$(pod_netns "$CLIENT_NODE" lab-client)
  idx=$(kubectl --context "$CONTEXT" -n "$NAMESPACE" exec lab-client -- cat /sys/class/net/eth0/iflink | tr -d '\r')
  svc_ip=$(field service/lab-web '{.spec.clusterIP}')
  local row='%-26s %-44s %s\n'
  echo "Client pod lab-client: $client_ip on $CLIENT_NODE"
  printf "$row" "Kubernetes piece" "In this cluster" "Networking lab"
  printf "$row" "Pod network" "$ns" "2 network-namespaces"
  printf "$row" "Pod eth0 and node end" "veth pair, node interface $idx" "3 veth-pairs"
  printf "$row" "Pods on one node" "a /32 route per pod, no bridge (ptp)" "4 linux-bridge does it with a bridge"
  printf "$row" "CNI plugin" "/etc/cni/net.d/10-kindnet.conflist" "7 bridge-cni-in-bash"
  printf "$row" "Pods on different nodes" "a route per node /24, ip_forward=1" "5 ip-forwarding-routing"
  printf "$row" "Pods to the outside" "KIND-MASQ-AGENT, MASQUERADE" "6 iptables-nat-masquerade"
  printf "$row" "Service $svc_ip" "KUBE-SVC/KUBE-SEP DNAT, conntrack" "6 iptables-nat-masquerade (SNAT there)"
  printf "$row" "Overlay" "none, the nodes share one L2 network" "9 vxlan-overlay when they don't"
}

# Step 12: Clean up (deletes the namespace).
# Deleting the namespace deletes the pods and the Service; kube-proxy removes the Service's
# iptables rules and the CNI plugin removes the pods' veths and namespaces. The cluster stays
# for the next labs. Safe to run when nothing exists.
cleanup() {
  step "Step 12: Clean up (deletes the namespace $NAMESPACE)"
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
  start_pods
  pod_namespace
  find_veth
  cross_node
  masquerade_rules
  service_rules
  conntrack_dnat
  coredns_path
  map_to_labs

  echo
  echo "Done. Run './run.sh cleanup' to delete the namespace $NAMESPACE."
}

main "$@"
