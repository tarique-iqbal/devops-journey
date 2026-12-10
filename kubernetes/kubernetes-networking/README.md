# Kubernetes networking

Open up a kind node and find the plain Linux pieces behind pods and Services. You'll enter a pod's network namespace from the node, find its veth, follow a request to a pod on another node through the node's routes, read the NAT rules kindnet and kube-proxy write, watch a Service's DNAT in the connection tracking table, and follow a DNS query to CoreDNS. Each piece is one you built by hand in the [`networking/`](../../networking/) labs. It is lab 9 of the Kubernetes labs, the first of the Intermediate phase, and uses the cluster from [`cluster-setup`](../cluster-setup/).

## What you learn

- That a pod's network is a Linux network namespace with one end of a veth pair, and how to find both from the node
- How kind's CNI plugin (kindnet, using the `ptp` plugin) gives each pod an IP from its node's slice of the pod range, with no bridge
- How pods on different nodes reach each other with plain routes, and when a cluster needs an overlay instead
- Which traffic is masqueraded and which keeps its source IP
- How kube-proxy turns a Service into iptables chains, and how it picks a pod at random
- What conntrack records for a connection to a ClusterIP
- How a pod's DNS query reaches CoreDNS, and what `ndots:5` does

## Key concepts

- **Kubernetes network model:** every pod gets its own IP, and every pod can reach every other pod by that IP without NAT, on any node. Kubernetes only states the rules; a CNI plugin implements them.
- **CNI plugin:** a program the container runtime calls when a pod starts and stops, with the pod's network namespace, to wire it up and give it an IP. Its configuration is in `/etc/cni/net.d/` on each node. kind's default is kindnet, which chains the standard `ptp` plugin (a veth pair and routes), `host-local` IPAM and `portmap`. Other CNIs (Calico, Cilium, Flannel, the AWS VPC CNI on EKS) wire pods differently but meet the same model.
- **podCIDR:** each node owns a slice of the pod range (here a `/24` of `10.244.0.0/16`), and its pods get IPs from that slice, so a pod IP says which node it lives on.
- **ptp versus bridge:** with `ptp`, the node end of every pod's veth has the same gateway address and the node has one `/32` route per pod; traffic between two pods on one node is routed by the node. A bridge CNI (networking labs 4 and 7) puts all veths on one bridge instead.
- **Routes between nodes:** kindnet adds, on each node, a route to every other node's podCIDR via that node's IP. That works because the kind nodes share one Docker network. Where nodes can't route pod IPs to each other (different subnets, a cloud network that drops unknown IPs), CNIs use an overlay such as VXLAN (networking lab 9) or, like the AWS VPC CNI, give pods real VPC IPs.
- **Masquerade:** pod IPs mean nothing outside the cluster, so kindnet's `KIND-MASQ-AGENT` chain masquerades traffic leaving the pod range to the node's IP, and leaves pod-to-pod traffic alone.
- **kube-proxy, iptables mode:** for each Service, a rule in `KUBE-SERVICES` matches the ClusterIP and port and jumps to a `KUBE-SVC-…` chain, which picks one `KUBE-SEP-…` chain per new connection with the `statistic` match; each `KUBE-SEP` chain DNATs to one pod IP and port. Traffic to a ClusterIP from outside the pod range (from a node, say) is also marked and masqueraded, so replies come back the same way. kube-proxy also has `ipvs` and `nftables` modes; kind uses `iptables` here, on the `nf_tables` backend.
- **conntrack:** the kernel's connection tracking table. NAT is decided for the first packet of a connection and stored there; the rest of the connection and its replies are rewritten from the entry. That is why one connection always stays on one pod.
- **Cluster DNS:** the kubelet points each pod's `/etc/resolv.conf` at the `kube-dns` Service (`10.96.0.10`), which kube-proxy load-balances to the CoreDNS pods like any Service. CoreDNS answers `cluster.local` names from the Kubernetes API and forwards the rest. With `ndots:5`, a name with fewer than five dots is tried with each search domain first, so external names cost extra lookups unless they end in a dot.

## Prerequisites

- The cluster from [`cluster-setup`](../cluster-setup/) (`lab-k8s`), running
- `kind`, `kubectl` and `docker` on the host. The node commands (`ip`, `iptables`, `conntrack`, `crictl`, `curl`) are already in the kind node image.
- Internet access from Docker, to pull `registry.k8s.io/e2e-test-images/agnhost:2.60` and `busybox:1.37`
- The [`networking/`](../../networking/) labs help, since each step points back to one of them, but they don't need to have been run

## Safety

Kubernetes objects are created in the namespace `lab-networking`, and `./run.sh cleanup` deletes that namespace. Every kubectl command passes `--context kind-lab-k8s`, so nothing acts on another cluster. The commands run in the kind nodes with `docker exec` only read state (`ip`, `iptables-save`, `conntrack -L`, `crictl`), apart from one `curl` to the Service from a node in Step 9; nothing on the host itself changes. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`namespace.yaml`](namespace.yaml) | The namespace `lab-networking` |
| [`deployment.yaml`](deployment.yaml) | `lab-web`: two agnhost pods, spread over the two workers, answering on port 8080 (`/hostname`, `/clientip`) |
| [`pod-client.yaml`](pod-client.yaml) | `lab-client`: a busybox pod pinned to `lab-k8s-worker` |
| [`service.yaml`](service.yaml) | `lab-web`: ClusterIP, port 80 to target port `http` |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # delete the namespace lab-networking
```

## Steps

`./run.sh` runs steps 1-11. Step 12 runs only with `./run.sh cleanup`. `kubectl apply` changes nothing when an object already matches its file, so the script is safe to re-run. The node commands run on `lab-k8s-worker`, where the client pod is.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and the cluster | Verifies kind, kubectl and docker, and that the cluster `lab-k8s` exists; lists its nodes with their IPs; checks that kube-proxy and CoreDNS are ready |
| 2 | Create the namespace | `kubectl apply -f namespace.yaml` |
| 3 | Start pods on both workers and a Service | Two agnhost pods (one per worker), the client and the Service; each node's IP and podCIDR |
| 4 | Look inside the client pod's network namespace | `ip addr` and `ip route` from inside the pod, then the same namespace from the node with `ip netns` |
| 5 | Find the pod's veth on the node | The node interface paired with the pod's `eth0`, the veths with their shared gateway address, the pod's `/32` route, no bridge, and kindnet's CNI config |
| 6 | Follow a request to a pod on the other node | The node's routes to the other nodes' podCIDRs, `ip route get`, `ip_forward`, and a request whose `/clientip` shows no NAT |
| 7 | See when traffic leaving a pod is masqueraded | The `KIND-MASQ-AGENT` rules: pod IPs return unchanged, everything else is masqueraded |
| 8 | Read kube-proxy's rules for the Service | The `KUBE-SERVICES`, `KUBE-SVC` and `KUBE-SEP` rules for `lab-web`, and how the probabilities change at three replicas |
| 9 | Watch the DNAT in the connection tracking table | Requests to the ClusterIP from the client, their conntrack entries, and the same request from the node, which is masqueraded |
| 10 | Follow a DNS query to CoreDNS | The pod's `resolv.conf`, the `kube-dns` Service and its rules, the Corefile, and `nslookup` through the Service and to a CoreDNS pod directly |
| 11 | Map it to the networking labs | A table of each piece, its value in this cluster, and the networking lab that built it by hand |
| 12 | Clean up | Deletes the namespace `lab-networking` |

## Running the commands by hand

```bash
alias k='kubectl --context kind-lab-k8s -n lab-networking'   # shorter commands for this lab
kubectl --context kind-lab-k8s apply -f namespace.yaml
k apply -f deployment.yaml -f pod-client.yaml -f service.yaml
k get pods -o wide
kubectl --context kind-lab-k8s get nodes -o custom-columns=NODE:.metadata.name,POD-CIDR:.spec.podCIDR
k exec lab-client -- ip addr show eth0
k exec lab-client -- cat /sys/class/net/eth0/iflink       # the node-side interface number
docker exec -it lab-k8s-worker bash                         # a shell on the node; then:
  ip netns list
  ip -br addr show type veth
  ip route
  cat /etc/cni/net.d/10-kindnet.conflist
  iptables-save -t nat | grep -e KIND-MASQ-AGENT -e lab-networking/lab-web
  iptables -t nat -L KUBE-SVC-<id> -n                      # the id from the grep above
  conntrack -L -p tcp -d <cluster-ip>
k exec lab-client -- wget -qO- http://<cluster-ip>/clientip
k exec lab-client -- cat /etc/resolv.conf
k exec lab-client -- nslookup lab-web.lab-networking.svc.cluster.local
kubectl --context kind-lab-k8s delete namespace lab-networking
```

## You've got it when

You can map every piece to the `networking/` labs: the pod's network namespace (lab 2), its veth pair (lab 3), the routes between nodes and `ip_forward` (lab 5), the masquerade for traffic leaving the cluster (lab 6), the CNI plugin that wires each pod (lab 7), and why this cluster needs no VXLAN overlay (lab 9). You can read a Service's `KUBE-SVC` and `KUBE-SEP` chains and say which pod a connection can go to and with what probability, find that connection in conntrack, and say which hops a DNS query takes from a pod to CoreDNS.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../cluster-setup/run.sh` first.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** the cluster's networking pods are failing, so Services and DNS names wouldn't work. Run `kubectl --context kind-lab-k8s -n kube-system logs <kube-proxy-pod> --previous`. If it says `too many open files`, another kind cluster is running too (after a reboot Docker restarts every kind node) and the host's inotify limit is too low for both: stop the other cluster's node container, or raise the limit (see the Troubleshooting section of [`cluster-setup`](../cluster-setup/README.md)). Then restart the pods: `kubectl --context kind-lab-k8s -n kube-system delete pod -l k8s-app=kube-proxy` and `kubectl --context kind-lab-k8s -n kube-system rollout restart deployment/coredns`.
- **Both `lab-web` pods land on the same worker, or one stays `Pending`:** the spread constraint needs both workers to be schedulable. Check `kubectl --context kind-lab-k8s get nodes` for a cordoned worker.
- **Step 4 or 11 fails at `ip netns identify`:** the node can't map the pod's process to a named namespace. Check `docker exec lab-k8s-worker crictl pods --namespace lab-networking`, and that `ip netns list` on the node shows `cni-…` entries.
- **Step 8 shows no rules for `lab-web`:** kube-proxy hasn't synced yet, or isn't running on that node. Wait a few seconds and re-run, and check `kubectl --context kind-lab-k8s -n kube-system get pods -l k8s-app=kube-proxy -o wide`.
- **Step 9's conntrack list is empty:** the connections ended and their entries expired. Run the requests again and list straight after; entries stay about two minutes in `TIME_WAIT`.
- **The rules look different from the README:** kube-proxy may run in `ipvs` or `nftables` mode on other clusters. Check `kubectl --context kind-lab-k8s -n kube-system get configmap kube-proxy -o yaml | grep mode`; this lab expects `iptables`.
