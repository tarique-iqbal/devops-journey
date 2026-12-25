# Linux networking foundations

Six ideas sit under every networking lab. The labs show each one with real commands; this page explains what's happening underneath, so read it once before the labs and come back when a lab leaves you wondering why something works (or doesn't).

1. [Layers: frames, packets and the addresses each one uses](#1-layers-frames-packets-and-the-addresses-each-one-uses)
2. [A network stack, and namespaces that copy it](#2-a-network-stack-and-namespaces-that-copy-it)
3. [Layer 2: switching inside one segment](#3-layer-2-switching-inside-one-segment)
4. [Layer 3: routing between segments](#4-layer-3-routing-between-segments)
5. [Netfilter: where packets are filtered and rewritten](#5-netfilter-where-packets-are-filtered-and-rewritten)
6. [Encapsulation: networks inside networks](#6-encapsulation-networks-inside-networks)

Then [one packet, end to end](#one-packet-end-to-end) puts them together.

## 1. Layers: frames, packets and the addresses each one uses

Data on a network is wrapped in layers, each with its own header and its own kind of address:

```
 ┌──────────────────────────────────────────────────────────────────┐
 │ Ethernet header   │ IP header        │ TCP/UDP header │ data     │
 │ dst MAC, src MAC  │ src IP, dst IP   │ src port,      │          │
 │ (layer 2: frame)  │ TTL (layer 3:    │ dst port       │          │
 │                   │  packet)         │ (layer 4)      │          │
 └──────────────────────────────────────────────────────────────────┘
   changes at every hop   stays end to end*   identifies the program
                          (* unless NAT rewrites it)
```

| Layer | Unit | Address | Scope | Device that works at this layer |
|-------|------|---------|-------|--------------------------------|
| 2 (link) | Frame | MAC (`aa:bb:cc:dd:ee:ff`) | One segment: as far as switches reach | Switch, bridge (lab 4) |
| 3 (network) | Packet | IP (`10.200.0.11/24`) | End to end, across routers | Router (lab 5) |
| 4 (transport) | Segment / datagram | Port (`80`, `53`) | One host | (the kernel's sockets; NAT also rewrites ports) |

The question every host asks for every packet: **is the destination on my segment, or do I need a router?** The prefix decides. `10.200.0.11/24` means the first 24 bits are the network, so every `10.200.0.x` is on-link: reachable directly by MAC. Anything else goes to a router, and the frame is addressed to the *router's* MAC while the packet still carries the *final* IP. That one split, MAC per hop and IP end to end, explains most of what the labs show.

## 2. A network stack, and namespaces that copy it

The Linux kernel's network stack is a set of tables and objects:

```
 network namespace
 ├── interfaces        lo, eth0, veth..., bridges, VLAN and VXLAN devices
 ├── addresses         IPs assigned to those interfaces
 ├── routing table     where to send each destination (ip route)
 ├── neighbor table    IP → MAC for on-link hosts (ip neigh, filled by ARP)
 ├── netfilter rules   iptables / nftables
 ├── sockets           the programs' connections
 └── sysctls           net.ipv4.ip_forward and friends
```

A **network namespace** is a complete, private copy of all of it (lab 2). A new namespace has only a loopback interface, switched off, with no addresses and no routes: it can't reach anything, not even itself, until you build its network. That's exactly what a container gets: Docker and Kubernetes give every container (every pod) its own network namespace.

Interfaces are kernel objects you create with `ip link add`:

| Interface | What it is | Lab |
|-----------|------------|-----|
| Physical (`eth0`, `enp3s0`, `wlp2s0`) | A real network card | 1 |
| Loopback (`lo`) | Traffic to the host itself, `127.0.0.1` | 1, 2 |
| veth pair | A virtual cable: two interfaces, what enters one leaves the other; the ends can sit in different namespaces | 3 |
| Bridge | A virtual switch with ports | 4 |
| VLAN sub-interface (`eth0.10`) | Sends and receives frames tagged with one VLAN | 8 |
| VXLAN device | A tunnel endpoint that wraps frames in UDP | 9 |

A veth pair with one end in a namespace and the other on the host (or on a bridge) is how almost every container is connected. An interface belongs to exactly one namespace at a time; `ip link set <if> netns <ns>` moves it.

## 3. Layer 2: switching inside one segment

Inside one segment, frames go by MAC address. Two mechanisms make that work.

**ARP** finds the MAC for an on-link IP (lab 3):

```
 ns1: "who has 10.200.0.2? tell 10.200.0.1"   → broadcast to ff:ff:ff:ff:ff:ff
 ns2: "10.200.0.2 is at 6a:..:21"              → reply, directly to ns1
 ns1: neighbor table: 10.200.0.2 → 6a:..:21    (cached, ages out)
```

ARP is only ever used for on-link addresses. For a destination behind a router, a host ARPs for the router's address, never for the remote one.

**A bridge** is a switch in software (lab 4). It forwards frames between its ports by destination MAC, and learns which MAC sits behind which port from the source MACs it sees:

```
 frame arrives on port A from MAC X  →  learn: X is behind A   (forwarding database, bridge fdb)
 destination MAC known (behind B)    →  send out B only
 unknown, or broadcast (ARP)         →  flood out every port except A
```

A bridge doesn't look at IP addresses at all, which is why two namespaces on one bridge talk without any router. Give the bridge itself an IP address and the host joins the segment as one more member: that address becomes the namespaces' gateway (lab 6).

**VLANs** split one bridge into several isolated segments (lab 8): frames carry a 12-bit VLAN ID, and the bridge only forwards between ports in the same VLAN. Same subnet, different VLAN: no connection.

## 4. Layer 3: routing between segments

To leave its segment, a packet needs a route. Every namespace has a routing table:

```
 $ ip route
 default via 10.200.0.1 dev eth0                        ← everything else: to this router
 10.200.0.0/24 dev eth0 proto kernel scope link         ← on-link: added with the address
```

- **The most specific route wins** (longest prefix match). A `/24` beats a `/16` beats the default `0.0.0.0/0`.
- **Adding an address adds a route** for its subnet (`proto kernel scope link`). That's why two namespaces in one `/24` talk with no routes configured.
- **The default route** is the router of last resort. Without one, any destination outside known subnets fails at once with "Network is unreachable".
- **`ip route get <ip>`** prints the decision the kernel would make: which route, interface and source address.

**Forwarding is off by default.** A Linux host that receives a packet for someone else drops it, unless `net.ipv4.ip_forward=1`. Turning it on makes the host a router (lab 5). It's a per-namespace setting, so a router namespace can forward while the host doesn't.

**Both directions need routes.** The router knows both subnets, but each end also needs a route back via the router. A missing return route looks exactly like a missing forward route: the request leaves, no reply ever comes.

**TTL** (time to live) is decremented at every router; at zero the packet is dropped. It stops loops, and `traceroute` uses it to list the hops.

## 5. Netfilter: where packets are filtered and rewritten

Netfilter is the kernel's packet-processing framework. It has five hooks, points in the stack where rules run. `iptables` (or `nftables`) puts rules on them:

```
                 ┌──────────── INPUT ───▶ local program
 packet in ──▶ PREROUTING ──▶ routing ┤                                 │
  (DNAT here)                decision └──── FORWARD ───┐               OUTPUT
                                         (filter: allow │                 │
                                          or drop)      ▼                 ▼
                                                  POSTROUTING ◀──── routing
                                                  (SNAT / MASQUERADE here) ──▶ packet out
```

| Packet | Hooks it passes |
|--------|-----------------|
| For this host | PREROUTING → INPUT |
| From this host | OUTPUT → POSTROUTING |
| Forwarded through this host | PREROUTING → FORWARD → POSTROUTING |

Rules live in **tables** by purpose: `filter` (allow or drop: INPUT, FORWARD, OUTPUT), `nat` (rewrite addresses: PREROUTING, OUTPUT, POSTROUTING) and others. A chain's **policy** is what happens when no rule matches: Docker sets the `FORWARD` policy to `DROP`, which is why lab 6 must add explicit accept rules for its namespaces.

**conntrack** (connection tracking) remembers every connection passing through. It's what makes stateful rules possible (`-m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT`: allow replies to things we started), and it's what makes NAT work in both directions:

```
 out:   10.200.0.11:40000 → 1.1.1.1:53     MASQUERADE in POSTROUTING rewrites the source
        192.168.1.50:40000 → 1.1.1.1:53    to the outgoing interface's address; conntrack records it
 back:  1.1.1.1:53 → 192.168.1.50:40000    conntrack recognises the reply and rewrites the
        1.1.1.1:53 → 10.200.0.11:40000     destination back, automatically, before routing
```

You write the NAT rule for one direction only; conntrack handles the replies. **MASQUERADE** is SNAT to whatever address the outgoing interface has, which suits hosts whose address changes. **DNAT** in PREROUTING does the opposite, rewriting destinations: that's how kube-proxy turns a Service IP into a pod IP.

Bridged frames normally skip netfilter (they never reach layer 3). With the `br_netfilter` module and `net.bridge.bridge-nf-call-iptables=1`, as Docker and Kubernetes set it, bridged traffic also passes `FORWARD`, so Docker's `DROP` policy can block two namespaces on one bridge (lab 4).

## 6. Encapsulation: networks inside networks

Encapsulation wraps one frame or packet inside another, so a network can be carried over a different one:

| Technique | Adds | Lets you | Lab |
|-----------|------|----------|-----|
| VLAN (802.1Q) | A 4-byte tag with a 12-bit VLAN ID inside the Ethernet header | Run several isolated segments over one switch or one link (a trunk) | 8 |
| VXLAN | Outer Ethernet + IP + UDP (port 4789) + an 8-byte VXLAN header with a 24-bit VNI: 50 bytes over IPv4 | Run a layer 2 segment across a layer 3 network, so containers on different hosts share a subnet | 9 |

The VXLAN picture, with the terms the lab uses:

```
 container A (overlay 10.200.100.1)                          container B (overlay 10.200.100.2)
        │  inner frame: A's MAC → B's MAC, 10.200.100.1 → .2                ▲
        ▼                                                                   │
 host 1: VTEP wraps it ── outer: 10.200.10.1 → 10.200.10.2, UDP 4789, VNI 100 ──▶ host 2: VTEP unwraps
         (underlay: the real network between the hosts)
```

- The **underlay** is the real network the hosts share; the **overlay** is the virtual one the containers see.
- A **VTEP** (VXLAN tunnel endpoint) wraps and unwraps frames; the **VNI** separates overlays like a VLAN ID, but with 16 million values.

**MTU** (maximum transmission unit) is the largest packet an interface sends without fragmenting, 1500 bytes on typical Ethernet. Encapsulation uses part of it: an overlay over a 1500-byte underlay can carry at most 1450-byte inner packets. Get it wrong and small requests work while large transfers hang, one of the classic overlay bugs. That's why lab 9 lowers the containers' MTU.

## One packet, end to end

`ping 1.1.1.1` from `lab-ns1` in lab 6's setup (namespace on a bridge, gateway `10.200.0.1` on the bridge, NAT on the host), every idea in order:

```
 lab-ns1 (10.200.0.11)
  1. route lookup: 1.1.1.1 matches only "default via 10.200.0.1"        (idea 4)
  2. neighbor table: no MAC for 10.200.0.1 → ARP broadcast, reply       (idea 3)
  3. frame: dst MAC = bridge's, dst IP = 1.1.1.1, out of the veth       (ideas 1, 2)
        │ veth pair
 lab-br0 (bridge, 10.200.0.1)
  4. dst MAC is the bridge's own → up into the host's stack             (idea 3)
 host
  5. PREROUTING, then routing: 1.1.1.1 → default route via the real NIC (ideas 4, 5)
  6. ip_forward=1, so FORWARD: accept rule for 10.200.0.0/24            (ideas 4, 5)
  7. POSTROUTING: MASQUERADE, source becomes the NIC's address          (idea 5)
  8. ARP for the home router's MAC, frame out of the NIC                (idea 3)
        │ internet ... reply comes back to the NIC's address
  9. conntrack: a known connection → destination rewritten to 10.200.0.11 (idea 5)
 10. routing: 10.200.0.0/24 is on-link via lab-br0; FORWARD accepts it   (ideas 4, 5)
 11. bridge: dst MAC learned behind lab-ns1's port → out of that port   (idea 3)
 lab-ns1: echo reply received
```

A failure at any numbered line has a typical symptom: "Network is unreachable" (1: no route), no ARP reply (2), silence and a growing counter on a `DROP` policy (6), replies with the private source address that never return (7: no NAT), a missing return path (10).

## How this maps to containers and Kubernetes

| Here | In Docker / Kubernetes |
|------|------------------------|
| Network namespace | Each container's, each pod's network |
| veth pair | The pod's `eth0` and its peer on the node |
| Bridge with the gateway IP | `docker0`, or the `cni0` bridge of a bridge CNI (kindnet uses routes instead: Kubernetes lab 9) |
| `ip_forward` + MASQUERADE | How containers reach the internet through the host |
| DNAT in PREROUTING | kube-proxy turning a Service IP into a pod IP |
| `cni.sh add` / `del` (lab 7) | What a CNI plugin does when the kubelet creates or deletes a pod |
| VXLAN overlay | Flannel, Calico or Cilium in VXLAN mode, connecting pods on different nodes |

## Where to look

| Question | Command |
|----------|---------|
| Which interfaces exist, and are they up? | `ip -br link`, `ip -br addr` (in a namespace: `ip netns exec <ns> ...` or `ip -n <ns> ...`) |
| Where would this packet go? | `ip route get <ip>` |
| Do I know the next hop's MAC? | `ip neigh` |
| Which MAC is behind which bridge port? | `bridge fdb show br <bridge>`; VLANs: `bridge vlan show` |
| Is forwarding on? | `sysctl net.ipv4.ip_forward` (per namespace) |
| Which rules match, and how often? | `iptables -L -v -n`, `iptables -t nat -L -v -n` (counters), `iptables-save` |
| Which connections are tracked, and how are they NATed? | `conntrack -L` |
| What's actually on the wire? | `tcpdump -n -e -i <if>` (`-e` shows MACs and VLAN tags) |

## Check yourself

1. `lab-ns1` (`10.200.0.11/24`) pings `10.200.0.12` and `8.8.8.8`. For which one does it send an ARP request for the destination itself, and why?
2. Two namespaces are on one bridge, in the same subnet, and can't ping each other. Docker is running on the host. What's the likely cause?
3. A router namespace has routes to both subnets and `ip_forward=1`. Pings from subnet A to subnet B get no reply. What else is needed?
4. You add a MASQUERADE rule for outgoing traffic. Why don't you need a rule to rewrite the replies?
5. Through a VXLAN overlay, `ping` works but copying a large file hangs. What do you check first?
6. Why does a brand-new network namespace fail to ping even `127.0.0.1`?

<details>
<summary>Answers</summary>

1. For `10.200.0.12`: it's on-link (same `/24`), so the host needs that address's MAC. For `8.8.8.8` it ARPs for the gateway instead, because the frame goes to the router; the IP header still says `8.8.8.8`.
2. `br_netfilter` with `bridge-nf-call-iptables=1` sends bridged frames through the `FORWARD` chain, and Docker's `DROP` policy drops them. An accept rule for the bridge (or the subnet) fixes it.
3. A route back: the hosts in subnet B need a route to subnet A via the router (or a default route via it). Without it the replies go nowhere. Also check that no `FORWARD` policy drops the traffic.
4. conntrack records the translation for each connection and reverses it automatically for packets belonging to that connection.
5. The MTU. Encapsulation adds 50 bytes; if the inner interfaces still use 1500, large packets don't fit and get dropped, while small pings pass. Lower the inner MTU to 1450 (or less).
6. Its loopback interface `lo` is down. A new namespace starts with nothing configured; `ip link set lo up` makes `127.0.0.1` work.

</details>

## Further reading

- [`ip(8)`](https://man7.org/linux/man-pages/man8/ip.8.html), [`ip-route(8)`](https://man7.org/linux/man-pages/man8/ip-route.8.html), [`bridge(8)`](https://man7.org/linux/man-pages/man8/bridge.8.html)
- [`network_namespaces(7)`](https://man7.org/linux/man-pages/man7/network_namespaces.7.html) and [`veth(4)`](https://man7.org/linux/man-pages/man4/veth.4.html)
- [`iptables(8)`](https://man7.org/linux/man-pages/man8/iptables.8.html) and [`iptables-extensions(8)`](https://man7.org/linux/man-pages/man8/iptables-extensions.8.html)
- [Netfilter project](https://www.netfilter.org/documentation/)
- [RFC 7348: VXLAN](https://datatracker.ietf.org/doc/html/rfc7348)
- [Kubernetes: Cluster networking](https://kubernetes.io/docs/concepts/cluster-administration/networking/), where these pieces end up
