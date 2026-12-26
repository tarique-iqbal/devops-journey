# Lesson: Cluster setup

Read this before running the lab. It assumes the [foundations](../FOUNDATIONS.md), especially section 2 (the parts of a cluster). That section says *what* each component does; this lesson is about *how a cluster comes into existence*, and how you reach it. The [README](README.md)'s Key concepts are the short reference for later.

**In short:** a cluster is a set of machines (nodes) with an agent on each and a control plane that runs everything else. Building one means certificates for every component, starting the control plane, joining the other nodes, adding pod networking and DNS, and giving you credentials. kind does all of it with kubeadm, running each node as a Docker container on your laptop. The control plane starts itself from files on the node (static pods), and kubectl finds and trusts the cluster through your kubeconfig file.

## 1. The problem

Kubernetes is a distributed system: an API server, a database, a scheduler, controllers, and an agent on every machine, all talking over TLS (encrypted connections in which each side can check the other's identity). Before you can run a single pod, someone has to:

- **create machines** and install a container runtime (the program that runs containers) and kubelet (the Kubernetes agent on each machine) on each;
- **create a certificate authority** (a key that signs certificates, so whoever trusts it trusts what it signed), and a certificate for every component, because every connection is mutually authenticated (each side proves who it is to the other);
- **start the control plane**, which has a chicken-and-egg problem: Kubernetes runs pods, but the control plane *is* pods, so who starts them before Kubernetes exists?
- **join the other machines**, so their kubelets trust the API server and the API server trusts them;
- **install the add-ons** a cluster needs but Kubernetes doesn't include: pod networking (CNI, the plugin that gives each pod its network) and DNS (so programs find each other by name);
- **give you credentials** to talk to it.

On a managed service such as Amazon EKS, the cloud provider runs the control plane and a tool such as `eksctl` does the rest. Here, **kind** (Kubernetes in Docker) does all of it on your laptop, using the same tool real clusters use: **kubeadm**, Kubernetes' official tool for setting up a cluster.

## 2. The mental model: nodes as containers

```
 Linux host
 +---------------------------------------------------------------------------+
 |  Docker                                                                   |
 |  +------------------------+  +------------------------+  +---------------+|
 |  | container:             |  | container:             |  | container:    ||
 |  | lab-k8s-control-plane  |  | lab-k8s-worker         |  | lab-k8s-      ||
 |  |  systemd               |  |  systemd               |  |  worker2      ||
 |  |  kubelet               |  |  kubelet               |  |  (same as     ||
 |  |  containerd            |  |  containerd            |  |   worker)     ||
 |  |   +- etcd         pod  |  |   +- kube-proxy   pod  |  |               ||
 |  |   +- apiserver    pod  |  |   +- kindnet      pod  |  |               ||
 |  |   +- scheduler    pod  |  |   +- your pods         |  |               ||
 |  |   +- ctrl-manager pod  |  |                        |  |               ||
 |  |   +- CoreDNS, kube-proxy, kindnet                   |  |               ||
 |  +------------------------+  +------------------------+  +---------------+|
 |        ^ port 127.0.0.1:<random> forwarded to the API server's 6443       |
 +--------|------------------------------------------------------------------+
     kubectl
```

Each "node" is a Docker container built from the `kindest/node` image. It boots `systemd` (the program that starts and supervises services on Linux) like a small virtual machine, and runs its own containerd and kubelet. Your pods are containers inside that container. Apart from that nesting, everything is real Kubernetes: the same binaries, the same kubeadm bootstrap, the same API. What you learn here transfers to any cluster.

What kind does *not* give you is what a cloud adds: real load balancers (lab 6 uses `cloud-provider-kind`), cloud disks (lab 12 uses a local-path provisioner), and nodes that can be added on demand (lab 17).

## 3. How kind builds the cluster

`kind create cluster --config kind-config.yaml` does this, in order:

1. **Starts one container per node** in `kind-config.yaml` (one control plane, two workers), all on a Docker network called `kind`.
2. **Runs `kubeadm init` on the control-plane node.** kubeadm:
   - creates a **certificate authority** and signs certificates for the API server, etcd, the kubelets and the admin user (they live in `/etc/kubernetes/pki/` on that node; lab 21 checks their expiry);
   - writes **static pod manifests** for etcd, kube-apiserver, kube-scheduler and kube-controller-manager to `/etc/kubernetes/manifests/` (section 4);
   - waits for the API server to answer, then stores the cluster's configuration and creates the CoreDNS and kube-proxy objects.
3. **Runs `kubeadm join` on each worker** with a bootstrap token (a short-lived shared secret used only for joining). The worker's kubelet uses the token once to ask for its own certificate, then registers itself as a Node object.
4. **Installs the CNI plugin** (kindnet, as a DaemonSet: one pod on every node, lab 14). Until it runs, nodes report `NotReady`, because a node without pod networking can't run pods. Watching `kubectl get nodes` during creation shows this flip.
5. **Writes a kubeconfig entry** to `~/.kube/config` and makes it the current context (section 5).

## 4. Static pods: how the control plane starts itself

The control plane runs as pods, but pods are normally created through the API server, which is one of those pods. The way out is **static pods**:

- kubelet watches a directory (`/etc/kubernetes/manifests/`) as well as the API.
- Any pod manifest in that directory is started **by kubelet directly**, with no API server, scheduler or controller involved.
- Once the API server is up, kubelet creates a read-only **mirror pod** in the API for each one (a copy that only shows the pod; changing it changes nothing), so `kubectl get pods -n kube-system` shows them (with the node name appended: `kube-apiserver-lab-k8s-control-plane`).

So the boot order is: kubelet starts, finds the manifests, starts etcd and the API server, and the rest of the cluster can then work through the API.

Consequences:

- **Deleting a static pod with kubectl does nothing lasting.** kubelet recreates the mirror immediately, because the file is still there. To stop it, you move the file away. That's exactly lab 22's case 17 (the scheduler's manifest is moved, and new pods stay `Pending`).
- **Editing the file restarts the component.** That's how you change an API server flag on a kubeadm cluster.

The other system pods are ordinary objects. kube-proxy and kindnet are **DaemonSets** (one pod per node, lab 14). CoreDNS is a **Deployment** with two replicas.

## 5. kubeconfig: how kubectl finds and trusts the cluster

kubectl reads `~/.kube/config` (or the file in `$KUBECONFIG`). It has three lists, and the **context** ties one entry from each together:

```yaml
clusters:                                  # WHERE: API server address + the CA to trust it
  - name: kind-lab-k8s
    cluster:
      server: https://127.0.0.1:41234
      certificate-authority-data: LS0t...  # the cluster CA kubeadm created
users:                                     # WHO: credentials
  - name: kind-lab-k8s
    user:
      client-certificate-data: LS0t...     # a client cert signed by that CA
      client-key-data: LS0t...             # (EKS uses an aws CLI command here instead)
contexts:                                  # WHERE + WHO (+ default namespace)
  - name: kind-lab-k8s
    context: {cluster: kind-lab-k8s, user: kind-lab-k8s}
current-context: kind-lab-k8s              # what plain 'kubectl' uses
```

- **The trust goes both ways.** kubectl checks the API server's certificate against the CA, and the API server checks kubectl's client certificate. kind's admin certificate is in the group `kubeadm:cluster-admins`, which RBAC (role-based access control: the rules for who may do what, lab 18) lets do anything.
- **`current-context` is a shared, global setting.** Every terminal using that file sees the same one. `kind create cluster` switches it to `kind-lab-k8s` without asking. If you also work with EKS, the next plain `kubectl delete` goes to whichever context is current. That's why every command in these labs passes `--context kind-lab-k8s` explicitly.
- `kubectl config get-contexts` lists them, `use-context` switches, and `kubectl config view --minify` shows only the current one (with the secrets redacted).

## 6. What a node reports

`kubectl describe node lab-k8s-worker` (Step 4) shows what the scheduler uses to place pods:

| Section | Meaning |
|---------|---------|
| **Conditions** | `Ready` (kubelet is healthy and pods can run) and pressure flags: `MemoryPressure`, `DiskPressure`, `PIDPressure`. A node that stops reporting becomes `Unknown`, then `NotReady` (lab 22, case 16) |
| **Capacity** | What the machine has: CPU, memory, max pods. In kind, every node reports the **whole host's** CPUs and memory, because a container sees the host's |
| **Allocatable** | Capacity minus what's reserved for the system: what pods may request (lab 8) |
| **Allocated resources** | The sum of the requests of the pods already there |
| **Non-terminated Pods** | What runs on it right now |
| **Taints** | "Don't schedule here unless tolerated". The control-plane node has `node-role.kubernetes.io/control-plane:NoSchedule`, which is why your pods land on the workers (lab 16) |

## 7. Talking to the API directly

Everything kubectl does is an HTTPS request ([foundations section 3](../FOUNDATIONS.md#3-everything-is-an-api-object)). Step 6 peeks underneath:

- **`kubectl get --raw '/readyz?verbose'`** asks the API server for its own health checks: its connection to etcd, its informers (the local caches of objects it keeps up to date), its admission plugins (the checks every change passes before it's stored). Each line is one check. A cluster that "feels slow" or rejects writes often shows a failing check here first.
- **`kubectl api-resources`** lists every kind the API serves, with its short name, API group and whether it's namespaced. CRDs (lab 23) add rows to this list.
- **`kubectl version`** shows the client and server versions. kubectl supports one minor version of skew in each direction.
- **The four starting namespaces:** `default` (where objects go without `-n`), `kube-system` (the cluster's own components), `kube-public` (readable by everyone, rarely used) and `kube-node-lease` (one Lease per node, renewed every few seconds as a cheap heartbeat; a node whose lease isn't renewed goes `NotReady`). kind adds `local-path-storage` for its volume provisioner.

## 8. What each step shows

| Step | What happens | What to look for |
|------|--------------|------------------|
| 1 | Checks Docker, kind, kubectl and the inotify limits (how many files the kernel lets programs watch for changes; every kubelet uses some) | Your *current* context before kind changes it |
| 2 | `kind create cluster` | The phases in the output: nodes, config, control plane, CNI, StorageClass, workers joining (section 3) |
| 3 | Contexts and `cluster-info` | The `*` moved to `kind-lab-k8s`; the API server is on `127.0.0.1:<port>`, forwarded into the control-plane container (sections 2 and 5) |
| 4 | Nodes in kubectl and in `docker ps` | The same three names in both: a node is a container. In `describe`: conditions, capacity equal to your host's, and the pods (section 6) |
| 5 | `kube-system` pods and the manifest directory | Four control-plane pods suffixed with the node name; the same four files in `/etc/kubernetes/manifests`; DaemonSets with 3 desired (section 4) |
| 6 | Version, `/readyz`, resource kinds, namespaces | Every check `ok`; the list of kinds you'll meet in later labs (section 7) |
| 7 | One nginx pod, then its namespace is deleted | It lands on a worker, not the control plane (the taint); the events show scheduled, pulling, pulled, created, started ([foundations section 4](../FOUNDATIONS.md#4-the-reconcile-loop)) |

## 9. Common misconceptions

| Belief | Reality |
|--------|---------|
| "kind is a simulator" | It's real Kubernetes, bootstrapped by kubeadm. Only the nodes are containers instead of machines |
| "The control plane is special software outside Kubernetes" | On kubeadm clusters it runs as static pods, started by kubelet from files |
| "`kubectl delete pod kube-apiserver-...` restarts the API server" | It deletes the mirror; kubelet recreates it from the file. Nothing restarts |
| "Each terminal has its own kubectl context" | The context is stored in the kubeconfig file, shared by every terminal using it |
| "A kind node with 8 CPUs means I have 24 CPUs across three nodes" | Each node reports the whole host. The three share the same 8 |
| "Nodes are Ready as soon as they start" | They're `NotReady` until the CNI plugin gives them pod networking |

## 10. Check yourself

1. Why can't the API server be an ordinary Deployment?
2. You run `kubectl delete pod -n kube-system kube-scheduler-lab-k8s-control-plane`. What happens, and why?
3. Which two things in the kubeconfig make kubectl and the API server trust each other?
4. Why does Step 7's nginx pod never land on the control-plane node?
5. A colleague runs `kind create cluster` for another project and then runs `kubectl delete namespace lab-services`. Where does the command go?

<details>
<summary>Answers</summary>

1. A Deployment needs the API server, the controller manager and the scheduler to exist already. The API server has to start before any of them, so kubelet starts it from a file (a static pod).
2. The mirror pod disappears and comes straight back. kubelet still has the manifest file and keeps the scheduler running; only moving the file stops it.
3. `certificate-authority-data`, which kubectl uses to verify the API server's certificate, and the client certificate and key, which the API server verifies against the same CA.
4. The control-plane node has a `NoSchedule` taint, and the pod has no toleration for it.
5. To the new cluster: `kind create cluster` made its context current. That's why the labs always pass `--context kind-lab-k8s`.

</details>

## Further reading

- [Cluster architecture](https://kubernetes.io/docs/concepts/architecture/)
- [Creating a cluster with kubeadm](https://kubernetes.io/docs/setup/production-environment/tools/kubeadm/create-cluster-kubeadm/): what kind runs inside its nodes
- [Static pods](https://kubernetes.io/docs/tasks/configure-pod-container/static-pod/)
- [Organizing cluster access using kubeconfig files](https://kubernetes.io/docs/concepts/configuration/organize-cluster-access-kubeconfig/)
- [Nodes](https://kubernetes.io/docs/concepts/architecture/nodes/): status, conditions, capacity, heartbeats
- [kind: quick start](https://kind.sigs.k8s.io/docs/user/quick-start/)
