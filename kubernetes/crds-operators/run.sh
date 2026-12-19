#!/usr/bin/env bash
# CRDs and operators - extend the Kubernetes API with a new resource type, Website, and run a
# small operator that turns each Website into a ConfigMap, a Deployment and a Service, keeps
# them as the Website says, reports back in its status, and cleans up through a finalizer.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh --go       use the Go operator (go/, controller-runtime) instead of the Python one;
#                       Step 6 builds its image and loads it into the kind nodes
#   ./run.sh cleanup    delete the Websites, the namespace, the CRD and the Go image (Step 13)
#
# Needs the cluster from ../cluster-setup. Every command is printed before it runs, and every
# kubectl command names the kind context explicitly, so it can never act on another cluster.
# The CRD websites.lab.example.com is cluster-wide; everything else is in lab-operators.
set -euo pipefail

# ---- Configuration (keep in sync with README.md and the manifests) ----
CLUSTER_NAME="lab-k8s"
CONTEXT="kind-$CLUSTER_NAME"
NS="lab-operators"
CRD="websites.lab.example.com"
OPERATOR="lab-website-operator"
OPERATOR_SA="system:serviceaccount:$NS:$OPERATOR"
GO_IMAGE="lab-website-operator:go"     # built from go/ and loaded into the kind nodes

# Run from the lab directory so the manifests are found whatever the caller's directory is.
cd "$(dirname "${BASH_SOURCE[0]}")"

# Set to true by -y/--yes to skip the pause before each step.
AUTO_YES=false

# Which operator Step 6 installs: python (website_operator.py) or go (go/), set by --go.
IMPL=python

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

# Return success if the given command is on PATH.
have() { command -v "$1" >/dev/null 2>&1; }

# Return success if the kind cluster exists.
cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

# Return success if the CRD exists.
crd_exists() { kubectl --context "$CONTEXT" get crd "$CRD" >/dev/null 2>&1; }

# Wait up to $1 seconds for the command in the remaining arguments to succeed, quietly.
wait_until() {
  local seconds="$1"; shift
  local i
  for ((i = 0; i < seconds; i += 2)); do
    "$@" >/dev/null 2>&1 && return 0
    sleep 2
  done
  echo "Still not there after $seconds s" >&2
  return 1
}

# Print the operator's latest log lines.
operator_log() { kn logs "deployment/$OPERATOR" --tail="${1:-8}"; }

# Print the objects the operator made for Website $1.
owned() { kn get configmaps,deployments,services -l "lab.example.com/website=$1"; }

# Fetch the page of Website $1 from the client pod.
fetch_page() { kn exec lab-client -- wget -qO- -T 5 "http://$1"; }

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
# Stops if kind or kubectl (and docker, with --go) is missing, if the cluster from the
# cluster-setup lab does not exist, if kube-proxy or CoreDNS isn't ready, or if the CRD is
# left from an earlier run.
check_cluster() {
  step "Step 1: Check the tools and the cluster"
  local tool tools=(kind kubectl)
  [[ "$IMPL" == go ]] && tools+=(docker)
  for tool in "${tools[@]}"; do
    have "$tool" || { echo "$tool not found, install it first" >&2; exit 1; }
  done
  cluster_exists || { echo "cluster $CLUSTER_NAME not found, run ../cluster-setup/run.sh first" >&2; exit 1; }
  kc get nodes
  check_system_pods
  if crd_exists; then
    echo "The CRD $CRD is left from an earlier run; run './run.sh cleanup' first" >&2
    exit 1
  fi
}

# Step 2: Look at the API's resource types.
# Every kind of object is a resource served by the API server under a group and version: the
# core group (/api/v1: pods, services), and named groups under /apis (apps/v1, rbac...). The
# built-in ones are compiled into the API server; CustomResourceDefinitions add more at run
# time, and so do the add-ons of earlier labs (Traefik, Gateway API, VPA) if they're installed.
look_at_api() {
  step "Step 2: Look at the API's resource types"
  kc api-resources --api-group=apps
  kc api-versions
  kc get crds
}

# Step 3: Create a CustomResourceDefinition.
# Applying crd.yaml registers the resource type Website: once the CRD's Established condition
# is True, the API server serves /apis/lab.example.com/v1alpha1/.../websites, stores Websites
# in etcd, validates them against the schema and, a few seconds later, once the schema is in the
# API's OpenAPI document, documents them for kubectl explain (the step waits for that). No code
# was installed: a CRD is only a schema and a few names.
create_crd() {
  step "Step 3: Create a CustomResourceDefinition"
  show cat crd.yaml
  kc apply -f crd.yaml
  kc wait --for=condition=Established "crd/$CRD" --timeout=60s
  kc api-resources --api-group=lab.example.com
  # The schema reaches the API's OpenAPI document a few seconds after Established.
  wait_until 30 kubectl --context "$CONTEXT" explain website.spec
  kc explain website.spec
}

# Step 4: Create a Website, with no controller yet.
# The Website is accepted and stored, with the defaults from the schema filled in (lab-blog sets
# every field; Step 11's lab-shop sets only the title), and kubectl shows it like any object,
# with the CRD's printer columns. But nothing happens: no pods, no status. Without a
# controller, a custom resource is only data.
create_website() {
  step "Step 4: Create a Website, with no controller yet"
  kc apply -f namespace.yaml
  kn wait --for=condition=Ready pod/lab-client --timeout=120s
  show cat website-blog.yaml
  kn apply -f website-blog.yaml
  kn get websites
  kn get ws lab-blog -o yaml
  kn get pods
  kc get --raw "/apis/lab.example.com/v1alpha1/namespaces/$NS/websites/lab-blog"
  echo
}

# Step 5: Watch the API server refuse bad Websites.
# Each file in invalid/ breaks one rule: a missing required field, a number out of range, a
# value outside the enum, HTML refused by a CEL rule, and a misspelled field that isn't in the
# schema. The server-side dry run checks them without storing anything. Then a change to the
# title of lab-blog is refused by the transition rule self == oldSelf. All of this happens in
# the API server, before any controller sees the object.
validation() {
  step "Step 5: Watch the API server refuse bad Websites"
  local file
  for file in invalid/*.yaml; do
    echo "--- $file: $(sed -n '1s/^# //p' "$file")"
    kc create --dry-run=server -f "$file" || true
  done
  kn patch website lab-blog --type=merge -p '{"spec":{"title":"A new title"}}' || true
}

# Step 6: Install the operator.
# Python (the default): website_operator.py becomes the ConfigMap lab-website-operator-code
# (rendered with --dry-run and applied, so a re-run updates it), mounted into a stock python
# image. Go (--go): docker build compiles go/ (running its tests) into a distroless image, and
# kind load copies it into every node, since the cluster has no registry to pull it from.
# Either way the Deployment is lab-website-operator, and its ServiceAccount may only touch
# Websites, their status, and the ConfigMaps, Deployments, Services, Events (and Leases, for
# the Go version's leader election) of this namespace. It starts by listing the Websites, so
# it picks up lab-blog, created before it existed.
install_operator() {
  step "Step 6: Install the operator ($IMPL)"
  show cat rbac.yaml
  kn apply -f rbac.yaml
  if [[ "$IMPL" == go ]]; then
    show docker build -t "$GO_IMAGE" go/
    show kind load docker-image "$GO_IMAGE" --name "$CLUSTER_NAME"
    kn apply -f operator-go.yaml
  else
    echo "\$ kubectl --context $CONTEXT -n $NS create configmap $OPERATOR-code --from-file=website_operator.py --dry-run=client -o yaml | kubectl --context $CONTEXT apply -f -"
    kubectl --context "$CONTEXT" -n "$NS" create configmap "$OPERATOR-code" --from-file=website_operator.py --dry-run=client -o yaml \
      | kubectl --context "$CONTEXT" apply -f -
    kn apply -f operator.yaml
  fi
  kn rollout status "deployment/$OPERATOR" --timeout=180s
}

# Step 7: Watch it reconcile.
# The operator added its finalizer to lab-blog, then created lab-blog-page (the HTML), the
# Deployment lab-blog with 2 nginx pods and the Service lab-blog, each with an ownerReference
# to the Website, and wrote the status: replicas, readiness, URL and a Ready condition, which
# the printer columns now show. The page is served at the URL in the status.
watch_reconcile() {
  step "Step 7: Watch it reconcile"
  wait_until 90 kubectl --context "$CONTEXT" -n "$NS" get deployment lab-blog
  kn rollout status deployment/lab-blog --timeout=120s
  wait_until 60 sh -c "[ \"\$(kubectl --context $CONTEXT -n $NS get website lab-blog -o jsonpath='{.status.readyReplicas}')\" = 2 ]" || true
  operator_log
  kn get websites -o wide
  owned lab-blog
  kn get deployment lab-blog -o jsonpath='{.metadata.ownerReferences}{"\n"}'
  kn get website lab-blog -o jsonpath='{.metadata.finalizers}{"\n"}{.status}{"\n"}'
  fetch_page lab-blog
}

# Step 8: Change the desired state.
# A new message and color change the page, so the operator updates the ConfigMap and the
# pods' checksum annotation, and the Deployment rolls. Then 'kubectl scale' works on a Website
# too, through the scale subresource: it changes spec.replicas, and the operator follows. The
# operator's Events show up in describe; status.observedGeneration says which spec it has seen.
change_spec() {
  step "Step 8: Change the desired state"
  kn patch website lab-blog --type=merge -p '{"spec":{"message":"Changed through the custom resource.","color":"orange"}}'
  sleep 5
  kn rollout status deployment/lab-blog --timeout=120s
  fetch_page lab-blog
  kn scale website lab-blog --replicas=3
  wait_until 90 sh -c "[ \"\$(kubectl --context $CONTEXT -n $NS get website lab-blog -o jsonpath='{.status.readyReplicas}')\" = 3 ]" || true
  kn get website lab-blog
  kn get website lab-blog -o jsonpath='generation {.metadata.generation}, observedGeneration {.status.observedGeneration}{"\n"}'
  kn describe website lab-blog
  operator_log
}

# Step 9: Watch the operator undo drift.
# Deleting the Deployment, or scaling it by hand, is a change the operator watches (it watches
# the Deployments it manages, not only Websites). It reconciles lab-blog again and puts the
# Deployment back as the Website says: recreated, and back to 3 replicas. To change it, change
# the Website.
fix_drift() {
  step "Step 9: Watch the operator undo drift"
  kn delete deployment lab-blog
  wait_until 60 kubectl --context "$CONTEXT" -n "$NS" get deployment lab-blog || true
  kn get deployment lab-blog
  kn rollout status deployment/lab-blog --timeout=120s
  kn scale deployment lab-blog --replicas=1
  wait_until 60 sh -c "[ \"\$(kubectl --context $CONTEXT -n $NS get deployment lab-blog -o jsonpath='{.spec.replicas}')\" = 3 ]" || true
  kn get deployment lab-blog
  operator_log 6
}

# Step 10: Delete the Website: the finalizer, then garbage collection.
# The delete sets a deletionTimestamp but the finalizer keeps the Website until the operator
# has done its cleanup and removed the finalizer. Then the Website goes, and the garbage
# collector deletes everything whose ownerReference pointed at it: the ConfigMap, the
# Deployment (and with it its ReplicaSet and pods) and the Service.
delete_website() {
  step "Step 10: Delete the Website: the finalizer, then garbage collection"
  kn delete website lab-blog --timeout=60s
  operator_log 4
  wait_until 60 sh -c "[ -z \"\$(kubectl --context $CONTEXT -n $NS get deployments,services,configmaps -l lab.example.com/website=lab-blog -o name)\" ]" || true
  owned lab-blog
}

# Step 11: Stop the operator.
# With the operator scaled to 0, the API still accepts changes to lab-shop (a Website with only
# a title, so the defaults apply), but nothing acts on them: observedGeneration falls behind
# generation, and a delete hangs on the finalizer (lab 22's case 5 in miniature). When the
# operator starts again, it lists the current state and catches up: it doesn't need the events
# it missed, because reconcile compares states (level-triggered, not edge-triggered).
operator_down() {
  step "Step 11: Stop the operator"
  show cat website-shop.yaml
  kn apply -f website-shop.yaml
  wait_until 90 kubectl --context "$CONTEXT" -n "$NS" rollout status deployment/lab-shop --timeout=5s || true
  kn get website lab-shop
  kn scale "deployment/$OPERATOR" --replicas=0
  kn wait --for=delete pod -l "app=$OPERATOR" --timeout=60s || true
  kn scale website lab-shop --replicas=2
  kn get website lab-shop -o jsonpath='generation {.metadata.generation}, observedGeneration {.status.observedGeneration}{"\n"}'
  kn delete website lab-shop --wait=false
  sleep 3
  kn get website lab-shop -o jsonpath='deletionTimestamp {.metadata.deletionTimestamp}, finalizers {.metadata.finalizers}{"\n"}'
  kn scale "deployment/$OPERATOR" --replicas=1
  kn rollout status "deployment/$OPERATOR" --timeout=120s
  kn wait --for=delete website/lab-shop --timeout=90s || true
  operator_log 4
  kn get websites
}

# Step 12: Check what the operator may do.
# Operators often get cluster-admin from their install charts; this one has a Role in its own
# namespace only. 'auth can-i --list' as its ServiceAccount shows exactly that, and it can't
# list Deployments in any other namespace, or Secrets anywhere. Review the RBAC of every
# operator you install: it acts with that power on every object it watches.
operator_access() {
  step "Step 12: Check what the operator may do"
  kc auth can-i --list -n "$NS" --as="$OPERATOR_SA"
  kc auth can-i list deployments -n default --as="$OPERATOR_SA" || true
  kc auth can-i get secrets -n "$NS" --as="$OPERATOR_SA" || true
}

# Step 13: Clean up (deletes everything the lab added).
# Removes the finalizer from any Website left (the operator may already be gone), deletes the
# Websites, the namespace (operator, RBAC, client, owned objects) and the CRD. A CRD's deletion
# deletes all its objects; a finalizer no one removes would hold it. Safe to run when nothing
# exists. Also removes the Go operator's image from the host and the nodes, if it's there.
cleanup() {
  step "Step 13: Clean up (Websites, namespace $NS, CRD $CRD, image $GO_IMAGE)"
  local website node
  if cluster_exists; then
    if crd_exists; then
      for website in $(kubectl --context "$CONTEXT" -n "$NS" get websites -o name 2>/dev/null); do
        kn patch "$website" --type=merge -p '{"metadata":{"finalizers":null}}' || true
      done
      kn delete websites --all --ignore-not-found --wait=true || true
    fi
    kc delete namespace "$NS" --ignore-not-found --wait=true
    kc delete crd "$CRD" --ignore-not-found --wait=true
    for node in $(kind get nodes --name "$CLUSTER_NAME"); do
      if docker exec "$node" crictl inspecti "docker.io/library/$GO_IMAGE" >/dev/null 2>&1; then
        show docker exec "$node" crictl rmi "docker.io/library/$GO_IMAGE"
      fi
    done
  else
    echo "Cluster $CLUSTER_NAME does not exist"
  fi
  if have docker && docker image inspect "$GO_IMAGE" >/dev/null 2>&1; then
    show docker image rm "$GO_IMAGE"
  fi
}

# Parse flags, then either run cleanup or execute steps 1-12 in order.
main() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      -y|--yes) AUTO_YES=true ;;
      --go) IMPL=go ;;
      cleanup) ;;
      *) echo "Unknown argument: $arg" >&2; exit 1 ;;
    esac
  done

  if [[ " $* " == *" cleanup "* ]]; then
    cleanup
    exit 0
  fi

  check_cluster
  look_at_api
  create_crd
  create_website
  validation
  install_operator
  watch_reconcile
  change_spec
  fix_drift
  delete_website
  operator_down
  operator_access

  echo
  echo "Done. Run './run.sh cleanup' to remove everything the lab added."
}

main "$@"
