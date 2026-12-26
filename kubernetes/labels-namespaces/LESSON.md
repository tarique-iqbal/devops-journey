# Lesson: Labels and namespaces

Read this before running the lab. It assumes the [foundations](../FOUNDATIONS.md). Section 5 (labels connect objects) explains *why* labels matter; this lesson covers *how* to use them, and what namespaces do and don't do. The [README](README.md)'s Key concepts are the short reference for later.

**In short:** labels are tags (`app: web`) you put on objects and select them by, with queries such as `app=web,version=v2`; objects find each other through labels, never by name. Annotations look the same but are notes for people and tools, and can't be queried. Namespaces divide one cluster into separate spaces for names, permissions and quotas, but they don't separate network traffic.

## 1. The problem

A real cluster holds thousands of objects: pods of many apps, versions, teams and environments. You need to answer questions like:

- "Show me every backend pod of the shop app."
- "Which pods run version 2?"
- "Delete everything belonging to this test."
- "Which pods should this Service send traffic to?"

Names can't answer these. A name identifies *one* object, and pod names are often generated (`lab-web-7d4b9-abcde`). Folders don't work either, because an object belongs to several groups at once: it's a backend, *and* part of the shop app, *and* version 2, *and* owned by team A.

Kubernetes solves this with two separate tools:

- **Labels:** tags on any object, used to **select** groups that overlap freely.
- **Namespaces:** **divide** the cluster into separate spaces for names, permissions and quotas. Each object is in exactly one.

## 2. Labels: tags you can query

A label is a key-value pair in `metadata.labels`:

```yaml
metadata:
  name: lab-web-canary
  labels:
    app: web            # which application
    tier: frontend      # which layer
    version: v2         # which release
```

- **Kubernetes gives labels no meaning.** You choose the keys. The only thing Kubernetes does with them is match them against selectors.
- **Keys can have a prefix:** `app.kubernetes.io/name`, `kubernetes.io/metadata.name`, `topology.kubernetes.io/zone`. Prefixes ending in `kubernetes.io` are reserved for Kubernetes itself; use your own domain for your own keys (`lab.example.com/zone`, lab 16).
- **Values are short:** up to 63 characters, letters, digits, `-`, `_` and `.`. Labels are for identifying, not describing.
- **They can change at any time**, unlike most of a pod's spec, and selectors see the change at once. That's a feature (relabel a pod to take it out of a Service) and a risk (relabel by mistake and a controller reacts).

There's a set of [recommended labels](https://kubernetes.io/docs/concepts/overview/working-with-objects/common-labels/) that Helm charts and tools use: `app.kubernetes.io/name`, `/instance`, `/version`, `/component`, `/part-of`, `/managed-by`. The labs use short keys for readability; real projects should use the recommended ones.

## 3. Selectors: queries over labels

A selector picks every object whose labels match. There are two syntaxes, and both can be combined with commas, which mean AND:

| Selector | Matches | Kind |
|----------|---------|------|
| `app=web` | `app` is `web` | equality |
| `app!=web` | `app` is not `web`, **or there is no `app` label** | equality |
| `tier in (frontend,backend)` | `tier` is one of these | set-based |
| `tier notin (frontend)` | `tier` is something else, **or missing** | set-based |
| `version` | the key exists, any value | set-based |
| `!version` | the key doesn't exist | set-based |
| `app=web,version=v2` | both conditions (AND) | combined |

There is **no OR** across keys in a selector. "app=web OR tier=backend" needs two queries. A comma always means AND.

Selectors are used in two places, with the same rules:

- **On the command line:** `kubectl get pods -l app=web,version=v2`. It works with any verb: `get`, `delete`, `label`, `logs -l`. Run `get` with the same selector before `delete`.
- **In objects:** a Service's `spec.selector`, a Deployment's `spec.selector.matchLabels` and `matchExpressions`, a NetworkPolicy's `podSelector` (a firewall rule for pods, lab 19), a node affinity rule (which nodes a pod may run on, lab 16). This is the glue from [foundations section 5](../FOUNDATIONS.md#5-labels-connect-objects): objects never list each other by name.

```yaml
selector:                       # in a Deployment, ReplicaSet, Job ...
  matchLabels:                  # equality, ANDed
    app: web
  matchExpressions:             # set-based, ANDed with the above
    - {key: version, operator: In, values: [v1, v2]}
```

(A Service's selector is older and simpler: only `key: value` pairs, no expressions.)

## 4. Annotations: notes you can't query

Annotations look like labels (`metadata.annotations`, key-value), but they serve a different purpose:

| | Labels | Annotations |
|-|--------|-------------|
| Purpose | identify and select | describe, configure tools |
| Selectable with `-l` | yes | no |
| Value size | 63 characters | up to 256 KB in total |
| Typical content | `app: web`, `tier: frontend` | a description, an owner's contact, a git commit, a build URL, settings for a controller |

Many tools are configured through annotations: Ingress controllers (lab 10's rewrite), Prometheus scraping (Prometheus is a monitoring system that collects metrics from pods), Helm's ownership records (`meta.helm.sh/release-name`), `kubectl rollout`'s change cause (lab 5). kubectl itself stores the last manifest you applied in `kubectl.kubernetes.io/last-applied-configuration`, which is how a client-side `apply` works out which fields you removed.

Rule of thumb: if a program needs to *find* objects by it, it's a label. If a person or a program needs to *read* it from an object it already has, it's an annotation.

## 5. Namespaces: dividing the cluster

A namespace is a named space inside one cluster:

```
cluster lab-k8s
+-- namespace lab-labels-dev     pod lab-web, pod lab-web-canary, pod lab-api, pod lab-db
+-- namespace lab-labels-prod    pod lab-web                 <- same name, different object
+-- namespace kube-system        the cluster's own components
+-- namespace default            where objects go when you don't say
|
+-- (no namespace)               nodes, namespaces, PersistentVolumes, ClusterRoles, CRDs ...
```

What a namespace **scopes**:

- **Names.** Two pods named `lab-web` can exist in two namespaces. The real identity of a namespaced object is namespace + name.
- **Permissions.** A Role and RoleBinding (lab 18) grant rights in one namespace only, so team A can be given full control of `team-a` and nothing else.
- **Quotas and defaults.** A ResourceQuota (a cap on what a namespace may use) or LimitRange (default and maximum resources for its pods), lab 20, applies per namespace.
- **DNS names.** A Service's name includes its namespace: `lab-web.lab-labels-dev.svc.cluster.local` (lab 6).
- **Deletion.** Deleting a namespace deletes everything in it. That's how every lab's cleanup works, and why it's dangerous on a shared cluster.

What a namespace **does not** do, which surprises most people:

- **It isn't a network boundary.** A pod in `dev` can connect to any pod or Service in `prod` by IP or full name. Only a NetworkPolicy (lab 19) stops that.
- **It isn't a node boundary.** Pods from every namespace share the same nodes, unless scheduling rules (lab 16) say otherwise.
- **It isn't a security boundary by itself.** Without RBAC, quotas and network policies, a namespace is only a naming convention. Lab 20 combines all of them into real multi-tenancy.
- **It can't be nested.** There are no sub-namespaces.

Some objects are **cluster-scoped**: nodes, namespaces themselves, PersistentVolumes and StorageClasses (disks and the kinds of disk, lab 12), ClusterRoles (cluster-wide permissions, lab 18), CRDs (custom resource definitions, which add new kinds of object, lab 23). `kubectl api-resources --namespaced=false` lists them. Asking for them with `-n` does nothing.

Every namespace gets the label `kubernetes.io/metadata.name=<its name>` automatically, so selectors can pick namespaces by name. NetworkPolicies use this (lab 19).

## 6. The default namespace, and contexts

Without `-n`, kubectl uses the **current context's namespace**, which is `default` unless the context sets one. That's why `kubectl get pods` often shows nothing even though pods are running: they're in another namespace.

- `kubectl get pods -A` searches every namespace.
- `kubectl config set-context --current --namespace=lab-labels-dev` changes the default for the current context. It's convenient, but it's a hidden setting that a later command (`kubectl delete pods --all`) silently relies on.
- Step 8 instead adds a *separate* context, `lab-labels`, pointing at the same cluster with a default namespace. The labs otherwise always pass `-n` explicitly, so a command never depends on hidden state.

## 7. What each step shows

| Step | What happens | What to look for |
|------|--------------|------------------|
| 2 | Two namespaces, labeled `lab=labels-namespaces` and `env=dev`/`prod` | Namespaces carry labels too; `get namespaces -l lab=labels-namespaces` (section 5) |
| 3 | Four pods in dev, one in prod (pause image: only the labels matter) | `--show-labels` versus `-L app,tier,version` as columns (section 2) |
| 4 | Every selector form | `version` (exists) versus `!version` (missing: only `lab-db`); `notin` also matching pods without the key (section 3) |
| 5 | Relabel the canary | `label` refuses to change a value without `--overwrite`; the canary leaves the `version=v2` selection at once; `key-` removes a label |
| 6 | Annotations | They appear in `describe`, but `-l` can't use them; kubectl's own `last-applied-configuration` (section 4) |
| 7 | Two `lab-web` pods | Same name, two namespaces; nothing in `default`; `-A -l app=web` finds both; the cluster-scoped kinds (section 5) |
| 8 | The context `lab-labels` | Commands without `-n` land in `lab-labels-dev` (section 6) |
| 9 | `delete pods -l tier=backend` | Two pods gone in one command; the frontends and prod untouched |

## 8. Common misconceptions

| Belief | Reality |
|--------|---------|
| "Labels mean something to Kubernetes" | Only what selectors make of them. `app` isn't special; it's a convention |
| "`app!=web` only matches pods with another `app`" | It also matches pods with no `app` label at all |
| "A selector can say OR" | Commas are AND. `in (a,b)` is OR over the values of *one* key |
| "Namespaces isolate traffic" | They don't. Use NetworkPolicy |
| "Deleting a namespace is like deleting a folder of files" | It deletes every object inside, including what controllers manage, and it can hang on finalizers (markers that keep an object until some clean-up is done, lab 4) |
| "Annotations are just comments" | Many tools read them as configuration |

## 9. Check yourself

1. Write a selector for "frontend pods that are not version v1".
2. Which pods match `app!=api` in this lab's dev namespace?
3. A Service in `lab-labels-dev` has the selector `app: web`. A pod with `app: web` runs in `lab-labels-prod`. Does the Service send it traffic?
4. You want to record the git commit each pod was built from, and later find all pods from one commit. Label or annotation?
5. `kubectl get pods` returns "No resources found" but you know pods are running. What's the likely reason?

<details>
<summary>Answers</summary>

1. `tier=frontend,version!=v1`, or `tier=frontend,version notin (v1)`. Both also match frontends with no `version` label.
2. `lab-web`, `lab-web-canary` and `lab-db`: every pod whose `app` isn't `api`. (`lab-db` has an `app` label too; a pod with none would match as well.)
3. No. A Service only selects pods in its own namespace.
4. If you need to *find* pods by commit, a label (a short hash fits in 63 characters). If you only need to *read* it, an annotation (it can hold a full URL).
5. The pods are in another namespace than the context's default. Try `-n <namespace>` or `-A`.

</details>

## Further reading

- [Labels and selectors](https://kubernetes.io/docs/concepts/overview/working-with-objects/labels/)
- [Recommended labels](https://kubernetes.io/docs/concepts/overview/working-with-objects/common-labels/)
- [Annotations](https://kubernetes.io/docs/concepts/overview/working-with-objects/annotations/)
- [Namespaces](https://kubernetes.io/docs/concepts/overview/working-with-objects/namespaces/)
