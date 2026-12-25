#!/bin/sh
# lab-images: list the container images of a release. Helm runs this with the arguments that
# follow the plugin's name (ignoreFlags: false, so flags such as --help arrive here too; 'helm
# help lab-images' shows plugin.yaml's longHelp instead) and passes its settings as environment
# variables: HELM_BIN (the helm that called it), HELM_NAMESPACE and HELM_KUBECONTEXT (from -n
# and --kube-context), HELM_PLUGIN_DIR (this directory) and the HELM_*_HOME directories. Hooks
# (such as test pods) aren't in the manifest ('helm get hooks' shows them), so their images
# aren't listed.
set -eu
case "${1:-}" in
  -h|--help|"")
    echo "usage: helm lab-images RELEASE   (list the container images of a release)" >&2
    exit 1
    ;;
esac
echo "release $1 in namespace $HELM_NAMESPACE (kube context: ${HELM_KUBECONTEXT:-current})"
set -- "$1" --namespace "$HELM_NAMESPACE"
[ -n "${HELM_KUBECONTEXT:-}" ] && set -- "$@" --kube-context "$HELM_KUBECONTEXT"
# Saved first, so a failure of 'helm get manifest' (release not found) fails the plugin.
manifest=$("$HELM_BIN" get manifest "$@")
printf '%s\n' "$manifest" | awk '
  /^kind:/            { kind = $2 }
  /^  name:/ && !name { name = $2 }
  /^---/              { name = "" }
  $1 == "image:" || $1 == "-" && $2 == "image:" { gsub(/"/, "", $NF); print "  " kind "/" name ": " $NF }
' | sort -u
