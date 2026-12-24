#!/usr/bin/env bash
# Packaging and repositories - package a chart, publish it in a classic chart repository
# (index.yaml served by nginx) and in an OCI registry (registry:3 with a login), and install it
# by version and by digest.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    uninstall the releases, remove the containers, the namespace and .helm/ (Step 10)
#
# Needs the cluster from ../../kubernetes/cluster-setup, Docker and curl, and internet access
# (Docker Hub). Every command is printed before it runs; every helm command that talks to the
# cluster passes --kube-context and every kubectl command --context. Helm's config (including
# the registry login), cache and data go to .helm/ in this directory, so your own Helm setup is
# not touched. Both servers listen on 127.0.0.1 only.
set -euo pipefail

# ---- Configuration (keep in sync with README.md, namespace.yaml and chart/) ----
CLUSTER_NAME="lab-k8s"
CONTEXT="kind-$CLUSTER_NAME"
NAMESPACE="lab-helm-packaging"
LAB_LABEL="lab=helm-packaging-repos"
CHART_NAME="lab-greeter"
REPO_RELEASE="lab-greeter-repo"         # installed from the classic repository
OCI_RELEASE="lab-greeter-oci"           # installed from the OCI registry
SERVER_CONTAINER="lab-helm-chart-server"
SERVER_PORT=18080
REGISTRY_CONTAINER="lab-helm-registry"
REGISTRY_PORT=18500
REGISTRY_USER="lab"
NGINX_IMAGE="nginx:1.27-alpine"
REGISTRY_IMAGE="registry:3"
HTPASSWD_IMAGE="httpd:2.4-alpine"
REPO_NAME="lab-local"
REPO_URL="http://127.0.0.1:$SERVER_PORT"
REGISTRY_HOST="127.0.0.1:$REGISTRY_PORT"
OCI_REPO="oci://$REGISTRY_HOST/charts"

# Run from the lab directory so chart/ is found whatever the caller's directory is.
cd "$(dirname "${BASH_SOURCE[0]}")"

# The lab's own Helm home. Exported, so every helm call below uses it; deleted by cleanup.
# HELM_NAMESPACE and HELM_KUBECONTEXT are cleared so a value set in your shell can't win.
HELM_HOME_DIR="$PWD/.helm"
export HELM_CONFIG_HOME="$HELM_HOME_DIR/config"
export HELM_CACHE_HOME="$HELM_HOME_DIR/cache"
export HELM_DATA_HOME="$HELM_HOME_DIR/data"
unset HELM_NAMESPACE HELM_KUBECONTEXT
DIST="$HELM_HOME_DIR/dist"            # packages built by helm package
REPO_DIR="$HELM_HOME_DIR/repo"        # the classic repository: packages plus index.yaml
AUTH_DIR="$HELM_HOME_DIR/auth"        # htpasswd for the registry, and the password
PULLED="$HELM_HOME_DIR/pulled"        # charts pulled from the registry
WORK="$HELM_HOME_DIR/work"            # a changed copy of the chart (Step 8)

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

# Print the page a release serves: page <release>.
page() { kn exec "deploy/$1" -- wget -qO- http://localhost/; }

# Push a package to the registry and print the digest it got: push_chart <package>.
# The push output goes to stderr, so only the digest is captured by $(...).
push_chart() {
  local out
  echo "\$ helm push $1 $OCI_REPO --plain-http" >&2
  out=$(helm push "$1" "$OCI_REPO" --plain-http 2>&1)
  echo "$out" >&2
  sed -n 's/^Digest: //p' <<<"$out"
}

# Call the registry's HTTP API with the lab's login: registry_api <path> [curl flags...].
registry_api() {
  local path=$1; shift
  echo "\$ curl -u $REGISTRY_USER:*** http://$REGISTRY_HOST$path $*"
  curl -fsS -u "$REGISTRY_USER:$(cat "$AUTH_DIR/password")" "$@" "http://$REGISTRY_HOST$path"
  echo
}

# Return success if the given command is on PATH.
have() { command -v "$1" >/dev/null 2>&1; }

# Return success if the kind cluster exists.
cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

# Return success if a container with this exact name exists (running or not).
container_exists() { [[ -n "$(docker ps -aq --filter "name=^$1\$")" ]]; }

# Return success if something listens on this TCP port of the host.
port_in_use() { ss -ltnH "sport = :$1" | grep -q .; }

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

# Step 1: Check the tools, the cluster and the ports.
# Stops if helm, kind, kubectl, docker, curl or ss is missing, if the cluster from the
# Kubernetes cluster-setup lab does not exist, if kube-proxy or CoreDNS isn't ready, if the
# namespace or one of the two containers is left over (cleanup removes them), or if ports
# 18080 or 18500 on the host are taken. Then starts .helm/ afresh.
check_cluster() {
  local tool c p
  step "Step 1: Check the tools, the cluster and the ports"
  for tool in helm kind kubectl docker curl ss; do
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
  for c in "$SERVER_CONTAINER" "$REGISTRY_CONTAINER"; do
    if container_exists "$c"; then
      echo "Container $c already exists (left from an earlier run). Run './run.sh cleanup' first." >&2
      exit 1
    fi
  done
  for p in "$SERVER_PORT" "$REGISTRY_PORT"; do
    if port_in_use "$p"; then
      echo "Port $p on the host is in use (see: ss -ltnp 'sport = :$p'). Free it, or change the port in run.sh." >&2
      exit 1
    fi
  done
  echo "Ports $SERVER_PORT and $REGISTRY_PORT are free"
  show rm -rf "$HELM_HOME_DIR"
  show mkdir -p "$HELM_CONFIG_HOME" "$HELM_CACHE_HOME" "$HELM_DATA_HOME" "$DIST" "$REPO_DIR" "$AUTH_DIR" "$PULLED" "$WORK"
}

# Step 2: Package the chart.
# 'helm package' lints nothing and changes nothing in chart/: it writes a .tgz named
# <name>-<version>.tgz, leaving out what .helmignore lists. --version and --app-version
# override Chart.yaml in the package only, which is how CI stamps a build. Chart versions are
# SemVer: MAJOR.MINOR.PATCH, a prerelease after '-' (0.3.0-rc.1, hidden from searches and
# installs unless asked for) and build metadata after '+' (ignored when comparing). A version
# that isn't SemVer is refused.
package_chart() {
  step "Step 2: Package the chart"
  show cat chart/Chart.yaml
  show helm lint chart
  show helm package chart -d "$DIST"
  show helm package chart --version 0.2.0 --app-version 1.28-alpine -d "$DIST"
  show helm package chart --version 0.3.0-rc.1 -d "$DIST"
  show helm package chart --version banana -d "$DIST" || echo "(refused, as expected: not SemVer)"
  show ls -l "$DIST"
  show tar tzf "$DIST/$CHART_NAME-0.2.0.tgz"
  show tar xzOf "$DIST/$CHART_NAME-0.2.0.tgz" "$CHART_NAME/Chart.yaml"
}

# Step 3: Publish a classic chart repository.
# A classic repository is any web server with the packages and an index.yaml that lists every
# version with its URL and a sha256 digest. 'helm repo index' writes that file; --url sets the
# base URL of the packages. An nginx container serves the directory read-only on 127.0.0.1.
# 'helm repo add' downloads the index into the cache, and 'helm search repo' reads it there.
classic_repository() {
  step "Step 3: Publish a classic chart repository"
  show cp "$DIST/$CHART_NAME-0.1.0.tgz" "$DIST/$CHART_NAME-0.2.0.tgz" "$REPO_DIR/"
  show helm repo index "$REPO_DIR" --url "$REPO_URL"
  show cat "$REPO_DIR/index.yaml"
  show docker run -d --name "$SERVER_CONTAINER" --label "$LAB_LABEL" -p "127.0.0.1:$SERVER_PORT:80" \
    -v "$REPO_DIR:/usr/share/nginx/html:ro" "$NGINX_IMAGE"
  sleep 2
  show curl -fsS -o /dev/null -w "index.yaml: HTTP %{http_code}\n" "$REPO_URL/index.yaml"
  show helm repo add "$REPO_NAME" "$REPO_URL"
  show helm search repo "$REPO_NAME" --versions
}

# Step 4: Install from the classic repository, then publish a prerelease.
# install --version picks an exact version (or a range); the release runs chart 0.1.0. A new
# version is published by adding its package and regenerating the index with --merge, which
# keeps the existing entries (and their created dates). Clients see it only after 'helm repo
# update'. A prerelease is hidden from 'search' and from an install without --version unless
# --devel is given, so an upgrade without --version goes to the newest stable version, 0.2.0.
install_from_repository() {
  step "Step 4: Install from the classic repository, then publish a prerelease"
  show cat namespace.yaml
  kc apply -f namespace.yaml
  hn install "$REPO_RELEASE" "$REPO_NAME/$CHART_NAME" --version 0.1.0 --wait --timeout 3m
  page "$REPO_RELEASE"
  show cp "$DIST/$CHART_NAME-0.3.0-rc.1.tgz" "$REPO_DIR/"
  show helm repo index "$REPO_DIR" --url "$REPO_URL" --merge "$REPO_DIR/index.yaml"
  show helm search repo "$REPO_NAME" --versions --devel
  show helm repo update "$REPO_NAME"
  show helm search repo "$REPO_NAME" --versions
  show helm search repo "$REPO_NAME" --versions --devel
  hn upgrade "$REPO_RELEASE" "$REPO_NAME/$CHART_NAME" --wait --timeout 3m
  page "$REPO_RELEASE"
}

# Step 5: Run an OCI registry and log in.
# registry:3 is the CNCF Distribution registry. It gets basic auth from an htpasswd file (bcrypt
# entry made with httpd's htpasswd tool, for a random password kept in .helm/auth/) and listens
# on 127.0.0.1 without TLS, hence --plain-http on every helm call. A push without login is
# refused (401). 'helm registry login' stores the credentials in registry/config.json in the
# Helm config home, base64-encoded, not encrypted.
oci_registry() {
  step "Step 5: Run an OCI registry and log in"
  (umask 077 && head -c 18 /dev/urandom | base64 | tr -d '/+=' >"$AUTH_DIR/password")
  echo "\$ docker run --rm $HTPASSWD_IMAGE htpasswd -Bbn $REGISTRY_USER *** > $AUTH_DIR/htpasswd"
  docker run --rm "$HTPASSWD_IMAGE" htpasswd -Bbn "$REGISTRY_USER" "$(cat "$AUTH_DIR/password")" >"$AUTH_DIR/htpasswd"
  show docker run -d --name "$REGISTRY_CONTAINER" --label "$LAB_LABEL" -p "127.0.0.1:$REGISTRY_PORT:5000" \
    -v "$AUTH_DIR:/auth:ro" -e REGISTRY_AUTH=htpasswd -e REGISTRY_AUTH_HTPASSWD_REALM=lab \
    -e REGISTRY_AUTH_HTPASSWD_PATH=/auth/htpasswd "$REGISTRY_IMAGE"
  sleep 2
  show curl -sS -o /dev/null -w "/v2/ without login: HTTP %{http_code}\n" "http://$REGISTRY_HOST/v2/"
  show helm push "$DIST/$CHART_NAME-0.1.0.tgz" "$OCI_REPO" --plain-http || echo "(refused, as expected: not logged in)"
  echo "\$ helm registry login $REGISTRY_HOST --username $REGISTRY_USER --password-stdin --plain-http < $AUTH_DIR/password"
  helm registry login "$REGISTRY_HOST" --username "$REGISTRY_USER" --password-stdin --plain-http <"$AUTH_DIR/password"
  show ls -l "$HELM_CONFIG_HOME/registry/config.json"
}

# Step 6: Push the chart to the registry and read it back.
# 'helm push' uploads a package to oci://<registry>/<path>; the chart name becomes the
# repository and the version the tag (charts/lab-greeter:0.2.0). Each push prints the digest of
# the manifest. The registry API lists the tags and shows the manifest: a Helm config layer and
# one chart layer, whose digest is the package's sha256, the same value as in the classic
# index. 'helm show' and 'helm pull' work on OCI references without any 'repo add'.
push_and_read() {
  local d
  step "Step 6: Push the chart to the registry and read it back"
  for d in 0.1.0 0.2.0 0.3.0-rc.1; do
    push_chart "$DIST/$CHART_NAME-$d.tgz" >/dev/null
  done
  registry_api "/v2/charts/$CHART_NAME/tags/list"
  registry_api "/v2/charts/$CHART_NAME/manifests/0.2.0" -H "Accept: application/vnd.oci.image.manifest.v1+json"
  show sha256sum "$DIST/$CHART_NAME-0.2.0.tgz"
  echo "\$ grep -B6 'version: 0.2.0$' $REPO_DIR/index.yaml | grep digest"
  grep -B6 'version: 0.2.0$' "$REPO_DIR/index.yaml" | grep digest
  show helm show chart "$OCI_REPO/$CHART_NAME" --plain-http
  show helm pull "$OCI_REPO/$CHART_NAME" --version 0.1.0 --plain-http -d "$PULLED"
  show ls "$PULLED"
}

# Step 7: Install from the registry, by version and by digest.
# An OCI chart installs straight from its reference: --version picks a tag. A digest
# (<chart>@sha256:...) names exactly one manifest and can never point to anything else, so a
# release installed by digest is reproducible even if someone re-pushes the tag. The upgrade to
# 0.2.0 uses the digest its push printed.
install_from_registry() {
  local digest
  step "Step 7: Install from the registry, by version and by digest"
  hn install "$OCI_RELEASE" "$OCI_REPO/$CHART_NAME" --version 0.1.0 --plain-http --wait --timeout 3m
  page "$OCI_RELEASE"
  digest=$(push_chart "$DIST/$CHART_NAME-0.2.0.tgz")
  echo "(pushing the same package again gives the same digest: $digest)"
  hn upgrade "$OCI_RELEASE" "$OCI_REPO/$CHART_NAME@$digest" --plain-http --wait --timeout 3m
  page "$OCI_RELEASE"
  hn list
  hn history "$OCI_RELEASE"
  echo "$digest" >"$HELM_HOME_DIR/digest-0.2.0"
}

# Step 8: Tags move, digests don't.
# A copy of the chart with another greeting is packaged as 0.2.0 again and pushed: the tag
# 0.2.0 now points to a new manifest with a new digest. A render by tag gets the new greeting,
# a render by the old digest the old one. Repackaging even an unchanged chart gives a new digest
# (the archive holds timestamps), so pin the digest of what was actually published. A '+' in a
# version (build metadata) isn't allowed in an OCI tag; Helm pushes it as '_'.
tags_move() {
  local old new
  step "Step 8: Tags move, digests don't"
  old=$(cat "$HELM_HOME_DIR/digest-0.2.0")
  show cp -r chart "$WORK/$CHART_NAME"
  show sed -i 's/^greeting: .*/greeting: Hello from a re-pushed 0.2.0/' "$WORK/$CHART_NAME/values.yaml"
  show helm package "$WORK/$CHART_NAME" --version 0.2.0 --app-version 1.28-alpine -d "$WORK"
  new=$(push_chart "$WORK/$CHART_NAME-0.2.0.tgz")
  echo "old digest of 0.2.0: $old"
  echo "new digest of 0.2.0: $new"
  echo "\$ helm template x $OCI_REPO/$CHART_NAME --version 0.2.0 --plain-http | grep Hello"
  helm template x "$OCI_REPO/$CHART_NAME" --version 0.2.0 --plain-http 2>/dev/null | grep Hello
  echo "\$ helm template x $OCI_REPO/$CHART_NAME@$old --plain-http | grep Hello"
  helm template x "$OCI_REPO/$CHART_NAME@$old" --plain-http 2>/dev/null | grep Hello
  show helm package chart --version 0.3.0+build.7 -d "$DIST"
  push_chart "$DIST/$CHART_NAME-0.3.0+build.7.tgz" >/dev/null
  registry_api "/v2/charts/$CHART_NAME/tags/list"
}

# Step 9: Uninstall the releases and log out.
# Uninstalls both releases and removes the registry login from the lab's Helm config. The two
# containers keep running until cleanup, so the repository and registry can still be explored.
uninstall_releases() {
  step "Step 9: Uninstall the releases and log out"
  hn uninstall "$REPO_RELEASE" "$OCI_RELEASE" --wait
  show helm registry logout "$REGISTRY_HOST"
  show docker ps --filter "label=$LAB_LABEL"
}

# Step 10: Clean up (uninstalls the releases, removes the containers, the namespace and .helm/).
# Uninstalls lab-greeter-repo and lab-greeter-oci by exact name if they are still there,
# deletes the namespace lab-helm-packaging by its lab label, removes the two containers by
# name (the registry's data lives in the container, so it goes too) and deletes .helm/ with
# the packages, the repository, the password and the login. Safe to run when none of it exists.
cleanup() {
  local rel c
  step "Step 10: Clean up (uninstalls the releases, removes the containers, the namespace $NAMESPACE and .helm/)"
  if cluster_exists; then
    for rel in "$REPO_RELEASE" "$OCI_RELEASE"; do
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
  for c in "$SERVER_CONTAINER" "$REGISTRY_CONTAINER"; do
    if container_exists "$c"; then
      show docker rm -f "$c"
    else
      echo "Container $c does not exist"
    fi
  done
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
  package_chart
  classic_repository
  install_from_repository
  oci_registry
  push_and_read
  install_from_registry
  tags_move
  uninstall_releases

  echo
  echo "Done. Run './run.sh cleanup' to remove the containers $SERVER_CONTAINER and $REGISTRY_CONTAINER, the namespace $NAMESPACE and .helm/."
}

main "$@"
