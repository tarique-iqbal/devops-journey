"""lab-website-operator: turns each Website (lab.example.com/v1alpha1) into a ConfigMap with its
page, an nginx Deployment and a Service, and reports back in the Website's status.

The shape of every Kubernetes controller, in the standard library only:
  - watches: list, then watch, the Websites and the Deployments this operator owns; every
    change puts the Website's name on a work queue (and a relist every RESYNC_SECONDS queues
    everything again, so nothing is missed for long);
  - a work queue: one name at most once in the queue, one worker, so a Website is never
    reconciled twice at the same time;
  - reconcile(name): read the current state, compare it with the desired state, and act. It
    doesn't care what changed or how many events it missed (level-triggered), so running it
    again is always safe. The owned objects are written with server-side apply, which creates
    or updates them and takes back any field someone else changed.
Real operators are written the same way, usually in Go with controller-runtime (kubebuilder,
Operator SDK), which adds caches, rate limits, leader election and metrics: go/ is this operator
written that way ('./run.sh --go').
"""
import hashlib
import html
import json
import os
import queue
import ssl
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

SA = "/var/run/secrets/kubernetes.io/serviceaccount"
API = "https://kubernetes.default.svc"
NS = open(f"{SA}/namespace").read().strip()      # watches only its own namespace
MANAGER = "lab-website-operator"                 # field manager and managed-by label
FINALIZER = "lab.example.com/goodbye"
IMAGE = os.environ.get("WEB_IMAGE", "nginx:1.27-alpine")
RESYNC = int(os.environ.get("RESYNC_SECONDS", "60"))
COLORS = {"teal": "#0f766e", "orange": "#c2410c", "purple": "#7e22ce"}

WEBSITES = f"/apis/lab.example.com/v1alpha1/namespaces/{NS}/websites"
DEPLOYMENTS = f"/apis/apps/v1/namespaces/{NS}/deployments"
SERVICES = f"/api/v1/namespaces/{NS}/services"
CONFIGMAPS = f"/api/v1/namespaces/{NS}/configmaps"
EVENTS = f"/api/v1/namespaces/{NS}/events"
CONTEXT = ssl.create_default_context(cafile=f"{SA}/ca.crt")


def log(message):
    print(time.strftime("%H:%M:%S"), message, flush=True)


def now():
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


def request(method, path, body=None, content_type="application/json", timeout=30):
    """Call the API server with the pod's ServiceAccount token; the token file is read each
    time because the kubelet rotates it. Returns the HTTP response, still open."""
    token = open(f"{SA}/token").read().strip()
    data = None if body is None else json.dumps(body).encode()
    headers = {"Authorization": f"Bearer {token}", "Accept": "application/json",
               "Content-Type": content_type}
    req = urllib.request.Request(API + path, data=data, method=method, headers=headers)
    return urllib.request.urlopen(req, context=CONTEXT, timeout=timeout)


def call(method, path, body=None, content_type="application/json"):
    """request() for one JSON answer: returns (status code, parsed body)."""
    try:
        with request(method, path, body, content_type) as response:
            return response.status, json.loads(response.read() or b"{}")
    except urllib.error.HTTPError as error:
        raw = error.read()
        try:
            return error.code, json.loads(raw or b"{}")
        except ValueError:
            return error.code, {"message": raw.decode(errors="replace")}


def must(status, answer, what):
    if status >= 300:
        raise RuntimeError(f"{what}: HTTP {status}: {answer.get('message', answer)}")
    return answer


def apply(collection, obj):
    """Server-side apply: create or update obj, owning the fields it sets (force takes back
    fields another manager, such as kubectl, has changed since)."""
    name = obj["metadata"]["name"]
    query = urllib.parse.urlencode({"fieldManager": MANAGER, "force": "true"})
    status, answer = call("PATCH", f"{collection}/{name}?{query}", obj, "application/apply-patch+yaml")
    must(status, answer, f"apply {obj['kind']} {name}")


def event(website, reason, message):
    """Record an Event on the Website, for 'kubectl describe website' and 'kubectl events'."""
    meta = website["metadata"]
    body = {
        "metadata": {"generateName": f"{meta['name']}.", "namespace": NS},
        "involvedObject": {"apiVersion": website["apiVersion"], "kind": "Website",
                           "name": meta["name"], "namespace": NS, "uid": meta["uid"]},
        "reason": reason, "message": message, "type": "Normal",
        "source": {"component": MANAGER},
        "firstTimestamp": now(), "lastTimestamp": now(), "count": 1,
    }
    call("POST", EVENTS, body)


# ---- The work queue ----

work = queue.Queue()
queued = set()
queued_lock = threading.Lock()


def enqueue(name):
    if not name:
        return
    with queued_lock:
        if name in queued:
            return
        queued.add(name)
    work.put(name)


def watch(collection, selector, website_of):
    """List, queue every item, then watch from the list's resourceVersion until the watch
    times out (RESYNC seconds) or fails, and start again."""
    query = {"labelSelector": selector} if selector else {}
    while True:
        try:
            status, listing = call("GET", f"{collection}?{urllib.parse.urlencode(query)}")
            must(status, listing, f"list {collection}")
            for item in listing["items"]:
                enqueue(website_of(item))
            params = dict(query, watch="1", timeoutSeconds=str(RESYNC),
                          resourceVersion=listing["metadata"]["resourceVersion"])
            with request("GET", f"{collection}?{urllib.parse.urlencode(params)}", timeout=RESYNC + 30) as stream:
                for line in stream:
                    change = json.loads(line)
                    if change["type"] == "ERROR":      # e.g. 410 Gone: the resourceVersion is too old
                        break
                    enqueue(website_of(change["object"]))
        except Exception as error:                     # noqa: BLE001 - keep watching whatever happens
            log(f"watch {collection.rsplit('/', 1)[-1]}: {error}; retrying in 5 s")
            time.sleep(5)


# ---- Reconcile ----

def page(spec):
    title, message = html.escape(spec["title"]), html.escape(spec.get("message", ""))
    color = COLORS.get(spec.get("color", "teal"), COLORS["teal"])
    return (f"<!DOCTYPE html>\n<html><head><meta charset=\"utf-8\"><title>{title}</title></head>\n"
            f"<body style=\"background:{color};color:white;font-family:sans-serif;padding:2em\">\n"
            f"<h1>{title}</h1>\n<p>{message}</p>\n<p><small>Made by {MANAGER}</small></p>\n</body></html>\n")


def desired_objects(website):
    """The ConfigMap, Deployment and Service a Website should have. Each carries an
    ownerReference to the Website, so deleting the Website deletes them (garbage collection)."""
    meta, spec = website["metadata"], website["spec"]
    name = meta["name"]
    owner = {"apiVersion": website["apiVersion"], "kind": "Website", "name": name,
             "uid": meta["uid"], "controller": True, "blockOwnerDeletion": True}
    labels = {"app.kubernetes.io/name": "website", "app.kubernetes.io/instance": name,
              "app.kubernetes.io/managed-by": MANAGER, "lab.example.com/website": name}
    selector = {"lab.example.com/website": name}

    def metadata(object_name):
        return {"name": object_name, "namespace": NS, "labels": labels, "ownerReferences": [owner]}

    content = page(spec)
    checksum = hashlib.sha256(content.encode()).hexdigest()[:12]
    configmap = {"apiVersion": "v1", "kind": "ConfigMap", "metadata": metadata(f"{name}-page"),
                 "data": {"index.html": content}}
    deployment = {
        "apiVersion": "apps/v1", "kind": "Deployment", "metadata": metadata(name),
        "spec": {
            "replicas": spec.get("replicas", 1),
            "selector": {"matchLabels": selector},
            "template": {
                # The checksum changes with the page, so a new page rolls the pods.
                "metadata": {"labels": labels, "annotations": {"lab.example.com/page-checksum": checksum}},
                "spec": {
                    "containers": [{
                        "name": "nginx", "image": IMAGE,
                        "ports": [{"name": "http", "containerPort": 80}],
                        "readinessProbe": {"httpGet": {"path": "/", "port": "http"}},
                        "resources": {"requests": {"cpu": "10m", "memory": "16Mi"},
                                      "limits": {"memory": "64Mi"}},
                        "volumeMounts": [{"name": "page", "mountPath": "/usr/share/nginx/html"}],
                    }],
                    "volumes": [{"name": "page", "configMap": {"name": f"{name}-page"}}],
                },
            },
        },
    }
    service = {"apiVersion": "v1", "kind": "Service", "metadata": metadata(name),
               "spec": {"selector": selector, "ports": [{"name": "http", "port": 80, "targetPort": "http"}]}}
    return configmap, deployment, service


def reconcile(name):
    status, website = call("GET", f"{WEBSITES}/{name}")
    if status == 404:
        log(f"{name}: gone (its objects are deleted by the garbage collector)")
        return
    must(status, website, f"get Website {name}")
    meta = website["metadata"]
    finalizers = meta.get("finalizers", [])

    # Being deleted: do the cleanup the finalizer stands for, then remove it so the API server
    # can delete the object. (A real operator would remove something outside the cluster here:
    # a DNS record, a bucket, a database.)
    if meta.get("deletionTimestamp"):
        if FINALIZER in finalizers:
            log(f"{name}: being deleted; cleaning up, then removing the finalizer {FINALIZER}")
            patch = {"metadata": {"finalizers": [f for f in finalizers if f != FINALIZER],
                                  "resourceVersion": meta["resourceVersion"]}}
            must(*call("PATCH", f"{WEBSITES}/{name}", patch, "application/merge-patch+json"),
                 f"remove the finalizer of {name}")
        return

    # First sight: add the finalizer, so a deletion waits for the cleanup above.
    if FINALIZER not in finalizers:
        patch = {"metadata": {"finalizers": finalizers + [FINALIZER],
                              "resourceVersion": meta["resourceVersion"]}}
        must(*call("PATCH", f"{WEBSITES}/{name}", patch, "application/merge-patch+json"),
             f"add the finalizer to {name}")
        event(website, "Adopted", f"{MANAGER} manages this website")
        log(f"{name}: new; finalizer added")
        return       # the patch is a change too: the watch queues the Website again

    # Make the owned objects match the spec.
    for collection, obj in zip((CONFIGMAPS, DEPLOYMENTS, SERVICES), desired_objects(website)):
        apply(collection, obj)

    # Report what is running, but write the status only when it changed: every write is an
    # event on the Website, and writing it each time would make the operator wake itself up.
    deployment = must(*call("GET", f"{DEPLOYMENTS}/{name}"), f"get Deployment {name}")
    want = website["spec"].get("replicas", 1)
    ready = deployment.get("status", {}).get("readyReplicas", 0)
    old = website.get("status", {})
    ready_now = "True" if ready == want else "False"
    old_condition = next((c for c in old.get("conditions", []) if c["type"] == "Ready"), {})
    condition = {
        "type": "Ready", "status": ready_now,
        "reason": "AllReplicasReady" if ready_now == "True" else "Progressing",
        "message": f"{ready} of {want} pods ready",
        "lastTransitionTime": old_condition.get("lastTransitionTime", now())
        if old_condition.get("status") == ready_now else now(),
    }
    new = {
        "replicas": deployment.get("status", {}).get("replicas", 0),
        "readyReplicas": ready,
        "selector": f"lab.example.com/website={name}",
        "url": f"http://{name}.{NS}.svc.cluster.local",
        "observedGeneration": meta["generation"],
        "conditions": [condition],
    }
    if new != old:
        must(*call("PATCH", f"{WEBSITES}/{name}/status", {"status": new}, "application/merge-patch+json"),
             f"update the status of {name}")
        log(f"{name}: generation {meta['generation']}, {ready}/{want} ready")
        if old_condition.get("status") != ready_now:
            event(website, "Ready" if ready_now == "True" else "Progressing", condition["message"])


def worker():
    while True:
        name = work.get()
        with queued_lock:
            queued.discard(name)
        try:
            reconcile(name)
        except Exception as error:                     # noqa: BLE001 - retry, never crash
            log(f"{name}: {error}; retrying in 5 s")
            threading.Timer(5, enqueue, [name]).start()


def main():
    log(f"{MANAGER} starting in namespace {NS} (resync every {RESYNC} s)")
    threading.Thread(target=watch, daemon=True,
                     args=(WEBSITES, None, lambda w: w["metadata"]["name"])).start()
    threading.Thread(target=watch, daemon=True,
                     args=(DEPLOYMENTS, f"app.kubernetes.io/managed-by={MANAGER}",
                           lambda d: d["metadata"].get("labels", {}).get("lab.example.com/website"))).start()
    worker()


if __name__ == "__main__":
    main()
