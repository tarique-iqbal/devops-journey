#!/usr/bin/env bash
# NetworkPolicies - lock down the lab 15 app: deny all traffic by default, then allow only the
# connections it needs (Gateway to frontend and API, API to Valkey, DNS), and test every path
# before and after with a connection matrix.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    remove the policies and test pods, leaving the lab 15 app as it was (Step 10)
#
# Needs the cluster from ../cluster-setup with the app from ../microservices running. Every
# command is printed before it runs, and every kubectl command names the kind context
# explicitly, so it can never act on another cluster.
set -euo pipefail

# ---- Configuration (keep in sync with README.md and the manifests) ----
CLUSTER_NAME="lab-k8s"
CONTEXT="kind-$CLUSTER_NAME"
APP_NS="lab-microservices"             # lab 15's app; the policies go here
NS="lab-netpol"                        # this lab's test pods from "another team"
HOST="app.lab.test"                    # lab 15's host name on its Gateway
GW_IP=""                               # lab 15's Gateway address, set in Step 1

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

# Run kubectl in the app's namespace: ka <kubectl arguments...>.
ka() { kc -n "$APP_NS" "$@"; }

# Return success if the given command is on PATH.
have() { command -v "$1" >/dev/null 2>&1; }

# Return success if the kind cluster exists.
cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

# Return success if the namespace exists: ns_exists <namespace>.
ns_exists() { kubectl --context "$CONTEXT" get namespace "$1" >/dev/null 2>&1; }

# Try an HTTP request from a pod and print "open" or "blocked": try_http <ns> <pod> <url>.
# A dropped connection times out after 3 s.
try_http() {
  if kubectl --context "$CONTEXT" -n "$1" exec "$2" -- wget -q -T 3 -O /dev/null "$3" >/dev/null 2>&1; then
    echo open
  else
    echo blocked
  fi
}

# Try to talk to Valkey from a pod and print "open" or "blocked": try_valkey <ns> <pod>.
# Valkey answers a PING without the password with -NOAUTH, which proves the connection works.
try_valkey() {
  if kubectl --context "$CONTEXT" -n "$1" exec "$2" -- sh -c \
      "printf 'PING\r\n' | nc -w 3 lab-valkey.$APP_NS 6379" 2>/dev/null | grep -q NOAUTH; then
    echo open
  else
    echo blocked
  fi
}

# Print which source can reach which part of the app, and what the app answers through its
# Gateway from the host. Sources: two pods in lab-netpol, a stray pod in the app's namespace,
# and the app's own frontend and API pods.
matrix() {
  echo "Connection matrix (wget -T 3 to each Service, 'nc' with a PING to Valkey):"
  printf '  %-30s %-10s %-10s %s\n' FROM lab-frontend lab-api lab-valkey
  local src ns pod
  for src in "$NS/lab-intruder" "$NS/lab-monitor" "$APP_NS/lab-probe" "$APP_NS/deploy/lab-frontend" "$APP_NS/deploy/lab-api"; do
    ns=${src%%/*}
    pod=${src#*/}
    printf '  %-30s %-10s %-10s %s\n' "$src" \
      "$(try_http "$ns" "$pod" "http://lab-frontend.$APP_NS/")" \
      "$(try_http "$ns" "$pod" "http://lab-api.$APP_NS/api/health")" \
      "$(try_valkey "$ns" "$pod")"
  done
  through_gateway
}

# Request the page and the API through lab 15's Gateway from the host, and print the status
# codes (000 means no answer within 5 s).
through_gateway() {
  local page api
  page=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 --resolve "$HOST:80:$GW_IP" "http://$HOST/" || true)
  api=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 --resolve "$HOST:80:$GW_IP" "http://$HOST/api/info" || true)
  echo "  Through the Gateway from the host: http://$HOST/ -> $page, http://$HOST/api/info -> $api"
}

# Show the app's pods with their readiness, which the policies can change (Steps 5 and 7).
app_pods() {
  ka get pods -l 'app in (lab-frontend,lab-api,lab-valkey)'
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

# Step 1: Check the tools, the cluster and the lab 15 app.
# Stops if kind, kubectl, docker or curl is missing, if the cluster doesn't exist, if
# kube-proxy or CoreDNS isn't ready, or if lab 15's app isn't running with its Gateway: this
# lab protects that app rather than deploying its own. It also stops if the app's namespace
# already has NetworkPolicies, so every result below comes from this lab's policies alone.
check_cluster() {
  step "Step 1: Check the tools, the cluster and the lab 15 app"
  local tool
  for tool in kind kubectl docker curl; do
    have "$tool" || { echo "$tool not found, install it first" >&2; exit 1; }
  done
  cluster_exists || { echo "cluster $CLUSTER_NAME not found, run ../cluster-setup/run.sh first" >&2; exit 1; }
  kc get nodes
  check_system_pods
  if ! ns_exists "$APP_NS"; then
    echo "The lab 15 app isn't installed; run ../microservices/run.sh first (and leave it running)" >&2
    exit 1
  fi
  GW_IP=$(kubectl --context "$CONTEXT" -n "$APP_NS" get gateway lab-gateway -o jsonpath='{.status.addresses[0].value}' 2>/dev/null || true)
  if [[ -z "$GW_IP" ]]; then
    echo "lab 15's Gateway lab-gateway has no address; check ../microservices (Step 9)" >&2
    exit 1
  fi
  if [[ -n "$(kubectl --context "$CONTEXT" -n "$APP_NS" get networkpolicies -o name)" ]]; then
    echo "$APP_NS already has NetworkPolicies; run './run.sh cleanup' first" >&2
    kubectl --context "$CONTEXT" -n "$APP_NS" get networkpolicies >&2
    exit 1
  fi
  app_pods
  echo "lab 15's Gateway: $GW_IP"
}

# Step 2: Start the test pods.
# lab-intruder and lab-monitor in this lab's namespace stand for other teams; lab-probe sits
# inside the app's namespace without being part of the app. Busybox gives each of them wget
# and nc. The app's own pods (nginx and python on Alpine) have the same busybox tools.
start_test_pods() {
  step "Step 2: Start the test pods"
  show cat namespace.yaml test-pods.yaml
  kc apply -f namespace.yaml -f test-pods.yaml
  kc -n "$NS" wait --for=condition=Ready pod/lab-intruder pod/lab-monitor --timeout=120s
  ka wait --for=condition=Ready pod/lab-probe --timeout=120s
}

# Step 3: See that everything can reach everything.
# Without NetworkPolicies Kubernetes allows all traffic between all pods in all namespaces:
# a pod of another team, or any compromised pod, can open a connection to the database. The
# only thing stopping the intruder at Valkey is the password.
baseline() {
  step "Step 3: See that everything can reach everything"
  ka get networkpolicies
  matrix
}

# Step 4: Deny all incoming traffic to the app.
# One policy with an empty podSelector selects every pod in lab-microservices for Ingress and
# allows nothing. Every connection into the app now fails, including Envoy's, so the Gateway
# answers 503 (or times out). The CNI enforces it on each node; kind's kindnet does that with
# nftables (Step 9). Watch the READY column too: probes come from the kubelet on the node,
# which most implementations always let through.
deny_ingress() {
  step "Step 4: Deny all incoming traffic to the app"
  show cat deny-ingress.yaml
  ka apply -f deny-ingress.yaml
  sleep 5
  matrix
  app_pods
}

# Step 5: Allow the Gateway to reach the frontend and the API.
# Envoy's namespace may now reach the http port of the frontend and the API pods. The page
# loads again, but /api still fails: the API pods turn unready, because their readiness probe
# pings Valkey and nothing may reach Valkey yet. A policy problem often shows up one hop away
# from where it is.
allow_gateway() {
  step "Step 5: Allow the Gateway to reach the frontend and the API"
  show cat allow-gateway.yaml
  ka apply -f allow-gateway.yaml
  sleep 10
  app_pods
  through_gateway
  echo "\$ kubectl --context $CONTEXT -n $APP_NS describe pod -l app=lab-api | grep -E '^Name:|Readiness probe failed' | head -n 6"
  kubectl --context "$CONTEXT" -n "$APP_NS" describe pod -l app=lab-api | grep -E '^Name:|Readiness probe failed' | head -n 6 || true
}

# Step 6: Allow only the API to reach Valkey.
# The API pods may connect to Valkey on 6379; nobody else may. The API turns Ready, and the
# whole app works through the Gateway again. The matrix shows the least-privilege result: the
# test pods reach nothing, the frontend can't call the API directly (the browser goes through
# the Gateway), and only the API reaches Valkey.
allow_api_to_valkey() {
  step "Step 6: Allow only the API to reach Valkey"
  show cat allow-api-to-valkey.yaml
  ka apply -f allow-api-to-valkey.yaml
  ka wait --for=condition=Ready pod -l app=lab-api --timeout=60s
  matrix
}

# Step 7: Deny outgoing traffic too, then allow DNS and the API's one connection.
# Egress default deny stops pods from opening any connection. Even DNS fails, so the API can't
# resolve lab-valkey and turns unready again. Allowing DNS to CoreDNS for every pod, plus the
# API's egress to Valkey on 6379 (a connection needs egress at the client and ingress at the
# server when both sides are locked down), brings it back.
deny_egress() {
  step "Step 7: Deny outgoing traffic too, then allow DNS and the API's one connection"
  show cat deny-egress.yaml
  ka apply -f deny-egress.yaml
  sleep 5
  ka exec deploy/lab-api -- timeout 8 getent hosts lab-valkey || true
  sleep 5
  app_pods
  show cat allow-dns.yaml allow-api-egress.yaml
  ka apply -f allow-dns.yaml -f allow-api-egress.yaml
  ka exec deploy/lab-api -- getent hosts lab-valkey
  ka wait --for=condition=Ready pod -l app=lab-api --timeout=60s
  matrix
}

# Step 8: Allow a monitor in, and see how AND and OR differ.
# One "from" item with a namespaceSelector and a podSelector matches pods that satisfy both:
# lab-monitor reaches the frontend, lab-intruder doesn't. Written as two items, the same
# selectors match either: the whole lab-netpol namespace gets in, and the intruder with it.
# One dash of YAML is the difference. The AND version is applied again at the end.
and_or() {
  step "Step 8: Allow a monitor in, and see how AND and OR differ"
  show cat allow-monitor-and.yaml
  ka apply -f allow-monitor-and.yaml
  sleep 3
  echo "lab-monitor -> frontend: $(try_http "$NS" lab-monitor "http://lab-frontend.$APP_NS/")"
  echo "lab-intruder -> frontend: $(try_http "$NS" lab-intruder "http://lab-frontend.$APP_NS/")"
  show cat allow-monitor-or.yaml
  ka apply -f allow-monitor-or.yaml
  sleep 3
  echo "lab-monitor -> frontend: $(try_http "$NS" lab-monitor "http://lab-frontend.$APP_NS/")"
  echo "lab-intruder -> frontend: $(try_http "$NS" lab-intruder "http://lab-frontend.$APP_NS/")"
  ka apply -f allow-monitor-and.yaml
  ka get networkpolicies
}

# Step 9: Look at the enforcement on a node.
# NetworkPolicy is only an API object; the CNI plugin enforces it, and a CNI without policy
# support accepts the objects and silently ignores them. kindnet enforces them with nftables
# rules in the table inet kindnet-network-policies on every node (the same kernel machinery as
# the iptables rules of lab 9), matching the pod IPs the policies select.
node_view() {
  step "Step 9: Look at the enforcement on a node"
  local node
  node=$(kubectl --context "$CONTEXT" -n "$APP_NS" get pod -l app=lab-valkey -o jsonpath='{.items[0].spec.nodeName}')
  echo "lab-valkey-0 runs on $node"
  echo "\$ docker exec $node nft list table inet kindnet-network-policies | head -n 60"
  docker exec "$node" nft list table inet kindnet-network-policies | head -n 60 || true
  ka describe networkpolicy lab-allow-api-to-valkey
}

# Step 10: Clean up (removes what the lab added, keeps the app).
# Deletes the policies by their label and the stray test pod from the app's namespace, then
# this lab's namespace. The lab 15 app is left running and open again, as before Step 4; its
# own cleanup removes it. Safe to run when nothing exists.
cleanup() {
  step "Step 10: Clean up (the policies and test pods; the lab 15 app stays)"
  if ! cluster_exists; then
    echo "Cluster $CLUSTER_NAME does not exist"
    return
  fi
  if ns_exists "$APP_NS"; then
    ka delete networkpolicies -l lab=network-policies --ignore-not-found
    ka delete pod lab-probe --ignore-not-found
  else
    echo "Namespace $APP_NS does not exist"
  fi
  kc delete namespace "$NS" --ignore-not-found --wait=true
}

# Parse flags, then either run cleanup or execute steps 1-9 in order.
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
  start_test_pods
  baseline
  deny_ingress
  allow_gateway
  allow_api_to_valkey
  deny_egress
  and_or
  node_view

  echo
  echo "Done. Run './run.sh cleanup' to remove the policies and test pods (the lab 15 app stays)."
}

main "$@"
