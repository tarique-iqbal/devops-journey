# Helm Labs

Hands-on labs that learn Helm by using it: from installing someone else's chart to writing, testing, publishing, securing and debugging your own. Every lab runs on the local kind cluster from the [Kubernetes labs](../kubernetes/), so nothing here touches a cloud account: no cost and no credentials. The labs use Helm 4 (checked with v4.3.3).

## How the labs use Helm

Helm is only a client. It renders a chart's templates with your values, applies the result to the cluster with your kubeconfig (server-side apply, field manager `helm`), and records each revision as a Secret in the release's namespace. There is no Helm server in the cluster.

```
 your host                                         kind cluster lab-k8s
 ├── chart (templates + values.yaml)               namespace lab-helm-<topic>
 ├── your values (-f, --set)                       ├── the objects the chart renders
 │        │ render                                 └── Secrets sh.helm.release.v1.<release>.v<N>
 │        ▼                                             (one per revision: chart, values, manifest)
 └── helm --kube-context kind-lab-k8s ── apply + record ──▶
      HELM_CONFIG_HOME, HELM_CACHE_HOME, HELM_DATA_HOME = <lab>/.helm/
      (repositories, registry logins, plugins and cache stay inside the lab)
```

Each lab works in its own `lab-helm-<topic>` namespace with releases named `lab-<name>`, and keeps Helm's configuration, cache and plugins in a git-ignored `.helm/` in its own directory. Your own `helm repo list`, registry logins and plugins are never read or changed.

## Labs

Do them in order; each phase builds on the one before.

### Fundamentals

| # | Lab | What you do |
|---|-----|-------------|
| 1 | [`helm-setup`](helm-setup/) | Give Helm its own home, render a tiny chart, install it, decode the release Secret by hand, upgrade, uninstall with and without history |
| 2 | [`using-charts`](using-charts/) | Find and read published charts, install podinfo from an OCI registry and from a classic repository, read back everything Helm knows about a release |
| 3 | [`values-overrides`](values-overrides/) | Stack values files, `--set` and its typed variants, the list and dotted-key traps, `null`, a values schema that refuses mistakes |
| 4 | [`upgrades-rollbacks`](upgrades-rollbacks/) | Which values an upgrade keeps, rollbacks as new revisions, a failed upgrade rolled back by hand and automatically, a release stuck in `pending-upgrade` |
| 5 | [`first-chart`](first-chart/) | Write a chart from scratch: helpers, standard labels, lint, render, server-side dry run, install, upgrade to a new chart version, package |
| 6 | [`templating`](templating/) | Built-in objects, flow control, functions, named templates, whitespace, `.Files` and `tpl`, `lookup`, the checksum that restarts pods on config changes |

### Intermediate

| # | Lab | What you do |
|---|-----|-------------|
| 7 | [`chart-dependencies`](chart-dependencies/) | An umbrella chart with a local subchart, a library chart and a remote chart used twice under aliases; `Chart.lock`, conditions, tags, values passed down and back up |
| 8 | [`hooks-tests`](hooks-tests/) | Hooks before and after install, upgrade and delete; a failing migration hook that stops an upgrade; `helm test`; a PVC kept through `helm uninstall` |
| 9 | [`chart-validation`](chart-validation/) | Six levels of checks, each against a broken copy: schema, `helm lint`, kubeconform, helm-unittest, chart-testing lint and install |
| 10 | [`packaging-repos`](packaging-repos/) | Package and version a chart, publish it to a classic repository and an OCI registry on localhost, install from both, by tag and by digest |
| 11 | [`app-chart`](app-chart/) | The Kubernetes lab 15 app as one umbrella chart: two environments, a generated password that survives upgrades, config changes that restart only their own pods |

### Advanced

| # | Lab | What you do |
|---|-----|-------------|
| 12 | [`apply-ownership`](apply-ownership/) | Server-side apply and field managers, conflicts with kubectl, adopting and moving objects between releases, upgrading a Helm 3 release, two ways to ship CRDs |
| 13 | [`plugins-postrenderers`](plugins-postrenderers/) | Write and sign a CLI plugin, install helm-diff with its signature checked, patch a third-party chart with a kustomize post-renderer |
| 14 | [`environments`](environments/) | Declare dev and staging in one helmfile with layered values and release order; diff, apply, sync, destroy; compare with a plain script |
| 15 | [`chart-security`](chart-security/) | What a release record leaks, secrets kept out of values, secure defaults enforced by schema, policy and Pod Security, charts signed with PGP and cosign |
| 16 | [`troubleshooting`](troubleshooting/) | The debugging tools, then 15 mystery cases from a template error to a stuck release, a conflict and a broken cluster connection |

## Concepts

Each concept is defined in the README of the lab that introduces it. The table says where to read it, and where it comes back.

| Concept | In one line | Defined in | Used again in |
|---------|-------------|------------|---------------|
| Chart, release, revision | A package of templates, one installed copy of it, and each change to that copy | [1](helm-setup/) | all |
| Release record | The Secret per revision holding the chart, values and manifest Helm applied | [1](helm-setup/) | 4, 15, 16 |
| Helm home | Where Helm keeps repositories, logins, plugins and cache (`HELM_*_HOME`) | [1](helm-setup/) | 2, 10, 13 |
| Classic repository, OCI registry | The two ways charts are published, and how to pin them | [2](using-charts/) | 7, 10, 13, 14 |
| Values and their precedence | Chart defaults, then files left to right, then `--set` | [3](values-overrides/) | 4, 7, 11, 14 |
| Values schema | `values.schema.json`: types and rules checked before rendering | [3](values-overrides/) | 9, 15 |
| Upgrade, rollback, release status | Changing a release, going back, and recovering a failed or pending one | [4](upgrades-rollbacks/) | 8, 12, 16 |
| Chart structure, versions, packaging | `Chart.yaml` (`version`, `appVersion`, `kubeVersion`), templates, `.tgz` packages | [5](first-chart/) | 9, 10 |
| Templates, named templates, functions | Go templates with Sprig: how text becomes manifests | [6](templating/) | 7, 11, 16 |
| `lookup`, checksum annotation | Reading the live cluster at render time, rolling pods when config changes | [6](templating/) | 11 |
| Dependencies, library charts, umbrella charts | Charts built from other charts, with values flowing between them | [7](chart-dependencies/) | 11 |
| Hooks, `helm test` | Work at fixed points of a release, and checks after it's installed | [8](hooks-tests/) | 11, 16 |
| Linting, unit tests, chart-testing | Catching broken charts before they reach a cluster | [9](chart-validation/) | |
| Digests, provenance | Installing exactly the chart that was published | [10](packaging-repos/) | 13, 15 |
| Server-side apply, field managers, ownership | How Helm 4 changes objects and decides which are its own | [12](apply-ownership/) | 16 |
| CRDs in charts | `crds/` (installed once, never upgraded) versus templates | [12](apply-ownership/) | 16 |
| Plugins, post-renderers | Extending Helm, and patching rendered manifests without editing the chart | [13](plugins-postrenderers/) | |
| helmfile, environments | Many releases and environments declared in one file | [14](environments/) | |
| Chart security, signing | Secrets in release records, secure defaults, PGP and cosign signatures | [15](chart-security/) | |
| Debugging releases | Going from a Helm error to the template, values, release or cluster cause | [16](troubleshooting/) | |

The Kubernetes labs are the prerequisite: Helm renders and applies the same objects they teach (Deployments, Services, ConfigMaps, Secrets, PVCs, CRDs), and lab 11 packages the app of Kubernetes lab 15.

## Using a lab

Each lab directory has a `run.sh`, a `README.md` and the charts and files it uses. From inside a lab directory:

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # remove everything the lab created
```

Lab 16 adds `list`, `break <n>`, `random`, `hint`, `check` and `fix` for its cases. Every command is printed before it runs, so you can copy it and try it by hand; each README also lists the commands to type yourself. To run helm by hand against a lab's Helm home, export its three `HELM_*_HOME` variables first (lab 16 writes them to `.helm/env` for `source`). Run a lab's cleanup before the next lab.

## Requirements

- The kind cluster `lab-k8s` from Kubernetes lab 1 ([`cluster-setup`](../kubernetes/cluster-setup/)), running
- `helm` v4 (checked with v4.3.3), `kind` and `kubectl`
- `jq` for labs 1, 2, 4, 15 and 16
- `docker` for labs 9, 10, 12, 14 and 15, which run tools or servers as containers (kubeconform, chart-testing, nginx, a registry, Helm 3, helmfile, conftest, cosign)
- `curl` for labs 9, 10, 13 and 15; `gpg` for labs 13 and 15; `git` for lab 9; `ss` for labs 10 and 15
- Free ports 18080 and 18500 (lab 10) and 18501 (lab 15) on `127.0.0.1`
- Internet access to pull the images, charts and plugins on first use; every image, chart and plugin is pinned to a version

## Safety

- Every helm command passes `--kube-context kind-lab-k8s` and every kubectl command `--context kind-lab-k8s`, so a lab can never act on another cluster. The labs that run Helm or helmfile in a container give it a kubeconfig holding only that context (`.helm/kubeconfig`, mode 600, because it contains the cluster's admin key).
- Each lab exports `HELM_CONFIG_HOME`, `HELM_CACHE_HOME` and `HELM_DATA_HOME` into its own `.helm/` and unsets `HELM_NAMESPACE` and `HELM_KUBECONTEXT`, so repositories, registry logins, plugins and gpg keys never touch your own Helm setup or keyrings.
- Everything a lab creates is named `lab-...` and labeled `lab=helm-<topic>`; cleanup uninstalls its own releases by exact name, deletes its namespace by label and deletes `.helm/`, and is safe to run twice. It never touches the Kubernetes labs' releases (`lab-traefik`, `lab-eg`, `lab-metrics-server`, `lab-vpa`).

Most labs only create objects in their own namespace. These also add something outside it:

| Lab | Outside its namespace | Removed by |
|-----|-----------------------|------------|
| 10 | The containers `lab-helm-chart-server` (nginx, `127.0.0.1:18080`) and `lab-helm-registry` (registry:3, `127.0.0.1:18500`) | `./run.sh cleanup` |
| 12 | The CRDs `widgets.lab.example.com` (from `crds/`, survives `helm uninstall` by design) and `gadgets.lab.example.com` | `./run.sh cleanup` |
| 15 | The container `lab-helm-sec-registry` (registry:3, `127.0.0.1:18501`) | `./run.sh cleanup` |
| 16 | Only while case 12 is broken: the CRD `gizmos.lab.example.com` | `./run.sh break 12` again, or `./run.sh cleanup` |

No lab breaks the shared cluster. Labs 8 and 11 keep PVCs after `helm uninstall` (on purpose), so their Step 1 stops if the namespace is left from an earlier run; cleanup deletes the namespace with the claims.

## Namespaces

| Lab | Namespaces |
|-----|------------|
| 1-6 | `lab-helm-setup`, `lab-helm-charts`, `lab-helm-values`, `lab-helm-upgrades`, `lab-helm-first-chart`, `lab-helm-templating` |
| 7-11 | `lab-helm-deps`, `lab-helm-hooks`, `lab-helm-validation`, `lab-helm-packaging`, `lab-helm-app` |
| 12-13 | `lab-helm-apply`, `lab-helm-plugins` |
| 14 | `lab-helm-env-dev`, `lab-helm-env-staging` |
| 15 | `lab-helm-security` (Pod Security `restricted` enforced) |
| 16 | `lab-helm-trouble`, `lab-helm-trouble-other` |

## When something is off

Step 1 of every lab checks that the cluster exists, and all but labs 3 and 6 also check that kube-proxy and CoreDNS are ready, because without them no Service works. They usually fail after a reboot when a second kind cluster runs next to `lab-k8s` (the kubelets hit the host's inotify limit, `too many open files`). Stop the other cluster, then restart the networking pods:

```bash
kubectl --context kind-lab-k8s -n kube-system delete pod -l k8s-app=kube-proxy
kubectl --context kind-lab-k8s -n kube-system rollout restart deployment/coredns
```

A release stuck in `pending-install` or `pending-upgrade` after an interrupted run is explained in lab 4; when in doubt, run the lab's `./run.sh cleanup` and start again. Each lab's README has a Troubleshooting section for its own steps.
