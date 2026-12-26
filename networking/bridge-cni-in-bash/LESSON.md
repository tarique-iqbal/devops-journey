# Lesson: A CNI plugin in bash

Read this before running the lab. It assumes the [networking foundations](../FOUNDATIONS.md), especially section 2 ([namespaces and interfaces](../FOUNDATIONS.md#2-a-network-stack-and-namespaces-that-copy-it)) and the [packet walk](../FOUNDATIONS.md#one-packet-end-to-end), and the [NAT lesson](../iptables-nat-masquerade/LESSON.md), whose rules `cni.sh` adds in code. The [README](README.md)'s Key concepts are the short reference for later.

**In short:** a CNI plugin is the program a container runtime calls to give a new container its network, and to take it away again. `cni.sh` does it with the commands from labs 2 to 6: a shared bridge, forwarding and NAT set up once, then for each container a veth pair, an address from a simple allocation file, a route and DNS. `del` removes only what its `add` created, and must succeed even when parts are already gone, because cleanup often happens after something broke.

## 1. The problem

Labs 2 to 6 connected two namespaces to the internet with about twenty commands, typed in the right order. A container platform does this for every container it starts, hundreds of times a day, and undoes it for every container it stops. It has to:

- give each container a unique address, and take it back afterwards;
- set up the shared parts (bridge, forwarding, NAT) once, not once per container;
- survive being asked twice, being interrupted halfway, or two containers starting at the same moment;
- leave nothing behind when a container goes away.

Doing this inside the runtime (the program that creates and starts containers) would tie every runtime to one kind of network. **CNI** (Container Network Interface) splits the job: the runtime creates the namespace and calls a **plugin** to network it. `cni.sh` is such a plugin (a separate program the runtime calls), in bash, doing what the lab 4 bridge and the lab 6 NAT did by hand.

## 2. The mental model: the runtime owns the namespace, the plugin owns the wiring

```
 kubelet: "start pod web"
    │ CRI
    ▼
 container runtime (containerd)
    1. create a network namespace      /var/run/netns/cni-1f2e...   (held by the pod's pause container)
    2. call the plugin:  ADD  container=abc123  netns=<path>  ifname=eth0  + network config
    │                                              │
    │                                              ▼
    │                                   CNI plugin (bridge, ptp, Calico, Cilium ... or cni.sh)
    │                                     host setup if missing: bridge, ip_forward, NAT
    │                                     IPAM: pick an address
    │                                     veth pair: eth0 inside, peer on the bridge
    │                                     address, route inside the namespace
    │                                   ◀ result: "eth0 has 10.200.0.11/24, gateway 10.200.0.1"
    3. start the containers in that namespace; report the IP (it becomes the pod's IP)
    ...
 pod deleted → runtime calls DEL with the same container, netns and ifname → plugin undoes its part
            → runtime deletes the namespace
```

The names in the diagram, from the top: a **pod** is Kubernetes' unit of one or more containers that share a network; the **kubelet** is the Kubernetes agent on each machine (node) that starts pods; **CRI** (Container Runtime Interface) is how the kubelet talks to the runtime; **containerd** is the runtime in `lab-k8s`; the **pause container** is a tiny container that does nothing but keep the pod's namespace alive; **IPAM** is address management (section 6); and `bridge`, `ptp`, Calico and Cilium are real plugins (section 8). Without the Kubernetes labs behind you, read it as "a program asks the runtime to start a container, and the runtime asks the plugin to network it".

The split matters:

| The runtime | The plugin |
|-------------|------------|
| Creates and deletes the namespace | Never creates the namespace (`cni.sh` does when it's missing, so you can use it by hand; real plugins don't) |
| Decides when: ADD at start, DEL at stop | Decides how: which devices, addresses, routes and rules |
| Picks the interface name (`eth0`) | Creates the interface with that name |
| Stores the result (the pod IP) | Owns the address allocation |

That's also why a pod's containers share one IP: the namespace belongs to the pod (its sandbox: the environment the runtime builds before any of the pod's containers start), and every container joins it.

## 3. The contract

A real CNI plugin is an executable in `/opt/cni/bin/`, chosen by a config file in `/etc/cni/net.d/`. The runtime runs it with the inputs below: environment variables (named `CNI_...`), and the network's settings as JSON on stdin (the program's standard input); the plugin answers in JSON on stdout (its standard output). The spec, short for specification, is the document that defines all this:

| Input or output | Real CNI | `cni.sh` |
|-----------------|----------|----------|
| Operation | `CNI_COMMAND`: `ADD`, `DEL`, `CHECK` (is the network still as ADD left it?), `VERSION` (which spec versions do you support?); spec 1.1 adds `GC` (garbage collection: clean up leftovers) and `STATUS` (are you ready?) | First argument: `add`, `del` (plus `list`, `reset` for you) |
| Which container | `CNI_CONTAINERID` | `<name>` |
| Which namespace | `CNI_NETNS`: a path, such as `/var/run/netns/cni-...` or `/proc/<pid>/ns/net` | `<netns>`: a name under `/run/netns` |
| Interface name | `CNI_IFNAME` | Always `eth0` |
| Network settings | JSON on stdin: network name, plugin type, bridge name, subnet, IPAM plugin | Variables at the top of the script |
| Result | JSON on stdout: interfaces, IPs with gateway, routes, DNS | One text line: `attached: <netns> <name> ip=... gateway=...` |
| Error | JSON with a code and message, non-zero exit | A message on stderr, non-zero exit |

A real bridge plugin's config says in data what `cni.sh` says in variables:

```json
{
  "cniVersion": "1.0.0",
  "name": "labnet",
  "type": "bridge",
  "bridge": "lab-br0",
  "isGateway": true,
  "ipMasq": true,
  "ipam": { "type": "host-local", "subnet": "10.200.0.0/24", "routes": [{ "dst": "0.0.0.0/0" }] }
}
```

`isGateway` puts the gateway address on the bridge, `ipMasq` adds the MASQUERADE, and IPAM is a second plugin the bridge plugin calls in turn.

## 4. Reading `cni.sh add` as the earlier labs

| `cni.sh add` does | Command | From |
|-------------------|---------|------|
| Create the bridge, give it the gateway address | `ip link add lab-br0 type bridge`, `ip addr add 10.200.0.1/24 dev lab-br0` | Labs 4, 6 |
| Turn on forwarding (original saved) | `sysctl -w net.ipv4.ip_forward=1` | Labs 5, 6 |
| Accept forwarded traffic, masquerade | The three `iptables` rules | Lab 6 |
| Create the namespace if missing | `ip netns add` | Lab 2 |
| Allocate an address | Lowest free line in `.cni-state/allocations` | New: IPAM (section 6) |
| Veth pair, far end straight into the namespace as `eth0` | `ip link add lab-h-web type veth peer name eth0 netns lab-web` | Lab 3 |
| Plug the near end into the bridge | `ip link set lab-h-web master lab-br0 up` | Lab 4 |
| Address, `eth0` and `lo` up, default route | `ip addr add`, `ip link set ... up`, `ip route add default via 10.200.0.1` | Labs 3, 6 |
| DNS | `/etc/netns/lab-web/resolv.conf` | Lab 6 |

Two details worth noticing. Creating the peer **directly inside the namespace** means `eth0` never exists on the host, where it would clash with the host's own `eth0`, and every container can have an `eth0`. And the host end gets a unique name (`lab-h-<name>`, at most 15 characters, the kernel's limit for interface names), because all host ends share one namespace.

## 5. Shared state and per-attachment state

The most important design decision in the plugin is who owns what:

```
 shared (created by the first add, kept by every del, removed only by reset)
   lab-br0 + 10.200.0.1/24     ip_forward=1     FORWARD x2 + MASQUERADE

 per attachment (created by its add, removed by its del)
   lab-h-<name> ↔ eth0 (veth)    its address in the table    /etc/netns/<netns>/resolv.conf
   the namespace, only if add created it (column 4 of the table)
```

- **`add` creates shared state only if it's missing.** Every check is "exists already? skip": `iptables -C` before `-I`, the bridge and address tested first, `ip_forward` saved only the first time.
- **`del` never touches shared state.** Other containers still use the bridge. Deleting the host end of the veth pair deletes `eth0` too (a veth pair lives and dies together), so `del` doesn't need to enter the namespace at all.
- **`reset` is not part of CNI.** It's the lab's equivalent of uninstalling the network. In Kubernetes the bridge and rules stay as long as the node runs that network plugin.

## 6. IPAM: handing out addresses

IPAM (IP address management) means: never give one address to two containers, and get addresses back when containers go. `cni.sh` keeps a plain file:

```
 .cni-state/allocations           netns    name  ip           created-by-cni
                                  lab-web  web   10.200.0.11  1
                                  lab-db   db    10.200.0.12  1
```

- **Allocate:** the lowest address from `.11` to `.254` that isn't in the file. After a `del`, the freed address is the next one handed out.
- **Release:** delete the line.
- **Lock:** allocating means read the file, pick, append. Two `add` commands running at once could both pick `.13`. `flock` (a command that holds a lock on a file while it runs) on `.cni-state/lock` makes every command wait for the previous one: the same approach as the real `host-local` IPAM plugin, which keeps one file per allocated address under `/var/lib/cni/networks/<network>/` and locks the directory.

The failure every IPAM has: **a leaked address.** If `del` never runs (a node, one machine in the cluster, crashed, or the runtime lost track), the address stays taken. With enough leaks the range fills up, and new pods fail with "no IP addresses available in range". The fix is cleanup of allocations whose containers no longer exist, which is what spec 1.1's `GC` is for.

## 7. Idempotency and partial failure

An operation is **idempotent** when doing it twice has the same effect as doing it once. Runtimes retry, so a plugin must cope with being asked again:

| Situation | `cni.sh` | The CNI rule |
|-----------|----------|--------------|
| `add` for an attachment that exists | Reports it, changes nothing | The spec says a runtime must not call ADD twice for the same container and interface without a DEL in between; `cni.sh` tolerates it anyway, for your convenience |
| `del` for something already gone | Skips each missing part, succeeds | DEL must succeed even if resources are missing |
| `del` for something never added | "nothing recorded", succeeds | Same |
| `add` interrupted after the veth pair, before the table line | The next `add` finds `lab-h-<name>` with no allocation and stops; `del` then removes the link (a namespace it created stays, since nothing recorded that it did) | A plugin should clean up after its own failed ADD, and runtimes typically call DEL after one too |

The lenient `del` is the key rule. Teardown runs in messy situations (half-created pods, crashed nodes), and a DEL that fails on "not found" would leave pods stuck terminating (being deleted) forever.

## 8. From `cni.sh` to real networks

| Plugin | How pods are connected | Cross-node |
|--------|------------------------|------------|
| `cni.sh`, CNI `bridge` | veth pairs on one bridge per host, gateway on the bridge | Not handled: one host only |
| kindnet in `lab-k8s` | The `ptp` (point-to-point) plugin: a veth pair per pod and a route per pod on the node, no bridge (Kubernetes lab 9) | kindnet's daemon (a program that keeps running in the background) adds a route per node to each other node's pod range |
| Flannel (VXLAN mode) | A bridge per node | VXLAN overlay between nodes (lab 9 here) |
| Calico, Cilium | Routes or eBPF (small programs loaded into the kernel that handle packets) instead of a bridge | BGP (the protocol routers use to tell each other their routes), overlays or eBPF |

Every one still does the steps of section 4: an interface in the namespace, an address from IPAM, routes, and usually masquerading for traffic leaving the cluster. They differ in how packets get between nodes. Inside a kind node (kind runs each Kubernetes node as a Docker container), `docker exec lab-k8s-worker ls /etc/cni/net.d /opt/cni/bin` shows the config and plugins, and `docker exec lab-k8s-worker ip netns` shows the `cni-...` namespaces containerd created.

Docker builds the same pieces (`docker0`, its bridge, plus veth pairs and MASQUERADE) through its own network library, not CNI.

## 9. What each step shows

| Step | What happens | What to look for |
|------|--------------|------------------|
| 1 | Tools, `cni.sh help`, `ip_forward` | The naming rules that keep the plugin inside `lab-` names |
| 2 | First `add` | Host setup first, then the per-attachment commands in the order of section 4 |
| 3 | Second `add`, then the same `add` again | No host setup the second time; the next address; "already attached" (sections 5, 7) |
| 4 | `list`, addresses and routes | The table and the bridge ports; inside, `eth0` and `default via 10.200.0.1`; on the host only `lab-h-*` (section 4) |
| 5 | Ping across the bridge | Two MACs in the bridge's forwarding table; no host routing involved |
| 6 | Internet and DNS from both | The lab 6 path, set up by code (section 4) |
| 7 | `del lab-web` | Only its veth, line and `resolv.conf` go; `lab-db` and the bridge stay (section 5) |
| 8 | Last `del` | No allocations, no lab namespaces, no `lab-h-*`, a bridge with no ports, rules still there (section 5) |
| 9 | `reset` | The shared setup removed, `ip_forward` restored |

## 10. Common misconceptions

| Belief | Reality |
|--------|---------|
| "The CNI plugin creates the container's namespace" | The runtime does; the plugin only wires the namespace it's given |
| "A CNI plugin is a daemon" | It's an executable run once per ADD or DEL. Some networks also run a daemon (kindnet, Calico) for cross-node routes and policy, but the plugin call is a short-lived process |
| "DEL should fail if the interface is already gone" | It must succeed: teardown runs in half-broken states |
| "Deleting the last pod removes the bridge" | The bridge, forwarding and NAT are shared and outlive every pod |
| "The kubelet calls the plugin" | The kubelet asks the runtime through CRI; containerd or CRI-O (another runtime) calls the plugin |
| "Addresses free themselves when a pod dies" | Only DEL releases them; missed DELs leak addresses until the range is full |
| "Docker uses CNI" | Docker uses its own network library; Kubernetes runtimes and older versions of Podman (a Docker alternative) use CNI |

## 11. Check yourself

1. Why does `del` delete only the host end of the veth pair, and never enter the namespace?
2. Two `cni.sh add` commands start at the same moment. What could go wrong without the lock, and what does the lock do?
3. After `del lab-web web`, why are the bridge and the MASQUERADE rule still there, and when are they removed?
4. A plugin's DEL fails because the veth pair is already gone. What does that do to a pod being deleted?
5. New pods on one node fail with "no IP addresses available in range", though only a few pods run there. What's the likely cause?
6. In `lab-k8s`, which program creates a pod's network namespace, which one calls the plugin, and where would you find the plugin's config?

<details>
<summary>Answers</summary>

1. A veth pair is one object with two ends; deleting either deletes both. Deleting the host end removes `eth0` inside the namespace too, without needing the namespace (which might already be gone).
2. Both could read the table before either writes, pick the same free address and give two namespaces one IP. `flock` makes the second command wait until the first has written its line.
3. They're shared by every attachment, so one container leaving must not break the others. `reset` (`./run.sh cleanup`) removes them; in a cluster they live as long as the network plugin runs on the node.
4. The runtime keeps retrying the DEL and the pod stays terminating, and its address isn't released. That's why DEL must succeed when resources are already missing.
5. Leaked allocations: DELs that never ran (a crash, a runtime restart) left addresses recorded for containers that no longer exist, until the node's range is full. Cleaning up the stale allocations frees them.
6. containerd creates the namespace (held by the pod's pause container) and calls the plugin, after the kubelet asks it through CRI. The config is in `/etc/cni/net.d/` and the plugin binaries in `/opt/cni/bin/` inside the node container.

</details>

## Further reading

- [CNI specification](https://www.cni.dev/docs/spec/)
- [CNI `bridge` plugin](https://www.cni.dev/plugins/current/main/bridge/) and [`host-local` IPAM](https://www.cni.dev/plugins/current/ipam/host-local/)
- [Kubernetes: Network plugins](https://kubernetes.io/docs/concepts/extend-kubernetes/compute-storage-net/network-plugins/)
- [Kubernetes: Cluster networking](https://kubernetes.io/docs/concepts/cluster-administration/networking/)
- Next: lab 8 [`vlans-on-bridge`](../vlans-on-bridge/) splits one bridge into isolated segments, and lab 9 [`vxlan-overlay`](../vxlan-overlay/) solves the cross-node part `cni.sh` leaves out.
