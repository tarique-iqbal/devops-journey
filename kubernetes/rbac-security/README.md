# RBAC and security

Control who may do what in the cluster, and what pods may do on their node. You'll follow a request through authentication, authorization and admission, give a ServiceAccount exactly the access it needs with Roles, ClusterRoles and bindings, add a user with a client certificate, audit permissions, harden a pod with `securityContext`, let Pod Security Admission refuse unsafe pods, and write an admission rule of your own with a ValidatingAdmissionPolicy. It is lab 18 of the Kubernetes labs and uses the cluster from [`cluster-setup`](../cluster-setup/).

## What you learn

- The three checks every API request passes: authentication, authorization, admission
- ServiceAccounts and their tokens, and how a pod calls the API server
- Roles, ClusterRoles, RoleBindings and ClusterRoleBindings, and which to use when
- That Kubernetes has no user objects, and how a certificate becomes a user and groups
- How to check and audit access with `kubectl auth can-i` and `auth whoami`
- The `securityContext` fields that matter, and what they change inside the container
- Pod Security Admission and the `privileged`, `baseline` and `restricted` standards
- ValidatingAdmissionPolicy with CEL, and how it compares with webhooks

## Key concepts

- **Request path:** authentication (who are you: client certificate, bearer token, OIDC, or on EKS an IAM identity mapped by access entries), then authorization (may you: the `Node` authorizer for kubelets, then RBAC), then admission (is this object acceptable: mutating plugins and webhooks first, then validating ones, including Pod Security and ValidatingAdmissionPolicies), then storage in etcd. A `401` means authentication failed, a `403` authorization or admission.
- **Users and groups:** not objects. The API server trusts what an authenticator says: a client certificate's CN is the user and its O fields the groups; ServiceAccounts authenticate as `system:serviceaccount:<namespace>:<name>`, in the groups `system:serviceaccounts` and `system:serviceaccounts:<namespace>`. Certificates can't be revoked before they expire, so real clusters use OIDC or the cloud's IAM for people, and short-lived certificates at most.
- **ServiceAccounts:** identities for pods. Every namespace has a `default` one; every pod gets a projected token (a JWT valid for about an hour, refreshed by the kubelet, invalid once the pod is deleted) at `/var/run/secrets/kubernetes.io/serviceaccount/`, plus the cluster CA and the namespace. Set `automountServiceAccountToken: false` on pods that never call the API.
- **RBAC objects:** a Role (namespaced) or ClusterRole (cluster-wide) lists rules (`apiGroups`, `resources`, optional `resourceNames`, `verbs`). A RoleBinding grants a Role or ClusterRole to subjects (users, groups, ServiceAccounts) *in one namespace*; a ClusterRoleBinding grants a ClusterRole everywhere, and is the only way to grant cluster-scoped resources such as nodes. Rules only allow; the effective permissions are the union of all bindings. Built-in ClusterRoles: `view`, `edit`, `admin`, `cluster-admin`.
- **No escalation:** you can only create a Role, or bind one, with permissions you already hold, unless you have the `escalate` or `bind` verbs. Dangerous permissions to grant: `secrets` read (credentials), `pods/exec`, `create pods` in a namespace with powerful ServiceAccounts (a pod can mount any of them), `impersonate`, and anything on `*`.
- **Checking access:** `kubectl auth whoami`, `kubectl auth can-i <verb> <resource> [--as=... --as-group=...]`, `kubectl auth can-i --list`. Impersonation (`--as`) is itself a permission the admin has.
- **securityContext:** pod- and container-level settings for the process: `runAsUser`/`runAsNonRoot`, `allowPrivilegeEscalation: false` (sets `no_new_privs`), `capabilities` (`drop: ["ALL"]`, add back only what's needed, e.g. `NET_BIND_SERVICE`), `readOnlyRootFilesystem`, `seccompProfile: RuntimeDefault`, and `privileged: true`, which gives the container nearly the host's power. `fsGroup` sets the group of mounted volumes.
- **Pod Security Admission:** built in since 1.25, replacing PodSecurityPolicy. Namespace labels `pod-security.kubernetes.io/<mode>: <level>` set a standard per mode: `enforce` rejects, `warn` returns warnings to the client, `audit` writes to the audit log. Levels: `privileged` (anything), `baseline` (no host namespaces, privileged mode, host paths and the like), `restricted` (also non-root, no privilege escalation, capabilities dropped, seccomp set). It checks pods, and warns for the pod templates of Deployments and others, so a bad Deployment is accepted but its pods are refused (visible in the ReplicaSet's events).
- **ValidatingAdmissionPolicy:** GA since 1.30. Rules written in CEL, evaluated inside the API server, with a binding that selects where they apply and whether they `Deny`, `Warn` or `Audit`. For mutating, or for checks that need outside data, there are admission webhooks (and policy engines built on them such as Kyverno and OPA Gatekeeper), which need a server that must be up for every matching request. MutatingAdmissionPolicy is the CEL counterpart for changes, newer and still being rolled out.

## Prerequisites

- The cluster from [`cluster-setup`](../cluster-setup/) (`lab-k8s`), running
- `kind`, `kubectl`, `openssl` and `base64` on the host
- Internet access, to pull `curlimages/curl:8.24.0`, `busybox:1.37` and `registry.k8s.io/pause:3.10`

## Safety

The lab uses two namespaces labeled `lab=rbac-security`: `lab-rbac` and `lab-psa`. It also adds cluster-scoped objects, all with the same label: the ClusterRole `lab-node-reader` and ClusterRoleBinding `lab-reader-nodes`, the ValidatingAdmissionPolicy and binding `lab-deployment-rules` (which only applies in namespaces labeled `lab=rbac-security`), and the CertificateSigningRequest `lab-alice`. The certificate it issues is valid for one hour and can't be revoked; the key and the kubeconfig for `lab-alice` live in a temporary directory that Step 7 deletes, and your own kubeconfig is not changed. `./run.sh cleanup` deletes the policy, the namespaces and the other cluster-scoped objects by label. Every kubectl command passes the `kind-lab-k8s` context. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`namespace.yaml`](namespace.yaml) | `lab-rbac`, and `lab-psa` with the Pod Security labels for `restricted` |
| [`serviceaccount.yaml`](serviceaccount.yaml) | ServiceAccount `lab-reader` and pod `lab-api-client` (curl) that uses it |
| [`role.yaml`](role.yaml) | Role `lab-pod-reader` (pods and pods/log: get, list, watch) and RoleBinding `lab-reader-pods` |
| [`clusterrole.yaml`](clusterrole.yaml) | ClusterRole `lab-node-reader` and ClusterRoleBinding `lab-reader-nodes` |
| [`csr.yaml`](csr.yaml) | CertificateSigningRequest `lab-alice`; `run.sh` fills in the request |
| [`rolebinding-devs.yaml`](rolebinding-devs.yaml) | RoleBinding `lab-devs-view`: group `lab-devs` gets ClusterRole `view` in `lab-rbac` |
| [`pod-default.yaml`](pod-default.yaml) | `lab-default`: busybox with no `securityContext` |
| [`pod-hardened.yaml`](pod-hardened.yaml) | `lab-hardened`: the same, meeting the `restricted` standard with a read-only root file system |
| [`admission-policy.yaml`](admission-policy.yaml) | ValidatingAdmissionPolicy and binding `lab-deployment-rules`: owner label, at most 5 replicas |
| [`deployments-test.yaml`](deployments-test.yaml) | `lab-no-owner`, `lab-too-big` and `lab-ok`, to test the policy |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # remove everything the lab added
```

## Steps

`./run.sh` runs steps 1-11. Step 12 runs only with `./run.sh cleanup`. Steps 1-11 can be re-run; Step 7 replaces the CSR and makes a new key each time.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and the cluster | Verifies kind, kubectl, openssl and base64, that the cluster `lab-k8s` exists; checks that kube-proxy and CoreDNS are ready |
| 2 | Create the namespaces | `lab-rbac` and `lab-psa` with their labels |
| 3 | See who you are and how a request is checked | `auth whoami`, `can-i '*' '*'`, the API server's authorization modes and admission plugins, the `cluster-admin` bindings |
| 4 | Give a pod a ServiceAccount | The token files in the pod; listing pods with it returns `403` |
| 5 | Role and RoleBinding | Listing pods returns `200`; delete, Secrets and other namespaces still denied |
| 6 | ClusterRole and ClusterRoleBinding | Listing nodes allowed |
| 7 | Add a user with a client certificate | Key and CSR with openssl, approve, a kubeconfig for `lab-alice`; `Forbidden`, then `view` through the group: pods yes, Secrets no |
| 8 | Audit who may do what | `can-i --list` for the ServiceAccount, the bindings, no creating RoleBindings, `can-i` for the user by impersonation |
| 9 | Compare a default pod with a hardened one | `id`, `CapEff`, `NoNewPrivs`, `Seccomp`, writing to `/` and to `/tmp` in both |
| 10 | Pod Security Admission | The default pod refused in `lab-psa` with the list of violations, the hardened one admitted; a server-side dry run of `enforce=restricted` on `lab-rbac` |
| 11 | ValidatingAdmissionPolicy | Two of three Deployments denied with the policy's messages |
| 12 | Clean up | The policy, the namespaces, the ClusterRole and binding, the CSR |

## Running the commands by hand

```bash
kubectl --context kind-lab-k8s apply -f namespace.yaml
kubectl --context kind-lab-k8s auth whoami
kubectl --context kind-lab-k8s apply -f serviceaccount.yaml
kubectl --context kind-lab-k8s -n lab-rbac auth can-i list pods --as=system:serviceaccount:lab-rbac:lab-reader
kubectl --context kind-lab-k8s apply -f role.yaml -f clusterrole.yaml
kubectl --context kind-lab-k8s -n lab-rbac exec lab-api-client -- sh -c \
  'curl -s --cacert /var/run/secrets/kubernetes.io/serviceaccount/ca.crt \
     -H "Authorization: Bearer $(cat /var/run/secrets/kubernetes.io/serviceaccount/token)" \
     https://kubernetes.default.svc/api/v1/namespaces/lab-rbac/pods'
openssl genrsa -out lab-alice.key 2048
openssl req -new -key lab-alice.key -subj "/CN=lab-alice/O=lab-devs" -out lab-alice.csr
sed "s|REQUEST_BASE64|$(base64 -w0 < lab-alice.csr)|" csr.yaml | kubectl --context kind-lab-k8s apply -f -
kubectl --context kind-lab-k8s certificate approve lab-alice
kubectl --context kind-lab-k8s get csr lab-alice -o jsonpath='{.status.certificate}' | base64 -d > lab-alice.crt
kubectl --context kind-lab-k8s apply -f rolebinding-devs.yaml
kubectl --context kind-lab-k8s -n lab-rbac auth can-i --list --as=system:serviceaccount:lab-rbac:lab-reader
kubectl --context kind-lab-k8s -n lab-rbac apply -f pod-default.yaml -f pod-hardened.yaml
kubectl --context kind-lab-k8s -n lab-rbac exec lab-hardened -- id
kubectl --context kind-lab-k8s -n lab-psa apply -f pod-default.yaml     # refused
kubectl --context kind-lab-k8s label --dry-run=server --overwrite namespace lab-rbac pod-security.kubernetes.io/enforce=restricted
kubectl --context kind-lab-k8s apply -f admission-policy.yaml
kubectl --context kind-lab-k8s apply -f deployments-test.yaml          # two denied
./run.sh cleanup
rm -f lab-alice.key lab-alice.csr lab-alice.crt
```

## You've got it when

You can give a ServiceAccount or a user exactly the access a task needs, choosing between a Role and a ClusterRole and between the two kinds of binding, and prove it with `auth can-i`. You can say why a `403` happened and which layer (RBAC or admission) produced it, name the `securityContext` fields the `restricted` standard requires and what each prevents, and decide whether a new rule belongs in Pod Security, a ValidatingAdmissionPolicy or a webhook.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../cluster-setup/run.sh` first.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** the cluster's networking pods are failing, so the pod couldn't reach `kubernetes.default.svc`. Run `kubectl --context kind-lab-k8s -n kube-system logs <kube-proxy-pod> --previous`. If it says `too many open files`, another kind cluster is running too (after a reboot Docker restarts every kind node) and the host's inotify limit is too low for both: stop the other cluster's node container, or raise the limit (see the Troubleshooting section of [`cluster-setup`](../cluster-setup/README.md)). Then restart the pods: `kubectl --context kind-lab-k8s -n kube-system delete pod -l k8s-app=kube-proxy` and `kubectl --context kind-lab-k8s -n kube-system rollout restart deployment/coredns`.
- **The curl in Step 4 prints `HTTP 000`:** the pod can't reach the API server's Service; check kube-proxy and CoreDNS as above.
- **Step 7's CSR stays `Pending` or gets no certificate:** the controller manager signs approved CSRs for `kubernetes.io/kube-apiserver-client`; check `kubectl --context kind-lab-k8s get csr lab-alice -o yaml` for a `Failed` condition, e.g. an `expirationSeconds` below 600.
- **`lab-alice` gets `401 Unauthorized`:** the certificate wasn't issued by this cluster's CA (a CSR from an earlier cluster) or it expired after an hour. Re-run Step 7.
- **A RoleBinding doesn't seem to work:** check the subject's exact spelling, `kind` and, for ServiceAccounts, `namespace`; `kubectl auth can-i ... --as=...` tests it directly.
- **Deployments in `lab-rbac` or `lab-psa` are denied after the lab:** the admission policy is still bound; run `./run.sh cleanup`.
