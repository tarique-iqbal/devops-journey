# Lesson: Pods

Read this before running the lab. It assumes the [foundations](../FOUNDATIONS.md), especially section 4 (from `kubectl apply` to a running container). The [README](README.md)'s Key concepts are the short reference for later.

**In short:** a pod is one or more containers that always run together on one node, share one IP address and can share files. It's the smallest thing Kubernetes runs. kubelet restarts a crashed container in place (same pod, same IP), with a growing delay that `CrashLoopBackOff` reports. Deleting a pod sends its containers a polite stop signal first and a forced one after a grace period. A pod created on its own is never replaced if it dies, which is why you normally let a controller create pods for you.

## 1. The problem

Docker runs containers. Why doesn't Kubernetes just run containers too? Why invent a "pod"?

Because real applications often need **a few processes that must live together**: a web server and a helper that refreshes its content, an app and a proxy in front of it, an app and a log shipper reading its files. Those processes need to:

- run **on the same machine**, always;
- talk over **`localhost`**, without a network in between;
- **share files**;
- be **started, scaled and stopped as one unit**.

You could build one big container with several processes, but then you lose one image per job, separate restarts and separate resource limits. The pod is the answer: **a group of containers that share a network identity and storage, and are scheduled as one unit.** It's the smallest thing Kubernetes runs. Most pods hold one container, and that's fine: the pod is then just a wrapper with an IP.

## 2. What a pod is, in Linux terms

A pod is not a process or a VM. It's a set of Linux namespaces (private copies of things like the network, so a process sees only its own) and cgroups (kernel limits on CPU and memory) that several containers join:

```
 pod lab-sidecar (IP 10.244.1.7)
 +------------------------------------------------------------------+
 |  network namespace: ONE eth0, ONE IP, ONE localhost, ONE port space |
 |  (held open by the tiny "pause" container, which only sleeps)    |
 |                                                                  |
 |  +-------------------------+     +-------------------------+     |
 |  | container: web (nginx)  |     | container: content      |     |
 |  | own filesystem (image)  |     | own filesystem (image)  |     |
 |  | own processes           |     | own processes           |     |
 |  | listens on :80          |---->| curl localhost:80 works |     |
 |  | /usr/share/nginx/html --+-----+-- /html                 |     |
 |  +-------------------------+  |  +-------------------------+     |
 |                          volume "html" (emptyDir)                |
 +------------------------------------------------------------------+
```

| Shared by all containers in the pod | Separate per container |
|-------------------------------------|------------------------|
| Network namespace: IP, `localhost`, ports (two containers can't both use port 80) | Filesystem (each has its own image) |
| Volumes (directories the pod provides, such as the `emptyDir` above, which starts empty and lives as long as the pod), if each container mounts them | Processes (by default; `shareProcessNamespace` changes that) |
| IPC namespace (shared memory and other ways processes talk to each other) | Resource limits (lab 8), restart counting, logs |
| The node, and the pod's lifetime | Image, command, environment |

The **pause container** is the trick. It starts first, creates the namespaces and does nothing else. The app containers join its namespaces, so the pod keeps its IP even when an app container crashes and restarts. You can see the pause containers inside a node with `crictl` (the command-line tool for the node's container runtime, lab 9). The [`networking/`](../../networking/) lab `network-namespaces` builds the same thing by hand.

## 3. A pod's life

### From manifest to Running

```
apply -> API server stores it      Pending   (no node yet)
      -> scheduler picks a node    Pending   (PodScheduled=True)
      -> kubelet on that node:
           CNI gives it an IP
           pulls the images        Pending   (STATUS shows ContainerCreating)
           runs init containers    Pending   (STATUS shows Init:0/1)
           starts the containers   Running
           readiness probe passes  Running   (Ready=True: it may get traffic)
```

### Phase, conditions and container states

Three levels of detail, all in `kubectl get pod -o yaml` under `status`:

- **Phase** (`status.phase`): one word for the whole pod. `Pending`, `Running`, `Succeeded` (all containers exited 0 and won't restart), `Failed` (at least one exited non-zero and won't restart), or `Unknown` (the node stopped reporting).
- **Conditions:** the checkpoints passed: `PodScheduled`, `Initialized` (init containers done), `ContainersReady`, `Ready` (its readiness probe, a health check covered in lab 8, passes; lab 6: only Ready pods get Service traffic).
- **Container states**, one per container: `Waiting` (with a reason such as `ContainerCreating`, `ImagePullBackOff`, `CrashLoopBackOff`), `Running` (with its start time), or `Terminated` (with an exit code and a reason such as `Completed`, `Error`, `OOMKilled`). `lastState` keeps the previous one.

The **STATUS column** of `kubectl get pods` isn't the phase. It's the most interesting of all these, picked for you: `Running`, `Init:0/1`, `ContainerCreating`, `CrashLoopBackOff`, `Completed`, `Terminating`. When it says something odd, `kubectl describe pod` shows the full state and the events that explain it.

### Restart policy, exit codes and back-off

When a container's main process exits, kubelet looks at the pod's `restartPolicy`:

| restartPolicy | Exit 0 | Exit non-zero | Typical use |
|---------------|--------|---------------|-------------|
| `Always` (default) | restart | restart | servers, which should never exit |
| `OnFailure` | done | restart | batch jobs that should retry (lab 14) |
| `Never` | done (`Completed`) | done (`Error`) | one-shot tasks |

- **Restarts happen in place.** Same pod, same node, same IP, same name. The container is new, so its writable filesystem is fresh, but volumes survive. The `RESTARTS` column counts them.
- **The delay doubles:** 10 s, 20 s, 40 s and so on, up to 5 minutes, reset after the container runs for 10 minutes. `CrashLoopBackOff` doesn't mean "broken in a special way". It means "kubelet is waiting before the next restart".
- **Exit codes tell you who ended it.** `0` is success, `1` is an application error, and 128 + a signal number means a signal killed it (a signal is a message the kernel delivers to a process: SIGTERM asks it to stop, SIGKILL ends it at once): `137` is SIGKILL (often the OOM killer, the kernel ending a process that used too much memory, lab 8, or the grace period running out) and `143` is SIGTERM. `126` and `127` mean the command couldn't run or wasn't found (lab 22, case 2).
- **The reason is usually in the previous container's output.** `kubectl logs <pod> --previous` shows the stdout and stderr (the program's normal and error output) of the container that just died; plain `logs` shows the new one, which may not have failed yet.

### Logs and exec

- **Logs are the container's stdout and stderr**, captured by the container runtime and stored on the node (`/var/log/pods/`). Kubernetes doesn't read files inside the container. An app that logs only to a file shows nothing in `kubectl logs`, which is one reason for log-shipping sidecars. Logs are kept for the current container and one previous one, and they're gone when the pod is deleted.
- **`kubectl exec`** starts a *new* process inside a running container, in its namespaces. The request goes kubectl → API server → kubelet → runtime. It needs the container to have the program you ask for: minimal images often have no shell, and lab 22 uses `kubectl debug` for those.

## 4. More than one container

There are three patterns, and the difference is *when* each container runs:

```
time ---->
init containers:   [prepare-1] [prepare-2]                       (one after another, each to completion)
main containers:                           [web ..................]  (all at once, until the pod ends)
sidecar:                                   [content ..............]  (alongside, for the pod's whole life)
```

- **Init containers** run **one at a time, in order, each to completion**, before any main container starts. If one fails, kubelet retries it (with `restartPolicy: Always` or `OnFailure`) and the main containers never start: `Init:0/1`, or `Init:CrashLoopBackOff`. Use them for set-up: wait for a database to answer, fetch configuration, run a migration, fix file permissions. They can use tools and credentials the main image doesn't need.
- **Sidecars** are helpers that run next to the main container for the pod's whole life: a proxy, a log shipper, a content refresher (this lab). The classic way, used in this lab, is simply a second entry under `containers`. Since Kubernetes 1.29 there's also a **native sidecar**: an init container with `restartPolicy: Always`. It starts *before* the main containers (so the proxy is ready first) and stops *after* them, which fixes the old problems of a sidecar starting late or keeping a finished Job (a pod meant to run to completion, lab 14) alive.
- **When not to:** containers in one pod are scaled together. A web server and its database don't belong in one pod, because you'd scale the database every time you add a web server. One pod per component, with a Service between them (lab 6), is the rule; sidecars are for helpers that are truly tied to one instance.

## 5. Stopping a pod

Deleting a pod is a request to stop, with a sequence designed to let the app finish its work:

```
kubectl delete pod lab-hooks
  t=0   pod marked Terminating (deletionTimestamp set)
        |-- removed from Service endpoints (lab 6)        } these two happen
        |-- preStop hook runs (here: logs, sleeps 3 s)    } at the same time
  t=3s  container's main process (PID 1) gets SIGTERM -> app cleans up and exits
  ...   kubelet waits until terminationGracePeriodSeconds (30 s default, 15 s in this lab)
        counted from t=0 (the preStop hook uses up part of it)
  t=15s anything still running gets SIGKILL (exit 137)
        pod object removed from the API
```

- **SIGTERM goes to PID 1 only** (the container's first process, the one its command started). If PID 1 is a shell that doesn't forward signals, or a process that ignores SIGTERM, nothing happens until SIGKILL. The hooks pod here uses `trap` (a shell command that runs code when a signal arrives) so its shell handles SIGTERM. Lab 22's case 2 shows both cases.
- **`preStop` exists because of the race** between "remove from endpoints" and "stop": a short sleep lets every node stop sending new connections before the app stops accepting them.
- **`postStart`** runs right after the container is created, *in parallel* with its main process. It's not guaranteed to run before the app starts, and the container isn't `Running` until the hook finishes. It's rarely the right tool. An init container or the app itself usually is.

## 6. Pods are disposable

A bare pod, like every pod in this lab, is **not managed by anything**. If you delete it, it's gone. If its node dies, it's gone; nobody reschedules it. A pod is never moved: "moving" means deleting it and creating a new one elsewhere, with a new name and a new IP.

That's why you almost never create pods directly. You create a controller that creates them: a ReplicaSet or Deployment (labs 4-5) for servers, a Job for tasks (lab 14), a StatefulSet for things that need an identity (lab 13). Step 10 deletes a pod to show that nothing brings it back. Lab 4 shows something that does.

## 7. What each step shows

| Step | What happens | What to look for |
|------|--------------|------------------|
| 3 | `lab-web` (nginx) created and Ready | Its node and pod IP; the events: Scheduled, Pulling, Pulled, Created, Started (section 3) |
| 4 | `describe` and `jsonpath` | Phase `Running`, the four conditions all `True`, the container state with its start time |
| 5 | `exec` and `logs` | `hostname` prints the pod's name; the request you made with exec appears in nginx's log (section 3: logs are stdout) |
| 6 | `lab-oneshot` (Never) and `lab-crash` (Always) | `Completed` versus a rising `RESTARTS` and `CrashLoopBackOff`; `logs --previous`; last exit code 1 (section 3) |
| 7 | `lab-sidecar`: nginx plus a content writer | `READY 2/2`; the page changes every 5 s, written by one container, served by the other through a shared volume (sections 2 and 4) |
| 8 | `lab-init` | `Init:0/1` first, then the page the init container wrote (section 4) |
| 9 | `lab-hooks`, deleted while its logs are followed | The order: `postStart`, then on delete `preStop`, 3 s later SIGTERM, a clean exit (section 5) |
| 10 | `lab-web` deleted | Nothing recreates it (section 6) |

## 8. Common misconceptions

| Belief | Reality |
|--------|---------|
| "A pod is a container" | It's a group of containers sharing a network namespace and volumes, usually a group of one |
| "A restarted container is a new pod" | Same pod, same IP; only the container is new. A *replaced* pod (by a controller) is new |
| "`CrashLoopBackOff` is an error type" | It's kubelet waiting between restarts. The error is in `logs --previous` and the exit code |
| "Containers in a pod can use the same port" | They share one network namespace, so one port space |
| "Kubernetes reads my app's log files" | It captures stdout and stderr only |
| "`kubectl delete` kills the pod immediately" | SIGTERM first, SIGKILL only after the grace period |
| "postStart runs before my app" | It runs alongside it, with no ordering guarantee |
| "If the node dies, the pod moves" | A bare pod is gone. A controller makes a *new* pod elsewhere |

## 9. Check yourself

1. Two containers in a pod both try to listen on port 8080. What happens?
2. A pod shows `RESTARTS 5` and `CrashLoopBackOff`. Which two commands do you run first?
3. A container exits with code 137 and the reason isn't `OOMKilled`. What's a likely cause?
4. Why does a pod keep its IP when its only container crashes and restarts?
5. Your app needs a database schema migrated before it starts. Init container, sidecar or postStart hook?
6. You set `terminationGracePeriodSeconds: 10` and a `preStop` that sleeps 15 s. What happens?

<details>
<summary>Answers</summary>

1. The second one fails to bind ("address already in use"), because they share one network namespace, and it crash-loops.
2. `kubectl describe pod <name>` (state, exit code, events) and `kubectl logs <name> --previous` (what the dead container printed).
3. SIGKILL from the grace period running out: the app ignored SIGTERM, or PID 1 is a shell that didn't pass it on.
4. The IP belongs to the pod's network namespace, which the pause container holds open. App containers come and go inside it.
5. An init container: it runs to completion before the app starts, and the app doesn't start if it fails. A sidecar runs alongside, and postStart has no ordering guarantee.
6. The grace period counts from the delete, preStop included. After 10 s kubelet sends SIGKILL, so the hook is cut short and the app never gets a clean SIGTERM.

</details>

## Further reading

- [Pods](https://kubernetes.io/docs/concepts/workloads/pods/)
- [Pod lifecycle](https://kubernetes.io/docs/concepts/workloads/pods/pod-lifecycle/): phases, conditions, restart policy, termination
- [Init containers](https://kubernetes.io/docs/concepts/workloads/pods/init-containers/) and [sidecar containers](https://kubernetes.io/docs/concepts/workloads/pods/sidecar-containers/)
- [Container lifecycle hooks](https://kubernetes.io/docs/concepts/containers/container-lifecycle-hooks/)
- [Debug running pods](https://kubernetes.io/docs/tasks/debug/debug-application/debug-running-pod/)
