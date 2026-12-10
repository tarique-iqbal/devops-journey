# Deployments

Roll out new versions of an app with no downtime, follow the history, and roll back. You'll update a Deployment's image and watch the rolling update move pods between ReplicaSets, break a rollout with an image that doesn't exist, roll back, batch changes with pause and resume, and compare with the `Recreate` strategy. It is lab 5 of the Kubernetes labs and uses the cluster from [`cluster-setup`](../cluster-setup/).

## What you learn

- How a Deployment uses ReplicaSets: one per version of the pod template
- How a rolling update replaces pods step by step, and what `maxSurge`, `maxUnavailable` and `minReadySeconds` control
- How to read the rollout history and record why each change was made
- What a stuck rollout looks like, why the old pods keep serving, and how the progress deadline reports it
- How to roll back to the previous or to any kept revision
- How to group changes into one rollout with pause and resume
- When to use `Recreate` instead of `RollingUpdate`

## Key concepts

- **Deployment:** the usual way to run a stateless app. It holds a replica count, a selector, a pod template and an update strategy, and manages ReplicaSets (lab 4) to match them. You change the Deployment; it never asks you to touch its ReplicaSets or pods.
- **Rollout:** what happens when the pod template changes (image, environment, resources, labels in the template). The Deployment creates a ReplicaSet for the new template, scales it up and the old one down. Changing only `replicas` scales the current ReplicaSet and is not a rollout.
- **pod-template-hash:** a hash of the pod template, added to the ReplicaSet's name and as a label on its pods and its selector. It keeps the pods of each version apart, since they all share the Deployment's own labels.
- **RollingUpdate:** the default strategy. `maxSurge` is how many pods above `replicas` may exist during the update, and `maxUnavailable` how many below `replicas` may be unready (both default to 25%). `maxSurge: 1` with `maxUnavailable: 0` adds one new pod, waits until it is available, removes one old pod, and repeats.
- **minReadySeconds:** how long a new pod must be ready before it counts as available and the rollout moves on (0 by default). It guards against pods that start and then crash quickly. Readiness itself comes from probes (lab 8).
- **Revision and history:** every pod template a Deployment has run is a revision, kept as a scaled-down ReplicaSet, up to `revisionHistoryLimit` (10 by default). `kubectl rollout history` lists them, with the text of the `kubernetes.io/change-cause` annotation if you set it.
- **Progress deadline:** if a rollout makes no progress for `progressDeadlineSeconds` (600 by default), the Deployment's `Progressing` condition becomes `False` with reason `ProgressDeadlineExceeded`, and `rollout status` fails. Kubernetes reports it but doesn't roll back on its own; that's your decision or your CD tool's.
- **Rollback:** `kubectl rollout undo` sets the pod template back to an earlier revision, which becomes the newest revision. It's a normal rollout and follows the same strategy.
- **Pause and resume:** a paused Deployment records changes to its template without rolling them out. Resuming rolls them all out as one revision.
- **Recreate:** the other strategy. All old pods are stopped before any new pod starts. There's a gap in service, but two versions never run at once.
- **`kubectl rollout restart`:** not used in the script, but common: it adds a timestamp annotation to the pod template, so every pod is replaced through a normal rollout with the same image (for example to pick up changed configuration, lab 7).

## Prerequisites

- The cluster from [`cluster-setup`](../cluster-setup/) (`lab-k8s`), running
- `kind` and `kubectl`
- Internet access from Docker, to pull `nginx:1.27` and `nginx:1.28`

## Safety

Everything is created in the namespace `lab-deployments`, and `./run.sh cleanup` deletes that namespace. Every command passes `--context kind-lab-k8s`, so nothing acts on another cluster, whatever your current kubectl context is. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`namespace.yaml`](namespace.yaml) | The namespace `lab-deployments` |
| [`deployment.yaml`](deployment.yaml) | `lab-web`: four nginx pods, `RollingUpdate` with `maxSurge: 1`, `maxUnavailable: 0`, `minReadySeconds: 5`, `progressDeadlineSeconds: 30` |
| [`deployment-recreate.yaml`](deployment-recreate.yaml) | `lab-recreate`: three nginx pods with the `Recreate` strategy |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # delete the namespace lab-deployments
```

## Steps

`./run.sh` runs steps 1-10. Step 11 runs only with `./run.sh cleanup`. Revision numbers in the output assume a fresh namespace; run cleanup before running the lab a second time.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and the cluster | Verifies kind and kubectl, and that the cluster `lab-k8s` exists; lists its nodes; checks that kube-proxy and CoreDNS are ready |
| 2 | Create the namespace | `kubectl apply -f namespace.yaml` |
| 3 | Create a Deployment | Applies `deployment.yaml`, waits for the rollout, and shows the Deployment, its ReplicaSet and pods with their `pod-template-hash` |
| 4 | Follow the ownership chain | Pod owned by ReplicaSet, ReplicaSet owned by Deployment; `describe` shows the strategy and events |
| 5 | Roll out a new image | `set image` to `nginx:1.28`; two ReplicaSets, the old one scaled to 0 |
| 6 | Read the rollout history | Revisions with their change cause, and the template of revision 1 |
| 7 | Watch a rollout get stuck | A tag that doesn't exist: one pod in `ImagePullBackOff`, the four old pods still running, `ProgressDeadlineExceeded` |
| 8 | Roll back | `rollout undo` to `nginx:1.28`, then `--to-revision=1` back to `nginx:1.27` |
| 9 | Batch changes with pause and resume | A new image and an environment variable rolled out as one revision |
| 10 | Update with the Recreate strategy | `lab-recreate`'s old pods all terminate before any new one starts |
| 11 | Clean up | Deletes the namespace `lab-deployments` and everything in it |

## Running the commands by hand

```bash
alias k='kubectl --context kind-lab-k8s -n lab-deployments'   # shorter commands for this lab
kubectl --context kind-lab-k8s apply -f namespace.yaml
k apply -f deployment.yaml
k get rs -w                                     # in a second terminal: watch the ReplicaSets during each rollout
k set image deployment/lab-web web=nginx:1.28
k annotate deployment lab-web kubernetes.io/change-cause="Update to nginx 1.28" --overwrite
k rollout status deployment/lab-web
k rollout history deployment/lab-web
k rollout history deployment/lab-web --revision=2
k set image deployment/lab-web web=nginx:1.99-no-such-tag
k get pods                                      # one pod in ImagePullBackOff, four old pods Running
k rollout undo deployment/lab-web
k rollout undo deployment/lab-web --to-revision=1
k rollout pause deployment/lab-web
k set image deployment/lab-web web=nginx:1.28
k set env deployment/lab-web GREETING=hello
k rollout resume deployment/lab-web
k rollout restart deployment/lab-web            # replace every pod, same template
k apply -f deployment-recreate.yaml
k set image deployment/lab-recreate web=nginx:1.28
k get pods -w                                   # all old pods go before new ones start
kubectl --context kind-lab-k8s delete namespace lab-deployments
```

## You've got it when

You can say how a Deployment uses ReplicaSets to update with no downtime, and what `maxSurge` and `maxUnavailable` let it do at each step. You can explain why a broken image left the app running, how to see that a rollout is stuck, and how to roll back to any kept revision. You can say what pause and resume are for, and when `Recreate` is the right strategy despite its gap in service.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../cluster-setup/run.sh` first.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** the cluster's networking pods are failing, so Services and DNS names wouldn't work. Run `kubectl --context kind-lab-k8s -n kube-system logs <kube-proxy-pod> --previous`. If it says `too many open files`, another kind cluster is running too (after a reboot Docker restarts every kind node) and the host's inotify limit is too low for both: stop the other cluster's node container, or raise the limit (see the Troubleshooting section of [`cluster-setup`](../cluster-setup/README.md)). Then restart the pods: `kubectl --context kind-lab-k8s -n kube-system delete pod -l k8s-app=kube-proxy` and `kubectl --context kind-lab-k8s -n kube-system rollout restart deployment/coredns`.
- **Step 7 prints an error from `rollout status`:** expected. The rollout exceeded its 30-second progress deadline because the image can't be pulled.
- **`rollout status` waits forever:** the Deployment may be paused (for example if Step 9 was interrupted). Check `kubectl --context kind-lab-k8s -n lab-deployments get deployment lab-web -o jsonpath='{.spec.paused}'` and run `rollout resume`.
- **`unable to find the specified revision` in Step 8:** the history isn't fresh, so revision 1 is gone. Run `./run.sh cleanup` and then the lab again.
- **The rollout history shows `<none>` as change cause:** the annotation wasn't set for that revision. `kubernetes.io/change-cause` is only a convention; `kubectl` no longer sets it for you (the old `--record` flag is deprecated).
- **Applying `deployment.yaml` again starts a rollout:** the manifest says `nginx:1.27`, so it undoes any `set image` change. The file is the desired state; imperative commands like `set image` drift from it. Teams usually change the file and apply it, or let a GitOps tool do it.
- **`ErrImagePull` for `nginx:1.28`:** Docker on the host can't reach Docker Hub, or the pull limit was hit. Check `docker pull nginx:1.28` on the host.
