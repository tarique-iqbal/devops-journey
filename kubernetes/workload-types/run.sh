#!/usr/bin/env bash
# Workload types - Jobs for one-off tasks, CronJobs for schedules, DaemonSets for per-node agents.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    delete the lab's namespace (Step 12)
#
# Needs the cluster from ../cluster-setup. Every command is printed before it runs, and every
# kubectl command names the kind context explicitly, so it can never act on another cluster.
set -euo pipefail

# ---- Configuration (keep in sync with README.md and the manifests) ----
CLUSTER_NAME="lab-k8s"
CONTEXT="kind-$CLUSTER_NAME"
NAMESPACE="lab-workloads"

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

# Read one field of a lab object without printing the command: field <kind/name> <jsonpath>.
field() { kubectl --context "$CONTEXT" -n "$NAMESPACE" get "$1" -o jsonpath="$2" 2>/dev/null; }

# Print a Job's conditions, one per line: job_conditions <job>.
job_conditions() {
  kn get job "$1" -o jsonpath='{range .status.conditions[*]}{.type}={.status} ({.reason}): {.message}{"\n"}{end}'
}

# List a Job's pods: job_pods <job>. Every pod of a Job carries the label
# batch.kubernetes.io/job-name with the Job's name.
job_pods() { kn get pods -l "batch.kubernetes.io/job-name=$1" -o wide; }

# Print a Job's pod counts every time they change, until the Job is Complete or Failed or
# <timeout> seconds pass: watch_job <job> <timeout>.
watch_job() {
  local job=$1 timeout=$2 start=$SECONDS last="" now
  echo "Job $job, printed when it changes:"
  while (( SECONDS - start < timeout )); do
    now=$(field "job/$job" 'active={.status.active} succeeded={.status.succeeded} failed={.status.failed} {.status.conditions[?(@.status=="True")].type}')
    if [[ "$now" != "$last" ]]; then
      printf '  [%3ss] %s\n' "$((SECONDS - start))" "$now"
      last=$now
    fi
    [[ "$now" =~ (Complete|Failed)$ ]] && return 0
    sleep 1
  done
  echo "Timed out after ${timeout}s; see Troubleshooting in README.md" >&2
  return 1
}

# Return success if the given command is on PATH.
have() { command -v "$1" >/dev/null 2>&1; }

# Return success if the kind cluster exists.
cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

# Return success if the lab's namespace exists.
namespace_exists() { kubectl --context "$CONTEXT" get namespace "$NAMESPACE" >/dev/null 2>&1; }

# Stop if kube-proxy or CoreDNS isn't fully ready. This lab uses neither directly, but a broken
# kube-proxy is the sign of the host problem that also breaks other pods (see Troubleshooting).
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
# exist, or if kube-proxy or CoreDNS isn't ready.
check_cluster() {
  step "Step 1: Check the tools and the cluster"
  have kind || { echo "kind not found, install it first" >&2; exit 1; }
  have kubectl || { echo "kubectl not found, install it first" >&2; exit 1; }
  cluster_exists || { echo "cluster $CLUSTER_NAME not found, run ../cluster-setup/run.sh first" >&2; exit 1; }
  kc get nodes
  check_system_pods
}

# Step 2: Create the lab's namespace.
# Every Job, CronJob and DaemonSet in this lab goes into lab-workloads.
create_namespace() {
  step "Step 2: Create the namespace $NAMESPACE"
  show cat namespace.yaml
  kc apply -f namespace.yaml
}

# Step 3: Run a task to completion with a Job.
# A Deployment keeps pods running forever and restarts them when they exit. A Job does the
# opposite: it runs pods until the given number succeed (exit 0), then stops, and the pod stays
# as Completed so its logs can be read. Good for migrations, backups and batch work.
run_job() {
  step "Step 3: Run a task to completion with a Job"
  show cat job-once.yaml
  kn apply -f job-once.yaml
  watch_job lab-once 120
  kn get job lab-once
  job_pods lab-once
  kn logs job/lab-once
}

# Step 4: Run work in parallel with an indexed Job.
# completions 6 and parallelism 2: the Job keeps two pods running until six have succeeded.
# With completionMode Indexed each pod gets its own index (0-5) in JOB_COMPLETION_INDEX and in
# its name, so the work can be split without a queue.
parallel_job() {
  step "Step 4: Run work in parallel with an indexed Job"
  show cat job-indexed.yaml
  kn apply -f job-indexed.yaml
  watch_job lab-batch 180
  job_pods lab-batch
  kn logs -l batch.kubernetes.io/job-name=lab-batch --prefix
}

# Step 5: Retry a failing Job until its backoff limit.
# A pod that fails is replaced by a new one after a growing delay (10s, 20s, 40s... up to 6
# minutes), until backoffLimit retries are used up. Then the Job is Failed with reason
# BackoffLimitExceeded, and the failed pods stay for their logs. The Job never succeeds, but
# it also doesn't retry forever.
retry_job() {
  step "Step 5: Retry a failing Job until its backoff limit"
  show cat job-failures.yaml
  kn apply -f job-failures.yaml
  watch_job lab-flaky 240
  job_pods lab-flaky
  job_conditions lab-flaky
}

# Step 6: Stop early with a pod failure policy and a deadline.
# Some failures aren't worth retrying. lab-fatal's podFailurePolicy fails the Job as soon as
# its container exits with code 42, after one pod instead of six. lab-timeout's
# activeDeadlineSeconds stops the Job after 10 seconds and kills its pod, whatever it is doing.
fail_fast() {
  step "Step 6: Stop early with a pod failure policy and a deadline"
  watch_job lab-fatal 120
  job_pods lab-fatal
  job_conditions lab-fatal
  watch_job lab-timeout 120
  job_pods lab-timeout
  job_conditions lab-timeout
}

# Step 7: Run a Job on a schedule with a CronJob.
# A CronJob creates a Job from its jobTemplate at each time in its cron schedule, here every
# minute in UTC. 'kubectl create job --from=cronjob/...' runs it once now, outside the schedule,
# which is how to test one (that Job is also owned by the CronJob, but named by hand). After a scheduled run the CronJob records lastScheduleTime and keeps
# only the newest Jobs (history limits). suspend: true pauses the schedule without deleting it.
cron_job() {
  step "Step 7: Run a Job on a schedule with a CronJob"
  show cat cronjob.yaml
  kn apply -f cronjob.yaml
  kn get cronjob lab-tick
  if ! field job/lab-tick-now '{.metadata.name}' >/dev/null; then
    kn create job lab-tick-now --from=cronjob/lab-tick
  fi
  watch_job lab-tick-now 120
  kn logs job/lab-tick-now
  echo "Waiting for the first scheduled run (at the start of the next minute)..."
  local i
  for i in $(seq 1 90); do
    [[ -n "$(field cronjob/lab-tick '{.status.lastSuccessfulTime}')" ]] && break
    sleep 2
  done
  kn get cronjob lab-tick
  kn get jobs
  local scheduled
  scheduled=$(field jobs '{range .items[?(@.metadata.ownerReferences[0].kind=="CronJob")]}{.metadata.name}{"\n"}{end}' | grep -v '^lab-tick-now$' | tail -n 1 || true)
  [[ -n "$scheduled" ]] && kn logs "job/$scheduled"
  kn patch cronjob lab-tick -p '{"spec":{"suspend":true}}'
  kn get cronjob lab-tick
}

# Step 8: See a finished Job clean itself up.
# lab-once from Step 3 has ttlSecondsAfterFinished: 60. The TTL controller deletes the Job,
# and with it its pod, 60 seconds after it finished. Without a TTL (or a CronJob's history
# limits) finished Jobs and their pods stay until someone deletes them.
ttl_cleanup() {
  step "Step 8: See a finished Job clean itself up"
  echo "lab-once finished at: $(field job/lab-once '{.status.completionTime}')"
  kn wait --for=delete job/lab-once --timeout=120s || true
  kn get jobs
}

# Step 9: Run one pod per node with a DaemonSet.
# A DaemonSet runs one copy of its pod on every node that matches, and adds or removes pods as
# nodes join or leave; there is no replica count. kube-proxy and kindnet are DaemonSets. This
# one has no toleration for the control-plane node's taint, so it runs on the two workers only.
daemonset() {
  step "Step 9: Run one pod per node with a DaemonSet"
  kc -n kube-system get daemonsets
  kc get nodes -o custom-columns='NODE:.metadata.name,TAINTS:.spec.taints[*].key'
  show cat daemonset.yaml
  kn apply -f daemonset.yaml
  kn rollout status daemonset/lab-node-agent --timeout=120s
  kn get daemonset lab-node-agent
  kn get pods -l app=lab-node-agent -o wide
  kn logs -l app=lab-node-agent --prefix
}

# Step 10: Add a toleration to run on every node.
# A toleration for node-role.kubernetes.io/control-plane lets the pods onto the control-plane
# node too, as system agents need. The template changed, so the DaemonSet replaces its pods one
# node at a time (maxUnavailable 1) and adds the third.
daemonset_all_nodes() {
  step "Step 10: Add a toleration to run on every node"
  show diff daemonset.yaml daemonset-all-nodes.yaml || true
  kn apply -f daemonset-all-nodes.yaml
  kn rollout status daemonset/lab-node-agent --timeout=180s
  kn get daemonset lab-node-agent
  kn get pods -l app=lab-node-agent -o wide
  kn logs -l app=lab-node-agent --prefix
}

# Step 11: Pick the right controller.
# Puts the five workload controllers side by side: what each one runs and what it is for, so
# the choice for a new workload comes down to how long its pods should live and where.
choose_controller() {
  step "Step 11: Pick the right controller"
  kn get jobs,cronjobs,daemonsets
  echo
  echo "Which controller for which job:"
  printf '%-14s %-40s %s\n' "Controller" "Runs" "Use it for"
  printf '%-14s %-40s %s\n' "Deployment" "N interchangeable pods, forever" "web apps, APIs, workers"
  printf '%-14s %-40s %s\n' "StatefulSet" "N pods with stable names and volumes" "databases, clustered apps (lab 13)"
  printf '%-14s %-40s %s\n' "Job" "pods until N succeed, then stop" "migrations, backups, batch work"
  printf '%-14s %-40s %s\n' "CronJob" "a Job on a schedule" "nightly reports, cleanups"
  printf '%-14s %-40s %s\n' "DaemonSet" "one pod per (matching) node" "log collectors, node agents, CNI"
}

# Step 12: Clean up (deletes the namespace).
# Deleting the namespace deletes the Jobs, the CronJob, the DaemonSet and their pods. The
# cluster stays for the next labs. Safe to run when nothing exists.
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
  run_job
  parallel_job
  retry_job
  fail_fast
  cron_job
  ttl_cleanup
  daemonset
  daemonset_all_nodes
  choose_controller

  echo
  echo "Done. Run './run.sh cleanup' to delete the namespace $NAMESPACE."
}

main "$@"
