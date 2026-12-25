#!/usr/bin/env bash
# Chart security - what a release stores and who can read it, keeping secrets out of values,
# secure defaults enforced by a schema, a policy and Pod Security, and proving a chart is the
# one that was published: provenance files (PGP) and cosign signatures on an OCI chart.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    uninstall the releases, delete the namespace, the registry and .helm/ (Step 9)
#
# Needs the cluster from ../../kubernetes/cluster-setup, Docker (a registry, conftest and
# cosign run as containers), gpg, jq, curl and internet access. Every command is printed before
# it runs; every helm command that talks to the cluster passes --kube-context and every kubectl
# command --context. Helm's config, cache and data go to .helm/ in this directory and gpg uses
# .helm/gnupg/, so your own Helm setup and keyrings are not touched.
set -euo pipefail

# ---- Configuration (keep in sync with README.md, namespace.yaml and secret-reader.yaml) ----
CLUSTER_NAME="lab-k8s"
CONTEXT="kind-$CLUSTER_NAME"
NAMESPACE="lab-helm-security"
LAB_LABEL="lab=helm-chart-security"
RELEASES=(lab-leaky lab-tidy lab-verified lab-from-oci)
EXISTING_SECRET="lab-db-credentials"         # made with kubectl, outside Helm (Step 3)
REGISTRY_NAME="lab-helm-sec-registry"
REGISTRY_PORT=18501
REGISTRY="127.0.0.1:$REGISTRY_PORT"
REGISTRY_IMAGE="registry:3"
CONFTEST_IMAGE="openpolicyagent/conftest:v0.71.1"
COSIGN_IMAGE="ghcr.io/sigstore/cosign/cosign:v3.1.7"
PODINFO_CHART="oci://ghcr.io/stefanprodan/charts/podinfo"
PODINFO_VERSION="7.0.0"
SIGNER="Lab Chart Signer <lab-chart-signer@example.com>"   # the throwaway PGP key (Step 6)
CHART_TGZ="lab-secure-0.1.0.tgz"

# Run from the lab directory so the chart and policy are found whatever the caller's directory is.
cd "$(dirname "${BASH_SOURCE[0]}")"

# The lab's own Helm home. Exported, so every helm call below uses it; deleted by cleanup.
# HELM_NAMESPACE and HELM_KUBECONTEXT are cleared so a value set in your shell can't win.
# GNUPGHOME points gpg at a keyring of the lab's own; helm is always given --keyring.
HELM_HOME_DIR="$PWD/.helm"
export HELM_CONFIG_HOME="$HELM_HOME_DIR/config"
export HELM_CACHE_HOME="$HELM_HOME_DIR/cache"
export HELM_DATA_HOME="$HELM_HOME_DIR/data"
export GNUPGHOME="$HELM_HOME_DIR/gnupg"
unset HELM_NAMESPACE HELM_KUBECONTEXT
KEYS="$HELM_HOME_DIR/keys"       # PGP keyrings exported for helm (Step 6)
DIST="$HELM_HOME_DIR/dist"       # the signed package and its .prov (Step 6)
WORK="$HELM_HOME_DIR/work"       # decoded release records, tampered copies (Steps 2, 6, 7)
COSIGN="$HELM_HOME_DIR/cosign"   # the cosign key pair and signing config (Step 7)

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

# Run conftest on manifests read from stdin, with the lab's policy/ directory.
conftest_check() {
  docker run --rm -i --user "$(id -u):$(id -g)" -v "$PWD/policy:/policy:ro" \
    "$CONFTEST_IMAGE" test --policy /policy -
}

# Run cosign in a container: the host network (the registry listens on 127.0.0.1) and the key
# directory as its working directory. The key pair has an empty password.
cosign_run() {
  echo "\$ cosign $*   (docker run $COSIGN_IMAGE)"
  docker run --rm --network host --user "$(id -u):$(id -g)" -e HOME=/tmp -e COSIGN_PASSWORD= \
    -v "$COSIGN:/keys" -w /keys "$COSIGN_IMAGE" "$@"
}

# Decode release record revision $2 of release $1 (as the user $3, if given) to stdout.
release_record() {
  local as=()
  [[ -n "${3:-}" ]] && as=(--as "$3")
  kubectl --context "$CONTEXT" -n "$NAMESPACE" "${as[@]}" get secret "sh.helm.release.v1.$1.v$2" \
    -o jsonpath='{.data.release}' | base64 -d | base64 -d | gzip -d
}

# Return success if the given command is on PATH.
have() { command -v "$1" >/dev/null 2>&1; }

# Return success if the kind cluster exists.
cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

# Return success if the release exists in the lab's namespace.
release_exists() { helm --kube-context "$CONTEXT" -n "$NAMESPACE" status "$1" >/dev/null 2>&1; }

# Return success if a container with the given name exists (running or not).
container_exists() { [[ -n "$(docker ps -aq --filter "name=^$1\$")" ]]; }

# Stop if kube-proxy or CoreDNS isn't fully ready (the cluster's networking is broken; see
# Troubleshooting in README.md).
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
# Stops if helm, kind, kubectl, docker, gpg, jq or curl is missing, if the cluster from the
# Kubernetes cluster-setup lab does not exist, if kube-proxy or CoreDNS isn't ready, or if
# something from an earlier run is left: the namespace lab-helm-security, the registry
# container or a listener on port 18501. Then starts .helm/ afresh with an empty gpg home and
# pulls the three container images.
check_cluster() {
  local tool
  step "Step 1: Check the tools and the cluster"
  for tool in helm kind kubectl docker gpg jq curl; do
    have "$tool" || { echo "$tool not found, install it first" >&2; exit 1; }
  done
  cluster_exists || { echo "cluster $CLUSTER_NAME not found, run ../../kubernetes/cluster-setup/run.sh first" >&2; exit 1; }
  show helm version
  kc get nodes
  check_system_pods
  if kubectl --context "$CONTEXT" get namespace "$NAMESPACE" >/dev/null 2>&1; then
    echo "Namespace $NAMESPACE already exists (left from an earlier run). Run './run.sh cleanup' first." >&2
    exit 1
  fi
  if container_exists "$REGISTRY_NAME"; then
    echo "Container $REGISTRY_NAME already exists (left from an earlier run). Run './run.sh cleanup' first." >&2
    exit 1
  fi
  if ss -Hltn "sport = :$REGISTRY_PORT" | grep -q .; then
    echo "Port $REGISTRY_PORT is in use; free it or change REGISTRY_PORT in run.sh." >&2
    exit 1
  fi
  [[ -d "$GNUPGHOME" ]] && gpgconf --kill gpg-agent 2>/dev/null || true
  show rm -rf "$HELM_HOME_DIR"
  show mkdir -p "$HELM_CONFIG_HOME" "$HELM_CACHE_HOME" "$HELM_DATA_HOME" "$KEYS" "$DIST" "$WORK" "$COSIGN"
  show mkdir -m 700 "$GNUPGHOME"
  show docker pull -q "$REGISTRY_IMAGE"
  show docker pull -q "$CONFTEST_IMAGE"
  show docker pull -q "$COSIGN_IMAGE"
}

# Step 2: What a release stores, and who can read it.
# lab-leaky gets its password with --set. Helm keeps every revision as a Secret
# (sh.helm.release.v1.<release>.v<n>) holding the values given and the rendered manifest, so
# the password is in plain text in the record twice, besides the Secret the chart made. 'helm
# get values' shows it to anyone who can run helm on the namespace. The user lab-dev, given the
# common "read Secrets for debugging" Role, decodes the record without helm at all.
release_leak() {
  step "Step 2: What a release stores, and who can read it"
  show cat namespace.yaml
  kc apply -f namespace.yaml
  hn install lab-leaky chart --set auth.password=hunter2-lab-only --wait --timeout 3m
  hn get values lab-leaky
  echo "\$ helm get manifest lab-leaky | grep -A2 '^data:'"
  helm --kube-context "$CONTEXT" -n "$NAMESPACE" get manifest lab-leaky | grep -A2 '^data:'
  kn get secrets
  kn auth can-i get secrets --as lab-dev || true
  show cat secret-reader.yaml
  kn apply -f secret-reader.yaml
  kn auth can-i get secrets --as lab-dev
  echo "\$ kubectl -n $NAMESPACE --as lab-dev get secret sh.helm.release.v1.lab-leaky.v1 -o jsonpath='{.data.release}' | base64 -d | base64 -d | gzip -d > $WORK/lab-leaky.json"
  release_record lab-leaky 1 lab-dev >"$WORK/lab-leaky.json"
  show jq '.config' "$WORK/lab-leaky.json"
  echo "\$ jq -r '.manifest' $WORK/lab-leaky.json | grep -A1 '^data:'"
  jq -r '.manifest' "$WORK/lab-leaky.json" | grep -A1 '^data:'
}

# Step 3: Keep the secret out of the release.
# The Secret is made outside Helm (here with kubectl and a random password; in real setups by
# External Secrets from a vault, or decrypted from SOPS files), and the chart only gets its
# name in auth.existingSecret. The release record of lab-tidy then holds the name and nothing
# else: the chart renders no Secret, and the pod reads the password from the existing one.
existing_secret() {
  step "Step 3: Keep the secret out of the release"
  echo "\$ kubectl -n $NAMESPACE create secret generic $EXISTING_SECRET --from-literal=password=<random>"
  kubectl --context "$CONTEXT" -n "$NAMESPACE" create secret generic "$EXISTING_SECRET" \
    --from-literal=password="$(head -c 18 /dev/urandom | base64)"
  hn install lab-tidy chart --set auth.existingSecret="$EXISTING_SECRET" --wait --timeout 3m
  hn get values lab-tidy
  echo "\$ helm get manifest lab-tidy | grep -E '^kind:|name: $EXISTING_SECRET'"
  helm --kube-context "$CONTEXT" -n "$NAMESPACE" get manifest lab-tidy | grep -E "^kind:|name: $EXISTING_SECRET"
  echo "\$ kubectl -n $NAMESPACE get secret sh.helm.release.v1.lab-tidy.v1 -o jsonpath='{.data.release}' | base64 -d | base64 -d | gzip -d | jq '.config'"
  release_record lab-tidy 1 | jq '.config'
}

# Step 4: Secure defaults, enforced twice.
# The chart's defaults run nginx as a non-root user with a read-only root file system, no
# privilege escalation, all capabilities dropped, a seccomp profile and a memory limit. Its
# values.schema.json refuses values that undo them, so a user can't switch them off by
# accident. The namespace enforces Pod Security 'restricted' as well: lab-leaky and lab-tidy
# run, while podinfo, whose defaults set none of this, gets a warning at a server-side dry run
# (its pods would be refused).
secure_defaults() {
  step "Step 4: Secure defaults, enforced twice"
  show sed -n '/^podSecurityContext:/,$p' chart/values.yaml
  hn template lab-bad chart --set auth.password=x --set podSecurityContext.runAsNonRoot=false \
    || echo "(refused by the schema, as expected)"
  hn template lab-bad chart --set auth.password=x --set containerSecurityContext.privileged=true \
    || echo "(refused by the schema, as expected)"
  hn template lab-bad chart --set auth.password=x --set image.tag=latest \
    || echo "(refused by the schema, as expected)"
  hn template lab-bad chart --set auth.password=x --set resources.limits=null \
    || echo "(refused by the schema, as expected)"
  kn get pods
  kc get namespace "$NAMESPACE" --show-labels
  hn install lab-podinfo "$PODINFO_CHART" --version "$PODINFO_VERSION" --dry-run=server >/dev/null \
    || echo "(the dry run failed)"
}

# Step 5: A policy for any chart's output.
# A schema protects one chart's values; a policy checks what any chart renders. conftest runs
# the rules in policy/security.rego (Rego, OPA's language) against each rendered object: the
# lab's chart passes, podinfo fails on root, privilege escalation, capabilities and memory
# limits, test pods included. The same check fits in CI before a chart or a values change
# reaches a cluster.
policy_check() {
  step "Step 5: A policy for any chart's output"
  show cat policy/security.rego
  echo "\$ helm template lab-tidy chart --set auth.existingSecret=$EXISTING_SECRET | conftest test --policy policy -"
  helm template lab-tidy chart --set auth.existingSecret="$EXISTING_SECRET" | conftest_check
  echo "\$ helm template lab-podinfo $PODINFO_CHART --version $PODINFO_VERSION | conftest test --policy policy -"
  helm template lab-podinfo "$PODINFO_CHART" --version "$PODINFO_VERSION" 2>/dev/null | conftest_check \
    || echo "(podinfo fails the policy, as expected)"
}

# Step 6: Sign the package, and install only what verifies.
# 'helm package --sign' writes the chart's .tgz and a .prov: Chart.yaml and the package's
# sha256, signed with a PGP key (a throwaway one here, valid one day, no passphrase, in the
# lab's gpg home; Helm reads only the old keyring format, so the keys are exported for it).
# 'helm verify' checks both; a copy with one value changed fails. 'install --verify' refuses
# anything that doesn't verify against --keyring, and installs lab-verified.
sign_package() {
  local tampered="$WORK/tampered"
  step "Step 6: Sign the package, and install only what verifies"
  show gpg --batch --quiet --passphrase '' --quick-generate-key "$SIGNER" rsa3072 sign 1d
  echo "\$ gpg --export-secret-keys > $KEYS/secring.gpg; gpg --export > $KEYS/pubring.gpg"
  gpg --export-secret-keys >"$KEYS/secring.gpg"
  gpg --export >"$KEYS/pubring.gpg"
  show helm package chart --sign --key "$SIGNER" --keyring "$KEYS/secring.gpg" -d "$DIST"
  show cat "$DIST/$CHART_TGZ.prov"
  echo
  show helm verify "$DIST/$CHART_TGZ" --keyring "$KEYS/pubring.gpg"
  show mkdir -p "$tampered/x"
  show tar -xzf "$DIST/$CHART_TGZ" -C "$tampered/x"
  show sed -i 's/memory: 64Mi/memory: 6400Mi/' "$tampered/x/lab-secure/values.yaml"
  show tar -czf "$tampered/$CHART_TGZ" -C "$tampered/x" lab-secure
  show cp "$DIST/$CHART_TGZ.prov" "$tampered/"
  show helm verify "$tampered/$CHART_TGZ" --keyring "$KEYS/pubring.gpg" \
    || echo "(refused, as expected: the sha256 in the .prov doesn't match)"
  hn install lab-verified "$tampered/$CHART_TGZ" --verify --keyring "$KEYS/pubring.gpg" \
    --set auth.existingSecret="$EXISTING_SECRET" || echo "(refused, as expected)"
  hn install lab-verified "$DIST/$CHART_TGZ" --verify --keyring "$KEYS/pubring.gpg" \
    --set auth.existingSecret="$EXISTING_SECRET" --wait --timeout 3m
}

# Step 7: An OCI chart signed with cosign.
# helm push uploads the package and its .prov (a layer of the same artifact) to a local
# registry, so 'helm pull --verify' works from OCI too. cosign signs the artifact's digest with
# a key pair made here; the signing config lists no transparency log or timestamp service, so
# nothing leaves the machine and verify is told to expect no log entry (--rekor-threshold=0)
# (public charts are usually signed keyless through Sigstore's
# services instead). Verifying by tag passes. A changed chart pushed under the same tag gets a
# new digest without a signature, so verifying the tag now fails, while the original digest
# still verifies; installing by that digest (lab-from-oci) is the safe reference. Helm itself
# doesn't check cosign signatures: run cosign verify before installing.
cosign_oci() {
  local out digest changed="$WORK/changed"
  step "Step 7: An OCI chart signed with cosign"
  show docker run -d --name "$REGISTRY_NAME" --label "$LAB_LABEL" -p "$REGISTRY:5000" "$REGISTRY_IMAGE"
  sleep 2
  echo "\$ helm push $DIST/$CHART_TGZ oci://$REGISTRY/charts --plain-http"
  out=$(helm push "$DIST/$CHART_TGZ" "oci://$REGISTRY/charts" --plain-http 2>&1)
  echo "$out"
  digest=$(echo "$out" | sed -n 's/^Digest: //p')
  echo "\$ curl -s http://$REGISTRY/v2/charts/lab-secure/manifests/0.1.0 | jq '.layers[].mediaType'"
  curl -s -H 'Accept: application/vnd.oci.image.manifest.v1+json' \
    "http://$REGISTRY/v2/charts/lab-secure/manifests/0.1.0" | jq '.layers[].mediaType'
  show helm pull "oci://$REGISTRY/charts/lab-secure" --version 0.1.0 --plain-http --verify \
    --keyring "$KEYS/pubring.gpg" -d "$WORK"
  cosign_run generate-key-pair
  cosign_run signing-config create --out offline-signing-config.json
  show cat "$COSIGN/offline-signing-config.json"
  echo
  cosign_run sign --key cosign.key --signing-config offline-signing-config.json --allow-http-registry \
    --yes "$REGISTRY/charts/lab-secure@$digest"
  cosign_run verify --key cosign.pub --rekor-threshold=0 --allow-http-registry \
    "$REGISTRY/charts/lab-secure:0.1.0"
  echo
  show cp -r chart "$changed"
  show sed -i 's/memory: 64Mi/memory: 6400Mi/' "$changed/values.yaml"
  show helm package "$changed" -d "$changed/dist"
  show helm push "$changed/dist/$CHART_TGZ" "oci://$REGISTRY/charts" --plain-http
  cosign_run verify --key cosign.pub --rekor-threshold=0 --allow-http-registry \
    "$REGISTRY/charts/lab-secure:0.1.0" || echo "(refused, as expected: the tag now points to an unsigned chart)"
  cosign_run verify --key cosign.pub --rekor-threshold=0 --allow-http-registry \
    "$REGISTRY/charts/lab-secure@$digest"
  echo
  hn install lab-from-oci "oci://$REGISTRY/charts/lab-secure@$digest" --plain-http \
    --set auth.existingSecret="$EXISTING_SECRET" --wait --timeout 3m
  hn list
}

# Step 8: Uninstall the releases.
# Uninstall deletes the releases' records as well (unless --keep-history is given), so lab-leaky's
# password is no longer stored in the cluster; anyone who read it still has it, so a leaked
# password must be changed, not just deleted. The existing Secret, the Role and the registry
# stay until cleanup.
uninstall_releases() {
  step "Step 8: Uninstall the releases"
  hn uninstall lab-leaky lab-tidy lab-verified lab-from-oci --wait
  kn get secrets
}

# Step 9: Clean up (uninstalls the releases, deletes the namespace, the registry and .helm/).
# Uninstalls each of the lab's releases by exact name if it is still there, deletes the
# namespace lab-helm-security by its lab label (with the existing Secret, the Role and the
# RoleBinding), removes the registry container by name, stops the lab's gpg agent and removes
# .helm/ (keys, packages, decoded records). Safe to run when none of it exists.
cleanup() {
  local rel
  step "Step 9: Clean up (uninstalls the releases, deletes $NAMESPACE, $REGISTRY_NAME and .helm/)"
  if cluster_exists; then
    for rel in "${RELEASES[@]}"; do
      if release_exists "$rel"; then
        hn uninstall "$rel" --wait
      fi
    done
    kc delete namespaces -l "$LAB_LABEL" --wait=true
  else
    echo "Cluster $CLUSTER_NAME does not exist, nothing to delete in it"
  fi
  if container_exists "$REGISTRY_NAME"; then
    show docker rm -f "$REGISTRY_NAME"
  fi
  if [[ -d "$GNUPGHOME" ]]; then
    gpgconf --kill gpg-agent 2>/dev/null || true
  fi
  show rm -rf "$HELM_HOME_DIR"
}

# Parse flags, then either run cleanup or execute steps 1-8 in order.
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
  release_leak
  existing_secret
  secure_defaults
  policy_check
  sign_package
  cosign_oci
  uninstall_releases

  echo
  echo "Done. Run './run.sh cleanup' to delete the namespace $NAMESPACE, the registry $REGISTRY_NAME and the lab's Helm home .helm/."
}

main "$@"
