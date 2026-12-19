# DevOps Journey

A hands-on path through DevOps, from the Linux fundamentals up to cloud infrastructure, Kubernetes, delivery pipelines and observability. Each topic is a self-contained lab with everything needed to run it (scripts, manifests or configuration) and a README that explains the concepts, so every piece is learned by building it and can be repeated at any time.

## Areas

| Area | What it covers | Where it runs |
|------|----------------|---------------|
| [`networking/`](networking/) | Linux networking primitives behind containers and Kubernetes, from `ip` basics to a bridge CNI in bash, VLANs and VXLAN | Your local Linux host |
| [`kubernetes/`](kubernetes/) | Kubernetes from a first pod to routing, storage, scheduling, autoscaling, security, troubleshooting and operators, in 23 labs | A local kind cluster (Kubernetes in Docker) |

## Safety

Everything runs locally: no cloud account, no credentials, no cost. Read a lab's README before
running it.

- **Every lab:** `run.sh` prints each command before it runs and pauses before each step (`-y`
  skips the pauses). Everything it creates is named `lab-...` or labeled `lab=<topic>`, and
  `./run.sh cleanup` deletes exactly that; it is safe to run twice.
- **Networking:** labs 2-9 need `sudo`. Most work inside their own network namespaces; labs 6
  and 7 change the host itself (`ip_forward`, `iptables` rules), save the original and restore
  it on cleanup, and must not run together. See
  [what each lab changes](networking/README.md#what-the-labs-change-on-your-host).
- **Kubernetes:** every kubectl and helm command passes the `kind-lab-k8s` context, so no lab
  can touch another cluster in your kubeconfig. Most labs stay in their own namespace; the ones
  that add cluster-wide objects or change the shared nodes (lab 21 drains a worker, three
  troubleshooting cases break the cluster on purpose) are listed in
  [`kubernetes/README.md`](kubernetes/README.md#safety).

## Roadmap Ahead

- [ ] **Linux:** the operating system most servers run: processes, files, users, permissions.
- [ ] **Bash:** the shell for running commands and writing scripts that automate tasks.
- [ ] **Git:** tracks changes to code, so many people can work on it and undo mistakes.
- [ ] **Docker:** packages an app and its dependencies into an image that runs the same everywhere.
- [ ] **AWS:** a public cloud that rents servers, networks and managed services on demand.
- [ ] **Terraform:** describes infrastructure as code, to create, change and destroy it repeatably.
- [ ] **Helm:** packages Kubernetes manifests into versioned, configurable, upgradable charts.
- [ ] **CI/CD:** automatically builds, tests and deploys every code change.
- [ ] **GitOps:** keeps Git as the source of truth for the cluster, and syncs the cluster to it.
- [ ] **Observability:** collects metrics, logs and traces to show what a system does and why.
