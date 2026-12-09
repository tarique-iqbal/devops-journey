#!/usr/bin/env bash
# Services - give a changing set of pods one stable name and address, inside and outside the cluster.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    delete the lab's namespace and stop cloud-provider-kind (Step 11)
#
# Needs the cluster from ../cluster-setup. Every command is printed before it runs, and every
# kubectl command names the kind context explicitly, so it can never act on another cluster.
set -euo pipefail

# ---- Configuration (keep in sync with README.md and the manifests) ----
CLUSTER_NAME="lab-k8s"
CONTEXT="kind-$CLUSTER_NAME"
NAMESPACE="lab-services"
NODE_PORT=30080
CCM_NAME="lab-cloud-provider-kind"   # the container that implements LoadBalancer Services on kind
CCM_IMAGE="registry.k8s.io/cloud-provider-kind/cloud-controller-manager:v0.12.0"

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

# Read one field of a lab object without printing the command: field <kind/name> <jsonpath>.
field() { kubectl --context "$CONTEXT" -n "$NAMESPACE" get "$1" -o jsonpath="$2"; }

# Return success if the given command is on PATH.
have() { command -v "$1" >/dev/null 2>&1; }

# Return success if the kind cluster exists.
cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

# Return success if the lab's namespace exists.
namespace_exists() { kubectl --context "$CONTEXT" get namespace "$NAMESPACE" >/dev/null 2>&1; }

# Return success if the cloud-provider-kind container exists (running or not).
ccm_exists() { [[ -n "$(docker ps -aq --filter "name=^${CCM_NAME}$")" ]]; }

# List containers on the kind network that are neither kind nodes nor cloud-provider-kind:
# the load balancer containers that cloud-provider-kind creates for LoadBalancer Services.
lb_containers() {
  docker ps --filter network=kind --format '{{.Names}}' \
    | grep -Ev -e '-control-plane$' -e '-worker[0-9]*$' -e "^${CCM_NAME}$" || true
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
# Stops if kind, kubectl, docker or curl is missing, or if the cluster from the cluster-setup
# lab does not exist. curl runs on the host in Steps 7 and 8, to reach the cluster from outside.
# It also stops if kube-proxy or CoreDNS isn't ready, since every Service and DNS name in the
# labs depends on them.
check_cluster() {
  step "Step 1: Check the tools and the cluster"
  have kind || { echo "kind not found, install it first" >&2; exit 1; }
  have kubectl || { echo "kubectl not found, install it first" >&2; exit 1; }
  have docker || { echo "docker not found, install it first" >&2; exit 1; }
  have curl || { echo "curl not found, install it first" >&2; exit 1; }
  cluster_exists || { echo "cluster $CLUSTER_NAME not found, run ../cluster-setup/run.sh first" >&2; exit 1; }
  kc get nodes -o wide
  check_system_pods
}

# Step 2: Create the lab's namespace.
# Everything in this lab goes into the namespace lab-services, so cleanup is one command and
# nothing collides with other labs.
create_namespace() {
  step "Step 2: Create the namespace $NAMESPACE"
  show cat namespace.yaml
  kc apply -f namespace.yaml
}

# Step 3: Start the backend and a client.
# Three agnhost pods answer HTTP on port 8080 with their own name on /hostname. Each pod has its
# own IP, but pods come and go (lab 4), so their IPs are not something clients can rely on. That
# is the problem a Service solves. The client pod is where requests from inside the cluster
# start in the next steps.
create_backend() {
  step "Step 3: Start the backend and a client"
  show cat deployment.yaml
  kn apply -f deployment.yaml
  kn apply -f pod-client.yaml
  kn rollout status deployment/lab-web --timeout=180s
  kn wait --for=condition=Ready pod/lab-client --timeout=120s
  kn get pods -o wide
}

# Step 4: Create a ClusterIP Service.
# A Service selects pods by label (lab 3) and gets a virtual IP from the cluster's service range
# that never changes while the Service exists. No process listens on that IP: kube-proxy on
# every node programs rules (iptables here, lab 9) that pick one ready pod for each new
# connection, so repeated requests land on different pods. 'port' is what clients use (80),
# 'targetPort' is the pod's port (8080, named http).
clusterip_service() {
  step "Step 4: Create a ClusterIP Service"
  show cat service-clusterip.yaml
  kn apply -f service-clusterip.yaml
  kn get service lab-web -o wide
  local ip
  ip=$(field service/lab-web '{.spec.clusterIP}')
  echo "Six requests from the client pod to the ClusterIP $ip:"
  client "for i in 1 2 3 4 5 6; do wget -qO- http://$ip/hostname; echo; done"
}

# Step 5: See the EndpointSlices follow the pods.
# The EndpointSlice controller keeps a list of the IPs and ports of the pods the Service
# selects, with whether each one is ready. kube-proxy reads these lists, not the pods. Scaling
# the Deployment to four adds an endpoint within seconds; applying the manifest again brings it
# back to three. A pod that is not ready stays listed with ready=false and gets no traffic.
endpoint_slices() {
  step "Step 5: See the EndpointSlices follow the pods"
  local columns='{range .items[*].endpoints[*]}{.addresses[0]}  ready={.conditions.ready}  pod={.targetRef.name}  node={.nodeName}{"\n"}{end}'
  kn get endpointslices -l kubernetes.io/service-name=lab-web
  kn get endpointslices -l kubernetes.io/service-name=lab-web -o jsonpath="$columns"
  kn scale deployment lab-web --replicas=4
  kn rollout status deployment/lab-web --timeout=120s
  kn get endpointslices -l kubernetes.io/service-name=lab-web -o jsonpath="$columns"
  kn apply -f deployment.yaml
  kn rollout status deployment/lab-web --timeout=120s
  sleep 2
  kn get endpointslices -l kubernetes.io/service-name=lab-web -o jsonpath="$columns"
}

# Step 6: Reach the Service by name.
# CoreDNS gives every Service the name <service>.<namespace>.svc.cluster.local, pointing at its
# ClusterIP. Each pod's /etc/resolv.conf names the kube-dns Service as its nameserver and lists
# search domains, so from the same namespace 'lab-web' is enough and from another namespace
# 'lab-web.lab-services' is. Names, unlike pod IPs, are what applications are configured with.
service_dns() {
  step "Step 6: Reach the Service by name"
  client "cat /etc/resolv.conf"
  kc -n kube-system get service kube-dns
  client "nslookup lab-web.$NAMESPACE.svc.cluster.local"
  client "wget -qO- http://lab-web/hostname; echo"
  client "wget -qO- http://lab-web.$NAMESPACE/hostname; echo"
}

# Step 7: Open a NodePort.
# A NodePort Service is a ClusterIP Service that also opens one port (30000-32767, here 30080)
# on every node. A request to any node's IP on that port is forwarded to a ready pod, even if
# the pod runs on another node. kind's nodes are Docker containers on the 'kind' network, which
# the Linux host can reach directly, so curl on the host stands in for an outside client.
nodeport_service() {
  step "Step 7: Open a NodePort"
  show cat service-nodeport.yaml
  kn apply -f service-nodeport.yaml
  kn get service lab-web-nodeport
  local ip
  for ip in $(kubectl --context "$CONTEXT" get nodes -o jsonpath='{.items[*].status.addresses[?(@.type=="InternalIP")].address}'); do
    show curl -s --max-time 5 "http://$ip:$NODE_PORT/hostname"
    echo
  done
}

# Step 8: Get an external IP with a LoadBalancer Service.
# A LoadBalancer Service is a NodePort Service plus an external load balancer that sends
# traffic to the node ports. A cloud controller creates that load balancer: on EKS it is the
# AWS Load Balancer Controller. kind has none, so this step starts
# cloud-provider-kind in a container on the kind network. It sees the Service, starts a small
# proxy container with an IP on that network, and writes the IP to the Service's status, where
# it shows as EXTERNAL-IP. Without such a controller the Service stays <pending> forever.
loadbalancer_service() {
  step "Step 8: Get an external IP with a LoadBalancer Service"
  if ccm_exists; then
    echo "Container $CCM_NAME already exists"
    show docker start "$CCM_NAME"
  else
    show docker run -d --name "$CCM_NAME" --network kind \
      -v /var/run/docker.sock:/var/run/docker.sock "$CCM_IMAGE"
  fi
  show cat service-loadbalancer.yaml
  kn apply -f service-loadbalancer.yaml
  kn wait --for=jsonpath='{.status.loadBalancer.ingress}' service/lab-web-lb --timeout=180s
  kn get service lab-web-lb
  echo "Containers on the kind network: the nodes, cloud-provider-kind and the load balancer it started:"
  show docker ps --filter network=kind --format 'table {{.Names}}\t{{.Image}}'
  local ip
  ip=$(field service/lab-web-lb '{.status.loadBalancer.ingress[0].ip}')
  local i
  for i in 1 2 3 4; do
    show curl -s --max-time 5 "http://$ip/hostname"
    echo
  done
}

# Step 9: Point a name outside the cluster with ExternalName.
# An ExternalName Service has no selector, no ClusterIP and no endpoints. CoreDNS answers its
# name with a CNAME record to the external host, so pods can use a cluster-local name
# (lab-docs) for something outside (kubernetes.io), and you can later move that thing into the
# cluster by replacing the Service, without changing the clients.
externalname_service() {
  step "Step 9: Point a name outside the cluster with ExternalName"
  show cat service-externalname.yaml
  kn apply -f service-externalname.yaml
  kn get service lab-docs
  client "nslookup lab-docs.$NAMESPACE.svc.cluster.local" || echo "(the CNAME is shown even if the outside name cannot be resolved)"
}

# Step 10: Trace a request from a name to a pod.
# Puts the pieces together for one request to http://lab-web/hostname: DNS turns the name into
# the ClusterIP, the Service maps port 80 to the target port, the EndpointSlice lists the ready
# pod IPs, and kube-proxy's rules pick one. Lab 9 looks at those rules inside a node.
trace_request() {
  step "Step 10: Trace a request from a name to a pod"
  echo "1. DNS: lab-web.$NAMESPACE.svc.cluster.local resolves to"
  client "nslookup lab-web.$NAMESPACE.svc.cluster.local | tail -n 2"
  echo "2. Service: ClusterIP and port mapping"
  kn get service lab-web -o jsonpath='{.spec.clusterIP}{":"}{.spec.ports[0].port}{" -> targetPort "}{.spec.ports[0].targetPort}{"\n"}'
  echo "3. EndpointSlice: the ready pod IPs and the port behind the name 'http'"
  kn get endpointslices -l kubernetes.io/service-name=lab-web -o jsonpath='{range .items[*]}{range .endpoints[*]}{.addresses[0]} {.targetRef.name}{"\n"}{end}{"port: "}{.ports[0].port}{"\n"}{end}'
  echo "4. The pod that answered:"
  client "wget -qO- http://lab-web/hostname; echo"
}

# Step 11: Clean up (deletes the namespace and stops cloud-provider-kind).
# Deleting the namespace deletes the Services, so cloud-provider-kind removes its load balancer
# container; the script waits up to 30 seconds for that before removing cloud-provider-kind
# itself. The cluster stays for the next labs. Safe to run when nothing exists.
cleanup() {
  step "Step 11: Clean up (deletes the namespace $NAMESPACE and the container $CCM_NAME)"
  if cluster_exists && namespace_exists; then
    kc delete namespace "$NAMESPACE" --wait=true
  else
    echo "Namespace $NAMESPACE (or the cluster $CLUSTER_NAME) does not exist"
  fi
  if ccm_exists; then
    local i
    for i in $(seq 1 15); do
      [[ -z "$(lb_containers)" ]] && break
      sleep 2
    done
    show docker rm -f "$CCM_NAME"
  else
    echo "Container $CCM_NAME does not exist"
  fi
  local leftover
  leftover=$(lb_containers)
  if [[ -n "$leftover" ]]; then
    echo "These containers are still on the kind network; remove them with 'docker rm -f' if they came from this lab:"
    echo "$leftover"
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
  create_backend
  clusterip_service
  endpoint_slices
  service_dns
  nodeport_service
  loadbalancer_service
  externalname_service
  trace_request

  echo
  echo "Done. Run './run.sh cleanup' to delete the namespace $NAMESPACE and stop $CCM_NAME."
}

main "$@"
