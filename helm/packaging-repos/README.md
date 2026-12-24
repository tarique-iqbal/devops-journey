# Packaging and repositories

Publish a chart, two ways. You'll package a chart with `helm package` and stamp versions on it, serve it from a classic chart repository (an `index.yaml` and the packages on an nginx container), push it to an OCI registry (`registry:3` with a login), and install it from both, from the registry by an exact digest as well. Then you'll see why a tag can't be trusted the way a digest can. It is lab 10 of the Helm labs, after [`chart-validation`](../chart-validation/), and uses the kind cluster from the Kubernetes lab [`cluster-setup`](../../kubernetes/cluster-setup/).

## The setup

```
chart/ --helm package--> .helm/dist/lab-greeter-<version>.tgz
                              |                         |
             cp + helm repo index                  helm push
                              v                         v
  .helm/repo/ (index.yaml + .tgz)          registry:3 (htpasswd login)
  nginx  lab-helm-chart-server             lab-helm-registry
  http://127.0.0.1:18080                   oci://127.0.0.1:18500/charts
                              |                         |
     helm repo add lab-local + install        install --version / @sha256:...
                              v                         v
                lab-greeter-repo   (namespace lab-helm-packaging)   lab-greeter-oci
```

Helm runs on the host, so it pulls the charts from 127.0.0.1; the cluster only pulls the nginx images from Docker Hub.

## What you learn

- What `helm package` produces, and how `--version` and `--app-version` stamp a build
- SemVer for charts: prereleases, build metadata, and which versions `search` and `install` pick
- What a classic repository is (`index.yaml`), and how to publish to one and refresh it
- How an OCI registry stores a chart, `helm registry login`, `push`, `pull` and `show` on `oci://` references
- Installing by version versus by digest, and why only the digest is immutable

## Key concepts

- **Package:** `helm package` writes `<name>-<version>.tgz` (the chart directory, minus `.helmignore` entries). `--version` and `--app-version` override `Chart.yaml` in the package only. Packages aren't reproducible: the archive holds timestamps, so repackaging the same chart gives a different sha256.
- **SemVer:** `MAJOR.MINOR.PATCH`, a prerelease after `-` (`0.3.0-rc.1`) and build metadata after `+` (`0.3.0+build.7`, ignored when comparing). `search`, `install` and `upgrade` without `--version` skip prereleases unless `--devel` is given. `--version` also takes ranges (`~0.2`, `^1.0.0`, `>=0.1 <0.3`). Helm refuses `banana` but also accepts loose forms such as `1.0` or `v0.4.0`; stick to the full form.
- **Classic repository:** any HTTP server with the packages and an `index.yaml` listing every version with its URLs, `created` date and sha256 `digest`. `helm repo index --url <base>` writes it; `--merge` adds new packages and keeps the existing entries. Clients cache the index: `helm repo add` and `helm repo update` fetch it, `helm search repo` reads the cache.
- **OCI registry:** charts are stored as OCI artifacts, like container images: the repository is `<registry>/<path>/<chart name>`, the tag is the version, the manifest has a Helm config (`application/vnd.cncf.helm.config.v1+json`) and one layer, the package (`application/vnd.cncf.helm.chart.content.v1.tar+gzip`), whose digest is the package's sha256, the same value as in a classic index. No index file and no `repo add`: references are used directly (`oci://127.0.0.1:18500/charts/lab-greeter`). Tags can't contain `+`, so Helm pushes `0.3.0+build.7` as `0.3.0_build.7` and turns it back when pulling.
- **Why OCI is the default now:** one registry for images and charts, with the same login, access control, replication and signing (cosign, Helm lab 15); no index file to regenerate and serve; content-addressed digests. Classic repositories still work, and many public charts are published both ways.
- **`helm registry login`:** stores credentials in `registry/config.json` under the Helm config home, base64-encoded, not encrypted (here the lab's `.helm/config`). `--password-stdin` keeps the password out of the shell history and process list. `--plain-http` is needed for a registry without TLS, as here on 127.0.0.1; never for a remote one.
- **Tag versus digest:** a tag is a movable name: anyone with push rights can push another package as `0.2.0`. A digest (`lab-greeter@sha256:...`) names one manifest forever. Install by digest when you need the exact bytes that were reviewed. (Helm 4.3 refuses `chart:0.2.0@sha256:...` with a bogus digest mismatch; use the digest alone.)

## Prerequisites

- The cluster from [`cluster-setup`](../../kubernetes/cluster-setup/) (`lab-k8s`), running
- `helm` (v4; checked with v4.3.3), `kind`, `kubectl`, `docker`, `curl` and `ss`
- Ports 18080 and 18500 free on the host (Step 1 checks)
- Internet access: `nginx:1.27-alpine`, `nginx:1.28-alpine`, `registry:3` and `httpd:2.4-alpine` from Docker Hub

## Safety

Two containers run on the host, labeled `lab=helm-packaging-repos`: `lab-helm-chart-server` (nginx, serving `.helm/repo/` read-only on 127.0.0.1:18080) and `lab-helm-registry` (registry:3 on 127.0.0.1:18500, with a random password in `.helm/auth/`). Neither listens beyond localhost. The releases `lab-greeter-repo` and `lab-greeter-oci` run in the namespace `lab-helm-packaging` (label `lab=helm-packaging-repos`). The repository `lab-local` and the registry login exist only in the lab's Helm home `.helm/`, so your own repositories and logins are untouched. `./run.sh cleanup` uninstalls both releases by name, deletes the namespace by its label, removes both containers by name (the registry's charts go with it) and deletes `.helm/`. Every helm command that talks to the cluster passes `--kube-context kind-lab-k8s` and every kubectl command `--context kind-lab-k8s`. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`namespace.yaml`](namespace.yaml) | The namespace `lab-helm-packaging`, labeled `lab=helm-packaging-repos` |
| [`chart/`](chart/) | `lab-greeter` 0.1.0: a ConfigMap page showing the greeting and the chart's version and appVersion, and an nginx Deployment whose image tag is the appVersion |
| `.helm/` | Created by the script, git-ignored: the lab's Helm home (repository list, registry login), `dist/` packages, `repo/` the classic repository, `auth/` the password and htpasswd, `pulled/`, `work/` |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # uninstall the releases, remove the containers, the namespace and .helm/
```

## Steps

`./run.sh` runs steps 1-9. Step 10 runs only with `./run.sh cleanup`. The containers and the namespace stay after Step 9, so run `./run.sh cleanup` before running the lab again; Step 1 stops if either is left over.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools, the cluster and the ports | Verifies the tools and that `lab-k8s` exists; checks kube-proxy and CoreDNS; stops if the namespace or a container is left over or a port is taken; starts `.helm/` afresh |
| 2 | Package the chart | Packages 0.1.0, 0.2.0 (appVersion `1.28-alpine`) and 0.3.0-rc.1; `banana` refused; the package's contents and stamped `Chart.yaml` |
| 3 | Publish a classic chart repository | 0.1.0 and 0.2.0 plus `index.yaml` served by nginx; `helm repo add lab-local`; `search repo --versions` |
| 4 | Install from the classic repository, then publish a prerelease | Installs 0.1.0; adds 0.3.0-rc.1 with `repo index --merge`; seen only after `repo update` and only with `--devel`; an upgrade without `--version` goes to 0.2.0 |
| 5 | Run an OCI registry and log in | htpasswd for a random password; registry:3; `/v2/` and a push refused without login; `helm registry login --password-stdin` |
| 6 | Push the chart to the registry and read it back | Pushes the three versions; tags and manifest from the registry API; the layer digest equals the package's sha256 and the classic index's digest; `helm show chart` and `helm pull` |
| 7 | Install from the registry, by version and by digest | Installs 0.1.0 by tag, upgrades to 0.2.0 by `@sha256:` |
| 8 | Tags move, digests don't | A changed chart pushed as 0.2.0 again: new digest; render by tag shows the new greeting, by the old digest the old one; `+build.7` pushed as `_build.7` |
| 9 | Uninstall the releases and log out | Both releases gone, `helm registry logout`; the containers stay for exploring |
| 10 | Clean up | Uninstalls both releases if present, deletes the namespace by label, removes both containers, deletes `.helm/` |

## Running the commands by hand

```bash
export HELM_CONFIG_HOME=$PWD/.helm/config HELM_CACHE_HOME=$PWD/.helm/cache HELM_DATA_HOME=$PWD/.helm/data
helm package chart --version 0.2.0 --app-version 1.28-alpine -d .helm/dist
mkdir -p .helm/repo && cp .helm/dist/*.tgz .helm/repo/
helm repo index .helm/repo --url http://127.0.0.1:18080
docker run -d --name lab-helm-chart-server -p 127.0.0.1:18080:80 -v "$PWD/.helm/repo:/usr/share/nginx/html:ro" nginx:1.27-alpine
helm repo add lab-local http://127.0.0.1:18080 && helm search repo lab-local --versions
mkdir -p .helm/auth && docker run --rm httpd:2.4-alpine htpasswd -Bbn lab 'choose-a-password' > .helm/auth/htpasswd
docker run -d --name lab-helm-registry -p 127.0.0.1:18500:5000 -v "$PWD/.helm/auth:/auth:ro" \
  -e REGISTRY_AUTH=htpasswd -e REGISTRY_AUTH_HTPASSWD_REALM=lab -e REGISTRY_AUTH_HTPASSWD_PATH=/auth/htpasswd registry:3
helm registry login 127.0.0.1:18500 --username lab --password-stdin --plain-http
helm push .helm/dist/lab-greeter-0.2.0.tgz oci://127.0.0.1:18500/charts --plain-http   # prints the digest
kubectl --context kind-lab-k8s apply -f namespace.yaml
helm --kube-context kind-lab-k8s -n lab-helm-packaging install lab-greeter-oci \
  oci://127.0.0.1:18500/charts/lab-greeter@sha256:<digest> --plain-http --wait
helm --kube-context kind-lab-k8s -n lab-helm-packaging uninstall lab-greeter-oci
docker rm -f lab-helm-chart-server lab-helm-registry
kubectl --context kind-lab-k8s delete ns -l lab=helm-packaging-repos
rm -rf .helm
```

## You've got it when

You can package a chart with a chosen version, publish it to a classic repository and to an OCI registry, and install it from either. You can say what `index.yaml` holds, how a chart is laid out in a registry, when a prerelease is picked, and why a pipeline should deploy by digest rather than by tag.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../../kubernetes/cluster-setup/run.sh` first.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** see the Troubleshooting section of [`cluster-setup`](../../kubernetes/cluster-setup/README.md).
- **Step 1 stops with "Namespace ... already exists" or "Container ... already exists":** expected after a full run. Run `./run.sh cleanup`, then `./run.sh`.
- **Step 1 stops with "Port 18080 (or 18500) on the host is in use":** another program listens there; `ss -ltnp 'sport = :18080'` shows which. Stop it, or change `SERVER_PORT` / `REGISTRY_PORT` in `run.sh`.
- **`basic credential not found` or `401 Unauthorized` on push or pull:** not logged in to that registry in the Helm home in use. Run `helm registry login` with the same `HELM_CONFIG_HOME`.
- **`http: server gave HTTP response to HTTPS client`:** a call without `--plain-http` to the local registry.
- **`no chart version found for lab-greeter-...` or a new version missing from `search repo`:** the cached index is old; run `helm repo update lab-local`. A prerelease also needs `--devel`.
- **`downloaded content digest mismatched`:** a reference with both a tag and a digest (`:0.2.0@sha256:...`); use the digest alone.
- **`ImagePullBackOff` after the upgrade to 0.2.0:** its image is `nginx:1.28-alpine`; check `docker pull nginx:1.28-alpine` on the host.
