#!/usr/bin/env bash
# App chart - the Kubernetes lab 15 notes app (frontend, API, Valkey) as one umbrella chart with
# three subcharts, installed twice from two values files.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    uninstall both releases, delete the namespace and .helm/ (Step 10)
#
# Needs the cluster from ../../kubernetes/cluster-setup and internet access (Docker Hub). Every
# command is printed before it runs; every helm command that talks to the cluster passes
# --kube-context and every kubectl command --context. Helm's config, cache and data go to
# .helm/ in this directory, so your own Helm setup is not touched.
set -euo pipefail

# ---- Configuration (keep in sync with README.md, namespace.yaml and lab-app/) ----
CLUSTER_NAME="lab-k8s"
CONTEXT="kind-$CLUSTER_NAME"
NAMESPACE="lab-helm-app"
LAB_LABEL="lab=helm-app-chart"
CHART="lab-app"
DEV="lab-app-dev"
STAGING="lab-app-staging"
ROUTE_API="gateway.networking.k8s.io/v1/HTTPRoute"

# Run from the lab directory so the chart is found whatever the caller's directory is.
cd "$(dirname "${BASH_SOURCE[0]}")"

# The lab's own Helm home. Exported, so every helm call below uses it; deleted by cleanup.
# HELM_NAMESPACE and HELM_KUBECONTEXT are cleared so a value set in your shell can't win.
HELM_HOME_DIR="$PWD/.helm"
export HELM_CONFIG_HOME="$HELM_HOME_DIR/config"
export HELM_CACHE_HOME="$HELM_HOME_DIR/cache"
export HELM_DATA_HOME="$HELM_HOME_DIR/data"
unset HELM_NAMESPACE HELM_KUBECONTEXT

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

# Run kubectl against the lab cluster only, and in the lab's namespace.
kc() { show kubectl --context "$CONTEXT" "$@"; }
kn() { kc -n "$NAMESPACE" "$@"; }

# Run helm against the lab cluster only, and in the lab's namespace.
hn() { show helm --kube-context "$CONTEXT" -n "$NAMESPACE" "$@"; }

# Render the chart offline for the dev values: render [helm template flags...].
render() { show helm template "$DEV" "$CHART" -f values-dev.yaml --namespace "$NAMESPACE" "$@"; }

# Call the API of a release from its frontend pod (nginx:alpine has busybox wget):
# call_api <release> <path> [wget flags...].
call_api() {
  local rel=$1 path=$2; shift 2
  kn exec "deploy/$rel-frontend" -- wget -q -T 5 -O - "$@" "http://$rel-api$path"
}

# List a release's pods with their tier, so a rollout shows which pods are new.
release_pods() { kn get pods -l "app.kubernetes.io/instance=$1" -L app.kubernetes.io/name --sort-by=.metadata.name; }

# Print a short fingerprint of a release's Valkey password (never the password itself).
password_fingerprint() {
  echo "\$ kubectl --context $CONTEXT -n $NAMESPACE get secret $1-valkey-auth -o jsonpath='{.data.password}' | sha256sum | cut -c1-16"
  kubectl --context "$CONTEXT" -n "$NAMESPACE" get secret "$1-valkey-auth" -o jsonpath='{.data.password}' | sha256sum | cut -c1-16
}

# Return success if the given command is on PATH.
have() { command -v "$1" >/dev/null 2>&1; }

# Return success if the kind cluster exists.
cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

# Return success if the release exists in the lab's namespace.
release_exists() { helm --kube-context "$CONTEXT" -n "$NAMESPACE" status "$1" >/dev/null 2>&1; }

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
# Stops if helm, kind or kubectl is missing, if the cluster from the Kubernetes cluster-setup
# lab does not exist, if kube-proxy or CoreDNS isn't ready, or if the namespace lab-helm-app is
# left over: Valkey's claims outlive the releases, and an old Secret would be reused by lookup
# (cleanup deletes the namespace). Then starts .helm/ afresh.
check_cluster() {
  step "Step 1: Check the tools and the cluster"
  have helm || { echo "helm not found, install it first" >&2; exit 1; }
  have kind || { echo "kind not found, install it first" >&2; exit 1; }
  have kubectl || { echo "kubectl not found, install it first" >&2; exit 1; }
  cluster_exists || { echo "cluster $CLUSTER_NAME not found, run ../../kubernetes/cluster-setup/run.sh first" >&2; exit 1; }
  show helm version
  kc get nodes
  check_system_pods
  if kubectl --context "$CONTEXT" get namespace "$NAMESPACE" >/dev/null 2>&1; then
    echo "Namespace $NAMESPACE already exists (left from an earlier run). Run './run.sh cleanup' first." >&2
    exit 1
  fi
  show rm -rf "$HELM_HOME_DIR"
  show mkdir -p "$HELM_CONFIG_HOME" "$HELM_CACHE_HOME" "$HELM_DATA_HOME"
}

# Step 2: Read the chart.
# lab-app is an umbrella chart; its three tiers are subcharts kept unpacked in charts/
# (frontend, api, valkey), listed in Chart.yaml without a repository, so there is nothing to
# fetch ('helm dependency list' says unpacked). Each subchart owns its objects and its code
# (files/app.py, files/index.html, copied from Kubernetes lab 15); the umbrella owns only the
# HTTPRoute and the test. values.yaml holds the defaults per tier; values-dev.yaml and
# values-staging.yaml override what differs per installation.
read_chart() {
  step "Step 2: Read the chart"
  echo "\$ find $CHART -type f | sort"
  find "$CHART" -type f | sort
  show cat "$CHART/Chart.yaml"
  show helm dependency list "$CHART"
  show cat "$CHART/values.yaml" values-dev.yaml values-staging.yaml
}

# Step 3: Render it offline.
# lint with each values file, then the objects of the dev install: every name starts with the
# release name, so two releases can share a namespace. The HTTPRoute renders only when the
# cluster serves the Gateway API: offline that is never true, unless --api-versions says so.
# The Valkey password comes out different on each render, because lookup finds nothing
# without a cluster; on a real install and upgrade it reuses the stored Secret.
render_offline() {
  step "Step 3: Render it offline"
  show helm lint --strict "$CHART" -f values-dev.yaml
  show helm lint --strict "$CHART" -f values-staging.yaml
  echo "\$ helm template $DEV $CHART -f values-dev.yaml | grep -E '^kind:|^  name:'"
  helm template "$DEV" "$CHART" -f values-dev.yaml --namespace "$NAMESPACE" | grep -E '^kind:|^  name:'
  render --show-only templates/httproute.yaml || echo "(no HTTPRoute: the Gateway API isn't known offline)"
  render --show-only templates/httproute.yaml --api-versions "$ROUTE_API"
  local i
  for i in 1 2; do
    echo "\$ helm template $DEV $CHART -f values-dev.yaml --show-only charts/valkey/templates/secret.yaml | grep password:"
    helm template "$DEV" "$CHART" -f values-dev.yaml --namespace "$NAMESPACE" --show-only charts/valkey/templates/secret.yaml | grep password:
  done
}

# Step 4: Install the dev release and use the app.
# One install creates all three tiers. Whether the HTTPRoute is part of it depends on this
# cluster (the Gateway API comes with Kubernetes labs 11 and 15). Either way the app is reached
# through its Services, here from the frontend pod: the API answers with dev's greeting and a
# visit counter kept in Valkey, and a note goes in and comes back out.
install_dev() {
  step "Step 4: Install the dev release and use the app"
  show cat namespace.yaml
  kc apply -f namespace.yaml
  hn install "$DEV" "$CHART" -f values-dev.yaml --wait --timeout 5m
  kn get pods,services,pvc
  if kubectl --context "$CONTEXT" api-resources --api-group=gateway.networking.k8s.io -o name | grep -q '^httproutes'; then
    echo "The cluster serves the Gateway API, so the release includes the HTTPRoute $DEV."
  else
    echo "The cluster doesn't serve the Gateway API, so the release has no HTTPRoute."
  fi
  echo "\$ helm --kube-context $CONTEXT -n $NAMESPACE get manifest $DEV | grep -c 'kind: HTTPRoute'"
  helm --kube-context "$CONTEXT" -n "$NAMESPACE" get manifest "$DEV" | grep -c 'kind: HTTPRoute' || true
  echo "\$ kubectl -n $NAMESPACE exec deploy/$DEV-frontend -- wget -qO- http://localhost/ | grep '<h1>'"
  kubectl --context "$CONTEXT" -n "$NAMESPACE" exec "deploy/$DEV-frontend" -- wget -qO- http://localhost/ | grep '<h1>'
  call_api "$DEV" /api/info
  call_api "$DEV" /api/notes --post-data "first note in dev"
  call_api "$DEV" /api/notes
}

# Step 5: Test the release with 'helm test'.
# The umbrella's test pod checks the app end to end through the Services: the page's heading,
# the API's greeting (which needs Valkey for the counter), and a note written and read back.
test_dev() {
  step "Step 5: Test the release with 'helm test'"
  hn test "$DEV" --logs
}

# Step 6: Install the same chart again as staging.
# The same chart with values-staging.yaml: two frontend and API pods, more memory, a bigger
# volume, another greeting. Every object carries the release name, so both live in one
# namespace. Each has its own Valkey, password and data: staging has none of dev's notes.
# 'helm get values' shows only what each release was given.
install_staging() {
  step "Step 6: Install the same chart again as staging"
  hn install "$STAGING" "$CHART" -f values-staging.yaml --wait --timeout 5m
  hn list
  kn get deployments,statefulsets -L app.kubernetes.io/instance
  call_api "$STAGING" /api/info
  call_api "$STAGING" /api/notes
  hn get values "$DEV"
  hn get values "$STAGING"
  hn test "$STAGING"
}

# Step 7: Upgrade: the password and the data stay.
# The Secret's template calls lookup: on upgrade it finds the Secret it created and reuses the
# value, so Valkey and the API keep agreeing and nothing restarts. The fingerprint (a hash of
# the stored value) is the same before and after, and dev's notes are still there.
upgrade_keeps_password() {
  step "Step 7: Upgrade: the password and the data stay"
  password_fingerprint "$DEV"
  hn upgrade "$DEV" "$CHART" -f values-dev.yaml --wait --timeout 5m
  password_fingerprint "$DEV"
  call_api "$DEV" /api/notes
}

# Step 8: A config change rolls only the pods that use it.
# Each Deployment carries a checksum of its own ConfigMaps. A new greeting changes only the
# API's ConfigMap, so only the API pods are replaced (new names); the frontend and Valkey pods
# keep theirs. A new title changes only the frontend's page, so then only the frontend rolls.
# Pods of the old ReplicaSet may still show as Terminating for a few seconds.
config_rolls_right_pods() {
  step "Step 8: A config change rolls only the pods that use it"
  release_pods "$DEV"
  hn upgrade "$DEV" "$CHART" -f values-dev.yaml --set api.greeting="hello again from dev" --wait --timeout 5m
  release_pods "$DEV"
  call_api "$DEV" /api/info
  hn upgrade "$DEV" "$CHART" --reuse-values --set frontend.title="Renamed dev notes" --wait --timeout 5m
  release_pods "$DEV"
  hn history "$DEV"
}

# Step 9: Uninstall both releases.
# Removes every object of both releases. The Valkey claims stay: claims made from a
# StatefulSet's volumeClaimTemplates aren't part of the release, and Kubernetes keeps them
# when the StatefulSet goes. The namespace and the claims go with cleanup.
uninstall_releases() {
  step "Step 9: Uninstall both releases"
  hn uninstall "$DEV" "$STAGING" --wait
  kn get all,pvc,secrets
}

# Step 10: Clean up (uninstalls both releases, deletes the namespace and .helm/).
# Uninstalls lab-app-dev and lab-app-staging by exact name if they are still there, deletes
# the namespace lab-helm-app by its lab label (with the Valkey claims and their volumes), and
# removes .helm/. Safe to run when none of it exists.
cleanup() {
  local rel
  step "Step 10: Clean up (uninstalls $DEV and $STAGING, deletes the namespace $NAMESPACE and .helm/)"
  if cluster_exists; then
    for rel in "$DEV" "$STAGING"; do
      if release_exists "$rel"; then
        hn uninstall "$rel" --wait
      else
        echo "Release $rel does not exist"
      fi
    done
    kc delete namespaces -l "$LAB_LABEL" --wait=true
  else
    echo "Cluster $CLUSTER_NAME does not exist, nothing to delete in it"
  fi
  show rm -rf "$HELM_HOME_DIR"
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
  read_chart
  render_offline
  install_dev
  test_dev
  install_staging
  upgrade_keeps_password
  config_rolls_right_pods
  uninstall_releases

  echo
  echo "Done. Run './run.sh cleanup' to delete the namespace $NAMESPACE (with the Valkey claims) and the lab's Helm home .helm/."
}

main "$@"
