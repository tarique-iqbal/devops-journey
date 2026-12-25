# Lesson: VXLAN overlays

Read this before running the lab. It assumes the [networking foundations](../FOUNDATIONS.md), especially section 3 ([switching](../FOUNDATIONS.md#3-layer-2-switching-inside-one-segment): learning, flooding, VLANs) and section 6 ([encapsulation](../FOUNDATIONS.md#6-encapsulation-networks-inside-networks): underlay, overlay, MTU), the bridge from [lab 4](../linux-bridge/) and the [CNI lesson](../bridge-cni-in-bash/LESSON.md), whose plugin stops at one host. The [README](README.md)'s Key concepts are the short reference for later.

## 1. The problem

`cni.sh` put containers on a bridge, and every container on that bridge could reach the others. Add a second host and it stops: the containers on host 2 sit on host 2's bridge, and the only thing connecting the hosts is their ordinary network. Three ways out:

| Approach | How | Needs from the network between the hosts |
|----------|-----|------------------------------------------|
| Route the container subnets | Each host gets its own container subnet; every host (or the network's routers) gets a route to every other host's subnet | Willingness to carry packets with container addresses. Fine on one LAN (kindnet does this); a cloud network drops packets from addresses it didn't assign |
| Stretch one layer 2 segment with cables or VLANs | Physically join the bridges | Control of the switches, and hosts in one place |
| **Overlay** | Wrap container frames in ordinary packets between the hosts' own addresses | Only that the hosts can reach each other by IP |

An overlay asks the least of the network underneath, which is why it's the default for many Kubernetes networks. VXLAN is the most common way to build one on Linux.

## 2. The mental model: a switch port that leads to another host

```
 host 1                                                       host 2
 ┌──────────────────────────────┐                             ┌──────────────────────────────┐
 │ c1 10.200.100.1              │                             │              10.200.100.2 c2 │
 │   │                          │                             │                          │   │
 │ bridge ── port: c1's veth    │                             │    c2's veth :port ── bridge │
 │        └─ port: lab-vx100 ───┼── UDP 4789, VNI 100 ─────────┼─── lab-vx100 :port ─┘       │
 │              (VTEP)          │   10.200.10.1 → 10.200.10.2  │              (VTEP)          │
 │ lab-u1 10.200.10.1 ══════════╪══════ underlay ══════════════╪══════════ lab-u2 10.200.10.2 │
 └──────────────────────────────┘                             └──────────────────────────────┘
```

The bridge doesn't know a tunnel exists. To it, `lab-vx100` is one more port, and c2's MAC address simply lives behind that port, as c1's lives behind its veth. The VXLAN device does the rest: a frame it receives from the bridge goes into a UDP packet to the other host; a UDP packet it receives from the other host comes out as a frame on the bridge.

What travels on the underlay is one packet inside another:

```
 | Ethernet | IP 10.200.10.1 → .2 | UDP → 4789 | VXLAN, VNI 100 | Ethernet c1 → c2 | IP .100.1 → .100.2 | ICMP |
 |    14    |         20          |     8      |       8        |        14        |  the container's packet  |
 └──────────────── outer: what the underlay sees ───────────────┘└──── inner: c1's original frame ─────────────┘
```

The underlay sees only the outer headers. It routes the packet between the hosts' addresses and never learns that `10.200.100.0/24` exists, which is exactly what lets the containers use any subnet they like.

## 3. The VXLAN device, option by option

```
ip link add lab-vx100 type vxlan id 100 local 10.200.10.1 remote 10.200.10.2 dstport 4789 dev lab-u1
```

| Option | Means | If it's wrong |
|--------|-------|---------------|
| `id 100` | The VNI: which overlay this is. 24 bits, about 16 million values (VLANs have 4094) | Packets arrive and are dropped: the other side has no device with that VNI |
| `local 10.200.10.1` | This host's underlay address, the outer source | Replies go to the wrong address, or the device picks one you didn't expect |
| `remote 10.200.10.2` | Where to send every frame it can't place (section 4) | Frames go nowhere |
| `dstport 4789` | The UDP port, IANA's standard for VXLAN | Without it, Linux uses its older default 8472 (iproute2 warns). Both ends must agree |
| `dev lab-u1` | The underlay interface to send through; also sets the device's MTU (section 5) | Packets may leave by another route |

On the second host, `local` and `remote` swap. The outer UDP *source* port varies, hashed from the inner flow, so routers that spread traffic over several paths can tell flows apart.

## 4. Two tables, and flooding

Two forwarding tables cooperate on each host:

```
 bridge fdb (bridge fdb show br lab-ovbr)        VXLAN fdb (bridge fdb show dev lab-vx100)
 inner MAC   → which bridge port                  inner MAC   → which remote VTEP (underlay IP)
 c1's MAC      lab-c1-port                         00:00:00:00:00:00  dst 10.200.10.2   ← default
 c2's MAC      lab-vx100                           c2's MAC           dst 10.200.10.2   ← learned
```

- The **bridge** learns as always: a frame from c2 came in on `lab-vx100`, so c2's MAC is behind that port.
- The **VXLAN device** learns too: a packet from `10.200.10.2` contained a frame from c2's MAC, so c2's MAC is behind that VTEP.
- The **all-zero entry** is the default: frames for an unknown MAC, and every broadcast such as an ARP request, go there. With one `remote`, it's the only peer.

That's **flood and learn**, the same as a physical switch, stretched across the underlay. The first ARP request from c1 is flooded through the tunnel; c2's reply teaches both tables; after that, frames go straight to the right port and host.

## 5. MTU: where 50 bytes go

The underlay interface carries IP packets up to 1500 bytes. A container's packet has to fit inside one, together with the headers wrapped around it:

```
 outer IP packet (max 1500) = outer IP 20 + UDP 8 + VXLAN 8 + inner Ethernet 14 + inner IP packet
                            = 50 + inner IP packet   →   inner IP packet max 1450
```

(The outer Ethernet header doesn't count: MTU measures the IP packet, not the frame.)

Created with `dev lab-u1`, the VXLAN device gets MTU 1450 from the kernel automatically. The containers don't know that. If c1's interface stayed at 1500, a 1500-byte packet would reach the bridge, which can't push it out of a 1450-byte port, and drops it silently: a bridge works at layer 2 and sends no "fragmentation needed" message back. Small packets (pings, ARP, TCP handshakes) pass; full-size ones (a file transfer, a TLS certificate) vanish. That's the classic overlay bug, "it connects and then hangs", and the reason the lab sets 1450 on the container interfaces and their veth ports. Kubernetes overlay CNIs do the same for every pod interface.

If the underlay itself is smaller (a VPN, some cloud networks) or larger (jumbo frames, 9001 on many AWS instance types), the inner MTU moves with it: always underlay minus 50 for VXLAN over IPv4.

## 6. More than two hosts

A single `remote` works for two hosts. With more, the default entry has to reach several peers, or be unnecessary:

| Method | How | Used by |
|--------|-----|---------|
| Multicast group | `group 239.1.1.1` instead of `remote`; floods go to the group | Data centres whose network supports multicast (clouds generally don't) |
| Head-end replication | Several all-zero entries (`bridge fdb append 00:00:00:00:00:00 dev lab-vx100 dst <peer>`); a flood is copied to each peer | Small clusters, static setups |
| A control plane writes the tables | A program that knows where every container is installs the MAC → VTEP and IP → MAC entries itself, with learning off; nothing needs to flood | Flannel, Calico and Cilium in VXLAN mode, BGP EVPN in data centres |

The third is how Kubernetes overlays work. The cluster already knows every node's address and pod range (the Kubernetes API), so a daemon on each node writes the entries, and an ARP request never has to cross the tunnel. Flannel goes one step further: it doesn't bridge into its VXLAN device at all, but routes each other node's pod subnet into it (`flannel.1`, VNI 1, port 8472 by default) with static neighbor and fdb entries.

## 7. Overlays in Kubernetes, and their costs

| | Routing (kindnet in `lab-k8s`, Calico without encapsulation) | Overlay (Flannel VXLAN, Calico VXLAN or IP-in-IP, Cilium VXLAN or Geneve) |
|-|---------------------------------------|----------------------------------------------------------------|
| Pod packets on the node network | With pod addresses | Wrapped; only node addresses visible |
| Needs from the network | Accept and route pod addresses (same LAN, or BGP with the routers) | Node-to-node IP, plus the UDP port open |
| Overhead | None | 50 bytes per packet, encapsulation CPU, a smaller MTU |
| Debugging | `tcpdump` shows pod addresses directly | Captures need decoding of the inner frame (lab 9 Step 7) |

Two more facts worth knowing:

- **VXLAN is not encryption.** The inner frame travels in clear text, and anyone who can send UDP to port 4789 on a node can inject frames into the overlay. Clusters that need confidentiality add WireGuard or IPsec (Calico, Cilium and Flannel offer it); the port should be reachable from the nodes only.
- **Cloud networks have their own answer.** EKS's VPC CNI gives pods real VPC addresses, so no overlay is needed: the cloud network routes pod addresses natively.

## 8. What each step shows

| Step | What happens | What to look for |
|------|--------------|------------------|
| 2 | Four namespaces: two hosts, two containers | Hosts as namespaces: nothing on your real network changes |
| 3 | Underlay veth with `10.200.10.0/24` | The only thing the overlay needs: the hosts reach each other by IP (section 1) |
| 4 | A bridge per host, containers at MTU 1450 | `10.200.100.0/24` exists on no underlay interface (section 2); the MTU set before any tunnel exists (section 5) |
| 5 | Ping c1 → c2 | Fails: same subnet, but two unconnected bridges. The ARP request has nowhere to go |
| 6 | The VXLAN device on each host, plugged into the bridge | The same ping works; `ip -d link show lab-vx100` shows VNI, local, remote, port and MTU 1450 (sections 3, 5) |
| 7 | `tcpdump` on the underlay | Outer UDP to 4789 between `10.200.10.x`, `vni 100`, then the inner ARP and ICMP with `10.200.100.x` (section 2) |
| 8 | Both forwarding tables | The all-zero default entry and c2's MAC behind `lab-vx100` on host 1 (section 4) |
| 9 | Cleanup | Deleting the namespaces deletes every device inside |

## 9. Common misconceptions

| Belief | Reality |
|--------|---------|
| "The underlay needs routes to the container subnet" | It never sees it; only the hosts' addresses are routed |
| "VXLAN is a kind of VPN" | It's encapsulation only: no encryption, no authentication |
| "The VXLAN device's MTU of 1450 protects the containers" | The containers still send 1500 unless told otherwise, and the bridge drops what doesn't fit, silently |
| "If ping works, the overlay works" | Pings are small; test with full-size packets (`ping -s 1422 -M do` for a 1450 MTU) |
| "Every overlay floods ARP across the tunnel" | Only flood-and-learn setups. Kubernetes overlays write the entries from what the API knows |
| "Port 4789 is the only VXLAN port" | It's the standard; Linux's default without `dstport` is 8472, which Flannel also uses |
| "An overlay is always needed for pods on several nodes" | Routing works when the network accepts pod addresses (kindnet, Calico with BGP, the VPC CNI) |

## 10. Check yourself

1. The underlay between two hosts knows only `10.200.10.0/24`. How do packets for `10.200.100.2` get across it?
2. Both hosts have a VXLAN device, the underlay ping works, and the overlay ping fails. Name three settings to compare between the two devices.
3. After a successful ping, where is c2's MAC address on host 1, in each of the two tables?
4. SSH into a container over the overlay connects, then hangs as soon as a command prints a lot. What's wrong, and what value fixes it on a 1500-byte underlay?
5. Why do Kubernetes overlay networks usually turn learning off and write the forwarding entries themselves?
6. Your cluster's nodes are on one LAN you control. Would you choose an overlay or routing, and why?

<details>
<summary>Answers</summary>

1. Host 1's VXLAN device wraps each frame in a UDP packet from `10.200.10.1` to `10.200.10.2`, port 4789. The underlay routes that like any packet; host 2's VXLAN device unwraps it and hands the frame to its bridge.
2. Any three of: the VNI (`id`), the UDP port (`dstport`), `local`/`remote` swapped correctly, the device being up and a port of the bridge. `ip -d link show` shows them.
3. In the bridge's table, behind the port `lab-vx100`. In the VXLAN device's table, with `dst 10.200.10.2`, the other host's underlay address.
4. The MTU: small packets fit, full-size ones are dropped at the bridge because the container's interface is larger than the tunnel allows. Set the container interfaces (and their veth ports) to 1450.
5. The cluster already knows where every pod and node is, so flooding to discover it is wasted traffic and doesn't scale; writing the entries also works on networks without multicast.
6. Routing, usually: one LAN accepts routes to each node's pod range, and routing avoids the 50-byte overhead and the encapsulation work. An overlay earns its cost when the network between nodes won't carry pod addresses.

</details>

## Further reading

- [RFC 7348: VXLAN](https://datatracker.ietf.org/doc/html/rfc7348)
- [`ip-link(8)`](https://man7.org/linux/man-pages/man8/ip-link.8.html): the `vxlan` options
- [`bridge(8)`](https://man7.org/linux/man-pages/man8/bridge.8.html): `bridge fdb`
- [Kernel documentation: Virtual eXtensible Local Area Networking](https://docs.kernel.org/networking/vxlan.html)
- [Flannel: Backends](https://github.com/flannel-io/flannel/blob/master/Documentation/backends.md)
- [Kubernetes: Cluster networking](https://kubernetes.io/docs/concepts/cluster-administration/networking/)
- The last networking lab. The [networking overview](../README.md) lists every lab and concept, and the [foundations](../FOUNDATIONS.md) put them together in one packet walk.
