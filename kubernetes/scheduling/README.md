# Scheduling

Decide where pods run. You'll label the workers like zones, pick nodes with `nodeSelector` and node affinity, dedicate a node with a taint, a toleration and affinity, keep replicas apart and together with pod anti-affinity and affinity, spread pods over zones, and let a high-priority pod preempt low-priority ones. It is lab 16 of the Kubernetes labs, the first of the Advanced phase, and uses the cluster from [`cluster-setup`](../cluster-setup/).

## What you learn

- How the scheduler picks a node: filter out the nodes that can't run the pod, score the rest, bind to the best
- Node labels and `nodeSelector`, and node affinity with operators, hard and soft rules
- Taints and tolerations, and why a dedicated node needs a toleration and affinity
- That scheduling happens once: changing labels or taints later doesn't move running pods
- Pod anti-affinity to keep replicas apart, pod affinity to keep pods together, and the difference between required and preferred
- Topology spread constraints and `maxSkew`
- PriorityClasses, preemption, and `preemptionPolicy: Never`
- How to read a `FailedScheduling` event

## Key concepts

- **The scheduler:** `kube-scheduler` watches for pods without a node (`spec.nodeName` empty). For each it runs filters (enough resources? selector and affinity match? taints tolerated? ports free?), scores the nodes that pass (spread, least allocated, preferences) and writes the best node into the pod (binding). The kubelet on that node then starts it. If no node passes, the pod stays `Pending` with a `FailedScheduling` event such as `0/3 nodes are available: 1 node(s) had untolerated taint {node-role.kubernetes.io/control-plane: }, 2 node(s) didn't match Pod's node affinity/selector`, and is retried when the cluster changes.
- **Node labels and `nodeSelector`:** every `key: value` in the pod's `nodeSelector` must be a label of the node. Nodes come with `kubernetes.io/hostname`, `kubernetes.io/os` and `kubernetes.io/arch`; clouds add `topology.kubernetes.io/zone` and `node.kubernetes.io/instance-type` (EKS also `eks.amazonaws.com/nodegroup`). Setting `spec.nodeName` directly skips the scheduler entirely.
- **Node affinity:** `requiredDuringSchedulingIgnoredDuringExecution` is a hard filter with operators `In`, `NotIn`, `Exists`, `DoesNotExist`, `Gt`, `Lt`; `preferredDuringScheduling...` adds a weight (1-100) to the score. "IgnoredDuringExecution": later label changes don't evict running pods.
- **Taints and tolerations:** a taint `key=value:effect` on a node repels pods that don't tolerate it. `NoSchedule` keeps new pods off, `PreferNoSchedule` avoids the node if possible, `NoExecute` also evicts running pods that don't tolerate it (after their `tolerationSeconds`, if set). A toleration only *permits*; to dedicate a node, add a label too and require it with affinity. Kubernetes taints nodes itself: `node-role.kubernetes.io/control-plane`, `node.kubernetes.io/unschedulable` (cordon), `node.kubernetes.io/not-ready` and `unreachable` (`NoExecute`, which is how pods leave a dead node after 300 seconds). DaemonSet pods tolerate most of these. The lab shows `NoSchedule` only: a `NoExecute` taint would also evict other labs' pods and CoreDNS from the node.
- **Pod affinity and anti-affinity:** rules about the labels of *pods* already running in a topology domain, named by `topologyKey` (`kubernetes.io/hostname`: same node; `topology.kubernetes.io/zone`: same zone). Anti-affinity keeps replicas apart, affinity puts a pod next to another. Required rules can leave pods `Pending`; preferred ones can't. Required anti-affinity is symmetric: a running pod's rule also keeps matching new pods off its node, which can block a rolling update of the same Deployment. They cost scheduler time in large clusters; topology spread is usually the better tool for spreading.
- **Topology spread constraints:** limit how unevenly matching pods are spread over domains: `maxSkew` is the largest allowed difference between the fullest and emptiest domain, `whenUnsatisfiable` is `DoNotSchedule` (hard) or `ScheduleAnyway` (soft). Nodes without the `topologyKey` label are not counted. `nodeTaintsPolicy`/`nodeAffinityPolicy` decide whether tainted or non-matching nodes count as domains (lab 9 uses `Honor`; the default `Ignore` counts them, which Step 10 shows with a cordoned node). The scheduler also applies soft default spreading by host and zone to every Deployment's pods.
- **Priority and preemption:** a PriorityClass gives pods a number (`spec.priority`). Higher-priority pods are scheduled first and, when nothing fits, the scheduler may evict lower-priority pods (preemption) to make room: it sets `status.nominatedNodeName` on the waiting pod, deletes the victims with their grace period, and binds the pod. `preemptionPolicy: Never` keeps the queue position without evicting. PodDisruptionBudgets are respected when possible but not guaranteed. `system-cluster-critical` and `system-node-critical` protect the cluster's own pods; pods without a class get 0, or the class marked `globalDefault`.
- **Extended resources:** a node can advertise any countable resource (`lab.example.com/slot` here; `nvidia.com/gpu` in real life, set by a device plugin). Pods request it under `limits`, in whole units, and the scheduler counts it like CPU. Step 11 uses one so "the node is full" doesn't depend on the host's CPU count.

## Prerequisites

- The cluster from [`cluster-setup`](../cluster-setup/) (`lab-k8s`), running, with both workers schedulable
- `kind` and `kubectl` on the host
- Internet access, to pull `registry.k8s.io/pause:3.10` (already used in lab 3)

## Safety

The pods live in the namespace `lab-scheduling`, and the PriorityClasses `lab-low`, `lab-high` and `lab-high-no-preempt` (cluster-scoped, label `lab=scheduling`). Unlike earlier labs, this one changes the shared worker nodes: labels `lab.example.com/zone`, `/disk` and `/dedicated`, the taint `lab.example.com/dedicated=batch:NoSchedule` on `lab-k8s-worker2` (removed again in Step 7), a cordon of `lab-k8s-worker2` (undone in Step 10), and the extended resource `lab.example.com/slot` on `lab-k8s-worker`'s status. `./run.sh cleanup` deletes the namespace and classes and undoes each node change that is still present, so run it even after an aborted run; Step 1 stops if `lab-k8s-worker2` is still cordoned. While the taint and cordon are in place, pods of other labs can't be scheduled on that node (running ones stay). Every kubectl command passes the `kind-lab-k8s` context. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`namespace.yaml`](namespace.yaml) | The namespace `lab-scheduling` |
| [`pod-node-selector.yaml`](pod-node-selector.yaml) | `lab-ssd` (`disk=ssd`) and `lab-gpu` (a label no node has) |
| [`pod-node-affinity.yaml`](pod-node-affinity.yaml) | `lab-affinity`: requires zone-a or zone-b, prefers `disk=ssd` |
| [`deploy-taints.yaml`](deploy-taints.yaml) | `lab-plain` (no toleration, 4 replicas) and `lab-batch` (toleration and affinity for the dedicated node) |
| [`deploy-anti-affinity.yaml`](deploy-anti-affinity.yaml) | `lab-web`, 3 replicas, required anti-affinity per node |
| [`deploy-anti-affinity-preferred.yaml`](deploy-anti-affinity-preferred.yaml) | The same with preferred anti-affinity |
| [`deploy-pod-affinity.yaml`](deploy-pod-affinity.yaml) | `lab-cache` and `lab-app`, which must run on the cache's node |
| [`deploy-spread.yaml`](deploy-spread.yaml) | `lab-spread`, 4 replicas, `maxSkew: 1` over `lab.example.com/zone` |
| [`priorityclasses.yaml`](priorityclasses.yaml) | `lab-low` (1000), `lab-high` (100000), `lab-high-no-preempt` (100000, `Never`) |
| [`deploy-filler.yaml`](deploy-filler.yaml) | `lab-filler`, 2 low-priority pods taking one slot each |
| [`pod-polite.yaml`](pod-polite.yaml) | `lab-polite`: high priority, no preemption, one slot |
| [`pod-urgent.yaml`](pod-urgent.yaml) | `lab-urgent`: high priority, preempts, one slot |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # delete the namespace and classes, undo the node changes
```

## Steps

`./run.sh` runs steps 1-11. Step 12 runs only with `./run.sh cleanup`. Run cleanup before running the lab again: the placements in Steps 7 to 11 depend on what is already running.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and the cluster | Verifies kind and kubectl, that the cluster `lab-k8s` exists and neither worker is cordoned; checks that kube-proxy and CoreDNS are ready |
| 2 | Create the namespace and look at the nodes | Built-in labels, the control-plane taint, allocatable CPU and memory |
| 3 | Label the workers | worker: `zone=zone-a`, `disk=ssd`; worker2: `zone=zone-b`, `dedicated=batch` |
| 4 | Choose nodes with nodeSelector | `lab-ssd` on worker; `lab-gpu` `Pending`, with the `FailedScheduling` event |
| 5 | Require and prefer with node affinity | `lab-affinity` on worker (zone required, SSD preferred) |
| 6 | Dedicate a node | Taint worker2; `lab-plain` all on worker, `lab-batch` all on worker2 |
| 7 | Remove the taint | Running pods don't move; scaling `lab-plain` to 8 puts the new pods on worker2 |
| 8 | Pod anti-affinity | Required: 2 running, 1 `Pending` and why; switching to preferred gets stuck (the old pods' required rule blocks the new pod), scale to 0 and back: all 3 running |
| 9 | Pod affinity | Both `lab-app` pods on `lab-cache`'s node |
| 10 | Topology spread | 2/2 over the zones; with worker2 cordoned and 6 replicas, 3/2 and 1 `Pending`; uncordoned, 3/3 |
| 11 | Priority and preemption | 2 slots on worker, filled by `lab-filler`; `lab-polite` waits, `lab-urgent` preempts a filler pod, whose replacement waits; the `Preempted` event |
| 12 | Clean up | Namespace, PriorityClasses, and the node changes: slot, cordon, taint, labels |

## Running the commands by hand

```bash
kubectl --context kind-lab-k8s apply -f namespace.yaml
kubectl --context kind-lab-k8s label node lab-k8s-worker lab.example.com/zone=zone-a lab.example.com/disk=ssd
kubectl --context kind-lab-k8s label node lab-k8s-worker2 lab.example.com/zone=zone-b lab.example.com/dedicated=batch
kubectl --context kind-lab-k8s apply -f pod-node-selector.yaml -f pod-node-affinity.yaml
kubectl --context kind-lab-k8s -n lab-scheduling get pods -o wide
kubectl --context kind-lab-k8s -n lab-scheduling events --for pod/lab-gpu
kubectl --context kind-lab-k8s taint node lab-k8s-worker2 lab.example.com/dedicated=batch:NoSchedule
kubectl --context kind-lab-k8s apply -f deploy-taints.yaml
kubectl --context kind-lab-k8s taint node lab-k8s-worker2 lab.example.com/dedicated=batch:NoSchedule-
kubectl --context kind-lab-k8s apply -f deploy-anti-affinity.yaml     # then -preferred.yaml
kubectl --context kind-lab-k8s apply -f deploy-pod-affinity.yaml -f deploy-spread.yaml
kubectl --context kind-lab-k8s cordon lab-k8s-worker2
kubectl --context kind-lab-k8s -n lab-scheduling scale deployment/lab-spread --replicas=6
kubectl --context kind-lab-k8s uncordon lab-k8s-worker2
kubectl --context kind-lab-k8s patch node lab-k8s-worker --subresource=status --type=json \
  -p '[{"op":"add","path":"/status/capacity/lab.example.com~1slot","value":"2"}]'
kubectl --context kind-lab-k8s apply -f priorityclasses.yaml -f deploy-filler.yaml
kubectl --context kind-lab-k8s apply -f pod-polite.yaml
kubectl --context kind-lab-k8s apply -f pod-urgent.yaml
kubectl --context kind-lab-k8s -n lab-scheduling get events --field-selector reason=Preempted
./run.sh cleanup
```

## You've got it when

You can place a pod on a chosen node, or keep it off one, with labels, affinity, taints and tolerations, and say which of them attracts and which repels. You can keep replicas apart with anti-affinity or a spread constraint and say what happens when the rule can't be met. You can read a `FailedScheduling` event and tell from it which rule blocked the pod, and explain who gets evicted when a high-priority pod doesn't fit.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../cluster-setup/run.sh` first.
- **`deployment "lab-web" rollout to finish: 1 out of 3 new replicas have been updated` and `timed out waiting for the condition` in Step 8:** an older `run.sh` switched to preferred anti-affinity with a plain rolling update. The new pod can't schedule because the old pods' *required* anti-affinity keeps every `app=lab-web` pod off their nodes (`didn't satisfy existing pods anti-affinity rules`). Step 8 now scales to 0 and back. By hand: `kubectl --context kind-lab-k8s -n lab-scheduling scale deployment/lab-web --replicas=0`, then `--replicas=3`.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** the cluster's networking pods are failing. Run `kubectl --context kind-lab-k8s -n kube-system logs <kube-proxy-pod> --previous`. If it says `too many open files`, another kind cluster is running too (after a reboot Docker restarts every kind node) and the host's inotify limit is too low for both: stop the other cluster's node container, or raise the limit (see the Troubleshooting section of [`cluster-setup`](../cluster-setup/README.md)). Then restart the pods: `kubectl --context kind-lab-k8s -n kube-system delete pod -l k8s-app=kube-proxy` and `kubectl --context kind-lab-k8s -n kube-system rollout restart deployment/coredns`.
- **Step 1 stops because a worker is cordoned:** an earlier run was aborted during Step 10. Run `./run.sh cleanup`.
- **Placements differ from the table:** pods left from another lab, or from an earlier run of this one, change the scores. Run cleanup (and the other labs' cleanups) and start again. The hard rules (Pending pods, dedicated node, affinity) don't depend on this; the counts in Steps 7 and 10 can.
- **Step 11 prints "Allocatable lab.example.com/slot on lab-k8s-worker: none yet":** the kubelet hasn't copied the new capacity into allocatable. Check with `kubectl --context kind-lab-k8s get node lab-k8s-worker -o jsonpath='{.status.allocatable}'`; the filler stays `Pending` until it appears.
- **`lab-urgent` stays `Pending`:** read `kubectl ... events --for pod/lab-urgent`. Preemption only evicts pods of lower priority on a node where that frees enough room; if the slot resource is missing, no node can ever fit it.
- **Other labs' pods won't schedule:** this lab's taint or cordon is still on `lab-k8s-worker2`. Run `./run.sh cleanup`.
