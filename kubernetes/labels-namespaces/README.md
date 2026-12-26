# Labels and namespaces

Tag objects with labels and annotations, select them by label, and split the cluster into namespaces. You'll label a handful of pods, pick them out with every kind of selector, change labels on running pods, put same-named pods in two namespaces, and give a kubectl context its own default namespace. It is lab 3 of the Kubernetes labs and uses the cluster from [`cluster-setup`](../cluster-setup/).

New to this topic? Read the [lesson](LESSON.md) first: how selectors match, labels versus annotations, and what namespaces divide and what they don't.

## What you learn

- What labels are, and why Kubernetes objects find each other by label rather than by name
- Equality selectors (`=`, `!=`, comma for AND) and set-based selectors (`in`, `notin`, exists, does not exist)
- How to add, change and remove labels on a running object, and what `--overwrite` protects against
- What annotations are for, and how they differ from labels
- What a namespace scopes, which objects are cluster-wide, and how `-n` and `-A` work
- How a kubectl context's default namespace saves typing `-n`
- How a selector turns one command into a bulk operation

## Key concepts

- **Label:** a key/value pair in `metadata.labels`, such as `app: web` or `tier: frontend`. Kubernetes gives labels no meaning of its own; you choose them to describe what an object is. Keys can have a prefix (`app.kubernetes.io/name`); values are short (63 characters at most) and simple.
- **Label selector:** a query over labels, written with `-l`. Equality: `app=web`, `app!=web`, and a comma for AND (`tier=backend,app=api`). Set-based: `version in (v1,v2)`, `app notin (web,db)`, `version` (the key exists) and `!version` (it doesn't). There is no OR between different keys.
- **Why labels, not names:** a Service, a ReplicaSet or a Deployment never lists its pods by name. It holds a selector and acts on whatever pods match it at that moment, so pods can come and go and the selector still finds the right ones. Labels are the loose coupling that holds Kubernetes together (labs 4, 5 and 6).
- **Recommended labels:** Kubernetes suggests a common set with the `app.kubernetes.io/` prefix (`name`, `instance`, `version`, `component`, `part-of`, `managed-by`), which tools such as Helm set for you. This lab uses short keys to keep the commands readable.
- **Annotation:** a key/value pair in `metadata.annotations` for information to read rather than select on: descriptions, owners, links, build IDs, or settings for tools and controllers (the ingress lab uses them). Values can be long, and `-l` ignores them.
- **Namespace:** a named scope inside a cluster. Names of pods, services, ConfigMaps and most other objects only need to be unique within one namespace. A new cluster has `default`, `kube-system` (the control plane and add-ons), `kube-public` and `kube-node-lease`. Namespaces are also where quotas and access rules attach (lab 20). They don't isolate network traffic by themselves (lab 19).
- **Cluster-scoped objects:** objects that belong to no namespace, such as nodes, namespaces themselves, PersistentVolumes and ClusterRoles. `kubectl api-resources --namespaced=false` lists them.
- **`-n`, `-A` and the default namespace:** `-n <ns>` picks a namespace, `-A` (`--all-namespaces`) searches all of them, and without either kubectl uses the namespace set in the current context, or `default` if none is set.
- **Context:** an entry in `~/.kube/config` that pairs a cluster, a user and an optional default namespace. `kubectl config set-context --current --namespace=<ns>` sets the namespace of the context you're using; this lab adds a separate context instead, so your current one is left alone.

## Prerequisites

- The cluster from [`cluster-setup`](../cluster-setup/) (`lab-k8s`), running
- `kind` and `kubectl`
- Internet access from Docker on the first run, to pull `registry.k8s.io/pause:3.10` (a tiny image that does nothing)

## Safety

Everything is created in the namespaces `lab-labels-dev` and `lab-labels-prod`, which both carry the label `lab=labels-namespaces`. `./run.sh cleanup` deletes the namespaces with that label and removes the context `lab-labels` from your kubeconfig. Step 8 adds that context but doesn't change your current context. Every other command passes `--context kind-lab-k8s`, so nothing acts on another cluster. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`namespaces.yaml`](namespaces.yaml) | The namespaces `lab-labels-dev` and `lab-labels-prod`, labeled `env` and `lab` |
| [`pods-dev.yaml`](pods-dev.yaml) | Four pods in dev: `lab-web` (v1), `lab-web-canary` (v2), `lab-api` (v1) and `lab-db` (no version), labeled `app`, `tier` and `version` |
| [`pods-prod.yaml`](pods-prod.yaml) | `lab-web` in prod, the same name as the dev pod |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # delete both namespaces and the lab-labels context
```

## Steps

`./run.sh` runs steps 1-9. Step 10 runs only with `./run.sh cleanup`. `kubectl apply` resets the labels the manifests set on each run, so the script is safe to re-run.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and the cluster | Verifies kind and kubectl, and that the cluster `lab-k8s` exists; lists its nodes; checks that kube-proxy and CoreDNS are ready |
| 2 | Create two namespaces | Applies `namespaces.yaml`, lists all namespaces, then only the lab's by label |
| 3 | Create labeled pods | Applies both pod manifests; shows the labels with `--show-labels` and as columns with `-L` |
| 4 | Select pods by label | Equality, AND, `in`, `notin`, exists and does-not-exist selectors, and `-o name` |
| 5 | Change labels on a running pod | `label` is refused without `--overwrite`; promoting the canary to v1 drops it from `version=v2`; a label is added and removed with `key-` |
| 6 | Add annotations | Annotates the canary; lists its annotation keys (including kubectl's `last-applied-configuration`); `-l` can't select on annotations |
| 7 | See what namespaces scope | Two pods named `lab-web`, one per namespace; nothing in `default`; `-A -l app=web`; namespaces selected by label; cluster-scoped resources |
| 8 | Give a context a default namespace | Adds the context `lab-labels` with `lab-labels-dev` as its namespace and uses it without `-n` |
| 9 | Delete pods by label | `delete pods -l tier=backend` removes `lab-api` and `lab-db` in one command |
| 10 | Clean up | Deletes the namespaces labeled `lab=labels-namespaces` and the context `lab-labels` |

## Running the commands by hand

```bash
alias k='kubectl --context kind-lab-k8s'          # shorter commands for this lab
k apply -f namespaces.yaml -f pods-dev.yaml -f pods-prod.yaml
k get ns -l lab=labels-namespaces --show-labels
k -n lab-labels-dev get pods --show-labels
k -n lab-labels-dev get pods -L app,tier,version
k -n lab-labels-dev get pods -l app=web
k -n lab-labels-dev get pods -l 'version in (v1,v2)'
k -n lab-labels-dev get pods -l '!version'
k -n lab-labels-dev label pod lab-web-canary version=v1 --overwrite
k -n lab-labels-dev label pod lab-db version-       # remove a label
k -n lab-labels-dev annotate pod lab-web owner=team-web
k -n lab-labels-dev describe pod lab-web            # Labels and Annotations near the top
k get pods -A -l app=web
k api-resources --namespaced=false
kubectl config set-context lab-labels --cluster=kind-lab-k8s --user=kind-lab-k8s --namespace=lab-labels-dev
kubectl --context lab-labels get pods               # no -n needed
k -n lab-labels-dev delete pods -l tier=backend
k delete ns -l lab=labels-namespaces
kubectl config delete-context lab-labels
```

## You've got it when

You can explain why a Service or a ReplicaSet finds its pods by label rather than by name, and write a selector for "every backend pod", "every pod without a version" and "web pods at v1 or v2". You can say when to use a label and when an annotation. You can explain why two pods named `lab-web` can exist at once, name a few objects that belong to no namespace, and say which namespace `kubectl get pods` looks in when you don't pass `-n`.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../cluster-setup/run.sh` first.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** the cluster's networking pods are failing, so Services and DNS names wouldn't work. Run `kubectl --context kind-lab-k8s -n kube-system logs <kube-proxy-pod> --previous`. If it says `too many open files`, another kind cluster is running too (after a reboot Docker restarts every kind node) and the host's inotify limit is too low for both: stop the other cluster's node container, or raise the limit (see the Troubleshooting section of [`cluster-setup`](../cluster-setup/README.md)). Then restart the pods: `kubectl --context kind-lab-k8s -n kube-system delete pod -l k8s-app=kube-proxy` and `kubectl --context kind-lab-k8s -n kube-system rollout restart deployment/coredns`.
- **`error: 'version' already has a value (v2), and --overwrite is false`:** expected in Step 5. Changing an existing label needs `--overwrite`.
- **A set-based selector fails with a shell error such as `syntax error near unexpected token '('`:** quote it, as in `-l 'version in (v1,v2)'`. `!version` needs single quotes too, or the shell treats `!` as history expansion.
- **`No resources found in default namespace.`:** expected in Step 7. Without `-n`, kubectl looks in the context's namespace, and the lab's pods aren't in `default`.
- **Labels changed by hand are back after re-running:** `kubectl apply` resets every label the manifest sets to the manifest's value. The file is the desired state. Labels that only you added by hand stay.
- **A namespace stays `Terminating`:** deleting a namespace deletes everything in it first, which takes a few seconds. If it hangs, `kubectl --context kind-lab-k8s get ns <name> -o yaml` shows what it's waiting for in `status.conditions`.
- **`ImagePullBackOff` on the pause image:** Docker on the host can't reach `registry.k8s.io`. Check `docker pull registry.k8s.io/pause:3.10` on the host.
