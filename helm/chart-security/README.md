# Chart security

Find out what a chart and a release leak, keep secrets out of them, make insecure settings hard to switch on, and prove that the chart you install is the one that was published. You'll read a password back from a release record as a user who can only read Secrets, keep the next one out of the release, enforce secure defaults with a schema, a policy and Pod Security, sign a chart package with PGP, and sign an OCI chart with cosign. It is lab 15 of the Helm labs, after [`environments`](../environments/), and uses the kind cluster from the Kubernetes lab [`cluster-setup`](../../kubernetes/cluster-setup/).

## What you learn

- What a release record (`sh.helm.release.v1.<release>.v<n>`) contains, and who can read it
- How to keep secrets out of values: a Secret made outside Helm, referenced by name (External Secrets and SOPS explained)
- How to enforce secure defaults: `values.schema.json` for a chart's values, a conftest policy for any chart's output, Pod Security `restricted` for what runs
- Provenance files: `helm package --sign`, `helm verify`, `install --verify`, `pull --verify` from OCI
- cosign signatures on an OCI chart, why you verify by digest, and what Helm doesn't check for you

## Key concepts

- **The release record:** every revision is a Secret holding the chart, the values given (`.config`) and the rendered manifest (`.manifest`), base64 and gzip-encoded. A password given with `--set` or `-f` is stored there in plain text, besides the Secret the chart renders. Anyone who can `get` Secrets in the namespace can read every value of every release, without helm; anyone who can run `helm get values` there, too. The built-in `view` ClusterRole excludes Secrets for this reason; `edit` and `admin` include them.
- **Keeping secrets out of the release:** the chart takes the name of an existing Secret (`auth.existingSecret`) instead of the value. Something else makes that Secret: External Secrets Operator syncs it from a vault (AWS Secrets Manager, Vault...), SOPS or sealed-secrets keep it encrypted in Git, or a person creates it with kubectl. The release then holds only the name. Most good charts offer `existingSecret` for every credential.
- **Secure defaults:** a chart should run as non-root, without privilege escalation, with all capabilities dropped, a seccomp profile, a read-only root file system and a memory limit, by default. A `values.schema.json` with `const` and `required` stops values from undoing them by accident (it's a guard for honest mistakes, not a security boundary: the chart's author can change the schema).
- **Policy on rendered output:** a schema guards one chart's values; a policy checks what any chart renders, third-party ones included. conftest evaluates Rego rules (Open Policy Agent's language) against each object in CI. The same rules can run in the cluster as an admission policy (Kyverno, Gatekeeper, a ValidatingAdmissionPolicy).
- **Pod Security admission:** the namespace label `pod-security.kubernetes.io/enforce: restricted` makes the API server refuse pods that break the restricted profile, whatever chart created them; `warn` adds warnings to requests that would.
- **Provenance (`.prov`):** `helm package --sign` writes the package and a `.prov`: Chart.yaml plus the package's sha256, signed with a PGP key. `helm verify`, `install --verify` and `pull --verify` check the signature against `--keyring` and the hash against the package. `helm push` uploads the `.prov` as a layer of the OCI artifact, so OCI charts can carry it too. Helm reads only the old binary keyring format (`gpg --export`), not `pubring.kbx`.
- **cosign:** signs an OCI artifact's digest and stores the signature in the registry next to it. `cosign verify` with the public key checks that the digest a tag points to was signed. Public projects usually sign keyless (a short-lived certificate from Sigstore's Fulcio for a CI identity, logged in the Rekor transparency log); this lab signs with a local key pair and a signing config with no log, so nothing leaves the machine, and verifies with `--rekor-threshold=0`.
- **Tags move, digests don't:** anyone who can push can point a tag at another chart. A signature is for a digest, so verify, then install by that digest (`oci://...@sha256:...`).
- **What Helm doesn't check:** Helm verifies `.prov` files when asked (`--verify`), never cosign signatures. Run `cosign verify` before installing, or let a GitOps controller or admission policy do it. Neither proves a chart is safe, only that it's the one its publisher signed.

## Prerequisites

- The cluster from [`cluster-setup`](../../kubernetes/cluster-setup/) (`lab-k8s`), running
- `helm` (v4; checked with v4.3.3), `kind`, `kubectl`, `docker`, `gpg`, `jq` and `curl`
- Internet access: `registry:3`, `openpolicyagent/conftest:v0.71.1`, `ghcr.io/sigstore/cosign/cosign:v3.1.7`, `nginxinc/nginx-unprivileged:1.27-alpine` and podinfo 7.0.0 (only rendered)

## Safety

Everything in the cluster runs in the namespace `lab-helm-security` (label `lab=helm-chart-security`, Pod Security `restricted` enforced), as the releases `lab-leaky`, `lab-tidy`, `lab-verified` and `lab-from-oci`, plus the Secret `lab-db-credentials` and the Role and RoleBinding `lab-secret-reader` for the user `lab-dev`, who exists only through impersonation (`--as lab-dev`). The password `hunter2-lab-only` is a demo value. Step 7 starts the registry container `lab-helm-sec-registry` (label `lab=helm-chart-security`) on `127.0.0.1:18501`; Step 1 stops if it, the namespace or the port is in use. gpg runs with its own home `.helm/gnupg/` (a throwaway signing key, one day, no passphrase) and cosign's key pair lives in `.helm/cosign/`, so your keyrings are never read or changed and no signature is published anywhere. `./run.sh cleanup` uninstalls the releases by exact name, deletes the namespace by its label, removes the registry by name, stops the lab's gpg agent and deletes `.helm/`. Every helm command passes `--kube-context kind-lab-k8s` and every kubectl command `--context kind-lab-k8s`. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`namespace.yaml`](namespace.yaml) | The namespace `lab-helm-security`, labeled `lab=helm-chart-security`, with Pod Security `restricted` enforced |
| [`chart/`](chart/) | `lab-secure`: nginx-unprivileged with secure defaults, the password either rendered into `<release>-auth` or taken from `auth.existingSecret`; `values.schema.json` refuses values that weaken the defaults |
| [`secret-reader.yaml`](secret-reader.yaml) | Role and RoleBinding: the user `lab-dev` may read Secrets in the namespace |
| [`policy/security.rego`](policy/security.rego) | conftest rules for rendered manifests: non-root, no privilege escalation, capabilities dropped, a memory limit, a pinned tag; a warning for a writable root file system |
| `.helm/` | Created by the script, git-ignored: the lab's Helm home, gpg home and keyrings, the signed package, the cosign keys, decoded release records |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # uninstall the releases, delete the namespace, the registry and .helm/
```

## Steps

`./run.sh` runs steps 1-8. Step 9 runs only with `./run.sh cleanup`. The namespace and the registry stay after Step 8, so run `./run.sh cleanup` before running the lab again; Step 1 stops if they exist.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and the cluster | Verifies the tools and that `lab-k8s` exists; checks kube-proxy and CoreDNS; stops if the namespace, the registry or port 18501 is in use; starts `.helm/` afresh; pulls the images |
| 2 | What a release stores, and who can read it | `lab-leaky` with `--set auth.password`; `get values` and `get manifest`; `lab-dev` gets the Secret-reader Role and decodes the release record: the password, twice |
| 3 | Keep the secret out of the release | A random password in `lab-db-credentials` made with kubectl; `lab-tidy` with `auth.existingSecret`; its record holds only the name |
| 4 | Secure defaults, enforced twice | The chart's security values; four values the schema refuses; the pods running under Pod Security `restricted`; podinfo's server-side dry run warned |
| 5 | A policy for any chart's output | conftest: the lab's chart passes, podinfo fails 16 checks |
| 6 | Sign the package, and install only what verifies | A throwaway PGP key; `helm package --sign`; the `.prov`; `helm verify`; a tampered copy refused by `verify` and `install --verify`; `lab-verified` installed |
| 7 | An OCI chart signed with cosign | Registry on 127.0.0.1:18501; `helm push` (the `.prov` goes along); `pull --verify`; cosign key pair, offline signing config, sign the digest, verify the tag; a changed chart under the same tag fails; the digest still verifies; `lab-from-oci` installed by digest |
| 8 | Uninstall the releases | The four releases and their records |
| 9 | Clean up | Uninstalls any release left, deletes the namespace by label, removes the registry, stops the gpg agent, deletes `.helm/` |

## Running the commands by hand

```bash
export HELM_CONFIG_HOME=$PWD/.helm/config HELM_CACHE_HOME=$PWD/.helm/cache HELM_DATA_HOME=$PWD/.helm/data
kubectl --context kind-lab-k8s apply -f namespace.yaml
helm --kube-context kind-lab-k8s -n lab-helm-security install lab-leaky chart --set auth.password=hunter2-lab-only
kubectl --context kind-lab-k8s -n lab-helm-security get secret sh.helm.release.v1.lab-leaky.v1 \
  -o jsonpath='{.data.release}' | base64 -d | base64 -d | gzip -d | jq '.config'
kubectl --context kind-lab-k8s -n lab-helm-security create secret generic lab-db-credentials --from-literal=password=change-me
helm --kube-context kind-lab-k8s -n lab-helm-security install lab-tidy chart --set auth.existingSecret=lab-db-credentials
helm template lab-tidy chart --set auth.existingSecret=x | docker run --rm -i -v "$PWD/policy:/policy:ro" \
  openpolicyagent/conftest:v0.71.1 test --policy /policy -
helm --kube-context kind-lab-k8s -n lab-helm-security uninstall lab-leaky lab-tidy
kubectl --context kind-lab-k8s delete ns -l lab=helm-chart-security
rm -rf .helm
```

## You've got it when

You can say where a release keeps its values and who can read them, keep credentials out of a release, explain what a schema, a policy and Pod Security each protect against, and install a chart only after proving, by signature and digest, that it's the one its publisher released.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../../kubernetes/cluster-setup/run.sh` first.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** see the Troubleshooting section of [`cluster-setup`](../../kubernetes/cluster-setup/README.md).
- **Step 1 stops because the namespace, the container or port 18501 is in use:** after a full run, run `./run.sh cleanup`. If another program holds the port, change `REGISTRY_PORT` in `run.sh`.
- **`values don't meet the specifications of the schema(s)`:** expected in Step 4. The line after it names the value and the rule (`value must be true`, `'not' failed`, `missing property 'limits'`).
- **`set auth.password, or auth.existingSecret ...`:** the chart needs one of the two; `fail` stops the render otherwise.
- **Pods of lab-leaky or lab-tidy are refused with `violates PodSecurity "restricted:latest"`:** a security value was changed past the schema (for example `runAsUser: 0`). Keep the chart's defaults.
- **`openpgp: signature made by unknown entity`:** the signing key isn't in `--keyring`, or the keyring is GnuPG 2's `.kbx`; export it with `gpg --export > pubring.gpg`.
- **cosign: `--tlog-upload=false is not supported with --signing-config`:** cosign 3 replaced that flag; use a signing config without a log (`cosign signing-config create --out ...`), as Step 7 does.
- **cosign: `no signatures found`:** expected in Step 7 after the changed chart is pushed: the tag points to a digest nobody signed. Verify and install by the signed digest.
- **cosign can't reach `127.0.0.1:18501`:** it runs in a container and needs `--network host`; the registry speaks plain HTTP, so it also needs `--allow-http-registry`.
