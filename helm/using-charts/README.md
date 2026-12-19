# Using charts

Find, read and install charts other people publish. You'll add a classic chart repository and search it, search Artifact Hub, read a chart's values and templates before installing anything, install the same chart from an OCI registry and from the repository as two releases, pull back everything Helm knows about each one, and let Helm make up a release name. It is lab 2 of the Helm labs, after [`helm-setup`](../helm-setup/), and uses the kind cluster from the Kubernetes lab [`cluster-setup`](../../kubernetes/cluster-setup/).

The chart is [podinfo](https://github.com/stefanprodan/podinfo) 7.0.0: a small, maintained Go web app made for demos, published both as a classic repository and as an OCI artifact.

## What you learn

- The two ways charts are published: classic repositories (`index.yaml`) and OCI registries
- What `helm repo add`, `helm repo update` and `helm search repo` change and read, and what `helm search hub` asks
- How to read a chart before installing it: `helm show chart/values/readme` and `helm pull --untar`
- Why to pin `--version`, and how an OCI chart is addressed
- How one chart becomes several releases, and how a values file changes one of them
- What `helm get values` (with and without `--all`), `manifest`, `notes`, `hooks` and `metadata` return
- What `--generate-name` does, and how to find releases with `--filter` and `-o json`

## Key concepts

- **Classic chart repository:** any web server that serves an `index.yaml` listing every chart and version, plus the `.tgz` packages. `helm repo add <name> <url>` saves the URL under a local name in `repositories.yaml` and downloads the index into the cache; charts are then `<name>/<chart>`. `helm search repo` searches only those cached indexes, so `helm repo update` is needed to see newly published versions.
- **OCI registry:** the same kind of registry that stores container images. A chart is `oci://<registry>/<path>/<chart>` and the version is the tag; no `repo add`, no index, no `search`. Helm prints the digest it pulled. Most projects now publish here, many in both forms.
- **Artifact Hub:** the public catalogue of charts (artifacthub.io). `helm search hub` queries it; it finds charts, it doesn't install them.
- **Chart version and app version:** `version` is the chart's own SemVer and is what `--version` picks; `appVersion` is the version of the app inside (podinfo uses the same number for both, many charts don't).
- **Pinning:** without `--version`, Helm installs the newest version, so two runs a week apart can install different things. Pin it, and for full certainty pin an OCI chart by digest (Helm lab 10).
- **The values are the interface:** a chart's `values.yaml` lists every setting it supports. Read it (`helm show values`) before installing. `values.schema.json`, if present, rejects wrong types (Helm lab 3).
- **Release naming:** objects are usually named from the release name (podinfo uses the release name itself when it contains `podinfo`, otherwise `<release>-podinfo`), which is why one chart can be installed many times in a namespace.
- **Supplied versus computed values:** `helm get values` shows only what you passed (`-f`, `--set`); `--all` adds the chart's defaults, giving the values the templates actually saw.
- **Hooks and tests:** objects with a `helm.sh/hook` annotation aren't part of the normal manifest. Helm creates them at set points (before install, after upgrade, ...) or, for test hooks, only on `helm test`. `helm get hooks` lists them (Helm lab 8).

## Prerequisites

- The cluster from [`cluster-setup`](../../kubernetes/cluster-setup/) (`lab-k8s`), running
- `helm` (v4; checked with v4.3.3), `kind`, `kubectl` and `jq`
- Internet access: the repository on `stefanprodan.github.io`, the chart and image on `ghcr.io` (`ghcr.io/stefanprodan/podinfo:7.0.0`), and Artifact Hub (optional)

## Safety

Everything runs in the namespace `lab-helm-charts` (label `lab=helm-using-charts`), which only this lab uses. The releases are `lab-podinfo`, `lab-podinfo-green` and one `podinfo-<timestamp>` that Step 8 removes again. `./run.sh cleanup` uninstalls every release in that namespace, deletes the namespace by its label and deletes `.helm/`. Every helm command passes `--kube-context kind-lab-k8s` and every kubectl command `--context kind-lab-k8s`. The script exports `HELM_CONFIG_HOME`, `HELM_CACHE_HOME` and `HELM_DATA_HOME` pointing into `.helm/`, so the repository `lab-podinfo` is added there, never to your own `helm repo list`. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`namespace.yaml`](namespace.yaml) | The namespace `lab-helm-charts`, labeled `lab=helm-using-charts` |
| [`values-green.yaml`](values-green.yaml) | Values for `lab-podinfo-green`: 2 replicas, a green color, a message, small resource requests |
| `.helm/` | Created by the script, git-ignored: the lab's Helm home (`repositories.yaml`, the cached index, the OCI chart) and the chart pulled into `.helm/charts/podinfo/` |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # uninstall the releases, delete the namespace and .helm/
```

## Steps

`./run.sh` runs steps 1-9. Step 10 runs only with `./run.sh cleanup`. Step 9 removes the releases, so the script can be re-run straight away; after an unfinished run, Step 1 stops and asks for `./run.sh cleanup` first.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and the cluster | Verifies helm, kind, kubectl and jq and that `lab-k8s` exists; checks kube-proxy and CoreDNS; stops if releases are left in `lab-helm-charts`; creates `.helm/` |
| 2 | Find a chart in a repository and on Artifact Hub | `helm repo add lab-podinfo`; `repositories.yaml` and the cached index; `search repo` (with `--versions`); `search hub podinfo` |
| 3 | Read the chart before installing it | `show chart`; `show values --jsonpath` for `ui` and `image`; the start of the readme; `pull --untar` into `.helm/charts/`; the files that hold hooks |
| 4 | Install from an OCI registry, pinned to a version | Applies `namespace.yaml`; `helm install lab-podinfo oci://ghcr.io/stefanprodan/charts/podinfo --version 7.0.0 --wait`; the objects |
| 5 | Call the app | `curl` to the Service `lab-podinfo:9898` from the pod: `/` and `/version` |
| 6 | Install the same chart again from the classic repository, with a values file | `helm install lab-podinfo-green lab-podinfo/podinfo --version 7.0.0 -f values-green.yaml`; two releases, two Deployments; the green release's answer |
| 7 | Get back everything Helm knows about a release | `get values` (supplied, then `--all` through jq), `get manifest` (kinds and names), `get notes`, `get hooks` (the test pods), `get metadata`, `status`, `list -o json` |
| 8 | Let Helm generate a release name | `install --generate-name`; `list --filter '^podinfo-' -q`; uninstalls it by the found name |
| 9 | Uninstall the releases | `helm uninstall lab-podinfo lab-podinfo-green`; no releases, objects or records left; the repository is still in `.helm/` |
| 10 | Clean up | Uninstalls every release left in `lab-helm-charts`, deletes the namespace by label, deletes `.helm/` |

## Running the commands by hand

```bash
export HELM_CONFIG_HOME=$PWD/.helm/config HELM_CACHE_HOME=$PWD/.helm/cache HELM_DATA_HOME=$PWD/.helm/data
alias h='helm --kube-context kind-lab-k8s -n lab-helm-charts'
helm repo add lab-podinfo https://stefanprodan.github.io/podinfo
helm repo update
helm search repo podinfo --versions
helm search hub podinfo
helm show values lab-podinfo/podinfo --version 7.0.0 | less
helm pull oci://ghcr.io/stefanprodan/charts/podinfo --version 7.0.0 --untar --untardir .helm/charts
kubectl --context kind-lab-k8s apply -f namespace.yaml
h install lab-podinfo oci://ghcr.io/stefanprodan/charts/podinfo --version 7.0.0 --wait
h install lab-podinfo-green lab-podinfo/podinfo --version 7.0.0 -f values-green.yaml --wait
kubectl --context kind-lab-k8s -n lab-helm-charts exec deploy/lab-podinfo-green -- curl -s http://lab-podinfo-green:9898/
h get values lab-podinfo-green; h get values lab-podinfo-green --all
h get manifest lab-podinfo-green; h get hooks lab-podinfo-green
h list -o json | jq '.[].name'
h uninstall lab-podinfo lab-podinfo-green
kubectl --context kind-lab-k8s delete ns -l lab=helm-using-charts
rm -rf .helm
```

## You've got it when

You can find a chart, read its values and templates, and install it at an exact version from either a repository or an OCI registry. You can explain what `helm repo add` and `helm repo update` change on your machine, why `helm search repo` can miss a new version, and why there is no `search` for OCI. You can install one chart twice with different values, and say what `helm get values` returns with and without `--all`.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../../kubernetes/cluster-setup/run.sh` first.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** see the Troubleshooting section of [`cluster-setup`](../../kubernetes/cluster-setup/README.md): usually another kind cluster is running and the host's inotify limit is too low for both.
- **Step 1 stops with "Releases from an earlier run are still in lab-helm-charts":** an earlier run stopped before Step 9. Run `./run.sh cleanup`, then `./run.sh`.
- **`helm search repo` doesn't list a version that exists:** the cached index is old. `helm repo update` downloads it again.
- **`Error: repo lab-podinfo not found`:** the repository was added to another Helm home. Outside the script, export the three `HELM_*_HOME` variables first (see above), or add it again.
- **`helm search hub` fails or hangs:** Artifact Hub is unreachable; the step carries on, the lab doesn't need it.
- **`failed to authorize` or `unauthorized` pulling from `ghcr.io`:** a stale `helm registry login` for ghcr.io. The lab's Helm home has none; outside it, `helm registry logout ghcr.io`.
- **`Error: INSTALLATION FAILED: cannot re-use a name that is still in use`:** the release already exists in that namespace. `helm list --deployed --failed --pending --uninstalled` shows it (Helm 4 has no `--all`).
- **`ImagePullBackOff`:** the node can't reach `ghcr.io`. Check `docker pull ghcr.io/stefanprodan/podinfo:7.0.0` on the host.
- **`curl: (7) Failed to connect` in Step 5:** the pods aren't ready yet or the Service has no endpoints: `kubectl --context kind-lab-k8s -n lab-helm-charts get endpointslices`.
