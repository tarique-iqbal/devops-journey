# Upgrades and rollbacks

Change a release safely and get it back when a change goes wrong. You'll install with `upgrade --install`, see which values an upgrade keeps, roll back (and see that it adds a revision), move to a new chart version that adds a value with each of `--reuse-values` and `--reset-then-reuse-values`, let an upgrade fail and roll it back by hand and automatically, rescue a release stuck in `pending-upgrade`, and trim the history. It is lab 4 of the Helm labs, after [`values-overrides`](../values-overrides/), and uses the kind cluster from the Kubernetes lab [`cluster-setup`](../../kubernetes/cluster-setup/).

The chart `lab-web` comes in two versions: [`chart-v1/`](chart-v1/) (0.1.0) and [`chart-v2/`](chart-v2/) (0.2.0, which adds `theme.color`). Both run 2 nginx pods serving a one-line page that names the chart version and the revision it was rendered for, so every step shows which revision is live.

## What you learn

- Why `helm upgrade --install` is the command scripts use
- Which values an upgrade keeps: none when you pass any `-f`/`--set`, all when you pass nothing
- What a rollback does: re-apply an old revision as a new one
- `--reuse-values`, `--reset-values` and `--reset-then-reuse-values`, and why `--reuse-values` breaks when a chart adds a value
- What a failed upgrade leaves behind, and how `--wait`, `--timeout` and `--rollback-on-failure` handle it
- How a release gets stuck in `pending-upgrade` and how to free it
- What `--history-max` keeps and deletes

## Key concepts

- **Revision:** every install, upgrade and rollback adds one, numbered from 1. Statuses: `deployed` (the current one), `superseded` (an older good one), `failed`, `pending-install`/`pending-upgrade`/`pending-rollback` (in progress, or interrupted), `uninstalled`.
- **`upgrade --install`:** installs if the release doesn't exist, upgrades if it does. Idempotent, so the same line works in a script on every run.
- **Values on upgrade:** with any `-f` or `--set`, an upgrade starts from the chart's defaults plus what you pass now, so values given in earlier upgrades are dropped. With no values at all, Helm reuses the last release's values. Pass the complete set of values (a values file kept in Git) on every upgrade to never depend on this.
- **`--reuse-values`:** use the last release's values (merged with the stored chart's) plus what you pass, and ignore the new chart's defaults. Breaks when a new chart version adds a value its templates need.
- **`--reset-values`:** start from the new chart's defaults only, dropping everything given before.
- **`--reset-then-reuse-values`:** the new chart's defaults, then the last release's supplied values, then what you pass. The safe choice for "new chart version, same settings".
- **Rollback:** `helm rollback <release> [revision]` re-applies the stored manifest of that revision (the previous one if omitted) and records it as a new revision with the description `Rollback to N`. Nothing is re-rendered, so the page shows the revision number it was rendered for.
- **`--wait` and `--timeout`:** without `--wait`, an upgrade succeeds as soon as the API server accepts the objects, even if the pods never start. With `--wait` (Helm 4's `watcher` strategy, which checks object status with kstatus), Helm waits until they're ready and marks the revision `failed` after `--timeout`.
- **`--rollback-on-failure`:** Helm 4's name for Helm 3's `--atomic`. Implies `--wait`, and rolls back to the last good revision if the upgrade fails. `--cleanup-on-fail` deletes objects created by a failed upgrade.
- **Pending releases:** Helm records `pending-upgrade` before it applies and the outcome at the end. If helm dies in between, the release stays pending and every new operation is refused with `another operation (install/upgrade/rollback) is in progress`. `helm rollback` to the last deployed revision clears it.
- **History limit:** each revision is a Secret with the whole chart and manifest. `--history-max` (default 10, 0 for unlimited) deletes older records on upgrade; you can't roll back past them.
- **A rolling update protects you:** Kubernetes keeps old pods until new ones are ready (Kubernetes lab 5), so a failed upgrade usually leaves the old version serving. Helm only reports the failure.

## Prerequisites

- The cluster from [`cluster-setup`](../../kubernetes/cluster-setup/) (`lab-k8s`), running
- `helm` (v4; checked with v4.3.3), `kind`, `kubectl` and `jq`
- Internet access from Docker on the first run, to pull `nginx:1.27-alpine`

## Safety

Everything runs in the namespace `lab-helm-upgrades` (label `lab=helm-upgrades-rollbacks`) as the release `lab-web`. Steps 6-8 deploy the image `nginx:1.99-no-such-tag` on purpose; its pods stay in `ImagePullBackOff` until the rollback removes them. `./run.sh cleanup` uninstalls `lab-web` by name (whatever its state), deletes the namespace by its label and deletes `.helm/`. Every helm command passes `--kube-context kind-lab-k8s` and every kubectl command `--context kind-lab-k8s`, and the lab's Helm home is `.helm/`, so your own Helm setup is untouched. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`namespace.yaml`](namespace.yaml) | The namespace `lab-helm-upgrades`, labeled `lab=helm-upgrades-rollbacks` |
| [`chart-v1/`](chart-v1/) | `lab-web` 0.1.0: values `message`, `replicas` (2), `image`; a ConfigMap page, a Deployment (with a checksum annotation so a new page restarts the pods) and a Service |
| [`chart-v2/`](chart-v2/) | `lab-web` 0.2.0: the same plus `theme.color` (default `teal`), which the page template uses |
| `.helm/` | Created by the script, git-ignored: the lab's Helm home |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one (Steps 6-8 wait about 4 minutes in all)
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # uninstall the release, delete the namespace and .helm/
```

## Steps

`./run.sh` runs steps 1-10. Step 11 runs only with `./run.sh cleanup`. The revision numbers in the steps assume a fresh release, so after an unfinished run Step 1 stops and asks for `./run.sh cleanup` first.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and the cluster | Verifies helm, kind, kubectl and jq and that `lab-k8s` exists; checks kube-proxy and CoreDNS; stops if `lab-web` is left over; creates `.helm/` |
| 2 | Install with `upgrade --install` | Applies `namespace.yaml`; `upgrade --install` with chart 0.1.0 (revision 1); the page |
| 3 | Upgrade, and see which values an upgrade keeps | Revision 2 sets a message; revision 3 sets only `replicas` and the message is gone; revision 4 passes nothing and keeps `replicas=3`; values per revision |
| 4 | Roll back to revision 2 | `rollback lab-web 2` creates revision 5 (`Rollback to 2`); the message is back |
| 5 | Upgrade to a new chart version that adds a value | `diff` of the two `values.yaml`; `--reuse-values` fails with a nil pointer on `theme`; `--reset-then-reuse-values` works and keeps the message |
| 6 | A failed upgrade, and a manual rollback | A missing image with `--wait --timeout 60s` ends `failed`; old pods still serve the page; `helm rollback` to the previous revision |
| 7 | Roll back automatically with `--rollback-on-failure` | The same bad upgrade; Helm rolls back by itself; the release ends `deployed` |
| 8 | Recover from an upgrade that was interrupted | Kills helm 10 s into an upgrade; the release is stuck `pending-upgrade`; the next upgrade is refused; rollback to the last deployed revision |
| 9 | Keep the history short | Release Secrets before and after an upgrade with `--history-max 3` |
| 10 | Uninstall the release | `helm uninstall lab-web` |
| 11 | Clean up | Uninstalls `lab-web` if present, deletes the namespace by label, deletes `.helm/` |

## Running the commands by hand

```bash
export HELM_CONFIG_HOME=$PWD/.helm/config HELM_CACHE_HOME=$PWD/.helm/cache HELM_DATA_HOME=$PWD/.helm/data
alias h='helm --kube-context kind-lab-k8s -n lab-helm-upgrades'
kubectl --context kind-lab-k8s apply -f namespace.yaml
h upgrade --install lab-web ./chart-v1 --wait
h upgrade lab-web ./chart-v1 --set message='Hello from revision 2' --wait
h upgrade lab-web ./chart-v1 --set replicas=3 --wait     # the message is reset
h history lab-web
h get values lab-web --revision 2
h rollback lab-web 2 --wait
h upgrade lab-web ./chart-v2 --reuse-values              # fails: theme is missing
h upgrade lab-web ./chart-v2 --reset-then-reuse-values --wait
h upgrade lab-web ./chart-v2 --reuse-values --set image=nginx:1.99-no-such-tag --wait --timeout 60s
h rollback lab-web --wait
h upgrade lab-web ./chart-v2 --reuse-values --set image=nginx:1.99-no-such-tag --rollback-on-failure --timeout 60s
h history lab-web -o json | jq '.[] | {revision, status, description}'
h upgrade lab-web ./chart-v2 --reuse-values --history-max 3
h uninstall lab-web
kubectl --context kind-lab-k8s delete ns -l lab=helm-upgrades-rollbacks
rm -rf .helm
```

## You've got it when

You can upgrade a release without losing its settings, say which values an upgrade used, and choose between `--reuse-values`, `--reset-values` and `--reset-then-reuse-values` when the chart version changes. You can explain what a rollback creates, read a history with failed and rolled-back revisions, recover a release stuck in `pending-upgrade`, and say why a failed Helm upgrade usually didn't take the app down.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../../kubernetes/cluster-setup/run.sh` first.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** see the Troubleshooting section of [`cluster-setup`](../../kubernetes/cluster-setup/README.md).
- **Step 1 stops with "Release lab-web already exists":** an earlier run stopped part way. Run `./run.sh cleanup`, then `./run.sh`.
- **`nil pointer evaluating interface {}.color`:** expected in Step 5 with `--reuse-values`. Use `--reset-then-reuse-values`, or pass the new value.
- **`UPGRADE FAILED: context deadline exceeded` or `resource not ready`:** expected in Steps 6-7: the pods with the missing image never became ready within `--timeout`. `kubectl --context kind-lab-k8s -n lab-helm-upgrades get pods` shows `ImagePullBackOff` or `ErrImagePull`.
- **`another operation (install/upgrade/rollback) is in progress`:** expected in Step 8. Outside the lab, first make sure no other helm process (a teammate, a CI job) is still running, then `helm history` to find the last `deployed` revision and `helm rollback <release> <revision>`. If the release has only one revision (a stuck `pending-install`), uninstall it instead.
- **A rollback says `Rollback was a success` but the app is still broken:** the target revision was itself broken. `helm history` and `helm get values --revision N` show what each one had.
- **The values from an earlier upgrade disappeared:** that upgrade passed `-f` or `--set` and didn't repeat the earlier ones. Keep all values in one file and pass it every time.
