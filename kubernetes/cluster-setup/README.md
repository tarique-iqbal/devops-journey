# Cluster Setup

Create the local Kubernetes cluster that every Kubernetes lab uses, then look inside it: the nodes, the control-plane components, the API, and a first pod. The cluster is built with kind (Kubernetes in Docker), so it runs on your machine at no cost and can be deleted and recreated in minutes. It is lab 1 of the Kubernetes labs.

New to this topic? Read the [lesson](LESSON.md) first: how kind and kubeadm bootstrap a cluster, how static pods start the control plane, and how kubeconfig makes kubectl and the API server trust each other.

## What you learn

- What kind is, and how it runs a multi-node cluster as Docker containers
- What a kubeconfig context is, and how kubectl decides which cluster to talk to
- The parts of a cluster: nodes, the control plane, and the add-ons in `kube-system`
- Where the control-plane components run and how kubelet starts them as static pods
- That kubectl is an API client, and how to query the API server directly
- What happens when a pod is created: scheduling, image pull, container start, Ready

## Key concepts

- **Cluster:** a set of machines (nodes) managed as one by the Kubernetes control plane. You describe what should run, and the cluster keeps it running.
- **Node:** a machine that runs workloads. Every node runs **kubelet** (the agent that starts and watches containers), a **container runtime** (containerd here) and **kube-proxy** (which implements Services, see lab 6).
- **Control plane:** the components that manage the cluster. In this lab they all run on the `control-plane` node:
  - **kube-apiserver:** the front door. Every read and write, from kubectl or from other components, goes through its HTTPS API.
  - **etcd:** the key-value store that holds the whole cluster state. Only the API server talks to it.
  - **kube-scheduler:** picks a node for each new pod.
  - **kube-controller-manager:** runs the controllers that compare desired state with actual state and fix the difference (the reconcile loop, see lab 4).
- **Static pod:** a pod that kubelet starts from a manifest file on disk (`/etc/kubernetes/manifests`) instead of from the API. That is how the control plane can run before the API server exists.
- **Add-ons:** components every cluster needs that aren't part of Kubernetes itself. **CoreDNS** gives Services DNS names, and a **CNI plugin** (kindnet here) gives every pod an IP and connects pods across nodes.
- **kind:** a tool that runs each Kubernetes node as a Docker container and bootstraps the cluster inside them with kubeadm. It is made for local testing. The cluster behaves like a real one, apart from the node being a container.
- **kubeconfig and context:** kubectl reads `~/.kube/config`, which lists clusters, users and contexts. A context pairs a cluster with a user and a default namespace, and the current context is where kubectl commands go. kind names its context `kind-<cluster>`.
- **Namespace:** a named group of objects inside a cluster (see lab 3). Every Kubernetes lab works in its own `lab-<topic>` namespace.

## Layout

```
 your host
 +-------------------------------------------------------------------------------+
 |  kubectl --context kind-lab-k8s  --->  https://127.0.0.1:<port>               |
 |                                              |                                |
 |  Docker                                      v                                |
 |  +-----------------------------+  +----------------------+  +----------------------+
 |  | lab-k8s-control-plane       |  | lab-k8s-worker       |  | lab-k8s-worker2      |
 |  |  kube-apiserver, etcd,      |  |  kubelet, kube-proxy |  |  kubelet, kube-proxy |
 |  |  scheduler, controller-mgr  |  |  kindnet, your pods  |  |  kindnet, your pods  |
 |  |  kubelet, kube-proxy,       |  +----------------------+  +----------------------+
 |  |  kindnet, CoreDNS           |
 |  +-----------------------------+
 +-------------------------------------------------------------------------------+
```

## Prerequisites

- Docker, running, and usable by your user without `sudo`
- `kind` and `kubectl`
- About 2 GB of free memory for three nodes, and about 1 GB of disk for the node image (pulled on the first run)

## Safety

- The lab creates one kind cluster, `lab-k8s` (three Docker containers), and nothing else. `./run.sh cleanup` deletes it.
- **Creating the cluster switches your current kubectl context to `kind-lab-k8s`.** Step 1 prints your context before the switch. To go back, run `kubectl config use-context <previous-context>`. The lab's own commands always pass `--context kind-lab-k8s`, so they never act on another cluster, whatever your current context is.
- Other kind clusters on the host are not touched. Cleanup deletes only `lab-k8s`.
- No AWS, no cost, and no changes to the host's network settings.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`kind-config.yaml`](kind-config.yaml) | The cluster definition: name `lab-k8s`, one control-plane node and two workers |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # delete the cluster (only when you're done with all Kubernetes labs)
```

## Steps

`./run.sh` runs steps 1-7 and leaves the cluster running for the next labs. Step 8 runs only with `./run.sh cleanup`. The cluster is created only if it doesn't exist, so the script is safe to re-run.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools | Verifies Docker (and that the daemon runs), kind and kubectl, prints your current kubectl context, and warns if the inotify limits are too low for kind |
| 2 | Create the kind cluster | `kind create cluster --name lab-k8s --config kind-config.yaml --wait 120s` |
| 3 | Point kubectl at the cluster | `kubectl config get-contexts`, `use-context kind-lab-k8s`, `cluster-info` |
| 4 | Inspect the nodes | Waits for all nodes to be Ready, lists them, shows them as Docker containers, and describes a worker |
| 5 | Look at the control plane | The `kube-system` pods, the static pod manifests on the control-plane node, and the DaemonSets |
| 6 | Talk to the API | `kubectl version`, the API server's `/readyz` check, the namespaced resource kinds, and the default namespaces |
| 7 | Run a smoke-test pod | Runs `nginx` in the namespace `lab-cluster-setup`, waits for Ready, shows its node and IP, then deletes the namespace |
| 8 | Clean up | `kind delete cluster --name lab-k8s` |

## Running the commands by hand

```bash
kubectl config current-context                     # note it, to switch back later
kind create cluster --name lab-k8s --config kind-config.yaml --wait 120s
kind get clusters
kubectl config get-contexts
kubectl --context kind-lab-k8s cluster-info
kubectl --context kind-lab-k8s get nodes -o wide
docker ps --filter label=io.x-k8s.kind.cluster=lab-k8s     # the nodes are containers
kubectl --context kind-lab-k8s get pods -n kube-system -o wide
docker exec lab-k8s-control-plane ls /etc/kubernetes/manifests   # static pods
kubectl --context kind-lab-k8s get --raw '/readyz?verbose'
kubectl --context kind-lab-k8s api-resources
kubectl --context kind-lab-k8s create namespace lab-cluster-setup
kubectl --context kind-lab-k8s run lab-hello -n lab-cluster-setup --image=nginx:1.27 --restart=Never
kubectl --context kind-lab-k8s get pod lab-hello -n lab-cluster-setup -o wide
kubectl --context kind-lab-k8s delete namespace lab-cluster-setup
kind delete cluster --name lab-k8s                 # only when you're done with all labs
```

Tip: `kubectl config set-context --current --namespace=<ns>` sets a default namespace for the current context, so you can leave out `-n`.

## You've got it when

You can name the four control-plane components, say what each one does, and find each running as a pod in `kube-system`. You can explain why they are static pods. You can say which kubeconfig context kubectl uses and how to change it, and describe what happened between `kubectl run` and the pod becoming Ready: the API server stored it, the scheduler picked a node, and that node's kubelet pulled the image and started the container.

## Troubleshooting

- **Step 2 fails with "The kubelet is not running" or "too many open files", or a node stays `NotReady`:** each kind node runs its own kubelet and containerd, and together they need more inotify instances than many distributions allow by default (128), especially when another kind cluster is already running. Step 1 warns when the limits are low. Raise them:

  ```bash
  sudo sysctl fs.inotify.max_user_instances=512 fs.inotify.max_user_watches=524288
  ```

  To keep them after a reboot:

  ```bash
  printf 'fs.inotify.max_user_instances = 512\nfs.inotify.max_user_watches = 524288\n' | sudo tee /etc/sysctl.d/99-kind.conf
  ```

  Then run `./run.sh` again (kind removes the failed nodes itself; if `kind get clusters` still lists `lab-k8s`, run `./run.sh cleanup` first). If it still fails, create the cluster with `kind create cluster --name lab-k8s --config kind-config.yaml --retain` to keep the failed nodes, and read why the kubelet stopped with `docker exec lab-k8s-control-plane journalctl -u kubelet --no-pager | tail -50`.
- **After a reboot, Services time out and kube-proxy is in `CrashLoopBackOff`:** Docker restarts every kind node container when the host starts, including other kind clusters you had stopped. If the inotify limit was raised only with `sysctl` (not in `/etc/sysctl.d/`), it is back to 128 as well, and kube-proxy fails with `too many open files`. Either make the limit permanent (the `99-kind.conf` line above) or stop the other cluster again (`docker stop <other-cluster>-control-plane`; `docker update --restart=no <container>` keeps it stopped across reboots). Then restart the failed pods: `kubectl --context kind-lab-k8s -n kube-system delete pod -l k8s-app=kube-proxy` and `kubectl --context kind-lab-k8s -n kube-system rollout restart deployment/coredns`. Step 1 of the later labs checks for this and stops with a message.
- **`the Docker daemon is not running`:** start Docker. If it runs but you get permission errors, add your user to the `docker` group and log in again.
- **The first run is slow:** kind pulls the node image (about 1 GB) the first time. Later runs reuse it.
- **kubectl talks to the wrong cluster after the lab:** kind made `kind-lab-k8s` your current context. Switch back with `kubectl config use-context <name>` (list them with `kubectl config get-contexts`).
- **Port conflicts or a stale cluster:** run `./run.sh cleanup` and then `./run.sh` again. Check `kind get clusters` and `docker ps` for leftovers.
- **The smoke-test pod stays `Pending` or `ContainerCreating`:** run `kubectl --context kind-lab-k8s describe pod lab-hello -n lab-cluster-setup` and read the events at the bottom. An image pull problem usually means no internet access from Docker.
