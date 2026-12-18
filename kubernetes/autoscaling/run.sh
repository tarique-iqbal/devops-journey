#!/usr/bin/env bash
# Autoscaling - install metrics-server, scale a CPU-bound app out and back in with a
# HorizontalPodAutoscaler under generated load, and read the VerticalPodAutoscaler's
# recommendations for its requests.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    delete the app, metrics-server, the VPA and its CRDs (Step 12)
#
# Needs the cluster from ../cluster-setup. Every command is printed before it runs, and every
# kubectl and helm command names the kind context explicitly, so it can never act on another
# cluster. Steps 7 and 8 take a few minutes each: they wait for the HPA to react.
set -euo pipefail

# ---- Configuration (keep in sync with README.md and the manifests) ----
CLUSTER_NAME="lab-k8s"
CONTEXT="kind-$CLUSTER_NAME"
NS="lab-autoscaling"                   # the app, the load generator and the autoscalers
SYSTEM_NS="lab-autoscaling-system"     # metrics-server and the VPA recommender
MS_RELEASE="lab-metrics-server"
MS_REPO="https://kubernetes-sigs.github.io/metrics-server/"
MS_VERSION="3.14.0"                    # metrics-server v0.9.0
VPA_RELEASE="lab-vpa"
VPA_REPO="https://kubernetes.github.io/autoscaler"
VPA_VERSION="0.18.0"                   # VPA v1.8.1
VPA_CRDS="verticalpodautoscalers.autoscaling.k8s.io verticalpodautoscalercheckpoints.autoscaling.k8s.io"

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

# Run kubectl in the lab namespace: kn <kubectl arguments...>.
kn() { kc -n "$NS" "$@"; }

# Run helm against the lab cluster only: hc <helm arguments...>.
hc() { show helm --kube-context "$CONTEXT" "$@"; }

# Return success if the given command is on PATH.
have() { command -v "$1" >/dev/null 2>&1; }

# Return success if the kind cluster exists.
cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

# Return success if the Helm release exists: release_exists <release>.
release_exists() { helm --kube-context "$CONTEXT" -n "$SYSTEM_NS" status "$1" >/dev/null 2>&1; }

# Print one line about the HPA lab-cpu: the time, the Deployment's replicas, the HPA's
# measured CPU utilization and its desired replica count.
hpa_line() {
  local line
  line=$(kubectl --context "$CONTEXT" -n "$NS" get hpa lab-cpu \
    -o jsonpath='{.status.currentReplicas} {.status.currentMetrics[0].resource.current.averageUtilization} {.status.desiredReplicas}' 2>/dev/null || true)
  read -r HPA_CURRENT HPA_UTIL HPA_DESIRED <<<"$line"
  printf '%-9s %-9s %-12s %s\n' "$(date +%T)" "${HPA_CURRENT:-?}" "${HPA_UTIL:-?}%" "${HPA_DESIRED:-?}"
}

# Watch the HPA every 15 s (its sync period) for at most <seconds>, until it has scaled
# "up" and kept the same replica count for three samples, or scaled "down" to 1:
# watch_hpa <seconds> <up|down>.
watch_hpa() {
  local limit=$1 direction=$2 start prev="" same=0
  start=$SECONDS
  echo "Watching the HPA every 15 s (up to ${limit} s):"
  printf '%-9s %-9s %-12s %s\n' TIME REPLICAS CPU/TARGET DESIRED
  while (( SECONDS - start < limit )); do
    hpa_line
    if [[ "$direction" == up ]]; then
      if [[ "${HPA_CURRENT:-1}" -gt 1 && "$HPA_CURRENT" == "$prev" ]]; then same=$((same + 1)); else same=0; fi
      (( same >= 3 )) && break
    elif [[ "${HPA_CURRENT:-0}" == 1 ]]; then
      break
    fi
    prev=${HPA_CURRENT:-}
    sleep 15
  done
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
# Stops if kind, kubectl or helm is missing, if the cluster from the cluster-setup lab does
# not exist, or if kube-proxy or CoreDNS isn't ready. It also stops if a metrics API is
# already served by something other than this lab's release: there can be only one.
check_cluster() {
  step "Step 1: Check the tools and the cluster"
  local tool
  for tool in kind kubectl helm; do
    have "$tool" || { echo "$tool not found, install it first" >&2; exit 1; }
  done
  cluster_exists || { echo "cluster $CLUSTER_NAME not found, run ../cluster-setup/run.sh first" >&2; exit 1; }
  if kubectl --context "$CONTEXT" get apiservice v1beta1.metrics.k8s.io >/dev/null 2>&1 \
      && ! release_exists "$MS_RELEASE"; then
    echo "The metrics API (v1beta1.metrics.k8s.io) is already served by another install; remove it first" >&2
    exit 1
  fi
  kc get nodes
  check_system_pods
}

# Step 2: Create the namespaces, and see that there are no metrics yet.
# Kubernetes itself keeps no usage data: 'kubectl top' needs the metrics API, which nothing
# serves yet, so it fails. That is the gap metrics-server fills.
create_namespaces() {
  step "Step 2: Create the namespaces, and see that there are no metrics yet"
  show cat namespace.yaml
  kc apply -f namespace.yaml
  kc top nodes || true
}

# Step 3: Install metrics-server.
# It asks every kubelet for its containers' CPU and memory usage (the kubelet gets them from
# cgroups through the container runtime) every 15 s, keeps only the latest values in memory,
# and serves them as the aggregated API metrics.k8s.io: an APIService tells the API server to
# forward those paths to it. The HPA, the VPA recommender and 'kubectl top' all read it. The
# first values appear about a minute after it starts.
install_metrics_server() {
  step "Step 3: Install metrics-server"
  show cat metrics-server-values.yaml
  hc upgrade --install "$MS_RELEASE" metrics-server --repo "$MS_REPO" --version "$MS_VERSION" \
    -n "$SYSTEM_NS" -f metrics-server-values.yaml --wait --timeout 5m
  kc wait --for=condition=Available apiservice/v1beta1.metrics.k8s.io --timeout=180s
  kc get apiservice v1beta1.metrics.k8s.io
  local i
  echo "Waiting for the first metrics..."
  for i in $(seq 1 30); do
    kubectl --context "$CONTEXT" top nodes >/dev/null 2>&1 && break
    sleep 5
  done
  kc top nodes
}

# Step 4: Deploy the app and the load generator.
# burn.py becomes the ConfigMap lab-cpu-code (rendered with --dry-run and applied, so a re-run
# updates it) for the lab-cpu Deployment: one pod requesting 200m CPU, limited to 500m.
# lab-load, the load generator, starts with 0 replicas.
deploy_app() {
  step "Step 4: Deploy the app and the load generator"
  echo "\$ kubectl --context $CONTEXT -n $NS create configmap lab-cpu-code --from-file=burn.py --dry-run=client -o yaml | kubectl --context $CONTEXT apply -f -"
  kubectl --context "$CONTEXT" -n "$NS" create configmap lab-cpu-code --from-file=burn.py --dry-run=client -o yaml \
    | kubectl --context "$CONTEXT" apply -f -
  show cat app.yaml
  kn apply -f app.yaml -f load.yaml
  kn rollout status deployment/lab-cpu --timeout=180s
  kn get deployments,pods
}

# Step 5: Read the metrics.
# 'kubectl top' is a view of the metrics API; the same data is available raw from the API
# server under /apis/metrics.k8s.io. Behind it, each kubelet's /metrics/resource endpoint,
# reached here through the API server's node proxy, is what metrics-server scrapes. The idle
# app uses about 1m of its 200m request.
read_metrics() {
  step "Step 5: Read the metrics"
  local i
  for i in $(seq 1 20); do
    [[ -n "$(kubectl --context "$CONTEXT" -n "$NS" top pods -l app=lab-cpu --no-headers 2>/dev/null)" ]] && break
    sleep 5
  done
  kn top pods
  kc get --raw "/apis/metrics.k8s.io/v1beta1/namespaces/$NS/pods"
  echo
  echo "\$ kubectl --context $CONTEXT get --raw /api/v1/nodes/$CLUSTER_NAME-worker/proxy/metrics/resource | grep '^container_cpu_usage_seconds_total' | head -n 5"
  kubectl --context "$CONTEXT" get --raw "/api/v1/nodes/$CLUSTER_NAME-worker/proxy/metrics/resource" \
    | grep '^container_cpu_usage_seconds_total' | head -n 5 || true
}

# Step 6: Create the HorizontalPodAutoscaler.
# Target 50% of the CPU request (100m per pod), 1 to 8 replicas, faster scale-down than the
# default. At first TARGETS shows <unknown> until the controller's first read of the metrics,
# then about 1%/50% with 1 replica, the minimum.
create_hpa() {
  step "Step 6: Create the HorizontalPodAutoscaler"
  show cat hpa.yaml
  kn apply -f hpa.yaml
  kn get hpa lab-cpu
  sleep 30
  kn get hpa lab-cpu
}

# Step 7: Generate load and watch it scale out.
# Two load pods keep about half a CPU busy in lab-cpu. With one pod that is far above 100m,
# so the HPA raises the replica count (desired = ceil(replicas x utilization / 50)), new pods
# start, the load spreads over them and the utilization per pod falls, until it settles near
# the target, usually at 4 to 6 replicas. Each change takes a 15 s sync plus the time for new
# metrics, so this takes a few minutes.
scale_out() {
  step "Step 7: Generate load and watch it scale out"
  kn scale deployment/lab-load --replicas=2
  kn rollout status deployment/lab-load --timeout=120s
  watch_hpa 300 up
  kn get hpa lab-cpu
  kn top pods -l app=lab-cpu
}

# Step 8: Stop the load and watch it scale in.
# Utilization drops to about 1% at once, but the HPA scales down only after 60 s of lower
# recommendations (stabilizationWindowSeconds) and then by at most half of the pods every
# 15 s, down to minReplicas. The events record every decision and its reason.
scale_in() {
  step "Step 8: Stop the load and watch it scale in"
  kn scale deployment/lab-load --replicas=0
  watch_hpa 300 down
  kn describe hpa lab-cpu
}

# Step 9: See an HPA that can't work: pods without a CPU request.
# lab-no-requests has no CPU request, so its utilization can't be computed. TARGETS stays
# <unknown>, the condition ScalingActive is False and the events say FailedGetResourceMetric.
# The HPA never fails loudly; it just doesn't scale.
no_requests() {
  step "Step 9: See an HPA that can't work: pods without a CPU request"
  show cat no-requests.yaml
  kn apply -f no-requests.yaml
  kn rollout status deployment/lab-no-requests --timeout=120s
  sleep 45
  kn get hpa lab-no-requests
  kn get hpa lab-no-requests \
    -o jsonpath='{range .status.conditions[*]}{.type}={.status} ({.reason}): {.message}{"\n"}{end}'
  kn events --for hpa/lab-no-requests
}

# Step 10: Install the VPA recommender and create a VPA.
# The Vertical Pod Autoscaler sizes requests instead of replica counts. Only its recommender is
# installed, with its CRDs; the VPA for lab-cpu has updateMode Off, so it only records
# recommendations. Some load runs meanwhile, so there is usage to learn from.
install_vpa() {
  step "Step 10: Install the VPA recommender and create a VPA"
  show cat vpa-values.yaml
  hc upgrade --install "$VPA_RELEASE" vertical-pod-autoscaler --repo "$VPA_REPO" --version "$VPA_VERSION" \
    -n "$SYSTEM_NS" -f vpa-values.yaml --wait --timeout 5m
  kc -n "$SYSTEM_NS" get pods
  # shellcheck disable=SC2086  # one argument per CRD
  kc get crd $VPA_CRDS
  show cat vpa.yaml
  kn apply -f vpa.yaml
  kn scale deployment/lab-load --replicas=1
}

# Step 11: Read the VPA's recommendation.
# The recommender samples usage every minute and keeps a decaying histogram per container.
# target is what it would set as the request, lowerBound and upperBound the range it considers
# fine; with only minutes of data the bounds are wide, and they narrow over days. Compare
# target with the 200m request in app.yaml. The load is stopped afterwards.
read_vpa() {
  step "Step 11: Read the VPA's recommendation"
  local i
  echo "Waiting for the first recommendation (the recommender runs once a minute)..."
  for i in $(seq 1 36); do
    [[ -n "$(kubectl --context "$CONTEXT" -n "$NS" get vpa lab-cpu \
      -o jsonpath='{.status.recommendation.containerRecommendations[0].target.cpu}' 2>/dev/null)" ]] && break
    sleep 5
  done
  kn get vpa lab-cpu
  kn get vpa lab-cpu \
    -o jsonpath='{range .status.recommendation.containerRecommendations[*]}container {.containerName}:{"\n"}  lowerBound {.lowerBound}{"\n"}  target     {.target}{"\n"}  upperBound {.upperBound}{"\n"}{end}'
  kn get deployment lab-cpu -o jsonpath='requests now: {.spec.template.spec.containers[0].resources.requests}{"\n"}'
  kn scale deployment/lab-load --replicas=0
}

# Step 12: Clean up (deletes everything the lab added).
# The app's namespace first (with the HPAs and the VPA, while the VPA CRD still exists), then
# both Helm releases (which remove the metrics APIService and the cluster roles), the VPA CRDs
# if any remain, and the add-on namespace. Safe to run when nothing exists.
cleanup() {
  step "Step 12: Clean up (namespace $NS, metrics-server, the VPA and its CRDs)"
  if ! cluster_exists; then
    echo "Cluster $CLUSTER_NAME does not exist"
    return
  fi
  kc delete namespace "$NS" --ignore-not-found --wait=true
  local release
  for release in "$VPA_RELEASE" "$MS_RELEASE"; do
    if release_exists "$release"; then
      hc uninstall "$release" -n "$SYSTEM_NS" --wait
    else
      echo "Helm release $release does not exist"
    fi
  done
  # shellcheck disable=SC2086  # one argument per CRD
  kc delete crd $VPA_CRDS --ignore-not-found
  kc delete namespace -l lab=autoscaling --ignore-not-found --wait=true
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
  install_metrics_server
  deploy_app
  read_metrics
  create_hpa
  scale_out
  scale_in
  no_requests
  install_vpa
  read_vpa

  echo
  echo "Done. Run './run.sh cleanup' to remove everything the lab added."
}

main "$@"
