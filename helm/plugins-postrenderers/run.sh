#!/usr/bin/env bash
# Plugins and post-renderers - extend Helm with plugins (a CLI plugin of your own, signed and
# verified, and the third-party helm-diff), and change what a third-party chart renders without
# forking it, with a post-renderer plugin that runs kustomize.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    uninstall the release, delete the namespace and .helm/ (Step 10)
#
# Needs the cluster from ../../kubernetes/cluster-setup, gpg, curl and internet access. Every
# command is printed before it runs; every helm command that talks to the cluster passes
# --kube-context and every kubectl command --context. Helm's config, cache and data (and so its
# plugins) go to .helm/ in this directory, and gpg uses its own home .helm/gnupg/, so your own
# Helm setup and keyrings are not touched.
set -euo pipefail

# ---- Configuration (keep in sync with README.md, namespace.yaml and the plugins) ----
CLUSTER_NAME="lab-k8s"
CONTEXT="kind-$CLUSTER_NAME"
NAMESPACE="lab-helm-plugins"
LAB_LABEL="lab=helm-plugins-postrenderers"
RELEASE="lab-podinfo"                      # podinfo names its objects after the release
CHART="oci://ghcr.io/stefanprodan/charts/podinfo"
CHART_VERSION="7.0.0"
DIFF_VERSION="3.15.16"                     # helm-diff, installed from its signed release tarball
DIFF_URL="https://github.com/databus23/helm-diff/releases/download/v$DIFF_VERSION/diff-$DIFF_VERSION-linux-amd64.tgz"
DIFF_KEY_URL="https://github.com/databus23.gpg"
DIFF_KEY_FPR="C5645EF47482257A1F806D2BEA17A2A206AFF8CD"   # helm-diff release key (expires 2028-06-14)
SIGNER="Lab Plugin Signer <lab-signer@example.com>"        # the throwaway key made in Step 4

# Run from the lab directory so the plugins and overlays are found whatever the caller's
# directory is.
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
PLUGINS_DIR="$HELM_DATA_HOME/plugins"      # where helm keeps installed plugins
KEYS="$HELM_HOME_DIR/keys"                 # keyrings exported for helm (Steps 4 and 5)
DIST="$HELM_HOME_DIR/dist"                 # the signed plugin package (Step 4)
WORK="$HELM_HOME_DIR/work"                 # tampered and unsigned copies, renders (Steps 4, 6)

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

# Return success if the given command is on PATH.
have() { command -v "$1" >/dev/null 2>&1; }

# Return success if the kind cluster exists.
cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

# Return success if the release exists in the lab's namespace.
release_exists() { helm --kube-context "$CONTEXT" -n "$NAMESPACE" status "$RELEASE" >/dev/null 2>&1; }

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
# Stops if helm, kind, kubectl, gpg or curl is missing, if the cluster from the Kubernetes
# cluster-setup lab does not exist, if kube-proxy or CoreDNS isn't ready, or if the namespace
# lab-helm-plugins is left from an earlier run. Then starts .helm/ afresh (no plugins) with an
# empty gpg home inside it.
check_cluster() {
  local tool
  step "Step 1: Check the tools and the cluster"
  for tool in helm kind kubectl gpg curl; do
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
  [[ -d "$GNUPGHOME" ]] && gpgconf --kill gpg-agent 2>/dev/null || true
  show rm -rf "$HELM_HOME_DIR"
  show mkdir -p "$HELM_CONFIG_HOME" "$HELM_CACHE_HOME" "$HELM_DATA_HOME" "$KEYS" "$DIST" "$WORK"
  show mkdir -m 700 "$GNUPGHOME"
}

# Step 2: A plugin of your own.
# A plugin is a directory with a plugin.yaml: Helm 4's format has apiVersion v1, a type
# (cli/v1 adds a helm subcommand, getter/v1 a download protocol, postrenderer/v1 a
# post-renderer) and a runtime (subprocess: run a command). lab-images is a CLI plugin: 'helm
# lab-images' runs images.sh. Installing from a local directory links it into the plugins
# directory as it is ("local dev": no signature checked, edits take effect at once). Helm
# lists it in 'helm --help' with plugin.yaml's shortHelp.
own_plugin() {
  step "Step 2: A plugin of your own"
  show helm plugin list
  show cat plugins/lab-images/plugin.yaml
  show helm plugin install plugins/lab-images
  show helm plugin list
  show ls -l "$PLUGINS_DIR"
  show helm help lab-images
}

# Step 3: Install podinfo and run the plugin against it.
# podinfo 7.0.0 from its OCI registry, as in lab 2. 'helm -n ... --kube-context ... lab-images
# lab-podinfo' reaches the plugin as HELM_NAMESPACE and HELM_KUBECONTEXT, and the plugin calls
# back into the same helm (HELM_BIN) with them: a plugin sees the cluster the way the helm that
# ran it does.
install_chart() {
  step "Step 3: Install podinfo and run the plugin against it"
  show cat namespace.yaml
  kc apply -f namespace.yaml
  hn install "$RELEASE" "$CHART" --version "$CHART_VERSION" --wait --timeout 3m
  hn lab-images "$RELEASE"
  kn get pods
}

# Step 4: Sign a plugin, and see Helm refuse what doesn't verify.
# Installing from a tarball or URL verifies by default (--verify): the tarball needs a .prov
# file (its sha256, signed with PGP) and the signer's public key in --keyring. A throwaway key
# (one day, no passphrase) in the lab's gpg home signs 'helm plugin package'. Helm reads only
# the old keyring file format, so the keys are exported for it. A copy with one line added to
# images.sh fails the checksum, a copy without .prov is refused, and the signed package
# replaces the local dev install: 'helm plugin list' then says signed.
sign_plugin() {
  local tampered="$WORK/tampered" unsigned="$WORK/unsigned"
  step "Step 4: Sign a plugin, and see Helm refuse what doesn't verify"
  show gpg --batch --quiet --passphrase '' --quick-generate-key "$SIGNER" rsa3072 sign 1d
  echo "\$ gpg --export-secret-keys > $KEYS/secring.gpg; gpg --export > $KEYS/pubring.gpg"
  gpg --export-secret-keys >"$KEYS/secring.gpg"
  gpg --export >"$KEYS/pubring.gpg"
  show helm plugin package plugins/lab-images --sign --key "$SIGNER" --keyring "$KEYS/secring.gpg" -d "$DIST"
  show cat "$DIST/lab-images-0.1.0.tgz.prov"
  show helm plugin verify "$DIST/lab-images-0.1.0.tgz" --keyring "$KEYS/pubring.gpg"
  show mkdir -p "$tampered/x" "$unsigned"
  show tar -xzf "$DIST/lab-images-0.1.0.tgz" -C "$tampered/x"
  echo "\$ echo 'echo something extra' >> $tampered/x/lab-images/images.sh"
  echo 'echo something extra' >>"$tampered/x/lab-images/images.sh"
  show tar -czf "$tampered/lab-images-0.1.0.tgz" -C "$tampered/x" lab-images
  show cp "$DIST/lab-images-0.1.0.tgz.prov" "$tampered/"
  show cp "$DIST/lab-images-0.1.0.tgz" "$unsigned/"
  show helm plugin uninstall lab-images
  show helm plugin install "$tampered/lab-images-0.1.0.tgz" --keyring "$KEYS/pubring.gpg" \
    || echo "(refused, as expected: the sha256 in the .prov doesn't match)"
  show helm plugin install "$unsigned/lab-images-0.1.0.tgz" --keyring "$KEYS/pubring.gpg" \
    || echo "(refused, as expected: no .prov file)"
  show helm plugin install "$DIST/lab-images-0.1.0.tgz" --keyring "$KEYS/pubring.gpg"
  show helm plugin list
}

# Step 5: A third-party plugin, verified: helm-diff.
# helm-diff publishes a .prov for each release tarball, signed with its maintainer's key. The
# key is downloaded and its fingerprint compared with the one pinned in this script (a key
# fetched from the same place as the plugin proves little until you've checked it), then
# converted to a keyring for --keyring. Installing from the tarball URL verifies; installing
# from the git repository can't (git sources have no .prov) and needs --verify=false. 'helm
# plugin list' then shows "mismatched provenance": Helm 4.3 stores the tarball under a shorter
# name than the one the .prov signs; the hash it verified at install time is the same.
third_party_plugin() {
  local fpr
  step "Step 5: A third-party plugin, verified: helm-diff"
  show curl -fsSL "$DIFF_KEY_URL" -o "$KEYS/helm-diff.asc"
  show gpg --show-keys --with-fingerprint "$KEYS/helm-diff.asc"
  fpr=$(gpg --show-keys --with-colons "$KEYS/helm-diff.asc" | awk -F: '/^fpr/ { print $10; exit }')
  if [[ "$fpr" != "$DIFF_KEY_FPR" ]]; then
    echo "The key's fingerprint is $fpr, not the pinned $DIFF_KEY_FPR; stopping." >&2
    exit 1
  fi
  echo "Fingerprint matches the pinned $DIFF_KEY_FPR"
  echo "\$ gpg --dearmor < $KEYS/helm-diff.asc > $KEYS/helm-diff.gpg"
  gpg --dearmor <"$KEYS/helm-diff.asc" >"$KEYS/helm-diff.gpg"
  show helm plugin install "$DIFF_URL" --keyring "$KEYS/helm-diff.gpg"
  show helm plugin list
  show helm diff version
}

# Step 6: A post-renderer: patch the chart's output without forking it.
# Helm pipes every rendered manifest (hooks included: podinfo's test pods get the label too)
# through a post-renderer before validating and applying it. In Helm 4 a post-renderer is a
# plugin of type postrenderer/v1, named with --post-renderer; --post-renderer-args are passed
# to it. lab-kustomize copies an overlay directory, saves the render as helm-output.yaml next
# to it and runs 'kubectl kustomize'. overlay/ adds a label everywhere, a toleration and a
# sidecar to the Deployment. kustomize re-sorts every key, so the comparison renders the plain
# chart through normalize/ (no changes) first.
post_renderer() {
  step "Step 6: A post-renderer: patch the chart's output without forking it"
  show cat plugins/lab-kustomize/plugin.yaml plugins/lab-kustomize/render.sh
  show helm plugin install plugins/lab-kustomize
  show cat overlay/kustomization.yaml overlay/deployment-patch.yaml
  echo "\$ helm template $RELEASE $CHART --version $CHART_VERSION -n $NAMESPACE --post-renderer lab-kustomize --post-renderer-args \$PWD/normalize > $WORK/plain.yaml"
  helm template "$RELEASE" "$CHART" --version "$CHART_VERSION" -n "$NAMESPACE" \
    --post-renderer lab-kustomize --post-renderer-args "$PWD/normalize" >"$WORK/plain.yaml"
  echo "\$ helm template $RELEASE $CHART --version $CHART_VERSION -n $NAMESPACE --post-renderer lab-kustomize --post-renderer-args \$PWD/overlay > $WORK/patched.yaml"
  helm template "$RELEASE" "$CHART" --version "$CHART_VERSION" -n "$NAMESPACE" \
    --post-renderer lab-kustomize --post-renderer-args "$PWD/overlay" >"$WORK/patched.yaml"
  echo "(the test pods' names end in random letters, so they differ between the two renders)"
  show diff -u "$WORK/plain.yaml" "$WORK/patched.yaml" || true
}

# Step 7: Preview with helm diff, then upgrade with the post-renderer.
# 'helm diff upgrade' takes the same arguments as 'helm upgrade' and prints what would change
# in the release (the label, the toleration, the sidecar) without changing anything. The
# upgrade then applies it: the pod has two containers, and the manifest Helm stores is the
# post-rendered one, so lab-images now lists busybox too.
upgrade_patched() {
  step "Step 7: Preview with helm diff, then upgrade with the post-renderer"
  hn diff upgrade "$RELEASE" "$CHART" --version "$CHART_VERSION" -C 3 \
    --post-renderer lab-kustomize --post-renderer-args "$PWD/overlay"
  hn upgrade "$RELEASE" "$CHART" --version "$CHART_VERSION" --wait --timeout 3m \
    --post-renderer lab-kustomize --post-renderer-args "$PWD/overlay"
  kn get pods -L lab.example.com/team
  kn get deployment "$RELEASE" -o jsonpath='{.spec.template.spec.tolerations}{"\n"}'
  hn lab-images "$RELEASE"
}

# Step 8: Forgetting the post-renderer, and drift.
# The post-renderer isn't stored in the release: an upgrade without it would remove the label,
# toleration and sidecar again, and helm diff shows that before it happens. kubectl then
# scales the Deployment to 3. A plain helm diff compares the new render with the last stored
# manifest and sees nothing; --three-way-merge also compares with the live objects and shows
# that the next upgrade would set replicas back to 1.
forgotten_and_drift() {
  step "Step 8: Forgetting the post-renderer, and drift"
  hn diff upgrade "$RELEASE" "$CHART" --version "$CHART_VERSION" -C 2
  kn scale deployment "$RELEASE" --replicas=3
  hn diff upgrade "$RELEASE" "$CHART" --version "$CHART_VERSION" -C 2 \
    --post-renderer lab-kustomize --post-renderer-args "$PWD/overlay"
  echo "(no output above: the render matches the stored manifest)"
  hn diff upgrade "$RELEASE" "$CHART" --version "$CHART_VERSION" -C 2 --three-way-merge \
    --post-renderer lab-kustomize --post-renderer-args "$PWD/overlay"
}

# Step 9: Uninstall the release and the plugins.
# 'helm plugin uninstall' removes a plugin's directory (or the link, for a local dev install);
# the lab's plugins/ directory stays as it is.
uninstall_all() {
  step "Step 9: Uninstall the release and the plugins"
  hn uninstall "$RELEASE" --wait
  show helm plugin uninstall diff lab-images lab-kustomize
  show helm plugin list
  show ls plugins/
}

# Step 10: Clean up (uninstalls the release, deletes the namespace and .helm/).
# Uninstalls lab-podinfo if it is still there, deletes the namespace lab-helm-plugins by its
# lab label, stops the gpg agent of the lab's gpg home and removes .helm/ (plugins, keys,
# packages). Safe to run when none of it exists.
cleanup() {
  step "Step 10: Clean up (uninstalls $RELEASE, deletes the namespace $NAMESPACE and .helm/)"
  if cluster_exists; then
    if release_exists; then
      hn uninstall "$RELEASE" --wait
    fi
    kc delete namespaces -l "$LAB_LABEL" --wait=true
  else
    echo "Cluster $CLUSTER_NAME does not exist, nothing to delete in it"
  fi
  if [[ -d "$GNUPGHOME" ]]; then
    gpgconf --kill gpg-agent 2>/dev/null || true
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
  own_plugin
  install_chart
  sign_plugin
  third_party_plugin
  post_renderer
  upgrade_patched
  forgotten_and_drift
  uninstall_all

  echo
  echo "Done. Run './run.sh cleanup' to delete the namespace $NAMESPACE and the lab's Helm home .helm/."
}

main "$@"
