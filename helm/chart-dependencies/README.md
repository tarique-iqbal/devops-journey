# Chart dependencies

Build one chart out of others. You'll read an umbrella chart that depends on a local subchart, a library chart and a remote chart used twice under two aliases, fetch its dependencies with `helm dependency update`, rebuild them from `Chart.lock` with `helm dependency build`, pass values down to subcharts (and one back up), switch subcharts on and off with a condition and a tag, and install the whole tree as one release. It is lab 7 of the Helm labs, after [`templating`](../templating/), and uses the kind cluster from the Kubernetes lab [`cluster-setup`](../../kubernetes/cluster-setup/).

## The charts

```
lab-shop  (umbrella, application)
├── lab-common  file://../lab-common     library: named templates only
├── web         file://../web            nginx front page; depends on lab-common itself
│                                        import-values: service -> webService
├── podinfo     oci://ghcr.io/stefanprodan/charts ~7.0.0   alias backend, condition backend.enabled
└── podinfo     oci://ghcr.io/stefanprodan/charts ~7.0.0   alias canary, tag canary (off)
```

`run.sh` copies the three directories to `.helm/work/` and works there, because `helm dependency update` writes `charts/` and `Chart.lock` into the chart it updates.

## What you learn

- How `dependencies` in `Chart.yaml` describe local (`file://`), classic-repository and OCI dependencies, with version ranges
- `helm dependency update` versus `helm dependency build`, and what `charts/` and `Chart.lock` hold
- How values reach a subchart (its own key, `global`) and how `import-values` brings a subchart's values up
- `alias` to use one chart twice, `condition` and `tags` to switch dependencies
- What a library chart is, and why named templates need a chart-name prefix
- That an umbrella chart is still one release

## Key concepts

- **Dependency:** an entry in `Chart.yaml`'s `dependencies`: `name`, `version` (an exact version or a SemVer range: `0.1.x`, `~7.0.0`, `^1.2.0`, `>=1.0 <2.0`), `repository` (`file://<path>`, an `https://` repository URL or `@<repo-name>`, or `oci://<registry>/<path>`), and optionally `alias`, `condition`, `tags`, `import-values`.
- **`charts/`:** the directory Helm actually renders subcharts from: packaged `.tgz` files or unpacked chart directories. A dependency in `Chart.yaml` but not in `charts/` fails the render.
- **`helm dependency update`:** resolves the ranges, downloads and packages every dependency into `charts/`, and writes `Chart.lock` with the exact versions and a digest of the dependency list. Run it when `Chart.yaml`'s dependencies change.
- **`Chart.lock` and `helm dependency build`:** `build` fetches exactly what `Chart.lock` lists, without resolving ranges again, so every machine gets the same versions. Commit `Chart.lock`, not `charts/`. If `Chart.yaml` changed since the lock was written, `build` refuses.
- **Nested dependencies:** a `file://` dependency is packaged as it is on disk, including its `charts/` only if that was built. Update the inner chart first.
- **Subchart values:** a subchart sees only its own block of the parent's values, under its name or alias (`web:`, `backend:`). It can't read the parent's other values.
- **`global`:** values under `global:` are copied into every chart in the tree as `.Values.global`.
- **`import-values`:** the opposite direction: copies a subchart's values into the parent's (here `web`'s `service` becomes `lab-shop`'s `webService`).
- **`alias`:** installs one chart under another name, so it can appear twice. The alias becomes the subchart's `.Chart.Name`, its values key and part of its object names (`lab-shop-backend`, `lab-shop-canary`).
- **`condition` and `tags`:** `condition: backend.enabled` renders the dependency only if that value is true; `tags: [canary]` puts it in a group that `tags.canary` switches. A condition, when its value is set, wins over tags.
- **Library chart:** `type: library`. Only named templates, no objects, can't be installed. Every chart that depends on it can `include` its templates.
- **Named templates are global:** every `define` in the whole tree (parent, subcharts, libraries) shares one namespace, so names are prefixed with the chart name (`lab-common.labels`). It also means a subchart that forgot a dependency can still render inside a parent that brings the same library, and then fail on its own.
- **One release:** an umbrella installs, upgrades, rolls back and uninstalls all its subcharts together, with one history.

## Prerequisites

- The cluster from [`cluster-setup`](../../kubernetes/cluster-setup/) (`lab-k8s`), running
- `helm` (v4; checked with v4.3.3), `kind` and `kubectl`
- Internet access: the podinfo chart and image on `ghcr.io`, `nginx:1.27-alpine` from Docker Hub

## Safety

Everything runs in the namespace `lab-helm-deps` (label `lab=helm-chart-dependencies`) as the release `lab-shop`. The chart directories in the lab are never modified: Step 1 copies them to `.helm/work/`, and `charts/` and `Chart.lock` are written only there. `./run.sh cleanup` uninstalls `lab-shop` by name, deletes the namespace by its label and deletes `.helm/`. Every helm command that talks to the cluster passes `--kube-context kind-lab-k8s` and every kubectl command `--context kind-lab-k8s`, and the lab's Helm home is `.helm/`, so your own Helm setup is untouched. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`namespace.yaml`](namespace.yaml) | The namespace `lab-helm-deps`, labeled `lab=helm-chart-dependencies` |
| [`lab-common/`](lab-common/) | Library chart: `lab-common.fullname`, `lab-common.selectorLabels`, `lab-common.labels` (adds `part-of` from `global.shopName`) |
| [`web/`](web/) | nginx subchart (ConfigMap page, Deployment, Service) using the library; depends on `lab-common` with `file://../lab-common` |
| [`lab-shop/Chart.yaml`](lab-shop/Chart.yaml) | The umbrella's four dependencies, with ranges, an import, two aliases, a condition and a tag |
| [`lab-shop/values.yaml`](lab-shop/values.yaml) | `global.shopName`, `web:`, `backend:` (enabled), `canary:`, `tags.canary: false` |
| [`lab-shop/templates/summary.yaml`](lab-shop/templates/summary.yaml) | The umbrella's own ConfigMap: the shop, the imported web port, which subcharts are on |
| `.helm/` | Created by the script, git-ignored: the lab's Helm home and `work/` with the copies, `charts/` and `Chart.lock` |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # uninstall the release, delete the namespace and .helm/
```

## Steps

`./run.sh` runs steps 1-10. Step 11 runs only with `./run.sh cleanup`. Step 10 removes the release, so the script can be re-run straight away; after an unfinished run, Step 1 stops and asks for `./run.sh cleanup` first.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and the cluster | Verifies helm, kind and kubectl and that `lab-k8s` exists; checks kube-proxy and CoreDNS; stops if `lab-shop` is left over; copies the charts to `.helm/work/` |
| 2 | Read the three charts | `Chart.yaml` and helpers of the library, `web`'s `Chart.yaml`, the umbrella's `Chart.yaml` and values |
| 3 | Try to render without the dependencies | `helm template` fails: missing in `charts/`; `helm dependency list` shows `missing` |
| 4 | Fetch the dependencies with `helm dependency update` | `web` first, then `lab-shop`; `charts/`, `Chart.lock`, `web`'s package with its own `lab-common`; `dependency list` shows `ok` |
| 5 | Rebuild from `Chart.lock` with `helm dependency build` | Deletes `charts/` and rebuilds it; a changed range makes `build` refuse (lock out of sync); changed back, it builds |
| 6 | Pass values to subcharts | `web`'s page with defaults, then with `--set web.title` and `--set global.shopName`; the summary with the imported port; the backend's message |
| 7 | Switch subcharts on and off | Default: `web` and `backend`; with `backend.enabled=false` and `tags.canary=true`: `web` and `canary` |
| 8 | A library chart can't be installed | `helm template` and `helm install --dry-run=client` of `lab-common` are refused |
| 9 | Install the umbrella chart as one release | One release, Deployments and Services of both subcharts, `# Source` lines of the manifest, the page, and the backend reached from the web pod |
| 10 | Uninstall the release | `helm uninstall lab-shop` |
| 11 | Clean up | Uninstalls `lab-shop` if present, deletes the namespace by label, deletes `.helm/` |

## Running the commands by hand

```bash
export HELM_CONFIG_HOME=$PWD/.helm/config HELM_CACHE_HOME=$PWD/.helm/cache HELM_DATA_HOME=$PWD/.helm/data
mkdir -p .helm/work && cp -r lab-common web lab-shop .helm/work/ && cd .helm/work
helm dependency list lab-shop
helm dependency update web
helm dependency update lab-shop
cat lab-shop/Chart.lock
rm -rf lab-shop/charts && helm dependency build lab-shop
helm template lab-shop lab-shop --show-only charts/web/templates/configmap.yaml --set global.shopName='Night Market'
helm template lab-shop lab-shop --set backend.enabled=false --set tags.canary=true | grep -E '^kind|^  name'
helm template lab-common lab-common                     # refused: library chart
kubectl --context kind-lab-k8s apply -f ../../namespace.yaml
helm --kube-context kind-lab-k8s -n lab-helm-deps install lab-shop lab-shop --wait
helm --kube-context kind-lab-k8s -n lab-helm-deps get manifest lab-shop | grep '^# Source'
helm --kube-context kind-lab-k8s -n lab-helm-deps uninstall lab-shop
kubectl --context kind-lab-k8s delete ns -l lab=helm-chart-dependencies
cd ../.. && rm -rf .helm
```

## You've got it when

You can add a dependency to a chart, fetch it, and explain what goes into `charts/` and `Chart.lock` and which of them to commit. You can configure a subchart from the parent's values, share a value with every chart through `global`, use one chart twice, and switch dependencies with conditions and tags. You can say what a library chart is for and why helper names carry the chart's name.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../../kubernetes/cluster-setup/run.sh` first.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** see the Troubleshooting section of [`cluster-setup`](../../kubernetes/cluster-setup/README.md).
- **Step 1 stops with "Release lab-shop already exists":** an earlier run stopped part way. Run `./run.sh cleanup`, then `./run.sh`.
- **`found in Chart.yaml, but missing in charts/ directory`:** expected in Step 3. Run `helm dependency build` (with a `Chart.lock`) or `helm dependency update`.
- **`the lock file (Chart.lock) is out of sync with the dependencies file (Chart.yaml)`:** expected in Step 5. Someone changed the dependencies without updating the lock; run `helm dependency update` and commit the new `Chart.lock`.
- **`directory ../web not found` or `no chart version found for ...`:** a `file://` path is relative to the chart that lists it, and the range must match a version that exists (`helm search repo --versions`, or the tags in the OCI registry).
- **`failed to authorize` pulling from `ghcr.io`:** a stale `helm registry login` in the Helm home in use. The lab's own `.helm/` has none.
- **`no template "lab-common.labels" associated with template "gotpl"`:** the chart using the helper doesn't have the library in its `charts/`. Run `helm dependency update` on that chart.
- **A subchart ignores a value:** it's under the wrong key. Use the subchart's name, or its alias if it has one (`backend:`, not `podinfo:`).
- **`ImagePullBackOff`:** the node can't reach `ghcr.io` or Docker Hub. Check `docker pull ghcr.io/stefanprodan/podinfo:7.0.0` on the host.
