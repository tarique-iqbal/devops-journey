# Troubleshooting

Go from a Helm error to its cause without being told where to look. A short tour shows the tools (`status`, `history`, `get`, `template --debug`, `--dry-run=server`, kubectl events and diff); then 15 mystery cases each break something, from a template to a release to the cluster connection, and say only what a colleague would report. You investigate, fix, and check. It is lab 16 and the last of the Helm labs, after [`chart-security`](../chart-security/), and uses the kind cluster from the Kubernetes lab [`cluster-setup`](../../kubernetes/cluster-setup/). It plays like the Kubernetes lab [`troubleshooting`](../../kubernetes/troubleshooting/).

## What you learn

- Where to look first for each kind of failure: the render, the release record, Kubernetes, or the connection
- Reading `helm status` and `helm history` (statuses, descriptions), `get values` versus `get values --all`, `get manifest`, `get hooks`
- Finding template errors with `helm template --debug` and `--show-only`, and the errors only a real cluster shows (`--dry-run=server`)
- Recovering a release stuck in `pending-upgrade`, a failed upgrade and a failing hook
- The classic traps: `--set-string` booleans, `--reuse-values` with a new chart, immutable selectors, `crds/` never upgraded, ConfigMap changes that don't restart pods, ownership metadata, server-side apply conflicts

## Key concepts

- **Three places a Helm problem lives:** the render (templates and values: fails without a cluster, `helm template` reproduces it), the release (Helm's record in the namespace: `status`, `history`, `get`), and Kubernetes (Helm applied the objects, Kubernetes didn't run them: `kubectl get`, `describe`, `events`, `logs`). The error message tells you which one, if you read all of it.
- **`helm history`:** one line per revision with its status (`deployed`, `superseded`, `failed`, `pending-install`, `pending-upgrade`, `pending-rollback`, `uninstalling`) and a description (the error of a failed revision). The first command after any failed deploy.
- **`--debug`:** on `template`, prints the rendered YAML even when it isn't valid, so a YAML error's line number can be found; on install and upgrade, prints what Helm does step by step.
- **`template` versus `--dry-run=server`:** `helm template` renders with built-in capabilities (Helm's own Kubernetes version, the standard APIs) and an empty `lookup`. `install --dry-run=server` renders against the real cluster and sends the objects to the API server for validation, without saving them.
- **Pending revisions:** a deploy that's interrupted leaves its revision `pending-*`, and Helm refuses every new operation on the release ("another operation is in progress"). Make sure nothing is running, then `helm rollback` to the last good revision.
- **Values traps:** `--set-string x=false` is the string "false", which `{{ if }}` treats as true. `--reuse-values` reuses the last values without the new chart's defaults; `--reset-then-reuse-values` adds them back.
- **What Helm doesn't do:** it never upgrades or deletes `crds/`, never restarts pods when only a ConfigMap changes (that's the `checksum/config` annotation), never takes over objects it doesn't own (unless `--take-ownership`), and can't change immutable fields such as a Deployment's selector.
- **The connection:** "Kubernetes cluster unreachable" is a kubeconfig problem (server address, credentials, context), not a Helm one. `kubectl cluster-info` with the same kubeconfig tells you which.

## Prerequisites

- The cluster from [`cluster-setup`](../../kubernetes/cluster-setup/) (`lab-k8s`), running
- `helm` (v4; checked with v4.3.3), `kind`, `kubectl` and `jq`
- Internet access, to pull `busybox:1.37` (the app and its migration hook)

## Safety

Everything runs in the namespaces `lab-helm-trouble` and `lab-helm-trouble-other` (label `lab=helm-troubleshooting`), as the release `lab-healthy` (the tour) and one release per case, `lab-c01` to `lab-c15`. Case 12 creates the cluster-wide CRD `gizmos.lab.example.com` (label `lab=helm-troubleshooting`); `break 12` again or cleanup deletes it. Case 14 writes `.work/c14/kubeconfig`, a copy of the `kind-lab-k8s` context only (mode 600, it holds the cluster's admin key) with a wrong port. Case 5 kills a helm process it started itself. Nothing breaks the shared cluster. Every helm command passes `--kube-context kind-lab-k8s` and every kubectl command `--context kind-lab-k8s` (case 14's own kubeconfig holds only that context); the lab's Helm home is `.helm/`, and `source .helm/env` points your shell's helm there too. `./run.sh cleanup` deletes both namespaces by label (with every release and its records), the CRD, `.work/`, `.helm/` and `.current-case`. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | The tour (Steps 1-5) and the cases: `list`, `break <n>`, `hint`, `check`, `fix`; each case's symptom, task, hints and cause are in it (don't read it while playing) |
| [`chart/`](chart/) | `lab-app`: a busybox web page whose greeting comes from a ConfigMap, a Service, and an optional pre-upgrade migration hook; each case breaks a copy of it |
| [`namespace.yaml`](namespace.yaml) | The namespaces `lab-helm-trouble` and `lab-helm-trouble-other`, labeled `lab=helm-troubleshooting` |
| `.work/` | Created by `break`, git-ignored: each case's charts and files in `.work/cNN/` (edit them there) |
| `.helm/` | Created by the script, git-ignored: the lab's Helm home and `env` for your shell |
| `.current-case` | Created by `break`, git-ignored: the last case broken, used when `hint`, `check` or `fix` get no number |

## Quick start

```bash
./run.sh                # the tour (Steps 1-5), pausing before each step
./run.sh list           # the cases, by symptom
./run.sh break 3        # break case 3; it prints the symptom and what should work
source .helm/env        # your helm uses the lab's Helm home
#   ...investigate and fix, with helm --kube-context kind-lab-k8s -n lab-helm-trouble and kubectl --context kind-lab-k8s...
./run.sh hint           # stuck?
./run.sh check          # solved?
./run.sh fix            # the cause, the fix and the check
./run.sh cleanup        # delete everything the lab added
```

## Steps

`./run.sh` runs the tour, steps 1-5. Step 6 runs only with `./run.sh cleanup`. The cases run with `./run.sh break <n>` and the commands after it, in any order and as often as you like (breaking a case again starts it over).

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and the cluster | Verifies helm, kind, kubectl, jq and that `lab-k8s` exists; checks kube-proxy and CoreDNS; creates `.helm/` (with `.helm/env`) and the namespaces |
| 2 | Where Helm keeps a release, and how to read it | `lab-healthy` at revision 2; `status`, `history`, `get values` (with and without `--all`), `get manifest`, `get hooks`; the release Secrets and their labels; `list` by status |
| 3 | Rendering problems | A misspelled value: the error names the file, line and value; `--show-only`; `lint --strict`; a render that works (`replicas: two`) and a server-side dry run that refuses it |
| 4 | Failures on the cluster side | An upgrade to a missing image fails after 45 s; `history`, pods and Warning events; `rollback`; `kubectl scale` drift shown by `get manifest \| kubectl diff -f -` |
| 5 | Pick a case | The 15 symptoms and how to play |
| 6 | Clean up | Deletes both namespaces by label, the CRD, `.work/`, `.helm/` and `.current-case` |

## The cases

| # | Symptom | Area |
|---|---------|------|
| 1 | Rendering with the production values fails with a nil pointer error | Template |
| 2 | Rendering fails with a YAML parse error, though no file looks wrong | Template |
| 3 | The migration was switched off, yet its Job is part of the release | Values |
| 4 | `helm template` renders the chart; installing it fails | Template |
| 5 | Every upgrade fails at once: another operation is in progress | Release |
| 6 | Install fails: an object exists and cannot be imported | Release |
| 7 | An upgrade to chart 0.2.0 fails with "field is immutable" | Release |
| 8 | An upgrade to 0.2.0 with `--reuse-values` fails with a nil pointer | Release |
| 9 | `helm status` says "not found", yet the app is running | Release |
| 10 | An upgrade hangs, then fails in a pre-upgrade hook | Release |
| 11 | Rendering fails: "found in Chart.yaml, but missing in charts/" | Chart |
| 12 | After an upgrade, a custom resource lacks a new field | Chart |
| 13 | The ConfigMap changed with the upgrade; the page didn't | Chart |
| 14 | Every helm command fails: cluster unreachable | Cluster |
| 15 | After a manual scale, an upgrade fails or doesn't take effect | Cluster |

## Running the commands by hand

```bash
source .helm/env
helm --kube-context kind-lab-k8s -n lab-helm-trouble status <release>
helm --kube-context kind-lab-k8s -n lab-helm-trouble history <release>
helm --kube-context kind-lab-k8s -n lab-helm-trouble get values <release> --all
helm --kube-context kind-lab-k8s -n lab-helm-trouble get manifest <release>
helm --kube-context kind-lab-k8s -n lab-helm-trouble get hooks <release>
helm template <release> <chart> --debug
helm --kube-context kind-lab-k8s -n lab-helm-trouble install <release> <chart> --dry-run=server
helm --kube-context kind-lab-k8s list -A --deployed --failed --pending
kubectl --context kind-lab-k8s -n lab-helm-trouble get events --sort-by=.lastTimestamp
kubectl --context kind-lab-k8s -n lab-helm-trouble get deployment <name> -o yaml --show-managed-fields
```

## You've got it when

You can take any Helm error, say whether it comes from the render, the release record, Kubernetes or the connection, find the cause with `status`, `history`, `get`, `template --debug` and kubectl, and fix it without losing the release's history or data.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../../kubernetes/cluster-setup/run.sh` first.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** see the Troubleshooting section of [`cluster-setup`](../../kubernetes/cluster-setup/README.md).
- **`No case given and none broken yet`:** `hint`, `check` and `fix` without a number use the last case broken; break one first, or pass the number.
- **`check` says not solved, but the command works:** some checks look further than the command: case 1 wants the production host in the output, case 8 the old greeting kept, case 12 the Gizmo's color, case 15 two replicas. `./run.sh hint` repeats what "solved" means.
- **Case 5 doesn't show the error:** breaking it needs the killed upgrade to reach `pending-upgrade` within a minute; run `./run.sh break 5` again.
- **Case 15 works at once:** if Helm forces server-side apply conflicts by default, the upgrade takes the field back without an error; `check` then passes. The managed fields before and after still show who owned `spec.replicas`.
- **Your own helm doesn't see the lab's Helm home:** `source .helm/env` in each new shell.
