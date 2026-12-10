# Ingress

Route HTTP traffic by host name and path to several Services through one entry point. You'll install an ingress controller (Traefik) behind a LoadBalancer, route two host names and several paths to three small apps, catch everything else with a default backend, terminate TLS with a self-signed certificate, rewrite a path with a controller-specific annotation, and look at the Ingresses the way the controller sees them. It is lab 10 of the Kubernetes labs and uses the cluster from [`cluster-setup`](../cluster-setup/).

## What you learn

- The difference between a Service (layer 4, one IP and port per app) and an Ingress (layer 7, many apps behind one entry point)
- That an Ingress object does nothing on its own, and what an ingress controller and an IngressClass are
- Host-based and path-based routing, and the `Prefix` and `Exact` path types
- What a default backend catches
- How TLS termination works with a certificate in a Secret, and how the controller picks a certificate by SNI
- Why anything beyond host, path and TLS needs controller-specific annotations, and what that means for portability
- How the controller turns Ingresses into proxy configuration, and where to read it

## Key concepts

- **Ingress:** an API object with rules that map an HTTP host and path to a Service and port, plus optional TLS settings. Kubernetes stores it and does nothing else with it.
- **Ingress controller:** a proxy plus a program that watches Ingress objects (and Services and EndpointSlices) and configures the proxy from them. It is installed separately, usually once per cluster, and reached through a LoadBalancer or NodePort Service. Examples: Traefik, HAProxy, Kong, F5's NGINX Ingress Controller, Contour, and on EKS the AWS Load Balancer Controller, which builds an ALB from each Ingress. The community ingress-nginx controller, long the most common one, was retired in March 2026.
- **IngressClass:** names a controller (`spec.controller`, here `traefik.io/ingress-controller`). An Ingress picks one with `spec.ingressClassName`. One class can be marked default with the annotation `ingressclass.kubernetes.io/is-default-class`, and then Ingresses without a class go to it. Several controllers can run in one cluster, each handling only its own class; this lab has two classes, `traefik` and `cloud-provider-kind`.
- **Host and path rules:** each rule has an optional host and a list of paths. `pathType: Prefix` matches whole path elements (`/shop` matches `/shop/cart`, not `/shopping`), `Exact` matches one path, and `ImplementationSpecific` leaves it to the controller. When several paths match, the longest wins. Rules from every Ingress of a class are merged, so several Ingresses, even from different namespaces, can share a host.
- **Default backend:** `spec.defaultBackend` names a Service for requests that match no rule. Without one, the controller answers 404 itself.
- **TLS termination:** `spec.tls` lists host names and a Secret of type `kubernetes.io/tls` (`tls.crt`, `tls.key`). The controller picks the certificate by the SNI name in the TLS handshake, decrypts the request and sends plain HTTP to the pod, adding `X-Forwarded-Proto: https`. Real clusters usually get certificates from cert-manager and Let's Encrypt instead of by hand.
- **Annotations:** the Ingress API has no fields for rewrites, redirects, authentication, rate limits or timeouts, so each controller adds them through its own annotations (and, for Traefik, its own CRDs such as `Middleware`). They don't carry over to another controller. This is the main reason Kubernetes moved on to the Gateway API (lab 11). The Ingress API is frozen: still supported, but not gaining features.
- **Ingress status:** the controller writes the address it is reachable at into each Ingress's `status.loadBalancer`, shown as `ADDRESS` by `kubectl get ingress`.

## Prerequisites

- The cluster from [`cluster-setup`](../cluster-setup/) (`lab-k8s`), running
- `kind`, `kubectl`, `docker`, `helm` (v3 or v4), `curl`, `openssl` and `jq` on the host
- Internet access, to download the Traefik chart from `https://traefik.github.io/charts` and to pull `traefik:v3.8.0`, `traefik/whoami:v1.12.0` and `registry.k8s.io/cloud-provider-kind/cloud-controller-manager:v0.12.0`
- A Linux host, where the `kind` Docker network is reachable directly. On Docker Desktop (macOS, Windows) the load balancer IP isn't reachable from the host.
- Lab 6 ([`services`](../services/)) cleaned up, so its `lab-cloud-provider-kind` container isn't running with different settings

## Safety

The apps and Ingresses live in the namespace `lab-ingress`, Traefik in `lab-traefik`. Traefik is a cluster-wide add-on: Helm also creates a ClusterRole and ClusterRoleBinding, the IngressClass `traefik` and 25 CRDs in the `traefik.io` and `hub.traefik.io` groups. `./run.sh cleanup` uninstalls the release, deletes both namespaces, deletes the CRDs by group (Helm never deletes CRDs) and the IngressClass `cloud-provider-kind`. Every kubectl and helm command passes the `kind-lab-k8s` context, so nothing acts on another cluster. Helm installs from the repository URL directly (`--repo`), so your local Helm repository list is not changed.

Step 3 also starts a container on the host, `lab-cloud-provider-kind`, with the Docker socket mounted, as in lab 6. It serves LoadBalancer Services in every running kind cluster on the host. Cleanup removes it after Traefik's Service is gone. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`namespace.yaml`](namespace.yaml) | The namespaces `lab-ingress` and `lab-traefik`, both labeled `lab=ingress` |
| [`traefik-values.yaml`](traefik-values.yaml) | Helm values for Traefik: IngressClass `traefik` (not default), LoadBalancer Service, strict prefix matching, access logs, dashboard |
| [`apps.yaml`](apps.yaml) | Three whoami apps with Services: `lab-shop`, `lab-blog`, `lab-default` |
| [`ingress-hosts.yaml`](ingress-hosts.yaml) | `lab-hosts`: `shop.lab.test` and `blog.lab.test` |
| [`ingress-paths.yaml`](ingress-paths.yaml) | `lab-paths`: `www.lab.test` with `/shop` and `/blog` (`Prefix`) and `/about` (`Exact`) |
| [`ingress-default.yaml`](ingress-default.yaml) | `lab-default`: a default backend |
| [`ingress-tls.yaml`](ingress-tls.yaml) | `lab-tls`: `secure.lab.test` with the certificate in the Secret `lab-tls` |
| [`middleware-strip-api.yaml`](middleware-strip-api.yaml) | `strip-api`: a Traefik Middleware that strips `/api` |
| [`ingress-rewrite.yaml`](ingress-rewrite.yaml) | `lab-rewrite`: `www.lab.test/api` with the Middleware attached by annotation |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # remove the apps, Traefik, its CRDs and cloud-provider-kind
```

## Steps

`./run.sh` runs steps 1-11. Step 12 runs only with `./run.sh cleanup`. `kubectl apply` and `helm upgrade --install` change nothing when the objects already match, Step 3 reuses the cloud-provider-kind container if it exists, and Step 9 makes a new certificate each time, so the script is safe to re-run.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and the cluster | Verifies kind, kubectl, docker, helm, curl, openssl and jq, and that the cluster `lab-k8s` exists; checks that kube-proxy and CoreDNS are ready |
| 2 | Create the namespaces | `lab-ingress` for the apps, `lab-traefik` for the controller |
| 3 | Start cloud-provider-kind | The LoadBalancer implementation for kind, with its own Gateway controller turned off and its IngressClass not default |
| 4 | Install Traefik | `helm upgrade --install` of chart 43.1.0; the pods, the LoadBalancer Service with its external IP, the IngressClasses and the CRDs |
| 5 | Deploy the apps | Three whoami Deployments and Services |
| 6 | Route by host name | `shop.lab.test` and `blog.lab.test` reach different apps through one IP; an unknown host gets 404; the Ingress's `ADDRESS` |
| 7 | Route by path | `/shop`, `/shop/cart`, `/shopping` (404), `/blog/...`, `/about` and `/about/team` (404) |
| 8 | Catch everything else with a default backend | The unknown host and the unknown path now reach `default-backend`; known rules still win |
| 9 | Terminate TLS | A self-signed certificate in the Secret `lab-tls`; HTTPS to `secure.lab.test` with `X-Forwarded-Proto: https`; the certificate for that host and Traefik's default one for an unknown host |
| 10 | Rewrite the path with an annotation | A `Middleware` strips `/api`; `/api/posts` arrives as `/posts` with `X-Forwarded-Prefix: /api` |
| 11 | See the Ingresses through the controller's eyes | What Traefik's service account may watch, the routers and backend pod IPs from Traefik's API, and its access log |
| 12 | Clean up | Deletes `lab-ingress`, uninstalls Traefik, deletes `lab-traefik`, the Traefik CRDs and the IngressClass `cloud-provider-kind`, then the container `lab-cloud-provider-kind` |

## Running the commands by hand

```bash
alias k='kubectl --context kind-lab-k8s -n lab-ingress'   # shorter commands for this lab
kubectl --context kind-lab-k8s apply -f namespace.yaml
docker run -d --name lab-cloud-provider-kind --network kind \
  -v /var/run/docker.sock:/var/run/docker.sock \
  registry.k8s.io/cloud-provider-kind/cloud-controller-manager:v0.12.0 \
  --gateway-channel disabled --enable-default-ingress=false
helm --kube-context kind-lab-k8s upgrade --install lab-traefik traefik \
  --repo https://traefik.github.io/charts --version 43.1.0 \
  -n lab-traefik -f traefik-values.yaml --wait
kubectl --context kind-lab-k8s get ingressclass
k apply -f apps.yaml -f ingress-hosts.yaml
LB=$(kubectl --context kind-lab-k8s -n lab-traefik get svc lab-traefik -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
curl --resolve shop.lab.test:80:$LB http://shop.lab.test/
k apply -f ingress-paths.yaml -f ingress-default.yaml
curl --resolve www.lab.test:80:$LB http://www.lab.test/shop/cart
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=secure.lab.test \
  -addext subjectAltName=DNS:secure.lab.test -keyout tls.key -out tls.crt
k create secret tls lab-tls --cert tls.crt --key tls.key
k apply -f ingress-tls.yaml
curl --cacert tls.crt --resolve secure.lab.test:443:$LB https://secure.lab.test/
k apply -f middleware-strip-api.yaml -f ingress-rewrite.yaml
curl --resolve www.lab.test:80:$LB http://www.lab.test/api/posts
kubectl --context kind-lab-k8s -n lab-traefik port-forward deployment/lab-traefik 18080:8080
#   then open http://localhost:18080/dashboard/
./run.sh cleanup
```

## You've got it when

You can explain the difference between a Service and an Ingress, and why an Ingress needs a controller and an IngressClass. You can route by host and by path, say which requests `Prefix` and `Exact` match and what a default backend catches, and terminate TLS with a certificate from a Secret. You can say why a rewrite needed a Traefik annotation and Middleware, what would happen to it under another controller, and why that led to the Gateway API.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../cluster-setup/run.sh` first.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** the cluster's networking pods are failing, so Services and DNS names wouldn't work. Run `kubectl --context kind-lab-k8s -n kube-system logs <kube-proxy-pod> --previous`. If it says `too many open files`, another kind cluster is running too (after a reboot Docker restarts every kind node) and the host's inotify limit is too low for both: stop the other cluster's node container, or raise the limit (see the Troubleshooting section of [`cluster-setup`](../cluster-setup/README.md)). Then restart the pods: `kubectl --context kind-lab-k8s -n kube-system delete pod -l k8s-app=kube-proxy` and `kubectl --context kind-lab-k8s -n kube-system rollout restart deployment/coredns`.
- **Step 3 fails with an unknown flag:** the cloud-provider-kind image isn't v0.12.0. Check `CCM_IMAGE` in `run.sh`; older versions have no Ingress or Gateway controller, so drop the two flags for them.
- **Step 4 times out, or `EXTERNAL-IP` stays `<pending>`:** cloud-provider-kind isn't running or can't reach Docker. Check `docker logs lab-cloud-provider-kind`. If the Helm install itself failed, see `helm --kube-context kind-lab-k8s -n lab-traefik status lab-traefik` and the Traefik pod's logs.
- **An Ingress has no `ADDRESS`:** the Ingress names a class no controller serves (check `spec.ingressClassName` against `kubectl get ingressclass`), or Traefik's Service has no external IP yet.
- **`curl` returns `404 page not found` for a rule that should match:** the Ingress was applied a moment ago and Traefik hasn't picked it up yet; run the request again. Otherwise compare the host and path with the rules; the Host header must match exactly.
- **`/shopping` reaches the shop app:** Traefik is matching prefixes character by character. `strictPrefixMatching: true` in `traefik-values.yaml` turns on element-wise matching, as the Ingress spec defines it.
- **The TLS request fails with a certificate error:** the request reached a host without a matching certificate and got Traefik's default one. Check that the Ingress lists `secure.lab.test` under `spec.tls` and that the Secret `lab-tls` exists in `lab-ingress`.
- **Step 11 can't read the routers:** port 18080 is already in use on the host (change `DASHBOARD_PORT` in `run.sh`), or the port-forward needed more than three seconds to start; run the `curl` again by hand.
- **Cleanup lists containers left on the kind network:** cloud-provider-kind didn't remove its proxy container in time. Check that the names belong to this lab and remove them with `docker rm -f <name>`.
