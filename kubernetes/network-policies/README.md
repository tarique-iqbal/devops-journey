# Network policies

Lock down the app from the [`microservices`](../microservices/) lab so that each part accepts only the connections it needs. You'll measure who can reach what, deny all incoming traffic, open it again path by path (Gateway to frontend and API, API to database), deny outgoing traffic and allow DNS back, see the AND/OR trap in policy selectors, and look at the nftables rules that enforce it all on a node. It is lab 19 of the Kubernetes labs and uses the cluster from [`cluster-setup`](../cluster-setup/) with lab 15's app running.

## What you learn

- That Kubernetes allows all pod-to-pod traffic until a NetworkPolicy says otherwise
- How a policy selects pods, and the default-deny pattern for ingress and egress
- How to allow traffic by pod labels, namespace labels and ports
- Why a connection needs egress at the client and ingress at the server once both are locked down, and why DNS must be allowed explicitly
- The difference between one `from` item with two selectors (AND) and two items (OR)
- That the CNI plugin enforces policies, and that a CNI without support ignores them silently
- How to test a policy set with a connection matrix

## Key concepts

- **Default allow:** the Kubernetes network model lets every pod reach every other pod, in any namespace. Without policies, a compromised pod anywhere can connect to your database; only the database's own authentication stands in the way.
- **NetworkPolicy:** a namespaced object that selects pods with `podSelector` and lists what may come in (`ingress`, each rule with `from` and `ports`) and go out (`egress`, with `to` and `ports`). `policyTypes` says which directions the policy covers. Rules only allow; there is no deny rule.
- **Isolation:** a pod becomes isolated for a direction as soon as any policy selects it for that direction; from then on only the union of what all such policies allow gets through. Pods that no policy selects stay fully open. Replies to an allowed connection are always allowed (policies are stateful).
- **Default deny:** a policy with `podSelector: {}` and a `policyTypes` but no rules isolates every pod in the namespace. Add it first, then add one allow policy per needed path: the result is an explicit list of the app's connections.
- **Peers:** `podSelector` (pods in the policy's namespace), `namespaceSelector` (all pods in matching namespaces; `kubernetes.io/metadata.name` is set on every namespace automatically), both in one item (pods matching both: AND), or `ipBlock` (CIDRs, for traffic to or from outside the cluster). Several items in a `from` or `to` list are OR. Ports can be numbers or the pod's port names, and refer to the pod's port, not the Service's.
- **Egress and DNS:** once egress is denied, a pod can't even resolve names: allow UDP and TCP 53 to CoreDNS. For pod-to-pod traffic with both sides locked down, the client needs an egress rule and the server an ingress rule.
- **Enforcement:** the API server only stores policies; the CNI plugin enforces them on each node. Calico, Cilium and the AWS VPC CNI (with its network policy agent) do; flannel alone does not, and silently ignores them. kind's default CNI, kindnet, enforces them with nftables (the `kube-network-policies` project). Traffic from a pod's own node, such as the kubelet's probes, is usually always allowed.
- **Beyond NetworkPolicy:** the API can't match host names, HTTP paths or the identity of a workload, and has no cluster-wide policy. CNIs add their own kinds for that (Calico's `GlobalNetworkPolicy`, Cilium's `CiliumNetworkPolicy` with layer 7 rules), service meshes add identity-based mTLS policies, and SIG Network is working on cluster-wide `AdminNetworkPolicy`.

## Prerequisites

- The cluster from [`cluster-setup`](../cluster-setup/) (`lab-k8s`), running
- The app from [`microservices`](../microservices/) installed and running (its Steps 1-9 at least), and not cleaned up; this lab protects it rather than deploying its own
- `kind`, `kubectl`, `docker` and `curl` on the host
- Internet access, to pull `busybox:1.37`

## Safety

The lab adds the namespace `lab-netpol` (label `lab=network-policies`) with two test pods, and in lab 15's namespace `lab-microservices` the test pod `lab-probe` and the NetworkPolicies `lab-deny-ingress`, `lab-allow-gateway`, `lab-allow-api-to-valkey`, `lab-deny-egress`, `lab-allow-dns`, `lab-allow-api-egress` and `lab-allow-monitor`, all labeled `lab=network-policies`. Between Step 4 and Step 6, and again briefly in Step 7, the lab 15 app is partly down on purpose. `./run.sh cleanup` deletes the policies by label, the test pod and `lab-netpol`, which leaves the lab 15 app running and open as before; lab 15's own cleanup removes the app. Step 1 stops if the app's namespace already has NetworkPolicies. Every kubectl command passes the `kind-lab-k8s` context; Step 9 only reads the nftables rules of a node. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`namespace.yaml`](namespace.yaml) | The namespace `lab-netpol` |
| [`test-pods.yaml`](test-pods.yaml) | `lab-intruder` and `lab-monitor` (`role=monitor`) in `lab-netpol`, `lab-probe` in `lab-microservices` |
| [`deny-ingress.yaml`](deny-ingress.yaml) | `lab-deny-ingress`: no incoming traffic to any pod of the app |
| [`allow-gateway.yaml`](allow-gateway.yaml) | `lab-allow-gateway`: Envoy's namespace to the frontend and API on port `http` |
| [`allow-api-to-valkey.yaml`](allow-api-to-valkey.yaml) | `lab-allow-api-to-valkey`: only API pods to Valkey on 6379 |
| [`deny-egress.yaml`](deny-egress.yaml) | `lab-deny-egress`: no outgoing traffic from any pod of the app |
| [`allow-dns.yaml`](allow-dns.yaml) | `lab-allow-dns`: every pod to CoreDNS on 53 UDP and TCP |
| [`allow-api-egress.yaml`](allow-api-egress.yaml) | `lab-allow-api-egress`: API pods out to Valkey on 6379 |
| [`allow-monitor-and.yaml`](allow-monitor-and.yaml) | `lab-allow-monitor`: pods with `role=monitor` in `lab-netpol` (AND) to the frontend |
| [`allow-monitor-or.yaml`](allow-monitor-or.yaml) | The same name written as OR: all of `lab-netpol`, or `role=monitor` pods in the app's namespace |

## Quick start

```bash
../microservices/run.sh -y   # if the app isn't running yet
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # remove the policies and test pods; the app stays
```

## Steps

`./run.sh` runs steps 1-9. Step 10 runs only with `./run.sh cleanup`. Run cleanup before running the lab again: Step 1 stops if policies are left over. Each matrix takes up to about a minute, since a blocked connection waits 3 seconds to time out.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools, the cluster and the lab 15 app | Verifies kind, kubectl, docker and curl, the cluster, kube-proxy and CoreDNS, that the app runs with a Gateway address and has no policies yet |
| 2 | Start the test pods | `lab-intruder`, `lab-monitor`, `lab-probe` |
| 3 | See that everything can reach everything | The first matrix: every source reaches the frontend, the API and Valkey |
| 4 | Deny all incoming traffic | Everything blocked, the Gateway answers `503` or times out |
| 5 | Allow the Gateway | The page works, `/api` doesn't: the API is unready because it can't reach Valkey |
| 6 | Allow only the API to reach Valkey | The app works; the matrix shows only the needed paths open |
| 7 | Deny outgoing traffic, then allow DNS and the API's connection | DNS fails and the API goes unready; with the two allow policies it recovers |
| 8 | AND versus OR | The AND policy admits `lab-monitor` only; the OR version admits `lab-intruder` too; AND restored |
| 9 | Look at the enforcement on a node | kindnet's nftables table on the node running Valkey, and `describe networkpolicy` |
| 10 | Clean up | The policies, `lab-probe` and `lab-netpol`; the app stays |

The matrix after Step 7 is the goal:

| From | lab-frontend | lab-api | lab-valkey |
|------|--------------|---------|------------|
| `lab-netpol/lab-intruder` | blocked | blocked | blocked |
| `lab-netpol/lab-monitor` | blocked (open after Step 8) | blocked | blocked |
| `lab-microservices/lab-probe` | blocked | blocked | blocked |
| `lab-frontend` pods | blocked | blocked | blocked |
| `lab-api` pods | blocked | blocked | open |

and through the Gateway, both the page and `/api/info` answer `200`.

## Running the commands by hand

```bash
kubectl --context kind-lab-k8s apply -f namespace.yaml -f test-pods.yaml
kubectl --context kind-lab-k8s -n lab-netpol exec lab-intruder -- wget -q -T 3 -O- http://lab-api.lab-microservices/api/health
kubectl --context kind-lab-k8s -n lab-netpol exec lab-intruder -- sh -c "printf 'PING\r\n' | nc -w 3 lab-valkey.lab-microservices 6379"
kubectl --context kind-lab-k8s apply -f deny-ingress.yaml
kubectl --context kind-lab-k8s apply -f allow-gateway.yaml -f allow-api-to-valkey.yaml
kubectl --context kind-lab-k8s apply -f deny-egress.yaml -f allow-dns.yaml -f allow-api-egress.yaml
kubectl --context kind-lab-k8s apply -f allow-monitor-and.yaml
kubectl --context kind-lab-k8s -n lab-microservices get networkpolicies
kubectl --context kind-lab-k8s -n lab-microservices describe networkpolicy lab-allow-api-to-valkey
docker exec lab-k8s-worker nft list table inet kindnet-network-policies
./run.sh cleanup
```

## You've got it when

You can write the policies for an app from a list of its connections, starting from default deny, and prove with a matrix that exactly those connections work. You can explain why the API went unready in Step 5, why DNS broke in Step 7, why one dash in Step 8 opened the frontend to a whole namespace, and what happens to your policies on a CNI that doesn't enforce them.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../cluster-setup/run.sh` first.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** the cluster's networking pods are failing. Run `kubectl --context kind-lab-k8s -n kube-system logs <kube-proxy-pod> --previous`. If it says `too many open files`, another kind cluster is running too (after a reboot Docker restarts every kind node) and the host's inotify limit is too low for both: stop the other cluster's node container, or raise the limit (see the Troubleshooting section of [`cluster-setup`](../cluster-setup/README.md)). Then restart the pods: `kubectl --context kind-lab-k8s -n kube-system delete pod -l k8s-app=kube-proxy` and `kubectl --context kind-lab-k8s -n kube-system rollout restart deployment/coredns`.
- **Step 1 stops because the app isn't installed or has no Gateway address:** run `../microservices/run.sh` and leave it running.
- **Step 1 stops because policies already exist:** an earlier run wasn't cleaned up; run `./run.sh cleanup`.
- **In Step 4 nothing is blocked:** the CNI doesn't enforce policies. Check that the nodes run kindnet with policy support: `docker exec lab-k8s-worker nft list tables` should list `inet kindnet-network-policies`. A cluster built with another CNI (or `disableDefaultCNI`) needs one that enforces policies, such as Calico.
- **In Step 4 the app's pods turn unready:** this CNI also blocks the kubelet's probes from the node. Add a policy that allows ingress from an `ipBlock` covering the nodes' addresses (the `kind` Docker network, `docker network inspect kind`); the later steps then work as described.
- **The API stays unready after Step 6 or 7:** check both ends: `kubectl --context kind-lab-k8s -n lab-microservices get networkpolicies`, and from the API pod `timeout 8 getent hosts lab-valkey` (DNS) and `printf 'PING\r\n' | nc -w 3 lab-valkey 6379` (the connection).
- **The Gateway answers `503` with everything else open:** Envoy runs in `lab-envoy-gateway`; check that the namespace is spelled the same in `allow-gateway.yaml` and that the frontend and API pods name their port `http`.
