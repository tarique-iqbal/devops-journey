# Probes and resources

Tell Kubernetes when a container is healthy and ready, and how much CPU and memory it may use. You'll restart a stuck container with a liveness probe, keep a pod out of a Service with a readiness probe, give a slow app time to start with a startup probe, watch requests decide where a pod can run, read the three QoS classes, push a container over its memory limit until it is `OOMKilled`, and see a CPU limit throttle a busy loop. It is lab 8 of the Kubernetes labs and uses the cluster from [`cluster-setup`](../cluster-setup/).

## What you learn

- The three probes, what each one decides, and what kubelet does when it fails
- Why a pod can be `Running` but not `Ready`, and what that means for a Service
- Why slow-starting apps need a startup probe instead of a long liveness delay
- The difference between requests (scheduling) and limits (enforcement)
- How Kubernetes picks a pod's QoS class, and which pods are evicted first
- Why going over the memory limit kills a container, and going over the CPU limit only slows it down

## Key concepts

- **Probe:** a check kubelet runs on a container on a schedule. It can run a command (`exec`), send an HTTP GET (`httpGet`, success is a 2xx or 3xx status), open a TCP connection (`tcpSocket`) or call a gRPC health service (`grpc`). `periodSeconds`, `timeoutSeconds`, `failureThreshold`, `successThreshold` and `initialDelaySeconds` control timing.
- **Liveness probe:** "is this container still working?" After `failureThreshold` failures in a row, kubelet kills the container, and the pod's `restartPolicy` restarts it. It's for hangs and deadlocks that the process can't detect itself. A liveness probe that checks a dependency (a database, another service) is a common mistake: when the dependency fails, every pod restarts and makes things worse.
- **Readiness probe:** "should this container get traffic now?" A failing pod is marked not `Ready` and its endpoint becomes `ready=false`, so Services stop sending it requests (lab 6), but it isn't restarted. Rolling updates (lab 5) also wait for readiness. It runs for the container's whole life, so a pod can drop out of a Service temporarily, for example while overloaded.
- **Startup probe:** "has this container finished starting?" Until it first succeeds, liveness and readiness probes don't run. It allows `failureThreshold × periodSeconds` to start (60 seconds here), after which liveness can be strict. Without it, a slow app needs a long `initialDelaySeconds` on liveness, which also delays detecting real hangs.
- **Requests:** the CPU and memory a container is guaranteed. The scheduler places a pod only on a node whose allocatable capacity, minus the requests of the pods already there, covers it. Actual use doesn't count, so a pod with no requests can land on a busy node, and a pod with a huge request stays `Pending` (`FailedScheduling`, `Insufficient memory`).
- **Limits:** the most a container may use, enforced by the kernel through the container's cgroup (cgroup v2 here). CPU is measured in cores or millicores (`100m` is a tenth of a core); memory in bytes (`64Mi`).
- **CPU limit:** becomes `cpu.max`, a time budget per 100 ms period (`10000 100000` for `100m`). A container that uses its budget waits for the next period: it's throttled, never killed. `cpu.stat` counts the throttled periods. Throttling shows as latency, so many teams set CPU requests and no CPU limits.
- **Memory limit:** becomes `memory.max`. Memory can't be throttled, so a container that goes over is killed by the kernel's OOM killer. Kubernetes records `OOMKilled` and exit code 137 (128 + signal 9, `SIGKILL`).
- **QoS class:** set from requests and limits in `status.qosClass`. `Guaranteed`: every container has CPU and memory requests equal to limits. `Burstable`: some requests or limits, but not Guaranteed. `BestEffort`: none at all. When a node runs short of memory, kubelet evicts BestEffort pods first, then Burstable pods using more than their requests, and Guaranteed pods last.
- **Node allocatable:** what the scheduler may hand out on a node: its capacity minus what's reserved for the system and kubelet. On kind every node reports the whole host's CPUs and memory, since they're all containers on the same machine.
- **Measuring use:** `kubectl top` needs metrics-server, which lab 17 installs. This lab reads the cgroup files instead.

## Prerequisites

- The cluster from [`cluster-setup`](../cluster-setup/) (`lab-k8s`), running
- `kind` and `kubectl`
- Internet access from Docker, to pull `busybox:1.37`, `nginx:1.27` and `polinux/stress:1.0.4`

## Safety

Everything is created in the namespace `lab-probes`, and `./run.sh cleanup` deletes that namespace. Every command passes `--context kind-lab-k8s`, so nothing acts on another cluster, whatever your current kubectl context is. The memory and CPU tests are held by their own limits (64 MiB, a tenth of a CPU), so they can't take over the host. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`namespace.yaml`](namespace.yaml) | The namespace `lab-probes` |
| [`pod-liveness.yaml`](pod-liveness.yaml) | `lab-liveness`: a liveness probe on `/tmp/healthy` |
| [`deployment-readiness.yaml`](deployment-readiness.yaml) | `lab-web`: two nginx pods with a readiness probe on `/ready.html`, and a Service |
| [`pod-startup.yaml`](pod-startup.yaml) | `lab-no-startup` and `lab-slow-start`: an app that takes 20 seconds to start, without and with a startup probe |
| [`pod-too-big.yaml`](pod-too-big.yaml) | `lab-too-big`: requests 64Gi of memory and can't be scheduled |
| [`pods-qos.yaml`](pods-qos.yaml) | `lab-guaranteed`, `lab-burstable` and `lab-besteffort`: one pod per QoS class |
| [`pod-oom.yaml`](pod-oom.yaml) | `lab-oom`: tries to use 150 MiB with a 64 MiB limit |
| [`pod-cpu.yaml`](pod-cpu.yaml) | `lab-cpu`: a busy loop with a CPU limit of `100m` |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # delete the namespace lab-probes
```

## Steps

`./run.sh` runs steps 1-9. Step 10 runs only with `./run.sh cleanup`. Each step deletes and recreates its own objects, so the script is safe to re-run. The probe steps wait on timers, so the whole run takes a few minutes.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and the cluster | Verifies kind and kubectl, and that the cluster `lab-k8s` exists; lists its nodes; checks that kube-proxy and CoreDNS are ready |
| 2 | Create the namespace | `kubectl apply -f namespace.yaml` |
| 3 | Restart a stuck container with a liveness probe | Removes `/tmp/healthy`; after two failed checks the container restarts (`RESTARTS 1`) and the events say why |
| 4 | Keep traffic away with a readiness probe | Pods `Running` but `0/1` with `ready=false` endpoints; creating `/ready.html` makes them Ready; removing it from one pod takes only that pod out of the Service |
| 5 | Give a slow app time to start with a startup probe | `lab-slow-start` is Ready after about 20 seconds; `lab-no-startup` keeps being killed before it finishes starting |
| 6 | See requests drive scheduling | Node allocatable, the requests already placed on a worker, and `lab-too-big` stuck `Pending` with `FailedScheduling` |
| 7 | Read the QoS classes | `Guaranteed`, `Burstable` and `BestEffort` next to the requests and limits that produce them |
| 8 | Go over the memory limit | `lab-oom` ends `OOMKilled` with exit code 137 |
| 9 | Hit the CPU limit | `cpu.max` is `10000 100000`; `nr_throttled` in `cpu.stat` keeps rising; the pod keeps running |
| 10 | Clean up | Deletes the namespace `lab-probes` and everything in it |

## Running the commands by hand

```bash
alias k='kubectl --context kind-lab-k8s -n lab-probes'   # shorter commands for this lab
kubectl --context kind-lab-k8s apply -f namespace.yaml
k apply -f pod-liveness.yaml
k exec lab-liveness -- rm /tmp/healthy
k get pod lab-liveness -w                        # RESTARTS goes to 1; Ctrl+C to stop
k apply -f deployment-readiness.yaml
k get pods -l app=lab-web                        # Running, 0/1
k exec <pod> -- touch /usr/share/nginx/html/ready.html
k get endpointslices -l kubernetes.io/service-name=lab-web -o yaml
k apply -f pod-startup.yaml
k get pods lab-no-startup lab-slow-start -w
k apply -f pod-too-big.yaml
k describe pod lab-too-big                       # FailedScheduling: Insufficient memory
kubectl --context kind-lab-k8s describe node lab-k8s-worker   # see "Allocated resources"
k apply -f pods-qos.yaml
k get pods -o custom-columns=NAME:.metadata.name,QOS:.status.qosClass
k apply -f pod-oom.yaml
k describe pod lab-oom                           # Reason: OOMKilled, Exit Code: 137
k apply -f pod-cpu.yaml
k exec lab-cpu -- cat /sys/fs/cgroup/cpu.max /sys/fs/cgroup/cpu.stat
kubectl --context kind-lab-k8s delete namespace lab-probes
```

## You've got it when

You can say which probe answers which question (working, ready for traffic, finished starting) and what kubelet does when each fails. You can explain why a pod was restarted (liveness, `OOMKilled`) or left out of a Service (readiness), using `describe`, events and the container's last state. You can say why requests decide scheduling and limits decide enforcement, name the three QoS classes and which is evicted first, and explain why memory over the limit kills a container while CPU over the limit only slows it down.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../cluster-setup/run.sh` first.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** the cluster's networking pods are failing, so Services and DNS names wouldn't work. Run `kubectl --context kind-lab-k8s -n kube-system logs <kube-proxy-pod> --previous`. If it says `too many open files`, another kind cluster is running too (after a reboot Docker restarts every kind node) and the host's inotify limit is too low for both: stop the other cluster's node container, or raise the limit (see the Troubleshooting section of [`cluster-setup`](../cluster-setup/README.md)). Then restart the pods: `kubectl --context kind-lab-k8s -n kube-system delete pod -l k8s-app=kube-proxy` and `kubectl --context kind-lab-k8s -n kube-system rollout restart deployment/coredns`.
- **Step 4 prints a `rollout status` error:** expected. The pods can't become available until `/ready.html` exists.
- **`lab-no-startup` shows `CrashLoopBackOff`:** expected. Liveness keeps killing it, and kubelet's restart delay grows each time (lab 2).
- **`lab-oom` shows `Error` or `Completed` instead of `OOMKilled`:** check `kubectl --context kind-lab-k8s -n lab-probes describe pod lab-oom`. If the container wasn't killed, the image may not have allocated memory as expected; check `kubectl logs lab-oom`.
- **`cat: can't open '/sys/fs/cgroup/cpu.max'`:** the node uses cgroup v1, where the files are `cpu.cfs_quota_us` and `cpu.stat` under `/sys/fs/cgroup/cpu/`. This host uses cgroup v2.
- **A probe flaps on a busy machine:** `timeoutSeconds` defaults to 1 second. Raise it, or `failureThreshold`, for slow checks.
- **`ImagePullBackOff` on `lab-oom`:** Docker on the host can't reach Docker Hub. Check `docker pull polinux/stress:1.0.4` on the host.
