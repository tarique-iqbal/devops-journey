# Kubernetes foundations

Six ideas sit under every lab. Each lab's `LESSON.md` builds on them instead of repeating them, so read this page once before the labs and come back when a lesson links here.

1. [A database of desired state, and controllers that make it real](#1-a-database-of-desired-state-and-controllers-that-make-it-real)
2. [The parts of a cluster](#2-the-parts-of-a-cluster)
3. [Everything is an API object](#3-everything-is-an-api-object)
4. [The reconcile loop](#4-the-reconcile-loop)
5. [Labels connect objects](#5-labels-connect-objects)
6. [The network model](#6-the-network-model)

## 1. A database of desired state, and controllers that make it real

The most useful one-sentence description of Kubernetes is this:

> Kubernetes is a database of what you *want* (desired state), plus a set of programs that keep changing the world until it matches.

You never tell Kubernetes "start a container on node 2". You write "I want three copies of this web server" into the database. Then a chain of programs, each with one small job, works out the rest: how many pods are missing, where to put them, how to start them. They keep doing it when a node dies at 3 a.m. and you're asleep.

This is the difference between **imperative** ("do this now") and **declarative** ("this is how it should be"). A shell script is imperative: if a step fails halfway, you're left with half a result. A declarative system keeps comparing *wanted* with *actual* and fixes the difference, so a failure is just one more difference to fix.

Almost every "why does Kubernetes do X?" question has the same answer: because something compared desired state with actual state and acted on the difference.

## 2. The parts of a cluster

```
                       you: kubectl, Helm, CI ...
                                 |
                                 | HTTPS (REST + watch)
                                 v
  +--------------------- control plane --------------------------+
  |                                                              |
  |   kube-apiserver  <------->  etcd                            |
  |     ^    ^    ^              (the database: every object)    |
  |     |    |    |                                              |
  |     |    |    +-- kube-scheduler        (picks a node for    |
  |     |    |                               each new pod)       |
  |     |    +------- kube-controller-manager (Deployment,       |
  |     |                                      ReplicaSet,       |
  |     |                                      EndpointSlice ... |
  |     |                                      controllers)      |
  +-----|--------------------------------------------------------+
        | watch + update (every component talks ONLY to the API server)
  +-----|------------------ each node ---------------------------+
  |     v                                                        |
  |   kubelet  ---> container runtime (containerd) ---> pods     |
  |   kube-proxy  (Service rules in iptables/nftables)           |
  |   CNI plugin  (gives each pod its network interface and IP)  |
  +--------------------------------------------------------------+
```

| Part | Job | What breaks without it |
|------|-----|------------------------|
| **kube-apiserver** | The only door. It checks who you are (authentication), what you may do (RBAC, lab 18) and whether the object is valid (admission), then stores it in etcd. It also serves *watches*: a client asks to be told about every change to a kind of object | Nothing can be read or changed; running pods keep running |
| **etcd** | A small, consistent key-value database holding every object. Only the API server talks to it | The cluster loses its memory. That's why lab 21 backs it up |
| **kube-scheduler** | Watches for pods with no node and picks one, based on free resources and rules (lab 16) | New pods stay `Pending` forever (lab 22, case 17) |
| **kube-controller-manager** | Runs dozens of controllers in one process, each reconciling one kind of object (section 4) | Deployments stop creating pods, Services stop getting endpoints |
| **kubelet** | The agent on every node. Watches for pods assigned to *its* node, starts their containers through the runtime, runs probes, reports status | That node's pods aren't started or restarted; the node goes `NotReady` |
| **container runtime** | Actually pulls images and runs containers (containerd in kind and EKS) | No containers |
| **kube-proxy** | Watches Services and EndpointSlices, and writes the rules that make Service IPs work (the Services lesson) | Service IPs stop working; pod IPs still do |
| **CNI plugin** | Gives each new pod a network interface and an IP, and makes pods reachable across nodes (kindnet in kind, lab 9) | Pods stay in `ContainerCreating` |
| **CoreDNS** | A normal Deployment in `kube-system` that answers DNS for Service names | Names stop resolving; IPs still work (lab 22, case 14) |

Two things to notice:

- **The components don't call each other.** The scheduler doesn't tell the kubelet "start this pod". It writes the node name into the pod object, and the kubelet, which is watching, notices. Every component reads and writes objects through the API server, nothing else. That's why you can see and debug everything with `kubectl`: the objects *are* the communication.
- **On kind, a node is a Docker container.** `docker ps` shows `lab-k8s-control-plane`, `lab-k8s-worker` and `lab-k8s-worker2`. Inside each one run a kubelet and containerd, and your pods run inside that. The control plane components run as pods in `kube-system` (lab 1 shows them). On EKS, AWS runs the control plane and you never see it.

## 3. Everything is an API object

Pods, Services, Deployments, nodes, namespaces, even permissions: each is an *object* in the API with the same shape:

```yaml
apiVersion: apps/v1          # which API group and version defines this kind
kind: Deployment             # what it is
metadata:                    # identity: name, namespace, labels, annotations, owner
  name: lab-web
  namespace: lab-services
  labels: {app: lab-web}
spec:                        # what YOU want (desired state)
  replicas: 3
  ...
status:                      # what IS (written by controllers, never by you)
  readyReplicas: 3
```

- **`spec` versus `status`** is section 1 in YAML form. You write `spec`; controllers write `status`. When they differ, something is still working, or something is stuck.
- **Namespaced or cluster-wide:** most objects live in a namespace (pods, Services, Deployments); some don't (nodes, namespaces themselves, PersistentVolumes, CRDs). `kubectl api-resources` lists which is which.
- **kubectl is just an HTTP client.** `kubectl get pods -v=6` shows the REST calls it makes. `kubectl apply -f x.yaml` sends the file to the API server, nothing more. What happens next is done by controllers.
- **The API is extensible.** A CustomResourceDefinition adds a new kind (lab 23); Gateway API (lab 11) and Traefik (lab 10) do exactly that.

## 4. The reconcile loop

A **controller** is a program that runs one loop, forever:

```
   +--> watch: what objects of my kind exist, and what do they want?   (spec)
   |    observe: what actually exists?                                 (other objects, the world)
   |    act: create, update or delete things to close the gap
   |    report: write what I see into status
   +----------------------------------------------------------------- repeat
```

Controllers are **level-triggered**, not edge-triggered. They don't react to "a pod was deleted" as an event to handle once. They look at the current state ("I want 3, I see 2") and act on that. So if a controller crashes or misses an event, it fixes things the next time it looks. That's what makes the system self-healing.

The best way to see it is to follow one `kubectl apply` of a Deployment through the chain:

```
kubectl apply deployment.yaml
   |
   v
API server stores Deployment "lab-web" (replicas: 3)
   |
   |  Deployment controller: "no ReplicaSet for this template" -> creates ReplicaSet lab-web-7d4b9
   v
ReplicaSet lab-web-7d4b9 (replicas: 3)
   |
   |  ReplicaSet controller: "want 3 pods, see 0" -> creates 3 Pods (no node yet)
   v
Pod lab-web-7d4b9-abcde  (spec.nodeName: empty)
   |
   |  scheduler: "unscheduled pod" -> writes spec.nodeName = lab-k8s-worker
   v
Pod lab-web-7d4b9-abcde  (spec.nodeName: lab-k8s-worker)
   |
   |  kubelet on lab-k8s-worker: "a pod for me" -> CNI gives it an IP, containerd starts it,
   |                                               probes pass -> status Ready
   v
EndpointSlice controller: "a ready pod matches Service lab-web" -> adds its IP
   |
   v
kube-proxy on every node: "the EndpointSlice changed" -> rewrites the Service rules
```

That's six independent programs, none calling another, each watching objects and writing objects. `kubectl get events -n lab-services --sort-by=.lastTimestamp` shows the trail they leave.

Labs where you watch a loop work: lab 4 (delete a pod, the ReplicaSet recreates it), lab 5 (a rollout is two ReplicaSets being scaled), lab 6 (EndpointSlices follow pods), lab 17 (the HPA is a controller that changes `replicas`), and lab 23, where you write a controller yourself.

## 5. Labels connect objects

Objects don't find each other by name. They find each other by **labels** (key-value pairs in `metadata.labels`) and **selectors** (queries over labels).

```
Deployment lab-web    selector: app=lab-web  --manages-->  pods labeled app=lab-web
Service    lab-web    selector: app=lab-web  --routes to-> pods labeled app=lab-web (ready ones)
NetworkPolicy         podSelector: app=lab-web --protects-> pods labeled app=lab-web
```

This loose coupling has consequences that surprise everyone at first:

- **A Service doesn't know which Deployment it serves.** It serves whatever pods carry the label. Two Deployments with the same label share a Service (that's how a canary works, lab 11). A typo in the label means a Service with no endpoints and no error (lab 22, case 10).
- **Relabel a pod and it leaves.** Its ReplicaSet stops counting it (and starts a replacement), and its Service stops sending it traffic. Lab 4 does this on purpose to debug a pod without traffic.
- **Ownership is separate from selection.** `metadata.ownerReferences` records which object created which (ReplicaSet owns Pod). That's what deletes the pods when you delete the Deployment (garbage collection, lab 4). Labels say who *selects* it; owner references say who *owns* it.

Namespaces (lab 3) are the other grouping: they divide names, permissions (lab 18) and quotas (lab 20), but they are **not** a network boundary. Pods in different namespaces reach each other freely unless a NetworkPolicy (lab 19) says otherwise.

## 6. The network model

Kubernetes makes three promises and leaves *how* to plugins:

1. **Every pod gets its own IP address.** Containers in one pod share it, and reach each other on `localhost`.
2. **Every pod can reach every other pod by its IP, on any node, without NAT.** The IP a pod sees for itself is the IP others use.
3. **Agents on a node (kubelet) can reach all pods on that node.**

The CNI plugin keeps promises 1 and 2. In kind it is kindnet: one veth pair per pod and a route per node (lab 9). On EKS it is the VPC CNI, where pod IPs are real VPC addresses.

Pod IPs change every time a pod is replaced, so nobody should configure a pod IP anywhere. On top of the pod network, Kubernetes adds:

- **Services:** a stable virtual IP and DNS name in front of a set of pods (the Services lesson, lab 6).
- **DNS:** CoreDNS answers `<service>.<namespace>.svc.cluster.local` (lab 6).
- **The way in from outside:** NodePort and LoadBalancer Services (lab 6), Ingress (lab 10) and Gateway API (lab 11).
- **Restrictions:** NetworkPolicy (lab 19), because the default is that everything can talk to everything.

The address ranges in `lab-k8s` (kind's defaults):

| Range | What | Where it lives |
|-------|------|----------------|
| `10.244.0.0/16` | Pod IPs, one `/24` per node | Real addresses on veth interfaces inside the nodes |
| `10.96.0.0/16` | Service ClusterIPs (`10.96.0.1` is the API server, `10.96.0.10` is CoreDNS) | Virtual: no interface has them, only kube-proxy's rules |
| The `kind` Docker network (`172.x.0.0/16`) | Node IPs | The Docker containers that are the nodes; reachable from the Linux host |

The [`networking/`](../networking/) labs build every Linux piece of this by hand: namespaces, veth pairs, bridges, routes, NAT, a CNI in bash, VXLAN.

## Where to look

| Question | Command |
|----------|---------|
| What exists, and is it healthy? | `kubectl get <kind> -o wide` |
| What does it want, and what happened to it? | `kubectl describe <kind> <name>` (spec, status, and **events** at the bottom) |
| What did the controllers do, in order? | `kubectl get events --sort-by=.lastTimestamp` |
| What did the app say? | `kubectl logs <pod>` (`--previous` for the crashed one) |
| The full object, as stored | `kubectl get <kind> <name> -o yaml` |
| What fields exist, and what do they mean? | `kubectl explain deployment.spec.strategy` |

Lab 22 turns this into a method.

## Check yourself

1. You run `kubectl delete pod` on a pod from a Deployment and it comes back with a new name. Which controller recreated it, and how did it know?
2. The scheduler is down. You create a Deployment. Which objects exist a minute later, and in what state?
3. Why is it safe to run `kubectl apply -f` with the same file ten times?
4. A Service has no endpoints but the pods are Running. Name the first thing you'd compare.
5. Why can't you configure one pod to talk to another by its IP?

<details>
<summary>Answers</summary>

1. The ReplicaSet controller. It watches pods matching its selector, saw 2 where `spec.replicas` says 3, and created one. The name is new because it's a new pod, not a restarted one.
2. The Deployment, its ReplicaSet and the pods all exist, because the controller manager created them. The pods are `Pending`, with no `nodeName`, since nobody assigned a node.
3. `apply` sends desired state. If the stored object already matches, nothing changes. It describes an end state rather than an action.
4. The Service's `selector` against the pods' `labels`. Then whether the pods are Ready.
5. Pod IPs change whenever a pod is replaced, which happens on every rollout, eviction or crash. Use a Service name.

</details>

## Further reading

- [Kubernetes components](https://kubernetes.io/docs/concepts/overview/components/)
- [Objects in Kubernetes](https://kubernetes.io/docs/concepts/overview/working-with-objects/)
- [Controllers](https://kubernetes.io/docs/concepts/architecture/controller/)
- [Labels and selectors](https://kubernetes.io/docs/concepts/overview/working-with-objects/labels/)
- [The Kubernetes network model](https://kubernetes.io/docs/concepts/services-networking/#the-kubernetes-network-model)
