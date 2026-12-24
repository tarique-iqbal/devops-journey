# App chart

Package a real app. The notes app from the Kubernetes lab [`microservices`](../../kubernetes/microservices/) (an nginx frontend, a Python API and Valkey) becomes one umbrella chart with a subchart per tier. You'll render it, install it as `lab-app-dev` and again as `lab-app-staging` from two values files, test it with `helm test`, and see three things a real app chart has to get right: a generated password that survives upgrades, config changes that restart only the pods that use them, and an HTTPRoute that is added only when the cluster can take it. It is lab 11 of the Helm labs, after [`packaging-repos`](../packaging-repos/), and uses the kind cluster from the Kubernetes lab [`cluster-setup`](../../kubernetes/cluster-setup/).

## The chart

```
lab-app/                    umbrella: values per tier, the HTTPRoute (if the Gateway API exists), the test
└── charts/                 subcharts, unpacked, listed in Chart.yaml without a repository
    ├── frontend/           nginx + files/index.html        -> <release>-frontend
    ├── api/                python + files/app.py           -> <release>-api   (reads Valkey's Secret)
    └── valkey/             StatefulSet + generated Secret  -> <release>-valkey, <release>-valkey-auth
values-dev.yaml             1 pod per tier, "hello from dev", 128Mi
values-staging.yaml         2 frontend and API pods, more memory, "hello from staging", 512Mi
```

| Value | Controls |
|-------|----------|
| `frontend.replicaCount`, `frontend.title` | The frontend Deployment's size; the page's title and heading (rolls only the frontend) |
| `api.replicaCount`, `api.greeting`, `api.resources` | The API Deployment; the greeting in `/api/info` (rolls only the API) |
| `api.valkey.host`, `api.valkey.secretName` | Where the API finds Valkey (empty: this release's `valkey` subchart) |
| `valkey.persistence.size` | The size of Valkey's claim |
| `<tier>.enabled` | Leaves a tier out (the dependency's condition) |
| `route.enabled`, `route.hostname`, `route.gateway.name`/`namespace` | The HTTPRoute and the Gateway it attaches to |

## What you learn

- How to split an app into an umbrella chart and subcharts, and where each value goes
- How subcharts that can't read each other's values still agree on names (the release-name convention)
- A generated Secret that stays the same across upgrades (`lookup`), and why it changes on every offline render
- `checksum/config` annotations that restart only the tier whose config changed
- Rendering an object only if the cluster supports it (`.Capabilities.APIVersions.Has`) and testing that offline with `--api-versions`
- Installing one chart several times from different values files

## Key concepts

- **Umbrella chart with unpacked subcharts:** subchart directories can live directly in `charts/`. Listed in `dependencies` without a `repository`, they need no `helm dependency update` (`helm dependency list` says `unpacked`), and a `condition` per tier still works. Lab 7 fetched packaged subcharts instead; both are common.
- **Names from the release:** every object is `<release>-<tier>`, so `lab-app-dev` and `lab-app-staging` can share a namespace. A subchart sees only its own values, so the API can't read Valkey's; it builds the same names from `.Release.Name` (`<release>-valkey`, `<release>-valkey-auth`), with values to point it elsewhere.
- **A password that stays:** `lookup "v1" "Secret" <namespace> <name>` reads the live object during install and upgrade. If the Secret exists, the template reuses its value; if not, `randAlphaNum` makes one. Without it, every upgrade would generate a new password and Valkey (which read the old one at start) and the API would disagree. `helm template` and `--dry-run=client` don't talk to the cluster, so `lookup` returns nothing there and each render shows a new value.
- **`checksum/config`:** a pod-template annotation holding the hash of the tier's own ConfigMaps (`include ... | sha256sum`). A changed value changes the hash only in that tier's Deployment, so Kubernetes rolls only those pods; Valkey and the other tier keep running.
- **`.Capabilities.APIVersions.Has`:** true if the cluster serves an API (`gateway.networking.k8s.io/v1/HTTPRoute`). Checking it lets the chart install on a cluster without the Gateway API instead of failing with "no matches for kind". Offline Helm knows only the built-in APIs; `--api-versions` adds more for a render.
- **The HTTPRoute attaches to an existing Gateway:** the chart creates none (Gateways usually belong to the cluster team). Kubernetes lab 15's Gateway accepts only routes from its own namespace and for `app.lab.test`, so to try the route, give it a Gateway that allows routes from `lab-helm-app` and set `route.gateway.*`.
- **One chart, many installs:** the chart is the same; the values files differ. `helm get values <release>` shows what each was given, `--all` the merged result.
- **What uninstall leaves:** claims made from a StatefulSet's `volumeClaimTemplates` aren't part of the release and survive `helm uninstall`. A new install with the same name would reuse the data (with a new password, which is fine: Valkey reads it at start).

## Prerequisites

- The cluster from [`cluster-setup`](../../kubernetes/cluster-setup/) (`lab-k8s`), running
- `helm` (v4; checked with v4.3.3), `kind` and `kubectl`
- Internet access: `nginx:1.27-alpine`, `python:3.14-alpine`, `valkey/valkey:9.0-alpine` and `busybox:1.37` from Docker Hub
- Optional: the Gateway API (Kubernetes lab 11 or 15) to see the HTTPRoute installed

## Safety

Everything runs in the namespace `lab-helm-app` (label `lab=helm-app-chart`) as the releases `lab-app-dev` and `lab-app-staging`; nothing cluster-wide is created. Valkey's claims use kind's default StorageClass. The Valkey passwords are random and only ever shown as a hash. `./run.sh cleanup` uninstalls both releases by name, deletes the namespace by its label (with the claims) and deletes `.helm/`. Every helm command that talks to the cluster passes `--kube-context kind-lab-k8s` and every kubectl command `--context kind-lab-k8s`, and the lab's Helm home is `.helm/`, so your own Helm setup is untouched. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`namespace.yaml`](namespace.yaml) | The namespace `lab-helm-app`, labeled `lab=helm-app-chart` |
| [`lab-app/Chart.yaml`](lab-app/Chart.yaml), [`values.yaml`](lab-app/values.yaml) | The umbrella: three dependencies with conditions, values per tier and for the route |
| [`lab-app/templates/`](lab-app/templates/) | The HTTPRoute (only with the Gateway API), the `helm test` pod, NOTES |
| [`lab-app/charts/frontend/`](lab-app/charts/frontend/) | nginx serving `files/index.html` (copy of lab 15's page; the title comes from values) |
| [`lab-app/charts/api/`](lab-app/charts/api/) | `files/app.py` (copy of lab 15's API) in `python:3.14-alpine`, non-root and read-only |
| [`lab-app/charts/valkey/`](lab-app/charts/valkey/) | StatefulSet, headless Service, and the Secret with the `lookup`-kept password |
| [`values-dev.yaml`](values-dev.yaml), [`values-staging.yaml`](values-staging.yaml) | The two installations |
| `.helm/` | Created by the script, git-ignored: the lab's Helm home |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # uninstall both releases, delete the namespace and .helm/
```

## Steps

`./run.sh` runs steps 1-9. Step 10 runs only with `./run.sh cleanup`. Valkey's claims stay after Step 9, so run `./run.sh cleanup` before running the lab again; Step 1 stops if the namespace exists.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and the cluster | Verifies helm, kind and kubectl and that `lab-k8s` exists; checks kube-proxy and CoreDNS; stops if `lab-helm-app` is left over; starts `.helm/` afresh |
| 2 | Read the chart | The files, the umbrella's `Chart.yaml` and dependencies (`unpacked`), the values and both values files |
| 3 | Render it offline | Lint with each values file; the dev objects; no HTTPRoute, then one with `--api-versions`; two renders, two passwords |
| 4 | Install the dev release and use the app | Installs `lab-app-dev`; says whether the HTTPRoute is in it; the page heading, `/api/info`, a note written and read |
| 5 | Test the release with `helm test` | The test pod checks page, API and notes |
| 6 | Install the same chart again as staging | Installs `lab-app-staging`; both releases side by side; staging's own greeting and empty notes; `get values` of each; its test |
| 7 | Upgrade: the password and the data stay | The password's hash before and after an upgrade is the same; dev's notes are still there |
| 8 | A config change rolls only the pods that use it | A new greeting replaces only the API pods; a new title only the frontend pods; the history |
| 9 | Uninstall both releases | Everything goes but Valkey's two claims |
| 10 | Clean up | Uninstalls both releases if present, deletes the namespace by label, deletes `.helm/` |

## Running the commands by hand

```bash
export HELM_CONFIG_HOME=$PWD/.helm/config HELM_CACHE_HOME=$PWD/.helm/cache HELM_DATA_HOME=$PWD/.helm/data
helm dependency list lab-app
helm template lab-app-dev lab-app -f values-dev.yaml --show-only templates/httproute.yaml \
  --api-versions gateway.networking.k8s.io/v1/HTTPRoute
kubectl --context kind-lab-k8s apply -f namespace.yaml
helm --kube-context kind-lab-k8s -n lab-helm-app install lab-app-dev lab-app -f values-dev.yaml --wait
helm --kube-context kind-lab-k8s -n lab-helm-app install lab-app-staging lab-app -f values-staging.yaml --wait
helm --kube-context kind-lab-k8s -n lab-helm-app test lab-app-dev --logs
kubectl --context kind-lab-k8s -n lab-helm-app exec deploy/lab-app-dev-frontend -- wget -qO- http://lab-app-dev-api/api/info
helm --kube-context kind-lab-k8s -n lab-helm-app upgrade lab-app-dev lab-app -f values-dev.yaml --set api.greeting=hi --wait
kubectl --context kind-lab-k8s -n lab-helm-app port-forward svc/lab-app-dev-frontend 8080:80   # page only; /api needs the route
helm --kube-context kind-lab-k8s -n lab-helm-app uninstall lab-app-dev lab-app-staging
kubectl --context kind-lab-k8s delete ns -l lab=helm-app-chart
rm -rf .helm
```

## You've got it when

The whole app comes up from one `helm install`, a second installation from another values file runs next to it, and you can say which value controls which part. You can explain why the password survives an upgrade but not an offline render, why changing the greeting restarts only the API, and how the chart decides whether to create the HTTPRoute.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../../kubernetes/cluster-setup/run.sh` first.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** see the Troubleshooting section of [`cluster-setup`](../../kubernetes/cluster-setup/README.md).
- **Step 1 stops with "Namespace lab-helm-app already exists":** expected after a full run (the claims stay). Run `./run.sh cleanup`, then `./run.sh`.
- **The API pods never become ready:** their readiness probe asks Valkey. Check the Valkey pod (`kubectl get pods`, `kubectl logs statefulset/lab-app-dev-valkey`) and that the API's `api.valkey.*` values, if set, name the right host and Secret.
- **`WRONGPASS` in the API's `/api/ready`:** the Secret's value changed after Valkey started, for example after deleting the Secret by hand. Restart Valkey (`kubectl rollout restart statefulset/lab-app-dev-valkey`).
- **`no matches for kind "HTTPRoute"`:** a chart that renders the route without checking `.Capabilities`; this one checks, so the route is just left out.
- **The HTTPRoute exists but isn't `Accepted`:** no Gateway named `route.gateway.name` allows routes from `lab-helm-app` for that hostname. Check `kubectl get httproute lab-app-dev -o yaml` (status.parents).
- **`ImagePullBackOff`:** the node can't reach Docker Hub; check `docker pull python:3.14-alpine` and `valkey/valkey:9.0-alpine` on the host.
