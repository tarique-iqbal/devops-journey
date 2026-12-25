# Plugins and post-renderers

Extend Helm, and change what a chart renders without editing the chart. You'll write a CLI plugin, sign it and watch Helm refuse copies that don't verify, install the third-party helm-diff plugin with its signature checked, then patch podinfo's rendered manifests with a post-renderer plugin that runs kustomize (a label, a toleration, a sidecar), preview the change with helm diff and apply it. It is lab 13 of the Helm labs, after [`apply-ownership`](../apply-ownership/), and uses the kind cluster from the Kubernetes lab [`cluster-setup`](../../kubernetes/cluster-setup/).

## What you learn

- What a Helm 4 plugin is (`plugin.yaml`, the types `cli/v1`, `getter/v1`, `postrenderer/v1`, the `subprocess` runtime) and how Helm runs one
- The environment a plugin gets (`HELM_BIN`, `HELM_NAMESPACE`, `HELM_KUBECONTEXT`, `HELM_PLUGIN_DIR`)
- How plugin signatures work: `helm plugin package --sign`, `.prov` files, `helm plugin verify`, `--keyring`, and why a git install can't be verified
- How to install a third-party plugin with its signature checked, and why you pin the key's fingerprint
- How a post-renderer patches a third-party chart without forking it, and that it must be passed on every upgrade
- How to preview an upgrade with `helm diff upgrade`, and see drift with `--three-way-merge`

## Key concepts

- **Plugin:** a directory with a `plugin.yaml` and whatever it runs, installed into Helm's plugins directory (`helm env HELM_PLUGINS`). Helm 4's format has `apiVersion: v1`, a `type` and a `runtime`. Plugins in the old Helm 3 format (no `apiVersion`) still work and are listed as `legacy`, like helm-diff here.
- **Plugin types:** `cli/v1` adds a subcommand (`helm lab-images`), `getter/v1` a download protocol for charts (such as `s3://`), `postrenderer/v1` a post-renderer. The `subprocess` runtime runs a command (`runtimeConfig.platformCommand`, per OS and architecture if needed); Helm 4 also has a WebAssembly runtime, not used here.
- **What a CLI plugin gets:** the arguments after its name (with `ignoreFlags: false`, flags too, even `--help`; `helm help <plugin>` shows `longHelp`), and Helm's settings as environment variables: `HELM_BIN` (call back into the same helm), `HELM_NAMESPACE`, `HELM_KUBECONTEXT`, `HELM_PLUGIN_DIR` and the `HELM_*_HOME` directories. A plugin therefore talks to the same cluster as the helm that ran it.
- **Installing:** from a local directory, Helm links it in as it is ("local dev", never verified, edits take effect at once). From a tarball, a URL or an OCI registry it unpacks it and, by default (`--verify`), first checks its signature. From a git repository it clones it, and can't verify it (`--verify=false` is required).
- **Signature (provenance):** `helm plugin package --sign` writes `<plugin>.tgz` and `<plugin>.tgz.prov`: the plugin's metadata and the tarball's sha256, signed with a PGP key. On install Helm checks the signature against the public keys in `--keyring` and the hash against the tarball. Helm reads only the old binary keyring format (`gpg --export > pubring.gpg`, or `gpg --dearmor` for a downloaded `.asc`), not GnuPG 2's `pubring.kbx`.
- **Trusting a key:** a signature proves only that the holder of a key signed the file. A key downloaded from the same place as the plugin adds little until you compare its fingerprint with one published elsewhere (here it's pinned in `run.sh`).
- **Post-renderer:** Helm pipes the fully rendered manifests (hooks included) through it before validating and applying them, and uses its output instead. It changes a third-party chart without forking it: labels, tolerations, sidecars, a field the chart doesn't expose. In Helm 4 it must be a `postrenderer/v1` plugin, named with `--post-renderer` (Helm 3 took the path of any executable); `--post-renderer-args` are passed to it.
- **kustomize as the post-renderer:** the usual choice. The render becomes a resource of an overlay, and the overlay's `labels`, `patches` (strategic merge: lists such as `containers` and `tolerations` are merged by name or key) or JSON patches change it. kustomize re-sorts keys, so compare its output with a render that went through kustomize unchanged.
- **The post-renderer isn't stored:** the stored manifest is the post-rendered one, but the release doesn't remember the post-renderer. An upgrade without it removes the patches again. (A rollback re-applies a stored manifest, so it keeps them.)
- **helm-diff:** `helm diff upgrade` takes the arguments of `helm upgrade` and prints, as a diff, how the release's manifest would change. By default it compares with the stored manifest, so changes made with kubectl are invisible; `--three-way-merge` also compares with the live objects and shows that the upgrade would undo them.

## Prerequisites

- The cluster from [`cluster-setup`](../../kubernetes/cluster-setup/) (`lab-k8s`), running
- `helm` (v4; checked with v4.3.3), `kind`, `kubectl` (its built-in kustomize does the post-rendering), `gpg` and `curl`
- Internet access: podinfo 7.0.0 from `ghcr.io`, helm-diff 3.15.16 and its key from GitHub, `busybox:1.37` from Docker Hub

## Safety

Everything runs in the namespace `lab-helm-plugins` (label `lab=helm-plugins-postrenderers`), as the release `lab-podinfo`. The plugins go into the lab's Helm home `.helm/`, never into yours, and gpg runs with its own home `.helm/gnupg/` (`GNUPGHOME`), so your keyrings are never read or changed. Step 4 makes a throwaway signing key there (valid one day, no passphrase); helm is always given `--keyring` explicitly. The post-renderer runs `kubectl kustomize`, which never contacts a cluster. `./run.sh cleanup` uninstalls the release, deletes the namespace by its label, stops the lab's gpg agent and deletes `.helm/`. Every helm command passes `--kube-context kind-lab-k8s` and every kubectl command `--context kind-lab-k8s`. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`namespace.yaml`](namespace.yaml) | The namespace `lab-helm-plugins`, labeled `lab=helm-plugins-postrenderers` |
| [`plugins/lab-images/`](plugins/lab-images/) | A `cli/v1` plugin: `helm lab-images RELEASE` lists the images in a release's manifest (`images.sh`) |
| [`plugins/lab-kustomize/`](plugins/lab-kustomize/) | A `postrenderer/v1` plugin: runs the render through `kubectl kustomize` with the overlay directory given in `--post-renderer-args` (`render.sh`) |
| [`overlay/`](overlay/) | The patches for podinfo: the label `lab.example.com/team: web` everywhere, and a toleration and the sidecar `lab-log-shipper` (busybox) on the Deployment |
| [`normalize/`](normalize/) | An overlay with no changes, to reformat a render the way kustomize does, for comparison |
| `.helm/` | Created by the script, git-ignored: the lab's Helm home (plugins), gpg home, keyrings, the signed package and the renders |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # uninstall the release, delete the namespace and .helm/
```

## Steps

`./run.sh` runs steps 1-9. Step 10 runs only with `./run.sh cleanup`. The namespace stays after Step 9, so run `./run.sh cleanup` before running the lab again; Step 1 stops if it exists.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and the cluster | Verifies helm, kind, kubectl, gpg, curl and that `lab-k8s` exists; checks kube-proxy and CoreDNS; stops if the namespace is left over; starts `.helm/` afresh |
| 2 | A plugin of your own | `plugin.yaml` of `lab-images`; installs it from its directory (a link, "local dev"); `helm help lab-images` |
| 3 | Install podinfo and run the plugin against it | podinfo 7.0.0 as `lab-podinfo`; `helm -n ... --kube-context ... lab-images lab-podinfo` |
| 4 | Sign a plugin, and see Helm refuse what doesn't verify | A throwaway key; `helm plugin package --sign`; the `.prov`; `helm plugin verify`; a tampered copy and an unsigned copy refused; the signed package installed (`signed`) |
| 5 | A third-party plugin, verified: helm-diff | Downloads the maintainer's key, checks its fingerprint against the pinned one, installs helm-diff 3.15.16 from its tarball URL with `--keyring` |
| 6 | A post-renderer: patch the chart's output without forking it | Installs `lab-kustomize`; renders podinfo through `normalize/` and through `overlay/` and diffs them |
| 7 | Preview with helm diff, then upgrade with the post-renderer | `helm diff upgrade` shows the label, toleration and sidecar; the upgrade applies them; two containers per pod |
| 8 | Forgetting the post-renderer, and drift | helm diff without the post-renderer shows the patches removed; `kubectl scale` to 3 is invisible to a plain diff and shown by `--three-way-merge` |
| 9 | Uninstall the release and the plugins | `helm uninstall`, `helm plugin uninstall diff lab-images lab-kustomize` |
| 10 | Clean up | Uninstalls the release if it's there, deletes the namespace by label, stops the lab's gpg agent, deletes `.helm/` |

## Running the commands by hand

```bash
export HELM_CONFIG_HOME=$PWD/.helm/config HELM_CACHE_HOME=$PWD/.helm/cache HELM_DATA_HOME=$PWD/.helm/data
helm plugin install plugins/lab-images
helm plugin install plugins/lab-kustomize
kubectl --context kind-lab-k8s apply -f namespace.yaml
helm --kube-context kind-lab-k8s -n lab-helm-plugins install lab-podinfo oci://ghcr.io/stefanprodan/charts/podinfo --version 7.0.0 --wait
helm --kube-context kind-lab-k8s -n lab-helm-plugins lab-images lab-podinfo
helm template lab-podinfo oci://ghcr.io/stefanprodan/charts/podinfo --version 7.0.0 \
  --post-renderer lab-kustomize --post-renderer-args "$PWD/overlay"
helm --kube-context kind-lab-k8s -n lab-helm-plugins upgrade lab-podinfo oci://ghcr.io/stefanprodan/charts/podinfo \
  --version 7.0.0 --post-renderer lab-kustomize --post-renderer-args "$PWD/overlay" --wait
helm --kube-context kind-lab-k8s -n lab-helm-plugins uninstall lab-podinfo
kubectl --context kind-lab-k8s delete ns -l lab=helm-plugins-postrenderers
rm -rf .helm
```

## You've got it when

You can write a small plugin, say what it receives from Helm and how it reaches the right cluster, sign it, and explain what Helm checks when it installs one and what it can't check. You can install a third-party plugin with its signature verified, patch a chart you don't own with a post-renderer, and preview an upgrade (and drift) with helm diff before running it.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../../kubernetes/cluster-setup/run.sh` first.
- **Step 1 stops with "kube-proxy is ready on 0 of 3 nodes" or "CoreDNS has 0 of 2 pods ready":** see the Troubleshooting section of [`cluster-setup`](../../kubernetes/cluster-setup/README.md).
- **Step 1 stops with "Namespace ... already exists":** expected after a full run. Run `./run.sh cleanup`, then `./run.sh`.
- **`plugin verification failed: no provenance file (.prov) found`:** the tarball has no `.prov` next to it. Expected for the unsigned copy in Step 4. For a real plugin, get the `.prov` from its release, or (only after deciding to trust the source otherwise) install with `--verify=false`.
- **`openpgp: signature made by unknown entity`:** the key that signed it isn't in `--keyring`, or the keyring is in GnuPG 2's `.kbx` format. Export it with `gpg --export <key> > keyring.gpg` (or `gpg --dearmor` an `.asc`) and pass that file.
- **`sha256 sum does not match`:** the tarball isn't the one that was signed. Expected for the tampered copy in Step 4.
- **Step 5 stops with "The key's fingerprint is ..., not the pinned ...":** the downloaded key isn't the one the lab was written against (a new release key, or something wrong). Check helm-diff's README for its current key before changing `DIFF_KEY_FPR`.
- **`helm plugin list` shows `mismatched provenance` for diff:** a Helm 4.3 quirk: it keeps the tarball as `diff-3.15.16.tgz`, while the `.prov` names `diff-3.15.16-linux-amd64.tgz`. Install-time verification passed (`Plugin Hash Verified`), and the hashes are the same.
- **`plugin "lab-kustomize" exited with error`:** Helm doesn't show the plugin's own message. Usually `--post-renderer-args` is missing or doesn't name a directory with a `kustomization.yaml`; run `plugins/lab-kustomize/render.sh "$PWD/overlay" < some-render.yaml` to see the error.
- **`plugin: {Name:... Type:postrenderer/v1} not found`:** `--post-renderer` takes the name of an installed post-renderer plugin, not a path (that was Helm 3), and not a CLI plugin.
- **`Error: plugin already exists`:** a plugin of that name is installed; uninstall it first (`helm plugin uninstall <name>`), as Step 4 does before installing the signed package.
