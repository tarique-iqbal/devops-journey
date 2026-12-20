# Values and overrides

Learn to predict the exact values a release gets. You'll read a chart's defaults and schema, stack values files in different orders, override them with `--set`, control the types of values with `--set-string`, `--set-literal`, `--set-json` and `--set-file`, run into the list and dotted-key traps, delete a default with `null`, watch the schema refuse mistakes, and finally install with layered values and read them back. It is lab 3 of the Helm labs, after [`using-charts`](../using-charts/), and uses the kind cluster from the Kubernetes lab [`cluster-setup`](../../kubernetes/cluster-setup/) for its last steps only.

The chart `lab-settings` in [`chart/`](chart/) renders nothing but a ConfigMap with one key per value, so every override shows up directly in `helm template`'s output. Steps 2-7 run on your machine without touching the cluster.

## What you learn

- Where values come from and in which order they're merged: chart defaults, then `-f` files left to right, then `--set` flags
- How maps merge key by key and lists are replaced whole
- How `--set` guesses types, and when to use `--set-string`, `--set-literal`, `--set-json` and `--set-file`
- How to set an item in a list, a key containing dots, and how to delete a default with `null`
- What `values.schema.json` catches, and what `--skip-schema-validation` turns off
- What `helm get values` stores (what you supplied) versus `--all` (what the templates saw)

## Key concepts

- **Layers:** the final values are the chart's `values.yaml`, then each `-f` file in command-line order, then all `--set`-type flags (in order among themselves). A later layer wins where two set the same key. `--set` always beats `-f`, wherever it appears on the line.
- **Deep merge for maps:** a file that sets `labels.env` adds that key and keeps the chart's other labels. Only the keys a layer mentions change.
- **Lists are replaced:** a layer that sets `hosts` replaces the whole list. `--set hosts[0].name=x` doesn't edit the first item; it builds a new list whose first item has only `name`, so the item's other fields are lost.
- **`--set` types:** `--set` turns integers, `true`, `false` and `null` into a number, a boolean and null; anything else (including `1.10` or `007`) stays a string. In a YAML file, unquoted `1.10` is the number 1.1, which is why version strings are quoted.
- **`--set-string`:** every value is a string, whatever it looks like (`version=2`, `message=true`).
- **`--set-literal`:** one key, and everything after the first `=` is the value, commas and equals signs included. `--set` would split `a,b` at the comma.
- **`--set-json`:** the value is JSON, so a whole list or map can be set in one flag.
- **`--set-file`:** the value is the content of a file: a config file, a script, a certificate.
- **Dotted keys:** `--set` walks into maps at each `.`, so a key that contains dots (`example.com/owner`) needs them escaped: `annotations.example\.com/owner=team-a`, quoted for the shell.
- **`null`:** setting a key to `null` removes it from the merged values, deleting a chart default.
- **`values.schema.json`:** a JSON Schema the merged values must match on `template`, `install`, `upgrade` and `lint`: types, ranges, enums, required keys, and with `additionalProperties: false` no unknown keys (catching typos). `--skip-schema-validation` disables it.
- **Supplied versus computed:** the release stores the supplied values (files and flags merged, without the chart's defaults). `helm get values` returns them; `--all` merges the defaults back in. `helm get values -o yaml > file` and `-f file` reproduce a release.

## Prerequisites

- `helm` (v4; checked with v4.3.3), `kind` and `kubectl`
- The cluster from [`cluster-setup`](../../kubernetes/cluster-setup/) (`lab-k8s`), running, for Steps 8-9
- No images and no internet access needed: the chart only creates a ConfigMap

## Safety

Steps 2-7 only render templates on your machine. Step 8 installs the release `lab-settings` (one ConfigMap) into the namespace `lab-helm-values` (label `lab=helm-values-overrides`). `./run.sh cleanup` uninstalls `lab-settings` by name, deletes the namespace by its label and deletes `.helm/`. Every helm command that talks to the cluster passes `--kube-context kind-lab-k8s` and every kubectl command `--context kind-lab-k8s`. The script exports `HELM_CONFIG_HOME`, `HELM_CACHE_HOME` and `HELM_DATA_HOME` pointing into `.helm/`, so your own Helm setup is untouched. No AWS, no cost.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |
| [`namespace.yaml`](namespace.yaml) | The namespace `lab-helm-values`, labeled `lab=helm-values-overrides` |
| [`chart/values.yaml`](chart/values.yaml) | The defaults: `app` (replicas, color, message, port, version), `features`, `labels`, `annotations`, `hosts`, `config` |
| [`chart/values.schema.json`](chart/values.schema.json) | Types, ranges (replicas 1-5), the color enum, required keys, no unknown keys |
| [`chart/templates/configmap.yaml`](chart/templates/configmap.yaml) | Writes every value into the ConfigMap `lab-settings`, labels and annotations from `labels` and `annotations` |
| [`values-dev.yaml`](values-dev.yaml) | A dev layer: green, a message, `debug: true`, label `env: dev` |
| [`values-team.yaml`](values-team.yaml) | A team layer: a message, 2 replicas, label `team: team-a`, two hosts |
| [`app.conf`](app.conf) | A small config file for `--set-file` |
| `.helm/` | Created by the script, git-ignored: the lab's Helm home and `supplied.yaml` from Step 8 |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # uninstall the release, delete the namespace and .helm/
```

## Steps

`./run.sh` runs steps 1-9. Step 10 runs only with `./run.sh cleanup`. Step 9 removes the release, so the script can be re-run straight away; after an unfinished run, Step 1 stops and asks for `./run.sh cleanup` first.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and the cluster | Verifies helm, kind and kubectl and that `lab-k8s` exists; stops if `lab-settings` is left over; creates `.helm/` |
| 2 | Read the chart's defaults | `helm show values`, the schema, the template, and the render with defaults only |
| 3 | Layer values files | `-f values-dev.yaml`, then `-f values-dev.yaml -f values-team.yaml` (labels merged, hosts replaced), then the files swapped (the other message wins) |
| 4 | Override with --set | `--set app.color=purple` beats the dev file; commas for several keys; the last `--set` of a key wins |
| 5 | Control the type of a value | `--set app.version=2` refused (a number); `--set-string`; `--set-literal` with a comma; `--set-json` for the hosts list; `--set-file config=app.conf` |
| 6 | Lists, dotted keys and deleting a default | `hosts[0].name=` loses `path`; `annotations.example\.com/owner`; `labels.tier=null` |
| 7 | Let the schema catch mistakes | A typo (`app.replcas`), 10 replicas, `color=red`, `metrics=yes` all refused; `--skip-schema-validation` lets `red` through |
| 8 | Install with layered values and read them back | Applies `namespace.yaml`; installs with two files, a `--set` and a `--set-file`; `get values` and `get values --all`; saves the supplied values and renders from them; the ConfigMap in the cluster |
| 9 | Uninstall the release | `helm uninstall lab-settings` |
| 10 | Clean up | Uninstalls `lab-settings` if present, deletes the namespace by label, deletes `.helm/` |

## Running the commands by hand

```bash
export HELM_CONFIG_HOME=$PWD/.helm/config HELM_CACHE_HOME=$PWD/.helm/cache HELM_DATA_HOME=$PWD/.helm/data
alias t='helm template lab-settings ./chart'
t                                                      # defaults only
t -f values-dev.yaml -f values-team.yaml               # files, left to right
t -f values-team.yaml -f values-dev.yaml               # swapped: the dev message wins
t -f values-dev.yaml --set app.color=purple            # --set beats files
t --set app.version=2                                  # refused: 2 is a number
t --set-string app.version=2
t --set-literal 'app.message=Hi, there'
t --set-json 'hosts=[{"name":"blog.lab.test","path":"/blog"}]'
t --set-file config=app.conf
t --set 'hosts[0].name=docs.lab.test'                  # path is gone
t --set 'annotations.example\.com/owner=team-a'
t --set labels.tier=null
t --set app.replcas=3                                  # refused: unknown key
kubectl --context kind-lab-k8s apply -f namespace.yaml
helm --kube-context kind-lab-k8s -n lab-helm-values install lab-settings ./chart -f values-dev.yaml -f values-team.yaml --set app.color=purple
helm --kube-context kind-lab-k8s -n lab-helm-values get values lab-settings
helm --kube-context kind-lab-k8s -n lab-helm-values get values lab-settings --all
helm --kube-context kind-lab-k8s -n lab-helm-values uninstall lab-settings
kubectl --context kind-lab-k8s delete ns -l lab=helm-values-overrides
rm -rf .helm
```

## You've got it when

Given a chart's `values.yaml`, two `-f` files and a few `--set` flags, you can write down the final values before running `helm template`, including which labels survive, what happens to a list, and the type of each `--set` value. You can set a list, a dotted key and a multi-line file from the command line, delete a default, and say what a schema protects against. You can explain the difference between `helm get values` and `helm get values --all`.

## Troubleshooting

- **`cluster lab-k8s not found`:** run `../../kubernetes/cluster-setup/run.sh` first.
- **Step 1 stops with "Release lab-settings already exists":** an earlier run stopped before Step 9. Run `./run.sh cleanup`, then `./run.sh`.
- **`values don't meet the specifications of the schema(s)`:** expected in Steps 5 and 7. The lines below it say which key (`at '/app/replicas'`) and why (`maximum: got 10, want 5`).
- **`failed parsing --set data: key "..." has no value`:** `--set` split the value at a comma. Use `--set-literal`, escape the comma (`\,`) or use a file.
- **A `--set` with brackets or a backslash does nothing or errors in the shell:** quote it, as in `--set 'hosts[0].name=x'` and `--set 'annotations.example\.com/owner=x'`; unquoted, the shell may glob `[0]` or eat the backslash.
- **A list item lost its other fields:** expected with `--set list[0].field=`. Set the whole list with `--set-json` or in a file.
- **A value in a file came out as `1.1` instead of `1.10`:** YAML typed it as a number. Quote it in the file.
- **`helm get values` prints `null`:** the release was installed with no `-f` or `--set`. Use `--all` to see the defaults it used.
