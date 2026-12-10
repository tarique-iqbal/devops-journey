#!/usr/bin/env bash
# Ingress - route HTTP by host and path to several Services through one entry point, with TLS.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    remove the apps, Traefik, its CRDs and cloud-provider-kind (Step 12)
#
# Needs the cluster from ../cluster-setup. Every command is printed before it runs, and every
# kubectl and helm command names the kind context explicitly, so it can never act on another
# cluster.
set -euo pipefail

# ---- Configuration (keep in sync with README.md and the manifests) ----
CLUSTER_NAME="lab-k8s"
CONTEXT="kind-$CLUSTER_NAME"
NAMESPACE="lab-ingress"                # the apps and their Ingresses
CONTROLLER_NS="lab-traefik"            # the ingress controller
RELEASE="lab-traefik"                  # Helm release; also the name of Traefik's Deployment and Service
CHART_REPO="https://traefik.github.io/charts"
CHART_VERSION="43.1.0"                 # Traefik v3.8.0
CCM_NAME="lab-cloud-provider-kind"     # the container that implements LoadBalancer Services on kind
CCM_IMAGE="registry.k8s.io/cloud-provider-kind/cloud-controller-manager:v0.12.0"
DASHBOARD_PORT=18080                   # local port for kubectl port-forward to Traefik's API in Step 11
LB_IP=""                               # Traefik's load balancer IP, set in Step 6 (or on first use)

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

# Run kubectl in the apps' namespace: kn <kubectl arguments...>.
kn() { kc -n "$NAMESPACE" "$@"; }

# Run helm against the lab cluster only: hc <helm arguments...>.
hc() { show helm --kube-context "$CONTEXT" "$@"; }

# Return success if the given command is on PATH.
have() { command -v "$1" >/dev/null 2>&1; }

# Return success if the kind cluster exists.
cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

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

# Print the external IP of Traefik's LoadBalancer Service.
lb_ip() {
  kubectl --context "$CONTEXT" -n "$CONTROLLER_NS" get service "$RELEASE" \
    -o jsonpath='{.status.loadBalancer.ingress[0].ip}'
}

# Send one HTTP request through Traefik and print only the lines that show where it went:
# req <host> <path> [extra curl arguments...]. --resolve makes curl connect to the load
# balancer IP while using the host name for the Host header and TLS, as a browser would after a
# DNS lookup. whoami's answer gives its Name, the request line and headers it received.
req() {
  local host=$1 path=$2 scheme=http port=80
  shift 2
  [[ -n "$LB_IP" ]] || LB_IP=$(lb_ip)
  if [[ " $* " == *" --tls "* ]]; then scheme=https; port=443; fi
  local args=()
  local a
  for a in "$@"; do [[ "$a" == --tls ]] || args+=("$a"); done
  echo "\$ curl -si --resolve $host:$port:$LB_IP ${args[*]} $scheme://$host$path"
  curl -si --max-time 5 --resolve "$host:$port:$LB_IP" "${args[@]}" "$scheme://$host$path" \
    | grep -E '^(HTTP/|Name:|GET |Host:|X-Forwarded-(Prefix|Proto):)|page not found' || true
  echo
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
# Stops if kind, kubectl, docker, helm, curl, openssl or jq is missing, or if the cluster from
# the cluster-setup lab does not exist. helm installs Traefik, curl sends requests from the
# host, openssl makes the self-signed certificate for Step 9, and jq reads Traefik's API in
# Step 11. It also stops if kube-proxy or
# CoreDNS isn't ready, since Traefik reaches the apps through their Services.
check_cluster() {
  step "Step 1: Check the tools and the cluster"
  local tool
  for tool in kind kubectl docker helm curl openssl jq; do
    have "$tool" || { echo "$tool not found, install it first" >&2; exit 1; }
  done
  cluster_exists || { echo "cluster $CLUSTER_NAME not found, run ../cluster-setup/run.sh first" >&2; exit 1; }
  kc get nodes
  check_system_pods
}

# Step 2: Create the namespaces.
# lab-ingress holds the apps and their Ingress objects, lab-traefik the controller. Splitting
# them is the usual layout: one controller, installed once, serves Ingresses from every
# namespace. Both are labeled lab=ingress so cleanup can find them.
create_namespaces() {
  step "Step 2: Create the namespaces $NAMESPACE and $CONTROLLER_NS"
  show cat namespace.yaml
  kc apply -f namespace.yaml
}

# Step 3: Start cloud-provider-kind for LoadBalancer Services.
# The ingress controller is itself reached through a LoadBalancer Service (as in lab 6, Step 8,
# and as on EKS, where the AWS Load Balancer Controller fills this role). cloud-provider-kind
# v0.12 also ships its own Ingress and Gateway controllers; this lab wants Traefik to be the
# only one, so it turns off the Gateway controller and stops its IngressClass from being the
# default. It still creates the IngressClass cloud-provider-kind, which Step 4 lists.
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

# Step 4: Install Traefik, the ingress controller.
# Kubernetes stores Ingress objects but does nothing with them; an ingress controller watches
# them and configures a proxy. Helm installs Traefik from its chart, pinned to a version, with
# the settings in traefik-values.yaml: an IngressClass named traefik, a LoadBalancer Service,
# access logs and the dashboard. The chart also installs Traefik's CRDs (traefik.io and
# hub.traefik.io), which Helm never deletes on uninstall, so cleanup removes them by group.
install_controller() {
  step "Step 4: Install Traefik, the ingress controller"
  show cat traefik-values.yaml
  hc upgrade --install "$RELEASE" traefik --repo "$CHART_REPO" --version "$CHART_VERSION" \
    -n "$CONTROLLER_NS" -f traefik-values.yaml --wait --timeout 5m
  kc -n "$CONTROLLER_NS" get pods,services
  kc -n "$CONTROLLER_NS" wait --for=jsonpath='{.status.loadBalancer.ingress}' "service/$RELEASE" --timeout=180s
  kc get ingressclass
  echo "\$ kubectl --context $CONTEXT get crd -o name | grep -E '\.traefik\.io\$'"
  kubectl --context "$CONTEXT" get crd -o name | grep -E '\.traefik\.io$' || true
}

# Step 5: Deploy the apps.
# Three whoami apps (shop, blog and default), each with a ClusterIP Service. whoami answers
# with its name, the request line and the headers it got, so every answer in the next steps
# shows which app the Ingress chose and what the request looked like when it arrived.
deploy_apps() {
  step "Step 5: Deploy the apps"
  kn apply -f apps.yaml
  local app
  for app in lab-shop lab-blog lab-default; do
    kn rollout status "deployment/$app" --timeout=180s
  done
  kn get pods,services
}

# Step 6: Route by host name.
# One Ingress with two rules: shop.lab.test to lab-shop, blog.lab.test to lab-blog. Every
# request reaches the same IP, the load balancer in front of Traefik; Traefik picks the rule by
# the Host header. Traefik writes that IP into the Ingress's status, shown as ADDRESS. A host
# with no rule gets Traefik's own 404.
host_routing() {
  step "Step 6: Route by host name"
  show cat ingress-hosts.yaml
  kn apply -f ingress-hosts.yaml
  kn wait --for=jsonpath='{.status.loadBalancer.ingress}' ingress/lab-hosts --timeout=60s
  kn get ingress lab-hosts
  LB_IP=$(lb_ip)
  echo "Traefik's load balancer IP: $LB_IP"
  req shop.lab.test /
  req blog.lab.test /
  req nothing.lab.test /
}

# Step 7: Route by path, with Prefix and Exact.
# One host, www.lab.test, and paths sent to different apps. pathType Prefix matches whole path
# elements, so /shop matches /shop/cart but not /shopping; Exact matches one path only. The
# app gets the full original path. ImplementationSpecific, the third type, leaves the meaning
# to the controller and isn't portable.
path_routing() {
  step "Step 7: Route by path, with Prefix and Exact"
  show cat ingress-paths.yaml
  kn apply -f ingress-paths.yaml
  sleep 2
  req www.lab.test /shop
  req www.lab.test /shop/cart
  req www.lab.test /shopping
  req www.lab.test /blog/2026/hello
  req www.lab.test /about
  req www.lab.test /about/team
}

# Step 8: Catch everything else with a default backend.
# spec.defaultBackend names a Service for requests that match no rule of any Ingress of this
# class: an unknown host, or a known host with an unknown path. Without one, the controller
# answers 404 itself, as in Steps 6 and 7.
default_backend() {
  step "Step 8: Catch everything else with a default backend"
  show cat ingress-default.yaml
  kn apply -f ingress-default.yaml
  sleep 2
  req nothing.lab.test /
  req www.lab.test /shopping
  req shop.lab.test /still-shop
}

# Step 9: Terminate TLS with a self-signed certificate.
# openssl makes a certificate for secure.lab.test, valid for one day; it goes into a Secret of
# type kubernetes.io/tls (tls.crt and tls.key), which the Ingress names under spec.tls. Traefik
# picks the certificate by the TLS SNI name, decrypts the request and sends plain HTTP to the
# app, adding X-Forwarded-Proto: https. curl trusts the certificate with --cacert. A host with
# no certificate gets Traefik's built-in default certificate instead.
tls_termination() {
  step "Step 9: Terminate TLS with a self-signed certificate"
  local dir
  dir=$(mktemp -d)
  show openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=secure.lab.test" \
    -addext "subjectAltName=DNS:secure.lab.test" -keyout "$dir/tls.key" -out "$dir/tls.crt" 2>/dev/null
  echo "\$ kubectl --context $CONTEXT -n $NAMESPACE create secret tls lab-tls --cert $dir/tls.crt --key $dir/tls.key --dry-run=client -o yaml | kubectl apply -f -"
  kubectl --context "$CONTEXT" -n "$NAMESPACE" create secret tls lab-tls \
    --cert "$dir/tls.crt" --key "$dir/tls.key" --dry-run=client -o yaml \
    | kubectl --context "$CONTEXT" apply -f -
  kn get secret lab-tls
  show cat ingress-tls.yaml
  kn apply -f ingress-tls.yaml
  sleep 2
  req secure.lab.test / --tls --cacert "$dir/tls.crt"
  echo "The certificate each host gets:"
  local host
  for host in secure.lab.test nothing.lab.test; do
    echo "\$ curl -skv --resolve $host:443:$LB_IP https://$host/ 2>&1 | grep -E 'subject:|issuer:'"
    curl -skv --max-time 5 --resolve "$host:443:$LB_IP" "https://$host/" 2>&1 | grep -E 'subject:|issuer:' || true
  done
  rm -rf "$dir"
}

# Step 10: Rewrite the path with a controller-specific annotation.
# The Ingress API has fields for host, path, backend and TLS only. Anything more (rewrites,
# redirects, auth, rate limits) is controller-specific: with Traefik, a Middleware object and
# an annotation naming it; with another controller, different annotations that Traefik would
# ignore. Here /api is stripped, so www.lab.test/api/posts reaches lab-blog as /posts, with the
# removed prefix in X-Forwarded-Prefix. The two Ingresses for www.lab.test are merged.
rewrite_path() {
  step "Step 10: Rewrite the path with a controller-specific annotation"
  show cat middleware-strip-api.yaml ingress-rewrite.yaml
  kn apply -f middleware-strip-api.yaml -f ingress-rewrite.yaml
  sleep 2
  req www.lab.test /api/posts
  req www.lab.test /blog/posts
  kn get ingress
}

# Step 11: See the Ingresses through the controller's eyes.
# Traefik's service account may list and watch Ingresses, Services and EndpointSlices in every
# namespace; it turns each Ingress rule into a router (a match rule) and each backend into a
# service (a list of pod IPs, read from EndpointSlices, so it skips the Service's ClusterIP).
# Its API, reached with port-forward on the unexposed traefik entrypoint, lists the routers;
# its access log shows the requests from the earlier steps.
controller_view() {
  step "Step 11: See the Ingresses through the controller's eyes"
  local sa="system:serviceaccount:$CONTROLLER_NS:$RELEASE"
  kc auth can-i watch ingresses.networking.k8s.io --all-namespaces --as "$sa" || true
  kc auth can-i list endpointslices.discovery.k8s.io --all-namespaces --as "$sa" || true
  echo "\$ kubectl --context $CONTEXT -n $CONTROLLER_NS port-forward deployment/$RELEASE $DASHBOARD_PORT:8080 &"
  kubectl --context "$CONTEXT" -n "$CONTROLLER_NS" port-forward "deployment/$RELEASE" "$DASHBOARD_PORT:8080" >/dev/null &
  local pf=$!
  sleep 3
  echo "\$ curl -s http://localhost:$DASHBOARD_PORT/api/http/routers | jq ..."
  curl -s --max-time 5 "http://localhost:$DASHBOARD_PORT/api/http/routers" \
    | jq -r '.[] | select(.provider == "kubernetes") | "\(.rule)  ->  \(.service)"' \
    || echo "(could not read the routers; see Troubleshooting in README.md)"
  echo "\$ curl -s http://localhost:$DASHBOARD_PORT/api/http/services | jq ..."
  curl -s --max-time 5 "http://localhost:$DASHBOARD_PORT/api/http/services" \
    | jq -r '.[] | select(.provider == "kubernetes") | "\(.name): \([.loadBalancer.servers[]?.url] | join(" "))"' \
    || true
  kill "$pf" 2>/dev/null || true
  wait "$pf" 2>/dev/null || true
  echo "Open the dashboard yourself with the same port-forward and http://localhost:$DASHBOARD_PORT/dashboard/"
  kc -n "$CONTROLLER_NS" logs "deployment/$RELEASE" --tail=8
}

# Step 12: Clean up (deletes the apps, Traefik, its CRDs and cloud-provider-kind).
# Deletes the Ingresses and apps with their namespace, uninstalls Traefik (its Service goes, so
# cloud-provider-kind removes the load balancer container), deletes the controller namespace,
# Traefik's CRDs and cloud-provider-kind's IngressClass, and then cloud-provider-kind itself.
# The cluster stays for the next labs. Safe to run when nothing exists.
cleanup() {
  step "Step 12: Clean up (namespaces $NAMESPACE and $CONTROLLER_NS, Traefik and its CRDs, $CCM_NAME)"
  if cluster_exists; then
    if kubectl --context "$CONTEXT" get namespace "$NAMESPACE" >/dev/null 2>&1; then
      kc delete namespace "$NAMESPACE" --wait=true
    fi
    if release_exists; then
      hc uninstall "$RELEASE" -n "$CONTROLLER_NS" --wait
    else
      echo "Helm release $RELEASE does not exist"
    fi
    kc delete namespace -l lab=ingress --wait=true --ignore-not-found
    local crds
    crds=$(kubectl --context "$CONTEXT" get crd -o name | grep -E '\.traefik\.io$' || true)
    if [[ -n "$crds" ]]; then
      # shellcheck disable=SC2086  # one argument per CRD
      kc delete $crds
    else
      echo "No Traefik CRDs"
    fi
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
  deploy_apps
  host_routing
  path_routing
  default_backend
  tls_termination
  rewrite_path
  controller_view

  echo
  echo "Done. Run './run.sh cleanup' to remove the apps, Traefik, its CRDs and $CCM_NAME."
}

main "$@"
