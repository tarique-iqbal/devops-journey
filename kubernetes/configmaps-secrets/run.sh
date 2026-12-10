#!/usr/bin/env bash
# ConfigMaps and Secrets - pass configuration to pods, and see when a pod sees a change.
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
NAMESPACE="lab-config"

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

# Run a shell command in a pod of the lab: in_pod <pod> '<command>'.
in_pod() { kn exec "$1" -- sh -c "$2"; }

# Return success if the given command is on PATH.
have() { command -v "$1" >/dev/null 2>&1; }

# Return success if the kind cluster exists.
cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

# Return success if the lab's namespace exists.
namespace_exists() { kubectl --context "$CONTEXT" get namespace "$NAMESPACE" >/dev/null 2>&1; }

# Wait until a file in a pod contains some text, checking every 5 seconds for up to 2 minutes:
# wait_for_text <pod> <file> <text>. Prints how long it took.
wait_for_text() {
  local pod=$1 file=$2 text=$3 waited=0
  echo "Waiting for $file in $pod to contain '$text' (kubelet syncs volumes about once a minute)..."
  until kubectl --context "$CONTEXT" -n "$NAMESPACE" exec "$pod" -- grep -q "$text" "$file" 2>/dev/null; do
    if (( waited >= 120 )); then
      echo "Still not updated after ${waited}s; check again with: kubectl --context $CONTEXT -n $NAMESPACE exec $pod -- cat $file"
      return 0
    fi
    sleep 5
    waited=$((waited + 5))
  done
  echo "Updated after about ${waited}s"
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
# Everything in this lab goes into the namespace lab-config, so cleanup is one command and
# nothing collides with other labs.
create_namespace() {
  step "Step 2: Create the namespace $NAMESPACE"
  show cat namespace.yaml
  kc apply -f namespace.yaml
}

# Step 3: Create a ConfigMap.
# A ConfigMap holds non-secret configuration as key/value pairs, apart from the image, so the
# same image runs with different settings in each environment. Values can be short (APP_COLOR)
# or whole files (app.properties). 'kubectl create configmap --from-literal/--from-file' builds
# the same object; with --dry-run=client -o yaml it prints the manifest instead of creating it.
create_configmap() {
  step "Step 3: Create a ConfigMap"
  show cat configmap.yaml
  kn apply -f configmap.yaml
  kn get configmap lab-settings
  kn describe configmap lab-settings
  kn create configmap lab-example --from-literal=APP_COLOR=blue --from-literal=APP_MODE=dev --dry-run=client -o yaml
}

# Step 4: Create a Secret.
# A Secret has the same shape as a ConfigMap, but is meant for passwords, tokens and keys. The
# API server stores the values base64-encoded under 'data', which anyone who can read the
# Secret can decode, as shown here. What protects Secrets is RBAC (lab 18), keeping them out of
# git, and optionally encryption at rest in etcd. kubelet keeps mounted Secrets in memory
# (tmpfs), never on the node's disk.
create_secret() {
  step "Step 4: Create a Secret"
  show cat secret.yaml
  kn apply -f secret.yaml
  kn get secret lab-db
  kn get secret lab-db -o jsonpath='{.data}{"\n"}'
  echo "Decoding DB_PASSWORD:"
  kubectl --context "$CONTEXT" -n "$NAMESPACE" get secret lab-db -o jsonpath='{.data.DB_PASSWORD}' | base64 -d
  echo
}

# Step 5: Use them in a pod.
# The pod reads the ConfigMap and the Secret in every common way: one key as an environment
# variable, all keys as environment variables with envFrom, all keys as files in a volume
# (each key becomes a file), one key through subPath, and the Secret as files readable only by
# their owner (defaultMode 0400). The pod is recreated first so it starts from the current
# values when the lab is re-run.
use_in_pod() {
  step "Step 5: Use them in a pod"
  show cat pod-config.yaml
  kn delete pod lab-app --ignore-not-found
  kn apply -f pod-config.yaml
  kn wait --for=condition=Ready pod/lab-app --timeout=120s
  in_pod lab-app 'env | grep -E "^(APP_|COLOR_|DB_)" | sort'
  in_pod lab-app 'ls /etc/app; echo "--- /etc/app/app.properties"; cat /etc/app/app.properties'
  in_pod lab-app 'ls -lL /etc/secret; cat /etc/secret/DB_USER; echo'
}

# Step 6: Change the ConfigMap while the pod runs.
# Environment variables are set once, when the container starts, so they never change. Files
# from a ConfigMap volume are symlinks into a hidden timestamped directory, and kubelet swaps
# that directory atomically when the ConfigMap changes, so the files follow within about a
# minute. A file mounted with subPath is copied in at start and does not follow.
update_live() {
  step "Step 6: Change the ConfigMap while the pod runs"
  kn patch configmap lab-settings --type=merge -p '{"data":{"APP_COLOR":"green"}}'
  wait_for_text lab-app /etc/app/APP_COLOR green
  in_pod lab-app 'echo "volume file:  $(cat /etc/app/APP_COLOR)"; echo "subPath file: $(cat /etc/app-subpath/APP_COLOR)"; echo "env APP_COLOR: $APP_COLOR"'
  in_pod lab-app 'ls -la /etc/app'
}

# Step 7: Restart the pod to pick up the new values.
# A pod only sees new environment variables (and subPath files) when its container is created
# again. For a bare pod that means deleting and recreating it; for a Deployment it means a
# rollout, for example 'kubectl rollout restart' (lab 5). Tools like Helm put a hash of the
# config in a pod template annotation, so a config change triggers a rollout on its own.
restart_pod() {
  step "Step 7: Restart the pod to pick up the new values"
  kn delete pod lab-app
  kn apply -f pod-config.yaml
  kn wait --for=condition=Ready pod/lab-app --timeout=120s
  in_pod lab-app 'echo "volume file:  $(cat /etc/app/APP_COLOR)"; echo "subPath file: $(cat /etc/app-subpath/APP_COLOR)"; echo "env APP_COLOR: $APP_COLOR"'
}

# Step 8: Freeze a ConfigMap.
# With immutable: true the API server rejects any change to the data. kubelet then stops
# watching it, which saves load on large clusters, and nobody changes it by accident. To change
# an immutable ConfigMap you create a new one under a new name and point the pods at it, which
# also makes every change a rollout.
immutable_configmap() {
  step "Step 8: Freeze a ConfigMap"
  show cat configmap-frozen.yaml
  kn apply -f configmap-frozen.yaml
  kn patch configmap lab-frozen --type=merge -p '{"data":{"RELEASE":"2027.01"}}' \
    || echo "(refused: the ConfigMap is immutable)"
}

# Step 9: Read pod information with the Downward API.
# The Downward API passes a pod's own details to its containers without calling the API
# server: name, namespace, IP, node and resource limits as environment variables (fixed at
# start), and labels and annotations as files, which kubelet updates when they change.
downward_api() {
  step "Step 9: Read pod information with the Downward API"
  show cat pod-downward.yaml
  kn delete pod lab-downward --ignore-not-found
  kn apply -f pod-downward.yaml
  kn wait --for=condition=Ready pod/lab-downward --timeout=120s
  in_pod lab-downward 'env | grep -E "^(POD_|NODE_|MEMORY_)" | sort'
  in_pod lab-downward 'cat /etc/podinfo/labels; echo; cat /etc/podinfo/annotations; echo'
  kn label pod lab-downward tier=frontend --overwrite
  wait_for_text lab-downward /etc/podinfo/labels frontend
  in_pod lab-downward 'cat /etc/podinfo/labels; echo'
}

# Step 10: Merge sources with a projected volume.
# A projected volume puts several sources into one directory: a ConfigMap key, a Secret key,
# a Downward API field and a service account token. The token is a short-lived JWT for the
# audience named in the manifest, rotated by kubelet before it expires; it is how a pod proves
# its identity to an outside system (for example IAM roles for service accounts on EKS).
projected_volume() {
  step "Step 10: Merge sources with a projected volume"
  in_pod lab-downward 'ls -lL /etc/projected'
  in_pod lab-downward 'cat /etc/projected/app.properties; echo "db-user: $(cat /etc/projected/db-user)"; echo "pod-name: $(cat /etc/projected/pod-name)"'
  in_pod lab-downward 'echo "token: $(head -c 40 /etc/projected/token)... ($(wc -c < /etc/projected/token) bytes)"'
}

# Step 11: See a missing ConfigMap block a pod.
# A pod that references a ConfigMap (or Secret) that doesn't exist is scheduled, but kubelet
# can't build its container, so it shows CreateContainerConfigError and an event names the
# missing object. kubelet keeps retrying, so creating the ConfigMap is enough to start it.
# Marking the reference optional: true would let the pod start without it instead.
missing_configmap() {
  step "Step 11: See a missing ConfigMap block a pod"
  kn delete configmap lab-later --ignore-not-found
  kn delete pod lab-missing --ignore-not-found
  show cat pod-missing.yaml
  kn apply -f pod-missing.yaml
  sleep 10
  kn get pod lab-missing
  kn get events --field-selector involvedObject.name=lab-missing --sort-by=.lastTimestamp
  kn create configmap lab-later --from-literal=KEY=value
  kn wait --for=condition=Ready pod/lab-missing --timeout=120s
  kn get pod lab-missing
}

# Step 12: Clean up (deletes the namespace).
# Deleting the namespace deletes the pods, ConfigMaps and Secrets in it. The cluster stays for
# the next labs. Safe to run when the namespace or the cluster does not exist.
cleanup() {
  step "Step 12: Clean up (deletes the namespace $NAMESPACE)"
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
  create_configmap
  create_secret
  use_in_pod
  update_live
  restart_pod
  immutable_configmap
  downward_api
  projected_volume
  missing_configmap

  echo
  echo "Done. Run './run.sh cleanup' to delete the namespace $NAMESPACE."
}

main "$@"
