# Helm setup

Find out what Helm is, where it keeps its state and what a release really is. You'll give the lab its own Helm home, render a tiny chart without a cluster, install it, find the Secret that records the release and decode it by hand, upgrade it to a second revision, and uninstall it with and without its history. It is lab 1 of the Helm labs and uses the kind cluster from the Kubernetes lab [`cluster-setup`](../../kubernetes/cluster-setup/).

## What you learn

- What Helm does: render templates with values, apply the result, and record it as a release
- Where Helm keeps things on your machine (config, cache, data) and how to point it somewhere else
- What a chart is made of, and how `helm template` renders it without a cluster
- What a release and a revision are, and how one chart can be installed many times
- How Helm marks the objects it owns, and that Helm 4 applies them with server-side apply
- Where a release is stored (a Secret per revision in the release's namespace), and what's inside it
- What `helm get`, `helm history` and `helm uninstall --keep-history` read and change

## Key concepts

- **Helm:** a package manager for Kubernetes. It's only a client: it renders a chart's templates with your values into plain manifests, sends them to the API server with your kubeconfig (like kubectl), and records what it did. Helm 2 had an in-cluster server called Tiller; it was removed in Helm 3 (2019), and Helm 4 (2025) keeps the same model.
- **Chart:** a directory (or a `.tgz` of one) with `Chart.yaml` (name, `version` of the chart, `appVersion` of the app it deploys), `values.yaml` (the defaults) and `templates/` (manifests with `{{ }}` placeholders). `NOTES.txt` in `templates/` is printed after an install.
- **Values:** the settings a chart exposes. Defaults come from `values.yaml`; `--set key=value` and `-f file.yaml` override them (lab 3). `--set` splits on commas, so a value with a comma needs quoting with `\,` or `--set-string`/`-f`.
- **Rendering:** filling in the templates from the values and the built-in objects (`.Release.Name`, `.Release.Namespace`, `.Release.Revision`, `.Chart.Name`, `.Chart.Version`). `helm template` does only this, on your machine.
- **Release:** one installation of a chart, with a name, in a namespace. The same chart installed twice is two releases. Release names are unique per namespace.
- **Revision:** every install, upgrade or rollback of a release adds a numbered revision. The newest successful one is `deployed`, earlier ones `superseded`; failed ones are `failed`.
- **Release record:** each revision is stored as a Secret `sh.helm.release.v1.<release>.v<revision>` of type `helm.sh/release.v1` in the release's namespace, labeled `owner=helm`, `name`, `status` and `version`. Its `release` key is the release as JSON, gzipped and base64-encoded (and base64-encoded again by the Secret). It holds the chart, the values you passed, the rendered manifest, the notes and the status. Anyone who can read Secrets in that namespace can read it, including any Secret the chart rendered.
- **Ownership markers:** Helm labels each object `app.kubernetes.io/managed-by=Helm` and annotates it with `meta.helm.sh/release-name` and `meta.helm.sh/release-namespace`. An install refuses to take over an existing object without them (Helm lab 12).
- **Server-side apply:** Helm 4 applies objects with server-side apply by default; the API server records `helm` as the field manager of the fields it set. Helm 3 used a client-side three-way merge instead.
- **Helm home:** `helm env` shows the three local directories: config (`repositories.yaml`, registry logins), cache (downloaded charts, repository indexes) and data (plugins). `HELM_CONFIG_HOME`, `HELM_CACHE_HOME` and `HELM_DATA_HOME` move them. None of them describes what's installed: that lives in the cluster.
- **Kube context:** `--kube-context` picks the kubeconfig context, like kubectl's `--context`. Without it, Helm uses your current context, which may be another cluster.

## Prerequisites

- The cluster from [`cluster-setup`](../../kubernetes/cluster-setup/) (`lab-k8s`), running
- `helm` (v4; checked with v4.3.3), `kind`, `kubectl` and `jq`
- Internet access from Docker on the first run, to pull `nginx:1.27-alpine`

## Safety

Everything runs in the namespace `lab-helm-setup` (label `lab=helm-setup`) as the release `lab-hello`. `./run.sh cleanup` uninstalls `lab-hello` by name, deletes the namespace by its label and deletes `.helm/`. Every helm command passes `--kube-context kind-lab-k8s` and every kubectl command `--context kind-lab-k8s`, so nothing acts on another cluster. The script exports `HELM_CONFIG_HOME`, `HELM_CACHE_HOME` and `HELM_DATA_HOME` pointing into `.helm/` in this directory, so your own repositories, registry logins, plugins and cache are never read or changed. `helm list -A` in Step 5 may show releases from the Kubernetes labs; they're only listed. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`namespace.yaml`](namespace.yaml) | The namespace `lab-helm-setup`, labeled `lab=helm-setup` |
| [`chart/Chart.yaml`](chart/Chart.yaml) | The chart `lab-hello`, version 0.1.0, appVersion 1.27 |
| [`chart/values.yaml`](chart/values.yaml) | Defaults: `message`, `replicas` (1), `image` (`nginx:1.27-alpine`) |
| [`chart/templates/`](chart/templates/) | A ConfigMap holding `index.html` (the message, release name and revision), an nginx Deployment serving it, a Service, and `NOTES.txt` |
| `.helm/` | Created by the script, git-ignored: the lab's Helm home and the decoded release record `release-v1.json` |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # uninstall the release, delete the namespace and .helm/
```

## Steps

`./run.sh` runs steps 1-9. Step 10 runs only with `./run.sh cleanup`. Step 9 removes the release, so the script can be re-run straight away; after an unfinished run, Step 1 stops and asks for `./run.sh cleanup` first.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and the cluster | Verifies helm, kind, kubectl and jq and that `lab-k8s` exists; `helm version`; checks kube-proxy and CoreDNS; stops if `lab-hello` is left over |
| 2 | Give the lab its own Helm home | Creates `.helm/`; `helm env` shows the three directories there; no repositories, no plugins |
| 3 | Look at the chart and render it | Lists and prints the chart, `helm lint`, `helm template` (no cluster needed), and once more with `--set message=...` and `--show-only` |
| 4 | Install the chart as the release `lab-hello` | Applies `namespace.yaml`; `helm install --wait`; `helm list`, `helm status` (with the notes); the objects; the page through the Service |
| 5 | See what Helm added to the objects | The `managed-by` label and `meta.helm.sh/*` annotations; field manager `helm` with operation `Apply`; `helm list -A` |
| 6 | Find the release record | The Secret `sh.helm.release.v1.lab-hello.v1`, its labels and type |
| 7 | Decode the release record | `base64 -d \| base64 -d \| gzip -d` into `.helm/release-v1.json`; its keys, the chart, the templates, the values, the manifest with `jq`; then the same through `helm get values` (`--all`) and `helm get metadata` |
| 8 | Upgrade to revision 2 | `helm upgrade --set message=... --set replicas=2`; `helm history`; Secrets v1 (`superseded`) and v2 (`deployed`); values per revision; the new ConfigMap; two pods |
| 9 | Uninstall, keeping the history, then purge it | `uninstall --keep-history`: objects gone, record kept as `uninstalled`, shown by `list --uninstalled` and `history`; a second `uninstall` deletes the records |
| 10 | Clean up | Uninstalls `lab-hello` if present, deletes the namespace by label, deletes `.helm/` |

## Running the commands by hand

```bash
export HELM_CONFIG_HOME=$PWD/.helm/config HELM_CACHE_HOME=$PWD/.helm/cache HELM_DATA_HOME=$PWD/.helm/data
alias h='helm --kube-context kind-lab-k8s -n lab-helm-setup'
alias k='kubectl --context kind-lab-k8s -n lab-helm-setup'
helm env
helm template lab-hello ./chart                      # render only, no cluster
kubectl --context kind-lab-k8s apply -f namespace.yaml
h install lab-hello ./chart --wait
h list; h status lab-hello
k get secrets -l owner=helm --show-labels
k get secret sh.helm.release.v1.lab-hello.v1 -o jsonpath='{.data.release}' | base64 -d | base64 -d | gzip -d | jq '.config, .info.status'
h get values lab-hello --all; h get manifest lab-hello; h get notes lab-hello
h upgrade lab-hello ./chart --set message='Hello again' --set replicas=2 --wait
h history lab-hello
h uninstall lab-hello --keep-history; h list --uninstalled
h uninstall lab-hello                                # purges the kept history
kubectl --context kind-lab-k8s delete ns -l lab=helm-setup
rm -rf .helm
```

## You've got it when

You can say where Helm keeps a release (a Secret per revision in the release's namespace, not on your machine and not in a Helm server), decode one by hand and name what's inside it. You can explain what a revision is and what `deployed`, `superseded` and `uninstalled` mean. You can say why Helm needs no in-cluster component, why every command in these labs names a kube context, and what `helm template` does that `helm install` does too.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../../kubernetes/cluster-setup/run.sh` first.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** see the Troubleshooting section of [`cluster-setup`](../../kubernetes/cluster-setup/README.md): usually another kind cluster is running and the host's inotify limit is too low for both. Restart the pods with `kubectl --context kind-lab-k8s -n kube-system delete pod -l k8s-app=kube-proxy` and `kubectl --context kind-lab-k8s -n kube-system rollout restart deployment/coredns`.
- **Step 1 stops with "Release lab-hello already exists":** an earlier run stopped before Step 9. Run `./run.sh cleanup`, then `./run.sh`.
- **`Error: INSTALLATION FAILED: cannot re-use a name that is still in use`:** the release name is taken in that namespace, possibly by an `uninstalled` release kept with `--keep-history`. `helm list --uninstalled` shows it; `helm uninstall` purges it.
- **`failed parsing --set data: key "..." has no value`:** `--set` split the value at a comma. Escape it (`\,`) or put the value in a file with `-f`.
- **`helm list` shows nothing but the pods are running:** the release is in another namespace. `helm list` only looks in the current one (`-n`, or your context's namespace); use `-A`.
- **`Kubernetes cluster unreachable`:** helm uses your kubeconfig; check `kubectl --context kind-lab-k8s get nodes`.
- **`gzip: stdin: not in gzip format` in Step 7:** one `base64 -d` is missing; the value is encoded twice.
- **The page still shows revision 1 after Step 8:** the kubelet refreshes ConfigMap volumes periodically (up to about a minute). The ConfigMap itself changes at once, which Step 8 prints.
- **`ImagePullBackOff`:** Docker on the host can't reach Docker Hub. Check `docker pull nginx:1.27-alpine`.
