# Chart validation

Catch a broken chart before it reaches a cluster. You'll check one chart at six levels, each catching what the one before let through: the values schema, `helm lint`, the rendered manifests with kubeconform, unit tests with the helm-unittest plugin, and chart-testing's lint and real install on the kind cluster. Each level gets a copy of the chart broken on purpose. It is lab 9 of the Helm labs, after [`hooks-tests`](../hooks-tests/), and uses the kind cluster from the Kubernetes lab [`cluster-setup`](../../kubernetes/cluster-setup/).

## The levels

| Level | Tool | Checks | Broken copy it catches (Step) |
|-------|------|--------|-------------------------------|
| 1 | `values.schema.json` (Helm itself) | Types, ranges, enums, patterns, required and unknown keys in the values | Seven bad `--set` values (3) |
| 2 | `helm lint` (`--strict`) | Chart structure, YAML and template errors, deprecated or removed APIs (warnings) | `old-api`: a `policy/v1beta1` PodDisruptionBudget (4) |
| 3 | kubeconform (container) | Every rendered object against the Kubernetes schemas of the cluster's version; unknown fields | `typo` (an empty port), `field` (`replica:`), `old-api`, a CRD kind without a schema (5) |
| 4 | helm-unittest (plugin) | What the templates render for given values, and what the schema refuses | `changed-default`: `replicaCount` 1 instead of 2 (6) |
| 5 | chart-testing `ct lint` (container) | `Chart.yaml` schema, yamllint on the YAML files, `helm lint` per `ci/` values file | `duplicate-key`: `environment:` twice in `values.yaml` (7) |
| 6 | chart-testing `ct install` (container) | A real install per `ci/` values file, `helm test`, uninstall | (the working chart, twice) (8) |

The broken copies live in `.helm/work/`; `chart/` is never changed.

## What you learn

- How to write a values schema, what it refuses and what it doesn't do (apply defaults)
- What `helm lint` checks, and what `--strict` adds
- Why a chart that lints can still render invalid objects, and how kubeconform finds them, including for CRD kinds
- How to unit test templates with helm-unittest, and how to install a plugin under Helm 4's signature checks
- What chart-testing adds for CI: yamllint, per-values-file linting and a real install with tests

## Key concepts

- **`values.schema.json`:** a JSON Schema for the chart's values, checked against the merged values (defaults, files, `--set`) on `install`, `upgrade`, `template` and `lint`. `additionalProperties: false` turns typos in value names into errors. Errors name the path (`at '/replicaCount': maximum: got 20, want 10`). `--skip-schema-validation` turns it off.
- **Schema defaults aren't applied:** a `default` in the schema is documentation only. Put defaults in `values.yaml` (or use `default` in the template).
- **`helm lint`:** renders the chart with its default values (and any `-f`/`--set`) and reports errors and warnings: missing `Chart.yaml` fields, YAML errors, template errors, deprecated or removed Kubernetes APIs. Warnings don't fail it; `--strict` does. It doesn't validate objects against Kubernetes schemas, and a misspelled value just renders as empty.
- **kubeconform:** validates manifests offline against JSON schemas generated from Kubernetes' OpenAPI, for a given version (`-kubernetes-version`, here the cluster's). `-strict` refuses unknown fields. A removed API has no schema in newer versions ("could not find schema"). CRD kinds need another `-schema-location`, such as the community CRDs catalog, or `-ignore-missing-schemas`.
- **helm-unittest:** a Helm plugin that runs YAML test suites (`tests/*_test.yaml`) against the rendered templates: `set` values, then assert (`equal`, `exists`, `isKind`, `hasDocuments`, `failedTemplate`, snapshots). No cluster needed. Keep `tests/` out of the package with `/tests/` in `.helmignore`: the leading slash matters, or `templates/tests/` goes too.
- **Plugins under Helm 4:** `helm plugin install` verifies a signature for tarballs with a Helm `.prov` file and fails without one; git sources can't be verified. helm-unittest publishes GPG `.asc` files, not `.prov`, so the lab installs its git tag with `--verify=false`, pinned to a version, into the lab's Helm home only.
- **chart-testing (`ct`):** the Helm project's CI tool. `ct lint` validates `Chart.yaml` against a schema, runs yamllint on `Chart.yaml` and the values files (duplicate keys, indentation), and runs `helm lint` once per file in `ci/`. `ct install` installs the chart once per `ci/` values file, runs `helm test`, prints logs on failure and uninstalls. In a repository it tests only changed charts and checks that the chart version was bumped; both need git, so they're off here. Its image bundles Helm 3.
- **`ci/` values files:** extra values sets that `ct` lints and installs, one run each. Once `ci/` exists, the plain defaults are no longer installed on their own, so a `default-values.yaml` of `{}` keeps them covered.
- **Order in a pipeline:** cheapest first. Schema and lint take milliseconds, kubeconform and unit tests seconds, a real install minutes.

## Prerequisites

- The cluster from [`cluster-setup`](../../kubernetes/cluster-setup/) (`lab-k8s`), running
- `helm` (v4; checked with v4.3.3), `kind`, `kubectl`, `docker`, `git` and `curl`
- Internet access: the helm-unittest plugin from GitHub, the images `ghcr.io/yannh/kubeconform:v0.8.0` and `quay.io/helmpack/chart-testing:v3.15.0`, the Kubernetes and CRD schemas from `raw.githubusercontent.com`, `nginx:1.27-alpine` and `busybox:1.37` from Docker Hub

## Safety

The checks in Steps 2-7 run offline (apart from downloads) and change nothing in the cluster. Step 8 creates the namespace `lab-helm-validation` (label `lab=helm-chart-validation`), where chart-testing installs and uninstalls two releases named `lab-catalog-<random>`. Step 8 also writes `.helm/kubeconfig`, a copy of the `kind-lab-k8s` context only (with its admin key, mode 600), for the ct container. `./run.sh cleanup` uninstalls any release left in that namespace, deletes the namespace by its label and deletes `.helm/` (plugin, chart copies, schema cache, kubeconfig). Every helm command that talks to the cluster passes `--kube-context kind-lab-k8s` and every kubectl command `--context kind-lab-k8s`; the plugin goes into the lab's Helm home `.helm/`, not yours. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`namespace.yaml`](namespace.yaml) | The namespace `lab-helm-validation`, labeled `lab=helm-chart-validation` |
| [`chart/values.schema.json`](chart/values.schema.json) | The schema: required keys, types, ranges, enums, a tag pattern, `additionalProperties: false`, a `default` that is never applied |
| [`chart/templates/`](chart/templates/) | ConfigMap page, Deployment, Service, PodDisruptionBudget, optional HTTPRoute, a `helm test` pod |
| [`chart/tests/`](chart/tests/) | helm-unittest suites: deployment, HTTPRoute, schema refusals |
| [`chart/ci/`](chart/ci/) | chart-testing values: `default-values.yaml` (`{}`) and `prod-values.yaml` |
| [`chart/.helmignore`](chart/.helmignore) | Keeps `/tests/` and `/ci/` out of the package (but not `templates/tests/`) |
| `.helm/` | Created by the script, git-ignored: the lab's Helm home, the plugin, `work/` with the broken copies, the schema cache, the kubeconfig |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # delete the namespace and .helm/
```

## Steps

`./run.sh` runs steps 1-8. Step 9 runs only with `./run.sh cleanup`. Step 8 leaves the (empty) namespace, so run `./run.sh cleanup` before running the lab again; Step 1 stops if the namespace exists.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and the cluster | Verifies helm, kind, kubectl, docker, git, curl and that `lab-k8s` exists; checks kube-proxy and CoreDNS; stops if `lab-helm-validation` is left over; reads the cluster's version; starts `.helm/` afresh and copies the chart to `.helm/work/lab-catalog` |
| 2 | Read the chart and its values schema | The chart's files and `values.schema.json` |
| 3 | Level 1, the values schema | Seven bad values refused with their paths; `contact` renders `(none)` despite the schema default; `--skip-schema-validation` |
| 4 | Level 2, helm lint | Lint passes; `old-api` warns, and fails only with `--strict`; `typo` passes even `--strict` and renders an empty port |
| 5 | Level 3, the rendered manifests with kubeconform | The chart is valid; `typo`, `field` and `old-api` aren't; the HTTPRoute fails without and passes with the CRDs catalog |
| 6 | Level 4, unit tests with helm-unittest | Installs the plugin (`--verify=false`, pinned); 9 tests pass; `changed-default` fails one with a diff |
| 7 | Level 5, chart-testing's lint | `ct lint` with both `ci/` files passes; `duplicate-key` passes `helm lint --strict` but fails yamllint |
| 8 | Level 6, chart-testing's install | Creates the namespace and a one-context kubeconfig; `ct install` installs, tests and uninstalls the chart once per `ci/` file |
| 9 | Clean up | Uninstalls any release left in the namespace, deletes the namespace by label, deletes `.helm/` |

## Running the commands by hand

```bash
export HELM_CONFIG_HOME=$PWD/.helm/config HELM_CACHE_HOME=$PWD/.helm/cache HELM_DATA_HOME=$PWD/.helm/data
helm template lab-catalog chart --set environment=test          # refused by the schema
helm lint --strict chart
helm template lab-catalog chart | docker run -i --rm ghcr.io/yannh/kubeconform:v0.8.0 \
  -kubernetes-version 1.36.1 -strict -summary -
helm plugin install https://github.com/helm-unittest/helm-unittest --version v1.3.0 --verify=false
helm unittest chart
docker run --rm -v "$PWD:/charts" -w /charts quay.io/helmpack/chart-testing:v3.15.0 \
  ct lint --charts chart --check-version-increment=false --validate-maintainers=false
kubectl --context kind-lab-k8s apply -f namespace.yaml
kubectl config view --minify --flatten --context kind-lab-k8s > .helm/kubeconfig
docker run --rm --network host -v "$PWD:/charts" -w /charts -v "$PWD/.helm/kubeconfig:/kube/config:ro" \
  -e KUBECONFIG=/kube/config quay.io/helmpack/chart-testing:v3.15.0 \
  ct install --charts chart --namespace lab-helm-validation
kubectl --context kind-lab-k8s delete ns -l lab=helm-chart-validation
rm -rf .helm
```

## You've got it when

You can say which level catches which mistake: a wrong value (schema), a deprecated API (lint with `--strict`), an invalid or unknown field (kubeconform), a template that renders the wrong thing (unit tests), malformed YAML (yamllint in `ct lint`) and a chart that doesn't start or pass its tests (`ct install`). You can write a schema and a unit test for a chart, and run all of it in CI order.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../../kubernetes/cluster-setup/run.sh` first.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** see the Troubleshooting section of [`cluster-setup`](../../kubernetes/cluster-setup/README.md).
- **Step 1 stops with "Namespace lab-helm-validation already exists":** expected after a full run. Run `./run.sh cleanup`, then `./run.sh`.
- **`plugin source does not support verification` or `no provenance file (.prov) found`:** Helm 4's plugin signature check; see Key concepts. Only skip it (`--verify=false`) for a plugin you trust, pinned to a version.
- **`Error: unknown command "unittest"`:** the plugin is installed in another Helm home. The script's `HELM_DATA_HOME` is `.helm/data`; export it when running by hand.
- **kubeconform: `could not find schema for <Kind>`:** a removed API version, a CRD kind (add the CRDs catalog as a `-schema-location`, or `-ignore-missing-schemas`), or a version for which the schema repository has no folder yet (try an older `-kubernetes-version`).
- **kubeconform downloads fail:** it fetches schemas from `raw.githubusercontent.com`; check the host can reach it. Downloaded schemas are cached in `.helm/kubeconform/`.
- **`ct lint`: `could not parse git repository domain for "origin"`:** maintainer validation needs a git remote; the lab passes `--validate-maintainers=false`.
- **`ct install` can't reach the cluster (`connection refused` on 127.0.0.1):** the container needs `--network host`, because kind's API server listens on the host's 127.0.0.1.
- **`ct install` times out:** the pods didn't become ready; ct prints their events and logs. Check `docker pull nginx:1.27-alpine` and `busybox:1.37` on the host.
