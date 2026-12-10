#!/usr/bin/env bash
# Gateway API - the same routing as the Ingress lab, split by role, with canaries and header
# matches as standard fields instead of controller annotations.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    remove the routes, Gateway, Envoy Gateway, the CRDs and cloud-provider-kind (Step 12)
#
# Needs the cluster from ../cluster-setup. Every command is printed before it runs, and every
# kubectl and helm command names the kind context explicitly, so it can never act on another
# cluster.
set -euo pipefail

# ---- Configuration (keep in sync with README.md and the manifests) ----
CLUSTER_NAME="lab-k8s"
CONTEXT="kind-$CLUSTER_NAME"
CONTROLLER_NS="lab-envoy-gateway"      # Envoy Gateway, and the Envoy proxies it starts
INFRA_NS="lab-gateway-infra"           # the Gateway
APPS_NS="lab-gateway-apps"             # the apps and their HTTPRoutes
OTHER_NS="lab-gateway-other"           # a team the Gateway doesn't accept routes from
GATEWAY="lab-gateway"
GATEWAY_CLASS="lab-envoy"
RELEASE="lab-eg"
CHART="oci://docker.io/envoyproxy/gateway-helm"
CHART_VERSION="v1.10.0"                # Envoy Gateway v1.10.0, Gateway API v1.6.1 CRDs
CCM_NAME="lab-cloud-provider-kind"     # the container that implements LoadBalancer Services on kind
CCM_IMAGE="registry.k8s.io/cloud-provider-kind/cloud-controller-manager:v0.12.0"
CRD_GROUPS='\.gateway\.networking\.k8s\.io$|\.gateway\.networking\.x-k8s\.io$|\.gateway\.envoyproxy\.io$'
GW_IP=""                               # the Gateway's address, set in Step 6 (or on first use)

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

# Run kubectl in the apps' namespace: ka <kubectl arguments...>.
ka() { kc -n "$APPS_NS" "$@"; }

# Run helm against the lab cluster only: hc <helm arguments...>.
hc() { show helm --kube-context "$CONTEXT" "$@"; }

# Return success if the given command is on PATH.
have() { command -v "$1" >/dev/null 2>&1; }

# Return success if the kind cluster exists.
cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

# Return success if the namespace exists: ns_exists <namespace>.
ns_exists() { kubectl --context "$CONTEXT" get namespace "$1" >/dev/null 2>&1; }

# Return success if the Helm release exists.
release_exists() { helm --kube-context "$CONTEXT" -n "$CONTROLLER_NS" status "$RELEASE" >/dev/null 2>&1; }

# Return success if the cloud-provider-kind container exists (running or not).
ccm_exists() { [[ -n "$(docker ps -aq --filter "name=^${CCM_NAME}$")" ]]; }

# List containers on the kind network that are neither kind nodes nor cloud-provider-kind:
# the load balancer containers that cloud-provider-kind creates for LoadBalancer Services.
lb_containers() {
  docker ps --filter network=kind --format '{{.Names}}' \
    | grep -Ev -e '-control-plane$' -e '-worker[0-9]*$' -e "^${CCM_NAME}$" || true
}

# Print the Gateway's address, which the controller copies from its Envoy proxy's LoadBalancer.
gateway_ip() {
  kubectl --context "$CONTEXT" -n "$INFRA_NS" get gateway "$GATEWAY" -o jsonpath='{.status.addresses[0].value}'
}

# Send one HTTP request through the Gateway and print only the lines that show where it went:
# req <host> <path> [extra curl arguments...]. --resolve sends it to the Gateway's IP with the
# given host name, as a browser would after a DNS lookup.
req() {
  local host=$1 path=$2
  shift 2
  [[ -n "$GW_IP" ]] || GW_IP=$(gateway_ip)
  echo "\$ curl -si --resolve $host:80:$GW_IP $* http://$host$path"
  curl -si --max-time 5 --resolve "$host:80:$GW_IP" "$@" "http://$host$path" \
    | grep -E '^(HTTP/|Name:|GET |Host:|X-Forwarded-Proto:|X-Envoy-Original-Path:)' || true
  echo
}

# Print each route's status for its parent Gateway: route_status <namespace> <route>.
route_status() {
  kc -n "$1" get httproute "$2" \
    -o jsonpath='{range .status.parents[*].conditions[*]}{.type}={.status} ({.reason}): {.message}{"\n"}{end}'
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
# Stops if kind, kubectl, docker, helm or curl is missing, or if the cluster from the
# cluster-setup lab does not exist. helm installs Envoy Gateway from an OCI registry, and curl
# sends requests from the host. It also stops if kube-proxy or CoreDNS isn't ready. Lab 10
# must be cleaned up first: it uses the same cloud-provider-kind container.
check_cluster() {
  step "Step 1: Check the tools and the cluster"
  local tool
  for tool in kind kubectl docker helm curl; do
    have "$tool" || { echo "$tool not found, install it first" >&2; exit 1; }
  done
  cluster_exists || { echo "cluster $CLUSTER_NAME not found, run ../cluster-setup/run.sh first" >&2; exit 1; }
  if ns_exists lab-traefik; then
    echo "Lab 10 (ingress) is still installed; run ../ingress/run.sh cleanup first" >&2
    exit 1
  fi
  kc get nodes
  check_system_pods
}

# Step 2: Create the namespaces.
# One per role: the controller, the Gateway, the apps, and a second team. lab-gateway-apps
# carries the label gateway-access=true, which the Gateway in Step 6 requires from any
# namespace that wants to attach routes; lab-gateway-other doesn't.
create_namespaces() {
  step "Step 2: Create the namespaces"
  show cat namespace.yaml
  kc apply -f namespace.yaml
  kc get namespaces -l lab=gateway-api --show-labels
}

# Step 3: Start cloud-provider-kind for LoadBalancer Services.
# Envoy Gateway exposes each Gateway's Envoy proxy through a LoadBalancer Service, which needs
# cloud-provider-kind on kind (as in labs 6 and 10). cloud-provider-kind v0.12 also has a
# Gateway API controller of its own; it is turned off, so Envoy Gateway is the only one, and
# its Ingress class is not made the default.
start_load_balancer() {
  step "Step 3: Start cloud-provider-kind for LoadBalancer Services"
  if ccm_exists; then
    echo "Container $CCM_NAME already exists"
    show docker start "$CCM_NAME"
  else
    show docker run -d --name "$CCM_NAME" --network kind \
      -v /var/run/docker.sock:/var/run/docker.sock "$CCM_IMAGE" \
      --gateway-channel disabled --enable-default-ingress=false
  fi
  show docker ps --filter "name=^${CCM_NAME}$" --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}'
}

# Step 4: Install Envoy Gateway and the Gateway API CRDs.
# Unlike Ingress, the Gateway API is not built into Kubernetes: its kinds (GatewayClass,
# Gateway, HTTPRoute and more) are CRDs, released by the Kubernetes project on their own
# schedule. The Envoy Gateway chart, pulled from Docker Hub as an OCI artifact and pinned,
# installs the CRDs of the Gateway API version it supports (v1.6.1, experimental channel, which
# includes the standard kinds) next to its own, and the controller.
install_controller() {
  step "Step 4: Install Envoy Gateway and the Gateway API CRDs"
  hc upgrade --install "$RELEASE" "$CHART" --version "$CHART_VERSION" \
    -n "$CONTROLLER_NS" --wait --timeout 5m
  kc -n "$CONTROLLER_NS" wait --for=condition=Available deployment/envoy-gateway --timeout=180s
  kc -n "$CONTROLLER_NS" get pods
  echo "\$ kubectl --context $CONTEXT get crd -o name | grep -E '$CRD_GROUPS'"
  kubectl --context "$CONTEXT" get crd -o name | grep -E "$CRD_GROUPS" || true
  kc get crd gateways.gateway.networking.k8s.io \
    -o jsonpath='{.metadata.annotations.gateway\.networking\.k8s\.io/bundle-version} {.metadata.annotations.gateway\.networking\.k8s\.io/channel}{"\n"}'
}

# Step 5: Create the GatewayClass (the infrastructure provider's part).
# Cluster-scoped, like an IngressClass: it names the controller that serves Gateways of this
# class. The controller marks the class Accepted in its status when it takes it on.
create_gatewayclass() {
  step "Step 5: Create the GatewayClass (the infrastructure provider's part)"
  show cat gatewayclass.yaml
  kc apply -f gatewayclass.yaml
  kc wait --for=condition=Accepted "gatewayclass/$GATEWAY_CLASS" --timeout=60s
  kc get gatewayclass
}

# Step 6: Create the Gateway (the cluster operator's part).
# A Gateway is one entry point: listeners (port, protocol, optional host name and TLS) and a
# rule for which namespaces may attach routes. Envoy Gateway starts an Envoy proxy for it in
# its own namespace, a Deployment and a LoadBalancer Service, and once that has an IP marks the
# Gateway Programmed and writes the address into its status. It has no routes yet, so it
# serves nothing.
create_gateway() {
  step "Step 6: Create the Gateway (the cluster operator's part)"
  show cat gateway.yaml
  kc apply -f gateway.yaml
  kc -n "$INFRA_NS" wait --for=condition=Programmed "gateway/$GATEWAY" --timeout=180s
  kc -n "$INFRA_NS" get gateway "$GATEWAY"
  echo "What the controller started for it:"
  kc -n "$CONTROLLER_NS" get deployments,services \
    -l "gateway.envoyproxy.io/owning-gateway-name=$GATEWAY,gateway.envoyproxy.io/owning-gateway-namespace=$INFRA_NS"
  GW_IP=$(gateway_ip)
  echo "The Gateway's address: $GW_IP"
}

# Step 7: Deploy the apps.
# shop, shop-v2 and blog, each a whoami Deployment with a ClusterIP Service, in the app
# team's namespace.
deploy_apps() {
  step "Step 7: Deploy the apps"
  ka apply -f apps.yaml
  local app
  for app in lab-shop lab-shop-v2 lab-blog; do
    ka rollout status "deployment/$app" --timeout=180s
  done
  ka get pods,services
}

# Step 8: Route by host name with HTTPRoutes (the app team's part).
# Each HTTPRoute names its parent Gateway in another namespace (parentRefs) and the host names
# it serves. The Gateway checks its allowedRoutes and accepts them; the route's status shows
# Accepted and ResolvedRefs (its backends exist), and the listener counts its attached routes.
host_routing() {
  step "Step 8: Route by host name with HTTPRoutes (the app team's part)"
  show cat routes-hosts.yaml
  ka apply -f routes-hosts.yaml
  sleep 3
  ka get httproutes
  route_status "$APPS_NS" lab-shop
  kc -n "$INFRA_NS" get gateway "$GATEWAY" \
    -o jsonpath='{range .status.listeners[*]}listener {.name}: {.attachedRoutes} attached routes{"\n"}{end}'
  req shop.lab.test /
  req blog.lab.test /
  req nothing.lab.test /
}

# Step 9: Route by path, and rewrite with a standard filter.
# The same paths as lab 10: PathPrefix matches whole path elements, Exact one path. The /api
# rule carries a URLRewrite filter that replaces the matched prefix with /, so /api/posts
# reaches blog as /posts. In lab 10 that needed a Traefik Middleware and annotation; here it is
# a field of the API, the same on every conformant implementation.
path_routing() {
  step "Step 9: Route by path, and rewrite with a standard filter"
  show cat route-paths.yaml
  ka apply -f route-paths.yaml
  sleep 3
  route_status "$APPS_NS" lab-www
  req www.lab.test /shop/cart
  req www.lab.test /shopping
  req www.lab.test /about
  req www.lab.test /about/team
  req www.lab.test /api/posts
}

# Step 10: Split traffic 90/10 and route by header.
# Replaces the shop route with two rules. Requests with x-version: v2 always reach shop-v2;
# the rest are split by backend weight, 90 to shop and 10 to shop-v2, a canary rollout without
# touching the Deployments. Of 100 requests about 10 land on v2; the split is per request and
# random, so the count varies.
canary_split() {
  step "Step 10: Split traffic 90/10 and route by header"
  show cat route-shop-canary.yaml
  ka apply -f route-shop-canary.yaml
  sleep 3
  req shop.lab.test / -H "x-version: v2"
  [[ -n "$GW_IP" ]] || GW_IP=$(gateway_ip)
  echo "\$ for i in \$(seq 100); do curl -s --resolve shop.lab.test:80:$GW_IP http://shop.lab.test/ | grep '^Name:'; done | sort | uniq -c"
  local i
  for i in $(seq 100); do
    curl -s --max-time 5 --resolve "shop.lab.test:80:$GW_IP" http://shop.lab.test/ | grep '^Name:' || true
  done | sort | uniq -c
}

# Step 11: See the Gateway refuse a route from another namespace.
# A team in lab-gateway-other, whose namespace lacks the gateway-access label, tries to claim
# shop.lab.test. The Gateway's allowedRoutes rejects it: the route's status says
# Accepted=False with reason NotAllowedByListeners, and traffic for the host is unchanged. This
# is the role split at work: the operator decides who may publish on the Gateway.
refused_route() {
  step "Step 11: See the Gateway refuse a route from another namespace"
  show cat route-other.yaml
  kc apply -f route-other.yaml
  sleep 3
  route_status "$OTHER_NS" lab-takeover
  req shop.lab.test / -H "x-version: v2"
}

# Step 12: Clean up (deletes everything the lab added).
# Order matters. The route and app namespaces go first, then the Gateway while Envoy Gateway
# still runs, so it removes the Envoy proxy and the GatewayClass's finalizer; then Helm
# uninstalls the controller. Helm never deletes CRDs, so the Gateway API and Envoy Gateway CRDs
# are deleted by group, then the namespaces, cloud-provider-kind's IngressClass and the
# cloud-provider-kind container. Safe to run when nothing exists.
cleanup() {
  step "Step 12: Clean up (routes, Gateway, Envoy Gateway, Gateway API CRDs, $CCM_NAME)"
  if cluster_exists; then
    local ns
    for ns in "$OTHER_NS" "$APPS_NS" "$INFRA_NS"; do
      if ns_exists "$ns"; then kc delete namespace "$ns" --wait=true; fi
    done
    if kubectl --context "$CONTEXT" get gatewayclass "$GATEWAY_CLASS" >/dev/null 2>&1; then
      if ! kc delete gatewayclass "$GATEWAY_CLASS" --wait=true --timeout=60s; then
        echo "The GatewayClass kept its finalizer; removing it"
        kc patch gatewayclass "$GATEWAY_CLASS" --type=merge -p '{"metadata":{"finalizers":null}}'
      fi
    fi
    if release_exists; then
      hc uninstall "$RELEASE" -n "$CONTROLLER_NS" --wait
    else
      echo "Helm release $RELEASE does not exist"
    fi
    local crds
    crds=$(kubectl --context "$CONTEXT" get crd -o name | grep -E "$CRD_GROUPS" || true)
    if [[ -n "$crds" ]]; then
      # shellcheck disable=SC2086  # one argument per CRD
      kc delete $crds
    else
      echo "No Gateway API or Envoy Gateway CRDs"
    fi
    kc delete namespace -l lab=gateway-api --wait=true --ignore-not-found
    kc delete ingressclass cloud-provider-kind --ignore-not-found
  else
    echo "Cluster $CLUSTER_NAME does not exist"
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
  create_namespaces
  start_load_balancer
  install_controller
  create_gatewayclass
  create_gateway
  deploy_apps
  host_routing
  path_routing
  canary_split
  refused_route

  echo
  echo "Done. Run './run.sh cleanup' to remove everything the lab added."
}

main "$@"
