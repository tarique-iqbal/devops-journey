# Autoscaling

Make an app grow and shrink with its load. You'll install metrics-server, read the metrics it serves, put a HorizontalPodAutoscaler on a CPU-bound app, generate load and watch the replica count rise and fall, see why an HPA without CPU requests never scales, and read the VerticalPodAutoscaler's recommendation for the app's requests. It is lab 17 of the Kubernetes labs and uses the cluster from [`cluster-setup`](../cluster-setup/).

## What you learn

- Where resource metrics come from (kubelet, metrics-server, the metrics API) and what `kubectl top` shows
- How the HPA computes the replica count, and why it needs CPU requests
- How `behavior` controls the speed of scaling up and down, and why scale-down waits
- How to read an HPA's status, conditions and events
- What the VPA recommends, and why the VPA and HPA shouldn't act on the same metric
- What scales the nodes (Cluster Autoscaler, Karpenter), and why kind can't

## Key concepts

- **Resource metrics pipeline:** each kubelet reads its containers' CPU and memory usage from cgroups and serves them at `/metrics/resource`. metrics-server scrapes every kubelet every 15 s, keeps only the latest values in memory, and serves them through the API server as the aggregated API `metrics.k8s.io` (an `APIService` object routes those paths to it). `kubectl top`, the HPA and the VPA recommender read it. It is not monitoring: no history, no dashboards (that's Prometheus, as in the EKS monitoring lab). Kind's kubelets have self-signed certificates, so the lab runs metrics-server with `--kubelet-insecure-tls`; EKS doesn't need that.
- **HorizontalPodAutoscaler (`autoscaling/v2`):** a controller in `kube-controller-manager` that every 15 s compares a metric with a target and sets the `replicas` of a Deployment, StatefulSet or anything with a scale subresource. For a `Utilization` target: `desired = ceil(current replicas × current utilization / target utilization)`, where utilization is the average usage as a percentage of the pods' **request**. Changes within 10% of the target are ignored (tolerance). It never goes below `minReplicas` or above `maxReplicas`.
- **Metric types:** `Resource` (CPU, memory of the pods), `ContainerResource` (one container), `Pods` and `Object` (custom metrics such as requests per second, served by an adapter such as the Prometheus Adapter) and `External` (from outside the cluster, such as a queue's length; KEDA is the common way). With several metrics the HPA takes the largest result.
- **`behavior`:** `scaleUp` and `scaleDown` each have a `stabilizationWindowSeconds` (scale-down uses the highest recommendation of that window, default 300 s, so a brief dip doesn't remove pods) and `policies` limiting the change per period (pods or percent). The lab shortens scale-down to 60 s.
- **Requests matter:** without a CPU request a `Utilization` target can't be computed: the HPA shows `<unknown>`, `ScalingActive=False`, `FailedGetResourceMetric`, and does nothing. Requests set too high make the HPA scale late, too low make it scale early (and the scheduler overcommit). Memory is a poor scaling signal for most apps, since few release memory when load drops.
- **Don't fight the HPA:** once an HPA manages a Deployment, leave `replicas` out of the manifest you apply (or every `apply` resets it), and don't scale it by hand.
- **VerticalPodAutoscaler:** a separate project (CRDs plus three components). The recommender learns each container's usage and writes `target`, `lowerBound` and `upperBound` requests into the VPA's status; the updater evicts pods whose requests are far off, and the admission controller sets the recommended requests on new pods. `updateMode: Off` only recommends; `Initial`, `Recreate` and `InPlaceOrRecreate` (resize without restart, built on in-place pod resize) apply them. Don't let VPA and HPA act on the same CPU or memory metric: changing the request changes the utilization the HPA sees.
- **Node autoscaling:** when pods are `Pending` for lack of room, the Cluster Autoscaler (node groups, as in EKS managed node groups) or Karpenter (picks instance types per pod) adds nodes, and removes underused ones. kind's nodes are containers it can't create, so this is out of scope here; the HPA in this lab only ever adds pods.

## Prerequisites

- The cluster from [`cluster-setup`](../cluster-setup/) (`lab-k8s`), running
- `kind`, `kubectl` and `helm` on the host
- Internet access, to pull the charts `metrics-server` 3.14.0 (from `https://kubernetes-sigs.github.io/metrics-server/`) and `vertical-pod-autoscaler` 0.18.0 (from `https://kubernetes.github.io/autoscaler`), and the images `registry.k8s.io/metrics-server/metrics-server:v0.9.0`, `registry.k8s.io/autoscaling/vpa-recommender:1.8.1`, `python:3.14-alpine`, `busybox:1.37` and `registry.k8s.io/pause:3.10`
- No other metrics-server in the cluster (Step 1 checks)

## Safety

The lab uses two namespaces labeled `lab=autoscaling`: `lab-autoscaling` (the app, the load generator, the HPAs and the VPA) and `lab-autoscaling-system` (the add-ons). Both add-ons are cluster-wide: metrics-server registers the `APIService` `v1beta1.metrics.k8s.io` and cluster roles, and the VPA chart adds cluster roles and the CRDs `verticalpodautoscalers.autoscaling.k8s.io` and `verticalpodautoscalercheckpoints.autoscaling.k8s.io`. Both charts are installed with `--repo`, so your Helm repo list is untouched. `./run.sh cleanup` deletes the app's namespace, uninstalls both releases, deletes the VPA CRDs and the remaining namespace. Every kubectl and helm command passes the `kind-lab-k8s` context. The load uses up to about half a CPU of the host for a few minutes. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`namespace.yaml`](namespace.yaml) | The namespaces `lab-autoscaling` and `lab-autoscaling-system` |
| [`metrics-server-values.yaml`](metrics-server-values.yaml) | Helm values: `--kubelet-insecure-tls` for kind |
| [`burn.py`](burn.py) | The app: an HTTP server that spends 20 ms of CPU per request; becomes the ConfigMap `lab-cpu-code` |
| [`app.yaml`](app.yaml) | Deployment `lab-cpu` (`python:3.14-alpine`, requests 200m CPU, limit 500m) and Service `lab-cpu` |
| [`load.yaml`](load.yaml) | Deployment `lab-load` (busybox `wget` in a loop), 0 replicas until Step 7 |
| [`hpa.yaml`](hpa.yaml) | HPA `lab-cpu`: 50% CPU, 1-8 replicas, 60 s scale-down window |
| [`no-requests.yaml`](no-requests.yaml) | Deployment and HPA `lab-no-requests`, without a CPU request |
| [`vpa-values.yaml`](vpa-values.yaml) | Helm values: VPA recommender only, CRDs removed on uninstall |
| [`vpa.yaml`](vpa.yaml) | VPA `lab-cpu`, `updateMode: Off` |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # remove everything the lab added
```

## Steps

`./run.sh` runs steps 1-11 (about 15 minutes, most of it in Steps 7, 8 and 11). Step 12 runs only with `./run.sh cleanup`. `kubectl apply` and `helm upgrade --install` change nothing when the objects already match, so the script is safe to re-run.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and the cluster | Verifies kind, kubectl and helm, that the cluster `lab-k8s` exists and has no other metrics API; checks that kube-proxy and CoreDNS are ready |
| 2 | Create the namespaces | And `kubectl top nodes` failing: no metrics API yet |
| 3 | Install metrics-server | Helm chart 3.14.0, the `APIService` turning `Available`, then `kubectl top nodes` |
| 4 | Deploy the app and the load generator | `lab-cpu` (1 pod, 200m request) and `lab-load` (0 pods) |
| 5 | Read the metrics | `kubectl top pods`, the raw metrics API, the kubelet's `/metrics/resource` |
| 6 | Create the HPA | `<unknown>`, then about `1%/50%` at 1 replica |
| 7 | Generate load and watch it scale out | 2 load pods; the replica count, utilization and desired count every 15 s until stable, usually at 4-6 |
| 8 | Stop the load and watch it scale in | Back to 1 after the 60 s window; `describe hpa` with the events |
| 9 | An HPA without CPU requests | `<unknown>`, `ScalingActive=False`, `FailedGetResourceMetric` |
| 10 | Install the VPA recommender and create a VPA | Helm chart 0.18.0, recommender only; VPA `lab-cpu` in `Off` mode; 1 load pod |
| 11 | Read the VPA's recommendation | `lowerBound`, `target`, `upperBound` next to the current request; load stopped |
| 12 | Clean up | The app's namespace, both releases, the VPA CRDs, the add-on namespace |

## Running the commands by hand

```bash
kubectl --context kind-lab-k8s apply -f namespace.yaml
helm --kube-context kind-lab-k8s upgrade --install lab-metrics-server metrics-server \
  --repo https://kubernetes-sigs.github.io/metrics-server/ --version 3.14.0 \
  -n lab-autoscaling-system -f metrics-server-values.yaml --wait
kubectl --context kind-lab-k8s top nodes
kubectl --context kind-lab-k8s -n lab-autoscaling create configmap lab-cpu-code --from-file=burn.py
kubectl --context kind-lab-k8s apply -f app.yaml -f load.yaml -f hpa.yaml
kubectl --context kind-lab-k8s -n lab-autoscaling scale deployment/lab-load --replicas=2
kubectl --context kind-lab-k8s -n lab-autoscaling get hpa lab-cpu --watch      # Ctrl+C when stable
kubectl --context kind-lab-k8s -n lab-autoscaling scale deployment/lab-load --replicas=0
kubectl --context kind-lab-k8s -n lab-autoscaling describe hpa lab-cpu
kubectl --context kind-lab-k8s apply -f no-requests.yaml
helm --kube-context kind-lab-k8s upgrade --install lab-vpa vertical-pod-autoscaler \
  --repo https://kubernetes.github.io/autoscaler --version 0.18.0 \
  -n lab-autoscaling-system -f vpa-values.yaml --wait
kubectl --context kind-lab-k8s apply -f vpa.yaml
kubectl --context kind-lab-k8s -n lab-autoscaling describe vpa lab-cpu
./run.sh cleanup
```

## You've got it when

You can explain how the HPA got from 1 replica to the number it settled on, with the formula and the request it divides by, why scaling in took longer than scaling out, and why `lab-no-requests` never scaled. You can read a VPA recommendation and say whether the app's request is too high or too low, and why you wouldn't let VPA apply it while an HPA scales on CPU.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../cluster-setup/run.sh` first.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** the cluster's networking pods are failing, so the load generator couldn't reach the Service. Run `kubectl --context kind-lab-k8s -n kube-system logs <kube-proxy-pod> --previous`. If it says `too many open files`, another kind cluster is running too (after a reboot Docker restarts every kind node) and the host's inotify limit is too low for both: stop the other cluster's node container, or raise the limit (see the Troubleshooting section of [`cluster-setup`](../cluster-setup/README.md)). Then restart the pods: `kubectl --context kind-lab-k8s -n kube-system delete pod -l k8s-app=kube-proxy` and `kubectl --context kind-lab-k8s -n kube-system rollout restart deployment/coredns`.
- **Step 1 stops because a metrics API already exists:** another metrics-server is installed (`kubectl --context kind-lab-k8s get apiservice v1beta1.metrics.k8s.io -o yaml` shows which Service). Remove it, or skip Step 3 by hand.
- **`kubectl top` says `metrics not available yet` or the APIService isn't `Available`:** wait a minute after the install. If it stays, `kubectl --context kind-lab-k8s -n lab-autoscaling-system logs deployment/lab-metrics-server` usually shows `x509` errors (the `--kubelet-insecure-tls` flag is missing) or timeouts reaching the kubelets.
- **Step 7 ends at 8 replicas or at 2:** the load depends on the host's speed. At 8 (the maximum) the app is still over target; at 2 or 3 the host is slow or busy. Both are fine to explain; change `WORK_MS` in `app.yaml` or the number of load pods to adjust.
- **Step 8 doesn't reach 1 in time:** the window is 60 s, plus 15 s per halving and the time for metrics to fall. Watch longer with `kubectl ... get hpa lab-cpu --watch`.
- **Step 11 shows no recommendation:** the recommender needs a few samples; wait a minute more and run `kubectl --context kind-lab-k8s -n lab-autoscaling describe vpa lab-cpu`. Its logs: `kubectl --context kind-lab-k8s -n lab-autoscaling-system logs deployment/lab-vpa-vertical-pod-autoscaler-recommender`.
