#!/usr/bin/env bash
# Troubleshooting - a tour of the debugging tools, then 17 mystery cases: './run.sh break <n>'
# breaks something without saying what, and you find the cause from the symptom with get,
# describe, logs, events and the node itself. 'hint', 'check' and 'fix' follow.
#
# Usage:
#   ./run.sh                 run the tour (Steps 1-8), pausing before each step
#   ./run.sh -y              run the tour without pausing
#   ./run.sh list            list the cases by their symptom
#   ./run.sh break <n>       break case n (1-17), or 'random' for one of the cases that stay in the
#                            lab's namespaces (1-13, 15)
#   ./run.sh hint [n]        print hints for case n (default: the last case broken)
#   ./run.sh check [n]       test whether case n is solved
#   ./run.sh fix [n]         explain the cause, fix it and check
#   ./run.sh cleanup         repair the shared cluster if a case left it broken, delete the
#                            namespaces (Step 9)
#
# Needs the cluster from ../cluster-setup. Every kubectl command names the kind context
# explicitly, so it can never act on another cluster. 'break' runs its commands without
# printing them (that would give the answer away); everything else prints each command before
# it runs. Cases 14, 16 and 17 break the shared cluster (CoreDNS, a worker node, the scheduler)
# and ask before they do; 'fix' and 'cleanup' repair them.
set -euo pipefail

# ---- Configuration (keep in sync with README.md and the manifests) ----
CLUSTER_NAME="lab-k8s"
CONTEXT="kind-$CLUSTER_NAME"
NS="lab-troubleshoot"
CONTROL_PLANE="$CLUSTER_NAME-control-plane"
WORKER="$CLUSTER_NAME-worker"
DOWN_NODE="$CLUSTER_NAME-worker2"                                # stopped by case 16
SCHEDULER_POD="kube-scheduler-$CONTROL_PLANE"
SCHEDULER_MANIFEST="/etc/kubernetes/manifests/kube-scheduler.yaml"
SCHEDULER_PARKED="/etc/kubernetes/lab-kube-scheduler.yaml"      # where case 17 moves it, on the node
COREDNS_REPLICAS=2                                               # kind's default
STATE=".current-case"                                            # the last case broken, git-ignored
LAST_CASE=17
SHARED_CASES=" 14 16 17 "                                         # break the shared cluster

# Run from the lab directory so the manifests are found whatever the caller's directory is.
cd "$(dirname "${BASH_SOURCE[0]}")"

# Set to true by -y/--yes to skip the pause before each step and the question before a case
# that breaks the shared cluster.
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

# Run kubectl against the lab cluster without printing the command or its output (for 'break').
kq() { kubectl --context "$CONTEXT" "$@" >/dev/null 2>&1; }

# Return success if the given command is on PATH.
have() { command -v "$1" >/dev/null 2>&1; }

# Return success if the kind cluster exists.
cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

# Stop unless the tools and the cluster are there.
need_cluster() {
  local tool
  for tool in kind kubectl docker; do
    have "$tool" || { echo "$tool not found, install it first" >&2; exit 1; }
  done
  cluster_exists || { echo "cluster $CLUSTER_NAME not found, run ../cluster-setup/run.sh first" >&2; exit 1; }
}

# Stop if kube-proxy or CoreDNS isn't fully ready: without kube-proxy no Service IP works, and
# without CoreDNS no Service name resolves. The usual cause on this host is running out of
# inotify instances when another kind cluster runs too (see Troubleshooting in README.md); in
# this lab, case 14 or 16 left broken is the other one.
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
  if [[ "$want" == "0" || "$ready" != "$want" ]]; then
    echo "CoreDNS has ${ready:-0} of $want pods ready, so Service names won't resolve." >&2
    echo "Check: kubectl --context $CONTEXT -n kube-system get pods; see Troubleshooting in README.md" >&2
    exit 1
  fi
  echo "kube-proxy and CoreDNS are ready"
}

# ---- The cases ----

# One line per case: the symptom, as a user or an alert would report it. 'list' and 'break'
# print it; the cause is in the fixed manifests and in cause().
SYMPTOM=(
  ""
  "The pod of lab-c01-app never starts."
  "lab-c02-report and lab-c02-worker keep restarting, each for its own reason."
  "lab-c03-web, hardened for production, never becomes Ready."
  "lab-c04-app's pod has been starting for a long time."
  "The namespace lab-troubleshoot-old was deleted, but it won't go away."
  "lab-c06-agent, which must run on the control-plane node, is never scheduled."
  "lab-c07-web's pods are never scheduled."
  "lab-c08-db's pod is never scheduled."
  "lab-c09-api in lab-troubleshoot-quota shows 0/2 ready, and it has no pods at all."
  "From lab-client, http://lab-c10-web doesn't answer."
  "From lab-client, http://lab-c11-web doesn't answer, though its pods are Ready."
  "From lab-client, http://lab-c12-api doesn't answer, though its pod is Running."
  "lab-c13-frontend never becomes Ready: it can't reach its API, lab-c13-api."
  "From lab-client, http://lab-c14-web fails with 'bad address'. (Breaks the shared cluster.)"
  "lab-c15-reporter never becomes Ready."
  "One of lab-c16-web's two pods is in trouble, and other labs' pods may be too. (Breaks the shared cluster.)"
  "New pods of lab-c17-web stay Pending. (Breaks the shared cluster.)"
)

# Where to look, without the answer. kubectl commands leave out the context and namespace.
HINT=(
  ""
  "kubectl describe pod -l app=lab-c01-app: read the Events at the bottom.
Then compare what the pod asks for with what exists: kubectl get configmap lab-c01-settings -o yaml."
  "kubectl get pods shows the RESTARTS; kubectl describe pod shows 'Last State: Terminated' and an Exit Code.
126, 127, 137 and 143 each mean something different (see Key concepts in README.md).
kubectl logs --previous shows the last run's output. For the worker, read the Events, then
kubectl exec deploy/lab-c02-worker -- ls /tmp while it runs."
  "kubectl describe pod -l app=lab-c03-web: the Events say why the container can't be created.
Once it can, kubectl logs --previous says what nginx can't do. Compare the pod's securityContext
with what nginx needs: which user it runs as, and where it writes."
  "STATUS Init:0/1 means the init container hasn't finished: kubectl logs deploy/lab-c04-app -c wait-for-database.
Then kubectl get services."
  "kubectl get namespace lab-troubleshoot-old -o yaml: read status.conditions.
Then look at what is left inside, and its metadata.finalizers: kubectl -n lab-troubleshoot-old get configmaps -o yaml.
(kubectl api-resources --verbs=list --namespaced -o name lists every kind to look through.)"
  "kubectl describe pod -l app=lab-c06-agent: the FailedScheduling event says what each node lacks.
kubectl describe node lab-k8s-control-plane | grep Taints; compare it, character by character, with the pod's tolerations."
  "kubectl describe pod -l app=lab-c07-web (FailedScheduling); kubectl get nodes; the pod's nodeSelector."
  "kubectl describe pod -l app=lab-c08-db, then kubectl describe pvc lab-c08-data; kubectl get storageclass."
  "No pods means the ReplicaSet couldn't create them: kubectl -n lab-troubleshoot-quota describe replicaset,
or kubectl events -n lab-troubleshoot-quota. Then kubectl -n lab-troubleshoot-quota describe resourcequota."
  "kubectl get endpointslices -l kubernetes.io/service-name=lab-c10-web.
Compare the Service's selector (kubectl describe service lab-c10-web) with the pods' labels (kubectl get pods --show-labels)."
  "The endpoints exist this time: kubectl get endpointslices -l kubernetes.io/service-name=lab-c11-web -o yaml; which port?
From lab-client, try a pod IP directly: kubectl exec lab-client -- wget -qO- -T 3 http://<pod-ip>:80, and :8080."
  "The endpoints exist: kubectl get endpointslices -l kubernetes.io/service-name=lab-c12-api. Try the pod IP on 8080 from lab-client.
Then from inside the pod: kubectl exec deploy/lab-c12-api -- netstat -tln, and wget -qO- http://localhost:8080 there."
  "kubectl logs deploy/lab-c13-frontend; kubectl get services -A | grep lab-c13;
kubectl exec lab-client -- cat /etc/resolv.conf (the search list), and nslookup the name from lab-client."
  "kubectl exec lab-client -- nslookup lab-c14-web; then wget the Service's ClusterIP instead of its name.
Who answers DNS? kubectl exec lab-client -- cat /etc/resolv.conf; kubectl -n kube-system get services,deployments,pods."
  "kubectl logs deploy/lab-c15-reporter.
kubectl auth can-i list pods --as=system:serviceaccount:lab-troubleshoot:lab-c15-reporter; kubectl get rolebindings -o wide."
  "kubectl get nodes; kubectl describe node lab-k8s-worker2 (Conditions, Taints); kubectl get pods -o wide.
The nodes are Docker containers on this host: docker ps -a --filter name=lab-k8s."
  "kubectl describe pod -l app=lab-c17-web shows no events at all: which component writes FailedScheduling events?
kubectl -n kube-system get pods; kubectl get --raw '/readyz?verbose'.
On the node: docker exec lab-k8s-control-plane crictl ps; docker exec lab-k8s-control-plane ls /etc/kubernetes/manifests."
)

# Print the cause of case $1: the header comment of its fixed manifest, or the text below for
# the cases fixed by a command rather than a manifest.
cause() {
  local dir
  dir=$(case_dir "$1")
  if [[ -f "$dir/fixed.yaml" ]]; then
    sed -n '/^#/!q; s/^# \{0,1\}//; s/^Case [0-9]*, fixed: \(.\)/\u\1/; p' "$dir/fixed.yaml"
    return
  fi
  case "$1" in
    5) cat <<'EOF'
The ConfigMap lab-c05-lock carries the finalizer lab.example.com/cleanup, and no controller is
left to remove it (like an operator uninstalled before its objects). The namespace controller
deletes the contents first and waits on that object forever: the namespace's condition
NamespaceFinalizersRemaining names the finalizer. Remove it from the object once you know the
cleanup it stood for isn't needed (or reinstall the operator so it can run it). Don't force the
namespace through its /finalize API: that leaves the objects behind in etcd.
EOF
    ;;
    14) cat <<'EOF'
CoreDNS was scaled to 0. Pods resolve names through the kube-dns Service (the nameserver in their
/etc/resolv.conf), which had no endpoints left, so every lookup failed, while Service and pod IPs
kept working through kube-proxy. In real clusters: CoreDNS crashing (a bad Corefile), OOMKilled,
or blocked by a NetworkPolicy that doesn't allow DNS egress (lab 19).
EOF
    ;;
    16) cat <<'EOF'
The node lab-k8s-worker2 stopped: its Docker container was stopped, like a machine losing power.
After about 40 s without heartbeats the node controller set its Ready condition to Unknown and
tainted it node.kubernetes.io/unreachable; after the pods' tolerationSeconds (30 s here, 300 s
by default) it evicted them. They stay Terminating, since the kubelet can't confirm, while the
Deployment starts replacements on lab-k8s-worker. StatefulSet pods are not replaced until the
node returns or the pod is deleted by hand: two pods with the same identity must never run.
EOF
    ;;
    17) cat <<'EOF'
The kube-scheduler's static pod manifest was moved out of /etc/kubernetes/manifests, so the
kubelet stopped the scheduler. Nothing assigns new pods to nodes: they stay Pending with no
events, because FailedScheduling events come from the scheduler itself. The API server's /readyz
doesn't cover the scheduler or the controller manager; their pods in kube-system (or the node's
crictl ps) do. Running pods are not affected.
EOF
    ;;
  esac
}

# Print the directory of case $1, e.g. cases/04-stuck-init.
case_dir() {
  local dirs
  dirs=(cases/"$(printf '%02d' "$1")"-*)
  echo "${dirs[0]}"
}

# Stop unless $1 is a case number.
valid_case() {
  [[ "$1" =~ ^[0-9]+$ ]] && (( $1 >= 1 && $1 <= LAST_CASE )) || {
    echo "No case '$1': give a number from 1 to $LAST_CASE ('./run.sh list')" >&2; exit 1; }
}

# Print the case given, or the last one broken if none was given.
pick_case() {
  local n="${1:-}"
  if [[ -z "$n" ]]; then
    [[ -f "$STATE" ]] || { echo "No case given and none broken yet: './run.sh break <n>'" >&2; exit 1; }
    n=$(cat "$STATE")
  fi
  valid_case "$n"
  echo "$n"
}

# Create the lab namespace and the client pod, quietly, if they aren't there.
ensure_base() {
  kq apply -f namespace.yaml -f client.yaml
  kq -n "$NS" wait --for=condition=Ready pod/lab-client --timeout=120s
}

# Ask before a case that breaks the shared cluster, unless -y was given.
confirm_shared() {
  local answer
  echo "Case $1 breaks part of the shared cluster lab-k8s (other labs' pods can be affected)."
  echo "'./run.sh fix $1' or './run.sh cleanup' repairs it."
  [[ "$AUTO_YES" == true ]] && return
  read -r -p "Break it? [y/N] " answer
  [[ "$answer" == [yY]* ]] || { echo "Not broken."; exit 1; }
}

# Return success if the scheduler's manifest is parked outside the manifests directory.
scheduler_parked() { docker exec "$CONTROL_PLANE" test -f "$SCHEDULER_PARKED" 2>/dev/null; }

# Return success if the node container of case 16 is stopped.
node_stopped() { [[ "$(docker inspect -f '{{.State.Running}}' "$DOWN_NODE" 2>/dev/null)" == "false" ]]; }

# Wait up to $2 seconds for the command in the remaining arguments to succeed.
wait_for() {
  local seconds="$1"; shift
  local i
  for ((i = 0; i < seconds; i += 2)); do
    "$@" >/dev/null 2>&1 && return 0
    sleep 2
  done
  return 1
}

# Repairs, used by 'fix', by 'cleanup' and before a case is broken again. Each one prints its
# commands and does nothing if there is nothing to repair.
release_finalizer() {
  if kubectl --context "$CONTEXT" -n lab-troubleshoot-old get configmap lab-c05-lock >/dev/null 2>&1; then
    kc -n lab-troubleshoot-old get configmap lab-c05-lock -o jsonpath='{.metadata.finalizers}{"\n"}'
    kc -n lab-troubleshoot-old patch configmap lab-c05-lock --type=json -p '[{"op":"remove","path":"/metadata/finalizers"}]'
  fi
  kc delete namespace lab-troubleshoot-old --ignore-not-found --wait=true
}
restore_coredns() {
  if [[ "$(kubectl --context "$CONTEXT" -n kube-system get deployment coredns -o jsonpath='{.spec.replicas}')" == "0" ]]; then
    kc -n kube-system scale deployment/coredns --replicas="$COREDNS_REPLICAS"
  fi
  kc -n kube-system rollout status deployment/coredns --timeout=120s
}
restore_node() {
  if node_stopped; then
    show docker start "$DOWN_NODE"
  fi
  kc wait --for=condition=Ready "node/$DOWN_NODE" --timeout=180s
}
restore_scheduler() {
  if scheduler_parked; then
    show docker exec "$CONTROL_PLANE" mv "$SCHEDULER_PARKED" "$SCHEDULER_MANIFEST"
    echo "Waiting for the kubelet to start the scheduler again..."
    wait_for 120 kubectl --context "$CONTEXT" -n kube-system get pod "$SCHEDULER_POD"
  fi
  kc -n kube-system wait --for=condition=Ready "pod/$SCHEDULER_POD" --timeout=120s
}

# Break case $1, quietly: remove what an earlier run of the case left, apply the broken
# manifests, and do whatever else the case needs. The case number is saved for hint, check and
# fix without a number.
break_case() {
  local n="$1" dir
  dir=$(case_dir "$n")
  need_cluster
  [[ "$SHARED_CASES" == *" $n "* ]] && confirm_shared "$n"
  ensure_base
  case "$n" in
    5)
      release_finalizer >/dev/null
      kq apply -f "$dir/broken.yaml"
      kq delete namespace lab-troubleshoot-old --wait=false
      ;;
    9)
      kq delete namespace lab-troubleshoot-quota --ignore-not-found --wait=true
      kq apply -f "$dir/broken.yaml"
      ;;
    14)
      restore_coredns >/dev/null
      kq delete -f "$dir/app.yaml" --ignore-not-found --wait=true
      kq apply -f "$dir/app.yaml"
      kq -n "$NS" rollout status deployment/lab-c14-web --timeout=120s
      kq -n kube-system scale deployment/coredns --replicas=0
      wait_for 60 sh -c "[ -z \"\$(kubectl --context $CONTEXT -n kube-system get pods -l k8s-app=kube-dns -o name)\" ]" || true
      ;;
    16)
      restore_node >/dev/null
      kq delete -f "$dir/app.yaml" --ignore-not-found --wait=true
      kq apply -f "$dir/app.yaml"
      kq -n "$NS" rollout status deployment/lab-c16-web --timeout=120s
      docker stop "$DOWN_NODE" >/dev/null
      ;;
    17)
      restore_scheduler >/dev/null
      kq delete -f "$dir/app.yaml" --ignore-not-found --wait=true
      docker exec "$CONTROL_PLANE" mv "$SCHEDULER_MANIFEST" "$SCHEDULER_PARKED"
      wait_for 60 sh -c "! kubectl --context $CONTEXT -n kube-system get pod $SCHEDULER_POD" || true
      kq apply -f "$dir/app.yaml"
      ;;
    *)
      # A case's objects are deleted first, so a fixed run of the case doesn't hide the break.
      kq delete -f "$dir/broken.yaml" --ignore-not-found --wait=true
      kq apply -f "$dir/broken.yaml"
      ;;
  esac
  echo "$n" > "$STATE"
  echo
  echo "Case $n is broken. ${SYMPTOM[$n]}"
  echo "Find out why with kubectl --context $CONTEXT (and docker exec for the nodes)."
  echo "'./run.sh hint' gives a hint, './run.sh check' tests your fix, './run.sh fix' explains and fixes it."
}

# Roll-out check: wait for deployment $2 in namespace $1 to have all its pods ready.
rolled_out() { kc -n "$1" rollout status "deployment/$2" --timeout=60s; }

# Return success if every current pod of the given apps (in the lab namespace) has 0 restarts.
no_restarts() {
  local counts
  counts=$(kubectl --context "$CONTEXT" -n "$NS" get pods -l "app in ($1)" \
    -o jsonpath='{range .items[*]}{.status.containerStatuses[0].restartCount}{"\n"}{end}')
  echo "Restart counts of the current pods: $(echo "$counts" | tr '\n' ' ')"
  [[ -n "$counts" && "$(echo "$counts" | sort -u)" == "0" ]]
}

# Request $1 from lab-client.
reachable() { kn exec lab-client -- wget -q -T 3 -O /dev/null "$1"; }

# Test whether case $1 is solved: what the symptom said is broken works.
check_case() {
  case "$1" in
    1) rolled_out "$NS" lab-c01-app ;;
    2) rolled_out "$NS" lab-c02-report && rolled_out "$NS" lab-c02-worker \
         && { echo "Watching for restarts for 30 s..."; sleep 30; no_restarts "lab-c02-report,lab-c02-worker"; } ;;
    3) rolled_out "$NS" lab-c03-web ;;
    4) rolled_out "$NS" lab-c04-app ;;
    5) ! kc get namespace lab-troubleshoot-old ;;
    6) rolled_out "$NS" lab-c06-agent ;;
    7) rolled_out "$NS" lab-c07-web ;;
    8) rolled_out "$NS" lab-c08-db ;;
    9) rolled_out lab-troubleshoot-quota lab-c09-api ;;
    10) rolled_out "$NS" lab-c10-web && reachable http://lab-c10-web ;;
    11) rolled_out "$NS" lab-c11-web && reachable http://lab-c11-web ;;
    12) rolled_out "$NS" lab-c12-api && reachable http://lab-c12-api ;;
    13) rolled_out "$NS" lab-c13-frontend ;;
    14) [[ "$(kubectl --context "$CONTEXT" -n kube-system get deployment coredns -o jsonpath='{.status.readyReplicas}')" -ge 1 ]] \
          && reachable http://lab-c14-web ;;
    15) rolled_out "$NS" lab-c15-reporter \
          && kc auth can-i list pods -n "$NS" --as="system:serviceaccount:$NS:lab-c15-reporter" ;;
    16) ! node_stopped && kc wait --for=condition=Ready "node/$DOWN_NODE" --timeout=10s \
          && rolled_out "$NS" lab-c16-web ;;
    17) kc -n kube-system wait --for=condition=Ready "pod/$SCHEDULER_POD" --timeout=10s \
          && rolled_out "$NS" lab-c17-web ;;
  esac
}

# Print the verdict of check_case $1; return failure if the case isn't solved.
report_check() {
  if check_case "$1"; then
    echo "Case $1 is solved."
  else
    echo "Case $1 is not solved yet."
    return 1
  fi
}

# Fix case $1: explain the cause, show the difference between the broken and the fixed
# manifest, apply the fix and check it.
fix_case() {
  local n="$1" dir
  dir=$(case_dir "$n")
  need_cluster
  echo "Case $n: ${SYMPTOM[$n]}"
  echo
  echo "The cause:"
  cause "$n"
  echo
  case "$n" in
    5) release_finalizer ;;
    8)
      show diff -u "$dir/broken.yaml" "$dir/fixed.yaml" || true
      kn delete deployment lab-c08-db --ignore-not-found --wait=true
      kn delete pvc lab-c08-data --ignore-not-found --wait=true
      kc apply -f "$dir/fixed.yaml"
      ;;
    14) restore_coredns ;;
    16) restore_node; kn get pods -l app=lab-c16-web -o wide ;;
    17) restore_scheduler; kn get pods -l app=lab-c17-web -o wide ;;
    *)
      show diff -u "$dir/broken.yaml" "$dir/fixed.yaml" || true
      kc apply -f "$dir/fixed.yaml"
      ;;
  esac
  echo
  report_check "$n"
}

# Print every case with its symptom.
list_cases() {
  local n
  for ((n = 1; n <= LAST_CASE; n++)); do
    printf '%3d  %s\n' "$n" "${SYMPTOM[$n]}"
  done
}

# ---- The tour ----

# Step 1: Check the tools and the cluster.
# Stops if kind, kubectl or docker is missing, if the cluster from the cluster-setup lab does
# not exist, or if kube-proxy or CoreDNS isn't ready. Also stops if a shared-cluster case is
# still broken (a worker container stopped, the scheduler's manifest parked): run cleanup.
check_cluster() {
  step "Step 1: Check the tools and the cluster"
  need_cluster
  kc get nodes
  if node_stopped || scheduler_parked; then
    echo "Case 16 or 17 is still broken; run './run.sh fix 16', './run.sh fix 17' or './run.sh cleanup' first" >&2
    exit 1
  fi
  check_system_pods
}

# Step 2: Create the namespace and two pods to practise on.
# lab-client is a busybox shell for the Service and DNS cases; lab-quiet runs the pause image,
# which has no shell and no tools, like the distroless images many apps ship in. lab-quiet is
# recreated on every run, since Step 4's debug container can't be removed from it.
create_pods() {
  step "Step 2: Create the namespace and two pods to practise on"
  kc delete pod lab-quiet -n "$NS" --ignore-not-found --wait=true   # a fresh one for Step 4's debug container
  kc apply -f namespace.yaml -f client.yaml -f quiet.yaml
  kn wait --for=condition=Ready pod/lab-client pod/lab-quiet --timeout=120s
  kn get pods -o wide
}

# Step 3: The first look: get, describe, events, logs.
# The order that solves most cases: get (STATUS, RESTARTS, READY, NODE), describe (the
# container's State and Last State with its exit code and reason, conditions, and the events at
# the bottom), events for one object with 'kubectl events --for' (sorted, unlike 'get events'),
# and logs (--previous for the run before the last restart, -c for one container). Events are
# kept for one hour only.
first_look() {
  step "Step 3: The first look: get, describe, events, logs"
  kn get pods -o wide
  kn describe pod lab-client
  kn events --for pod/lab-client
  kn get pod lab-client -o jsonpath='{.status.containerStatuses[0].state}{"\n"}'
  kc get events -A --field-selector type=Warning --sort-by=.lastTimestamp
}

# Step 4: Debug a pod that has no shell.
# kubectl exec needs a shell in the image, and lab-quiet has none. kubectl debug adds an
# ephemeral container with your tools to the running pod (no restart); --target shares the
# process namespace of the app container, so ps sees the app's processes. Ephemeral containers
# can't be removed: they stay listed in the pod until it is deleted.
debug_pod() {
  step "Step 4: Debug a pod that has no shell"
  kn exec lab-quiet -- sh -c 'echo hello' || true
  kn debug lab-quiet --image=busybox:1.37 --target=app --container=lab-debugger -- sh -c 'echo "the app, seen from the debug container:"; ps -o pid,user,args'
  sleep 5
  kn logs lab-quiet -c lab-debugger
  kn get pod lab-quiet -o jsonpath='{range .spec.ephemeralContainers[*]}{.name}: {.image}{"\n"}{end}'
}

# Step 5: Debug a node with kubectl debug.
# kubectl debug node/<name> runs a pod on that node in the host's network and process
# namespaces, with the node's file system mounted at /host: the way in on clusters without SSH
# to the nodes (EKS with Bottlerocket, for example). Here it lists the kubelet and containerd
# processes and the pods' log directories. The debugger pod stays in the namespace until
# deleted.
debug_node() {
  step "Step 5: Debug a node with kubectl debug"
  local out pod
  echo "\$ kubectl --context $CONTEXT -n $NS debug node/$WORKER --image=busybox:1.37 -- sh -c 'ps -o pid,args | grep -E \"kubelet |containerd\$\" | grep -v grep | cut -c1-120; ls /host/var/log/pods'"
  out=$(kubectl --context "$CONTEXT" -n "$NS" debug "node/$WORKER" --image=busybox:1.37 -- \
    sh -c 'ps -o pid,args | grep -E "kubelet |containerd\$" | grep -v grep | cut -c1-120; ls /host/var/log/pods' 2>&1)
  echo "$out"
  pod=$(echo "$out" | sed -n 's/^Creating debugging pod \([^ ]*\) .*/\1/p')
  [[ -n "$pod" ]] || { echo "Couldn't find the debugger pod's name in the output above" >&2; return; }
  kn wait --for=jsonpath='{.status.phase}'=Succeeded "pod/$pod" --timeout=120s || true
  kn logs "$pod"
  kn delete pod "$pod" --wait=false
}

# Step 6: Look at a node from the host.
# kind nodes are Docker containers, so docker exec reaches them directly: the kubelet's log with
# journalctl (why a pod can't start, a node can't register, a volume can't mount), and crictl,
# the container runtime's CLI, which sees containers even when the API server doesn't (static
# pods, a node that lost its connection).
node_from_host() {
  step "Step 6: Look at a node from the host"
  show docker exec "$WORKER" journalctl -u kubelet -n 10 --no-pager
  show docker exec "$WORKER" crictl pods --namespace "$NS"
  show docker exec "$WORKER" crictl ps
}

# Step 7: Check the control plane.
# /readyz?verbose lists the API server's own checks (etcd, informers, admission); /livez says
# whether it should be restarted. Neither covers the scheduler or the controller manager: their
# static pods in kube-system do, and the manifests the kubelet runs them from are on the
# control-plane node.
control_plane() {
  step "Step 7: Check the control plane"
  kc get --raw '/readyz?verbose'
  echo
  kc get --raw '/livez'
  echo
  kc -n kube-system get pods -o wide
  show docker exec "$CONTROL_PLANE" ls -l /etc/kubernetes/manifests
}

# Step 8: Pick a case.
# Lists the 17 cases by symptom. Break one, investigate with the tools from Steps 3-7, and
# check or fix it. Cases 14, 16 and 17 break the shared cluster; do them last.
how_to_play() {
  step "Step 8: Pick a case"
  list_cases
  echo
  echo "./run.sh break <n>    (or 'break random', one of the cases that stay in the lab's namespaces)"
  echo "./run.sh hint         hints for the case you broke last"
  echo "./run.sh check        is it solved?"
  echo "./run.sh fix          the cause, the fix, and the check"
}

# Step 9: Clean up (deletes everything the lab added).
# Repairs the shared cluster if a case left it broken (the scheduler's manifest moved back, the
# worker started, CoreDNS scaled back to 2), removes case 5's finalizer, then deletes every
# namespace labeled lab=troubleshooting and the saved case number. Safe to run when nothing
# exists.
cleanup() {
  step "Step 9: Clean up (namespaces labeled lab=troubleshooting; repair CoreDNS, $DOWN_NODE, the scheduler)"
  if cluster_exists; then
    scheduler_parked && restore_scheduler
    node_stopped && restore_node
    if [[ "$(kubectl --context "$CONTEXT" -n kube-system get deployment coredns -o jsonpath='{.spec.replicas}')" == "0" ]]; then
      restore_coredns
    fi
    release_finalizer
    kc delete namespace -l lab=troubleshooting --ignore-not-found --wait=true
  else
    echo "Cluster $CLUSTER_NAME does not exist"
  fi
  show rm -f "$STATE"
}

# Parse flags, then run a case command, cleanup, or the tour (Steps 1-8) in order.
main() {
  local args=() arg n
  for arg in "$@"; do
    case "$arg" in
      -y|--yes) AUTO_YES=true ;;
      *) args+=("$arg") ;;
    esac
  done

  case "${args[0]:-}" in
    "") ;;
    cleanup) cleanup; exit 0 ;;
    list) list_cases; exit 0 ;;
    break)
      n="${args[1]:-}"
      [[ -n "$n" ]] || { echo "Usage: ./run.sh break <n>|random" >&2; exit 1; }
      if [[ "$n" == random ]]; then
        local pool=(1 2 3 4 5 6 7 8 9 10 11 12 13 15)
        n=${pool[RANDOM % ${#pool[@]}]}
      fi
      valid_case "$n"
      break_case "$n"
      exit 0
      ;;
    hint)
      n=$(pick_case "${args[1]:-}")
      echo "Case $n: ${SYMPTOM[$n]}"
      echo "Hints (kubectl commands leave out --context $CONTEXT -n $NS):"
      echo "${HINT[$n]}"
      exit 0
      ;;
    check) n=$(pick_case "${args[1]:-}"); need_cluster; report_check "$n"; exit $? ;;
    fix) n=$(pick_case "${args[1]:-}"); fix_case "$n"; exit $? ;;
    *) echo "Unknown argument: ${args[0]} (see the usage at the top of run.sh)" >&2; exit 1 ;;
  esac

  check_cluster
  create_pods
  first_look
  debug_pod
  debug_node
  node_from_host
  control_plane
  how_to_play

  echo
  echo "Done. Run './run.sh cleanup' to remove everything the lab added."
}

main "$@"
