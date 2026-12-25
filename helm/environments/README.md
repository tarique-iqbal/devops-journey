# Environments

Describe every release of an environment in one file, and keep several environments apart without copying it. You'll use helmfile (run as a container) to declare three releases with pinned charts, their values and their order, deploy them as dev and staging from layered values, preview every change with `diff`, apply only what changed, and compare all that with a plain script of `helm upgrade --install` commands. It is lab 14 of the Helm labs, after [`plugins-postrenderers`](../plugins-postrenderers/), and uses the kind cluster from the Kubernetes lab [`cluster-setup`](../../kubernetes/cluster-setup/).

## What you learn

- How helmfile describes releases declaratively (`helmfile.yaml.gotmpl`: repositories, `helmDefaults`, `releases`)
- Environments and layered state values (common, then the environment's own), and how they reach the charts
- Ordering with `needs`, and pinned chart versions
- `list`, `template`, `diff`, `apply`, `sync` and `destroy`, and the difference between `apply` and `sync`
- Selectors (`-l tier=frontend`) and one-off overrides (`--state-values-set`)
- What a plain script of helm commands lacks, and where GitOps takes over

## Key concepts

- **helmfile:** a tool around helm. One file lists the releases (name, namespace, chart, version, values) and helmfile runs the helm commands that make the cluster match it. It is the usual step between hand-typed helm commands and GitOps.
- **`helmfile.yaml.gotmpl`:** the `.gotmpl` extension turns on Go templating (`.Environment.Name`, `.Values`, `.Release.Name`, sprig functions), and so do `.gotmpl` values files. Braces are executed even inside YAML comments. The `environments:` part comes first and is separated by `---` from the part that uses its values.
- **Environments and state values:** `-e dev` picks the `dev` entry, whose `values:` files are merged in order (`common.yaml`, then `dev.yaml`, later files winning). These are state values for the helmfile's templates, not chart values: here they become each release's namespace and, through `values/*.gotmpl`, the chart values (replicas, log level, color, feature flags). Without `-e`, helmfile uses `default`, which this file doesn't define.
- **`needs`:** `needs: [<namespace>/<release>]` orders the releases: `apply`, `sync` and `destroy` work through them in groups, each group after the one it needs (destroy in reverse). Without needs, releases are deployed in parallel.
- **Pinned versions:** `version: 7.0.0` (from a state value shared by every environment) makes each environment run exactly the chart that was tested; an unpinned chart changes whenever its repository does.
- **`diff`, `apply`, `sync`:** `diff` runs helm-diff for each release. `apply` runs the same diff and upgrades only releases with changes (an unchanged release keeps its revision). `sync` upgrades every selected release regardless (a new revision each time). `destroy` uninstalls them. `--detailed-exitcode` makes `diff` exit 2 when something would change, which is how CI notices drift.
- **Selectors:** each release has labels (its own, plus `name`, `namespace`, `chart`); `-l tier=frontend` limits a command to matching releases. Their needs are left out unless `--include-needs` is given.
- **`--state-values-set`:** overrides a state value for one run. The cluster then differs from the file until the next apply, which puts the file's value back: the file is the source of truth, not the last command.
- **The plain-script alternative:** a script of `helm upgrade --install` commands reaches the same state, but keeps each environment's values in code, has no preview, creates a revision for every release on every run, orders releases only by line order, and needs separate code to remove anything.
- **Where GitOps takes over (not done here):** helmfile still runs when someone runs it. GitOps controllers (Argo CD, Flux) run in the cluster, watch a Git repository and apply it continuously, so a merge is a deployment and drift is corrected without anyone running a command. Many teams keep a helmfile-like layout (charts, versions, per-environment values) and let the controller apply it.

## Prerequisites

- The cluster from [`cluster-setup`](../../kubernetes/cluster-setup/) (`lab-k8s`), running
- `helm` (v4; checked with v4.3.3), `kind`, `kubectl` and `docker`
- Internet access: `ghcr.io/helmfile/helmfile:v1.9.0` (helmfile 1.9.0 with Helm 4.3.3 and helm-diff 3.15.16 inside) and podinfo 7.0.0 from `ghcr.io`

## Safety

Everything runs in the namespaces `lab-helm-env-dev` and `lab-helm-env-staging` (label `lab=helm-environments`), as the releases `lab-settings`, `lab-backend` and `lab-frontend` in each. helmfile runs in a container with the lab directory mounted read-only and a kubeconfig holding only the `kind-lab-k8s` context (`.helm/kubeconfig`, mode 600, it contains the cluster's admin key), and `helmfile.yaml.gotmpl` pins `kubeContext: kind-lab-k8s` as well. `deploy-plain.sh` and every helm command in `run.sh` pass `--kube-context kind-lab-k8s`, every kubectl command `--context kind-lab-k8s`, and the lab's Helm home is `.helm/`, so your own Helm setup is untouched. `./run.sh cleanup` uninstalls the lab's releases by exact name in both namespaces, deletes the namespaces by their label and deletes `.helm/`. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`helmfile.yaml.gotmpl`](helmfile.yaml.gotmpl) | The environments, the defaults (`kubeContext`, `wait`, `historyMax`), the OCI repository and the three releases with their needs |
| [`environments/`](environments/) | State values: `common.yaml` (podinfo version, replicas, color, log level, features), `dev.yaml` and `staging.yaml` (what differs) |
| [`values/`](values/) | Chart values templates: `podinfo.yaml.gotmpl` (both podinfo releases), `settings.yaml.gotmpl` (`lab-settings`) |
| [`charts/lab-settings/`](charts/lab-settings/) | A local chart: a ConfigMap with the environment's name and feature flags |
| [`namespaces.yaml`](namespaces.yaml) | The namespaces `lab-helm-env-dev` and `lab-helm-env-staging`, labeled `lab=helm-environments` |
| [`deploy-plain.sh`](deploy-plain.sh) | The same releases as plain `helm upgrade --install` commands, for comparison (Step 7) |
| `.helm/` | Created by the script, git-ignored: the lab's Helm home and the one-context kubeconfig for the helmfile container |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # uninstall the releases, delete both namespaces and .helm/
```

## Steps

`./run.sh` runs steps 1-8. Step 9 runs only with `./run.sh cleanup`. dev and both namespaces stay after Step 8, so run `./run.sh cleanup` before running the lab again; Step 1 stops if a namespace exists.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and the cluster | Verifies helm, kind, kubectl, docker and that `lab-k8s` exists; checks kube-proxy and CoreDNS; stops if a namespace is left over; starts `.helm/` afresh, writes the kubeconfig, pulls the helmfile image |
| 2 | Read the helmfile | The helmfile, the state values and the values templates; `list` for both environments; the frontend's rendered replicas, log level, color and backend URL in dev and staging |
| 3 | Preview dev, then apply it | Creates the namespaces; `diff` (everything new); `apply` in the order of needs; the frontend echoes through the backend |
| 4 | Apply again, then change one value | A second `apply` changes nothing; `--state-values-set features.newCheckout=false` upgrades only `lab-settings`; a plain `diff` shows the file would undo it |
| 5 | Staging from the same file | `apply -e staging`; the two environments side by side (replicas, ConfigMaps) |
| 6 | Selectors, and sync versus apply | `-l tier=frontend`; `sync` gives staging's frontend a new revision with nothing changed |
| 7 | The same thing as a plain script | `deploy-plain.sh dev`: every release gets a new revision; `diff --detailed-exitcode` then finds no difference |
| 8 | Destroy staging | `destroy -e staging` in reverse order of needs; dev keeps running |
| 9 | Clean up | Uninstalls the lab's releases left in both namespaces, deletes the namespaces by label, deletes `.helm/` |

## Running the commands by hand

```bash
kubectl config view --minify --flatten --context kind-lab-k8s > /tmp/kind-lab-k8s.kubeconfig   # then chmod 600 it
hf() { docker run --rm --network host --user "$(id -u):$(id -g)" -e HOME=/tmp \
  -e HELM_CACHE_HOME=/tmp/cache -e HELM_CONFIG_HOME=/tmp/config \
  -v /tmp/kind-lab-k8s.kubeconfig:/kube/config:ro -e KUBECONFIG=/kube/config \
  -v "$PWD:/work:ro" -w /work ghcr.io/helmfile/helmfile:v1.9.0 helmfile "$@"; }
hf -e dev list
hf -e dev template -l name=lab-frontend
kubectl --context kind-lab-k8s apply -f namespaces.yaml
hf -e dev diff
hf -e dev apply
hf -e staging apply
hf -e staging destroy
hf -e dev destroy
kubectl --context kind-lab-k8s delete ns -l lab=helm-environments
rm /tmp/kind-lab-k8s.kubeconfig
```

## You've got it when

You can describe an environment's releases in one file, add an environment by writing only what differs, preview any change before applying it, explain why `apply` left a release alone and `sync` didn't, and say what a GitOps controller would add.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../../kubernetes/cluster-setup/run.sh` first.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** see the Troubleshooting section of [`cluster-setup`](../../kubernetes/cluster-setup/README.md).
- **Step 1 stops with "Namespace ... already exists":** expected after a full run. Run `./run.sh cleanup`, then `./run.sh`.
- **`map has no entry for key "podinfoVersion"`:** helmfile ran without `-e`, so with the `default` environment, which loads no state values. Pass `-e dev` or `-e staging`.
- **`map has no entry for key ...` pointing at a comment line:** braces in a YAML comment of a `.gotmpl` file are executed; reword the comment.
- **`Kubernetes cluster unreachable` or `connection refused` on 127.0.0.1 from helmfile:** the container needs `--network host` and the kubeconfig `.helm/kubeconfig` (written in Step 1).
- **helmfile complains about a release in `needs`:** a `needs` entry must name a release in the file, written as `<namespace>/<name>` when releases have a namespace.
- **The frontend's echo returns an error:** the backend URL must name the Service; podinfo calls it `<release>-podinfo` unless `fullnameOverride` is set (here it is, to the release name).
