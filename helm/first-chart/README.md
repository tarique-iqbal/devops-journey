# First chart

Write a chart from scratch and take it all the way to a package. You'll see what `helm create` generates, read a small hand-written chart file by file, lint it (and a broken copy), render it, validate it against the API server, install it, change it and upgrade to the new chart version, and package it. It is lab 5 of the Helm labs, after [`upgrades-rollbacks`](../upgrades-rollbacks/), and uses the kind cluster from the Kubernetes lab [`cluster-setup`](../../kubernetes/cluster-setup/).

The chart `lab-site` in [`chart/`](chart/) runs two nginx pods serving a page whose title and bullet list come from values. It is cut down from what `helm create` writes, keeping the conventions (helpers, standard labels, NOTES.txt) and dropping the parts it doesn't use.

## What you learn

- What `helm create` writes, and which parts a small chart needs
- Every file of a chart: `Chart.yaml`, `values.yaml`, `templates/`, `_helpers.tpl`, `NOTES.txt`, `.helmignore`
- `version` versus `appVersion`, and what `kubeVersion` enforces
- How named templates give every object the same name and labels, and why selector labels must never change
- The checks before an install: `helm lint`, `helm template`, `helm install --dry-run=server`
- How a chart change becomes an upgrade, and how `helm package` builds the archive

## Key concepts

- **Chart layout:** `Chart.yaml` (identity), `values.yaml` (defaults, the chart's interface), `templates/` (one or more objects per file, rendered in a fixed order by kind), `charts/` (dependencies, Helm lab 7), `.helmignore`, and optionally `values.schema.json` (Helm lab 3), `README.md`, `crds/` (Helm lab 12).
- **`Chart.yaml`:** `apiVersion: v2` (the format for Helm 3 and 4), `name`, `version` (the chart's SemVer, bumped on every change), `appVersion` (the app's version; informational, often the default image tag), `type` (`application` or `library`), `kubeVersion` (a SemVer range the cluster must match), and metadata (`description`, `keywords`, `maintainers`, `icon`, `home`, `sources`).
- **Named templates:** `define "lab-site.fullname"` in `_helpers.tpl`, used with `include "lab-site.fullname" .`. Files starting with `_` produce no object. Prefix every name with the chart name: named templates are global across a chart and its subcharts.
- **fullname:** the name for every object. `helm create`'s rule, kept here: the release name if it already contains the chart name, else `<release>-<chart>`, cut to 63 characters. Two releases in a namespace never collide.
- **Standard labels:** `app.kubernetes.io/name`, `instance`, `version`, `managed-by` and `helm.sh/chart`. Only `name` and `instance` go in selectors: a Deployment's selector is immutable, so a selector label that changes with the chart or app version would break every upgrade.
- **`NOTES.txt`:** a template in `templates/` printed after install and upgrade, usually saying how to reach the app.
- **`.helmignore`:** patterns (`.gitignore` syntax) that `helm package` leaves out of the archive.
- **`helm lint`:** checks `Chart.yaml`, parses and renders every template with the default values, and checks that the output is YAML. `--strict` fails on warnings too.
- **`helm template` versus `--dry-run=server`:** `helm template` renders offline and can't know what the API server will reject. `helm install --dry-run=server` sends every object to the API server as a dry run: validated against the real schemas and admission, nothing stored, no release.
- **Package:** `helm package` writes `<name>-<version>.tgz`, the unit repositories and registries store. `--version` and `--app-version` override `Chart.yaml` for one package.

## Prerequisites

- The cluster from [`cluster-setup`](../../kubernetes/cluster-setup/) (`lab-k8s`, Kubernetes 1.29 or later), running
- `helm` (v4; checked with v4.3.3), `kind` and `kubectl`
- Internet access from Docker on the first run, to pull `nginx:1.27-alpine`

## Safety

Everything runs in the namespace `lab-helm-first-chart` (label `lab=helm-first-chart`) as the release `lab-site`. The chart in `chart/` is never modified: the scaffold, the broken copy, the version 0.2.0 copy and the packages are all written to `.helm/`, which Step 1 empties and cleanup deletes. `./run.sh cleanup` uninstalls `lab-site` by name and deletes the namespace by its label. Every helm command that talks to the cluster passes `--kube-context kind-lab-k8s` and every kubectl command `--context kind-lab-k8s`, and the lab's Helm home is `.helm/`, so your own Helm setup is untouched. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`namespace.yaml`](namespace.yaml) | The namespace `lab-helm-first-chart`, labeled `lab=helm-first-chart` |
| [`chart/Chart.yaml`](chart/Chart.yaml) | `lab-site` 0.1.0, appVersion `1.27-alpine`, `kubeVersion: >=1.29.0-0`, keywords, a maintainer, an icon |
| [`chart/values.yaml`](chart/values.yaml) | `replicaCount` (2), `image` (tag defaults to appVersion), `site.title` and `site.items`, `service`, `resources` |
| [`chart/templates/_helpers.tpl`](chart/templates/_helpers.tpl) | Named templates: `name`, `fullname`, `chart`, `selectorLabels`, `labels` |
| [`chart/templates/configmap.yaml`](chart/templates/configmap.yaml) | The page, with a `range` over `site.items` |
| [`chart/templates/deployment.yaml`](chart/templates/deployment.yaml) | nginx with the page mounted, a readiness probe, resources from values, a checksum annotation |
| [`chart/templates/service.yaml`](chart/templates/service.yaml) | The Service on `service.port` |
| [`chart/templates/NOTES.txt`](chart/templates/NOTES.txt) | How to read the page after install |
| [`chart/.helmignore`](chart/.helmignore) | Editor and VCS leftovers, `*.bak` |
| `.helm/` | Created by the script, git-ignored: the lab's Helm home, `scaffold/` (from `helm create`), `broken/`, `v2/` (the 0.2.0 copy) and `dist/` (packages) |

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
| 1 | Check the tools and the cluster | Verifies helm, kind and kubectl and that `lab-k8s` exists; checks kube-proxy and CoreDNS; stops if `lab-site` is left over; empties `.helm/` |
| 2 | See what `helm create` generates | `helm create` into `.helm/scaffold/`; its files, `Chart.yaml`, and the objects it renders |
| 3 | Read the lab's chart | Its files, `Chart.yaml`, `values.yaml`, `_helpers.tpl`, the ConfigMap and Deployment templates |
| 4 | Lint and render the chart | `lint --strict`; a copy missing `}}` fails lint; `helm template`; names for release `team-a`; `--kube-version 1.27.0` refused |
| 5 | Check the chart against the API server | Applies `namespace.yaml`; `install --dry-run=server`; no release recorded |
| 6 | Install the chart | `helm install lab-site`; the objects with their labels; the page |
| 7 | Change the chart and upgrade | A copy with version 0.2.0 and a new line in the page; `diff`, `lint`, `upgrade`; history shows both chart versions |
| 8 | Package the chart | `helm package` of the copy (a `notes.bak` stays out); `--version 0.1.1`; `helm show chart` on a `.tgz` |
| 9 | Uninstall the release | `helm uninstall lab-site` |
| 10 | Clean up | Uninstalls `lab-site` if present, deletes the namespace by label, deletes `.helm/` |

## Running the commands by hand

```bash
export HELM_CONFIG_HOME=$PWD/.helm/config HELM_CACHE_HOME=$PWD/.helm/cache HELM_DATA_HOME=$PWD/.helm/data
alias h='helm --kube-context kind-lab-k8s -n lab-helm-first-chart'
helm create .helm/scaffold/lab-site                    # compare with chart/
helm lint chart --strict
helm template lab-site chart
helm template team-a chart | grep name:
helm template lab-site chart --kube-version 1.27.0     # refused by kubeVersion
kubectl --context kind-lab-k8s apply -f namespace.yaml
h install lab-site chart --dry-run=server
h install lab-site chart --wait
kubectl --context kind-lab-k8s -n lab-helm-first-chart exec deploy/lab-site -- wget -qO- http://lab-site
# edit the chart, bump version in Chart.yaml, then:
h upgrade lab-site chart --wait
h history lab-site
helm package chart -d .helm/dist
tar tzf .helm/dist/lab-site-0.1.0.tgz
h uninstall lab-site
kubectl --context kind-lab-k8s delete ns -l lab=helm-first-chart
rm -rf .helm
```

## You've got it when

You can write a chart from an empty directory: `Chart.yaml` with the right versions, a commented `values.yaml`, templates that take names and labels from helpers, and notes. You can say what each check (`lint`, `template`, `--dry-run=server`) catches that the one before it doesn't, why selector labels must stay stable, and what goes into a packaged chart.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../../kubernetes/cluster-setup/run.sh` first.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** see the Troubleshooting section of [`cluster-setup`](../../kubernetes/cluster-setup/README.md).
- **Step 1 stops with "Release lab-site already exists":** an earlier run stopped part way. Run `./run.sh cleanup`, then `./run.sh`.
- **`parse error at (lab-site/templates/configmap.yaml:12): unexpected "<" in operand`:** expected in Step 4 for the broken copy: an action `{{ ... }}` was never closed, so the template parser read on into the HTML.
- **`chart requires kubeVersion: >=1.29.0-0 which is incompatible with Kubernetes v1.27.0`:** expected in Step 4. On a real cluster it means the cluster is older than the chart supports.
- **`error converting YAML to JSON` or `mapping values are not allowed in this context`:** a template rendered invalid YAML, usually wrong indentation around an `include` or `toYaml`. `helm template --debug` prints the broken output; check the number after `nindent`.
- **`spec.selector: Invalid value: ... field is immutable` on upgrade:** a label used in the selector changed between chart versions. Keep selector labels to `name` and `instance`.
- **`namespaces "lab-helm-first-chart" not found` in Step 5:** the dry run needs the namespace; Step 5 applies `namespace.yaml` first.
- **`ImagePullBackOff`:** Docker on the host can't reach Docker Hub. Check `docker pull nginx:1.27-alpine`.
