# CRDs and operators

Extend the Kubernetes API with your own resource type and the controller that makes it do something. You'll create a CustomResourceDefinition for `Website`, see that a custom object alone is only validated data, then install a small operator (about 300 lines of standard-library Python, most of them comments, run from a ConfigMap in a stock image) that turns each Website into a ConfigMap, a Deployment and a Service; or, with `./run.sh --go`, the same operator in Go with controller-runtime, the library real operators are built on. You'll watch it reconcile, follow changes, undo drift, clean up through a finalizer, catch up after being stopped, and check what it's allowed to do. It is lab 23 and the last of the Kubernetes labs, and uses the cluster from [`cluster-setup`](../cluster-setup/).

## What you learn

- What a CustomResourceDefinition adds to the API server, and what it doesn't (any behaviour)
- Schemas, defaults and CEL validation rules, enforced before anything is stored
- The status and scale subresources, and printer columns
- The controller pattern every operator follows: watch, work queue, reconcile
- Why reconcile is level-triggered, and what that buys when events are missed
- Owner references and garbage collection versus finalizers
- How much access an operator needs, and how to check what it has
- What controller-runtime does for you, by comparing the same operator written by hand and with it

## Key concepts

- **CustomResourceDefinition (CRD):** registers a new resource type (group, version, kind, plural, scope) with the API server, which then serves it under `/apis/<group>/<version>/`, stores its objects in etcd, and supports `get`, `watch`, RBAC, `kubectl explain` and labels like any built-in type. The CRD is only a schema: on its own nothing acts on the objects. Gateway API, Traefik's `Middleware` and the VPA in earlier labs are all CRDs.
- **Schema, defaults, validation:** every version has an OpenAPI v3 schema; the API server fills in `default` values, refuses objects that break `required`, `minimum`/`maximum`, `enum` or `maxLength`, and drops (prunes) fields the schema doesn't know (kubectl refuses them first with strict field validation). `x-kubernetes-validations` adds CEL rules for anything else, including transition rules that compare with `oldSelf`, such as an immutable field. A ValidatingAdmissionPolicy (lab 18) uses the same CEL for rules across types.
- **Versions:** a CRD can serve several versions (`v1alpha1`, `v1beta1`, `v1`) with one marked `storage`. Moving between versions with a different shape needs a conversion webhook; `status.storedVersions` lists what is still in etcd.
- **Subresources:** with `status`, the spec and status are written through different endpoints (and RBAC permissions): users own the spec, the controller owns the status, and only spec changes bump `metadata.generation`. The controller writes `status.observedGeneration` to say which spec it has acted on. With `scale`, `kubectl scale` and the HPA work on the custom resource.
- **Controller, operator:** a controller watches objects and makes the world match what they ask for; an operator is a controller for a custom resource that encodes how to run something (a database, a certificate, a website). The loop is always the same: list and watch (informers), put the changed object's key on a work queue, and `reconcile(key)`: read the current state, compare with the desired state, act, write the status.
- **Level-triggered reconcile:** reconcile looks at the state now, not at what event arrived, so a missed event, a restart or a duplicate does no harm; a periodic resync catches anything else. It must be idempotent: running it twice changes nothing the second time. Server-side apply helps: one call creates or updates an object and takes back fields someone else changed (drift).
- **Owner references and garbage collection:** each object the operator creates names the Website as its controller owner; when the Website is deleted, the garbage collector deletes them (and their own dependents) in the background. No operator code is needed for that.
- **Finalizers:** for cleanup outside the cluster (a DNS record, a cloud bucket), the operator adds a finalizer to the custom object; a delete then only sets `deletionTimestamp`, the operator does the cleanup and removes its finalizer, and the object goes. If the operator is gone, the object waits forever (lab 22's case 5).
- **controller-runtime:** the Go library behind kubebuilder, the Operator SDK and most operators, used by the version in `go/`. It provides what the Python version writes by hand: informers with a shared cache (reads don't call the API server), a rate-limited work queue with back-off, `For()` and `Owns()` to map changes of owned objects back to their owner, leader election through a Lease, health and metrics endpoints. You write the Go types (`api.go`; controller-gen normally generates their DeepCopy functions and the CRD from markers) and `Reconcile()` (`controller.go`). Server-side apply goes through typed apply configurations, and status conditions through `meta.SetStatusCondition`.
- **Building and installing operators:** real ones are scaffolded with kubebuilder or the Operator SDK, built into an image, and run as a Deployment, often with webhooks for defaulting, validation and version conversion. They ship as Helm charts or through the Operator Lifecycle Manager, usually with their CRDs and a ClusterRole; review both before installing.

## Prerequisites

- The cluster from [`cluster-setup`](../cluster-setup/) (`lab-k8s`), running
- `kind` and `kubectl` on the host; `docker` too for `--go`
- Internet access, to pull `python:3.14-alpine`, `nginx:1.27-alpine` and `busybox:1.37`; for `--go` also `golang:1.27-alpine`, `gcr.io/distroless/static-debian13:nonroot` and the Go modules (controller-runtime v0.25.3, k8s.io libraries v0.37.4)

## Safety

Everything lives in the namespace `lab-operators`, except the CRD `websites.lab.example.com` (label `lab=crds-operators`), which is cluster-wide. The operator has a Role in that namespace only: it can't see or change anything elsewhere. With `--go`, Step 6 builds the image `lab-website-operator:go` on the host and copies it into the three kind nodes. Step 1 stops if the CRD is left from an earlier run. `./run.sh cleanup` removes the finalizers of any Websites left (in case the operator is already gone), deletes the Websites, the namespace and the CRD, and removes the Go image from the host and the nodes if it's there. Every kubectl command passes the `kind-lab-k8s` context. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`crd.yaml`](crd.yaml) | The CRD: kind `Website`, group `lab.example.com`, version `v1alpha1`, short name `ws`; schema with defaults, CEL rules, status and scale subresources, printer columns |
| [`namespace.yaml`](namespace.yaml) | The namespace `lab-operators` and the busybox pod `lab-client` |
| [`website-blog.yaml`](website-blog.yaml) | Website `lab-blog`, every field set |
| [`website-shop.yaml`](website-shop.yaml) | Website `lab-shop`, only the title (the rest are defaults) |
| [`invalid/`](invalid/) | Five Websites the API server refuses, one rule each |
| [`website_operator.py`](website_operator.py) | The operator: watches, a work queue, `reconcile()`; standard-library Python |
| [`rbac.yaml`](rbac.yaml) | ServiceAccount, Role and RoleBinding `lab-website-operator` (used by both versions) |
| [`operator.yaml`](operator.yaml) | Deployment `lab-website-operator` (`python:3.14-alpine`, non-root, read-only, the code from a ConfigMap) |
| [`go/`](go/) | The Go version: `main.go` (the manager: cache, leader election, health), `controller.go` (`Reconcile()`), `api.go` (the Website types), `controller_test.go` (a test against controller-runtime's fake client), `go.mod`/`go.sum`, and a `Dockerfile` that tests and builds it into a distroless image |
| [`operator-go.yaml`](operator-go.yaml) | Deployment `lab-website-operator` running the image `lab-website-operator:go` (`imagePullPolicy: Never`), with health probes; a drop-in for `operator.yaml` |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh --go     # the same, with the Go operator (combine with -y)
./run.sh cleanup  # remove everything the lab added
```

## Steps

`./run.sh` runs steps 1-12. Step 13 runs only with `./run.sh cleanup`. Run cleanup before running the lab again.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and the cluster | Verifies kind and kubectl, that the cluster exists, kube-proxy and CoreDNS, and that the CRD isn't left over |
| 2 | Look at the API's resource types | `api-resources`, `api-versions`, the CRDs already there |
| 3 | Create a CustomResourceDefinition | `Established`; the new group in `api-resources`; `kubectl explain website.spec` |
| 4 | Create a Website, with no controller yet | Stored with its defaults and shown with the printer columns, but no pods, no status |
| 5 | Watch the API server refuse bad Websites | Five refusals (required, maximum, enum, CEL, unknown field), then the immutable title |
| 6 | Install the operator | RBAC; Python: the code as a ConfigMap and the Deployment; Go: `docker build`, `kind load docker-image`, the Deployment |
| 7 | Watch it reconcile | Finalizer, ConfigMap, Deployment and Service with owner references, the status, the page |
| 8 | Change the desired state | New message and color roll the pods; `kubectl scale website`; Events and `observedGeneration` |
| 9 | Watch the operator undo drift | A deleted Deployment comes back; a hand-scaled one goes back to 3 |
| 10 | Delete the Website | The finalizer, then the garbage collector removes the owned objects |
| 11 | Stop the operator | Changes pile up (`observedGeneration` behind), a delete hangs on the finalizer; started again, it catches up |
| 12 | Check what the operator may do | `auth can-i --list` as its ServiceAccount; nothing outside its namespace, no Secrets |
| 13 | Clean up | Finalizers removed, Websites, namespace and CRD deleted |

## Running the commands by hand

```bash
kubectl --context kind-lab-k8s apply -f crd.yaml
kubectl --context kind-lab-k8s wait --for=condition=Established crd/websites.lab.example.com
kubectl --context kind-lab-k8s explain website.spec
kubectl --context kind-lab-k8s apply -f namespace.yaml -f website-blog.yaml
kubectl --context kind-lab-k8s create --dry-run=server -f invalid/too-many.yaml
kubectl --context kind-lab-k8s -n lab-operators create configmap lab-website-operator-code --from-file=website_operator.py
kubectl --context kind-lab-k8s apply -f rbac.yaml -f operator.yaml
# or the Go version, instead of the two lines above:
#   docker build -t lab-website-operator:go go/ && kind load docker-image lab-website-operator:go --name lab-k8s
#   kubectl --context kind-lab-k8s apply -f rbac.yaml -f operator-go.yaml
kubectl --context kind-lab-k8s -n lab-operators logs -f deployment/lab-website-operator
kubectl --context kind-lab-k8s -n lab-operators get websites -o wide
kubectl --context kind-lab-k8s -n lab-operators scale website lab-blog --replicas=3
kubectl --context kind-lab-k8s -n lab-operators exec lab-client -- wget -qO- http://lab-blog
kubectl --context kind-lab-k8s -n lab-operators delete website lab-blog
./run.sh cleanup
```

## You've got it when

You can explain what a CRD gives you on its own (a validated, stored, RBAC-protected API type) and what needs a controller (everything that happens). You can read an operator's reconcile loop and say why it's safe to run again, why it survives missed events, how the objects it made get deleted, what its finalizer is for, and what happens to its objects if it's uninstalled. Before installing an operator, you check its CRDs and its RBAC.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../cluster-setup/run.sh` first.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** the cluster's networking pods are failing. Run `kubectl --context kind-lab-k8s -n kube-system logs <kube-proxy-pod> --previous`. If it says `too many open files`, another kind cluster is running too (after a reboot Docker restarts every kind node) and the host's inotify limit is too low for both: stop the other cluster's node container, or raise the limit (see the Troubleshooting section of [`cluster-setup`](../cluster-setup/README.md)). Then restart the pods: `kubectl --context kind-lab-k8s -n kube-system delete pod -l k8s-app=kube-proxy` and `kubectl --context kind-lab-k8s -n kube-system rollout restart deployment/coredns`. If lab 22 is in use, a case it left broken does the same: run its cleanup.
- **Step 1 stops because the CRD exists:** an earlier run didn't finish; run `./run.sh cleanup`.
- **`couldn't find resource for "lab.example.com/v1alpha1, Resource=websites"` from `kubectl explain`:** the CRD is `Established`, but its schema reaches the API's OpenAPI document a few seconds later. Step 3 waits up to 30 s for it; by hand, run `explain` again after a few seconds.
- **Nothing happens in Step 7:** read the operator's log (`kubectl --context kind-lab-k8s -n lab-operators logs deployment/lab-website-operator`). `HTTP 403` names the permission missing from `rbac.yaml`; `HTTP 422` is an object the API server refused (the message says which field).
- **A Website, the namespace or the CRD hangs on delete:** a Website still has the finalizer `lab.example.com/goodbye` and the operator isn't running. Start it again (`kubectl --context kind-lab-k8s -n lab-operators scale deployment/lab-website-operator --replicas=1`), or run `./run.sh cleanup`, which removes the finalizers.
- **The Go operator's pod shows `ErrImageNeverPull`:** the image isn't in the node it was scheduled on; run `kind load docker-image lab-website-operator:go --name lab-k8s` again (after a new build, too), then delete the pod.
- **`docker build` of `go/` fails at `go mod download`:** it needs internet access to `proxy.golang.org`. A failure at `go test` is the reconcile test in `controller_test.go` failing; its output says which check.
- **The page doesn't change after Step 8:** the operator rolls the pods when the page's checksum changes; check `kubectl --context kind-lab-k8s -n lab-operators get configmap lab-blog-page -o yaml` and the operator's log.
