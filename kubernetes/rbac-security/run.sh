#!/usr/bin/env bash
# RBAC and security - who may do what in the cluster (authentication, RBAC with ServiceAccounts,
# Roles and bindings, a certificate user), and what pods may do (securityContext, Pod Security
# Admission, a ValidatingAdmissionPolicy).
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    delete the namespaces and the cluster-wide objects the lab added (Step 12)
#
# Needs the cluster from ../cluster-setup. Every command is printed before it runs, and every
# kubectl command names the kind context explicitly, so it can never act on another cluster.
# Step 7's user gets a kubeconfig file of its own in a temporary directory, deleted at the end
# of the step; your kubeconfig is not changed.
set -euo pipefail

# ---- Configuration (keep in sync with README.md and the manifests) ----
CLUSTER_NAME="lab-k8s"
CONTEXT="kind-$CLUSTER_NAME"
NS="lab-rbac"                          # RBAC objects and their test pods
PSA_NS="lab-psa"                       # Pod Security Admission enforces "restricted" here
SA_USER="system:serviceaccount:$NS:lab-reader"
TOKEN_DIR="/var/run/secrets/kubernetes.io/serviceaccount"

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

# Return success if the given command is on PATH.
have() { command -v "$1" >/dev/null 2>&1; }

# Return success if the kind cluster exists.
cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

# Ask the API server whether the ServiceAccount lab-reader may do something, by impersonating
# it (which the admin may do): can <verb> <resource> [kubectl arguments...]. Prints yes or no.
can() {
  echo "\$ kubectl --context $CONTEXT auth can-i $* --as=$SA_USER"
  kubectl --context "$CONTEXT" auth can-i "$@" --as="$SA_USER" || true
}

# Call the API server from inside lab-api-client with its ServiceAccount token, as any
# in-cluster client does, and print the HTTP status and the error message if there is one:
# api_call <path>.
api_call() {
  echo "\$ kubectl --context $CONTEXT -n $NS exec lab-api-client -- curl --cacert $TOKEN_DIR/ca.crt -H \"Authorization: Bearer \$(cat $TOKEN_DIR/token)\" https://kubernetes.default.svc$1"
  kubectl --context "$CONTEXT" -n "$NS" exec lab-api-client -- sh -c "
    curl -s --cacert $TOKEN_DIR/ca.crt -H \"Authorization: Bearer \$(cat $TOKEN_DIR/token)\" \
      -o /tmp/body -w 'HTTP %{http_code}\n' https://kubernetes.default.svc$1
    grep -m1 '\"message\"' /tmp/body || true"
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
# Stops if kind, kubectl, openssl or base64 is missing (Step 7 makes a key and a certificate
# request), if the cluster from the cluster-setup lab does not exist, or if kube-proxy or
# CoreDNS isn't ready.
check_cluster() {
  step "Step 1: Check the tools and the cluster"
  local tool
  for tool in kind kubectl openssl base64; do
    have "$tool" || { echo "$tool not found, install it first" >&2; exit 1; }
  done
  cluster_exists || { echo "cluster $CLUSTER_NAME not found, run ../cluster-setup/run.sh first" >&2; exit 1; }
  kc get nodes
  check_system_pods
}

# Step 2: Create the namespaces.
# lab-rbac for the RBAC objects; lab-psa carries the Pod Security labels that make the API
# server refuse pods below the "restricted" standard (Step 10).
create_namespaces() {
  step "Step 2: Create the namespaces"
  show cat namespace.yaml
  kc apply -f namespace.yaml
  kc get namespaces -l lab=rbac-security --show-labels
}

# Step 3: See who you are and how a request is checked.
# Every request passes authentication (who: here a client certificate from kind's kubeconfig),
# authorization (may they: the API server runs Node and RBAC authorizers, see
# --authorization-mode) and admission (is the object acceptable: built-in plugins, Pod
# Security, policies and webhooks). The admin user is in a group bound to cluster-admin, so it
# may do everything.
who_am_i() {
  step "Step 3: See who you are and how a request is checked"
  kc auth whoami
  kc auth can-i '*' '*'
  echo "\$ kubectl --context $CONTEXT -n kube-system get pod kube-apiserver-$CLUSTER_NAME-control-plane -o jsonpath='{.spec.containers[0].command}' | tr ',' '\\n' | grep -E 'authorization-mode|admission-plugins'"
  kubectl --context "$CONTEXT" -n kube-system get pod "kube-apiserver-$CLUSTER_NAME-control-plane" \
    -o jsonpath='{.spec.containers[0].command}' | tr ',' '\n' | grep -E 'authorization-mode|admission-plugins' || true
  echo "Who is bound to cluster-admin:"
  echo "\$ kubectl --context $CONTEXT get clusterrolebindings -o custom-columns='NAME:.metadata.name,ROLE:.roleRef.name,SUBJECTS:.subjects[*].name' | grep -E '^NAME|cluster-admin'"
  kubectl --context "$CONTEXT" get clusterrolebindings \
    -o custom-columns='NAME:.metadata.name,ROLE:.roleRef.name,SUBJECTS:.subjects[*].name' | grep -E '^NAME|cluster-admin' || true
}

# Step 4: Give a pod a ServiceAccount, with no permissions yet.
# The pod's token is projected into it (a short-lived JWT, refreshed by the kubelet, bound to
# this pod). With it the pod calls the API server and is known as
# system:serviceaccount:lab-rbac:lab-reader. Authentication works, authorization doesn't: 403
# Forbidden, because no binding grants this ServiceAccount anything.
create_serviceaccount() {
  step "Step 4: Give a pod a ServiceAccount, with no permissions yet"
  show cat serviceaccount.yaml
  kn apply -f serviceaccount.yaml
  kn wait --for=condition=Ready pod/lab-api-client --timeout=120s
  kn get pod lab-api-client -o jsonpath='{.spec.serviceAccountName}: {range .spec.volumes[*]}{.name} {end}{"\n"}'
  kn exec lab-api-client -- ls "$TOKEN_DIR"
  api_call "/api/v1/namespaces/$NS/pods"
  can list pods -n "$NS"
}

# Step 5: Allow reading pods with a Role and a RoleBinding.
# The Role lists what may be done (get, list, watch pods and their logs), the RoleBinding who
# may do it (the ServiceAccount), both in lab-rbac. Now listing pods works, while deleting
# pods, reading Secrets and listing pods in another namespace are still denied.
create_role() {
  step "Step 5: Allow reading pods with a Role and a RoleBinding"
  show cat role.yaml
  kn apply -f role.yaml
  api_call "/api/v1/namespaces/$NS/pods"
  can list pods -n "$NS"
  can get pods/log -n "$NS"
  can delete pods -n "$NS"
  can list secrets -n "$NS"
  can list pods -n kube-system
  api_call "/api/v1/namespaces/$NS/secrets"
}

# Step 6: Allow reading nodes with a ClusterRole and a ClusterRoleBinding.
# Nodes belong to no namespace, so a Role can't name them; a ClusterRole bound cluster-wide
# can. The ServiceAccount may now list nodes, and still nothing else outside lab-rbac.
create_clusterrole() {
  step "Step 6: Allow reading nodes with a ClusterRole and a ClusterRoleBinding"
  can list nodes
  show cat clusterrole.yaml
  kc apply -f clusterrole.yaml
  can list nodes
  api_call "/api/v1/nodes"
}

# Step 7: Add a user with a client certificate, and give their group a built-in role.
# openssl makes a key and a certificate request for CN=lab-alice, O=lab-devs; the cluster's CA
# signs it through a CertificateSigningRequest that the admin approves. A kubeconfig with that
# certificate, in a temporary directory, makes kubectl act as lab-alice: authenticated, but
# Forbidden until a RoleBinding gives the group lab-devs the built-in ClusterRole view in
# lab-rbac. view reads pods but not Secrets. The temporary directory is deleted afterwards.
create_user() {
  step "Step 7: Add a user with a client certificate, and give their group a built-in role"
  local tmp cfg request i cert=""
  tmp=$(mktemp -d)
  cfg="$tmp/lab-alice.kubeconfig"
  show openssl genrsa -out "$tmp/lab-alice.key" 2048
  show openssl req -new -key "$tmp/lab-alice.key" -subj "/CN=lab-alice/O=lab-devs" -out "$tmp/lab-alice.csr"
  request=$(base64 -w0 <"$tmp/lab-alice.csr")
  kc delete csr lab-alice --ignore-not-found
  echo "\$ sed \"s/REQUEST_BASE64/<the request, base64>/\" csr.yaml | kubectl --context $CONTEXT apply -f -"
  sed "s|REQUEST_BASE64|$request|" csr.yaml | kubectl --context "$CONTEXT" apply -f -
  kc get csr lab-alice
  kc certificate approve lab-alice
  for i in $(seq 1 30); do
    cert=$(kubectl --context "$CONTEXT" get csr lab-alice -o jsonpath='{.status.certificate}')
    [[ -n "$cert" ]] && break
    sleep 1
  done
  base64 -d <<<"$cert" >"$tmp/lab-alice.crt"
  kc get csr lab-alice
  show openssl x509 -in "$tmp/lab-alice.crt" -noout -subject -issuer -enddate

  echo "Build a kubeconfig for lab-alice in $tmp (the cluster's address and CA from your kubeconfig):"
  kubectl config view --raw --minify --context "$CONTEXT" \
    -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d >"$tmp/ca.crt"
  show kubectl config --kubeconfig "$cfg" set-cluster "$CLUSTER_NAME" --embed-certs \
    --certificate-authority "$tmp/ca.crt" \
    --server "$(kubectl config view --minify --context "$CONTEXT" -o jsonpath='{.clusters[0].cluster.server}')"
  show kubectl config --kubeconfig "$cfg" set-credentials lab-alice --embed-certs \
    --client-certificate "$tmp/lab-alice.crt" --client-key "$tmp/lab-alice.key"
  show kubectl config --kubeconfig "$cfg" set-context lab-alice --cluster "$CLUSTER_NAME" --user lab-alice --namespace "$NS"
  show kubectl config --kubeconfig "$cfg" use-context lab-alice

  show kubectl --kubeconfig "$cfg" auth whoami
  show kubectl --kubeconfig "$cfg" get pods || true
  show cat rolebinding-devs.yaml
  kn apply -f rolebinding-devs.yaml
  show kubectl --kubeconfig "$cfg" get pods
  show kubectl --kubeconfig "$cfg" get secrets || true
  show kubectl --kubeconfig "$cfg" auth can-i create deployments || true
  show rm -rf "$tmp"
}

# Step 8: Audit who may do what.
# 'auth can-i --list' prints everything one subject may do in a namespace, the bindings show
# who holds which role, and 'auth can-i' with --as tests a single request. lab-reader may not
# create RoleBindings: RBAC also refuses to let anyone grant permissions they don't hold
# themselves (unless they have the escalate or bind verbs), so access can't be widened from
# inside.
audit_access() {
  step "Step 8: Audit who may do what"
  echo "\$ kubectl --context $CONTEXT -n $NS auth can-i --list --as=$SA_USER"
  kubectl --context "$CONTEXT" -n "$NS" auth can-i --list --as="$SA_USER"
  kn get rolebindings -o wide
  kc get clusterrolebindings -l lab=rbac-security -o wide
  can create rolebindings -n "$NS"
  echo "\$ kubectl --context $CONTEXT -n $NS auth can-i list pods --as=lab-alice --as-group=lab-devs"
  kubectl --context "$CONTEXT" -n "$NS" auth can-i list pods --as=lab-alice --as-group=lab-devs || true
}

# Step 9: Compare a default pod with a hardened one (securityContext).
# lab-default runs as root with the default capabilities and can write anywhere in its image.
# lab-hardened runs as uid 10001 with no capabilities (CapEff all zeros), no privilege
# escalation and a read-only root file system: writing to / fails, writing to the emptyDir
# at /tmp works.
compare_pods() {
  step "Step 9: Compare a default pod with a hardened one (securityContext)"
  show cat pod-default.yaml
  show cat pod-hardened.yaml
  kn apply -f pod-default.yaml -f pod-hardened.yaml
  kn wait --for=condition=Ready pod/lab-default pod/lab-hardened --timeout=120s
  local pod
  for pod in lab-default lab-hardened; do
    echo "--- $pod"
    kn exec "$pod" -- id
    kn exec "$pod" -- grep -E '^(CapEff|NoNewPrivs|Seccomp):' /proc/1/status
    kn exec "$pod" -- touch /written-by-the-pod || true
    kn exec "$pod" -- touch /tmp/written-by-the-pod
  done
}

# Step 10: Let Pod Security Admission refuse unsafe pods.
# In lab-psa, which enforces the "restricted" standard, the default pod is rejected at
# admission with every rule it breaks, so it never reaches the scheduler; the hardened pod is
# accepted. A server-side dry run of the same label on lab-rbac shows which existing pods would
# violate it, without changing anything: the safe way to roll out a stricter level.
pod_security() {
  step "Step 10: Let Pod Security Admission refuse unsafe pods"
  kc -n "$PSA_NS" apply -f pod-default.yaml || true
  kc -n "$PSA_NS" apply -f pod-hardened.yaml
  kc -n "$PSA_NS" get pods
  kc label --dry-run=server --overwrite namespace "$NS" pod-security.kubernetes.io/enforce=restricted
}

# Step 11: Add a rule of your own with a ValidatingAdmissionPolicy.
# The policy's CEL expressions require an owner label and at most 5 replicas on Deployments in
# namespaces labeled lab=rbac-security. Of the three test Deployments only lab-ok is admitted;
# the others are denied with the policy's messages. The API server evaluates it in-process: no
# webhook server to run or keep available.
admission_policy() {
  step "Step 11: Add a rule of your own with a ValidatingAdmissionPolicy"
  show cat admission-policy.yaml
  kc apply -f admission-policy.yaml
  sleep 3
  show cat deployments-test.yaml
  kn apply -f deployments-test.yaml || true
  kn get deployments
}

# Step 12: Clean up (deletes everything the lab added).
# The namespaces (with the ServiceAccount, Roles, RoleBindings and pods), then the cluster-wide
# objects by the label lab=rbac-security: the ClusterRole and ClusterRoleBinding, the admission
# policy and its binding, and the CSR. Safe to run when nothing exists.
cleanup() {
  step "Step 12: Clean up (namespaces, ClusterRole and binding, admission policy, CSR)"
  if ! cluster_exists; then
    echo "Cluster $CLUSTER_NAME does not exist"
    return
  fi
  kc delete validatingadmissionpolicybinding,validatingadmissionpolicy -l lab=rbac-security --ignore-not-found
  kc delete namespace -l lab=rbac-security --ignore-not-found --wait=true
  kc delete clusterrolebinding,clusterrole -l lab=rbac-security --ignore-not-found
  kc delete csr -l lab=rbac-security --ignore-not-found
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
  who_am_i
  create_serviceaccount
  create_role
  create_clusterrole
  create_user
  audit_access
  compare_pods
  pod_security
  admission_policy

  echo
  echo "Done. Run './run.sh cleanup' to remove everything the lab added."
}

main "$@"
