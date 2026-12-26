# ReplicaSets

Keep a set of identical pods running with a ReplicaSet, and see how Kubernetes tracks which object owns which. You'll delete a pod and watch it come back, scale up and down, release a pod and adopt another by changing labels, delete the ReplicaSet with and without its pods, and hold a deletion with a finalizer. It is lab 4 of the Kubernetes labs and uses the cluster from [`cluster-setup`](../cluster-setup/).

New to this topic? Read the [lesson](LESSON.md) first: the reconcile loop in action, how ownership and selection interact (adoption, release), garbage collection and finalizers.

## What you learn

- What a ReplicaSet is: a replica count, a label selector and a pod template
- Desired state versus actual state, and the reconcile loop that closes the gap
- How the selector decides which pods a ReplicaSet owns, including pods it didn't create
- What owner references are, and how the garbage collector uses them
- The three cascade modes for deletion: background, foreground and orphan
- What finalizers are and why an object can stay in `Terminating`

## Key concepts

- **ReplicaSet:** an object that keeps a given number of pods matching its selector running. Its spec has `replicas`, a `selector` and a pod `template`, whose labels must match the selector. You rarely create one yourself: a Deployment (lab 5) creates and manages ReplicaSets for you.
- **Controller:** a loop that watches objects through the API server and acts to make the actual state match the desired state. The ReplicaSet controller runs inside `kube-controller-manager`, which you saw in lab 1.
- **Desired versus actual state:** `spec.replicas` is what you want, and the matching pods are what is. When a pod is deleted, a node fails or you change the count, the controller creates or deletes pods until the two agree. `status.replicas` and `status.readyReplicas` report what it sees.
- **Replacement, not restart:** a pod that disappears is replaced by a new pod with a new name and IP. Restarting a container inside the same pod is kubelet's job (`restartPolicy`, lab 2).
- **Selector ownership:** a ReplicaSet treats every pod matching its selector, in its namespace, as one of its own. A pod whose labels stop matching is released; a matching pod with no controller is adopted. Extra pods are deleted, so two controllers must never share a selector.
- **Owner reference:** an entry in a dependent's `metadata.ownerReferences` naming its owner by kind, name and UID. `controller: true` marks the one owner that manages it. The UID, not the name, identifies the owner, so a recreated ReplicaSet with the same name is a different owner.
- **Garbage collection:** when an owner is deleted, the garbage collector in `kube-controller-manager` deletes its dependents. `--cascade=background` (the default) deletes the owner at once and the dependents after it. `--cascade=foreground` deletes the dependents first and the owner last. `--cascade=orphan` deletes only the owner and leaves the dependents running without an owner.
- **Finalizer:** a key in `metadata.finalizers`. While one is present, a delete only sets `deletionTimestamp` and the object stays as `Terminating`; whoever owns the finalizer does its clean-up and removes the key, and only then is the object deleted. Kubernetes uses them for foreground deletion and to protect volumes still in use, and operators use them to clean up outside resources (lab 23). A finalizer nobody removes keeps the object, and its namespace, in `Terminating` forever.

## Prerequisites

- The cluster from [`cluster-setup`](../cluster-setup/) (`lab-k8s`), running
- `kind` and `kubectl`
- Internet access from Docker on the first run, to pull `nginx:1.27` (already cached if you ran lab 2)

## Safety

Everything is created in the namespace `lab-replicasets`, and `./run.sh cleanup` deletes that namespace, after removing any finalizer the lab left on a pod. Every command passes `--context kind-lab-k8s`, so nothing acts on another cluster, whatever your current kubectl context is. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`namespace.yaml`](namespace.yaml) | The namespace `lab-replicasets` |
| [`replicaset.yaml`](replicaset.yaml) | `lab-web`: a ReplicaSet of three nginx pods selected by `app=lab-web` |
| [`pod-stray.yaml`](pod-stray.yaml) | `lab-stray`: a bare pod with the label `app=lab-web`, which the ReplicaSet adopts |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # delete the namespace lab-replicasets
```

## Steps

`./run.sh` runs steps 1-10. Step 11 runs only with `./run.sh cleanup`. Each step leaves the ReplicaSet at three ready pods, except Steps 9 and 10, which delete it and the released pod; re-running applies everything again from the manifests.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and the cluster | Verifies kind and kubectl, and that the cluster `lab-k8s` exists; lists its nodes; checks that kube-proxy and CoreDNS are ready |
| 2 | Create the namespace | `kubectl apply -f namespace.yaml` |
| 3 | Create a ReplicaSet | Applies `replicaset.yaml`, waits for three ready pods, and shows the ReplicaSet and where its pods run |
| 4 | Read the owner references | A pod's `ownerReferences` (kind, name, `controller`, UID) next to the ReplicaSet's UID |
| 5 | Delete a pod and watch it come back | A new pod with a new name replaces the deleted one; the ReplicaSet's events show it |
| 6 | Scale the ReplicaSet | `scale` to 5, then 2, then `apply` sets it back to 3 |
| 7 | Release a pod by changing its label | The pod relabeled `app=lab-debug` loses its owner and keeps running; a replacement is created |
| 8 | Let the ReplicaSet adopt a bare pod | `lab-stray` gets the ReplicaSet as owner, and one pod is deleted to get back to 3 |
| 9 | See garbage collection follow the owner references | `--cascade=orphan` leaves the pods; a new ReplicaSet adopts them; `--cascade=foreground` deletes them; the `lab-debug` pod survives |
| 10 | Hold a deletion with a finalizer | The `lab-debug` pod stays `Terminating` with a `deletionTimestamp` until its finalizer is removed |
| 11 | Clean up | Removes leftover finalizers and deletes the namespace `lab-replicasets` |

## Running the commands by hand

```bash
alias k='kubectl --context kind-lab-k8s -n lab-replicasets'   # shorter commands for this lab
kubectl --context kind-lab-k8s apply -f namespace.yaml
k apply -f replicaset.yaml
k get rs,pods -o wide
k get pods -w                                   # in a second terminal: watch pods come and go
k delete pod <pod-name>                         # a replacement appears
k scale rs lab-web --replicas=5
k get pod <pod-name> -o jsonpath='{.metadata.ownerReferences}'
k label pod <pod-name> app=lab-debug --overwrite   # release it
k apply -f pod-stray.yaml                       # adopted, and one pod is deleted
k get pods -o custom-columns='NAME:.metadata.name,APP:.metadata.labels.app,OWNER:.metadata.ownerReferences[*].name'
k delete rs lab-web --cascade=orphan            # the pods keep running
k apply -f replicaset.yaml                      # the new ReplicaSet adopts them
k delete rs lab-web                             # background cascade: the pods go too
k patch pod <pod-name> --type=merge -p '{"metadata":{"finalizers":["lab.example.com/hold"]}}'
k delete pod <pod-name> --wait=false            # stays Terminating
k patch pod <pod-name> --type=merge -p '{"metadata":{"finalizers":null}}'   # now it goes
kubectl --context kind-lab-k8s delete namespace lab-replicasets
```

## You've got it when

You can explain desired state versus actual state and describe the reconcile loop that keeps three pods running. You can say why a deleted pod comes back with a new name, why relabeling a pod takes it out of the ReplicaSet, and why a ReplicaSet adopts a stray pod and then deletes one. You can read an owner reference, say what the garbage collector does with it, and choose between background, foreground and orphan deletion. You can explain why an object with a finalizer stays `Terminating`.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../cluster-setup/run.sh` first.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** the cluster's networking pods are failing, so Services and DNS names wouldn't work. Run `kubectl --context kind-lab-k8s -n kube-system logs <kube-proxy-pod> --previous`. If it says `too many open files`, another kind cluster is running too (after a reboot Docker restarts every kind node) and the host's inotify limit is too low for both: stop the other cluster's node container, or raise the limit (see the Troubleshooting section of [`cluster-setup`](../cluster-setup/README.md)). Then restart the pods: `kubectl --context kind-lab-k8s -n kube-system delete pod -l k8s-app=kube-proxy` and `kubectl --context kind-lab-k8s -n kube-system rollout restart deployment/coredns`.
- **`selector does not match template labels`:** the template's labels must include every label in `selector.matchLabels`. Fix the manifest and apply again.
- **A `wait` times out:** a pod didn't become ready. `kubectl --context kind-lab-k8s -n lab-replicasets describe rs lab-web` and `describe pod <name>` show the events; on kind it is usually an image pull.
- **`lab-stray` is gone after Step 8:** expected. The ReplicaSet adopted it, found four pods for three replicas and deleted the youngest, which is often `lab-stray`.
- **Step 8 briefly shows four pods:** the deletion of the extra pod is still in progress. It settles at three within a few seconds.
- **A pod or the namespace stays `Terminating`:** a finalizer is still set. `kubectl --context kind-lab-k8s -n lab-replicasets get pods -o jsonpath='{range .items[*]}{.metadata.name} {.metadata.finalizers}{"\n"}{end}'` shows which; remove it with the `patch` command above. `./run.sh cleanup` does this for you.
- **More pods than expected after re-running:** the `lab-debug` pod from Step 7 is not part of the ReplicaSet. Step 10 deletes it; if the run stopped earlier, delete it by hand or run cleanup.
