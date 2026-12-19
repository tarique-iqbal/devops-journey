# Kubernetes Labs

Hands-on labs that learn Kubernetes by running it: from a first pod up to routing, storage, scheduling, autoscaling and security. Every lab runs on one local kind cluster (Kubernetes in Docker), so nothing here touches a cloud account: no cost and no credentials.

## The cluster

Lab 1 creates the cluster `lab-k8s` from [`cluster-setup/kind-config.yaml`](cluster-setup/kind-config.yaml): one control-plane node and two workers, each a Docker container running a kubelet and containerd. Every later lab reuses it and works in its own `lab-<topic>` namespace.

```
 your host
 ├── kubectl --context kind-lab-k8s ──────────────┐
 └── Docker network "kind"                        │ API (TLS)
      ├── lab-k8s-control-plane   API server, etcd, scheduler, controller manager
      │                           (tainted: no lab pods run here)
      ├── lab-k8s-worker          kubelet, containerd, kube-proxy, kindnet ── lab pods
      └── lab-k8s-worker2         kubelet, containerd, kube-proxy, kindnet ── lab pods
```

Pods get addresses from `10.244.0.0/16` (one /24 per node, routed by kindnet), Services from `10.96.0.0/16`. Storage comes from kind's default StorageClass `standard` (local-path provisioner).

## Labs

Do them in order; each phase builds on the one before.

### Fundamentals

| # | Lab | What you do |
|---|-----|-------------|
| 1 | [`cluster-setup`](cluster-setup/) | Create the kind cluster, look at the nodes, the control plane and the API, and run a first pod |
| 2 | [`pods`](pods/) | Follow a pod from manifest to container; logs, events, restart policies, sidecars, init containers, lifecycle hooks |
| 3 | [`labels-namespaces`](labels-namespaces/) | Label and select objects, add annotations, split the cluster into namespaces, give a context a default namespace |
| 4 | [`replicasets`](replicasets/) | Keep pods running, scale, release and adopt pods by label, cascade deletion, finalizers |
| 5 | [`deployments`](deployments/) | Rolling updates, a broken rollout, rollback, pause and resume, `Recreate` |
| 6 | [`services`](services/) | ClusterIP, EndpointSlices, DNS names, NodePort, LoadBalancer, ExternalName |
| 7 | [`configmaps-secrets`](configmaps-secrets/) | Config as environment variables and files, live updates, immutable ConfigMaps, the Downward API, projected volumes |
| 8 | [`probes-resources`](probes-resources/) | Liveness, readiness and startup probes; requests, limits, QoS classes, `OOMKilled`, CPU throttling |

### Intermediate

| # | Lab | What you do |
|---|-----|-------------|
| 9 | [`kubernetes-networking`](kubernetes-networking/) | Open a node and find the Linux pieces behind pods and Services: namespaces, veths, routes, NAT, conntrack, CoreDNS |
| 10 | [`ingress`](ingress/) | Route by host and path with an ingress controller (Traefik): default backend, TLS, a rewrite by annotation |
| 11 | [`gateway-api`](gateway-api/) | The same with the Gateway API (Envoy Gateway): roles, standard rewrites, a 90/10 canary, a refused route |
| 12 | [`persistence`](persistence/) | emptyDir, static and dynamic PersistentVolumes, reclaim policies, what survives what |
| 13 | [`statefulsets`](statefulsets/) | A replicated Valkey with stable names, ordered start-up, a volume per pod and partitioned rollouts |
| 14 | [`workload-types`](workload-types/) | Jobs (parallel, indexed, failing), CronJobs and DaemonSets |
| 15 | [`microservices`](microservices/) | A frontend, an API and a database wired with Services, config, a Secret and Gateway API routes, traced end to end |

### Advanced

| # | Lab | What you do |
|---|-----|-------------|
| 16 | [`scheduling`](scheduling/) | nodeSelector, node affinity, taints and tolerations, pod affinity and anti-affinity, topology spread, priority and preemption |
| 17 | [`autoscaling`](autoscaling/) | metrics-server, a HorizontalPodAutoscaler under load, the VerticalPodAutoscaler's recommendations |
| 18 | [`rbac-security`](rbac-security/) | ServiceAccounts, RBAC, a certificate user, `securityContext`, Pod Security Admission, a ValidatingAdmissionPolicy |
| 19 | [`network-policies`](network-policies/) | Lock down the lab 15 app: default deny, allow path by path, egress and DNS, the AND/OR trap, enforcement on a node |
| 20 | [`multi-tenancy`](multi-tenancy/) | Two teams from one kustomize base: ResourceQuota, LimitRange, RBAC, NetworkPolicy and Pod Security, each run into as a team member |
| 21 | [`cluster-operations`](cluster-operations/) | Cordon and drain under a PodDisruptionBudget, etcd snapshot and restore, certificate expiry, upgrade planning |
| 22 | [`troubleshooting`](troubleshooting/) | The debugging tools, then 17 mystery cases from a missing ConfigMap key to a stopped node and a missing scheduler |
| 23 | [`crds-operators`](crds-operators/) | A CustomResourceDefinition with validation and subresources, and a small operator that reconciles it, in Python by hand or in Go with controller-runtime |

## Concepts

Each concept is defined in the README of the lab that introduces it. The table says where to read it, and where it comes back.

| Concept | In one line | Defined in | Used again in |
|---------|-------------|------------|---------------|
| Node, control plane, kubelet | The machines, the components that decide, and the agent that runs pods | [1](cluster-setup/) | 9, 16, 22 |
| Pod, container, restart policy | The smallest unit Kubernetes runs: containers sharing a network and volumes | [2](pods/) | all |
| Labels, selectors, namespaces | How objects are grouped and found, and how the cluster is divided | [3](labels-namespaces/) | 4-6, 16, 18 |
| Owner references, finalizers | Which object owns which, and what holds a deletion | [4](replicasets/) | 5, 14, 22, 23 |
| ReplicaSet, Deployment, rollout | Keep N pods running and replace them version by version | [4](replicasets/), [5](deployments/) | 8, 15, 17 |
| Service, EndpointSlice, cluster DNS | One stable name and IP in front of changing pods | [6](services/) | 9-11, 13, 15, 22 |
| NodePort, LoadBalancer | Reaching a Service from outside the cluster (cloud-provider-kind on kind) | [6](services/) | 10, 11, 15 |
| ConfigMap, Secret, Downward API | Configuration from outside the image, as variables or files | [7](configmaps-secrets/) | 15, 18 |
| Probes | When a container is alive, ready for traffic, or still starting | [8](probes-resources/) | 13, 15, 17 |
| Requests, limits, QoS | What the scheduler reserves and what the kernel enforces | [8](probes-resources/) | 16, 17 |
| CNI, kube-proxy, NAT, conntrack | The Linux mechanics behind pod and Service networking | [9](kubernetes-networking/) | 19 |
| Ingress, ingress controller | HTTP routing by host and path into the cluster | [10](ingress/) | 11 |
| Gateway API: GatewayClass, Gateway, HTTPRoute | The role-split successor to Ingress | [11](gateway-api/) | 15 |
| CRDs and add-ons with Helm | Extending the API and installing controllers | [10](ingress/), [11](gateway-api/) | 15, 17, 23 |
| Controllers, operators, reconcile | Watch, compare, act: how Kubernetes and its add-ons make objects real | [23](crds-operators/) | |
| Volumes, PV, PVC, StorageClass | Data that outlives a container or a pod | [12](persistence/) | 13, 15 |
| StatefulSet, headless Service | Stable identity and storage per pod | [13](statefulsets/) | 15 |
| Job, CronJob, DaemonSet | Run to completion, on a schedule, or once per node | [14](workload-types/) | |
| Affinity, taints, topology spread, priority | Where pods may, must and should run, and who gets evicted | [16](scheduling/) | 21 |
| Metrics API, HPA, VPA | Scaling replicas and sizing requests from measured usage | [17](autoscaling/) | |
| NetworkPolicy, default deny | Which pods may connect to which, enforced by the CNI | [19](network-policies/) | 20 |
| ResourceQuota, LimitRange, kustomize | Per-namespace budgets and container defaults, stamped out per tenant | [20](multi-tenancy/) | |
| Cordon, drain, PodDisruptionBudget | Taking a node out for maintenance while the apps stay up | [21](cluster-operations/) | |
| etcd, snapshots, certificates, upgrades | Where the cluster's state lives, how to back it up, and keeping the control plane current | [21](cluster-operations/) | |
| Debugging: events, exit codes, `kubectl debug`, node logs | Going from a symptom to the broken layer | [22](troubleshooting/) | |
| Authentication, RBAC, ServiceAccounts | Who may do what through the API | [18](rbac-security/) | 20, 22 |
| securityContext, Pod Security, admission | What a pod may do on its node, and rules checked before an object is stored | [18](rbac-security/) | 20 |

The [`networking/`](../networking/) labs build the Linux pieces of lab 9 by hand (namespaces, veth pairs, bridges, routing, NAT, a bridge CNI in bash, VXLAN); they help but aren't required.

## Using a lab

Each lab directory has a `run.sh`, a `README.md` and the manifests it applies. From inside a lab directory:

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # remove everything the lab created
```

Lab 22 adds `list`, `break <n>`, `hint`, `check` and `fix` for its cases. Every command is printed before it runs, so you can copy it and try it by hand; each README also lists the commands to type yourself. Run a lab's cleanup before the next lab, especially for the labs that install add-ons. Lab 1's cleanup deletes the whole cluster.

## Requirements

- Linux with Docker running and usable without `sudo`; about 2 GB of free memory
- [`kind`](https://kind.sigs.k8s.io/) and `kubectl`
- `helm` (v3.8 or later) for labs 10, 11, 15 and 17
- `curl` for labs 6, 10, 11, 15 and 19; `openssl` for labs 10 and 18; `jq` for lab 10
- Internet access to pull the images and charts on first use; every image and chart is pinned to a version

Labs 6, 10, 11 and 15 reach LoadBalancer IPs on the `kind` Docker network directly from the host, which works on Linux but not on Docker Desktop for macOS or Windows.

## Safety

- Every kubectl and helm command in the scripts passes `--context kind-lab-k8s` (or `--kube-context`), so a lab can never act on another cluster, such as a cloud one in the same kubeconfig. Creating the cluster in lab 1 does switch your current context to `kind-lab-k8s`.
- Everything a lab creates is named `lab-...` or carries a `lab=<topic>` label, and its cleanup deletes exactly that and is safe to run twice.
- Nothing changes on the host itself: the cluster's nodes and the cloud-provider-kind container below are Docker containers.

Most labs only create objects in their own namespace. These also add cluster-wide objects or change the nodes:

| Lab | Cluster-wide changes | Removed by |
|-----|----------------------|------------|
| 6, 10, 11, 15 | The container `lab-cloud-provider-kind` (Docker socket mounted) and the load balancer containers it starts; its IngressClass `cloud-provider-kind` | Each lab's cleanup |
| 10 | Traefik (Helm release `lab-traefik`) and its CRDs (`traefik.io`, `hub.traefik.io`) | `./run.sh cleanup` |
| 11, 15 | Envoy Gateway (Helm release `lab-eg`), the Gateway API CRDs and GatewayClass `lab-envoy` | `./run.sh cleanup` |
| 12 | PersistentVolume `lab-static-pv` and its directory inside the node container `lab-k8s-worker` | `./run.sh cleanup` |
| 16 | Labels under `lab.example.com/` on both workers, a taint and a cordon on `lab-k8s-worker2` (both undone during the lab), the extended resource `lab.example.com/slot` on `lab-k8s-worker`, three PriorityClasses | `./run.sh cleanup` |
| 17 | metrics-server (the metrics API) and the VPA recommender with its two CRDs | `./run.sh cleanup` |
| 18 | A ClusterRole and binding, a ValidatingAdmissionPolicy limited to the lab's namespaces, and a CertificateSigningRequest | `./run.sh cleanup` |
| 19 | NetworkPolicies and a test pod in lab 15's namespace `lab-microservices` (the app needs to be running) | `./run.sh cleanup` (the app stays) |
| 21 | Cordons and drains `lab-k8s-worker2` (other labs' pods there are evicted and recreated elsewhere), reads etcd and copies a snapshot to `backup/` in the lab directory (git-ignored), runs a throwaway etcd container | Each step uncordons; `./run.sh cleanup` |
| 22 | Only while cases 14, 16 and 17 are broken: CoreDNS scaled to 0, the node container `lab-k8s-worker2` stopped, the scheduler's manifest moved out of `/etc/kubernetes/manifests` | `./run.sh fix <n>` or `./run.sh cleanup` |
| 23 | The CRD `websites.lab.example.com` | `./run.sh cleanup` |

Labs that can't run at the same time, because they share names: 6, 10, 11 and 15 (the cloud-provider-kind container), and 11 and 15 (Envoy Gateway and the GatewayClass). Run the earlier lab's cleanup first; labs 11 and 15 check for the ingress and Gateway labs at Step 1 and stop with a message.

## Namespaces

| Lab | Namespaces |
|-----|------------|
| 1 | `lab-cluster-setup` (deleted at the end of the lab) |
| 2-8 | `lab-pods`, `lab-labels-dev` and `lab-labels-prod`, `lab-replicasets`, `lab-deployments`, `lab-services`, `lab-config`, `lab-probes` |
| 9 | `lab-networking` |
| 10 | `lab-ingress`, `lab-traefik` |
| 11 | `lab-envoy-gateway`, `lab-gateway-infra`, `lab-gateway-apps`, `lab-gateway-other` |
| 12-14 | `lab-persistence`, `lab-statefulsets`, `lab-workloads` |
| 15 | `lab-microservices`, `lab-envoy-gateway` |
| 16-18 | `lab-scheduling`; `lab-autoscaling`, `lab-autoscaling-system`; `lab-rbac`, `lab-psa` |
| 19 | `lab-netpol`, plus policies in `lab-microservices` |
| 20 | `lab-team-a`, `lab-team-b` |
| 21 | `lab-ops` |
| 22 | `lab-troubleshoot`, `lab-troubleshoot-old`, `lab-troubleshoot-quota`, `lab-troubleshoot-other` |
| 23 | `lab-operators` |

## When something is off

Step 1 of every lab after the first checks that kube-proxy and CoreDNS are ready, because without them no Service works. On a host with a low inotify limit, a second multi-node kind cluster makes the kubelets fail with `too many open files`, and after a reboot Docker restarts every kind cluster at once. Keep `lab-k8s` the only kind cluster, or stop the other one; then restart the networking pods:

```bash
kubectl --context kind-lab-k8s -n kube-system delete pod -l k8s-app=kube-proxy
kubectl --context kind-lab-k8s -n kube-system rollout restart deployment/coredns
```

The [`cluster-setup`](cluster-setup/README.md) README explains how to raise the inotify limit, and each lab's README has a Troubleshooting section for its own steps.
