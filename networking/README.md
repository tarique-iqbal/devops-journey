# Linux Networking Labs

Hands-on labs that build up the Linux networking primitives behind container and Kubernetes networking. A CNI plugin is mostly automation of a handful of `ip` and `iptables` commands, so these labs run them by hand first and finish with a bridge CNI written in bash.

Everything runs on the local Linux host: no AWS, no cost and no credentials.

## The goal

Connect two network namespaces through a Linux bridge and give them internet access via NAT, using shell commands only. Lab 8 then splits a bridge into VLANs, and lab 9 stretches the idea across two "hosts" with a VXLAN overlay.

```
 lab-ns1 (10.200.0.x)      lab-ns2 (10.200.0.y)
    veth                      veth
      \                        /
       +------ bridge --------+      <- gateway IP on the bridge
                  |
            host: ip_forward + iptables MASQUERADE
                  |
              real NIC  ->  internet
```

## Labs

Do them in order; each one builds on the one before.

| # | Lab | What you do |
|---|-----|-------------|
| 1 | [`linux-network-inspection`](linux-network-inspection/) | Read-only tour of `ip link`, `ip addr`, `ip route` and `ip neigh` |
| 2 | [`network-namespaces`](network-namespaces/) | Create two namespaces and see that each is an empty, isolated network stack |
| 3 | [`veth-pairs`](veth-pairs/) | Connect two namespaces with a veth pair and follow one ping, ARP included |
| 4 | [`linux-bridge`](linux-bridge/) | Connect the namespaces through a bridge instead of a direct link and read its MAC table |
| 5 | [`ip-forwarding-routing`](ip-forwarding-routing/) | Route between two subnets with a router namespace and `ip_forward` |
| 6 | [`iptables-nat-masquerade`](iptables-nat-masquerade/) | Give the namespaces internet access with a default route, forwarding, NAT and DNS |
| 7 | [`bridge-cni-in-bash`](bridge-cni-in-bash/) | Milestone: a `cni.sh` with `add` and `del` that does a CNI plugin's job |
| 8 | [`vlans-on-bridge`](vlans-on-bridge/) | Split one VLAN-aware bridge into isolated VLANs with access and trunk ports and watch the 802.1Q tags |
| 9 | [`vxlan-overlay`](vxlan-overlay/) | Connect containers on two "hosts" with a VXLAN tunnel over an underlay and watch the encapsulation |

## Concepts

Each concept is defined in the README of the lab that introduces it. The table says where to read it, which lab first uses it, and where it comes back.

| Concept | In one line | Defined in | Used again in |
|---------|-------------|------------|---------------|
| Interface, MAC address | A point of attachment to a network; the MAC is its layer 2 identity | [1](linux-network-inspection/) | 3, 4 |
| IP address, subnet, prefix | A layer 3 address, and the set of addresses reachable without a router | [1](linux-network-inspection/) | 3, 5, 6 |
| Routing table, default gateway | Where the kernel sends a packet for a given destination | [1](linux-network-inspection/) | 5, 6, 7 |
| ARP, neighbor table | How an IP next hop becomes a MAC address | [1](linux-network-inspection/), [3](veth-pairs/) | 4 |
| Network namespace | A private copy of the network stack | [2](network-namespaces/) | 3-7 |
| veth pair | A virtual cable whose two ends can sit in different namespaces | [3](veth-pairs/) | 4-7 |
| Linux bridge, forwarding database | A virtual layer 2 switch that learns which MAC sits behind which port | [4](linux-bridge/) | 6, 7 |
| `br_netfilter` | Makes bridged frames pass through `iptables` | [4](linux-bridge/) | 6, 7 |
| IP forwarding, router, return route, TTL | A host that passes packets between interfaces, and why both directions need routes | [5](ip-forwarding-routing/) | 6, 7 |
| `iptables` chains and `FORWARD` policy | Where a forwarded packet is allowed or dropped (Docker sets `DROP`) | [6](iptables-nat-masquerade/) | 7 |
| NAT, `MASQUERADE`, conntrack | Rewriting the source address so replies return, tracked per connection | [6](iptables-nat-masquerade/) | 7 |
| Per-namespace DNS | `/etc/netns/<name>/resolv.conf` gives a namespace a resolver | [6](iptables-nat-masquerade/) | 7 |
| IPAM, idempotency, CNI `ADD`/`DEL` | Allocating addresses, safe repeats, and a plugin's contract | [7](bridge-cni-in-bash/) | |
| VLAN, 802.1Q tag, access and trunk ports, PVID | Layer 2 isolation on one switch: the VLAN, not the subnet, decides who can talk | [8](vlans-on-bridge/) | 9 |
| Underlay and overlay, VXLAN, VNI, VTEP | A virtual network carried in UDP across a real one, so containers on different hosts share a subnet; the 50-byte overhead sets the MTU | [9](vxlan-overlay/) | |

## How the concepts stack

```
 Layer 2    interface + MAC  ->  veth pair  ->  bridge          (labs 1, 3, 4)
 Layer 3    IP + subnet  ->  routing table  ->  forwarding       (labs 1, 5)
 Edge       FORWARD rules  ->  NAT / MASQUERADE  ->  DNS         (lab 6)
 Automation namespace + veth + bridge + IPAM + NAT as a script   (lab 7)
 Segments   VLAN-aware bridge, access and trunk ports            (lab 8)
 Overlay    bridge + VXLAN tunnel over a routed underlay         (lab 9)
```

Layers 2 and 3 answer "how does a packet get to its next hop?" The edge answers "how does it get out of the private network and back?" The last lab shows that a CNI plugin is the same commands called in a fixed order.

## Using a lab

Before the first lab, read [`FOUNDATIONS.md`](FOUNDATIONS.md): the six ideas every lab builds on (layers and addresses, namespaces, switching, routing, netfilter, encapsulation), one packet followed end to end, and how each piece maps to Docker and Kubernetes. Labs 6, 7 and 9 also have a `LESSON.md` with the concepts behind them; read it before running the lab.

Each lab directory has a `run.sh` and a `README.md`. From inside a lab directory:

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # remove everything the lab created
```

Every command is printed before it runs, so you can copy it and try it by hand. The README of each lab explains the concepts, lists the steps and gives the commands to type yourself.

## Requirements

- Linux with `iproute2` (the `ip` command) and `ping`
- `sudo` for labs 2 onwards (they create namespaces and links)
- `tcpdump` (used from lab 3, and in labs 8 and 9), `iptables` and optionally `conntrack` for the later labs

## What the labs change on your host

| Lab | Host state changed | Removed by |
|-----|--------------------|------------|
| 1 | None (one ping and a neighbor entry that ages out) | Nothing to clean up |
| 2 | Namespaces `lab-ns1`, `lab-ns2` | `./run.sh cleanup` |
| 3 | The same namespaces plus the veth pair `lab-veth1`/`lab-veth2` | `./run.sh cleanup` |
| 4 | The same namespaces, bridge `lab-br0`, two veth pairs, and one `iptables` `FORWARD` accept rule only if `bridge-nf-call-iptables` is 1 | `./run.sh cleanup` (deletes exactly that rule) |
| 5 | Namespaces `lab-ns1`, `lab-ns2`, `lab-router` and two veth pairs; `ip_forward` is set only inside `lab-router`, the host value is untouched | `./run.sh cleanup` |
| 6 | The same namespaces, bridge `lab-br0` with the gateway address and two veth pairs, plus the host's `ip_forward` (original saved and restored), two `FORWARD` rules, one `MASQUERADE` rule and `/etc/netns/<ns>/resolv.conf` files | `./run.sh cleanup` |
| 7 | The same host changes as lab 6, made by `cni.sh`; state in `.cni-state/`. Don't run it together with lab 6 | `./run.sh cleanup` (runs `cni.sh reset`: restores `ip_forward`, deletes only the exact rules it added) |
| 8 | Namespaces `lab-sw`, `lab-va1`, `lab-va2`, `lab-vb1`, `lab-vt` with the veth pairs, VLAN-aware bridge and VLAN sub-interface inside them. Nothing on the host changes except that the kernel may load the `8021q` module | `./run.sh cleanup` |
| 9 | Namespaces `lab-h1`, `lab-h2`, `lab-c1`, `lab-c2` with the veth pairs, bridges and VXLAN devices inside them. Nothing on the host changes except that the kernel may load the `vxlan` module | `./run.sh cleanup` |

Safety rules used throughout:

- Every object is named with a `lab-` prefix, so cleanup never touches anything else.
- Lab networks use addresses inside `10.200.0.0/16`. Docker, if installed, uses 172.17-172.21.0.0/16, so they don't clash.
- The labs never touch your real interface or its default route.
- If Docker is running, its `FORWARD` policy is `DROP`, so the NAT lab adds explicit accept rules.
- Namespaces and links don't survive a reboot, if a cleanup is ever missed.

## Names and addresses

Labs share some names on purpose, so they can follow one another. Check this table before adding a lab, and run an earlier lab's `cleanup` if the script says it found its leftovers.

| Lab | Namespaces | Links | Addresses |
|-----|------------|-------|-----------|
| 2 | `lab-ns1`, `lab-ns2` | none | none |
| 3 | `lab-ns1`, `lab-ns2` | `lab-veth1`, `lab-veth2` | `10.200.0.1`, `10.200.0.2` (/24) |
| 4 | `lab-ns1`, `lab-ns2` | `lab-br0`, `lab-v1`/`lab-v1-br`, `lab-v2`/`lab-v2-br` | `10.200.0.1`, `10.200.0.2` (/24), bridge has none |
| 5 | `lab-ns1`, `lab-ns2`, `lab-router` | `lab-a1`/`lab-r1`, `lab-b2`/`lab-r2` | `10.200.1.0/24` and `10.200.2.0/24` |
| 6 | `lab-ns1`, `lab-ns2` | `lab-br0`, `lab-v1`/`lab-v1-br`, `lab-v2`/`lab-v2-br` | `10.200.0.0/24`: gateway `.1` on the bridge, hosts `.11` and `.12` |
| 7 | `lab-<anything>` you pass to `cni.sh` | `lab-br0`, `lab-h-<name>` and `eth0` | `10.200.0.0/24`: gateway `.1`, hosts from `.11` |
| 8 | `lab-sw`, `lab-va1`, `lab-va2`, `lab-vb1`, `lab-vt` | `lab-vbr`, `lab-va1-eth`/`lab-va1-sw` (likewise `va2`, `vb1`, `vt`), `lab-vt-eth.10` | `10.200.30.0/24` shared by all endpoints (the VLANs separate them) |
| 9 | `lab-h1`, `lab-h2`, `lab-c1`, `lab-c2` | `lab-u1`/`lab-u2`, `lab-ovbr`, `lab-vx100`, `lab-c1-eth`/`lab-c1-port`, `lab-c2-eth`/`lab-c2-port` | Underlay `10.200.10.0/24`, overlay `10.200.100.0/24` |
