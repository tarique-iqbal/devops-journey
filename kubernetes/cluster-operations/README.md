# Cluster operations

Do the day-2 work that keeps a cluster running. You'll cordon and drain a node while a PodDisruptionBudget keeps an app serving (and count the failed requests), watch a badly set budget block a drain, look inside etcd and find a Secret in plain text, take an etcd snapshot, delete an object and find it again in the snapshot restored into a scratch etcd, check the control plane's certificates, and plan a version upgrade. It is lab 21 of the Kubernetes labs and uses the cluster from [`cluster-setup`](../cluster-setup/).

## What you learn

- Cordon versus drain, and what a drain does to each kind of pod
- How PodDisruptionBudgets turn evictions into a rolling, safe process, and how they can block maintenance
- What etcd stores and how objects are laid out in it
- Why Secrets need encryption at rest, and why etcd backups are as sensitive as the Secrets
- How to take, check and restore an etcd snapshot
- When kubeadm's certificates expire and how they are renewed
- The order and rules of a Kubernetes version upgrade

## Key concepts

- **Cordon:** marks a node unschedulable (`spec.unschedulable`, shown as `SchedulingDisabled`). New pods go elsewhere; running pods are untouched.
- **Drain:** cordons, then evicts every pod on the node except DaemonSet pods (with `--ignore-daemonsets`) and static pods. Pods with `emptyDir` data need `--delete-emptydir-data`, and bare pods (no controller to recreate them) need `--force`, since both are lost. Evicted pods are recreated by their controllers on other nodes. Nothing moves back after `uncordon`; a rollout restart or the descheduler rebalances.
- **Eviction API and PodDisruptionBudgets:** a drain doesn't delete pods, it asks the Eviction API, which refuses (`429`) any eviction that would break a PDB. A PDB sets `minAvailable` or `maxUnavailable` for the pods matching its selector; its status shows `ALLOWED DISRUPTIONS`. It only covers voluntary disruptions (drains, upgrades, the cluster autoscaler), not node crashes. A budget that allows 0 (`minAvailable` equal to the replicas, or 1 replica with `minAvailable: 1`) blocks every drain; managed upgrades (EKS) then wait and eventually force or fail.
- **etcd:** the consistent key-value store behind the API server, and the only place the cluster's state lives. Every object is a key `/registry/<resource>/<namespace>/<name>` with a protobuf value. kubeadm runs it as a static pod on each control-plane node; production uses 3 or 5 members, so a majority (quorum) survives a failure. Only the API server should talk to it.
- **Encryption at rest:** Secrets are base64-encoded in manifests, which is not encryption, and stored as they are in etcd unless the API server has an `EncryptionConfiguration` (with a KMS provider on managed clusters; EKS encrypts with an AWS KMS key). Anyone with etcd access, or a snapshot, can read every Secret.
- **Backup and restore:** `etcdctl snapshot save` takes a consistent snapshot while etcd runs; `etcdutl snapshot status` checks it; `etcdutl snapshot restore` builds a new data directory from it. A real restore stops the API server (move its static pod manifest away), points etcd at the restored directory, and starts both again; the whole cluster goes back to the snapshot's moment, and controllers reconcile from there. Object-level backups (Velero, or manifests kept in Git with GitOps) restore single objects or namespaces instead. Managed control planes (EKS) back up etcd themselves and don't give you access to it.
- **Certificates:** kubeadm issues the control plane's certificates for 1 year and the CAs for 10. `kubeadm certs check-expiration` shows them, `kubeadm certs renew all` renews them (then restart the control-plane pods), and every `kubeadm upgrade` renews them too. An expired API server certificate locks everyone out. Kubelets rotate their own client certificates.
- **Upgrades:** control plane first, then the nodes one at a time (drain, upgrade kubelet and the runtime, uncordon), one minor version per step. The version skew policy allows kubelets up to three minor versions older than the API server, never newer. Check deprecated APIs before (removed APIs break manifests and charts), and PDBs (they gate the node drains). kind can't upgrade a cluster in place: recreate it on a newer node image. On EKS: update the control plane, then the add-ons, then the node groups.

## Prerequisites

- The cluster from [`cluster-setup`](../cluster-setup/) (`lab-k8s`), running, with both workers schedulable
- `kind`, `kubectl` and `docker` on the host
- Internet access, to pull `nginx:1.27-alpine`, `busybox:1.37`, `registry.k8s.io/pause:3.10` and, on the host, the etcd image the cluster runs (`registry.k8s.io/etcd:<version>`); `kubeadm upgrade plan` also looks up release versions online

## Safety

The lab's objects live in the namespace `lab-ops`. Two steps touch shared parts of the cluster:

- **The drain in Steps 4 and 5** evicts every pod on `lab-k8s-worker2`, including other labs' pods; Step 1 lists them first. They are recreated on `lab-k8s-worker`, except pods whose volume is bound to `lab-k8s-worker2` (local-path volumes, such as lab 13's or lab 15's Valkey), which stay `Pending` until the node is uncordoned. Both steps uncordon the node at the end, and cleanup does it if a run was aborted.
- **etcd** is only read: `member list`, `endpoint status`, `get` and `snapshot save`. The snapshot is written into etcd's data directory on the node, copied to `backup/` in the lab directory (git-ignored: it holds every Secret of the cluster in plain text) and removed from the node. The restore in Step 10 goes into a new directory and a separate container, `lab-etcd-restore`, which is removed at the end of the step; the live etcd is never touched.

`kubeadm certs check-expiration` and `kubeadm upgrade plan` only read. `./run.sh cleanup` uncordons `lab-k8s-worker2` if needed, deletes `lab-ops`, the scratch container and `backup/`. Every kubectl command passes the `kind-lab-k8s` context. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`namespace.yaml`](namespace.yaml) | The namespace `lab-ops` |
| [`app.yaml`](app.yaml) | Deployment `lab-web` (4 x nginx, spread over the workers, readiness probe), PDB `lab-web` (`maxUnavailable: 1`), Service `lab-web` |
| [`client.yaml`](client.yaml) | `lab-client`, pinned to `lab-k8s-worker`, which sends requests during the drain |
| [`strict.yaml`](strict.yaml) | Deployment `lab-strict` (2 pods) and a PDB with `minAvailable: 2`, which blocks a drain |
| [`data.yaml`](data.yaml) | ConfigMap `lab-precious` and Secret `lab-db-password` (made-up value), to find in etcd and in the backup |
| [`.gitignore`](.gitignore) | Keeps `backup/` out of Git |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # remove everything the lab added
```

## Steps

`./run.sh` runs steps 1-12. Step 13 runs only with `./run.sh cleanup`. Run cleanup before running the lab again.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and the cluster | Verifies kind, kubectl and docker, that the cluster exists and no worker is cordoned; checks kube-proxy and CoreDNS; lists other labs' pods on `lab-k8s-worker2` |
| 2 | Deploy the app with a PDB | 4 pods over both workers, `ALLOWED DISRUPTIONS 1`, the client on `lab-k8s-worker` |
| 3 | Cordon the node | `SchedulingDisabled`; a 5th pod goes to the other worker; running pods stay |
| 4 | Drain the node while the app keeps serving | The dry run's list, the drain evicting one pod at a time, the count of ok and failed requests, uncordon and rebalance |
| 5 | Watch a PDB block a drain | `lab-strict` with 0 allowed disruptions: the drain times out after 30 s on its pod |
| 6 | Look at etcd | Member list, endpoint status, and the keys of the lab's objects |
| 7 | Secrets in plain text | The Secret's value read straight from etcd |
| 8 | Take an etcd snapshot | `snapshot save`, copied to `backup/`, checked with `etcdutl snapshot status` |
| 9 | Lose an object | `lab-precious` deleted, gone from etcd |
| 10 | Restore into a scratch etcd | `etcdutl snapshot restore`, a throwaway etcd on it, and `lab-precious` found again |
| 11 | Check the certificates | `kubeadm certs check-expiration`; the kubelet's rotated certificates on a worker |
| 12 | Plan an upgrade | Versions of kubectl, API server and kubelets, the static pod manifests, `kubeadm upgrade plan` |
| 13 | Clean up | Uncordon if needed, the namespace, the scratch container, `backup/` |

## Running the commands by hand

```bash
kubectl --context kind-lab-k8s apply -f namespace.yaml -f app.yaml -f client.yaml
kubectl --context kind-lab-k8s -n lab-ops get pdb
kubectl --context kind-lab-k8s cordon lab-k8s-worker2
kubectl --context kind-lab-k8s drain lab-k8s-worker2 --ignore-daemonsets --delete-emptydir-data
kubectl --context kind-lab-k8s uncordon lab-k8s-worker2
kubectl --context kind-lab-k8s -n lab-ops rollout restart deployment/lab-web

ETCDCTL="kubectl --context kind-lab-k8s -n kube-system exec etcd-lab-k8s-control-plane -- etcdctl \
  --endpoints=https://127.0.0.1:2379 --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt --key=/etc/kubernetes/pki/etcd/server.key"
$ETCDCTL get /registry --prefix --keys-only | grep lab-ops
$ETCDCTL snapshot save /var/lib/etcd/lab-snapshot.db
docker cp lab-k8s-control-plane:/var/lib/etcd/lab-snapshot.db ./lab-snapshot.db
docker exec lab-k8s-control-plane rm /var/lib/etcd/lab-snapshot.db
IMAGE=$(kubectl --context kind-lab-k8s -n kube-system get pod etcd-lab-k8s-control-plane -o jsonpath='{.spec.containers[0].image}')
docker run --rm --user "$(id -u):$(id -g)" -v "$PWD:/w" "$IMAGE" etcdutl snapshot status /w/lab-snapshot.db -w table
docker run --rm --user "$(id -u):$(id -g)" -v "$PWD:/w" "$IMAGE" etcdutl snapshot restore /w/lab-snapshot.db --data-dir /w/restored

docker exec lab-k8s-control-plane kubeadm certs check-expiration
docker exec lab-k8s-control-plane kubeadm upgrade plan
./run.sh cleanup
rm -rf lab-snapshot.db restored     # the files made by hand above
```

Restoring the live cluster (not done by the lab; it rolls everything back to the snapshot): on the control-plane node, move `/etc/kubernetes/manifests/kube-apiserver.yaml` and `etcd.yaml` out of the directory, restore the snapshot into a new data directory, point the `etcd` volume's `hostPath` in `etcd.yaml` at it, and move both manifests back.

## You've got it when

You can take a node out for maintenance without the app's users noticing, explain what a PodDisruptionBudget allowed and refused during the drain, and fix a budget that blocks one. You can take and verify an etcd snapshot, show that it holds a deleted object, say what a full restore would do to the cluster, and explain why snapshots must be protected like Secrets. You can tell when the control plane's certificates expire and list the steps of an upgrade in the right order.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../cluster-setup/run.sh` first.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** the cluster's networking pods are failing. Run `kubectl --context kind-lab-k8s -n kube-system logs <kube-proxy-pod> --previous`. If it says `too many open files`, another kind cluster is running too (after a reboot Docker restarts every kind node) and the host's inotify limit is too low for both: stop the other cluster's node container, or raise the limit (see the Troubleshooting section of [`cluster-setup`](../cluster-setup/README.md)). Then restart the pods: `kubectl --context kind-lab-k8s -n kube-system delete pod -l k8s-app=kube-proxy` and `kubectl --context kind-lab-k8s -n kube-system rollout restart deployment/coredns`.
- **Step 1 stops because a worker is cordoned:** an earlier run was aborted during a drain; run `./run.sh cleanup`.
- **Step 4 counts failed requests:** a few are possible when a pod is evicted while a request is in flight; nginx stops at once. A `preStop` sleep of a few seconds (lab 2) lets the endpoint removal reach kube-proxy first. Many failures mean the PDB didn't apply: check `kubectl ... -n lab-ops get pdb`.
- **The drain in Step 4 hangs:** another lab's PDB allows no disruptions on that node; the drain prints which pod. Clean up that lab, or press Ctrl+C and run `kubectl --context kind-lab-k8s uncordon lab-k8s-worker2`.
- **Another lab's pod stays `Pending` after the drain:** its volume is bound to `lab-k8s-worker2`. It starts again once the node is uncordoned (the steps do that).
- **`etcdctl` fails with `context deadline exceeded` or a certificate error:** the certificate paths differ; check `kubectl --context kind-lab-k8s -n kube-system get pod etcd-lab-k8s-control-plane -o yaml` for the `--cert-file`, `--key-file` and `--trusted-ca-file` flags.
- **`docker run` of the etcd image fails to pull:** the host needs internet access to `registry.k8s.io` (the image inside the kind node isn't visible to the host's Docker).
- **`kubeadm upgrade plan` prints an error:** it needs to reach `dl.k8s.io` for the release versions, and some checks don't apply to kind. The step continues; the version table above it still shows the cluster's versions.
