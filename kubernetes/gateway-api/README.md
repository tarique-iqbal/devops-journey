# Gateway API

Do the same host and path routing as the [Ingress lab](../ingress/), but with the Gateway API: its objects are split by who owns them, and rewrites, header matches and weighted splits are standard fields instead of controller annotations. You'll install Envoy Gateway and the Gateway API CRDs, create a GatewayClass, a Gateway and HTTPRoutes in separate namespaces, rewrite a path with a standard filter, run a 90/10 canary with a header override, and watch the Gateway refuse a route from a namespace it doesn't trust. It is lab 11 of the Kubernetes labs and uses the cluster from [`cluster-setup`](../cluster-setup/).

## What you learn

- Why the Gateway API exists, and what it fixes compared with Ingress
- The three roles and their objects: GatewayClass (infrastructure provider), Gateway (cluster operator), HTTPRoute (app team)
- That the Gateway API is CRDs installed separately, with versions and release channels
- How a route attaches to a Gateway in another namespace, and how the Gateway decides which namespaces may attach
- Host and path matching, and a rewrite with the standard `URLRewrite` filter
- A weighted traffic split for a canary, and routing by header
- How to read the status conditions on GatewayClass, Gateway and HTTPRoute

## Key concepts

- **Gateway API:** the successor to Ingress, made by the Kubernetes SIG Network as CRDs in the group `gateway.networking.k8s.io`. Ingress stays supported but frozen; new features go into the Gateway API. It covers HTTP, gRPC, TLS, TCP and UDP routing, and is implemented by Envoy Gateway, Istio, Cilium, NGINX Gateway Fabric, Traefik, kgateway, the AWS Load Balancer Controller and others.
- **Release channels:** the CRDs come in a standard channel (stable kinds and fields) and an experimental channel (standard plus kinds and fields still in development, such as `XListenerSet`). Each implementation states which version it supports; Envoy Gateway v1.10.0 installs v1.6.1, experimental channel. Only one set of Gateway API CRDs can exist per cluster, so implementations in one cluster must agree on the version.
- **GatewayClass:** cluster-scoped, names the controller (`spec.controllerName`) that implements Gateways of this class, as an IngressClass does. Owned by whoever provides the infrastructure.
- **Gateway:** one entry point, owned by the cluster operator: listeners (port, protocol, optional host name and TLS certificate) and `allowedRoutes`, which says which namespaces (`Same`, `All` or a label `Selector`) and which route kinds may attach. The controller provisions the actual proxy or load balancer for it; Envoy Gateway starts an Envoy Deployment and a LoadBalancer Service per Gateway.
- **HTTPRoute:** owned by an app team, in the app's namespace. `parentRefs` names the Gateway (in any namespace), `hostnames` the hosts, and each rule has `matches` (path, headers, query parameters, method), `filters` (`URLRewrite`, `RequestRedirect`, `RequestHeaderModifier`, `RequestMirror` and more) and weighted `backendRefs`.
- **Matching precedence:** when several rules match, the most specific wins: an `Exact` path over a prefix, a longer prefix over a shorter one, then the rule with more header matches. So the header rule in the canary wins over the weighted rule.
- **Status conditions:** every object reports back. GatewayClass: `Accepted`. Gateway: `Accepted` and `Programmed`, its `addresses`, and `attachedRoutes` per listener. HTTPRoute, per parent: `Accepted` (or why not, e.g. `NotAllowedByListeners`) and `ResolvedRefs` (whether the backends exist). With Ingress, most of these mistakes failed silently.
- **ReferenceGrant:** not used in this lab. A route that points at a Service in another namespace needs a ReferenceGrant in that namespace, so the owner of the Service has to agree.
- **Migrating from Ingress:** the `ingress2gateway` tool converts Ingress objects (and some controller annotations) to Gateway API objects.

## Prerequisites

- The cluster from [`cluster-setup`](../cluster-setup/) (`lab-k8s`), running
- `kind`, `kubectl`, `docker`, `helm` (v3.8 or later, for OCI charts) and `curl` on the host
- Internet access, to pull the chart `oci://docker.io/envoyproxy/gateway-helm` and the images `envoyproxy/gateway:v1.10.0`, the Envoy proxy image it uses, `traefik/whoami:v1.12.0` and `registry.k8s.io/cloud-provider-kind/cloud-controller-manager:v0.12.0`
- A Linux host, where the `kind` Docker network is reachable directly
- Labs 6 ([`services`](../services/)) and 10 ([`ingress`](../ingress/)) cleaned up: all three use the container `lab-cloud-provider-kind`. Step 1 stops if lab 10's namespace `lab-traefik` still exists.

## Safety

The lab uses four namespaces, all labeled `lab=gateway-api`: `lab-envoy-gateway` (controller and Envoy proxies), `lab-gateway-infra` (Gateway), `lab-gateway-apps` and `lab-gateway-other` (routes). Envoy Gateway is a cluster-wide add-on: Helm also creates ClusterRoles and bindings, a MutatingWebhookConfiguration, a ValidatingAdmissionPolicy and 21 CRDs (Gateway API v1.6.1 in `gateway.networking.k8s.io` and `gateway.networking.x-k8s.io`, and Envoy Gateway's own in `gateway.envoyproxy.io`). The GatewayClass `lab-envoy` is cluster-scoped. `./run.sh cleanup` deletes the routes and the Gateway first (so the controller removes its Envoy proxy), then the GatewayClass, uninstalls the release, deletes the CRDs by group (Helm never deletes CRDs) and the namespaces. Deleting the Gateway API CRDs removes them for the whole cluster, which is fine on `lab-k8s` but would break any other Gateway API user. Every kubectl and helm command passes the `kind-lab-k8s` context.

Step 3 also starts the container `lab-cloud-provider-kind` with the Docker socket mounted, as in labs 6 and 10, with its own Gateway API controller turned off. Cleanup removes it. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`namespace.yaml`](namespace.yaml) | The four namespaces; `lab-gateway-apps` has the label `gateway-access=true` |
| [`gatewayclass.yaml`](gatewayclass.yaml) | GatewayClass `lab-envoy`, controller `gateway.envoyproxy.io/gatewayclass-controller` |
| [`gateway.yaml`](gateway.yaml) | Gateway `lab-gateway`: HTTP on port 80, routes only from namespaces labeled `gateway-access=true` |
| [`apps.yaml`](apps.yaml) | Three whoami apps with Services: `lab-shop`, `lab-shop-v2`, `lab-blog` |
| [`routes-hosts.yaml`](routes-hosts.yaml) | HTTPRoutes `lab-shop` (`shop.lab.test`) and `lab-blog` (`blog.lab.test`) |
| [`route-paths.yaml`](route-paths.yaml) | HTTPRoute `lab-www`: `www.lab.test` with `/shop`, `/blog`, `/about` (Exact) and `/api` rewritten to `/` |
| [`route-shop-canary.yaml`](route-shop-canary.yaml) | Replaces `lab-shop`: header `x-version: v2` to v2, otherwise 90/10 |
| [`route-other.yaml`](route-other.yaml) | HTTPRoute `lab-takeover` in `lab-gateway-other`, which the Gateway refuses |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # remove everything the lab added
```

## Steps

`./run.sh` runs steps 1-11. Step 12 runs only with `./run.sh cleanup`. `kubectl apply` and `helm upgrade --install` change nothing when the objects already match, and Step 3 reuses the cloud-provider-kind container if it exists, so the script is safe to re-run.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and the cluster | Verifies kind, kubectl, docker, helm and curl, that the cluster `lab-k8s` exists and lab 10 is cleaned up; checks that kube-proxy and CoreDNS are ready |
| 2 | Create the namespaces | One per role, with their labels |
| 3 | Start cloud-provider-kind | The LoadBalancer implementation for kind, with its own Gateway controller off |
| 4 | Install Envoy Gateway and the Gateway API CRDs | `helm upgrade --install` of the OCI chart v1.10.0; the controller pod and the CRDs, with the Gateway API bundle version and channel |
| 5 | Create the GatewayClass | `lab-envoy`, `Accepted` by the controller |
| 6 | Create the Gateway | `lab-gateway` becomes `Programmed` with an address; the Envoy Deployment and Service the controller started for it |
| 7 | Deploy the apps | shop, shop-v2 and blog |
| 8 | Route by host name with HTTPRoutes | Routes `Accepted` with `ResolvedRefs`, 2 attached routes on the listener, requests to both hosts and an unknown one |
| 9 | Route by path, and rewrite with a standard filter | `/shop/cart`, `/shopping` (404), `/about`, `/about/team` (404), and `/api/posts` arriving as `/posts` |
| 10 | Split traffic 90/10 and route by header | `x-version: v2` always reaches shop-v2; 100 requests split about 90/10 |
| 11 | See the Gateway refuse a route | The route from `lab-gateway-other` is `Accepted=False` (`NotAllowedByListeners`); traffic is unchanged |
| 12 | Clean up | Namespaces of routes and Gateway, GatewayClass, the Helm release, the CRDs, the remaining namespaces and the container `lab-cloud-provider-kind` |

## Running the commands by hand

```bash
kubectl --context kind-lab-k8s apply -f namespace.yaml
docker run -d --name lab-cloud-provider-kind --network kind \
  -v /var/run/docker.sock:/var/run/docker.sock \
  registry.k8s.io/cloud-provider-kind/cloud-controller-manager:v0.12.0 \
  --gateway-channel disabled --enable-default-ingress=false
helm --kube-context kind-lab-k8s upgrade --install lab-eg \
  oci://docker.io/envoyproxy/gateway-helm --version v1.10.0 -n lab-envoy-gateway --wait
kubectl --context kind-lab-k8s apply -f gatewayclass.yaml -f gateway.yaml
kubectl --context kind-lab-k8s get gatewayclass,gateway -A
kubectl --context kind-lab-k8s -n lab-gateway-apps apply -f apps.yaml -f routes-hosts.yaml -f route-paths.yaml
kubectl --context kind-lab-k8s -n lab-gateway-apps get httproute lab-shop -o yaml   # read .status.parents
GW=$(kubectl --context kind-lab-k8s -n lab-gateway-infra get gateway lab-gateway -o jsonpath='{.status.addresses[0].value}')
curl --resolve shop.lab.test:80:$GW http://shop.lab.test/
curl --resolve www.lab.test:80:$GW http://www.lab.test/api/posts
kubectl --context kind-lab-k8s apply -f route-shop-canary.yaml
curl -H 'x-version: v2' --resolve shop.lab.test:80:$GW http://shop.lab.test/
for i in $(seq 100); do curl -s --resolve shop.lab.test:80:$GW http://shop.lab.test/ | grep ^Name:; done | sort | uniq -c
kubectl --context kind-lab-k8s apply -f route-other.yaml
kubectl --context kind-lab-k8s -n lab-gateway-other get httproute lab-takeover -o yaml
./run.sh cleanup
```

## You've got it when

You can explain the role split: the provider owns the GatewayClass, the operator the Gateway and who may attach to it, the app team its HTTPRoutes. You can route by host and path, rewrite a path and split traffic by weight or header with standard fields, and say why the same in lab 10 needed Traefik-specific annotations. You can read the status of each object and tell why a route isn't serving traffic.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../cluster-setup/run.sh` first.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** the cluster's networking pods are failing, so Services and DNS names wouldn't work. Run `kubectl --context kind-lab-k8s -n kube-system logs <kube-proxy-pod> --previous`. If it says `too many open files`, another kind cluster is running too (after a reboot Docker restarts every kind node) and the host's inotify limit is too low for both: stop the other cluster's node container, or raise the limit (see the Troubleshooting section of [`cluster-setup`](../cluster-setup/README.md)). Then restart the pods: `kubectl --context kind-lab-k8s -n kube-system delete pod -l k8s-app=kube-proxy` and `kubectl --context kind-lab-k8s -n kube-system rollout restart deployment/coredns`.
- **Step 1 stops because lab 10 is still installed:** run `../ingress/run.sh cleanup`. Both labs use the container `lab-cloud-provider-kind`.
- **Step 3 fails with an unknown flag:** the cloud-provider-kind image isn't v0.12.0; check `CCM_IMAGE` in `run.sh`.
- **Step 4 fails to pull the chart:** Helm before v3.8 can't use OCI charts, or Docker Hub refused the request (rate limit). Check `helm version` and try again later, or `helm registry login docker.io`.
- **Step 5 times out, the GatewayClass isn't `Accepted`:** the controller isn't running, or `controllerName` doesn't match. Check `kubectl --context kind-lab-k8s -n lab-envoy-gateway logs deployment/envoy-gateway`.
- **Step 6 times out, the Gateway isn't `Programmed`:** usually the Envoy proxy's LoadBalancer Service has no external IP. Check `kubectl --context kind-lab-k8s -n lab-envoy-gateway get svc` and `docker logs lab-cloud-provider-kind`.
- **A route shows `Accepted=False`:** read the reason. `NotAllowedByListeners` means the route's namespace lacks the label `gateway-access=true` (expected in Step 11 only); `NoMatchingParent` means `parentRefs` names a wrong Gateway or namespace.
- **A route shows `ResolvedRefs=False`:** a backend Service doesn't exist or is in another namespace without a ReferenceGrant.
- **The split in Step 10 isn't close to 90/10:** with 100 requests anything from about 4 to 16 on v2 is normal chance. Run it again or use more requests.
- **Cleanup hangs deleting the GatewayClass:** the controller was gone before the Gateway, so nobody removed the finalizer. The script removes it after 60 seconds.
- **Cleanup lists containers left on the kind network:** cloud-provider-kind didn't remove its proxy container in time. Check that the names belong to this lab and remove them with `docker rm -f <name>`.
