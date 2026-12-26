# Pods

Create, inspect, debug and delete pods, the smallest unit Kubernetes runs. You'll follow one pod from a manifest to a running container, read its status, logs and events, watch restart policies at work, and build pods with two containers, with an init container and with lifecycle hooks. It is lab 2 of the Kubernetes labs and uses the cluster from [`cluster-setup`](../cluster-setup/).

New to this topic? Read the [lesson](LESSON.md) first: what a pod is in Linux terms, its life from Pending to Running, restart policies and exit codes, init containers and sidecars, and the shutdown sequence.

## What you learn

- What a pod is and why Kubernetes runs pods rather than bare containers
- How to read a pod manifest: `apiVersion`, `kind`, `metadata`, `spec`
- The path from `kubectl apply` to a running container, and the pod phases and conditions on the way
- The everyday debugging commands: `get`, `describe`, `logs`, `logs --previous`, `exec`, and events
- What `restartPolicy` does, and what `Completed`, `Error` and `CrashLoopBackOff` mean
- How containers in one pod share the network and volumes, and how init containers prepare a pod
- What `postStart` and `preStop` hooks do, and the order of events when a pod is stopped
- Why a pod you create directly is never recreated after it's deleted

## Key concepts

- **Pod:** one or more containers that are scheduled together on one node and share a network namespace (one IP, reachable as `localhost` from each other) and volumes. It is the unit Kubernetes schedules, starts and stops. Most pods hold one container.
- **Manifest:** the YAML description of an object. `apiVersion` and `kind` say what it is, `metadata` gives it a name, a namespace and labels, and `spec` is the desired state. Kubernetes adds `status`, the observed state.
- **Declarative apply:** `kubectl apply -f <file>` sends the desired state to the API server, which creates the object or updates it to match. Running it again with the same file changes nothing.
- **From apply to Running:** the API server stores the pod, the scheduler sets its node, that node's kubelet pulls the image and starts the containers through the container runtime, and the probes (lab 8) decide when it is Ready.
- **Phase:** a one-word summary in `status.phase`: `Pending` (accepted, not yet running, which includes pulling images), `Running`, `Succeeded` (all containers exited 0 and won't restart), `Failed`, or `Unknown`. The `STATUS` column of `kubectl get pods` is more detailed: it shows `ContainerCreating`, `Init:0/1`, `Completed`, `Error` or `CrashLoopBackOff`.
- **Conditions:** the stages a pod has passed: `PodScheduled`, `Initialized`, `ContainersReady` and `Ready`. A pod receives Service traffic (lab 6) only when it is Ready.
- **Events:** short records of what happened to an object, such as scheduled, pulling, pulled, created, started, back-off. They appear at the end of `kubectl describe` and expire after about an hour.
- **restartPolicy:** what kubelet does when a container exits. `Always` (the default) restarts it whatever the exit code, `OnFailure` restarts it only on a non-zero exit, and `Never` leaves it stopped. Restarts happen in place on the same node, with a back-off delay that doubles from 10 seconds up to 5 minutes, shown as `CrashLoopBackOff`.
- **Multi-container pod (sidecar):** a helper container next to the main one, such as a log shipper, a proxy or a content refresher. The containers share `localhost` and any volumes they both mount. Since Kubernetes 1.29 a sidecar can also be declared as an init container with `restartPolicy: Always`, which starts it before the main container and keeps it running.
- **Init container:** a container that runs to completion before the main containers start, one init container at a time. It's used for set-up work, such as waiting for a dependency, fetching configuration or preparing files.
- **Lifecycle hooks:** commands kubelet runs at two moments in a container's life. `postStart` runs right after the container starts, alongside its main process, with no guarantee it runs first. `preStop` runs when the pod is asked to stop, before the container gets SIGTERM, and is used to drain connections or finish work.
- **Graceful termination:** on delete, the pod is marked Terminating and removed from Services. Then `preStop` runs, the containers get SIGTERM, and after `terminationGracePeriodSeconds` (30 by default) anything still running gets SIGKILL. A well-behaved app catches SIGTERM and exits on its own.
- **emptyDir:** a volume that is created empty when the pod starts and deleted with the pod. It is how containers in one pod share files (lab 12 covers storage that outlives the pod).
- **Bare pod:** a pod created directly, as in this lab. Nothing watches it, so it is not recreated if it's deleted or if its node fails. Real workloads use a controller (ReplicaSet, Deployment, Job) that creates the pods for you (labs 4 and 5).

## Prerequisites

- The cluster from [`cluster-setup`](../cluster-setup/) (`lab-k8s`), running
- `kind` and `kubectl`
- Internet access from Docker on the first run, to pull `nginx:1.27` and `busybox:1.37`

## Safety

Everything is created in the namespace `lab-pods`, and `./run.sh cleanup` deletes that namespace. Every command passes `--context kind-lab-k8s`, so nothing acts on another cluster, whatever your current kubectl context is. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`namespace.yaml`](namespace.yaml) | The namespace `lab-pods` |
| [`pod-web.yaml`](pod-web.yaml) | `lab-web`: one nginx container, the basic pod |
| [`pod-oneshot.yaml`](pod-oneshot.yaml) | `lab-oneshot`: does one task and exits 0, `restartPolicy: Never` |
| [`pod-crash.yaml`](pod-crash.yaml) | `lab-crash`: always exits 1, `restartPolicy: Always`, ends in `CrashLoopBackOff` |
| [`pod-sidecar.yaml`](pod-sidecar.yaml) | `lab-sidecar`: nginx and a busybox sidecar sharing an `emptyDir` volume |
| [`pod-init.yaml`](pod-init.yaml) | `lab-init`: an init container prepares the page nginx then serves |
| [`pod-hooks.yaml`](pod-hooks.yaml) | `lab-hooks`: `postStart` and `preStop` hooks, and an app that handles SIGTERM |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # delete the namespace lab-pods
```

## Steps

`./run.sh` runs steps 1-10. Step 11 runs only with `./run.sh cleanup`. `kubectl apply` changes nothing when an object already matches its file, so the script is safe to re-run.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and the cluster | Verifies kind and kubectl, and that the cluster `lab-k8s` exists; lists its nodes; checks that kube-proxy and CoreDNS are ready |
| 2 | Create the namespace | `kubectl apply -f namespace.yaml` |
| 3 | Create a pod from a manifest | Applies `pod-web.yaml`, waits for Ready, and shows its node, IP and events |
| 4 | Inspect the pod | `describe`, then the phase, node, IP and conditions picked out with `jsonpath` |
| 5 | Run commands in the pod and read its logs | `exec` (hostname, and a request to nginx on localhost), then `logs` showing that request |
| 6 | See the restart policies at work | The one-shot pod ends `Completed`; the crashing pod restarts and shows `CrashLoopBackOff`, its previous logs and exit code |
| 7 | Run two containers in one pod | `READY 2/2`; the page served by nginx changes as the sidecar rewrites it |
| 8 | Prepare a pod with an init container | `Init:0/1` first, then nginx serves the page the init container wrote |
| 9 | Run lifecycle hooks | The logs show `postStart` after start, then on delete `preStop` drains for 3 seconds before the app gets SIGTERM |
| 10 | Delete a pod | `lab-web` is deleted and nothing recreates it |
| 11 | Clean up | Deletes the namespace `lab-pods` and everything in it |

## Running the commands by hand

```bash
alias k='kubectl --context kind-lab-k8s -n lab-pods'   # shorter commands for this lab
kubectl --context kind-lab-k8s apply -f namespace.yaml
k apply -f pod-web.yaml
k get pods -w                                # watch the status change; Ctrl+C to stop
k describe pod lab-web
k get pod lab-web -o yaml                    # the full object: spec and status
k exec lab-web -- curl -s http://localhost/
k exec -it lab-web -- bash                   # an interactive shell; type exit to leave
k logs lab-web
k apply -f pod-crash.yaml
k get pod lab-crash                          # RESTARTS keeps rising
k logs lab-crash --previous                  # output of the container that died
k apply -f pod-sidecar.yaml
k exec lab-sidecar -c web -- curl -s http://localhost/
k logs lab-sidecar -c content
k apply -f pod-init.yaml
k get pod lab-init                           # Init:0/1, then Running
k apply -f pod-hooks.yaml
k logs -f lab-hooks &                        # follow the logs in the background
k delete pod lab-hooks                       # preStop, then SIGTERM, in the log
k delete pod lab-web                         # gone for good
kubectl --context kind-lab-k8s delete namespace lab-pods
```

## You've got it when

You can read a pod manifest and say what each section is for. You can follow a new pod through `Pending`, `ContainerCreating` and `Running` using its events. You can explain why `lab-oneshot` shows `Completed` and `lab-crash` shows `CrashLoopBackOff`, and find the crash reason with `logs --previous`. You can say what two containers in one pod share, what an init container is for, the order of `preStop`, SIGTERM and SIGKILL when a pod stops, and why a deleted bare pod never comes back.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../cluster-setup/run.sh` first.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** the cluster's networking pods are failing, so Services and DNS names wouldn't work. Run `kubectl --context kind-lab-k8s -n kube-system logs <kube-proxy-pod> --previous`. If it says `too many open files`, another kind cluster is running too (after a reboot Docker restarts every kind node) and the host's inotify limit is too low for both: stop the other cluster's node container, or raise the limit (see the Troubleshooting section of [`cluster-setup`](../cluster-setup/README.md)). Then restart the pods: `kubectl --context kind-lab-k8s -n kube-system delete pod -l k8s-app=kube-proxy` and `kubectl --context kind-lab-k8s -n kube-system rollout restart deployment/coredns`.
- **A pod stays `Pending`:** `kubectl --context kind-lab-k8s -n lab-pods describe pod <name>` and read the events. On a kind cluster it's usually still pulling the image.
- **`ErrImagePull` or `ImagePullBackOff`:** Docker on the host can't reach Docker Hub, or the pull limit was hit. Check `docker pull nginx:1.27` on the host.
- **`logs --previous` says there is no previous container:** the crashing pod hasn't restarted yet. Wait a few seconds and run it again.
- **`error: unable to upgrade connection` on `exec`:** the container isn't running (for example `lab-oneshot`, which has finished). `exec` only works on running containers.
- **A changed manifest fails with `Forbidden: pod updates may not change fields`:** most of a pod's spec can't be changed after creation. Delete the pod and apply the file again. Controllers (lab 4 onwards) handle this for you by replacing pods.
- **The `preStop` line doesn't appear in Step 9:** the background `logs -f` may not have attached before the delete. Run the hand commands with a longer pause between them.
- **`CrashLoopBackOff` on `lab-crash` is expected.** It is the point of Step 6, and the pod keeps restarting until cleanup.
