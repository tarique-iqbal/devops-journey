# Microservices

Put the earlier labs together: deploy a small three-tier app (a frontend, an API and a database), wire it with Services, a ConfigMap, a Secret and Gateway API routes, and use it end to end from the host. Then trace a request from the Gateway to the pods, change a setting, and stop the database to see how readiness keeps traffic away from pods that can't serve it. It is lab 15 of the Kubernetes labs and uses the cluster from [`cluster-setup`](../cluster-setup/).

## What you learn

- How the objects from labs 2-14 fit into one app: Deployments, a StatefulSet, Services, a ConfigMap, a Secret, a PVC, probes, a Gateway and an HTTPRoute
- Which object connects which parts, and how to follow a request from the outside in
- Service discovery by DNS name: a ClusterIP Service for the stateless tiers, a headless Service for the database
- Config and credentials from the environment instead of the code, and why changing a ConfigMap needs a restart for environment variables
- Routing one host by path to two Services, so the frontend never needs to know where the API runs
- How a readiness probe that checks a dependency takes pods out of the Service, and what the user sees then

## Key concepts

- **The app:** `lab-frontend` (nginx serving one page, 2 replicas), `lab-api` (a small Python service, 2 replicas) and `lab-valkey` (Valkey, 1 replica with a volume). The page calls `/api/...` on its own host; the API keeps a visit counter and a list of notes in Valkey. No image is built: the page and the API's code are ConfigMaps mounted into stock `nginx` and `python` images.
- **Stateless and stateful tiers:** the frontend and the API keep nothing between requests, so any replica can answer and they scale with `replicas`. All state lives in Valkey, a StatefulSet whose claim `data-lab-valkey-0` outlives the pod.
- **Service discovery:** each tier finds the next by Service name, which CoreDNS resolves. `lab-api` is a ClusterIP Service: one virtual IP, spread over the Ready pods by kube-proxy. `lab-valkey` is headless (`clusterIP: None`): the name resolves straight to the pod's IP, as in lab 13.
- **Config and Secrets:** `lab-api-config` holds the database's address and a greeting, `lab-valkey-auth` the password, which both Valkey and the API read from the same Secret. Environment variables are fixed when a container starts; a changed ConfigMap reaches them only through new pods (`kubectl rollout restart`). Mounted ConfigMap files would update in place (lab 7).
- **The edge:** one Gateway for `app.lab.test` and one HTTPRoute: `PathPrefix /api` to `lab-api`, `PathPrefix /` to `lab-frontend`. The longest matching prefix wins. Envoy Gateway, as in lab 11, runs the Envoy proxy behind a LoadBalancer Service from cloud-provider-kind.
- **Readiness versus liveness:** the API's liveness probe (`/api/health`) asks only whether the process answers; its readiness probe (`/api/ready`) also pings Valkey. When the database is down, the API pods stay running but leave the Service's EndpointSlice, and Envoy answers `/api` with `503` while the frontend keeps working. Restarting the API (what a failing liveness probe would do) wouldn't help, so dependencies belong in readiness only. In large systems even that is debated: if every replica depends on the same database, all go unready at once, so some teams keep readiness local and handle a missing dependency in the code.
- **Hardening:** the API runs as user 65534 (`nobody`), with a read-only root file system, no privilege escalation and no capabilities, and every container has requests and a memory limit (lab 8). Lab 18 covers this in depth, and lab 19 will lock down the traffic between the tiers with NetworkPolicies.

## Prerequisites

- The cluster from [`cluster-setup`](../cluster-setup/) (`lab-k8s`), running
- `kind`, `kubectl`, `docker`, `helm` (v3.8 or later, for OCI charts) and `curl` on the host
- Internet access, to pull the chart `oci://docker.io/envoyproxy/gateway-helm` v1.10.0 and the images `envoyproxy/gateway:v1.10.0`, the Envoy proxy image it uses, `registry.k8s.io/cloud-provider-kind/cloud-controller-manager:v0.12.0`, `valkey/valkey:9.0-alpine`, `python:3.14-alpine` and `nginx:1.27-alpine`
- A Linux host, where the `kind` Docker network is reachable directly
- Labs 6 ([`services`](../services/)), 10 ([`ingress`](../ingress/)) and 11 ([`gateway-api`](../gateway-api/)) cleaned up: they use the same container `lab-cloud-provider-kind`, and lab 11 the same Envoy Gateway release and GatewayClass. Step 1 stops if lab 10 or 11 is still installed.

## Safety

The lab uses two namespaces, both labeled `lab=microservices`: `lab-microservices` (the app, its Gateway and route) and `lab-envoy-gateway` (the controller and its Envoy proxy). As in lab 11, Envoy Gateway is a cluster-wide add-on: Helm adds ClusterRoles and bindings, webhooks and 21 CRDs, and the GatewayClass `lab-envoy` is cluster-scoped. `./run.sh cleanup` deletes the app's namespace (with the Gateway and the claim) while the controller still runs, then the GatewayClass, the Helm release, the CRDs by group and the namespaces. Every kubectl and helm command passes the `kind-lab-k8s` context.

Step 3 starts the container `lab-cloud-provider-kind` with the Docker socket mounted, as in labs 6, 10 and 11; cleanup removes it. The Valkey password in `valkey.yaml` is made up. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`namespace.yaml`](namespace.yaml) | The namespaces `lab-envoy-gateway` and `lab-microservices` |
| [`gatewayclass.yaml`](gatewayclass.yaml) | GatewayClass `lab-envoy`, the same as lab 11 |
| [`valkey.yaml`](valkey.yaml) | Secret `lab-valkey-auth`, headless Service `lab-valkey`, StatefulSet `lab-valkey` (1 replica, 256Mi claim, password, append-only file) |
| [`app.py`](app.py) | The API's code: standard-library Python, `/api/health`, `/api/ready`, `/api/info`, `/api/notes` (GET and POST); becomes the ConfigMap `lab-api-code` |
| [`api.yaml`](api.yaml) | ConfigMap `lab-api-config`, Deployment `lab-api` (2 x `python:3.14-alpine`, probes, non-root, read-only), Service `lab-api` |
| [`index.html`](index.html) | The frontend's page, which calls `/api/info` and `/api/notes`; becomes the ConfigMap `lab-frontend-html` |
| [`frontend.yaml`](frontend.yaml) | Deployment `lab-frontend` (2 x `nginx:1.27-alpine`), Service `lab-frontend` |
| [`gateway.yaml`](gateway.yaml) | Gateway `lab-gateway` (HTTP 80, `app.lab.test`) and HTTPRoute `lab-app` (`/api` to the API, `/` to the frontend) |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # remove everything the lab added
```

## Steps

`./run.sh` runs steps 1-13. Step 14 runs only with `./run.sh cleanup`. `kubectl apply` and `helm upgrade --install` change nothing when the objects already match, and Step 3 reuses the cloud-provider-kind container if it exists, so the script is safe to re-run (a re-run resets the greeting from Step 12 and keeps the notes).

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and the cluster | Verifies kind, kubectl, docker, helm and curl, that the cluster `lab-k8s` exists and labs 10 and 11 are cleaned up; checks that kube-proxy and CoreDNS are ready |
| 2 | Create the namespaces | `lab-envoy-gateway` and `lab-microservices` |
| 3 | Start cloud-provider-kind | The LoadBalancer implementation for kind, with its own Gateway and Ingress controllers off |
| 4 | Install Envoy Gateway and create the GatewayClass | The pinned OCI chart v1.10.0 and GatewayClass `lab-envoy`, `Accepted` |
| 5 | Deploy the database | Secret, headless Service and StatefulSet; `PING` refused without the password (`NOAUTH`), answered with it |
| 6 | Configure and deploy the API | ConfigMaps `lab-api-code` (from `app.py`) and `lab-api-config`, the Deployment and Service; the pods turn Ready once they reach Valkey; the environment they see |
| 7 | Deploy the frontend | ConfigMap `lab-frontend-html` (from `index.html`), the Deployment and Service |
| 8 | Call the tiers inside the cluster | From a frontend pod: DNS for `lab-api` (one ClusterIP) and `lab-valkey` (the pod IP), and `/api/info` answered by both API pods in turn |
| 9 | Publish the app with a Gateway and an HTTPRoute | The Gateway becomes `Programmed` with an address; the route is `Accepted` with `ResolvedRefs` |
| 10 | Use the app end to end | From the host: the page, the visit counter, two notes added and listed, a `404` |
| 11 | Trace which object connects which parts | Gateway, route rules, Service selectors, EndpointSlices, pods, the API's ConfigMap and Secret, the database's claim, and a map of all of it |
| 12 | Change a setting in the ConfigMap | The new greeting appears only after `rollout restart` |
| 13 | Stop the database and watch the app react | Valkey scaled to 0: API pods unready, empty EndpointSlice, `/api` answers `503`, the page still `200`; scaled back to 1, the notes are still there |
| 14 | Clean up | The app's namespace, the GatewayClass, the Helm release, the CRDs, the remaining namespace and the container `lab-cloud-provider-kind` |

## Running the commands by hand

```bash
kubectl --context kind-lab-k8s apply -f namespace.yaml
docker run -d --name lab-cloud-provider-kind --network kind \
  -v /var/run/docker.sock:/var/run/docker.sock \
  registry.k8s.io/cloud-provider-kind/cloud-controller-manager:v0.12.0 \
  --gateway-channel disabled --enable-default-ingress=false
helm --kube-context kind-lab-k8s upgrade --install lab-eg \
  oci://docker.io/envoyproxy/gateway-helm --version v1.10.0 -n lab-envoy-gateway --wait
kubectl --context kind-lab-k8s apply -f gatewayclass.yaml
kubectl --context kind-lab-k8s -n lab-microservices apply -f valkey.yaml
kubectl --context kind-lab-k8s -n lab-microservices create configmap lab-api-code --from-file=app.py
kubectl --context kind-lab-k8s -n lab-microservices apply -f api.yaml
kubectl --context kind-lab-k8s -n lab-microservices create configmap lab-frontend-html --from-file=index.html
kubectl --context kind-lab-k8s -n lab-microservices apply -f frontend.yaml
kubectl --context kind-lab-k8s -n lab-microservices exec deploy/lab-frontend -- wget -qO- http://lab-api/api/info
kubectl --context kind-lab-k8s -n lab-microservices apply -f gateway.yaml
GW=$(kubectl --context kind-lab-k8s -n lab-microservices get gateway lab-gateway -o jsonpath='{.status.addresses[0].value}')
curl --resolve app.lab.test:80:$GW http://app.lab.test/api/info
curl --resolve app.lab.test:80:$GW -X POST --data-binary 'a note' http://app.lab.test/api/notes
curl --resolve app.lab.test:80:$GW http://app.lab.test/api/notes
kubectl --context kind-lab-k8s -n lab-microservices get endpointslices
kubectl --context kind-lab-k8s -n lab-microservices scale statefulset/lab-valkey --replicas=0
curl --resolve app.lab.test:80:$GW http://app.lab.test/api/info   # 503
kubectl --context kind-lab-k8s -n lab-microservices scale statefulset/lab-valkey --replicas=1
./run.sh cleanup
```

To use the page in a browser, add `<gateway IP> app.lab.test` to `/etc/hosts` and open `http://app.lab.test/`; remove the line afterwards.

## You've got it when

The app works end to end, and for any arrow in the map of Step 11 you can name the object that makes it: the HTTPRoute sends `/api` to `lab-api`, the Service's selector and the EndpointSlice pick the Ready pods, the ConfigMap tells the API the database's Service name, the Secret gives both sides the password, and the PVC keeps the data. You can say why the API needed a restart to see a new greeting, and why stopping the database made `/api` return `503` without restarting any API pod.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../cluster-setup/run.sh` first.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** the cluster's networking pods are failing, so Services and DNS names wouldn't work. Run `kubectl --context kind-lab-k8s -n kube-system logs <kube-proxy-pod> --previous`. If it says `too many open files`, another kind cluster is running too (after a reboot Docker restarts every kind node) and the host's inotify limit is too low for both: stop the other cluster's node container, or raise the limit (see the Troubleshooting section of [`cluster-setup`](../cluster-setup/README.md)). Then restart the pods: `kubectl --context kind-lab-k8s -n kube-system delete pod -l k8s-app=kube-proxy` and `kubectl --context kind-lab-k8s -n kube-system rollout restart deployment/coredns`.
- **Step 1 stops because lab 10 or 11 is still installed:** run `../ingress/run.sh cleanup` or `../gateway-api/run.sh cleanup`.
- **Step 4 fails to pull the chart, or the Gateway isn't `Programmed` in Step 9:** see the Troubleshooting section of [`gateway-api`](../gateway-api/README.md); the causes are the same.
- **Step 6 times out, the API pods stay `0/1`:** their readiness probe can't reach Valkey. `kubectl --context kind-lab-k8s -n lab-microservices logs deployment/lab-api` shows startup errors; `kubectl ... exec deploy/lab-api -- wget -qO- localhost:8080/api/ready` shows the probe's answer (`Connection refused`, a DNS error for `lab-valkey`, or `WRONGPASS` if the Secret changed after Valkey started).
- **An API pod is in `CrashLoopBackOff` with `KeyError: 'VALKEY_HOST'`:** the ConfigMap `lab-api-config` is missing or misspelled. With a missing `lab-api-code` the pod stays in `ContainerCreating` instead; `describe` shows the event.
- **`/api/...` answers `503` with `no healthy upstream`:** no API pod is Ready, usually because Valkey is down (expected in Step 13 only). Check `kubectl ... get pods,endpointslices`.
- **`/api/...` answers `404` from Envoy, not JSON:** the request's host isn't `app.lab.test`, so no route matches; check the `--resolve` or `/etc/hosts` entry.
- **The notes are gone after Step 13:** the claim was deleted (the namespace was removed and recreated), or Valkey started without `--appendonly yes`.
- **Cleanup lists containers left on the kind network:** cloud-provider-kind didn't remove its proxy container in time. Check that the names belong to this lab and remove them with `docker rm -f <name>`.
