# Hooks and tests

Run work at fixed points of a release, and check a release after it's installed. You'll install a chart whose hooks check the values before anything is created (pre-install), write the first page to a PVC (post-install), migrate that data on upgrade (pre-upgrade) and say goodbye on uninstall (pre-delete). You'll see a failing hook stop an upgrade, run `helm test`, wait for a Job with `--wait-for-jobs`, and keep the PVC through `helm uninstall` so a new install finds the data again. It is lab 8 of the Helm labs, after [`chart-dependencies`](../chart-dependencies/), and uses the kind cluster from the Kubernetes lab [`cluster-setup`](../../kubernetes/cluster-setup/).

## The chart

`chart/` (`lab-notes`) is nginx serving a PVC. The chart ships no page: the hooks write it.

| Object | Kind | Hook | Weight | Delete policy | Does |
|--------|------|------|--------|---------------|------|
| `lab-notes-data` | PVC | (release object) | | `resource-policy: keep` | Holds the page, `schema-version` and `hooks.log` |
| `lab-notes` | Deployment, Service | (release object) | | | nginx serving the PVC |
| `lab-notes-warmup-<rev>` | Job | (release object, if `warmup.enabled`) | | | Sleeps 20 s, for `--wait-for-jobs` |
| `lab-notes-scripts` | ConfigMap | `pre-install,pre-upgrade` | -10 | `before-hook-creation` | `files/hook.sh`, run by every hook Job |
| `lab-notes-preflight` | Job | `pre-install` | 0 | `before-hook-creation,hook-succeeded` | Checks `title` and `schemaVersion` |
| `lab-notes-seed` | Job | `post-install` | | `before-hook-creation` | Writes the first page unless one exists |
| `lab-notes-migrate` | Job | `pre-upgrade` | | `before-hook-creation` | Migrates the data to `schemaVersion` (only 1 -> 2 exists) |
| `lab-notes-goodbye` | Job | `pre-delete` | | `before-hook-creation,hook-succeeded` | Writes a last line to `hooks.log` |
| `lab-notes-test-page`, `-test-schema` | Pod | `test` | | `before-hook-creation` | The page has the title; the data has the expected schema |

## What you learn

- What a hook is, the points a release offers (`pre-`/`post-` `install`, `upgrade`, `rollback`, `delete`, and `test`), and the order Helm runs them in
- `helm.sh/hook-weight` and `helm.sh/hook-delete-policy`
- That Helm waits for hook Jobs, and that a failing hook stops the operation
- That hooks aren't part of the release manifest: Helm doesn't upgrade, diff or uninstall them
- `helm test`, `--logs` and `--filter`, and what a test result does and doesn't change
- `helm.sh/resource-policy: keep`, and how a new release adopts a kept object
- `--wait-for-jobs` and `--no-hooks`

## Key concepts

- **Hook:** a manifest in `templates/` with the annotation `helm.sh/hook: <point>[,<point>...]`. Helm creates it at that point instead of with the release objects. Any kind can be a hook; Jobs and Pods are waited for until they finish, other kinds only until they're created.
- **Order of an install:** render; `pre-install` hooks (sorted by weight, then kind, then name); create the release objects (with `--wait`, until they're ready); `post-install` hooks. Upgrades, rollbacks and uninstalls follow the same pattern with their own points; `pre-delete` hooks run before the objects are deleted.
- **`helm.sh/hook-weight`:** a number as a string (`"-10"`). Lower runs first; hooks with the same point and weight have no order you should rely on.
- **`helm.sh/hook-delete-policy`:** `before-hook-creation` (delete the old copy when the hook runs again; the default when none is set), `hook-succeeded` (delete after it worked), `hook-failed` (delete after it failed). Without `hook-failed` a failed Job stays, so its logs can be read.
- **A failing hook:** a hook Job that fails fails the operation. A `pre-upgrade` failure leaves the release at the old objects with a new `failed` revision; nothing of the new revision is applied. `backoffLimit: 0` makes it fail at once; with the default of 6, Helm waits for every retry.
- **Hooks aren't tracked:** the release manifest (`helm get manifest`) doesn't contain them; they're stored apart (`helm get hooks`). Helm never updates them in place, never deletes them on uninstall except by their delete policy, and `helm template` renders them along with everything else.
- **`helm test`:** runs the `test` hooks, usually Pods, and passes if each exits 0. The result is saved in the release and shown by `helm status` (`TEST SUITE`), but a failed test doesn't change the release's status. Tests check the live state, which may have drifted from what Helm applied.
- **`helm.sh/resource-policy: keep`:** Helm doesn't delete the object on uninstall (or on an upgrade that drops it) and lists it as kept. It keeps its Helm labels and annotations, so a release of the same name in the same namespace adopts it. A release of another name is refused ("invalid ownership metadata").
- **`--wait-for-jobs`:** Helm 4's `--wait` (strategy `watcher`) counts a running Job in the release as ready; `--wait-for-jobs` waits until it has completed. Hook Jobs are always waited for. Without `--wait`, Helm 4's default strategy is `hookOnly`: it waits for hooks only.
- **`--no-hooks`:** skips the hooks of an install, upgrade, rollback or uninstall. The way out when a broken hook blocks an uninstall.
- **What hooks are for:** migrations, backups before an upgrade, one-time setup, notifying something outside the cluster. A hook that fails blocks every later operation of that kind until it's fixed, so keep hooks small, idempotent and quick to fail.

## Prerequisites

- The cluster from [`cluster-setup`](../../kubernetes/cluster-setup/) (`lab-k8s`), running
- `helm` (v4; checked with v4.3.3), `kind` and `kubectl`
- Internet access: `nginx:1.27-alpine` and `busybox:1.37` from Docker Hub

## Safety

Everything runs in the namespace `lab-helm-hooks` (label `lab=helm-hooks-tests`) as the release `lab-notes`. The PVC uses kind's default StorageClass (`standard`, local-path). `./run.sh cleanup` uninstalls `lab-notes` by name with `--no-hooks`, then deletes the namespace by its label, which also removes the kept PVC, its volume and the leftover hook objects, and deletes `.helm/`. Every helm command passes `--kube-context kind-lab-k8s` and every kubectl command `--context kind-lab-k8s`, and the lab's Helm home is `.helm/`, so your own Helm setup is untouched. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`namespace.yaml`](namespace.yaml) | The namespace `lab-helm-hooks`, labeled `lab=helm-hooks-tests` |
| [`chart/values.yaml`](chart/values.yaml) | `title`, `schemaVersion`, images, `persistence.keep`, `warmup` |
| [`chart/files/hook.sh`](chart/files/hook.sh) | What the hook Jobs run: `preflight`, `seed`, `migrate`, `goodbye` |
| [`chart/templates/`](chart/templates/) | The release objects, one file per hook (`hook-*.yaml`), the warmup Job and the tests (`tests/`) |
| `.helm/` | Created by the script, git-ignored: the lab's Helm home |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # uninstall the release, delete the namespace (and the kept PVC) and .helm/
```

## Steps

`./run.sh` runs steps 1-11. Step 12 runs only with `./run.sh cleanup`. Step 11 leaves the kept PVC in the namespace, so run `./run.sh cleanup` before running the lab again; Step 1 stops if the namespace exists.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and the cluster | Verifies helm, kind and kubectl and that `lab-k8s` exists; checks kube-proxy and CoreDNS; stops if `lab-helm-hooks` is left over; starts `.helm/` afresh |
| 2 | Read the hooks in the chart | The values, every object with its hook annotations, the migrate Job's template |
| 3 | Install, and watch the hooks run in order | Install with `--wait`; the scripts ConfigMap and seed Job are left, the preflight Job is gone; Job events in order; the seed's log, the page and `hooks.log` |
| 4 | See what Helm tracks and what it doesn't | `helm get manifest` (release objects only) versus `helm get hooks`; `helm status` |
| 5 | Run the tests with `helm test` | Both tests pass with `--logs`; scaled to 0 by kubectl, the page test fails (`--filter`) while the release still says deployed; scaled back, it passes |
| 6 | Upgrade with a pre-upgrade migration | `--set schemaVersion=2`: the migrate Job moves the data to schema 2; the page gets a link; tests pass |
| 7 | A failing hook blocks the upgrade | `schemaVersion=3` and a new title: the migrate Job fails, revision 3 is `failed`, the page is unchanged; the Job's log; an upgrade back to 2 works |
| 8 | Wait for a Job in the release with `--wait-for-jobs` | `warmup.enabled=true` with `--wait` returns while the Job runs; with `--wait-for-jobs` it returns after the new Job completed; the times are printed |
| 9 | Uninstall, and keep the PVC | The goodbye hook runs; the PVC is kept, the hook objects and test pods stay, the release Secrets are gone |
| 10 | Install again: the data is still there | The kept PVC is adopted; the seed keeps the page; `hooks.log` has the whole history; tests pass with `schemaVersion=2` |
| 11 | Uninstall without hooks | `--no-hooks`: no goodbye; the PVC is kept again |
| 12 | Clean up | Uninstalls `lab-notes` with `--no-hooks` if present, deletes the namespace by label (with the PVC), deletes `.helm/` |

## Running the commands by hand

```bash
export HELM_CONFIG_HOME=$PWD/.helm/config HELM_CACHE_HOME=$PWD/.helm/cache HELM_DATA_HOME=$PWD/.helm/data
helm template lab-notes chart | grep -E '^kind:|^  name:|helm.sh/hook'
kubectl --context kind-lab-k8s apply -f namespace.yaml
helm --kube-context kind-lab-k8s -n lab-helm-hooks install lab-notes chart --wait
kubectl --context kind-lab-k8s -n lab-helm-hooks get configmaps,jobs,pods,pvc
kubectl --context kind-lab-k8s -n lab-helm-hooks exec deploy/lab-notes -- wget -qO- http://localhost/hooks.log
helm --kube-context kind-lab-k8s -n lab-helm-hooks get hooks lab-notes
helm --kube-context kind-lab-k8s -n lab-helm-hooks test lab-notes --logs
helm --kube-context kind-lab-k8s -n lab-helm-hooks upgrade lab-notes chart --set schemaVersion=2 --wait
helm --kube-context kind-lab-k8s -n lab-helm-hooks upgrade lab-notes chart --set schemaVersion=3 --wait   # fails
kubectl --context kind-lab-k8s -n lab-helm-hooks logs job/lab-notes-migrate
helm --kube-context kind-lab-k8s -n lab-helm-hooks history lab-notes
helm --kube-context kind-lab-k8s -n lab-helm-hooks uninstall lab-notes          # keeps lab-notes-data
kubectl --context kind-lab-k8s delete ns -l lab=helm-hooks-tests
rm -rf .helm
```

## You've got it when

You can put work at the right point of a release (before or after the objects, on install, upgrade or delete), order hooks with weights, and choose a delete policy. You can explain why a failing hook blocks an upgrade and how to read and fix it, what `helm test` checks and what its result changes, and why hooks and kept objects outlive `helm uninstall`.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../../kubernetes/cluster-setup/run.sh` first.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** see the Troubleshooting section of [`cluster-setup`](../../kubernetes/cluster-setup/README.md).
- **Step 1 stops with "Namespace lab-helm-hooks already exists":** expected after a full run (the PVC is kept) or an unfinished one. Run `./run.sh cleanup`, then `./run.sh`.
- **`pre-upgrade hooks failed: ... job lab-notes-migrate failed`:** expected in Step 7. Read `kubectl logs job/lab-notes-migrate`, fix the values or the migration, and upgrade again; the next upgrade replaces the failed Job.
- **An install or upgrade hangs for minutes, then fails with a timeout:** a hook Job's pod can't start (`ImagePullBackOff`, PVC not bound). `kubectl get jobs,pods` and `kubectl describe pod` in the namespace show why; `--timeout` bounds the wait for each hook.
- **`helm uninstall` hangs on the pre-delete hook:** the goodbye Job can't run (for example the PVC is gone). Use `helm uninstall --no-hooks`, as cleanup does.
- **The schema test fails after a fresh install:** the data on a kept PVC is newer than `schemaVersion`. post-install doesn't migrate; install with `--set schemaVersion=2`, or delete the PVC for a fresh start.
- **`invalid ownership metadata` for `lab-notes-data`:** a release with another name or in another namespace tried to take the kept PVC. Use the same release name, or delete the PVC.
- **Step 8 shows about the same time for both upgrades:** your Helm's `--wait` already waits for Jobs to complete. The difference was described for Helm 4.3; check `helm upgrade --help` for `--wait-for-jobs`.
- **`ImagePullBackOff`:** the node can't reach Docker Hub. Check `docker pull busybox:1.37` on the host.
