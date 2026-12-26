# Lesson: ReplicaSets

Read this before running the lab. It assumes the [foundations](../FOUNDATIONS.md), especially section 4 (the reconcile loop) and section 5 (labels), and [lab 2's lesson](../pods/LESSON.md) (a bare pod is never replaced). This is the lab where the reconcile loop stops being a diagram and becomes something you watch. The [README](README.md)'s Key concepts are the short reference for later.

**In short:** a ReplicaSet keeps a set number of identical pods running. Its controller counts the pods that match its label selector, creates new ones from its template when there are too few and deletes some when there are too many. It replaces pods, it never repairs them. Owner references record which pods it's responsible for, so deleting it can delete them too (garbage collection), and finalizers can hold an object back until some clean-up is done.

## 1. The problem

Lab 2 ended with a pod that, once deleted, stayed gone. The same happens when a node dies or a pod is evicted (removed by its node to free memory or disk). For a web server that's unacceptable. You want to say "**there should always be three of these**", and have something keep it true:

- a pod is deleted or crashes beyond repair: make a new one;
- a node disappears: make new ones elsewhere;
- you want five: make two more; you want two: remove some;
- and do all of that without you watching.

That something is a **ReplicaSet**, the simplest controller in Kubernetes, and a template for how every other one works.

## 2. The mental model

A ReplicaSet is three fields, and a controller that acts on them:

```yaml
spec:
  replicas: 3                  # HOW MANY
  selector:                    # WHICH pods count
    matchLabels: {app: lab-web}
  template:                    # WHAT a new pod looks like
    metadata:
      labels: {app: lab-web}   # must match the selector
    spec:
      containers: [...]
```

The ReplicaSet controller (in kube-controller-manager) runs this loop for every ReplicaSet:

```
        +----------------------------------------------------------+
        |  count = pods that match the selector, are not being     |
        |          deleted and have not finished                   |
        v                                                          |
   count < replicas  -->  create (replicas - count) pods from the template
   count > replicas  -->  delete (count - replicas) pods, least useful first
   count = replicas  -->  nothing to do                            |
        |                                                          |
        +----- woken up by any change to a matching pod, or to ----+
               the ReplicaSet itself (it WATCHES, it doesn't poll)
```

Three properties of this loop explain everything in the lab:

- **It counts by selector, not by memory.** The controller doesn't remember "I made pods A, B and C". Every time, it asks "which pods match my selector right now?" So a pod it didn't create can be counted (adoption), and a pod it did create can stop counting (release).
- **It's level-triggered** ([foundations section 4](../FOUNDATIONS.md#4-the-reconcile-loop)). If the controller manager restarts and misses ten events, the next pass still sees "2 where 3 are wanted" and fixes it.
- **It replaces, it never repairs.** A deleted pod isn't brought back. A *new* pod with a new name, a new IP and possibly a new node takes its place. Pods managed by a controller are cattle, not pets: interchangeable copies, replaced rather than nursed back to health.

## 3. Ownership: who manages which pod

Selection decides what *counts*. Ownership records who's *responsible*. Every pod a ReplicaSet manages carries an owner reference:

```yaml
metadata:
  name: lab-web-x7k2p
  labels: {app: lab-web}
  ownerReferences:
    - apiVersion: apps/v1
      kind: ReplicaSet
      name: lab-web
      uid: 4f0c...e91          # the owner's UID, not just its name
      controller: true         # THE managing controller (at most one per object)
      blockOwnerDeletion: true
```

- **The UID makes it exact.** A UID is a unique ID the API server gives every object when it's created, and never reuses. Delete the ReplicaSet and create a new one with the same name: it has a new UID, so it's a different owner.
- **`controller: true` means "this one manages it".** An object can have several owners but only one controller. That stops two controllers from fighting over one pod.

How ownership and selection interact:

| Situation | What the controller does | Step |
|-----------|--------------------------|------|
| A matching pod has no controller owner | **Adopts** it: adds itself as owner, then counts it | 8 |
| A pod it owns no longer matches the selector (relabelled) | **Releases** it: removes its owner reference. The pod keeps running, bare | 7 |
| Too many after adopting | Deletes the extras, possibly the one it just adopted | 8 |

Release is a useful trick: relabel a misbehaving pod to take it out of the ReplicaSet (and out of its Service, lab 6), and debug it while a replacement keeps capacity up. Adoption is a trap: **two controllers, or a controller and your own pods, must never share a selector**, or they'll adopt and delete each other's pods.

### The template must match the selector

The API refuses a ReplicaSet whose template labels don't match its selector, because it would create pods that it then wouldn't count, forever. In `apps/v1` the selector is also **immutable**: changing which pods count would orphan or steal pods, so you have to delete and recreate.

## 4. Scaling, and which pods go first

`kubectl scale replicaset lab-web --replicas=5` changes `spec.replicas`, and the loop does the rest. On a scale-down, the controller ranks pods and deletes the least valuable first:

1. pods not yet scheduled to a node;
2. pods that are pending or not ready;
3. pods on nodes that run more of this ReplicaSet's pods (to keep the spread);
4. the most recently started (a new pod has warmed up less, and is more likely to be broken).

`kubectl scale` is an **imperative** change to desired state. The next `kubectl apply -f replicaset.yaml` sets `replicas` back to the file's 3, because the file is the desired state. When a HorizontalPodAutoscaler (a controller that changes the replica count based on CPU use, lab 17) owns the replica count, leave `replicas` out of the file so the two don't fight.

## 5. Deleting owners: garbage collection

When an owner is deleted, what happens to the objects it owns? The **garbage collector**, another controller in kube-controller-manager, follows owner references. `kubectl delete --cascade=` picks the mode:

| `--cascade=` | Order | Result |
|--------------|-------|--------|
| `background` (default) | the owner is deleted at once; the collector then deletes the dependents | ReplicaSet gone first, pods follow within seconds |
| `foreground` | the owner stays (with a `foregroundDeletion` finalizer, section 6) until every dependent with `blockOwnerDeletion` is gone | pods gone first, ReplicaSet last; useful when "the owner is gone" must mean "everything is gone" |
| `orphan` | only the owner is deleted, and the dependents' owner references are removed | pods keep running as bare pods |

Orphaning is how you replace a controller without touching its pods. Step 9 deletes the ReplicaSet with `orphan`, applies it again (a new UID), and the new ReplicaSet **adopts** the same running pods instead of creating new ones.

The same mechanism cleans up everywhere: deleting a Deployment deletes its ReplicaSets, which delete their pods; deleting a namespace deletes everything in it; an operator's objects (an operator is a controller you install to manage your own kinds of object) carry owner references to its custom resource (lab 23).

## 6. Finalizers: "wait, I need to clean up first"

Sometimes an object must not disappear until someone has done some work: a volume still mounted, a cloud load balancer still to delete, a backup still to take. **Finalizers** handle that:

```
kubectl delete pod lab-debug           (pod has finalizers: [lab.example.com/hold])
   -> API server does NOT remove it
      sets metadata.deletionTimestamp           -> STATUS shows Terminating
   -> whoever owns the finalizer does its clean-up, then removes its key
   -> finalizers list empty -> API server removes the object
```

- A finalizer is just a string in `metadata.finalizers`. Kubernetes doesn't know what it means; a controller watching for `deletionTimestamp` does.
- Built-in examples: `kubernetes.io/pvc-protection` (a claim, a pod's request for storage, lab 12, isn't deleted while in use), `foregroundDeletion` (section 5), and namespace finalizers.
- **The classic stuck state:** the controller that should remove a finalizer is gone (uninstalled, crashed), so the object stays `Terminating` forever, and so does its namespace. Removing the finalizer by hand (`kubectl patch ... -p '{"metadata":{"finalizers":null}}'`) unblocks it, but skips whatever clean-up it guarded. Lab 22's case 5 and lab 23's operator both come back to this.

Step 10 uses a made-up finalizer that no controller owns, so you play the controller and remove it yourself.

## 7. Why you'll rarely create a ReplicaSet

A ReplicaSet keeps N copies of **one** template. Change the template (a new image) and **existing pods are not touched**: only pods created from then on use the new template. There's no rollout, no history and no rollback.

The Deployment (lab 5) adds exactly that by managing ReplicaSets: one per template version, scaling the new one up and the old one down. So in practice you write Deployments, and ReplicaSets are what you see underneath (`kubectl get rs`). Everything in this lab — counting by selector, owner references, garbage collection — is what makes Deployments work.

## 8. What each step shows

| Step | What happens | What to look for |
|------|--------------|------------------|
| 3 | ReplicaSet `lab-web` with 3 replicas | `DESIRED 3 CURRENT 3 READY 3`; pod names = ReplicaSet name + random suffix, spread over both workers (section 2) |
| 4 | Owner references | The pod's `ownerReferences.uid` equals the ReplicaSet's `metadata.uid`; `controller: true` (section 3) |
| 5 | One pod deleted | A *new* name appears within seconds; the ReplicaSet's events say `SuccessfulCreate` (section 2) |
| 6 | Scale to 5, to 2, then `apply` | Pods appear and go; `apply` restores 3 (section 4) |
| 7 | One pod relabelled `app=lab-debug` | It keeps running with **no** owner reference; a replacement makes 3 again (section 3) |
| 8 | Bare pod `lab-stray` with `app=lab-web` | It gains an owner reference; one pod is deleted to get back to 3 (section 3) |
| 9 | Delete with `orphan`, re-apply, delete with `foreground` | Pods survive the first delete and are adopted by the new UID; `foreground` removes them before the ReplicaSet; `lab-debug` survives everything (section 5) |
| 10 | Delete the finalized pod | `Terminating` with a `deletionTimestamp` until you remove the finalizer (section 6) |

## 9. Common misconceptions

| Belief | Reality |
|--------|---------|
| "The ReplicaSet restarts the deleted pod" | It creates a new pod. Restarting containers in place is kubelet's job (lab 2) |
| "A ReplicaSet keeps a list of its pods" | It counts whatever matches its selector, every time |
| "Changing the template updates the pods" | Only new pods use it. Deployments do the rollout (lab 5) |
| "Deleting a ReplicaSet always deletes its pods" | Not with `--cascade=orphan` |
| "Owner and selector are the same thing" | Selection decides what counts; owner references record who's responsible and drive garbage collection |
| "`Terminating` forever means the pod is stuck in the kernel" | Usually a finalizer nobody removes |

## 10. Check yourself

1. You delete two of three pods at once. How many pods exist ten seconds later, and what are they called?
2. You create a bare pod with `app=lab-web` while the ReplicaSet already has 3 pods. What happens?
3. Why is the pod you relabelled in Step 7 still running, and why does nothing replace it when it dies?
4. You change the image in `replicaset.yaml` and apply it. What do the running pods run? What would a Deployment do instead?
5. A namespace has been `Terminating` for an hour. What do you look for?

<details>
<summary>Answers</summary>

1. Three: the survivor and two new pods with new random suffixes.
2. The ReplicaSet adopts it, now counts 4, and deletes one pod to get back to 3. That can be the pod you just made.
3. Relabelling released it: it lost its owner reference, so it's a bare pod. Nobody manages it, and nothing will replace it.
4. Still the old image: the ReplicaSet only uses the template for new pods. A Deployment would create a new ReplicaSet for the new template and roll the pods over.
5. Objects inside it with finalizers (`kubectl get <kind> -n <ns> -o jsonpath='{..finalizers}'`), and the namespace's own status conditions, which name what's blocking it.

</details>

## Further reading

- [ReplicaSet](https://kubernetes.io/docs/concepts/workloads/controllers/replicaset/)
- [Owners and dependents](https://kubernetes.io/docs/concepts/overview/working-with-objects/owners-dependents/)
- [Garbage collection](https://kubernetes.io/docs/concepts/architecture/garbage-collection/)
- [Finalizers](https://kubernetes.io/docs/concepts/overview/working-with-objects/finalizers/)
