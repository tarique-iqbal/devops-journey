#!/usr/bin/env bash
# Troubleshooting - a tour of Helm's debugging tools, then 15 mystery cases: './run.sh break <n>'
# breaks something without saying what, and you go from the error to the cause with status,
# history, get, template, --debug and kubectl. 'hint', 'check' and 'fix' follow.
#
# Usage:
#   ./run.sh                 run the tour (Steps 1-5), pausing before each step
#   ./run.sh -y              run the tour without pausing
#   ./run.sh list            list the cases by their symptom
#   ./run.sh break <n>       break case n (1-15), or 'random'
#   ./run.sh hint [n]        print hints for case n (default: the last case broken)
#   ./run.sh check [n]       test whether case n is solved
#   ./run.sh fix [n]         explain the cause, fix it and check
#   ./run.sh cleanup         delete both namespaces, the CRD, .work/ and .helm/ (Step 6)
#
# Needs the cluster from ../../kubernetes/cluster-setup and jq. Every helm command passes
# --kube-context and every kubectl command --context (case 14 deliberately uses a kubeconfig
# file of its own in .work/). 'break' runs its commands without printing them (that would give
# the answer away); everything else prints each command before it runs. Helm's config, cache
# and data go to .helm/ in this directory; 'source .helm/env' does the same for your own shell.
set -euo pipefail

# ---- Configuration (keep in sync with README.md, namespace.yaml and chart/) ----
CLUSTER_NAME="lab-k8s"
CONTEXT="kind-$CLUSTER_NAME"
NS="lab-helm-trouble"
OTHER_NS="lab-helm-trouble-other"            # case 9
LAB_LABEL="lab=helm-troubleshooting"
CRD="gizmos.lab.example.com"                 # case 12, cluster-wide
WORK=".work"                                 # each case's broken copies, git-ignored
STATE=".current-case"                        # the last case broken, git-ignored
LAST_CASE=15
H="helm --kube-context $CONTEXT -n $NS"      # as printed in the cases' instructions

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

# kubectl and helm against the lab cluster: printed (kc, kn, hn) or quiet, for 'break' (kq, hq).
kc() { show kubectl --context "$CONTEXT" "$@"; }
kn() { kc -n "$NS" "$@"; }
hn() { show helm --kube-context "$CONTEXT" -n "$NS" "$@"; }
kq() { kubectl --context "$CONTEXT" "$@" >/dev/null 2>&1; }
hq() { helm --kube-context "$CONTEXT" -n "$NS" "$@" >/dev/null 2>&1; }

# Return success if the given command is on PATH.
have() { command -v "$1" >/dev/null 2>&1; }

# Return success if the kind cluster exists.
cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

# Stop unless the tools and the cluster are there.
need_cluster() {
  local tool
  for tool in helm kind kubectl jq; do
    have "$tool" || { echo "$tool not found, install it first" >&2; exit 1; }
  done
  cluster_exists || { echo "cluster $CLUSTER_NAME not found, run ../../kubernetes/cluster-setup/run.sh first" >&2; exit 1; }
}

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

# Create the lab's Helm home, the env file for your shell, and the namespaces, quietly.
ensure_base() {
  mkdir -p "$HELM_CONFIG_HOME" "$HELM_CACHE_HOME" "$HELM_DATA_HOME" "$WORK"
  cat >"$HELM_HOME_DIR/env" <<EOF
# 'source .helm/env' points your shell's helm at the lab's Helm home, as run.sh does.
export HELM_CONFIG_HOME="$HELM_CONFIG_HOME" HELM_CACHE_HOME="$HELM_CACHE_HOME" HELM_DATA_HOME="$HELM_DATA_HOME"
unset HELM_NAMESPACE HELM_KUBECONTEXT
EOF
  kq apply -f namespace.yaml
}

# Wait up to $1 seconds for the command in the remaining arguments to succeed.
wait_for() {
  local seconds="$1"; shift
  local i
  for ((i = 0; i < seconds; i += 2)); do
    "$@" >/dev/null 2>&1 && return 0
    sleep 2
  done
  return 1
}

# A release's status, chart (name-version) and one value, in namespace ${3:-$NS}.
rel_status() { helm --kube-context "$CONTEXT" -n "${2:-$NS}" status "$1" -o json 2>/dev/null | jq -r '.info.status'; }
rel_chart() { helm --kube-context "$CONTEXT" -n "$NS" list --filter "^$1\$" -o json 2>/dev/null | jq -r '.[0].chart // empty'; }
rel_value() { helm --kube-context "$CONTEXT" -n "$NS" get values "$1" -o json 2>/dev/null | jq -r "$2"; }
rel_revision() { helm --kube-context "$CONTEXT" -n "$NS" status "$1" -o json 2>/dev/null | jq -r '.version // 0'; }

# ---- The cases ----

# One line per case: the symptom, as a colleague or a pipeline would report it.
SYMPTOM=(
  ""
  "Rendering lab-c01 with the production values fails with a nil pointer error."
  "Rendering lab-c02 fails with a YAML parse error, though no file in the chart looks wrong."
  "lab-c03 was installed with the migration switched off, yet the migration Job is part of the release."
  "helm template renders .work/c04/chart without a complaint; installing it fails."
  "Every helm upgrade of lab-c05 fails at once: another operation is in progress, says Helm. Nobody else is deploying."
  "Installing lab-c06 fails: an object 'exists and cannot be imported into the current release'."
  "Upgrading lab-c07 to chart 0.2.0 fails with 'field is immutable'."
  "Upgrading lab-c08 to chart 0.2.0 with --reuse-values fails with a nil pointer error."
  "helm status lab-c09 says 'release: not found', but lab-c09's pod is running and it was installed today."
  "Upgrading lab-c10 hangs for a minute and a half, then fails in a pre-upgrade hook."
  "Rendering lab-c11 fails: something is 'found in Chart.yaml, but missing in charts/'."
  "After upgrading lab-c12 to chart 0.2.0, its Gizmo should have spec.color: blue. It doesn't (or the upgrade fails)."
  "lab-c13's greeting was changed with helm upgrade: the ConfigMap has the new text, the page still shows the old one."
  "With the kubeconfig a colleague sent (.work/c14/kubeconfig), every helm command fails: cluster unreachable."
  "Ops scaled lab-c15 by hand; now 'helm upgrade --set replicaCount=2' fails, or doesn't take effect."
)
# What should work once the case is solved: the command, or the goal.
TASK=(
  ""
  "helm template lab-c01 .work/c01/chart -f .work/c01/values-prod.yaml   (must render, with the production database host)"
  "helm template lab-c02 .work/c02/chart"
  "An upgrade of lab-c03 that leaves the migration out: helm get hooks lab-c03 shows nothing."
  "$H upgrade --install lab-c04 .work/c04/chart --wait"
  "$H upgrade lab-c05 chart --reuse-values --set greeting='hello again' --wait"
  "$H upgrade --install lab-c06 chart --wait"
  "$H upgrade lab-c07 .work/c07/chart-v2 --wait"
  "$H upgrade lab-c08 .work/c08/chart-v2 --reuse-values --wait   (and lab-c08 must keep greeting 'hi from c08')"
  "lab-c09 belongs in $NS: have it deployed there, and only there."
  "$H upgrade lab-c10 chart --reuse-values -f .work/c10/values-release.yaml --wait --timeout 90s"
  "helm template lab-c11 .work/c11/chart"
  "$H upgrade lab-c12 .work/c12/chart-v2 --wait   (and kubectl get gizmo lab-c12 shows COLOR blue)"
  "Change .work/c13/chart so that every 'helm upgrade lab-c13 .work/c13/chart --reuse-values --set greeting=...' reaches the page."
  "KUBECONFIG=.work/c14/kubeconfig helm -n $NS list   (fix the file)"
  "$H upgrade lab-c15 chart --reuse-values --set replicaCount=2 --wait   (and the Deployment runs 2 replicas)"
)
# Where to look, without the answer.
HINT=(
  ""
  "helm template ... --debug; read which template, line and value the error names.
Then compare the keys in .work/c01/values-prod.yaml with what the templates read (grep -rn Values .work/c01/chart/templates).
helm show values .work/c01/chart shows the chart's defaults."
  "helm template lab-c02 .work/c02/chart --debug prints the rendered YAML; find the line the error names.
Look at how the include is indented there, compared with the other templates."
  "helm get values lab-c03 -o json: what type is migration.enabled? helm get hooks lab-c03.
In a template, {{ if X }} is false only for false, 0, \"\", nil and empty collections."
  "helm template uses a built-in Kubernetes version unless told otherwise (--kube-version).
kubectl version; grep kubeVersion .work/c04/chart/Chart.yaml."
  "helm history lab-c05 and helm status lab-c05: read the STATUS of the last revision.
What leaves a release in pending-upgrade? (Lab 4, Step 8.) What does a rollback do to it?"
  "Read the whole error: which object, and which metadata is missing or wrong?
kubectl get configmap lab-c06-settings -o yaml --show-managed-fields: who made it?"
  "helm template both versions and diff them: diff <(helm template lab-c07 chart) <(helm template lab-c07 .work/c07/chart-v2).
Which part of a Deployment can't change after it's created?"
  "helm get values lab-c08 --all shows the values --reuse-values reuses. What does chart 0.2.0 expect that 0.1.0 didn't have?
helm upgrade --help: compare --reuse-values, --reset-values and --reset-then-reuse-values."
  "helm list only shows the namespace it's given. helm list -A; kubectl get pods -A -l app.kubernetes.io/instance=lab-c09.
A release can't be moved between namespaces."
  "While it hangs: kubectl get pods -l app.kubernetes.io/name=lab-app-migration; kubectl describe pod ... (Events).
helm history lab-c10; which value sets the hook's image? cat .work/c10/values-release.yaml."
  "cat .work/c11/chart/Chart.yaml (dependencies); ls .work/c11/chart/charts.
helm dependency list .work/c11/chart; what are 'helm dependency update' and 'build' for?"
  "kubectl get crd $CRD -o yaml | grep -A12 properties; compare with .work/c12/chart-v2/crds/.
What does Helm do with crds/ on upgrade? (Lab 12, Step 8.)"
  "kubectl describe deployment lab-c13: did the pod template change with the upgrade?
How does the app read the greeting, and when? What makes a Deployment roll out new pods? (Lab 6, checksum/config.)"
  "KUBECONFIG=.work/c14/kubeconfig kubectl cluster-info; read the server address in the file.
kubectl config view --minify --context $CONTEXT | grep server; docker port $CLUSTER_NAME-control-plane."
  "kubectl get deployment lab-c15 -o yaml --show-managed-fields: who owns spec.replicas?
Helm 4 applies server-side (lab 12). helm upgrade --help | grep -A1 force-conflicts."
)

# Print the cause of case $1, and how it's fixed.
cause() {
  case "$1" in
    1) echo "values-prod.yaml uses the key 'db' where the chart reads .Values.database, and the chart's own
values.yaml lost its database defaults. .Values.database is nil, and .host on nil is the
'nil pointer evaluating interface {}.host' error. Fix the key in values-prod.yaml (and give the chart
defaults for what its templates read, or use 'default'/'required' so a missing map fails clearly)." ;;
    2) echo "configmap.yaml has '  labels: {{ include \"lab-app.labels\" . | indent 4 }}': indent pads every line
but doesn't start a new one, so the first label lands on the 'labels:' line itself ('mapping values
are not allowed'). Use '{{- include ... | nindent 4 }}' on the next line, as the other templates do." ;;
    3) echo "--set-string migration.enabled=false makes the value the string \"false\". The template's
'{{ if .Values.migration.enabled }}' is true for every non-empty string, so the hook Job was rendered.
Use --set migration.enabled=false (a boolean), or -f with a values file." ;;
    4) echo "Chart.yaml has a kubeVersion constraint newer than the cluster. helm template checks it against
its built-in version (the Kubernetes version Helm was built with), so it renders; install checks
the real cluster's version and refuses. Loosen kubeVersion to what the chart really needs (the
chart uses nothing new), or render with --kube-version to catch it before installing." ;;
    5) echo "An upgrade was killed while it ran (a CI job cancelled, a laptop closed), so the release's last
revision stayed pending-upgrade. Helm treats a pending revision as an operation in progress and
refuses every new one. 'helm rollback lab-c05' (to the last deployed revision) clears it; then the
upgrade works. Check first that no helm process is really still running." ;;
    6) echo "A ConfigMap lab-c06-settings was made with kubectl, without Helm's ownership label and annotations.
Helm won't take over an object it doesn't own. Delete it if it's leftover, or adopt it with
--take-ownership if the release should own it (lab 12, Step 5)." ;;
    7) echo "Chart 0.2.0 added a label to the Deployment's selector. spec.selector can't change on an existing
Deployment, so the upgrade is refused. Put new labels on the objects and the pod template, not
in the selector; if the selector really must change, the Deployment has to be recreated
(--force-replace, with downtime)." ;;
    8) echo "--reuse-values reuses the release's last values as they are, without the new chart's defaults.
Chart 0.2.0 reads .Values.theme.color, which 0.1.0's values never had, so it's nil. Use
--reset-then-reuse-values: the new chart's defaults, then the release's values on top, which keeps
greeting 'hi from c08'." ;;
    9) echo "lab-c09 was installed in $OTHER_NS: helm commands only see the namespace they're given (-n, or
the kube context's default). 'helm list -A' finds it. A release can't move namespaces: uninstall it
there and install it in $NS." ;;
    10) echo "values-release.yaml sets the migration hook's image tag to one that doesn't exist (1.37-migrate).
The pre-upgrade hook Job's pod sits in ImagePullBackOff, Helm waits for the hook until --timeout,
and fails the upgrade. Every later upgrade runs the same hook. Fix the tag (1.37)." ;;
    11) echo "Chart.yaml declares the dependency lab-common, but charts/ is empty: nobody ran 'helm dependency
build' (from Chart.lock) or 'update' after cloning. Run 'helm dependency build .work/c11/chart'." ;;
    12) echo "Chart 0.2.0 changed the CRD in crds/ (adds spec.color), but Helm installs crds/ only once and never
upgrades them. The cluster's CRD doesn't know color, so the API server prunes (or refuses) the
field. Apply the new CRD yourself: kubectl apply --server-side -f .work/c12/chart-v2/crds/, then
upgrade again." ;;
    13) echo "The app reads the greeting from an env var, set from the ConfigMap when the container starts. An
upgrade that only changes the ConfigMap doesn't change the pod template, so nothing restarts.
Add a checksum/config annotation of the ConfigMap template to the pod template: a new greeting
then changes the annotation, and the Deployment rolls out new pods." ;;
    14) echo "The kubeconfig points at a server port nothing listens on (the cluster was recreated, and kind
picked a new port). Fix the server line, or write the file again:
kubectl config view --minify --flatten --context $CONTEXT > .work/c14/kubeconfig (mode 600)." ;;
    15) echo "Ops changed spec.replicas with a server-side apply as the field manager ops-team, which now owns the
field. Helm's server-side apply then conflicts on it (or, if it forces by default, takes it back).
Decide who owns replicas: --force-conflicts makes Helm the owner again; or leave replicas out of
the chart when something else (an autoscaler, ops) manages it." ;;
  esac
}

# Stop unless $1 is a case number.
valid_case() {
  [[ "$1" =~ ^[0-9]+$ ]] && (( $1 >= 1 && $1 <= LAST_CASE )) || {
    echo "No case '$1': give a number from 1 to $LAST_CASE ('./run.sh list')" >&2; exit 1; }
}

# Print the case given, or the last one broken if none was given.
pick_case() {
  local n="${1:-}"
  if [[ -z "$n" ]]; then
    [[ -f "$STATE" ]] || { echo "No case given and none broken yet: './run.sh break <n>'" >&2; exit 1; }
    n=$(cat "$STATE")
  fi
  valid_case "$n"
  echo "$n"
}

# Remove what case $1 left behind (releases, objects, its .work directory), quietly.
reset_case() {
  local n="$1" rel ns
  rel=$(printf 'lab-c%02d' "$n")
  for ns in "$NS" "$OTHER_NS"; do
    helm --kube-context "$CONTEXT" -n "$ns" uninstall "$rel" --wait >/dev/null 2>&1 || true
  done
  case "$n" in
    6) kq -n "$NS" delete configmap lab-c06-settings --ignore-not-found ;;
    12) kq delete crd "$CRD" --ignore-not-found --wait=true ;;
  esac
  rm -rf "${WORK:?}/c$(printf '%02d' "$n")"
}

# Copy the base chart to .work/cNN/<name>: copy_chart <n> [name].
copy_chart() {
  local dir
  dir="$WORK/c$(printf '%02d' "$1")"
  mkdir -p "$dir"
  cp -R chart "$dir/${2:-chart}"
}

# Break case $1 without printing how.
break_case() {
  local n="$1" d minor pid
  d="$WORK/c$(printf '%02d' "$n")"
  need_cluster
  ensure_base
  reset_case "$n"
  case "$n" in
    1)
      copy_chart 1
      perl -0pi -e 's/database:\n  host: lab-db\n  port: 5432\n//' "$d/chart/values.yaml"
      printf 'replicaCount: 2\ndb:\n  host: db.prod.internal\n  port: 5432\n' >"$d/values-prod.yaml"
      ;;
    2)
      copy_chart 2
      perl -0pi -e 's/  labels:\n    \{\{- include "lab-app.labels" \. \| nindent 4 \}\}/  labels: {{ include "lab-app.labels" . | indent 4 }}/' \
        "$d/chart/templates/configmap.yaml"
      ;;
    3) hq install lab-c03 chart --set-string migration.enabled=false --wait --timeout 3m ;;
    4)
      copy_chart 4
      minor=$(kubectl --context "$CONTEXT" version -o json | jq -r '.serverVersion.minor' | tr -dc '0-9')
      echo "kubeVersion: \">=1.$((minor + 1)).0-0\"" >>"$d/chart/Chart.yaml"
      ;;
    5)
      hq install lab-c05 chart --wait --timeout 3m
      helm --kube-context "$CONTEXT" -n "$NS" upgrade lab-c05 chart --set image.tag=1.99-no-such-tag \
        --wait --timeout 10m >/dev/null 2>&1 &
      pid=$!
      wait_for 60 c05_pending || true
      kill -9 "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      ;;
    6) kq -n "$NS" create configmap lab-c06-settings --from-literal=greeting=handmade ;;
    7)
      hq install lab-c07 chart --wait --timeout 3m
      copy_chart 7 chart-v2
      sed -i 's/^version: 0.1.0/version: 0.2.0/' "$d/chart-v2/Chart.yaml"
      perl -0pi -e 's/(app.kubernetes.io\/instance: \{\{ \.Release\.Name \}\}\n\{\{- end \}\}\s*)$/app.kubernetes.io\/instance: {{ .Release.Name }}\napp.kubernetes.io\/component: web\n{{- end }}\n/' \
        "$d/chart-v2/templates/_helpers.tpl"
      ;;
    8)
      hq install lab-c08 chart --set greeting="hi from c08" --wait --timeout 3m
      copy_chart 8 chart-v2
      sed -i 's/^version: 0.1.0/version: 0.2.0/' "$d/chart-v2/Chart.yaml"
      printf 'theme:\n  color: "#2b6cb0"\n' >>"$d/chart-v2/values.yaml"
      sed -i 's/^  greeting: .*/&\n  theme-color: {{ .Values.theme.color | quote }}/' "$d/chart-v2/templates/configmap.yaml"
      ;;
    9) helm --kube-context "$CONTEXT" -n "$OTHER_NS" install lab-c09 chart --wait --timeout 3m >/dev/null 2>&1 ;;
    10)
      hq install lab-c10 chart --set migration.enabled=true --wait --timeout 3m
      mkdir -p "$d"
      printf 'greeting: "release 2"\nmigration:\n  image:\n    tag: "1.37-migrate"\n' >"$d/values-release.yaml"
      ;;
    11)
      copy_chart 11
      mkdir -p "$d/lab-common/templates"
      printf 'apiVersion: v2\nname: lab-common\ndescription: Shared helpers\ntype: library\nversion: 0.1.0\n' >"$d/lab-common/Chart.yaml"
      printf '{{- define "lab-common.owner" -}}\nteam-web\n{{- end }}\n' >"$d/lab-common/templates/_owner.tpl"
      printf 'dependencies:\n  - name: lab-common\n    version: 0.1.0\n    repository: file://../lab-common\n' >>"$d/chart/Chart.yaml"
      sed -i 's/^  greeting: .*/&\n  owner: {{ include "lab-common.owner" . | quote }}/' "$d/chart/templates/configmap.yaml"
      ;;
    12)
      make_c12 "$d"
      hq install lab-c12 "$d/chart-v1" --wait --timeout 3m
      ;;
    13)
      copy_chart 13
      hq install lab-c13 "$d/chart" --set greeting="first greeting" --wait --timeout 3m
      hq upgrade lab-c13 "$d/chart" --reuse-values --set greeting="second greeting" --wait --timeout 3m
      ;;
    14)
      mkdir -p "$d"
      (umask 077 && kubectl config view --minify --flatten --context "$CONTEXT" \
        | sed -E 's#(server: https://[^:]+):[0-9]+#\1:1#' >"$d/kubeconfig")
      ;;
    15)
      hq install lab-c15 chart --wait --timeout 3m
      kubectl --context "$CONTEXT" -n "$NS" apply --server-side --field-manager=ops-team -f - >/dev/null 2>&1 <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: lab-c15
spec:
  replicas: 3
EOF
      ;;
  esac
  echo "$n" >"$STATE"
  echo
  echo "Case $n is broken. ${SYMPTOM[$n]}"
  echo "Solved when: ${TASK[$n]}"
  echo "('source .helm/env' first, so your helm uses the lab's Helm home. Charts and files of the case are in $d/.)"
  echo "'./run.sh hint' gives a hint, './run.sh check' tests your fix, './run.sh fix' explains and fixes it."
}

# Return success if lab-c05's last revision is pending-upgrade.
c05_pending() { [[ "$(rel_status lab-c05)" == pending-upgrade ]]; }

# Write case 12's two charts: chart-v1 with the CRD gizmos.lab.example.com (spec.size) in crds/
# and a Gizmo, chart-v2 whose CRD and Gizmo add spec.color.
make_c12() {
  local d="$1" v
  for v in 1 2; do
    mkdir -p "$d/chart-v$v/crds" "$d/chart-v$v/templates"
    printf 'apiVersion: v2\nname: lab-gizmo\ndescription: A Gizmo and its CRD\ntype: application\nversion: 0.%s.0\n' "$v" \
      >"$d/chart-v$v/Chart.yaml"
    {
      cat <<'EOF'
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: gizmos.lab.example.com
  labels:
    lab: helm-troubleshooting
spec:
  group: lab.example.com
  scope: Namespaced
  names:
    plural: gizmos
    singular: gizmo
    kind: Gizmo
  versions:
    - name: v1
      served: true
      storage: true
      schema:
        openAPIV3Schema:
          type: object
          properties:
            spec:
              type: object
              properties:
                size:
                  type: string
EOF
      if [[ "$v" == 2 ]]; then
        printf '                color:\n                  type: string\n'
      fi
      cat <<'EOF'
      additionalPrinterColumns:
        - name: Size
          type: string
          jsonPath: .spec.size
        - name: Color
          type: string
          jsonPath: .spec.color
EOF
    } >"$d/chart-v$v/crds/gizmos.yaml"
    {
      printf 'apiVersion: lab.example.com/v1\nkind: Gizmo\nmetadata:\n  name: {{ .Release.Name }}\nspec:\n  size: small\n'
      [[ "$v" == 2 ]] && printf '  color: blue\n'
    } >"$d/chart-v$v/templates/gizmo.yaml"
  done
}

# Test whether case $1 is solved: what the task says works.
check_case() {
  local out want got
  case "$1" in
    1) out=$(helm template lab-c01 "$WORK/c01/chart" -f "$WORK/c01/values-prod.yaml" 2>&1) \
         && grep -q 'db.prod.internal' <<<"$out" ;;
    2) helm template lab-c02 "$WORK/c02/chart" >/dev/null ;;
    3) [[ "$(rel_value lab-c03 '.migration.enabled')" == false ]] \
         && [[ -z "$(helm --kube-context "$CONTEXT" -n "$NS" get hooks lab-c03 2>/dev/null)" ]] ;;
    4) [[ "$(rel_status lab-c04)" == deployed ]] ;;
    5) [[ "$(rel_status lab-c05)" == deployed && "$(rel_value lab-c05 '.greeting')" == "hello again" ]] ;;
    6) [[ "$(rel_status lab-c06)" == deployed ]] ;;
    7) [[ "$(rel_status lab-c07)" == deployed && "$(rel_chart lab-c07)" == lab-app-0.2.0 ]] ;;
    8) [[ "$(rel_status lab-c08)" == deployed && "$(rel_chart lab-c08)" == lab-app-0.2.0 \
         && "$(rel_value lab-c08 '.greeting')" == "hi from c08" ]] ;;
    9) [[ "$(rel_status lab-c09)" == deployed && -z "$(rel_status lab-c09 "$OTHER_NS")" ]] ;;
    10) [[ "$(rel_status lab-c10)" == deployed && "$(rel_value lab-c10 '.greeting')" == "release 2" ]] ;;
    11) helm template lab-c11 "$WORK/c11/chart" >/dev/null ;;
    12) [[ "$(rel_status lab-c12)" == deployed && "$(rel_chart lab-c12)" == lab-gizmo-0.2.0 \
         && "$(kubectl --context "$CONTEXT" -n "$NS" get gizmo lab-c12 -o jsonpath='{.spec.color}' 2>/dev/null)" == blue ]] ;;
    13)
      want="check $RANDOM"
      echo "Upgrading lab-c13 with greeting '$want' and reading the page..."
      hn upgrade lab-c13 "$WORK/c13/chart" --reuse-values --set greeting="$want" --wait --timeout 3m >/dev/null || return 1
      got=$(kubectl --context "$CONTEXT" -n "$NS" exec deploy/lab-c13 -- wget -qO- -T 3 localhost:8080 2>/dev/null)
      echo "The page says: $got"
      [[ "$got" == "$want" ]]
      ;;
    14) KUBECONFIG="$WORK/c14/kubeconfig" helm -n "$NS" list >/dev/null 2>&1 ;;
    15) [[ "$(rel_status lab-c15)" == deployed && "$(rel_revision lab-c15)" -ge 2 \
         && "$(kubectl --context "$CONTEXT" -n "$NS" get deployment lab-c15 -o jsonpath='{.spec.replicas}')" == 2 ]] ;;
  esac
}

# Print the verdict of check_case $1; return failure if the case isn't solved.
report_check() {
  if check_case "$1"; then
    echo "Case $1 is solved."
  else
    echo "Case $1 is not solved yet."
    return 1
  fi
}

# Fix case $1: explain the cause, run the fix (printed) and check it.
fix_case() {
  local n="$1" d
  d="$WORK/c$(printf '%02d' "$n")"
  need_cluster
  echo "Case $n: ${SYMPTOM[$n]}"
  echo
  echo "The cause:"
  cause "$n"
  echo
  case "$n" in
    1) show sed -i 's/^db:/database:/' "$d/values-prod.yaml" ;;
    2) show perl -0pi -e 's/  labels: \{\{ include "lab-app.labels" \. \| indent 4 \}\}/  labels:\n    {{- include "lab-app.labels" . | nindent 4 }}/' \
         "$d/chart/templates/configmap.yaml" ;;
    3) hn upgrade lab-c03 chart --reuse-values --set migration.enabled=false --wait --timeout 3m ;;
    4) show sed -i 's/^kubeVersion: .*/kubeVersion: ">=1.29.0-0"/' "$d/chart/Chart.yaml"
       hn upgrade --install lab-c04 "$d/chart" --wait --timeout 3m ;;
    5) hn history lab-c05
       hn rollback lab-c05 --wait --timeout 3m
       hn upgrade lab-c05 chart --reuse-values --set greeting='hello again' --wait --timeout 3m ;;
    6) hn upgrade --install lab-c06 chart --take-ownership --wait --timeout 3m ;;
    7) show perl -0pi -e 's/app.kubernetes.io\/component: web\n//; s/(helm.sh\/chart: [^\n]*\n)/$1app.kubernetes.io\/component: web\n/' \
         "$d/chart-v2/templates/_helpers.tpl"
       hn upgrade lab-c07 "$d/chart-v2" --wait --timeout 3m ;;
    8) hn upgrade lab-c08 "$d/chart-v2" --reset-then-reuse-values --wait --timeout 3m ;;
    9) show helm --kube-context "$CONTEXT" -n "$OTHER_NS" uninstall lab-c09 --wait
       hn upgrade --install lab-c09 chart --wait --timeout 3m ;;
    10) show sed -i 's/1.37-migrate/1.37/' "$d/values-release.yaml"
        hn upgrade lab-c10 chart --reuse-values -f "$d/values-release.yaml" --wait --timeout 90s ;;
    11) show helm dependency build "$d/chart" ;;
    12) kc apply --server-side -f "$d/chart-v2/crds/"
        kc wait --for=condition=Established "crd/$CRD" --timeout=60s
        hn upgrade lab-c12 "$d/chart-v2" --wait --timeout 3m
        kn get gizmos ;;
    13) show perl -0pi -e 's/(  template:\n    metadata:\n)/$1      annotations:\n        checksum\/config: {{ include (print \$.Template.BasePath "\/configmap.yaml") . | sha256sum }}\n/' \
          "$d/chart/templates/deployment.yaml"
        show sed -n '/template:/,/labels:/p' "$d/chart/templates/deployment.yaml" ;;
    14) echo "\$ kubectl config view --minify --flatten --context $CONTEXT > $d/kubeconfig"
        (umask 077 && kubectl config view --minify --flatten --context "$CONTEXT" >"$d/kubeconfig") ;;
    15) hn upgrade lab-c15 chart --reuse-values --set replicaCount=2 --force-conflicts --wait --timeout 3m ;;
  esac
  echo
  report_check "$n"
}

# Print every case with its symptom.
list_cases() {
  local n
  for ((n = 1; n <= LAST_CASE; n++)); do
    printf '%3d  %s\n' "$n" "${SYMPTOM[$n]}"
  done
}

# ---- The tour ----

# Step 1: Check the tools and the cluster.
# Stops if helm, kind, kubectl or jq is missing, if the cluster from the Kubernetes
# cluster-setup lab does not exist, or if kube-proxy or CoreDNS isn't ready. Then creates the
# lab's Helm home .helm/ (with .helm/env for your shell) and the namespaces lab-helm-trouble
# and lab-helm-trouble-other.
check_cluster() {
  step "Step 1: Check the tools and the cluster"
  need_cluster
  show helm version
  kc get nodes
  check_system_pods
  ensure_base
  kc get namespaces -l "$LAB_LABEL"
  show cat "$HELM_HOME_DIR/env"
}

# Step 2: Where Helm keeps a release, and how to read it.
# A healthy release, lab-healthy, with the migration hook on. status (the state of the last
# revision), history (every revision, with its status and description: the first place to look
# after a failure), get values (given) and get values --all (with defaults), get manifest
# (what was applied, without hooks), get hooks. Each revision is a Secret labeled owner=helm,
# whose status label is what 'helm list --pending' and friends read.
release_tools() {
  step "Step 2: Where Helm keeps a release, and how to read it"
  hn upgrade --install lab-healthy chart --set migration.enabled=true --wait --timeout 3m
  hn upgrade lab-healthy chart --reuse-values --set greeting="hello from revision 2" --wait --timeout 3m
  hn status lab-healthy
  hn history lab-healthy
  hn get values lab-healthy
  hn get values lab-healthy --all
  echo "\$ $H get manifest lab-healthy | head -20"
  helm --kube-context "$CONTEXT" -n "$NS" get manifest lab-healthy | head -20
  hn get hooks lab-healthy
  kn get secrets -l owner=helm -L name,status,version
  hn list --deployed --failed --pending --superseded
}

# Step 3: Rendering problems.
# Errors in templates show up without a cluster. helm template names the template, line and
# value; --debug also prints the rendered YAML when it isn't valid, which is how a YAML error
# is found. --show-only renders one file; lint checks the chart. A render can still fail at
# install: install --dry-run=server checks against the real cluster (its Kubernetes version,
# its API resources, lookup), which helm template can't.
render_tools() {
  local bad="$WORK/tour/chart"
  step "Step 3: Rendering problems"
  show rm -rf "$WORK/tour"
  show mkdir -p "$WORK/tour"
  show cp -R chart "$bad"
  show sed -i 's/{{ .Values.greeting | quote }}/{{ .Values.greting.text | quote }}/' "$bad/templates/configmap.yaml"
  show helm template lab-tour "$bad" || echo "(fails, as expected: the error names the file, line and value)"
  show helm template lab-tour chart --show-only templates/configmap.yaml
  show helm lint --strict chart
  echo "\$ helm template lab-tour chart --set replicaCount=two | grep replicas"
  helm template lab-tour chart --set replicaCount=two | grep replicas
  hn install lab-tour chart --set replicaCount=two --dry-run=server >/dev/null \
    || echo "(the template rendered; the API server refused it)"
}

# Step 4: Failures on the cluster side.
# An upgrade with an image that doesn't exist fails after --timeout; history shows the failed
# revision and its description, and the reason is in Kubernetes: kubectl get pods and events.
# A rollback makes a new revision from an old one. Finally drift: kubectl scale changes the
# Deployment behind Helm's back; comparing the stored manifest with the cluster
# (helm get manifest | kubectl diff -f -) shows it.
cluster_tools() {
  step "Step 4: Failures on the cluster side"
  hn upgrade lab-healthy chart --reuse-values --set image.tag=1.99-no-such-tag --wait --timeout 45s \
    || echo "(failed, as expected)"
  hn history lab-healthy
  kn get pods -l app.kubernetes.io/instance=lab-healthy
  kn events --types=Warning --for deployment/lab-healthy || kn get events --field-selector type=Warning
  hn rollback lab-healthy --wait --timeout 3m
  hn history lab-healthy
  kn scale deployment lab-healthy --replicas=3
  echo "\$ $H get manifest lab-healthy | kubectl --context $CONTEXT -n $NS diff -f -"
  helm --kube-context "$CONTEXT" -n "$NS" get manifest lab-healthy \
    | kubectl --context "$CONTEXT" -n "$NS" diff -f - || true
}

# Step 5: Pick a case.
# Lists the 15 cases by symptom. Break one, investigate with the tools from Steps 2-4, and
# check or fix it. Each case's charts and files are in .work/cNN/.
how_to_play() {
  step "Step 5: Pick a case"
  list_cases
  echo
  echo "./run.sh break <n>    (or 'break random')"
  echo "./run.sh hint         hints for the case you broke last"
  echo "./run.sh check        is it solved?"
  echo "./run.sh fix          the cause, the fix, and the check"
}

# Step 6: Clean up (deletes everything the lab added).
# Deletes the namespaces labeled lab=helm-troubleshooting (every release, its records and
# objects go with them), the CRD gizmos.lab.example.com of case 12 (crds/ survive uninstall),
# .work/, .helm/ and the saved case number. Safe to run when nothing exists.
cleanup() {
  step "Step 6: Clean up (namespaces labeled $LAB_LABEL, CRD $CRD, .work/, .helm/)"
  if cluster_exists; then
    kc delete namespaces -l "$LAB_LABEL" --ignore-not-found --wait=true
    kc delete crd "$CRD" --ignore-not-found --wait=true
  else
    echo "Cluster $CLUSTER_NAME does not exist"
  fi
  show rm -rf "$WORK" "$HELM_HOME_DIR" "$STATE"
}

# Parse flags, then run a case command, cleanup, or the tour (Steps 1-5) in order.
main() {
  local args=() arg n
  for arg in "$@"; do
    case "$arg" in
      -y|--yes) AUTO_YES=true ;;
      *) args+=("$arg") ;;
    esac
  done
  case "${args[0]:-}" in
    "") ;;
    cleanup) cleanup; exit 0 ;;
    list) list_cases; exit 0 ;;
    break)
      n="${args[1]:-}"
      [[ -n "$n" ]] || { echo "Usage: ./run.sh break <n>|random" >&2; exit 1; }
      [[ "$n" == random ]] && n=$((RANDOM % LAST_CASE + 1))
      valid_case "$n"
      break_case "$n"
      exit 0
      ;;
    hint)
      n=$(pick_case "${args[1]:-}")
      echo "Case $n: ${SYMPTOM[$n]}"
      echo "Solved when: ${TASK[$n]}"
      echo "Hints (helm and kubectl commands leave out --kube-context/--context and -n $NS):"
      echo "${HINT[$n]}"
      exit 0
      ;;
    check) n=$(pick_case "${args[1]:-}"); need_cluster; report_check "$n"; exit $? ;;
    fix) n=$(pick_case "${args[1]:-}"); fix_case "$n"; exit $? ;;
    *) echo "Unknown argument: ${args[0]} (see the usage at the top of run.sh)" >&2; exit 1 ;;
  esac
  check_cluster
  release_tools
  render_tools
  cluster_tools
  how_to_play
  echo
  echo "Done. Run './run.sh cleanup' to remove everything the lab added."
}

main "$@"
