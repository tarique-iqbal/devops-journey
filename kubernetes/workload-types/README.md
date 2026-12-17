# Workload types

Meet the controllers for workloads that aren't long-running apps. You'll run a one-off task with a Job, split work over parallel indexed pods, watch a failing Job retry until its backoff limit, stop Jobs early with a pod failure policy and a deadline, run a Job on a schedule with a CronJob, see a finished Job delete itself, and run one pod per node with a DaemonSet, first on the workers only and then everywhere. It is lab 14 of the Kubernetes labs and uses the cluster from [`cluster-setup`](../cluster-setup/).

## What you learn

- How a Job differs from a Deployment: it runs pods to completion instead of forever
- Completions, parallelism and indexed Jobs
- How Jobs handle failure: backoff, `backoffLimit`, pod failure policies and `activeDeadlineSeconds`
- How a CronJob schedules Jobs, and its concurrency, deadline and history settings
- How finished Jobs are cleaned up with `ttlSecondsAfterFinished`
- What a DaemonSet does, and how taints and tolerations decide which nodes it covers
- Which controller to pick for a new workload

## Key concepts

- **Job:** creates pods until a given number succeed (`completions`, default 1), running up to `parallelism` at once, then stops. Pods use `restartPolicy: Never` (a failed pod is replaced by a new one) or `OnFailure` (the container is restarted in the same pod). Finished pods stay `Completed` so their logs can be read.
- **Indexed Job:** with `completionMode: Indexed`, each pod gets an index from 0 to `completions - 1` (in `JOB_COMPLETION_INDEX` and the pod name), so the work can be split without a work queue.
- **Backoff:** a failed pod is retried after 10s, 20s, 40s and so on, up to 6 minutes, until `backoffLimit` (default 6) retries are used; then the Job is `Failed` with `BackoffLimitExceeded`.
- **Pod failure policy:** rules on exit codes or pod conditions that fail the Job at once (`FailJob`), ignore the failure (`Ignore`, e.g. a pod evicted by a node drain), or count it normally. Saves retries that can't help.
- **activeDeadlineSeconds:** a time limit for the whole Job, retries included; when it passes, the Job's pods are killed and it fails with `DeadlineExceeded`.
- **ttlSecondsAfterFinished:** the TTL controller deletes a finished Job (and its pods, by garbage collection) this long after it completes or fails.
- **CronJob:** creates a Job from `jobTemplate` at each time in `schedule` (cron syntax, in `timeZone`). `concurrencyPolicy` (`Allow`, `Forbid`, `Replace`) decides what happens if the previous run is still going; `startingDeadlineSeconds` skips runs that start too late (after controller downtime, say); `successfulJobsHistoryLimit` and `failedJobsHistoryLimit` keep the newest Jobs; `suspend: true` pauses it. A CronJob may, rarely, create a Job twice or not at all, so its jobs should be safe to run twice.
- **DaemonSet:** runs one pod on every node that matches its node selector and tolerations, and follows nodes as they join or leave. There is no replica count. Used for node agents: log collectors, monitoring exporters, kube-proxy and the CNI plugin (kindnet here, the AWS VPC CNI on EKS).
- **Taints and tolerations:** a taint on a node keeps pods away unless they tolerate it. The control-plane node's `node-role.kubernetes.io/control-plane:NoSchedule` taint keeps ordinary workloads off it; system DaemonSets tolerate everything. Lab 16 covers taints in depth.

## Prerequisites

- The cluster from [`cluster-setup`](../cluster-setup/) (`lab-k8s`), running
- `kind` and `kubectl` on the host
- Internet access from Docker, to pull `busybox:1.37`

## Safety

Everything is created in the namespace `lab-workloads`, and `./run.sh cleanup` deletes it. The DaemonSet mounts each node's `/var/log` read-only, inside the kind node containers. Every kubectl command passes `--context kind-lab-k8s`. No AWS, no cost. The lab takes a few minutes, mostly waiting for the retries in Step 5, the next whole minute in Step 7 and the TTL in Step 8.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`namespace.yaml`](namespace.yaml) | The namespace `lab-workloads` |
| [`job-once.yaml`](job-once.yaml) | `lab-once`: one pod to completion, deleted 60 seconds after it finishes |
| [`job-indexed.yaml`](job-indexed.yaml) | `lab-batch`: 6 completions, 2 at a time, indexed |
| [`job-failures.yaml`](job-failures.yaml) | `lab-flaky` (backoff limit 2), `lab-fatal` (fails on exit code 42), `lab-timeout` (10-second deadline) |
| [`cronjob.yaml`](cronjob.yaml) | `lab-tick`: every minute in UTC, `Forbid`, 30-second starting deadline, history 2 and 1 |
| [`daemonset.yaml`](daemonset.yaml) | `lab-node-agent`: one pod per worker, reading the node's `/var/log` |
| [`daemonset-all-nodes.yaml`](daemonset-all-nodes.yaml) | The same DaemonSet with a toleration for the control-plane taint |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # delete the namespace lab-workloads
```

## Steps

`./run.sh` runs steps 1-11. Step 12 runs only with `./run.sh cleanup`. Jobs can't be changed once they exist and finished ones stay (apart from `lab-once`), so run cleanup before running the lab a second time.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and the cluster | Verifies kind and kubectl, and that the cluster `lab-k8s` exists; checks kube-proxy and CoreDNS |
| 2 | Create the namespace | `kubectl apply -f namespace.yaml` |
| 3 | Run a task to completion with a Job | `lab-once` goes to `Complete`; its pod stays `Completed`; its logs |
| 4 | Run work in parallel with an indexed Job | Two pods at a time until six succeed; each pod's log names its batch |
| 5 | Retry a failing Job until its backoff limit | Three failed pods, spaced by the backoff; `Failed` with `BackoffLimitExceeded` |
| 6 | Stop early with a pod failure policy and a deadline | `lab-fatal` fails after one pod (exit code 42); `lab-timeout` fails after 10 seconds with `DeadlineExceeded` |
| 7 | Run a Job on a schedule with a CronJob | A manual run with `create job --from=cronjob/lab-tick`, then the first scheduled run and its log; the CronJob suspended |
| 8 | See a finished Job clean itself up | `lab-once` disappears 60 seconds after it finished |
| 9 | Run one pod per node with a DaemonSet | The system DaemonSets, the node taints, and `lab-node-agent` on the two workers |
| 10 | Add a toleration to run on every node | The diff between the manifests; a rolling update to three pods, one per node |
| 11 | Pick the right controller | The lab's objects and a table of Deployment, StatefulSet, Job, CronJob and DaemonSet |
| 12 | Clean up | Deletes the namespace `lab-workloads` |

## Running the commands by hand

```bash
alias k='kubectl --context kind-lab-k8s -n lab-workloads'   # shorter commands for this lab
kubectl --context kind-lab-k8s apply -f namespace.yaml
k apply -f job-once.yaml; k get jobs,pods; k logs job/lab-once
k apply -f job-indexed.yaml; k get pods -w                    # two at a time
k logs -l batch.kubernetes.io/job-name=lab-batch --prefix
k apply -f job-failures.yaml; k get pods -w                   # retries with growing delays
k describe job lab-flaky                                      # BackoffLimitExceeded
k apply -f cronjob.yaml
k create job lab-tick-now --from=cronjob/lab-tick
k get cronjob,jobs -w                                         # a new Job every minute
k patch cronjob lab-tick -p '{"spec":{"suspend":true}}'
k apply -f daemonset.yaml; k get pods -o wide                 # one per worker
k apply -f daemonset-all-nodes.yaml; k get pods -o wide       # one per node
kubectl --context kind-lab-k8s delete namespace lab-workloads
```

## You've got it when

You can pick the right controller for a one-off task, a schedule and a per-node agent, and say why a Deployment would be wrong for each. You can make a Job run in parallel, say how it retries and when it gives up, stop it early on a fatal error or a deadline, and keep finished Jobs from piling up. You can explain why a DaemonSet has no replica count and what decides which nodes it runs on.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../cluster-setup/run.sh` first.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** the cluster's system pods are failing. Run `kubectl --context kind-lab-k8s -n kube-system logs <kube-proxy-pod> --previous`. If it says `too many open files`, another kind cluster is running too (after a reboot Docker restarts every kind node) and the host's inotify limit is too low for both: stop the other cluster's node container, or raise the limit (see the Troubleshooting section of [`cluster-setup`](../cluster-setup/README.md)). Then restart the pods: `kubectl --context kind-lab-k8s -n kube-system delete pod -l k8s-app=kube-proxy` and `kubectl --context kind-lab-k8s -n kube-system rollout restart deployment/coredns`.
- **`field is immutable` when applying a Job:** a Job's pod template can't change after it is created. Delete the Job (or run `./run.sh cleanup`) and apply again.
- **Step 3's `kubectl logs job/lab-once` fails with not found:** more than 60 seconds passed and the TTL controller deleted the Job; that is Step 8's point, a little early.
- **Step 5 takes longer than a minute:** the retries wait 10 and then 20 seconds, plus pod start-up. The timeout is 4 minutes.
- **Step 7 waits and the scheduled Job never appears:** the CronJob was suspended by an earlier run of the lab, or the controller missed the 30-second starting deadline. Check `kubectl --context kind-lab-k8s -n lab-workloads get cronjob lab-tick` (`SUSPEND`, `LAST SCHEDULE`) and run cleanup before starting again.
- **The DaemonSet has fewer pods than expected:** a node is tainted, cordoned or not ready. Compare `kubectl --context kind-lab-k8s get nodes` with the DaemonSet's `DESIRED` count.
