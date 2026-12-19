# Troubleshooting

Go from a symptom to its cause without being told which layer is broken. A short tour shows the debugging tools: `get`, `describe`, `kubectl events --for`, logs, an ephemeral debug container in a pod without a shell, `kubectl debug node/`, the kubelet's log and `crictl` on the node, and the control plane's health checks. Then there are 17 mystery cases. `./run.sh break <n>` breaks something and tells you only the symptom, as a user or an alert would; you investigate, fix it your way and run `./run.sh check`; `hint` and `fix` help when you're stuck. The cases cover pods, scheduling, Services and DNS, access, and finally the nodes and the control plane. It is lab 22 of the Kubernetes labs and uses the cluster from [`cluster-setup`](../cluster-setup/).

## What you learn

- A repeatable order for any problem: what's the status, what do `describe` and the events say, what do the logs say, and only then the node and the control plane
- Reading container states and exit codes: `CreateContainerConfigError`, `Init:0/1`, `Terminating`, 126, 127, 137, 143
- Reading the scheduler's `FailedScheduling` message, and what it means when there is no event at all
- Following a request through a Service: selector, EndpointSlices, `targetPort`, the address the app listens on, DNS
- Telling a permission problem (`403 Forbidden`) from a network one, with `kubectl auth can-i`
- Debugging pods without a shell, and nodes without SSH
- What Kubernetes does when a node disappears, and when a control-plane component does

## Key concepts

- **The triage order:** `kubectl get` (STATUS, READY, RESTARTS, NODE), then `kubectl describe` (container State and Last State, conditions, events), then `kubectl events --for <kind>/<name>` (sorted; `get events` isn't), then `kubectl logs` (`--previous` for the run before the last restart, `-c` for one container). Events are kept for one hour. Only then the node (kubelet log, `crictl`) and the control plane.
- **Where a pod is stuck says which layer is broken:** `Pending` with a `FailedScheduling` event is the scheduler (resources, taints, selectors, volumes); `Pending` with no event at all means no scheduler ran. `ContainerCreating` and `CreateContainerConfigError` are the kubelet preparing the pod (volumes, Secrets, ConfigMaps, security context). `Init:N/M` is an init container that hasn't finished. `CrashLoopBackOff` is the app itself, after it started. `Running` but not `READY` is the readiness probe. `Terminating` for long is a finalizer or an unreachable node.
- **Exit codes:** 0 is a normal exit and 1 an app error. 126: the command was found but can't be run (not executable, wrong architecture). 127: command not found (usually from a shell: a missing tool or a typo). 128+N means killed by signal N: 137 is SIGKILL (the OOM killer, or the kubelet after the grace period when the process ignored SIGTERM), 143 is SIGTERM (a normal stop, by an app that doesn't handle it). The reason (`OOMKilled`, `Error`, `Completed`) and the events tell 137s apart. A process running as PID 1 gets no default signal handlers, so a shell script as PID 1 ignores SIGTERM unless it traps it.
- **The scheduler's message:** `0/3 nodes are available: 1 node(s) had untolerated taint {…}, 2 node(s) didn't match Pod's node affinity/selector` adds up to every node, each with the reason it was rejected. Taints are matched by key, value and effect exactly; a typo in a toleration is silently a different taint. A pod with an unbound PersistentVolumeClaim waits for the claim; the claim's own events say why it's unbound.
- **No pods at all:** when a Deployment shows `0/2` and `get pods` finds nothing, the ReplicaSet couldn't create them (a ResourceQuota, an admission webhook or policy, Pod Security). The `FailedCreate` event is on the ReplicaSet, not on any pod.
- **A Service, end to end:** the selector must match the pods' labels (or the EndpointSlice is empty); the endpoints must be ready (readiness probe); `targetPort` must be the port the container actually listens on (better: name the port); and the app must listen on `0.0.0.0`, not `127.0.0.1`, which inside a pod means the pod alone. Check each in that order: `get endpointslices`, then the pod IP directly from another pod, then `netstat -tln` inside the pod.
- **DNS:** pods resolve through the `kube-dns` Service (CoreDNS) listed in their `/etc/resolv.conf`, with search domains for their own namespace, so a short name only finds Services in the same namespace; others need `<service>.<namespace>`. If names fail but the ClusterIP works, look at CoreDNS (and at NetworkPolicies blocking port 53).
- **Access:** `403 Forbidden` with `system:serviceaccount:<ns>:<name>` in the message is RBAC, not the network. `kubectl auth can-i <verb> <resource> --as=system:serviceaccount:<ns>:<name>` asks the API directly; then check that a RoleBinding's subject names exactly that account in that namespace.
- **Finalizers:** a deleted object with finalizers gets a `deletionTimestamp` and stays until every finalizer is removed by the controller that added it. A namespace waits for everything inside it: its `NamespaceFinalizersRemaining` or `NamespaceDeletionContentFailure` condition names what's holding it. Remove the finalizer from that object, deliberately; don't force the namespace through its `/finalize` API.
- **A node goes away:** the kubelet sends a heartbeat (its Lease) every 10 s. After 40 s without one, the node controller sets `Ready` to `Unknown` and taints the node `node.kubernetes.io/unreachable`; pods tolerate that for 300 s by default, then they are evicted. They show `Terminating` until the kubelet confirms, which it can't, and their controllers start replacements elsewhere. StatefulSet pods are not replaced: the same identity must never run twice.
- **Static pods and control-plane health:** kubeadm's control plane (API server, etcd, scheduler, controller manager) runs as static pods: the kubelet on the control-plane node runs whatever manifest is in `/etc/kubernetes/manifests`, and mirrors it into the API as a pod. `kubectl get --raw '/readyz?verbose'` covers the API server and etcd only. On managed clusters (EKS) the control plane is hidden, and its logs go to CloudWatch.
- **Debug tools:** `kubectl debug <pod> --image=busybox --target=<container>` adds an ephemeral container that shares the app's process namespace: tools for a distroless image, with no restart. `kubectl debug node/<name>` runs a pod in the node's namespaces with its file system at `/host`. On the node, `journalctl -u kubelet` and `crictl` (`ps`, `logs`, `inspect`, `pods`) work even when the API server can't see the problem.

## Prerequisites

- The cluster from [`cluster-setup`](../cluster-setup/) (`lab-k8s`), running
- `kind`, `kubectl` and `docker` on the host
- Internet access, to pull `busybox:1.37`, `nginx:1.27-alpine`, `python:3.14-alpine`, `curlimages/curl:8.24.0` and `registry.k8s.io/pause:3.10`

## Safety

The lab works in `lab-troubleshoot`, plus `lab-troubleshoot-old` (case 5), `lab-troubleshoot-quota` (case 9) and `lab-troubleshoot-other` (case 13), all labeled `lab=troubleshooting`. Cases 1-13 and 15 stay inside these namespaces. Three cases break the shared cluster on purpose, ask before they do, and are best done last:

- **Case 14** scales CoreDNS to 0: no pod in the cluster can resolve names until it's fixed.
- **Case 16** stops the node container `lab-k8s-worker2` (`docker stop`): every pod on it, other labs' included, is evicted after a while, and pods with a volume on that node wait until it's back.
- **Case 17** moves the scheduler's manifest to `/etc/kubernetes/lab-kube-scheduler.yaml` on the control-plane node: no new pod anywhere gets scheduled until it's back.

`./run.sh fix <n>` repairs each one, and `./run.sh cleanup` repairs whichever is still broken (moves the manifest back, starts the node, scales CoreDNS to 2) before deleting the namespaces. If you repair one by hand, do it the same way. `break` runs its commands without printing them, so as not to give the answer away; every other command prints what it runs. Every kubectl command passes the `kind-lab-k8s` context. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | The tour (Steps 1-8), and `list`, `break`, `hint`, `check`, `fix` and `cleanup` for the cases; each step is commented with what it does and how |
| [`namespace.yaml`](namespace.yaml) | The namespace `lab-troubleshoot` |
| [`client.yaml`](client.yaml) | `lab-client`, a busybox shell to send requests from |
| [`quiet.yaml`](quiet.yaml) | `lab-quiet`, a pod with no shell, for the debug container in Step 4 |
| [`cases/`](cases/) | One directory per case: `broken.yaml` and `fixed.yaml` (whose header comment explains the cause), or `app.yaml` for the cases broken by a command. The directory names give the answers away, and so do the fixed manifests |
| [`.gitignore`](.gitignore) | Keeps `.current-case`, the number of the last case broken, out of Git |

## Quick start

```bash
./run.sh              # the tour of the tools, pausing before each step
./run.sh list         # the cases, by symptom
./run.sh break 1      # break case 1 (or 'break random')
./run.sh hint         # stuck? hints for the last case broken
./run.sh check        # solved?
./run.sh fix          # the cause, the fix and the check
./run.sh cleanup      # repair the shared cluster if needed, delete the namespaces
```

## Steps

`./run.sh` runs steps 1-8. Step 9 runs only with `./run.sh cleanup`.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and the cluster | Verifies kind, kubectl and docker, that the cluster exists, that kube-proxy and CoreDNS are ready and that no node or scheduler case is left broken |
| 2 | Create the namespace and two pods to practise on | `lab-client` (busybox) and `lab-quiet` (pause, no shell) |
| 3 | The first look | `get -o wide`, `describe`, `kubectl events --for`, the container state, the cluster's Warning events |
| 4 | Debug a pod that has no shell | `exec` fails; `kubectl debug --target` adds a busybox container that sees the app's processes |
| 5 | Debug a node with kubectl debug | A pod in the node's namespaces lists the kubelet, containerd and `/host/var/log/pods` |
| 6 | Look at a node from the host | `journalctl -u kubelet` and `crictl` through `docker exec` |
| 7 | Check the control plane | `/readyz?verbose`, `/livez`, the kube-system pods, the static pod manifests |
| 8 | Pick a case | Lists the cases and the commands |
| 9 | Clean up | Repairs CoreDNS, `lab-k8s-worker2` and the scheduler if a case left them broken, removes case 5's finalizer, deletes the namespaces |

## The cases

Break one with `./run.sh break <n>`, then investigate. `./run.sh check` tells you when it's solved, whichever way you fixed it. `break` deletes and recreates the case's objects, so a case can be repeated.

| # | Area | Symptom |
|---|------|---------|
| 1 | Pods | The pod of `lab-c01-app` never starts |
| 2 | Pods | `lab-c02-report` and `lab-c02-worker` keep restarting, each for its own reason |
| 3 | Pods | `lab-c03-web`, hardened for production, never becomes Ready |
| 4 | Pods | `lab-c04-app`'s pod has been starting for a long time |
| 5 | Pods | The namespace `lab-troubleshoot-old` was deleted, but it won't go away |
| 6 | Scheduling | `lab-c06-agent`, which must run on the control-plane node, is never scheduled |
| 7 | Scheduling | `lab-c07-web`'s pods are never scheduled |
| 8 | Scheduling | `lab-c08-db`'s pod is never scheduled |
| 9 | Scheduling | `lab-c09-api` in `lab-troubleshoot-quota` shows 0/2 ready, and it has no pods at all |
| 10 | Services | From `lab-client`, `http://lab-c10-web` doesn't answer |
| 11 | Services | From `lab-client`, `http://lab-c11-web` doesn't answer, though its pods are Ready |
| 12 | Services | From `lab-client`, `http://lab-c12-api` doesn't answer, though its pod is Running |
| 13 | DNS | `lab-c13-frontend` never becomes Ready: it can't reach its API, `lab-c13-api` |
| 14 | DNS | From `lab-client`, `http://lab-c14-web` fails with `bad address` (shared cluster) |
| 15 | Access | `lab-c15-reporter` never becomes Ready |
| 16 | Nodes | One of `lab-c16-web`'s two pods is in trouble, and other labs' pods may be too (shared cluster) |
| 17 | Control plane | New pods of `lab-c17-web` stay Pending (shared cluster) |

<details>
<summary>Answers (spoilers)</summary>

| # | Cause |
|---|-------|
| 1 | The Deployment reads the ConfigMap key `colour`; the key is `color` (`CreateContainerConfigError`) |
| 2 | `report.sh` is mounted without the execute bit (126), then calls `jq`, which busybox doesn't have (127); the worker writes `/tmp/heathy` while its liveness probe checks `/tmp/healthy`, and ignores SIGTERM, so it's killed after the grace period (137) |
| 3 | `runAsNonRoot` with an image that runs as root; then `readOnlyRootFilesystem` with nowhere writable for nginx's cache and PID file |
| 4 | The init container waits for the Service `lab-c04-db`; it's called `lab-c04-database` |
| 5 | A ConfigMap inside carries a finalizer that no controller will remove |
| 6 | The toleration's key is `node-role.kubernetes.io/controlplane`; the taint's is `control-plane` |
| 7 | `nodeSelector` pins the pods to `lab-k8s-worker3`, which doesn't exist |
| 8 | The claim asks for the StorageClass `fast-ssd`, which doesn't exist |
| 9 | A ResourceQuota on memory makes memory requests and limits mandatory; the pods have none (`FailedCreate` on the ReplicaSet) |
| 10 | The Service selects `app=lab-c10-www`; the pods are `app=lab-c10-web` |
| 11 | `targetPort: 8080`; nginx listens on 80 |
| 12 | The server listens on `127.0.0.1` |
| 13 | The short name `lab-c13-api`; the Service is in `lab-troubleshoot-other` |
| 14 | CoreDNS scaled to 0 |
| 15 | The RoleBinding's subject is `lab-c15-report`; the ServiceAccount is `lab-c15-reporter` |
| 16 | The node container `lab-k8s-worker2` was stopped |
| 17 | The scheduler's static pod manifest was moved out of `/etc/kubernetes/manifests` |

</details>

## Running the commands by hand

```bash
kubectl --context kind-lab-k8s apply -f namespace.yaml -f client.yaml -f quiet.yaml
kubectl --context kind-lab-k8s -n lab-troubleshoot describe pod lab-client
kubectl --context kind-lab-k8s -n lab-troubleshoot events --for pod/lab-client
kubectl --context kind-lab-k8s -n lab-troubleshoot logs <pod> --previous
kubectl --context kind-lab-k8s -n lab-troubleshoot debug -it lab-quiet --image=busybox:1.37 --target=app -- sh
kubectl --context kind-lab-k8s -n lab-troubleshoot debug -it node/lab-k8s-worker --image=busybox:1.37 -- sh   # then: ls /host; delete the node-debugger pod after
docker exec lab-k8s-worker journalctl -u kubelet -n 50 --no-pager
docker exec lab-k8s-worker crictl ps
kubectl --context kind-lab-k8s get --raw '/readyz?verbose'
kubectl --context kind-lab-k8s auth can-i list pods -n lab-troubleshoot --as=system:serviceaccount:lab-troubleshoot:lab-c15-reporter
kubectl --context kind-lab-k8s apply -f cases/01-missing-config-key/broken.yaml   # a case by hand (5, 14, 16 and 17 need run.sh)
./run.sh cleanup
```

## You've got it when

Given only a symptom, you find the cause with `get`, `describe`, events, logs and the node, without being told which layer is broken, and you can say why that layer: no pods at all points at the ReplicaSet, no events at all at the scheduler, endpoints that exist but don't answer at the port or the listen address, `bad address` at DNS, `403` at RBAC.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../cluster-setup/run.sh` first.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** if case 14 or 16 is still broken, run `./run.sh cleanup` (or `fix 14` / `fix 16`). Otherwise the cluster's networking pods are failing: run `kubectl --context kind-lab-k8s -n kube-system logs <kube-proxy-pod> --previous`. If it says `too many open files`, another kind cluster is running too (after a reboot Docker restarts every kind node) and the host's inotify limit is too low for both: stop the other cluster's node container, or raise the limit (see the Troubleshooting section of [`cluster-setup`](../cluster-setup/README.md)). Then restart the pods: `kubectl --context kind-lab-k8s -n kube-system delete pod -l k8s-app=kube-proxy` and `kubectl --context kind-lab-k8s -n kube-system rollout restart deployment/coredns`.
- **Other labs fail with Service names not resolving, new pods Pending, or a NotReady node:** a shared-cluster case (14, 17 or 16) is still broken; run `./run.sh cleanup` here.
- **`lab-k8s-worker2` doesn't become Ready after case 16:** the node container may have come back with a different IP address on the `kind` network. Check `docker exec lab-k8s-worker2 journalctl -u kubelet -n 30 --no-pager`; if it can't reach the API server, recreating the cluster (`../cluster-setup/run.sh cleanup`, then `../cluster-setup/run.sh`) is the reliable way back.
- **The scheduler doesn't come back after case 17:** check that `docker exec lab-k8s-control-plane ls /etc/kubernetes/manifests` lists `kube-scheduler.yaml`; if the file is still at `/etc/kubernetes/lab-kube-scheduler.yaml`, move it back with `docker exec lab-k8s-control-plane mv /etc/kubernetes/lab-kube-scheduler.yaml /etc/kubernetes/manifests/kube-scheduler.yaml`.
- **Step 4 says the container `lab-debugger` already exists:** ephemeral containers can't be removed; Step 2 recreates `lab-quiet`, so run the tour from the start, or delete the pod.
- **`./run.sh check` stays "not solved" after your fix:** it waits up to 60 s for the rollout; give a crash-looping pod time to come back from its back-off, or delete it so the new one starts at once.
