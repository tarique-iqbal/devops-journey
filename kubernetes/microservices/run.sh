#!/usr/bin/env bash
# Microservices - a small three-tier app (frontend, API, database) wired together with
# Services, a ConfigMap, a Secret and Gateway API routes, then traced object by object.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    remove the app, Envoy Gateway, the CRDs and cloud-provider-kind (Step 14)
#
# Needs the cluster from ../cluster-setup. Every command is printed before it runs, and every
# kubectl and helm command names the kind context explicitly, so it can never act on another
# cluster.
set -euo pipefail

# ---- Configuration (keep in sync with README.md and the manifests) ----
CLUSTER_NAME="lab-k8s"
CONTEXT="kind-$CLUSTER_NAME"
NS="lab-microservices"                 # the app, its Gateway and its route
CONTROLLER_NS="lab-envoy-gateway"      # Envoy Gateway, and the Envoy proxy it starts
GATEWAY="lab-gateway"
GATEWAY_CLASS="lab-envoy"
HOST="app.lab.test"                    # the app's host name, sent with curl --resolve
RELEASE="lab-eg"
CHART="oci://docker.io/envoyproxy/gateway-helm"
CHART_VERSION="v1.10.0"                # Envoy Gateway v1.10.0, Gateway API v1.6.1 CRDs
CCM_NAME="lab-cloud-provider-kind"     # the container that implements LoadBalancer Services on kind
CCM_IMAGE="registry.k8s.io/cloud-provider-kind/cloud-controller-manager:v0.12.0"
CRD_GROUPS='\.gateway\.networking\.k8s\.io$|\.gateway\.networking\.x-k8s\.io$|\.gateway\.envoyproxy\.io$'
GW_IP=""                               # the Gateway's address, set in Step 9 (or on first use)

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

# Run kubectl in the app's namespace: kn <kubectl arguments...>.
kn() { kc -n "$NS" "$@"; }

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
  kubectl --context "$CONTEXT" -n "$NS" get gateway "$GATEWAY" -o jsonpath='{.status.addresses[0].value}'
}

# Send one request to the app through the Gateway and print the body and status code:
# req <path> [extra curl arguments...]. --resolve sends it to the Gateway's IP with the app's
# host name, as a browser would after a DNS lookup.
req() {
  local path=$1
  shift
  [[ -n "$GW_IP" ]] || GW_IP=$(gateway_ip)
  echo "\$ curl -s --resolve $HOST:80:$GW_IP $* http://$HOST$path"
  curl -s --max-time 5 --resolve "$HOST:80:$GW_IP" -w '[HTTP %{http_code}]\n' "$@" "http://$HOST$path" || true
  echo
}

# Fetch the frontend page through the Gateway and print only its status and <title> line.
page() {
  [[ -n "$GW_IP" ]] || GW_IP=$(gateway_ip)
  echo "\$ curl -s --resolve $HOST:80:$GW_IP http://$HOST/   (showing the status and <title>)"
  curl -s --max-time 5 --resolve "$HOST:80:$GW_IP" -w '[HTTP %{http_code}]\n' "http://$HOST/" \
    | grep -E '<title>|^\[HTTP' || true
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
# Stops if kind, kubectl, docker, helm or curl is missing, or if the cluster from the
# cluster-setup lab does not exist. It also stops if kube-proxy or CoreDNS isn't ready, and if
# lab 10 or lab 11 is still installed: this lab installs Envoy Gateway under the same names as
# lab 11 and uses the same cloud-provider-kind container as labs 6, 10 and 11.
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
  if ns_exists lab-gateway-infra || [[ "$(kubectl --context "$CONTEXT" get namespace "$CONTROLLER_NS" \
      -o jsonpath='{.metadata.labels.lab}' 2>/dev/null || true)" == "gateway-api" ]]; then
    echo "Lab 11 (gateway-api) is still installed; run ../gateway-api/run.sh cleanup first" >&2
    exit 1
  fi
  kc get nodes
  check_system_pods
}

# Step 2: Create the namespaces.
# lab-microservices holds the whole app (all three tiers, the Gateway and the route), since
# one team owns it; lab-envoy-gateway holds the controller, as in lab 11.
create_namespaces() {
  step "Step 2: Create the namespaces"
  show cat namespace.yaml
  kc apply -f namespace.yaml
  kc get namespaces -l lab=microservices
}

# Step 3: Start cloud-provider-kind for LoadBalancer Services.
# Envoy Gateway exposes the Gateway's Envoy proxy through a LoadBalancer Service, which needs
# cloud-provider-kind on kind. Its own Gateway and Ingress controllers are turned off, as in
# lab 11, so Envoy Gateway is the only one.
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

# Step 4: Install Envoy Gateway and create the GatewayClass.
# The same pinned chart as lab 11, which brings the Gateway API CRDs (v1.6.1) and the
# controller, and the same GatewayClass lab-envoy. Lab 11 explains both; here they are the
# platform the app runs on.
install_controller() {
  step "Step 4: Install Envoy Gateway and create the GatewayClass"
  hc upgrade --install "$RELEASE" "$CHART" --version "$CHART_VERSION" \
    -n "$CONTROLLER_NS" --wait --timeout 5m
  kc -n "$CONTROLLER_NS" wait --for=condition=Available deployment/envoy-gateway --timeout=180s
  kc apply -f gatewayclass.yaml
  kc wait --for=condition=Accepted "gatewayclass/$GATEWAY_CLASS" --timeout=60s
  kc get gatewayclass
}

# Step 5: Deploy the database (Valkey with a password and a volume).
# Deployed first, because the API's readiness depends on it. The Secret lab-valkey-auth holds
# the password; Valkey gets it as an environment variable and passes it to --requirepass. The
# headless Service lab-valkey is the name the API will use. A PING without the password is
# refused (NOAUTH), with it answered: the password is enforced.
deploy_database() {
  step "Step 5: Deploy the database (Valkey with a password and a volume)"
  show cat valkey.yaml
  kn apply -f valkey.yaml
  kn rollout status statefulset/lab-valkey --timeout=180s
  kn get statefulset,pods -l app=lab-valkey
  kn get pvc
  echo "Without the password:"
  kn exec lab-valkey-0 -- valkey-cli ping || true
  echo "With the password from the Secret (read inside the pod, not printed):"
  kn exec lab-valkey-0 -- sh -c 'valkey-cli --no-auth-warning -a "$VALKEY_PASSWORD" ping'
}

# Step 6: Configure and deploy the API.
# The code is app.py, a small standard-library Python service; kubectl create configmap
# --from-file turns it into the ConfigMap lab-api-code (rendered with --dry-run and applied,
# so a re-run updates it), mounted into a stock python image: no image to build. Its settings
# come from lab-api-config through envFrom, and the password from the Secret. The pods are
# Ready only once their readiness probe has reached Valkey.
deploy_api() {
  step "Step 6: Configure and deploy the API"
  echo "\$ kubectl --context $CONTEXT -n $NS create configmap lab-api-code --from-file=app.py --dry-run=client -o yaml | kubectl --context $CONTEXT apply -f -"
  kubectl --context "$CONTEXT" -n "$NS" create configmap lab-api-code --from-file=app.py --dry-run=client -o yaml \
    | kubectl --context "$CONTEXT" apply -f -
  show cat api.yaml
  kn apply -f api.yaml
  kn rollout status deployment/lab-api --timeout=180s
  kn get pods -l app=lab-api -o wide
  kn logs deployment/lab-api --tail=5
  echo "The environment the API sees (the password's value hidden):"
  echo "\$ kubectl --context $CONTEXT -n $NS exec deploy/lab-api -- env | grep -E '^(VALKEY|GREETING)' | sed 's/^VALKEY_PASSWORD=.*/VALKEY_PASSWORD=<from the Secret>/'"
  kubectl --context "$CONTEXT" -n "$NS" exec deploy/lab-api -- env | grep -E '^(VALKEY|GREETING)' \
    | sed 's/^VALKEY_PASSWORD=.*/VALKEY_PASSWORD=<from the Secret>/' | sort
}

# Step 7: Deploy the frontend.
# index.html becomes the ConfigMap lab-frontend-html, mounted into nginx's web root. The page
# only knows the path /api; it has no setting for where the API is, because the browser
# reaches both through the same Gateway.
deploy_frontend() {
  step "Step 7: Deploy the frontend"
  echo "\$ kubectl --context $CONTEXT -n $NS create configmap lab-frontend-html --from-file=index.html --dry-run=client -o yaml | kubectl --context $CONTEXT apply -f -"
  kubectl --context "$CONTEXT" -n "$NS" create configmap lab-frontend-html --from-file=index.html --dry-run=client -o yaml \
    | kubectl --context "$CONTEXT" apply -f -
  show cat frontend.yaml
  kn apply -f frontend.yaml
  kn rollout status deployment/lab-frontend --timeout=180s
  kn get pods -L tier -o wide
}

# Step 8: Call the tiers inside the cluster.
# From a frontend pod (nginx:alpine has busybox's wget and nslookup): the API's Service name
# resolves to one ClusterIP, which kube-proxy spreads over both API pods (the pod field
# changes); the headless lab-valkey resolves straight to the database pod's IP. Short names
# work because the pods share the namespace; the full name works from anywhere. The short
# name is looked up with getent, which resolves it the way an app does (search list, stop at
# the first answer); busybox nslookup tries every search domain, including the host's, and
# exits 1 on the NXDOMAINs even though the first one answered.
test_inside() {
  step "Step 8: Call the tiers inside the cluster"
  kn get services
  kn exec deploy/lab-frontend -- nslookup lab-api.lab-microservices.svc.cluster.local
  kn exec deploy/lab-frontend -- getent hosts lab-valkey
  local i
  for i in 1 2 3 4; do
    kn exec deploy/lab-frontend -- wget -qO- http://lab-api/api/info
  done
}

# Step 9: Publish the app with a Gateway and an HTTPRoute.
# One Gateway for app.lab.test, and one route: /api to the API, everything else to the
# frontend. Envoy Gateway starts an Envoy proxy with a LoadBalancer Service for the Gateway and
# writes its IP into the Gateway's status. The route reports Accepted and ResolvedRefs (both
# Services exist).
create_gateway() {
  step "Step 9: Publish the app with a Gateway and an HTTPRoute"
  show cat gateway.yaml
  kn apply -f gateway.yaml
  kn wait --for=condition=Programmed "gateway/$GATEWAY" --timeout=180s
  kn get gateway,httproute
  kn get httproute lab-app \
    -o jsonpath='{range .status.parents[*].conditions[*]}{.type}={.status} ({.reason}){"\n"}{end}'
  GW_IP=$(gateway_ip)
  echo "The Gateway's address: $GW_IP"
}

# Step 10: Use the app end to end.
# From the host, as a browser would: the page comes from the frontend, /api/info and the notes
# from the API, which stores them in Valkey. The visit counter is one key in Valkey, so it
# counts on whichever API pod answers: the API pods hold no state of their own. Open
# http://app.lab.test/ in a browser after adding the Gateway's IP to /etc/hosts to see the page.
use_app() {
  step "Step 10: Use the app end to end"
  page
  req /api/info
  req /api/info
  req /api/notes -X POST --data-binary 'first note, through the Gateway'
  req /api/notes -X POST --data-binary 'second note'
  req /api/notes
  req /api/nothing
  echo "Browser: add '$GW_IP $HOST' to /etc/hosts, then open http://$HOST/"
}

# Step 11: Trace which object connects which parts.
# The goal of the lab: follow a request from the outside in. Gateway (address and listener) ->
# HTTPRoute (host and path rules) -> Service (selector) -> EndpointSlice (the Ready pod IPs) ->
# pods. Then what the API itself is wired to: the ConfigMap and Secret it reads, the Service
# name of the database, and the claim that holds the data.
trace_wiring() {
  step "Step 11: Trace which object connects which parts"
  echo "Gateway -> its address and listener:"
  kn get gateway "$GATEWAY" \
    -o jsonpath='{.status.addresses[0].value}:{.spec.listeners[0].port} for {.spec.listeners[0].hostname}{"\n"}'
  echo "HTTPRoute -> which path goes to which Service:"
  kn get httproute lab-app \
    -o jsonpath='{range .spec.rules[*]}{.matches[0].path.type} {.matches[0].path.value} -> Service {.backendRefs[0].name}:{.backendRefs[0].port}{"\n"}{end}'
  echo "Service -> its selector:"
  kn get services -o custom-columns='SERVICE:.metadata.name,TYPE:.spec.type,CLUSTER-IP:.spec.clusterIP,SELECTOR:.spec.selector'
  echo "EndpointSlice -> the Ready pod IPs behind each Service:"
  kn get endpointslices -l 'kubernetes.io/service-name in (lab-frontend,lab-api,lab-valkey)'
  kn get pods -L tier -o wide
  echo "The API -> where its settings come from:"
  kn get deployment lab-api \
    -o jsonpath='envFrom ConfigMap: {.spec.template.spec.containers[0].envFrom[0].configMapRef.name}{"\n"}code ConfigMap:     {.spec.template.spec.volumes[0].configMap.name}{"\n"}{range .spec.template.spec.containers[0].env[?(@.valueFrom)]}{.name} from Secret {.valueFrom.secretKeyRef.name}, key {.valueFrom.secretKeyRef.key}{"\n"}{end}'
  kn get configmap lab-api-config -o jsonpath='VALKEY_HOST={.data.VALKEY_HOST} VALKEY_PORT={.data.VALKEY_PORT}{"\n"}'
  echo "The database -> its claim and volume:"
  kn get pvc
  cat <<EOF

The map:
  curl / browser --> Gateway $GATEWAY ($GW_IP:80, Envoy proxy in $CONTROLLER_NS)
     --> HTTPRoute lab-app: $HOST/api --> Service lab-api      --> pods app=lab-api (2)
                            $HOST/    --> Service lab-frontend --> pods app=lab-frontend (2)
  pods app=lab-api --(ConfigMap lab-api-config: VALKEY_HOST=lab-valkey)--> headless Service lab-valkey
     --> pod lab-valkey-0 (Secret lab-valkey-auth: password) --> PVC data-lab-valkey-0
EOF
}

# Step 12: Change a setting in the ConfigMap.
# Environment variables are read once, when the container starts, so editing lab-api-config
# changes nothing in the running pods (files from a mounted ConfigMap would update, lab 7).
# A rollout restart replaces the pods one at a time; the new ones read the new greeting, and
# the Service keeps answering throughout.
change_config() {
  step "Step 12: Change a setting in the ConfigMap"
  kn patch configmap lab-api-config --type=merge -p '{"data":{"GREETING":"hello again, after a config change"}}'
  echo "The running pods still have the old value:"
  req /api/info
  kn rollout restart deployment/lab-api
  kn rollout status deployment/lab-api --timeout=180s
  echo "The new pods read the new value:"
  req /api/info
}

# Step 13: Stop the database and watch the app react.
# Scaling the StatefulSet to 0 stops Valkey but keeps its claim. Within seconds the API's
# readiness probe fails, the API pods leave lab-api's EndpointSlice and Envoy has no backend
# for /api (503), while the frontend still serves its page: readiness decides which pods get
# traffic. Scaling back to 1 reattaches the same claim, Valkey reloads its append-only file,
# the API pods turn Ready again and the notes are still there.
database_outage() {
  step "Step 13: Stop the database and watch the app react"
  kn scale statefulset/lab-valkey --replicas=0
  kn wait --for=delete pod/lab-valkey-0 --timeout=60s || true
  sleep 6
  kn get pods -l app=lab-api
  kn get endpointslices -l kubernetes.io/service-name=lab-api
  req /api/info
  page
  kn get pvc
  kn scale statefulset/lab-valkey --replicas=1
  kn rollout status statefulset/lab-valkey --timeout=180s
  kn wait --for=condition=Ready pod -l app=lab-api --timeout=60s
  kn get endpointslices -l kubernetes.io/service-name=lab-api
  req /api/notes
}

# Step 14: Clean up (deletes everything the lab added).
# The app's namespace goes first (with it the Gateway, while Envoy Gateway still runs and can
# remove its Envoy proxy, and the claim, whose volume local-path then deletes), then the
# GatewayClass, the Helm release, the CRDs by group (Helm never deletes CRDs), the namespaces,
# cloud-provider-kind's IngressClass and the cloud-provider-kind container. Safe to run when
# nothing exists.
cleanup() {
  step "Step 14: Clean up (the app, Envoy Gateway, Gateway API CRDs, $CCM_NAME)"
  if cluster_exists; then
    if ns_exists "$NS"; then kc delete namespace "$NS" --wait=true; fi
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
    kc delete namespace -l lab=microservices --wait=true --ignore-not-found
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

# Parse flags, then either run cleanup or execute steps 1-13 in order.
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
  deploy_database
  deploy_api
  deploy_frontend
  test_inside
  create_gateway
  use_app
  trace_wiring
  change_config
  database_outage

  echo
  echo "Done. Run './run.sh cleanup' to remove everything the lab added."
}

main "$@"
