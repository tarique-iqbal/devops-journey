#!/usr/bin/env bash
# Probes and resources - tell Kubernetes when a container is healthy, and how much it may use.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    delete the lab's namespace (Step 10)
#
# Needs the cluster from ../cluster-setup. Every command is printed before it runs, and every
# kubectl command names the kind context explicitly, so it can never act on another cluster.
set -euo pipefail

# ---- Configuration (keep in sync with README.md and the manifests) ----
CLUSTER_NAME="lab-k8s"
CONTEXT="kind-$CLUSTER_NAME"
NAMESPACE="lab-probes"
READY_FILE="/usr/share/nginx/html/ready.html"   # the page the readiness probe asks for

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

# Return success if the given command is on PATH.
have() { command -v "$1" >/dev/null 2>&1; }

# Return success if the kind cluster exists.
cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

# Return success if the lab's namespace exists.
namespace_exists() { kubectl --context "$CONTEXT" get namespace "$NAMESPACE" >/dev/null 2>&1; }

# Delete what a manifest created on an earlier run, then apply it, so each step starts fresh:
# fresh <file>. Foreground cascade waits until a Deployment's pods are gone too.
fresh() {
  kn delete -f "$1" --ignore-not-found --wait=true --cascade=foreground
  kn apply -f "$1"
}

# Print the names of the lab-web pods, one per line.
web_pods() {
  kubectl --context "$CONTEXT" -n "$NAMESPACE" get pods -l app=lab-web \
    -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}'
}

# Show the lab-web endpoints with their ready state.
web_endpoints() {
  kn get endpointslices -l kubernetes.io/service-name=lab-web \
    -o jsonpath='{range .items[*].endpoints[*]}{.addresses[0]}  ready={.conditions.ready}  pod={.targetRef.name}{"\n"}{end}'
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
# Stops if kind or kubectl is missing, or if the cluster from the cluster-setup lab does not
# exist. Every later command passes --context kind-lab-k8s, so it is the lab cluster that
# answers, whatever your current kubectl context is.
# It also stops if kube-proxy or CoreDNS isn't ready, since every Service and DNS name in the
# labs depends on them.
check_cluster() {
  step "Step 1: Check the tools and the cluster"
  have kind || { echo "kind not found, install it first" >&2; exit 1; }
  have kubectl || { echo "kubectl not found, install it first" >&2; exit 1; }
  cluster_exists || { echo "cluster $CLUSTER_NAME not found, run ../cluster-setup/run.sh first" >&2; exit 1; }
  kc get nodes
  check_system_pods
}

# Step 2: Create the lab's namespace.
# Everything in this lab goes into the namespace lab-probes, so cleanup is one command and
# nothing collides with other labs.
create_namespace() {
  step "Step 2: Create the namespace $NAMESPACE"
  show cat namespace.yaml
  kc apply -f namespace.yaml
}

# Step 3: Restart a stuck container with a liveness probe.
# A running process is not always a working one: it can deadlock or hang. A liveness probe is a
# check kubelet runs on a schedule (a command, an HTTP GET, a TCP connect or a gRPC call);
# after failureThreshold failures in a row kubelet kills the container and restarts it under
# the pod's restartPolicy. Removing /tmp/healthy makes the probe fail, and RESTARTS goes to 1.
liveness_probe() {
  step "Step 3: Restart a stuck container with a liveness probe"
  show cat pod-liveness.yaml
  fresh pod-liveness.yaml
  kn wait --for=condition=Ready pod/lab-liveness --timeout=120s
  kn get pod lab-liveness -o jsonpath='{"liveness probe: "}{.spec.containers[0].livenessProbe}{"\n"}'
  kn exec lab-liveness -- rm /tmp/healthy
  echo "The probe now fails; kubelet restarts the container after two failures (about 10 seconds)..."
  kn wait --for=jsonpath='{.status.containerStatuses[0].restartCount}'=1 pod/lab-liveness --timeout=90s
  kn get pod lab-liveness
  kn get events --field-selector involvedObject.name=lab-liveness --sort-by=.lastTimestamp
}

# Step 4: Keep traffic away with a readiness probe.
# A readiness probe decides whether a pod should receive traffic, not whether it should live.
# nginx is running, but the probe asks for /ready.html, which doesn't exist yet, so both pods
# show 0/1 and their endpoints are ready=false. Creating the file makes them Ready; removing it
# from one pod takes only that pod out of the Service. The container is never restarted. The
# Deployment is recreated first, so a re-run starts again without the file.
readiness_probe() {
  step "Step 4: Keep traffic away with a readiness probe"
  show cat deployment-readiness.yaml
  fresh deployment-readiness.yaml
  kn rollout status deployment/lab-web --timeout=20s || echo "(not available: the readiness probe fails, as intended)"
  kn wait --for=jsonpath='{.status.phase}'=Running pod -l app=lab-web --timeout=60s
  kn get pods -l app=lab-web
  web_endpoints
  local pod
  for pod in $(web_pods); do
    kn exec "$pod" -- touch "$READY_FILE"
  done
  kn wait --for=condition=Ready pod -l app=lab-web --timeout=60s
  kn get pods -l app=lab-web
  web_endpoints
  pod=$(web_pods | head -n 1)
  kn exec "$pod" -- rm "$READY_FILE"
  kn wait --for=condition=Ready=false pod/"$pod" --timeout=60s
  kn get pods -l app=lab-web
  web_endpoints
  kn exec "$pod" -- touch "$READY_FILE"
}

# Step 5: Give a slow app time to start with a startup probe.
# Both pods run an app that needs 20 seconds to start, with a liveness probe that fails until it
# has. Without a startup probe, liveness kills the app after about 10 seconds, every time, so
# it never finishes starting. A startup probe holds off liveness and readiness until it first
# succeeds, here allowing up to 60 seconds, so lab-slow-start becomes Ready after about 20.
startup_probe() {
  step "Step 5: Give a slow app time to start with a startup probe"
  show cat pod-startup.yaml
  fresh pod-startup.yaml
  kn wait --for=condition=Ready pod/lab-slow-start --timeout=90s
  echo "Waiting 25 more seconds so lab-no-startup is killed again..."
  sleep 25
  kn get pods lab-no-startup lab-slow-start
  kn get events --field-selector involvedObject.name=lab-no-startup --sort-by=.lastTimestamp
}

# Step 6: See requests drive scheduling.
# Requests are what a container is guaranteed, and the scheduler only places a pod on a node
# whose allocatable capacity minus the requests already placed there is enough. Actual use
# doesn't count. A pod requesting 64Gi of memory fits nowhere and stays Pending with a
# FailedScheduling event. (kind nodes report the whole host's CPUs and memory as their own.)
requests_scheduling() {
  step "Step 6: See requests drive scheduling"
  kc get nodes -o custom-columns='NAME:.metadata.name,CPU:.status.allocatable.cpu,MEMORY:.status.allocatable.memory'
  echo "\$ kubectl --context $CONTEXT describe node lab-k8s-worker | sed -n '/^Allocated resources:/,/^Events:/p'"
  kubectl --context "$CONTEXT" describe node lab-k8s-worker | sed -n '/^Allocated resources:/,/^Events:/p'
  show cat pod-too-big.yaml
  fresh pod-too-big.yaml
  sleep 5
  kn get pod lab-too-big
  kn get events --field-selector involvedObject.name=lab-too-big
}

# Step 7: Read the QoS classes.
# Kubernetes puts each pod into a quality-of-service class based on its requests and limits.
# When a node runs short of memory, kubelet evicts BestEffort pods first, then Burstable pods
# using more than they requested, and Guaranteed pods last. The class is in status.qosClass.
qos_classes() {
  step "Step 7: Read the QoS classes"
  show cat pods-qos.yaml
  kn apply -f pods-qos.yaml
  kn wait --for=condition=Ready pod/lab-guaranteed pod/lab-burstable pod/lab-besteffort --timeout=120s
  kn get pods lab-guaranteed lab-burstable lab-besteffort \
    -o custom-columns='NAME:.metadata.name,QOS:.status.qosClass,CPU_REQ:.spec.containers[0].resources.requests.cpu,CPU_LIM:.spec.containers[0].resources.limits.cpu,MEM_REQ:.spec.containers[0].resources.requests.memory,MEM_LIM:.spec.containers[0].resources.limits.memory'
}

# Step 8: Go over the memory limit.
# A memory limit is enforced by the kernel through the container's cgroup: memory can't be
# throttled, so a process that goes over is killed by the OOM killer. kubelet records the
# reason OOMKilled and exit code 137 (128 + signal 9). With restartPolicy Always it would be
# restarted and end up in CrashLoopBackOff.
oom_killed() {
  step "Step 8: Go over the memory limit"
  show cat pod-oom.yaml
  fresh pod-oom.yaml
  kn wait --for=jsonpath='{.status.phase}'=Failed pod/lab-oom --timeout=120s
  kn get pod lab-oom
  kn get pod lab-oom -o jsonpath='{"reason: "}{.status.containerStatuses[0].state.terminated.reason}{"\nexit code: "}{.status.containerStatuses[0].state.terminated.exitCode}{"\n"}'
}

# Step 9: Hit the CPU limit.
# CPU is different: a container over its CPU limit is throttled, never killed. A limit of 100m
# becomes the cgroup setting cpu.max "10000 100000", 10 ms of CPU time per 100 ms period. The
# busy loop uses its share and then waits, which cpu.stat counts in nr_throttled and
# throttled_usec. Throttling shows up as slowness, which is why many teams set CPU requests
# but no CPU limits.
cpu_throttling() {
  step "Step 9: Hit the CPU limit"
  show cat pod-cpu.yaml
  fresh pod-cpu.yaml
  kn wait --for=condition=Ready pod/lab-cpu --timeout=120s
  kn exec lab-cpu -- cat /sys/fs/cgroup/cpu.max
  sleep 5
  kn exec lab-cpu -- cat /sys/fs/cgroup/cpu.stat
  sleep 5
  kn exec lab-cpu -- cat /sys/fs/cgroup/cpu.stat
  kn get pod lab-cpu
}

# Step 10: Clean up (deletes the namespace).
# Deleting the namespace deletes every pod, the Deployment and the Service. The cluster stays
# for the next labs. Safe to run when the namespace or the cluster does not exist.
cleanup() {
  step "Step 10: Clean up (deletes the namespace $NAMESPACE)"
  if ! cluster_exists; then
    echo "Cluster $CLUSTER_NAME does not exist, nothing to clean up"
    return
  fi
  if namespace_exists; then
    kc delete namespace "$NAMESPACE" --wait=true
  else
    echo "Namespace $NAMESPACE does not exist"
  fi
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
  create_namespace
  liveness_probe
  readiness_probe
  startup_probe
  requests_scheduling
  qos_classes
  oom_killed
  cpu_throttling

  echo
  echo "Done. Run './run.sh cleanup' to delete the namespace $NAMESPACE."
}

main "$@"
