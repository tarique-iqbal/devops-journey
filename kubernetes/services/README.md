# Services

Give a changing set of pods one stable name and address. You'll put a ClusterIP Service in front of three pods and watch requests spread across them, see the EndpointSlices follow the pods, reach the Service by DNS name, open it to the outside with a NodePort and a LoadBalancer, point a local name at an outside host with ExternalName, and trace one request from a name to a pod. It is lab 6 of the Kubernetes labs and uses the cluster from [`cluster-setup`](../cluster-setup/).

## What you learn

- Why clients can't rely on pod IPs, and how a Service gives them a stable virtual IP and name
- How a Service finds its pods by label, and how EndpointSlices track the ready ones
- How cluster DNS names Services, and what the search domains in a pod's `resolv.conf` do
- The four Service types, and how ClusterIP, NodePort and LoadBalancer build on each other
- What a cloud controller does for a LoadBalancer Service, and how kind gets one
- What ExternalName does, and what it doesn't
- The path of a request: name, ClusterIP, port mapping, endpoint, pod

## Key concepts

- **Service:** a stable front for a set of pods chosen by a label selector. It has a name, a virtual IP (the ClusterIP) and one or more ports, and stays the same while the pods behind it come and go.
- **ClusterIP:** the default type. The Service gets a virtual IP from the cluster's service range, reachable only from inside the cluster. No process listens on it; kube-proxy on every node programs iptables (or IPVS, or nftables) rules that send each new connection to one ready pod. Lab 9 looks at those rules.
- **port and targetPort:** `port` is what clients connect to on the Service; `targetPort` is the port on the pods, given as a number or as the name of a container port (`http` here), so the pods can change port without the Service changing.
- **EndpointSlice:** the list of pod IPs and ports behind a Service, with a `ready` condition for each, kept up to date by the EndpointSlice controller. kube-proxy reads these, not the pods. Large Services are split over several slices. The older Endpoints object is deprecated.
- **Readiness:** only ready pods receive traffic. A pod that isn't ready stays in the EndpointSlice with `ready=false`; readiness probes (lab 8) decide this.
- **Service DNS:** CoreDNS (the `kube-dns` Service in `kube-system`) gives every Service the name `<service>.<namespace>.svc.cluster.local`. A pod's `/etc/resolv.conf` lists search domains (`<namespace>.svc.cluster.local`, `svc.cluster.local`, `cluster.local`), so a short name works within the namespace and `<service>.<namespace>` works from anywhere.
- **NodePort:** a ClusterIP Service that also opens one port (30000-32767) on every node. A request to any node on that port reaches a ready pod, even one on another node.
- **LoadBalancer:** a NodePort Service plus an external load balancer that sends traffic to the nodes, and an external IP in the Service's status. Kubernetes doesn't create the load balancer itself; a cloud controller does. On EKS that's the AWS Load Balancer Controller. On kind, `cloud-provider-kind` plays that role by starting a proxy container with an IP on the `kind` Docker network. Without a controller the external IP stays `<pending>`.
- **ExternalName:** a Service with no selector, no IP and no proxying. CoreDNS answers its name with a CNAME to an outside host. Only the DNS name changes; the client still connects to the outside host directly, so for HTTP the Host header and TLS name are the outside host's, not the Service's.
- **Headless Service:** not in this lab. With `clusterIP: None`, DNS returns the pod IPs themselves instead of a virtual IP. StatefulSets use it (lab 13).
- **Service versus Ingress:** a Service works at layer 4 (IP and port). Routing by HTTP host or path, and terminating TLS, is the job of an Ingress or Gateway in front of Services (labs 10 and 11).

## Prerequisites

- The cluster from [`cluster-setup`](../cluster-setup/) (`lab-k8s`), running
- `kind`, `kubectl`, `docker` and `curl` on the host
- Internet access from Docker, to pull `registry.k8s.io/e2e-test-images/agnhost:2.60`, `busybox:1.37` and `registry.k8s.io/cloud-provider-kind/cloud-controller-manager:v0.12.0`
- A Linux host, where the `kind` Docker network is reachable directly. On Docker Desktop (macOS, Windows) the node IPs and the load balancer IP aren't reachable from the host, so Steps 7 and 8 need extra port mappings.

## Safety

Kubernetes objects are created in the namespace `lab-services`, and `./run.sh cleanup` deletes that namespace. Every kubectl command passes `--context kind-lab-k8s`, so nothing acts on another cluster.

Step 8 also starts a container on the host, `lab-cloud-provider-kind`, with the Docker socket mounted. That gives it full control of Docker, which it needs to start its proxy containers. It serves LoadBalancer Services in every running kind cluster on the host, not only `lab-k8s`. Cleanup deletes the Services first, waits for cloud-provider-kind to remove its proxy container, and then removes `lab-cloud-provider-kind`. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`namespace.yaml`](namespace.yaml) | The namespace `lab-services` |
| [`deployment.yaml`](deployment.yaml) | `lab-web`: three agnhost pods answering on port 8080 (named `http`) with their pod name at `/hostname` |
| [`pod-client.yaml`](pod-client.yaml) | `lab-client`: a busybox pod for `nslookup` and `wget` from inside the cluster |
| [`service-clusterip.yaml`](service-clusterip.yaml) | `lab-web`: ClusterIP, port 80 to target port `http` |
| [`service-nodeport.yaml`](service-nodeport.yaml) | `lab-web-nodeport`: NodePort 30080 |
| [`service-loadbalancer.yaml`](service-loadbalancer.yaml) | `lab-web-lb`: LoadBalancer, served by cloud-provider-kind |
| [`service-externalname.yaml`](service-externalname.yaml) | `lab-docs`: ExternalName to `kubernetes.io` |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # delete the namespace lab-services and the container lab-cloud-provider-kind
```

## Steps

`./run.sh` runs steps 1-10. Step 11 runs only with `./run.sh cleanup`. `kubectl apply` changes nothing when an object already matches its file, and Step 8 reuses the cloud-provider-kind container if it exists, so the script is safe to re-run.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and the cluster | Verifies kind, kubectl, docker and curl, and that the cluster `lab-k8s` exists; lists its nodes with their IPs; checks that kube-proxy and CoreDNS are ready |
| 2 | Create the namespace | `kubectl apply -f namespace.yaml` |
| 3 | Start the backend and a client | Three agnhost pods and a busybox client, with their pod IPs |
| 4 | Create a ClusterIP Service | Six requests to the ClusterIP from the client, answered by different pods |
| 5 | See the EndpointSlices follow the pods | The endpoint list grows to four on scale-up and goes back to three |
| 6 | Reach the Service by name | The client's `resolv.conf`, the `kube-dns` Service, `nslookup` of the full name, and requests by short name and `<service>.<namespace>` |
| 7 | Open a NodePort | `curl` from the host to port 30080 on each of the three nodes |
| 8 | Get an external IP with a LoadBalancer Service | Starts cloud-provider-kind; the Service gets an `EXTERNAL-IP`; `curl` from the host to it |
| 9 | Point a name outside the cluster with ExternalName | `nslookup lab-docs` returns a CNAME to `kubernetes.io` |
| 10 | Trace a request from a name to a pod | DNS name, ClusterIP and port mapping, EndpointSlice, and the pod that answered |
| 11 | Clean up | Deletes the namespace `lab-services`, then the container `lab-cloud-provider-kind` |

## Running the commands by hand

```bash
alias k='kubectl --context kind-lab-k8s -n lab-services'   # shorter commands for this lab
kubectl --context kind-lab-k8s apply -f namespace.yaml
k apply -f deployment.yaml -f pod-client.yaml -f service-clusterip.yaml
k get svc,endpointslices,pods -o wide
k exec lab-client -- wget -qO- http://lab-web/hostname        # run it a few times
k exec lab-client -- cat /etc/resolv.conf
k exec lab-client -- nslookup lab-web.lab-services.svc.cluster.local
k get endpointslices -w                         # in a second terminal, then scale:
k scale deployment lab-web --replicas=4
k apply -f service-nodeport.yaml
kubectl --context kind-lab-k8s get nodes -o wide              # node INTERNAL-IPs
curl http://<node-ip>:30080/hostname
docker run -d --name lab-cloud-provider-kind --network kind \
  -v /var/run/docker.sock:/var/run/docker.sock \
  registry.k8s.io/cloud-provider-kind/cloud-controller-manager:v0.12.0
k apply -f service-loadbalancer.yaml
k get svc lab-web-lb -w                         # EXTERNAL-IP goes from <pending> to an IP
curl http://<external-ip>/hostname
k apply -f service-externalname.yaml
k exec lab-client -- nslookup lab-docs.lab-services.svc.cluster.local
kubectl --context kind-lab-k8s delete namespace lab-services
docker rm -f lab-cloud-provider-kind
```

## You've got it when

You can trace a request from a Service name to a pod IP: the DNS name, the ClusterIP, the port mapping, the EndpointSlice, and the pod. You can say why a Service survives its pods changing, what happens to traffic when a pod isn't ready, and which namespace a short name resolves in. You can explain how NodePort builds on ClusterIP and LoadBalancer on NodePort, why a LoadBalancer Service on kind needs cloud-provider-kind, and why ExternalName is only DNS.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../cluster-setup/run.sh` first.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** the cluster's networking pods are failing, so Services and DNS names wouldn't work. Run `kubectl --context kind-lab-k8s -n kube-system logs <kube-proxy-pod> --previous`. If it says `too many open files`, another kind cluster is running too (after a reboot Docker restarts every kind node) and the host's inotify limit is too low for both: stop the other cluster's node container, or raise the limit (see the Troubleshooting section of [`cluster-setup`](../cluster-setup/README.md)). Then restart the pods: `kubectl --context kind-lab-k8s -n kube-system delete pod -l k8s-app=kube-proxy` and `kubectl --context kind-lab-k8s -n kube-system rollout restart deployment/coredns`.
- **Every request in Step 4 goes to the same pod:** possible by chance with only six requests, since each connection picks a pod at random. Run the loop again.
- **`nslookup` fails for a short name, but `wget` to it works:** busybox's `nslookup` doesn't always apply the search domains. Use the full name with `nslookup`, as the script does.
- **`curl` from the host to a node IP times out:** check the IPs with `kubectl --context kind-lab-k8s get nodes -o wide` and that the Linux host can reach the `kind` network (`docker network inspect kind`). On Docker Desktop it can't.
- **The LoadBalancer stays `<pending>` and Step 8 times out:** cloud-provider-kind isn't running or can't reach Docker. Check `docker ps -a --filter name=lab-cloud-provider-kind` and `docker logs lab-cloud-provider-kind`.
- **A LoadBalancer Service in another kind cluster got an IP too:** cloud-provider-kind serves every kind cluster on the host while it runs. `./run.sh cleanup` stops it.
- **Cleanup lists containers left on the kind network:** cloud-provider-kind didn't remove its proxy container in time. Check that the names belong to this lab and remove them with `docker rm -f <name>`.
- **`nslookup lab-docs` shows the CNAME but no address:** the host's DNS or internet access isn't available to the cluster. The CNAME itself is what ExternalName provides.
