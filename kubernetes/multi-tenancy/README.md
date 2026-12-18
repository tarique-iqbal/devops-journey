# Multi-tenancy

Share one cluster between two teams safely. You'll stamp out a namespace per team from one kustomize base, each with a ResourceQuota, a LimitRange, RBAC for the team's group, a NetworkPolicy and a Pod Security level, then act as a team member and run into every guardrail: permissions, container defaults and maximums, the CPU budget, object counts, network isolation and node protection. It finishes with what namespaces can't separate. It is lab 20 of the Kubernetes labs and uses the cluster from [`cluster-setup`](../cluster-setup/).

## What you learn

- What a tenant is in Kubernetes, and the soft multi-tenancy model of a namespace per team
- How a ResourceQuota caps a namespace's total requests, limits and object counts, and where it refuses requests
- How a LimitRange sets default requests and limits and per-container maximums
- How RBAC with the built-in `edit` role lets a team run its own workloads without changing its own guardrails
- How a NetworkPolicy and Pod Security finish the isolation
- How to stamp out identical tenants with a kustomize base and overlays
- What stays shared between tenants, and when to reach for stronger isolation

## Key concepts

- **Tenant:** a team, customer or app that shares the cluster with others and must not see, starve or break them. "Soft" multi-tenancy (trusted teams in one company) builds on namespaces; "hard" multi-tenancy (untrusted customers) needs more, see below.
- **The namespace bundle:** each tenant gets a namespace plus the same five guardrails: RBAC (what the team may do), ResourceQuota (how much it may use), LimitRange (defaults and limits per container), NetworkPolicy (who may connect) and Pod Security (what its pods may do on the node). Missing any one leaves a gap: no quota lets one team take the whole cluster, no NetworkPolicy lets any pod reach any other team's database.
- **ResourceQuota:** per-namespace totals of compute (`requests.cpu`, `limits.memory`, ...), storage (`requests.storage`, `persistentvolumeclaims`, per StorageClass) and object counts (`pods`, `services`, `services.loadbalancers`, `count/deployments.apps`, ...). The quota admission plugin refuses a create or update that would exceed it with `403 exceeded quota`; nothing becomes `Pending`. A Deployment over quota is accepted, but its ReplicaSet fails to create pods (`FailedCreate` events), so the Deployment shows fewer ready replicas than desired. Once a compute quota exists, every pod must state that resource.
- **LimitRange:** per-container (or per-pod, per-PVC) rules applied at admission: `defaultRequest` and `default` (limits) are written into containers that don't state them, `min` and `max` refuse containers outside the range, `maxLimitRequestRatio` caps overcommit. Defaults are what make a quota usable for pods that don't think about resources.
- **RBAC for tenants:** bind the built-in ClusterRole `edit` (or `admin`, which adds Roles and RoleBindings within the namespace) to the team's group with a RoleBinding in its namespace. `edit` can't change ResourceQuotas, LimitRanges or RBAC, so the guardrails stay with the platform team. Groups come from the identity provider (an OIDC group, an IAM role on EKS), so team membership is managed outside the cluster.
- **kustomize:** built into kubectl (`kubectl kustomize`, `kubectl apply -k`). A base holds the common objects; overlays set the namespace, patch names and add labels, with no templating language. Helm charts and GitOps tools (Argo CD ApplicationSets, Flux) are other ways to stamp out tenants; tools such as Capsule and the Hierarchical Namespace Controller manage groups of namespaces per tenant.
- **What is shared:** the nodes and their kernels, the control plane (one tenant's flood of API calls slows everyone; API Priority and Fairness limits that), cluster-scoped objects (CRDs, StorageClasses, PriorityClasses, ValidatingAdmissionPolicies), and DNS (any pod can resolve any Service name). Quotas bound requests, not actual noisy use within limits. For untrusted tenants: sandboxed runtimes (gVisor, Kata Containers) via a RuntimeClass, dedicated nodes per tenant (taints and affinity, lab 16), virtual clusters (vcluster, a control plane per tenant inside the host cluster), or simply one cluster per tenant.

## Prerequisites

- The cluster from [`cluster-setup`](../cluster-setup/) (`lab-k8s`), running, with a CNI that enforces NetworkPolicies (kind's default kindnet does; see lab 19)
- `kind` and `kubectl` (with kustomize built in) on the host
- Internet access, to pull `nginx:1.27-alpine`, `busybox:1.37` and `registry.k8s.io/pause:3.10`

## Safety

The lab creates two namespaces, `lab-team-a` and `lab-team-b`, both labeled `lab=multi-tenancy`, with everything else inside them; it adds nothing cluster-scoped. The team members alice and bob exist only as names passed to `--as` and `--as-group` (impersonation, which your admin user may do), so no credentials are created. `./run.sh cleanup` deletes both namespaces by label. Every kubectl command passes the `kind-lab-k8s` context. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`tenant-base/kustomization.yaml`](tenant-base/kustomization.yaml) | The base: lists the five objects and adds the label `lab=multi-tenancy` |
| [`tenant-base/namespace.yaml`](tenant-base/namespace.yaml) | The namespace, with Pod Security `enforce: baseline` |
| [`tenant-base/resourcequota.yaml`](tenant-base/resourcequota.yaml) | `lab-tenant-quota`: 1 CPU / 1Gi requested, 2 CPU / 2Gi limits, 6 pods, 3 Services, 2 PVCs, no LoadBalancers or NodePorts |
| [`tenant-base/limitrange.yaml`](tenant-base/limitrange.yaml) | `lab-tenant-limits`: defaults 100m/64Mi requested and 200m/128Mi limit, max 500m/512Mi per container |
| [`tenant-base/rolebinding.yaml`](tenant-base/rolebinding.yaml) | `lab-tenant-edit`: ClusterRole `edit` for the team's group |
| [`tenant-base/networkpolicy.yaml`](tenant-base/networkpolicy.yaml) | `lab-tenant-isolation`: ingress only from the same namespace |
| [`tenants/team-a/kustomization.yaml`](tenants/team-a/kustomization.yaml) | Overlay: namespace `lab-team-a`, group `lab-team-a`, label `tenant=team-a` |
| [`tenants/team-b/kustomization.yaml`](tenants/team-b/kustomization.yaml) | Overlay: namespace `lab-team-b`, group `lab-team-b`, label `tenant=team-b` |
| [`workloads/pod-defaults.yaml`](workloads/pod-defaults.yaml) | A pod with no resources, which gets the defaults |
| [`workloads/pod-too-big.yaml`](workloads/pod-too-big.yaml) | A pod asking for 1 CPU, refused by the LimitRange |
| [`workloads/app.yaml`](workloads/app.yaml) | Deployment and Service `lab-web`: 3 x nginx at 300m CPU requested |
| [`workloads/pod-extra.yaml`](workloads/pod-extra.yaml) | A 400m pod that the quota refuses once `lab-web` runs |
| [`workloads/service-lb.yaml`](workloads/service-lb.yaml) | A LoadBalancer Service, refused by the quota |
| [`workloads/client.yaml`](workloads/client.yaml) | A busybox client for the network tests |
| [`workloads/pod-privileged.yaml`](workloads/pod-privileged.yaml) | A privileged pod, refused by Pod Security |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # delete both tenants
```

## Steps

`./run.sh` runs steps 1-10. Step 11 runs only with `./run.sh cleanup`. Run cleanup before running the lab again, since the quota counts what an earlier run left.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and the cluster | Verifies kind and kubectl, that the cluster `lab-k8s` exists; checks that kube-proxy and CoreDNS are ready |
| 2 | Create both tenants from one kustomize base | The rendered overlay for team-a, `apply -k` for both, the namespaces with their labels |
| 3 | Read the guardrails | `describe` the quota (all used 0) and the LimitRange; the RoleBinding and NetworkPolicy |
| 4 | Check what a team member may do | alice: deployments in her namespace yes; the other namespace, her quota and LimitRange, RoleBindings, nodes, namespaces no |
| 5 | LimitRange | A pod without resources gets the defaults; a 1 CPU pod is refused |
| 6 | ResourceQuota | `lab-web` uses 900m of 1 CPU; a 400m pod refused; scaled to 4 it stays at 3/4 with `FailedCreate` events |
| 7 | Object-count quota | A LoadBalancer Service refused |
| 8 | Network isolation | Each team's client reaches its own app, not the other's; DNS still resolves both |
| 9 | Pod Security | A privileged pod refused although RBAC allows creating pods |
| 10 | What namespaces don't separate | alice can't list nodes; both teams' pods on the same nodes with the same kernel; the quota's final use |
| 11 | Clean up | Both namespaces |

## Running the commands by hand

```bash
kubectl kustomize tenants/team-a
kubectl --context kind-lab-k8s apply -k tenants/team-a
kubectl --context kind-lab-k8s apply -k tenants/team-b
kubectl --context kind-lab-k8s -n lab-team-a describe resourcequota lab-tenant-quota
kubectl --context kind-lab-k8s --as alice --as-group lab-team-a auth can-i update resourcequotas -n lab-team-a
kubectl --context kind-lab-k8s --as alice --as-group lab-team-a -n lab-team-a apply -f workloads/pod-defaults.yaml
kubectl --context kind-lab-k8s --as alice --as-group lab-team-a -n lab-team-a apply -f workloads/app.yaml
kubectl --context kind-lab-k8s --as alice --as-group lab-team-a -n lab-team-a apply -f workloads/pod-extra.yaml     # exceeded quota
kubectl --context kind-lab-k8s --as alice --as-group lab-team-a -n lab-team-a scale deployment/lab-web --replicas=4
kubectl --context kind-lab-k8s -n lab-team-a get events --field-selector reason=FailedCreate
kubectl --context kind-lab-k8s --as alice --as-group lab-team-a -n lab-team-a apply -f workloads/service-lb.yaml    # refused
kubectl --context kind-lab-k8s --as alice --as-group lab-team-a -n lab-team-a apply -f workloads/pod-privileged.yaml # refused
./run.sh cleanup
```

## You've got it when

You can set up a namespace for a new team with the five guardrails and say what each one stops, explain why a Deployment over quota shows fewer ready replicas instead of `Pending` pods, and tell from an error message whether RBAC, the LimitRange, the quota or Pod Security refused a request. You can also name what the teams still share, and when namespaces aren't enough.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../cluster-setup/run.sh` first.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** the cluster's networking pods are failing. Run `kubectl --context kind-lab-k8s -n kube-system logs <kube-proxy-pod> --previous`. If it says `too many open files`, another kind cluster is running too (after a reboot Docker restarts every kind node) and the host's inotify limit is too low for both: stop the other cluster's node container, or raise the limit (see the Troubleshooting section of [`cluster-setup`](../cluster-setup/README.md)). Then restart the pods: `kubectl --context kind-lab-k8s -n kube-system delete pod -l k8s-app=kube-proxy` and `kubectl --context kind-lab-k8s -n kube-system rollout restart deployment/coredns`.
- **`apply -k` fails with an unknown field:** kubectl's built-in kustomize is older than the `labels` field; update kubectl.
- **Step 6 runs all 4 replicas, or refuses the 3rd:** something else in `lab-team-a` uses the quota (an earlier run). `describe resourcequota` shows the use; run cleanup and start again.
- **Step 8 shows the other team's app as open:** the CNI doesn't enforce NetworkPolicies; see lab 19's troubleshooting.
- **alice gets `Forbidden` for something `edit` should allow:** check the group: `--as-group` must match the RoleBinding's subject (`lab-team-a`) exactly, and `--as-group` only works together with `--as`.
