# DevOps Journey

A hands-on path through DevOps, from the Linux fundamentals up to cloud infrastructure, Kubernetes, delivery pipelines and observability. Each topic is a self-contained lab with everything needed to run it (scripts, manifests or configuration) and a README that explains the concepts, so every piece is learned by building it and can be repeated at any time.

## Areas

| Area | What it covers | Where it runs |
|------|----------------|---------------|
| [`networking/`](networking/) | Linux networking primitives behind containers and Kubernetes, from `ip` basics to a bridge CNI in bash, VLANs and VXLAN | Your local Linux host |

## Safety

The networking labs change host state in small, reversible ways. Read the lab README before running one, as listed in [`networking/README.md`](networking/README.md).

## Roadmap Ahead

- [ ] **Docker:** packages an application and its dependencies into a container image that runs the same everywhere.
- [ ] **AWS:** a public cloud that rents servers, networks and managed services on demand.
- [ ] **Terraform:** describes infrastructure as code, so cloud resources can be created, changed and destroyed repeatably.
- [ ] **Kubernetes:** runs and scales containers across many machines and restarts them when they fail.
- [ ] **Helm:** packages Kubernetes manifests into versioned, configurable charts that are easy to install and upgrade.
- [ ] **CI/CD:** automatically builds, tests and deploys every code change.
- [ ] **GitOps:** keeps a Git repository as the source of truth for what runs in the cluster, and syncs the cluster to match it.
- [ ] **Observability:** collects metrics, logs and traces to show what the system is doing and why it fails.
