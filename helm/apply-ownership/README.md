# Apply and ownership

See how Helm 4 actually changes objects in the cluster, and how it decides which objects are its own. You'll install a release with server-side apply and read the field managers, let other tools change the same objects (one without conflict, one with), adopt an object Helm didn't create, move an object from one release to another without deleting it, upgrade a release that Helm 3 installed, and compare the two ways a chart can ship CRDs. It is lab 12 of the Helm labs, the first of the Advanced phase, after [`app-chart`](../app-chart/), and uses the kind cluster from the Kubernetes lab [`cluster-setup`](../../kubernetes/cluster-setup/).

## What you learn

- How Helm 4 applies (server-side apply, field manager `helm`) and how that differs from Helm 3's three-way merge
- How to read `managedFields`, and what a server-side apply conflict is
- When an upgrade overwrites someone else's change, and what `--force-conflicts` does
- The ownership markers Helm puts on every object, the "invalid ownership metadata" error, and `--take-ownership`
- How to move an object between releases with `helm.sh/resource-policy: keep`
- What happens to a Helm 3 release under Helm 4 (`--server-side=auto`)
- CRDs in `crds/` versus CRDs as templates, and why most charts choose the first

## Key concepts

- **Server-side apply (SSA):** the client sends the fields it wants, with a field manager name; the API server merges them and records, per field, which manager set it (`metadata.managedFields`, operation `Apply`). Fields a manager stops sending are removed only if no one else owns them. Helm 4 installs with SSA by default (`--server-side`, manager `helm`).
- **Helm 3's three-way merge:** client-side. Helm compared the old manifest, the new manifest and the live object and sent a patch (operation `Update`, manager `helm`). Changes made by others to fields in the chart were overwritten on the next upgrade without any warning.
- **Conflicts:** with SSA, applying a different value to a field another manager owns is a conflict. `kubectl patch`, `kubectl edit`, `kubectl scale` and controllers take ownership of what they change. An upgrade then either fails with the conflicting manager and field, or overwrites it if the applier forces; `--force-conflicts` forces and makes `helm` the owner again. Fields Helm doesn't set (a label added by another team, an annotation from a controller) are never touched.
- **`--server-side=auto`:** the default for `upgrade` and `rollback`: use the method the release was last deployed with. A release installed by Helm 3 stays client-side until an upgrade with `--server-side=true`; the first such upgrade may need `--force-conflicts` for the fields the old `Update` entry still holds.
- **Ownership markers:** Helm adds to every object it creates the label `app.kubernetes.io/managed-by: Helm` and the annotations `meta.helm.sh/release-name` and `meta.helm.sh/release-namespace`, whether or not the templates contain them. Before creating an object that already exists, Helm checks these; without them, or naming another release, it stops: `invalid ownership metadata`.
- **`--take-ownership`:** skips that check on `install` or `upgrade` and rewrites the markers: the release adopts the object (and its fields become the chart's). Use it to bring hand-made objects under a release, or to finish a move. It doesn't change field ownership: an object made with `kubectl apply` has its fields owned by `kubectl-client-side-apply`, so Helm's server-side apply stops on a conflict until `--force-conflicts` is added too.
- **Moving an object between releases:** give it `helm.sh/resource-policy: keep` in the old release, drop it there (Helm leaves it in place), then install or upgrade the new release with `--take-ownership`. The object is never deleted, so no Service IP, PVC or data is lost.
- **CRDs in `crds/`:** plain YAML (not templated), created before the templates if missing, then never upgraded and never deleted by Helm. Safe (no release can delete everyone's custom resources), but CRD upgrades become a separate step (`kubectl apply --server-side`, or a dedicated CRD chart). `--skip-crds` leaves them out.
- **CRDs as templates:** ordinary release objects: templated, upgraded, and deleted on uninstall, which deletes every custom resource of that kind in the cluster. A template that creates a custom resource in the same chart as its CRD template usually fails on first install (the kind isn't known yet when the objects are validated).

## Prerequisites

- The cluster from [`cluster-setup`](../../kubernetes/cluster-setup/) (`lab-k8s`), running
- `helm` (v4; checked with v4.3.3), `kind`, `kubectl` and `docker`
- Internet access: `alpine/helm:3.22.2` from Docker Hub and `registry.k8s.io/pause:3.10`

## Safety

Everything namespaced runs in `lab-helm-apply` (label `lab=helm-apply-ownership`), as the releases `lab-ssa`, `lab-adopt`, `lab-mover-a`, `lab-mover-b`, `lab-csa`, `lab-widgets` and `lab-gadgets`. Two cluster-wide CRDs are created, `widgets.lab.example.com` and `gadgets.lab.example.com` (label `lab=helm-apply-ownership`); Step 1 stops if either exists. Step 7 writes `.helm/kubeconfig`, the `kind-lab-k8s` context only (with its admin key, mode 600), for the Helm 3 container. `./run.sh cleanup` uninstalls each release by exact name, deletes the namespace by its label, deletes both CRDs by name and deletes `.helm/`. Every helm command (Helm 4 and the Helm 3 container) passes `--kube-context kind-lab-k8s` and every kubectl command `--context kind-lab-k8s`, and the lab's Helm home is `.helm/`, so your own Helm setup is untouched. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`namespace.yaml`](namespace.yaml) | The namespace `lab-helm-apply`, labeled `lab=helm-apply-ownership` |
| [`chart/`](chart/) | `lab-owned`: `<release>-settings` ConfigMap, `<release>-app` Deployment (pause), and with `shared.enabled` the fixed-name ConfigMap `lab-shared-config` (`shared.keep` adds the keep policy) |
| [`team-label.yaml`](team-label.yaml) | One label for `lab-ssa-app`, applied server-side by the manager `lab-team` |
| [`existing-configmap.yaml`](existing-configmap.yaml) | `lab-adopt-settings`, made with kubectl before the release |
| [`crd-chart/`](crd-chart/) | `lab-widgets`: the CRD `widgets.lab.example.com` in `crds/` and a Widget template |
| [`crd-template-chart/`](crd-template-chart/) | `lab-gadgets`: the CRD `gadgets.lab.example.com` as a template (`priorityColumn` adds a column) |
| [`gadget.yaml`](gadget.yaml) | A Gadget made with kubectl, owned by no release |
| `.helm/` | Created by the script, git-ignored: the lab's Helm home, the edited CRD chart copy, the Helm 3 kubeconfig |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # uninstall the releases, delete the namespace, the CRDs and .helm/
```

## Steps

`./run.sh` runs steps 1-10. Step 11 runs only with `./run.sh cleanup`. The CRD `widgets.lab.example.com` and the namespace stay after Step 10, so run `./run.sh cleanup` before running the lab again; Step 1 stops if they exist.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and the cluster | Verifies helm, kind, kubectl, docker and that `lab-k8s` exists; checks kube-proxy and CoreDNS; stops if the namespace or a CRD is left over; starts `.helm/` afresh |
| 2 | Install with server-side apply, and read the ownership markers | Installs `lab-ssa`; the markers Helm added; managers (`helm Apply`); `helm get metadata` |
| 3 | Another manager adds a field Helm doesn't set | `lab-team` applies a label server-side; an upgrade keeps it |
| 4 | A conflicting change, and `--force-conflicts` | `kubectl patch` sets replicas to 4; the upgrade reports a conflict (or forces); `--force-conflicts` brings 2 back and Helm owns the field again |
| 5 | An object that already exists: refused, then adopted | `lab-adopt` refused (`invalid ownership metadata`); `--take-ownership` alone fails on a conflict with `kubectl-client-side-apply` over `.data.color`; with `--force-conflicts` too it adopts the object; the markers and the chart's data |
| 6 | Move an object from one release to another | `lab-shared-config` from `lab-mover-a` (keep) to `lab-mover-b` (`--take-ownership`), with the same creation time throughout |
| 7 | A release installed by Helm 3, upgraded by Helm 4 | Helm 3.22 installs `lab-csa` (`helm Update`); Helm 4's `auto` upgrade stays client-side; `--server-side=true` switches it (forcing if needed) |
| 8 | CRDs in `crds/`: installed once, never upgraded or deleted | `lab-widgets` creates the CRD; an upgrade with a changed CRD doesn't change it; `kubectl apply --server-side` conflicts with the manager `helm`, and with `--force-conflicts` updates it; uninstall leaves it |
| 9 | CRDs as templates: upgraded, and deleted with the release | `lab-gadgets`' CRD gains a column on upgrade; uninstall deletes it and the hand-made Gadget |
| 10 | Uninstall the remaining releases | The five releases; the shared and adopted ConfigMaps go with their new owners; the widgets CRD remains |
| 11 | Clean up | Uninstalls any release left, deletes the namespace by label and both CRDs by name, deletes `.helm/` |

## Running the commands by hand

```bash
export HELM_CONFIG_HOME=$PWD/.helm/config HELM_CACHE_HOME=$PWD/.helm/cache HELM_DATA_HOME=$PWD/.helm/data
kubectl --context kind-lab-k8s apply -f namespace.yaml
helm --kube-context kind-lab-k8s -n lab-helm-apply install lab-ssa chart --wait
kubectl --context kind-lab-k8s -n lab-helm-apply get deploy lab-ssa-app -o yaml --show-managed-fields | less
kubectl --context kind-lab-k8s -n lab-helm-apply patch deploy lab-ssa-app --type merge -p '{"spec":{"replicas":4}}'
helm --kube-context kind-lab-k8s -n lab-helm-apply upgrade lab-ssa chart --reuse-values        # conflict?
helm --kube-context kind-lab-k8s -n lab-helm-apply upgrade lab-ssa chart --reuse-values --force-conflicts
kubectl --context kind-lab-k8s apply -f existing-configmap.yaml
helm --kube-context kind-lab-k8s -n lab-helm-apply install lab-adopt chart                     # invalid ownership metadata
helm --kube-context kind-lab-k8s -n lab-helm-apply install lab-adopt chart --take-ownership    # conflict with kubectl-client-side-apply
helm --kube-context kind-lab-k8s -n lab-helm-apply upgrade --install lab-adopt chart --take-ownership --force-conflicts
helm --kube-context kind-lab-k8s -n lab-helm-apply install lab-widgets crd-chart
helm --kube-context kind-lab-k8s -n lab-helm-apply uninstall lab-ssa lab-adopt lab-widgets
kubectl --context kind-lab-k8s delete ns -l lab=helm-apply-ownership
kubectl --context kind-lab-k8s delete crd widgets.lab.example.com gadgets.lab.example.com --ignore-not-found
rm -rf .helm
```

## You've got it when

You can read `managedFields` and say who owns which field, predict whether an upgrade will overwrite or refuse someone else's change, and fix it either way. You can fix an "invalid ownership metadata" error, move an object between releases without deleting it, explain what happens to a Helm 3 release under Helm 4, and choose how a chart should ship its CRDs.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../../kubernetes/cluster-setup/run.sh` first.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** see the Troubleshooting section of [`cluster-setup`](../../kubernetes/cluster-setup/README.md).
- **Step 1 stops with "Namespace ... already exists" or "CRD ... already exists":** expected after a full run. Run `./run.sh cleanup`, then `./run.sh`.
- **`Apply failed with 1 conflict: conflict with "kubectl-patch" ... .spec.replicas`:** expected in Step 4. Decide who should own the field: put the value in the chart's values, or `--force-conflicts`, or stop the chart from setting it (for example leave `replicas` out when an autoscaler manages it).
- **`conflict occurred while applying object ... conflict with "kubectl-client-side-apply" using v1: .data.color`:** expected in Step 5 with `--take-ownership` alone: the markers are no longer checked, but kubectl still owns the field. Add `--force-conflicts`.
- **`Apply failed with ... conflict with "helm"` ... `stop managing the field` in Step 8:** expected for the first `kubectl apply --server-side` of the changed CRD: Helm 4 created it with server-side apply, so the manager `helm` owns its fields. The step then applies with `--force-conflicts`.
- **`... exists and cannot be imported into the current release: invalid ownership metadata`:** expected in Steps 5 and 6. The error says which marker is missing or which release owns the object; use `--take-ownership` if the release should own it.
- **`cannot re-use a name that is still in use`:** a refused install left a failed release record. Use `helm upgrade --install`, or `helm uninstall` it first if it owns nothing you need.
- **Helm 3 container: `Kubernetes cluster unreachable` or `connection refused` on 127.0.0.1:** it needs `--network host` and the kubeconfig in `.helm/kubeconfig` (written in Step 7).
- **A changed CRD in `crds/` never reaches the cluster:** by design; apply it with `kubectl apply --server-side -f crds/`.
- **`the server doesn't have a resource type "gadgets"`:** expected at the end of Step 9: the CRD was deleted with `lab-gadgets`.
