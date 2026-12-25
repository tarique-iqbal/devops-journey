#!/bin/sh
# lab-kustomize: a post-renderer. Helm writes the chart's rendered manifests to stdin and uses
# whatever this prints on stdout instead. $1 is a kustomize overlay directory whose
# kustomization.yaml lists 'helm-output.yaml' as its resource: the overlay is copied to a
# temporary directory, stdin is saved there as helm-output.yaml, and 'kubectl kustomize' (the
# kustomize built into kubectl; it never contacts a cluster) prints the patched result.
set -eu
if [ $# -ne 1 ] || [ ! -f "$1/kustomization.yaml" ]; then
  echo "lab-kustomize: pass the overlay directory with --post-renderer-args <dir>" >&2
  exit 1
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp -R "$1"/. "$work"/
cat > "$work/helm-output.yaml"
kubectl kustomize "$work"
