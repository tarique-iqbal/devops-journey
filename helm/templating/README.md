# Templating

Learn the template language every chart is written in. One template file per topic shows the built-in objects, flow control, functions and pipelines, named templates (and why `include` beats `template`), whitespace control, files and `tpl`, then `lookup` against the live cluster and the checksum pattern that restarts pods when their config changes. It is lab 6 of the Helm labs, after [`first-chart`](../first-chart/), and uses the kind cluster from the Kubernetes lab [`cluster-setup`](../../kubernetes/cluster-setup/) for its last steps only.

Steps 2-7 render single files of the chart in [`chart/`](chart/) with `helm template --show-only` on your machine; Steps 8-10 install it.

## What you learn

- The built-in objects (`.Release`, `.Chart`, `.Template`, `.Files`, `.Capabilities`) and how `helm template` fakes the cluster ones
- `if`/`else`, `with`, `range`, and how `.` and `$` change inside them
- Pipelines and the most used functions: `default`, `required`, `fail`, `quote`, `toYaml`, `nindent`, `printf`, `ternary`, `join`, `b64enc`
- How `define` and `include` keep names and labels in one place, and what goes wrong with `template`
- How `{{-` and `-}}` control whitespace, and why braces in a YAML comment still count
- `.Files.Get`, `.Files.Glob ... .AsConfig` and `tpl`
- What `lookup` does during install and upgrade (and why it's empty in `helm template`), and how to keep a generated secret stable
- How a `checksum/config` annotation rolls pods on a config change

## Key concepts

- **Go templates plus Sprig:** Helm uses Go's `text/template`. Actions sit in `{{ }}`; everything else is copied as is. On top come the Sprig functions (strings, lists, dicts, math, encoding, crypto, dates) and Helm's own (`include`, `required`, `tpl`, `toYaml`, `fromYaml`, `toJson`, `lookup`).
- **`.` (dot):** the current context. At the top of a template it's the root (with `.Values`, `.Release`, ...). `with` and `range` change it; `$` always means the root.
- **Truthiness:** `false`, `0`, `""`, `nil`, and empty lists and maps are false in `if`, `with` and `default`. So `default` can't keep an explicit `0` or `false`: write `if hasKey` instead when those are valid values.
- **Pipeline:** `value | fn a | fn b` passes the value as the last argument of each function in turn.
- **`required` and `fail`:** stop the render with your message, so a missing or invalid value fails clearly at install time instead of producing a broken object.
- **`toYaml` and `nindent`:** turn a values structure into YAML and indent it to where it goes. `nindent` adds a newline first, so it pairs with `{{-` on the line before.
- **Named templates:** `define "chart.name"` creates one (in `_helpers.tpl` by convention; files starting with `_` render no object). Names are global across the chart and its subcharts, so prefix them with the chart name. `include "chart.name" .` returns the text, which can be piped; the `template` action writes it in place and can't be.
- **Whitespace control:** `{{-` trims whitespace and newlines before an action, `-}}` after it. The engine parses the whole file before YAML is read, so `{{ }}` inside a `#` comment is executed too; use `{{/* ... */}}` for comments that mention template syntax.
- **`.Files`:** files in the chart outside `templates/` (and except `Chart.yaml` and `values.yaml`). `.Files.Get` reads one, `.Files.Glob` matches a pattern, `.AsConfig` and `.AsSecrets` make ConfigMap or Secret data.
- **`tpl`:** renders a string as a template, so values can contain template actions (common for annotations or hostnames that should include the release name).
- **`.Capabilities`:** the cluster's Kubernetes version and API groups. Charts use `.Capabilities.APIVersions.Has` to render an object only if its API exists (Helm lab 11). Offline, `helm template` uses built-in defaults unless given `--kube-version` and `--api-versions`.
- **`lookup`:** `lookup "v1" "Secret" <namespace> <name>` returns the live object (or an empty map) during install and upgrade. `helm template` and `--dry-run=client` don't contact the cluster, so it always returns an empty map there. Charts must cope with that.
- **Checksum annotation:** pods don't restart when a ConfigMap or Secret changes. Putting `include (print $.Template.BasePath "/configmap.yaml") . | sha256sum` in a pod template annotation changes the pod template whenever the rendered config changes, so the Deployment rolls.

## Prerequisites

- `helm` (v4; checked with v4.3.3), `kind` and `kubectl`
- The cluster from [`cluster-setup`](../../kubernetes/cluster-setup/) (`lab-k8s`), running, for Steps 8-10
- Internet access from Docker on the first run, to pull `registry.k8s.io/pause:3.10` (tiny, does nothing)

## Safety

Steps 2-7 only render templates on your machine; Step 5 edits a copy of the chart in `.helm/`, never `chart/`. Step 8 installs the release `lab-templates` (seven ConfigMaps, a Secret with a random password, two Deployments of one pause pod each) into the namespace `lab-helm-templating` (label `lab=helm-templating`). `./run.sh cleanup` uninstalls `lab-templates` by name, deletes the namespace by its label and deletes `.helm/`. Every helm command that talks to the cluster passes `--kube-context kind-lab-k8s` and every kubectl command `--context kind-lab-k8s`, and the lab's Helm home is `.helm/`, so your own Helm setup is untouched. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`namespace.yaml`](namespace.yaml) | The namespace `lab-helm-templating`, labeled `lab=helm-templating` |
| [`chart/values.yaml`](chart/values.yaml) | One block per topic: `app`, `features`, `database`, `environments`, `limits`, `greeting` (a template string), `config`, `replicas` |
| [`chart/templates/_helpers.tpl`](chart/templates/_helpers.tpl) | `lab-templates.labels` and the two-line block `lab-templates.owner` |
| [`chart/templates/01-builtins.yaml`](chart/templates/01-builtins.yaml) | `.Release`, `.Chart`, `.Template`, `.Capabilities` into a ConfigMap |
| [`chart/templates/02-control.yaml`](chart/templates/02-control.yaml) | `if`/`else`, `and`/`not`, `with`, `range` over a list and a map, `$` |
| [`chart/templates/03-functions.yaml`](chart/templates/03-functions.yaml) | `required`, `default`, `upper`, `trunc`, `printf`, `ternary`, `join`, `toJson`, `toYaml`, `b64enc` |
| [`chart/templates/04-include.yaml`](chart/templates/04-include.yaml) | `include ... \| nindent` |
| [`chart/templates/05-whitespace.yaml`](chart/templates/05-whitespace.yaml) | The same `range` with and without dashes |
| [`chart/templates/06-files-tpl.yaml`](chart/templates/06-files-tpl.yaml) | `tpl`, `.Files.Get`, `.Files.Glob ... .AsConfig` |
| [`chart/templates/07-lookup.yaml`](chart/templates/07-lookup.yaml) | A Secret whose random password survives upgrades through `lookup` |
| [`chart/templates/configmap-config.yaml`](chart/templates/configmap-config.yaml), [`deployments.yaml`](chart/templates/deployments.yaml) | The config, and two Deployments (`plain`, `rolled` with the checksum annotation) made by one `range`; `fail` when `replicas` is over 5 |
| [`chart/files/`](chart/files/) | `motd.txt` and `app.properties`, read with `.Files` |
| `.helm/` | Created by the script, git-ignored: the lab's Helm home and the copy edited in Step 5 |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # uninstall the release, delete the namespace and .helm/
```

## Steps

`./run.sh` runs steps 1-10. Step 11 runs only with `./run.sh cleanup`. Step 10 removes the release, so the script can be re-run straight away; after an unfinished run, Step 1 stops and asks for `./run.sh cleanup` first.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and the cluster | Verifies helm, kind and kubectl and that `lab-k8s` exists; stops if `lab-templates` is left over; empties `.helm/` |
| 2 | Built-in objects | Renders `01-builtins.yaml`, then again with `--kube-version 1.31.0 --api-versions gateway.networking.k8s.io/v1 --is-upgrade` |
| 3 | Flow control | Renders `02-control.yaml`, then with metrics off and tracing on |
| 4 | Functions and pipelines | Renders `03-functions.yaml`, with other values, without `app.name` (stopped by `required`), and `replicas=9` (stopped by `fail`) |
| 5 | Named templates: include versus template | `_helpers.tpl` and `04-include.yaml`; a copy with `template` breaks the indent; `template ... \| nindent 4` fails |
| 6 | Whitespace control | Renders `05-whitespace.yaml`: empty lines without dashes, none with them |
| 7 | Files and tpl | Renders `06-files-tpl.yaml`, then with another template string in `greeting` |
| 8 | lookup reads the live cluster | Two offline renders give two passwords; install; upgrade; the password stays the same; the builtins ConfigMap now says revision 2, upgrade, the real Kubernetes version |
| 9 | Roll pods when their config changes | Upgrade with `config.logLevel=debug`: the `rolled` pod is replaced, the `plain` pod keeps its name |
| 10 | Uninstall the release | `helm uninstall lab-templates` |
| 11 | Clean up | Uninstalls `lab-templates` if present, deletes the namespace by label, deletes `.helm/` |

## Running the commands by hand

```bash
export HELM_CONFIG_HOME=$PWD/.helm/config HELM_CACHE_HOME=$PWD/.helm/cache HELM_DATA_HOME=$PWD/.helm/data
alias t='helm template lab-templates chart -n lab-helm-templating --show-only'
t templates/01-builtins.yaml --kube-version 1.31.0 --api-versions gateway.networking.k8s.io/v1
t templates/02-control.yaml --set features.metrics=false
t templates/03-functions.yaml --set app.name=null        # required stops it
t templates/deployments.yaml --set replicas=9            # fail stops it
t templates/05-whitespace.yaml
t templates/06-files-tpl.yaml --set greeting='Hi from {{ .Chart.Name }}'
t templates/07-lookup.yaml                               # a new password every time
helm template lab-templates chart --debug                # prints the output even when it isn't valid YAML
kubectl --context kind-lab-k8s apply -f namespace.yaml
helm --kube-context kind-lab-k8s -n lab-helm-templating install lab-templates chart --wait
helm --kube-context kind-lab-k8s -n lab-helm-templating upgrade lab-templates chart --set config.logLevel=debug --wait
kubectl --context kind-lab-k8s -n lab-helm-templating get pods -L lab.example.com/variant
helm --kube-context kind-lab-k8s -n lab-helm-templating uninstall lab-templates
kubectl --context kind-lab-k8s delete ns -l lab=helm-templating
rm -rf .helm
```

## You've got it when

You can read any public chart's templates and say what they render for given values: which blocks an `if` or `with` keeps, what `.` is inside a `range`, what a pipeline returns, why a block is indented right. You can write a helper and include it at any indent, make a chart fail clearly on a bad value, explain why `lookup` is empty in `helm template`, and make pods roll when their config changes.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../../kubernetes/cluster-setup/run.sh` first.
- **Step 1 stops with "Release lab-templates already exists":** an earlier run stopped part way. Run `./run.sh cleanup`, then `./run.sh`.
- **`parse error ... missing value for command` pointing at a comment line:** a `#` comment contains `{{` or `}}`. The engine runs before YAML; rewrite the comment or use `{{/* ... */}}`.
- **`nil pointer evaluating interface {}.x`:** a template reads a key under a map that isn't set. Guard it with `with` or `if`, or give it a default in `values.yaml`.
- **`wrong type for value; expected string; got ...`:** expected in Step 5. A pipe after `template` applies to its argument, not its output; use `include`.
- **`error converting YAML to JSON: yaml: line N: did not find expected key` or `mapping values are not allowed`:** the rendered YAML is badly indented, usually a wrong number after `nindent` or a missing `-` in `{{-`. `helm template --debug` prints the output anyway, so the bad line can be found.
- **`execution error at (...): app.name is required` or `replicas is 9`:** expected in Step 4: `required` and `fail` at work.
- **The password changed after an upgrade:** `lookup` found nothing: the Secret name or namespace in the template doesn't match, or the upgrade ran with `--dry-run=client`. It works only against the cluster.
- **Both pods were replaced in Step 9:** something else in the pod templates changed too (an image, a label). The `plain` Deployment's pod template only changes when its own fields do.
