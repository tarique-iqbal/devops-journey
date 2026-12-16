# StatefulSets

Run a small replicated database the way stateful apps need: pods with stable names, started in order, each with its own volume. You'll start a three-pod Valkey (the open-source fork of Redis) as a StatefulSet behind a headless Service, see each pod's name, DNS record and claim, replicate from the primary to two replicas found by name, delete pods and see them come back as themselves, scale down and up without losing volumes, roll out a change one pod at a time with a partition, and delete and restore the whole StatefulSet from its claims. It is lab 13 of the Kubernetes labs and uses the cluster from [`cluster-setup`](../cluster-setup/).

## What you learn

- What a StatefulSet guarantees that a Deployment doesn't: stable names, ordered start-up and shutdown, one volume per pod
- How a headless Service gives every pod its own DNS name, and why that name is the pod's identity
- How `volumeClaimTemplates` create a claim per pod, and what happens to the claims on scale-down and delete
- How an app can use its ordinal to choose a role (primary or replica)
- How a StatefulSet rolls out changes, and how a partition makes a canary
- When to use a StatefulSet, and when a database operator or a managed service is the better choice

## Key concepts

- **StatefulSet:** a controller for pods that need an identity. Pod `N` of StatefulSet `web` is always named `web-N`, gets the same claim, and keeps that name when it is re-created on another node. Deployments treat pods as interchangeable; StatefulSets don't.
- **Ordinal:** the number in the pod name, from 0. Apps often use it to pick a role, as here: `lab-valkey-0` is the primary.
- **Pod management policy:** `OrderedReady` (the default) creates pods one at a time in order, each Running and Ready before the next, and removes them in reverse. `Parallel` starts and stops them all at once, for apps that don't need ordering; updates are ordered either way.
- **Headless Service:** a Service with `clusterIP: None`. DNS returns the pod IPs instead of one virtual IP, and with the StatefulSet's `serviceName` every pod gets a record `<pod>.<service>.<namespace>.svc.cluster.local` that follows its IP. `publishNotReadyAddresses: true` publishes pods before they are ready, which peers often need to find each other while starting.
- **volumeClaimTemplates:** a claim template; the controller creates one claim per pod, named `<template>-<pod>` (`data-lab-valkey-0`), and mounts it into that pod every time it is created.
- **persistentVolumeClaimRetentionPolicy:** what happens to those claims when the StatefulSet is scaled down (`whenScaled`) or deleted (`whenDeleted`): `Retain` (the default, keep them) or `Delete`.
- **Update strategy:** `RollingUpdate` replaces pods from the highest ordinal down, one at a time, each Ready before the next. `rollingUpdate.partition: N` only updates pods with ordinal `N` or higher, for a canary or a staged rollout. `OnDelete` updates a pod only when you delete it. Each template version is stored as a ControllerRevision; the pod label `controller-revision-hash` says which one a pod runs.
- **What a StatefulSet doesn't do:** it gives each pod a stable name and disk, nothing more. Failover (promoting a replica when the primary dies), backups and re-clustering are up to the app or an operator (lab 23). That is why most teams run production databases with an operator or a managed service (RDS, ElastiCache) rather than a bare StatefulSet.

## Prerequisites

- The cluster from [`cluster-setup`](../cluster-setup/) (`lab-k8s`), running, with kind's default StorageClass `standard`
- `kind` and `kubectl` on the host
- Internet access from Docker, to pull `valkey/valkey:9.0-alpine` and `busybox:1.37`

## Safety

Everything is created in the namespace `lab-statefulsets`, and `./run.sh cleanup` deletes it. The three claims' volumes are directories under `/var/local-path-provisioner` in the node containers, deleted with the claims (reclaim policy `Delete`). Every kubectl command passes `--context kind-lab-k8s`. The data is a single test key. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`namespace.yaml`](namespace.yaml) | The namespace `lab-statefulsets` |
| [`service-headless.yaml`](service-headless.yaml) | `lab-valkey`: headless Service on port 6379, publishing pods before they are ready |
| [`statefulset.yaml`](statefulset.yaml) | `lab-valkey`: 3 pods of `valkey/valkey:9.0-alpine`, ordinal 0 primary and the others replicas of `lab-valkey-0.lab-valkey`, append-only persistence, a 256Mi claim per pod, claims retained on scale-down and delete |
| [`pod-client.yaml`](pod-client.yaml) | `lab-client`: busybox for `nslookup` |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # delete the namespace lab-statefulsets and its volumes
```

## Steps

`./run.sh` runs steps 1-11. Step 12 runs only with `./run.sh cleanup`. The steps re-apply or restore what they change, so the script can be re-run, but the revision numbers in Step 10 assume a fresh namespace.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and the cluster | Verifies kind and kubectl, and that the cluster `lab-k8s` exists; checks kube-proxy and CoreDNS; shows the StorageClass |
| 2 | Create the namespace and a client pod | `lab-statefulsets` and `lab-client` |
| 3 | Start the StatefulSet | The pods' states printed as they change: 0, then 1, then 2 |
| 4 | Look at the identity and the volumes | Pod names and hostnames, the claims `data-lab-valkey-N` and their PVs and nodes |
| 5 | Resolve the headless Service | The Service has no ClusterIP; its name returns three IPs; `lab-valkey-0.lab-valkey` returns one |
| 6 | Write to the primary, read from the replicas | `SET` on 0, `GET` on 1 and 2, a write to a replica refused |
| 7 | Delete a replica | `lab-valkey-1` comes back with the same name and claim, a new IP and the data |
| 8 | Delete the primary | `lab-valkey-0` comes back with its data; the replicas reconnect by name |
| 9 | Scale down and up | 2 goes, then 1; the claims stay; scaling up finds a file written before |
| 10 | Roll out with a partition | Partition 2 updates only `lab-valkey-2`; partition 0 updates 1, then 0; the revision hashes and ControllerRevisions |
| 11 | Delete the StatefulSet and restore it | The claims stay; the same manifest brings the pods and the key back |
| 12 | Clean up | Deletes the namespace, with the claims and their volumes |

## Running the commands by hand

```bash
alias k='kubectl --context kind-lab-k8s -n lab-statefulsets'   # shorter commands for this lab
kubectl --context kind-lab-k8s apply -f namespace.yaml
k apply -f service-headless.yaml -f statefulset.yaml -f pod-client.yaml
k get pods -w                                     # in a second terminal: 0, 1, 2 in order
k get pvc
k exec lab-client -- nslookup lab-valkey.lab-statefulsets.svc.cluster.local
k exec lab-client -- nslookup lab-valkey-0.lab-valkey.lab-statefulsets.svc.cluster.local
k exec lab-valkey-0 -- valkey-cli SET lab:greeting hello
k exec lab-valkey-1 -- valkey-cli GET lab:greeting
k exec lab-valkey-1 -- valkey-cli INFO replication
k delete pod lab-valkey-0; k get pods -o wide -w
k scale statefulset lab-valkey --replicas=1; k get pods,pvc
k scale statefulset lab-valkey --replicas=3
k patch statefulset lab-valkey -p '{"spec":{"updateStrategy":{"rollingUpdate":{"partition":2}}}}'
k set env statefulset/lab-valkey LAB_REVISION=2
k get pods -L controller-revision-hash
kubectl --context kind-lab-k8s delete namespace lab-statefulsets
```

## You've got it when

You can explain stable pod names, ordered start-up and per-pod storage, and show each one: the replicas reach the primary by a name that survives its IP changing, a re-created pod gets its own claim back, and claims outlive scale-down and even the StatefulSet. You can say how a StatefulSet rolls out a change, what a partition does, and what a StatefulSet leaves to the app or an operator.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../cluster-setup/run.sh` first.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** the cluster's networking pods are failing, so the replicas couldn't find the primary by name. Run `kubectl --context kind-lab-k8s -n kube-system logs <kube-proxy-pod> --previous`. If it says `too many open files`, another kind cluster is running too (after a reboot Docker restarts every kind node) and the host's inotify limit is too low for both: stop the other cluster's node container, or raise the limit (see the Troubleshooting section of [`cluster-setup`](../cluster-setup/README.md)). Then restart the pods: `kubectl --context kind-lab-k8s -n kube-system delete pod -l k8s-app=kube-proxy` and `kubectl --context kind-lab-k8s -n kube-system rollout restart deployment/coredns`.
- **Step 3 stops at `lab-valkey-0:Pending`:** its claim can't be provisioned. Check `kubectl --context kind-lab-k8s -n lab-statefulsets get pvc` and the `local-path-provisioner` pod in `local-path-storage`.
- **A pod stays `not-ready` and the next one never starts:** `OrderedReady` waits for each pod's readiness probe (`valkey-cli ping`). Check `kubectl --context kind-lab-k8s -n lab-statefulsets logs lab-valkey-<n>`.
- **A replica's `GET` returns nothing in Step 6:** replication hadn't caught up yet; run it again. If `INFO replication` on the replica shows `master_link_status:down`, it can't resolve or reach `lab-valkey-0.lab-valkey`.
- **A re-created pod is `Pending` with a volume node affinity conflict:** its claim's volume is a directory on one node, and that node can't take the pod (cordoned, or full). Local volumes tie pods to nodes; network storage such as EBS doesn't have this problem within a zone.
- **Step 10's first `rollout status` returns at once:** older kubectl versions don't wait for partitioned rollouts. Check `kubectl --context kind-lab-k8s -n lab-statefulsets get pods -L controller-revision-hash` until only `lab-valkey-2` has the new hash.
