#!/usr/bin/env bash
# deploy-plain.sh ENV - the same three releases as helmfile.yaml.gotmpl, as plain 'helm upgrade
# --install' commands, for comparison (Step 8 of run.sh). It gives the same result, and shows
# what helmfile adds: the environment's values live in a case statement instead of files, the
# order is the order of the lines, there's no preview, every release is upgraded (a new
# revision) whether it changed or not, and removing a release or an environment is another
# script.
#
# Usage: ./deploy-plain.sh dev|staging
# Uses the Helm home in HELM_CONFIG_HOME/HELM_CACHE_HOME/HELM_DATA_HOME (run.sh points them at
# .helm/); every command passes --kube-context kind-lab-k8s.
set -euo pipefail

env="${1:-}"
case "$env" in
  dev)     replicas=1 color="#b7791f" level=debug checkout=true ;;
  staging) replicas=2 color="#2f855a" level=info  checkout=false ;;
  *) echo "usage: $0 dev|staging" >&2; exit 1 ;;
esac
ns="lab-helm-env-$env"
chart="oci://ghcr.io/stefanprodan/charts/podinfo"
version="7.0.0"

# Run from the lab directory, so charts/lab-settings is found.
cd "$(dirname "${BASH_SOURCE[0]}")"

# Print and run a helm command against the lab cluster, in the environment's namespace.
h() {
  echo "\$ helm $*"
  helm --kube-context kind-lab-k8s -n "$ns" "$@"
}

common=(--wait --timeout 180s --history-max 5)

h upgrade --install lab-settings charts/lab-settings "${common[@]}" \
  --set environment="$env" --set features.newCheckout="$checkout"

h upgrade --install lab-backend "$chart" --version "$version" "${common[@]}" \
  --set fullnameOverride=lab-backend --set replicaCount="$replicas" --set logLevel="$level" \
  --set-string ui.color="$color" --set ui.message="backend ($env)"

h upgrade --install lab-frontend "$chart" --version "$version" "${common[@]}" \
  --set fullnameOverride=lab-frontend --set replicaCount="$replicas" --set logLevel="$level" \
  --set-string ui.color="$color" --set ui.message="frontend ($env)" \
  --set "backends[0]=http://lab-backend:9898/echo"
