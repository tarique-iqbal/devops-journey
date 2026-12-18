#!/usr/bin/env bash
# Multi-tenancy - share one cluster between two teams: a namespace each, built from one
# kustomize base, with a ResourceQuota, a LimitRange, RBAC for the team's group, a
# NetworkPolicy and Pod Security. Then act as a team member and run into every guardrail.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    delete both tenant namespaces (Step 11)
#
# Needs the cluster from ../cluster-setup. Every command is printed before it runs, and every
# kubectl command names the kind context explicitly, so it can never act on another cluster.
# Team members are played by impersonation (--as alice --as-group lab-team-a): the API server
# checks their permissions exactly as for a real user with that name and group.
set -euo pipefail

# ---- Configuration (keep in sync with README.md and the manifests) ----
CLUSTER_NAME="lab-k8s"
CONTEXT="kind-$CLUSTER_NAME"
NS_A="lab-team-a"                      # tenant team-a, user alice in group lab-team-a
NS_B="lab-team-b"                      # tenant team-b, user bob in group lab-team-b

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

# Run kubectl against the lab cluster only, as the admin: kc <kubectl arguments...>.
kc() { show kubectl --context "$CONTEXT" "$@"; }

# Run kubectl as alice of team-a, in her namespace: alice <kubectl arguments...>.
alice() { show kubectl --context "$CONTEXT" --as alice --as-group "$NS_A" -n "$NS_A" "$@"; }

# Run kubectl as bob of team-b, in his namespace: bob <kubectl arguments...>.
bob() { show kubectl --context "$CONTEXT" --as bob --as-group "$NS_B" -n "$NS_B" "$@"; }

# Ask whether alice may do something, and print yes or no: alice_can <can-i arguments...>.
alice_can() {
  echo "\$ kubectl --context $CONTEXT --as alice --as-group $NS_A auth can-i $*"
  kubectl --context "$CONTEXT" --as alice --as-group "$NS_A" auth can-i "$@" || true
}

# Return success if the given command is on PATH.
have() { command -v "$1" >/dev/null 2>&1; }

# Return success if the kind cluster exists.
cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

# Try an HTTP request from a pod and print the command and "open" or "blocked":
# try_http <ns> <pod> <url>. A dropped connection times out after 3 s.
try_http() {
  local result=blocked
  kubectl --context "$CONTEXT" -n "$1" exec "$2" -- wget -q -T 3 -O /dev/null "$3" >/dev/null 2>&1 && result=open
  echo "$1/$2 -> $3: $result"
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
# Stops if kind or kubectl is missing, if the cluster from the cluster-setup lab does not
# exist, or if kube-proxy or CoreDNS isn't ready. kubectl must be recent enough to have
# kustomize built in (any version from the last few years).
check_cluster() {
  step "Step 1: Check the tools and the cluster"
  local tool
  for tool in kind kubectl; do
    have "$tool" || { echo "$tool not found, install it first" >&2; exit 1; }
  done
  cluster_exists || { echo "cluster $CLUSTER_NAME not found, run ../cluster-setup/run.sh first" >&2; exit 1; }
  kc get nodes
  check_system_pods
}

# Step 2: Create both tenants from one kustomize base.
# tenant-base holds the five objects every tenant gets; each overlay in tenants/ sets the
# namespace, renames the Namespace object, sets the RoleBinding's group and adds a tenant
# label. 'kubectl kustomize' prints what an overlay renders to; 'apply -k' applies it. This is
# how a platform team stamps out tenants (or hands the base to a GitOps tool).
create_tenants() {
  step "Step 2: Create both tenants from one kustomize base"
  show cat tenant-base/kustomization.yaml tenants/team-a/kustomization.yaml
  show kubectl kustomize tenants/team-a
  kc apply -k tenants/team-a
  kc apply -k tenants/team-b
  kc get namespaces -l lab=multi-tenancy -L tenant,pod-security.kubernetes.io/enforce
}

# Step 3: Read the guardrails.
# The quota's hard limits and current use (all 0), and the LimitRange's defaults and max.
read_guardrails() {
  step "Step 3: Read the guardrails"
  kc -n "$NS_A" describe resourcequota lab-tenant-quota
  kc -n "$NS_A" describe limitrange lab-tenant-limits
  kc -n "$NS_A" get rolebindings,networkpolicies
}

# Step 4: Check what a team member may do.
# alice, in group lab-team-a, has the built-in edit role in lab-team-a only. She may deploy
# there, but not in lab-team-b, not change her quota or LimitRange, not grant anyone access,
# and not see nodes or other namespaces, or delete her own namespace: those stay with the
# platform team.
check_access() {
  step "Step 4: Check what a team member may do"
  alice_can create deployments -n "$NS_A"
  alice_can create deployments -n "$NS_B"
  alice_can update resourcequotas -n "$NS_A"
  alice_can delete limitranges -n "$NS_A"
  alice_can create rolebindings -n "$NS_A"
  alice_can list nodes
  alice_can list namespaces
  alice_can delete namespace "$NS_A"
}

# Step 5: Let the LimitRange fill in and enforce container resources.
# alice's pod without resources gets the defaults written into its spec at admission. A pod
# asking for a whole CPU is refused: the max per container is 500m.
limit_range() {
  step "Step 5: Let the LimitRange fill in and enforce container resources"
  show cat workloads/pod-defaults.yaml
  alice apply -f workloads/pod-defaults.yaml
  alice get pod lab-defaults -o jsonpath='{.spec.containers[0].resources}{"\n"}'
  show cat workloads/pod-too-big.yaml
  alice apply -f workloads/pod-too-big.yaml || true
  alice delete pod lab-defaults --wait=false
}

# Step 6: Run into the ResourceQuota.
# lab-web's 3 replicas request 900m of the 1 CPU budget. A bare pod asking for 400m more is
# refused at once with "exceeded quota". Scaling lab-web to 4 is accepted (the Deployment is
# just an object), but its ReplicaSet can't create the 4th pod: the Deployment stays at 3/4
# and the ReplicaSet's events say why. Nothing is Pending: the quota stops pods before the
# scheduler ever sees them. Scaled back to 2 at the end, to leave room for Step 8.
resource_quota() {
  step "Step 6: Run into the ResourceQuota"
  show cat workloads/app.yaml
  alice apply -f workloads/app.yaml
  alice rollout status deployment/lab-web --timeout=120s
  kc -n "$NS_A" describe resourcequota lab-tenant-quota
  alice apply -f workloads/pod-extra.yaml || true
  alice scale deployment/lab-web --replicas=4
  sleep 5
  alice get deployment lab-web
  alice get events --field-selector reason=FailedCreate
  alice scale deployment/lab-web --replicas=2
}

# Step 7: Run into the object-count quota.
# The quota allows no LoadBalancer Services, so alice can't create one; exposing an app to
# the outside is left to the platform team (for example one shared Gateway, lab 11).
service_quota() {
  step "Step 7: Run into the object-count quota"
  show cat workloads/service-lb.yaml
  alice apply -f workloads/service-lb.yaml || true
  alice get services
}

# Step 8: See the tenants isolated on the network.
# bob deploys the same app in lab-team-b, and each team starts a client. Each tenant's
# NetworkPolicy admits only its own pods, so each client reaches its own team's app and not
# the other's, though both resolve the other's Service name fine (DNS isn't isolated). The
# lookup uses the full name with a trailing dot: busybox nslookup would otherwise also try every
# search domain, including the host's, and exit 1 on the last NXDOMAIN although the name resolves.
network_isolation() {
  step "Step 8: See the tenants isolated on the network"
  bob apply -f workloads/app.yaml -f workloads/client.yaml
  alice apply -f workloads/client.yaml
  bob rollout status deployment/lab-web --timeout=120s
  alice wait --for=condition=Ready pod/lab-client --timeout=120s
  bob wait --for=condition=Ready pod/lab-client --timeout=120s
  try_http "$NS_A" lab-client "http://lab-web.$NS_A/"
  try_http "$NS_A" lab-client "http://lab-web.$NS_B/"
  try_http "$NS_B" lab-client "http://lab-web.$NS_B/"
  try_http "$NS_B" lab-client "http://lab-web.$NS_A/"
  alice exec lab-client -- nslookup "lab-web.$NS_B.svc.cluster.local."
}

# Step 9: Let Pod Security keep tenants off the node.
# A privileged container could take over the node all tenants share. The namespace's
# "baseline" level refuses it, even though alice's RBAC allows creating pods: RBAC decides
# who may create pods, admission decides which pods.
pod_security() {
  step "Step 9: Let Pod Security keep tenants off the node"
  show cat workloads/pod-privileged.yaml
  alice apply -f workloads/pod-privileged.yaml || true
}

# Step 10: See what namespaces don't separate.
# Namespaces split names, permissions, budgets and (with policies) the network. They don't
# split the nodes or the kernel: both teams' pods run on the same workers and report the same
# kernel. Cluster-scoped objects (nodes, CRDs, StorageClasses, PriorityClasses) are shared
# too, and so is the control plane. Stronger isolation means sandboxed runtimes (gVisor, Kata),
# virtual clusters (vcluster) or a cluster per tenant.
shared_parts() {
  step "Step 10: See what namespaces don't separate"
  alice get nodes || true
  kc get pods -n "$NS_A" -o wide
  kc get pods -n "$NS_B" -o wide
  alice exec lab-client -- uname -r
  bob exec lab-client -- uname -r
  kc -n "$NS_A" describe resourcequota lab-tenant-quota
}

# Step 11: Clean up (deletes everything the lab added).
# Deletes both tenant namespaces by their label, and with them everything inside: quota,
# LimitRange, RoleBinding, NetworkPolicy and the teams' workloads. Nothing else was created.
# Safe to run when nothing exists.
cleanup() {
  step "Step 11: Clean up (namespaces $NS_A and $NS_B)"
  if cluster_exists; then
    kc delete namespace -l lab=multi-tenancy --ignore-not-found --wait=true
  else
    echo "Cluster $CLUSTER_NAME does not exist"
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
  create_tenants
  read_guardrails
  check_access
  limit_range
  resource_quota
  service_quota
  network_isolation
  pod_security
  shared_parts

  echo
  echo "Done. Run './run.sh cleanup' to delete both tenants."
}

main "$@"
