# ConfigMaps and Secrets

Pass configuration to pods without baking it into the image, and find out when a running pod sees a change. You'll create a ConfigMap and a Secret, use them as environment variables and as files, change the ConfigMap while the pod runs and see which form follows, freeze a ConfigMap, let a pod read its own details through the Downward API, merge several sources with a projected volume, and see what a missing ConfigMap does to a pod. It is lab 7 of the Kubernetes labs and uses the cluster from [`cluster-setup`](../cluster-setup/).

## What you learn

- What ConfigMaps and Secrets are, and why configuration lives apart from the image
- The ways a pod can read them: one key, all keys, files in a volume, a single file with `subPath`
- Why a Secret is only base64-encoded, and what actually protects it
- Which form follows a change while the pod runs, and which needs a restart
- What immutable ConfigMaps are for
- How a pod reads its own name, IP, node, labels and limits through the Downward API
- How a projected volume merges ConfigMaps, Secrets, pod fields and a service account token
- What `CreateContainerConfigError` means

## Key concepts

- **ConfigMap:** an object holding non-secret configuration as key/value pairs. The same image then runs with different settings per environment. A value can be a short setting or a whole file. The limit is 1 MiB per ConfigMap.
- **Secret:** the same shape as a ConfigMap, for passwords, tokens, keys and certificates. `type` says what it holds (`Opaque` for anything, `kubernetes.io/tls`, `kubernetes.io/dockerconfigjson` and others). `stringData` takes plain text and is stored base64-encoded under `data`.
- **base64 is not encryption:** anyone allowed to read a Secret can decode it. Secrets are protected by RBAC (lab 18), by keeping them out of git (tools like Sealed Secrets or External Secrets help there), and optionally by encryption at rest in etcd. kubelet holds mounted Secrets in memory (tmpfs), not on the node's disk.
- **Environment variables:** `env[].valueFrom` takes one key (`configMapKeyRef`, `secretKeyRef`); `envFrom` takes every key, which must then be a valid variable name. They are set when the container starts and never change after that.
- **Volume files:** a ConfigMap or Secret volume turns each key into a file. The files are symlinks into a hidden timestamped directory (`..data`), which kubelet swaps atomically when the object changes, so the files follow within about a minute (kubelet's sync period plus its cache). `defaultMode` sets file permissions.
- **subPath:** mounts a single file from a volume at a chosen path, without hiding the rest of the directory. The file is fixed at container start and doesn't follow changes.
- **Picking up changes:** an app either re-reads its files (or watches them) or gets restarted. For a Deployment, a restart is a rollout (`kubectl rollout restart`, lab 5). Helm and similar tools put a hash of the config into a pod template annotation, so changing the config changes the template and starts a rollout.
- **Immutable ConfigMaps and Secrets:** with `immutable: true` the data can't change; you create a new object with a new name instead. kubelet stops watching them, which reduces load on large clusters.
- **Downward API:** gives a container facts about its own pod without calling the API server. `fieldRef` gives the name, namespace, IP, node, labels and annotations, and `resourceFieldRef` gives requests and limits. As environment variables they're fixed at start; as files in a `downwardAPI` volume, labels and annotations follow changes.
- **Projected volume:** one directory filled from several sources: ConfigMaps, Secrets, Downward API fields and a service account token.
- **Service account token:** a short-lived JWT for a given audience, written into the pod and rotated by kubelet before it expires. It proves the pod's identity, to the API server or to an outside system (IAM roles for service accounts on EKS work this way). Lab 18 covers service accounts.
- **CreateContainerConfigError:** the pod is scheduled, but kubelet can't build the container's configuration, usually because a ConfigMap, Secret or key it references doesn't exist. kubelet retries, so creating the object is enough. `optional: true` on the reference lets the pod start without it.

## Prerequisites

- The cluster from [`cluster-setup`](../cluster-setup/) (`lab-k8s`), running
- `kind`, `kubectl` and `base64` on the host
- Internet access from Docker on the first run, to pull `busybox:1.37` (already cached if you ran lab 2)

## Safety

Everything is created in the namespace `lab-config`, and `./run.sh cleanup` deletes that namespace. Every command passes `--context kind-lab-k8s`, so nothing acts on another cluster, whatever your current kubectl context is. The Secret holds made-up values; never put real secrets in a manifest in git. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`namespace.yaml`](namespace.yaml) | The namespace `lab-config` |
| [`configmap.yaml`](configmap.yaml) | `lab-settings`: `APP_COLOR`, `APP_MODE` and a file `app.properties` |
| [`secret.yaml`](secret.yaml) | `lab-db`: a made-up `DB_USER` and `DB_PASSWORD`, written with `stringData` |
| [`configmap-frozen.yaml`](configmap-frozen.yaml) | `lab-frozen`: an immutable ConfigMap |
| [`pod-config.yaml`](pod-config.yaml) | `lab-app`: reads the ConfigMap and Secret as one variable, all variables, volume files, a `subPath` file and owner-only Secret files |
| [`pod-downward.yaml`](pod-downward.yaml) | `lab-downward`: Downward API variables and files, and a projected volume with a ConfigMap key, a Secret key, a pod field and a service account token |
| [`pod-missing.yaml`](pod-missing.yaml) | `lab-missing`: needs the ConfigMap `lab-later`, which doesn't exist at first |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # delete the namespace lab-config
```

## Steps

`./run.sh` runs steps 1-11. Step 12 runs only with `./run.sh cleanup`. Steps 6 and 9 wait up to two minutes for kubelet to update the files. The pods are recreated and the ConfigMap is reset from its manifest on each run, so the script is safe to re-run.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and the cluster | Verifies kind and kubectl, and that the cluster `lab-k8s` exists; lists its nodes; checks that kube-proxy and CoreDNS are ready |
| 2 | Create the namespace | `kubectl apply -f namespace.yaml` |
| 3 | Create a ConfigMap | Applies `configmap.yaml`, describes it, and prints an equivalent made with `kubectl create configmap --dry-run=client -o yaml` |
| 4 | Create a Secret | Applies `secret.yaml`, shows the base64 `data` and decodes the password |
| 5 | Use them in a pod | `lab-app`'s environment variables, the files in `/etc/app`, and the `0400` files in `/etc/secret` |
| 6 | Change the ConfigMap while the pod runs | `APP_COLOR` set to `green`: the volume file follows, the `subPath` file and the environment variable stay `blue` |
| 7 | Restart the pod to pick up the new values | After recreating the pod, all three show `green` |
| 8 | Freeze a ConfigMap | Changing the immutable `lab-frozen` is refused |
| 9 | Read pod information with the Downward API | Name, namespace, IP, node and memory limit as variables; labels and annotations as files, which follow a label change |
| 10 | Merge sources with a projected volume | One directory with `app.properties`, `db-user`, `pod-name` and a service account token |
| 11 | See a missing ConfigMap block a pod | `CreateContainerConfigError` until `lab-later` is created, then `Running` |
| 12 | Clean up | Deletes the namespace `lab-config` and everything in it |

## Running the commands by hand

```bash
alias k='kubectl --context kind-lab-k8s -n lab-config'   # shorter commands for this lab
kubectl --context kind-lab-k8s apply -f namespace.yaml
k apply -f configmap.yaml -f secret.yaml -f pod-config.yaml
k get secret lab-db -o jsonpath='{.data.DB_PASSWORD}' | base64 -d; echo
k exec lab-app -- env | sort
k exec lab-app -- ls -la /etc/app                # the ..data symlinks
k patch configmap lab-settings --type=merge -p '{"data":{"APP_COLOR":"green"}}'
k exec lab-app -- cat /etc/app/APP_COLOR         # repeat until it shows green (about a minute)
k exec lab-app -- printenv APP_COLOR             # still blue
k delete pod lab-app && k apply -f pod-config.yaml
k apply -f configmap-frozen.yaml
k patch configmap lab-frozen --type=merge -p '{"data":{"RELEASE":"2027.01"}}'   # refused
k apply -f pod-downward.yaml
k exec lab-downward -- env
k exec lab-downward -- cat /etc/podinfo/labels
k label pod lab-downward tier=frontend --overwrite
k exec lab-downward -- ls -lL /etc/projected
k apply -f pod-missing.yaml
k get pod lab-missing                            # CreateContainerConfigError
k create configmap lab-later --from-literal=KEY=value
kubectl --context kind-lab-k8s delete namespace lab-config
```

## You've got it when

You know when a pod sees new config and when it needs a restart: volume files follow within about a minute, while environment variables and `subPath` files only change when the container is recreated. You can say why a Secret's base64 value isn't protection and what is. You can choose between one key, `envFrom` and a volume, use the Downward API to pass a pod its own name and IP, and fix a pod stuck in `CreateContainerConfigError`.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../cluster-setup/run.sh` first.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** the cluster's networking pods are failing, so Services and DNS names wouldn't work. Run `kubectl --context kind-lab-k8s -n kube-system logs <kube-proxy-pod> --previous`. If it says `too many open files`, another kind cluster is running too (after a reboot Docker restarts every kind node) and the host's inotify limit is too low for both: stop the other cluster's node container, or raise the limit (see the Troubleshooting section of [`cluster-setup`](../cluster-setup/README.md)). Then restart the pods: `kubectl --context kind-lab-k8s -n kube-system delete pod -l k8s-app=kube-proxy` and `kubectl --context kind-lab-k8s -n kube-system rollout restart deployment/coredns`.
- **Step 6 or 9 says the file wasn't updated after two minutes:** kubelet's sync can take longer on a busy node. Check again by hand with the command it prints. If it never changes, check that the pod mounts the ConfigMap as a volume and not with `subPath`.
- **`CreateContainerConfigError` on another pod:** a referenced ConfigMap, Secret or key is missing. `kubectl --context kind-lab-k8s -n lab-config describe pod <name>` names it in the events.
- **`envFrom` skips some keys:** keys that aren't valid environment variable names (like `app.properties`) are skipped and reported in an event. Mount them as files instead.
- **`field is immutable` when applying `configmap-frozen.yaml` with a new value:** expected. Delete it and create it again, or give the new version a new name.
- **`base64: invalid input`:** on macOS use `base64 -D`, or decode with `kubectl get secret lab-db -o go-template='{{.data.DB_PASSWORD | base64decode}}'`.
