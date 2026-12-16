# Persistence

Find out which data in a pod survives what. You'll share an emptyDir between two containers and see it outlive a container restart but not the pod, provision a PersistentVolume by hand and claim it, see a claim protected while in use and a Retain volume kept after its claim is gone, let the default StorageClass create a volume on demand, run into what that class can't do, and watch a Delete volume vanish with its claim. It is lab 12 of the Kubernetes labs and uses the cluster from [`cluster-setup`](../cluster-setup/).

## What you learn

- The difference between a container's own filesystem, an emptyDir and a persistent volume, and what each survives
- What a PersistentVolume and a PersistentVolumeClaim are, and why pods name claims, not volumes
- Static provisioning (an admin makes PVs) versus dynamic provisioning (a StorageClass makes them)
- What `WaitForFirstConsumer` does and why node-local volumes need it
- Access modes, reclaim policies (`Retain`, `Delete`) and volume expansion
- Why a claim in use isn't deleted at once, and why a `Released` volume isn't reused

## Key concepts

- **Container filesystem:** each container starts from its image with a fresh writable layer. Anything written there is lost when the container restarts, even if the pod stays.
- **emptyDir:** a volume created empty when the pod starts on a node, shared by its containers, and deleted with the pod. Survives container restarts. With `medium: Memory` it is a tmpfs in RAM, counted against the pod's memory. Good for caches and scratch space, not for data that must outlive the pod.
- **PersistentVolume (PV):** a piece of storage in the cluster, cluster-scoped, with a capacity, access modes, a reclaim policy and the details of where it lives (a cloud disk, an NFS export, a directory on a node).
- **PersistentVolumeClaim (PVC):** a namespaced request for storage: size, access mode and class. Kubernetes binds each claim to one PV, one to one. Pods mount claims, so the app doesn't need to know what storage is behind them.
- **Static provisioning:** an administrator creates PVs ahead of time; claims bind to a matching one. **Dynamic provisioning:** a StorageClass's provisioner creates a PV for each claim as it comes. Almost every cluster today uses dynamic provisioning.
- **StorageClass:** names a provisioner and its parameters, a reclaim policy, a binding mode and whether volumes may grow. One can be the default, used by claims without `storageClassName`. kind's default is `standard`, using `rancher.io/local-path`: each volume is a directory on one node. On EKS the default is an EBS class from the EBS CSI driver.
- **volumeBindingMode:** `Immediate` provisions as soon as the claim exists; `WaitForFirstConsumer` waits until a pod using it is scheduled and provisions on that pod's node (or zone). Node-local and zonal storage need the second, or the volume might end up where the pod can't run.
- **Access modes:** `ReadWriteOnce` (one node at a time; several pods on that node may share it), `ReadOnlyMany`, `ReadWriteMany` (many nodes, needs network storage such as NFS or EFS) and `ReadWriteOncePod` (exactly one pod). What a class can offer depends on its storage.
- **Reclaim policy:** what happens to the PV when its claim is deleted. `Delete` deletes the PV and the storage (the default for dynamic classes). `Retain` keeps both: the PV turns `Released`, still pointing at the old claim, and an administrator decides whether to wipe it, back it up or make it `Available` again by removing its `claimRef`.
- **Storage object in use protection:** the finalizer `kubernetes.io/pvc-protection` keeps a claim in `Terminating` while a pod uses it, and `kubernetes.io/pv-protection` does the same for a bound PV, so storage isn't pulled from under a running pod.
- **CSI and snapshots:** the Container Storage Interface is how storage vendors plug provisioners into Kubernetes today. `VolumeSnapshot` objects need a CSI driver and the snapshot CRDs and controller; kind's local-path provisioner isn't a CSI driver and the cluster has no snapshot support, so snapshots aren't in this lab.
- **StatefulSets:** give each replica its own claim from a template (lab 13).

## Prerequisites

- The cluster from [`cluster-setup`](../cluster-setup/) (`lab-k8s`), running, with kind's default StorageClass `standard`
- `kind`, `kubectl` and `docker` on the host
- Internet access from Docker, to pull `busybox:1.37`

## Safety

Claims and pods are created in the namespace `lab-persistence`, deleted by `./run.sh cleanup`. The PV `lab-static-pv` is cluster-scoped (labeled `lab=persistence`) and points at the directory `/var/lab-persistence-static` inside the node container `lab-k8s-worker`, which the kubelet creates; cleanup deletes the PV and removes the directory with `docker exec`. Dynamic volumes live under `/var/local-path-provisioner` in the node containers and are deleted with their claims. Nothing on the host itself changes. Every kubectl command passes `--context kind-lab-k8s`. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`namespace.yaml`](namespace.yaml) | The namespace `lab-persistence` |
| [`pod-emptydir.yaml`](pod-emptydir.yaml) | `lab-cache`: writer and reader sharing an emptyDir, plus a 16Mi tmpfs; the writer crashes on purpose when `/tmp/crash` exists |
| [`pv-static.yaml`](pv-static.yaml) | `lab-static-pv`: 1Gi, `ReadWriteOnce`, `Retain`, class `lab-manual`, a directory on `lab-k8s-worker` |
| [`pvc-static.yaml`](pvc-static.yaml) | `lab-static-claim`: asks for 1Gi of class `lab-manual` |
| [`pod-static.yaml`](pod-static.yaml) | `lab-static-user`: mounts the static claim at `/data` |
| [`pvc-dynamic.yaml`](pvc-dynamic.yaml) | `lab-data`: 1Gi from the default StorageClass |
| [`pod-dynamic.yaml`](pod-dynamic.yaml) | `lab-data-user`: the first consumer of `lab-data` |
| [`pvc-shared.yaml`](pvc-shared.yaml) | `lab-shared` (`ReadWriteMany`) and its pod, which the default class can't serve |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # delete the namespace, the PV lab-static-pv and its directory on the node
```

## Steps

`./run.sh` runs steps 1-11. Step 12 runs only with `./run.sh cleanup`. Each step deletes or re-creates the pods it uses, so the script can be re-run, but run cleanup first for a clean start: Step 8 expects the static claim to be bound to the PV from Step 6.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and the cluster | Verifies kind, kubectl and docker, and that the cluster `lab-k8s` exists; checks kube-proxy and CoreDNS; lists the StorageClasses |
| 2 | Create the namespace | `kubectl apply -f namespace.yaml` |
| 3 | Share an emptyDir between two containers | The reader sees the writer's file; `df` shows the disk-backed and the tmpfs volume; the volume's directory on the node |
| 4 | Restart a container | The writer crashes on purpose and restarts: the log keeps its lines, `/tmp/note` is gone |
| 5 | Delete the pod | The same pod from the same manifest starts with an empty log |
| 6 | Provision a volume by hand and claim it | The PV turns from `Available` to `Bound`; a pod writes a file; the file on the node |
| 7 | Delete the pod and read the data back | A new pod lands on `lab-k8s-worker` and reads the file |
| 8 | Delete the claim | The claim waits in `Terminating` for its pod; the PV becomes `Released` and keeps the file; a new claim stays `Pending` until the PV's `claimRef` is removed |
| 9 | Let the StorageClass create the volume | The claim is `Pending` (waiting for first consumer), a pod uses it, a PV appears with its path and node |
| 10 | Hit the limits of the storage class | A `ReadWriteMany` claim fails to provision; growing `lab-data` is refused |
| 11 | Delete the dynamic claim | The PV and its directory disappear; a table of what survives what |
| 12 | Clean up | Deletes the namespace, the PV `lab-static-pv` and `/var/lab-persistence-static` on `lab-k8s-worker` |

## Running the commands by hand

```bash
alias k='kubectl --context kind-lab-k8s -n lab-persistence'   # shorter commands for this lab
kubectl --context kind-lab-k8s get storageclass
kubectl --context kind-lab-k8s apply -f namespace.yaml
k apply -f pod-emptydir.yaml
k exec lab-cache -c reader -- cat /cache/log.txt
k exec lab-cache -c writer -- touch /tmp/crash          # watch RESTARTS go up with: k get pod -w
kubectl --context kind-lab-k8s apply -f pv-static.yaml
k apply -f pvc-static.yaml -f pod-static.yaml
kubectl --context kind-lab-k8s get pv,pvc -A
k exec lab-static-user -- sh -c 'echo hello > /data/hello.txt'
docker exec lab-k8s-worker ls /var/lab-persistence-static
k delete pvc lab-static-claim --wait=false; k get pvc   # Terminating while the pod runs
k apply -f pvc-dynamic.yaml; k get pvc                  # Pending: waiting for first consumer
k apply -f pod-dynamic.yaml; k get pvc; kubectl --context kind-lab-k8s get pv
k apply -f pvc-shared.yaml; k describe pvc lab-shared
./run.sh cleanup
```

## You've got it when

You can explain static versus dynamic provisioning and which data survives what: a container restart, a pod deletion, a claim deletion under `Retain` and under `Delete`. You can say why pods name claims rather than volumes, why kind's class waits for the first consumer, why a `ReadWriteMany` claim fails on it, and what an administrator has to do with a `Released` volume.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../cluster-setup/run.sh` first.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** the cluster's system pods are failing. Run `kubectl --context kind-lab-k8s -n kube-system logs <kube-proxy-pod> --previous`. If it says `too many open files`, another kind cluster is running too (after a reboot Docker restarts every kind node) and the host's inotify limit is too low for both: stop the other cluster's node container, or raise the limit (see the Troubleshooting section of [`cluster-setup`](../cluster-setup/README.md)). Then restart the pods: `kubectl --context kind-lab-k8s -n kube-system delete pod -l k8s-app=kube-proxy` and `kubectl --context kind-lab-k8s -n kube-system rollout restart deployment/coredns`. The same problem can also crash the `local-path-provisioner` pod in `local-path-storage`, which dynamic volumes need.
- **No StorageClass, or `standard` isn't the default:** the cluster wasn't created by kind, or the class was changed. Dynamic claims without a class then stay `Pending` forever with no events.
- **Step 4 waits and the writer never restarts:** the `touch /tmp/crash` didn't reach the writer container. Check `kubectl --context kind-lab-k8s -n lab-persistence get pod lab-cache -o yaml` for the restart count and run the `touch` again.
- **The static claim stays `Pending` in Step 6:** the PV exists but doesn't match (size, access mode or class), or it is `Released` from an earlier run. Run `./run.sh cleanup` and start again.
- **`lab-data-user` stays `Pending` in Step 9:** the provisioner isn't running. Check `kubectl --context kind-lab-k8s -n local-path-storage get pods` and its logs.
- **Step 10's `ReadWriteMany` claim gets bound after all:** the provisioner version accepts it. The lab expects `ProvisioningFailed`; check the events with `kubectl --context kind-lab-k8s -n lab-persistence describe pvc lab-shared`.
- **Step 11 still lists the directory:** the provisioner removes it with a short-lived helper pod; wait a few seconds and run `docker exec <node> ls /var/local-path-provisioner` again.
