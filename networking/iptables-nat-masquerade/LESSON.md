# Lesson: NAT and MASQUERADE

Read this before running the lab. It assumes the [networking foundations](../FOUNDATIONS.md), especially section 4 ([routing](../FOUNDATIONS.md#4-layer-3-routing-between-segments): default routes, `ip_forward`, return routes) and section 5 ([netfilter](../FOUNDATIONS.md#5-netfilter-where-packets-are-filtered-and-rewritten): hooks, tables, conntrack), and the bridge from [lab 4](../linux-bridge/). The [README](README.md)'s Key concepts are the short reference for later.

**In short:** namespaces with private addresses need four things to reach the internet: a default route to the host, forwarding on the host, a firewall that lets the forwarded packets through, and NAT, which rewrites their source to the host's own address so replies can find their way back. One MASQUERADE rule does the NAT; the kernel's connection table (conntrack) remembers each connection and translates the replies back automatically. DNS is a fifth, separate step: the namespace needs a resolver it can reach.

## 1. The problem

After lab 4, two namespaces on a bridge talk to each other, and to nothing else. Getting them to the internet looks like one change, and it is four, each fixing a different reason the ping fails:

| Missing | What happens to the ping to `8.8.8.8` |
|---------|---------------------------------------|
| A default route in the namespace | Never leaves: "Network is unreachable" |
| `ip_forward` on the host | Reaches the host, which drops it: it isn't addressed to the host |
| An accept rule in `FORWARD` (the firewall's list of rules for packets passing *through* the host), when its policy (what happens to packets no rule matches) is `DROP` | Reaches the host, is routed, then dropped by the firewall |
| NAT (network address translation: rewriting a packet's addresses on the way through) | Leaves your machine with source `10.200.0.11`; no reply ever finds its way back |

The lab adds them one at a time and pings after each, so you see the failure move further along the path. The point of the lesson is to know which of the four you're looking at when a container on some other machine "has no internet".

## 2. The mental model: the host as a router with a mask

```
 lab-ns1 10.200.0.11                host                                         internet
 ───────────────────   ─────────────────────────────────────────────────────    ─────────
 default via            lab-br0 10.200.0.1     routing        real NIC
 10.200.0.1 ─────────▶  (the gateway) ──▶ ip_forward=1? ──▶ FORWARD ──▶ POSTROUTING ──▶ 192.168.1.50
                                          (else: drop)     accept?     MASQUERADE:
                                                           (else: policy) src 10.200.0.11
                                                                          → 192.168.1.50
                                                                          conntrack remembers
 reply ◀──────────────  lab-br0 ◀── FORWARD: ESTABLISHED? ◀── conntrack: dst 192.168.1.50 → 10.200.0.11 ◀── reply
```

(`192.168.1.50` stands for whatever address your real interface has. The real NIC, network interface card, is your Wi-Fi or Ethernet interface. POSTROUTING is the last point where netfilter, the kernel's packet filter, can act on a packet before it leaves; conntrack is the kernel's table of open connections.)

Two jobs, kept apart on purpose:

- **Routing** (the default route, `ip_forward`, `FORWARD`) decides *whether and where* the packet goes. It never changes the packet's addresses.
- **NAT** (MASQUERADE) changes the packet's *source address* so the rest of the world can answer. It doesn't decide where the packet goes.

Lab 5 was routing only: both subnets were yours, so every router knew a way back. Here the far end is the internet, which has no route to `10.200.0.0/24` and never will.

## 3. Why private addresses need NAT

`10.0.0.0/8`, `172.16.0.0/12` and `192.168.0.0/16` are private ranges (reserved by the standard RFC 1918): anyone may use them, so they're never routed on the internet. A packet with source `10.200.0.11` might still leave your machine, but:

- your home router knows only its own LAN (local area network, say `192.168.1.0/24`) is behind it, so it has no idea `10.200.0.11` lives behind your host, and typically drops the packet or the reply;
- even if it went out, `8.8.8.8` would answer `10.200.0.11`, an address that means nothing on the internet.

NAT fixes this by making the packet look as if your host sent it. The home router then does the same trick again for its LAN, so a namespace's ping is translated twice on the way out: that's normal.

## 4. How MASQUERADE works: conntrack does the hard part

The lab's NAT rule:

```
iptables -t nat -A POSTROUTING -s 10.200.0.0/24 ! -o lab-br0 -j MASQUERADE
              │          │             │                │            │
          nat table  last hook   from the lab     not staying on   rewrite the source to the
                     after the    subnet           the bridge       outgoing interface's address
                     routing decision
```

Three facts explain everything it does:

1. **It runs in POSTROUTING**, after the routing decision, because only then is the outgoing interface (and therefore its address) known.
2. **The `nat` table sees only the first packet of each connection.** When a new connection's first packet matches, conntrack records the translation. Every later packet in either direction is translated from that record, without looking at the rules again. That's why the rule's counter grows by one per connection, not one per packet.
3. **Replies are translated back automatically.** conntrack recognises a reply by its addresses and ports (for ping, the ICMP id: a number `ping` puts in every request, which the reply repeats) and rewrites its destination back to `10.200.0.11` before routing, so the host routes it to the bridge. You never write a rule for the return direction.

A conntrack entry shows both directions; the difference between them is the translation:

```
icmp  1 29 src=10.200.0.11 dst=8.8.8.8 type=8 code=0 id=4242   src=8.8.8.8 dst=192.168.1.50 type=0 code=0 id=4242
           └──── original direction (as the namespace sent it) ┘   └── reply direction (as it comes back) ──────────┘
```

If two namespaces use the same source port (or ICMP id) to the same destination, MASQUERADE also changes the port of the second, so the replies can still be told apart. This is why the full name is NAPT (network address and port translation): many private addresses share one public one.

**MASQUERADE or SNAT?** SNAT (source NAT) is the general form of rewriting the source address: `-j SNAT --to-source 192.168.1.50` does the same as MASQUERADE with a fixed address. MASQUERADE looks up the interface's address for every new connection and forgets the connections when the interface goes down, which suits a laptop moving between networks. On a server with a fixed address, SNAT is slightly cheaper.

**Why `-s 10.200.0.0/24` and `! -o lab-br0`:** the rule translates only lab traffic, and only traffic leaving the subnet. Traffic between the namespaces, or between the host and the namespaces, keeps its real addresses. No uplink name (the interface that leads to the internet) is needed, so the rule works whether you're on Wi-Fi or a cable.

## 5. The FORWARD chain, and Docker's `DROP`

`ip_forward=1` means "forwarding is allowed". The `FORWARD` chain of the `filter` table (iptables groups rules into tables by purpose, and into chains by where in the kernel they run) decides "is *this* forwarded packet allowed". When no rule matches, the chain's policy applies.

Docker sets the `FORWARD` policy to `DROP` (so containers aren't reachable from your LAN by accident) and adds its own chains (named lists of rules that `FORWARD` jumps to), which accept only Docker's traffic. On a host with Docker, forwarding is on and still nothing from `lab-br0` gets through. The lab inserts two rules at the top:

```
-I FORWARD -o lab-br0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT   ← replies to the namespaces
-I FORWARD -i lab-br0 -j ACCEPT                                              ← anything from the namespaces
```

They're deliberately asymmetric. Anything the namespaces start is allowed out; toward the namespaces, only traffic belonging to a connection they started (`ESTABLISHED`) or tied to one (`RELATED`, such as an ICMP error about it) comes in. A new connection from outside to `10.200.0.11` matches neither and falls to the policy. That's the same stateful idea as a home router, and as a security group, AWS's firewall around each instance.

On a host without Docker the policy is usually `ACCEPT`, so Step 7 changes nothing visible: the ping already failed for the NAT reason, and still does.

Docker does exactly what this lab does, for its own bridge. Its `nat` table holds `-A POSTROUTING -s 172.17.0.0/16 ! -o docker0 -j MASQUERADE`: the same rule with other names. The lab's rules and Docker's must use the same iptables backend (the kernel interface the `iptables` command writes to: the newer `nf_tables` or the older `legacy` one); Step 1 prints `iptables --version`, which says which.

## 6. DNS is a separate problem

Once `ping 8.8.8.8` works, `ping example.com` may still fail with "Temporary failure in name resolution". Routing and NAT carry packets; they don't resolve names.

A namespace has its own network but shares the host's files, including `/etc/resolv.conf`. On many distributions that file says `nameserver 127.0.0.53`: systemd-resolved, a local DNS cache, listening on the host's loopback (the interface a machine uses to talk to itself). Inside the namespace, `127.0.0.53` is the namespace's *own* loopback, where nothing listens. `ip netns exec` helps: it bind-mounts `/etc/netns/<name>/resolv.conf` over `/etc/resolv.conf` (shows that file in place of the real one, for that command only), so the lab writes a file there pointing at a public resolver (a DNS server that answers anyone, here `8.8.8.8`). Docker solves the same problem by writing a `resolv.conf` into each container; Kubernetes points pods at CoreDNS, the cluster's own DNS server.

## 7. What each step shows

| Step | What happens | What to look for |
|------|--------------|------------------|
| 1 | Checks tools and leftovers | The iptables backend in `iptables --version` (section 5) |
| 2 | Records `ip_forward`, prints `FORWARD` and `nat` | Whether `ip_forward` is already 1 and the policy `DROP`: a Docker host. Docker's own MASQUERADE rule (section 5) |
| 3 | Bridge with the gateway address | The host's new route `10.200.0.0/24 dev lab-br0`: the host is now on the lab subnet |
| 4 | Addresses and default routes | `default via 10.200.0.1` in each namespace (section 2) |
| 5 | Ping the gateway and `8.8.8.8` | The gateway answers (it's the host itself, no forwarding needed); `8.8.8.8` doesn't (section 1) |
| 6 | `ip_forward=1` | Still no reply: the packet is now routed, then dropped by `FORWARD` or sent out unanswerable (sections 3, 5) |
| 7 | Two `FORWARD` rules | Still no reply, but the packets now leave with a private source (section 3) |
| 8 | MASQUERADE | Replies arrive (section 4) |
| 9 | `resolv.conf` per namespace | Names resolve only now (section 6) |
| 10 | Counters and `conntrack -L` | The NAT rule counts connections, not packets; the entry's two directions show the translation (section 4) |
| 11 | Cleanup | Exactly three rules deleted with `-D`, `ip_forward` restored from `.ip_forward.orig` |

To see *where* a packet dies in Steps 6 and 7, run `sudo tcpdump -n -i <your NIC> icmp` (tcpdump prints every packet an interface sends or receives; `icmp` limits it to pings) in another terminal while the lab pings. Nothing at all: dropped in the host (no forwarding, or `FORWARD`). Requests with source `10.200.0.11` and no replies: the NAT is missing. Requests with your NIC's address and replies: working.

## 8. Common misconceptions

| Belief | Reality |
|--------|---------|
| "`ip_forward=1` is enough to share the connection" | It allows routing. The `FORWARD` policy can still drop, and without NAT the replies can't return |
| "NAT needs a rule for each direction" | One rule for the first packet; conntrack translates the rest, both ways |
| "MASQUERADE inspects every packet" | The `nat` table sees only a connection's first packet; the counter shows connections |
| "The `RELATED,ESTABLISHED` rule is optional" | With a `DROP` policy, it's what lets replies back in. Without it, requests leave and replies are dropped at the host |
| "Pinging the gateway proves forwarding works" | The gateway is the host's own address: that traffic never forwards |
| "If ping by IP works, the internet works" | DNS is separate: the namespace needs a resolver it can reach |
| "MASQUERADE makes the namespaces reachable from outside" | It's for outgoing connections only. Reaching them from outside needs DNAT (destination NAT, also called port forwarding), as `docker run -p` adds |

## 9. Check yourself

1. After Step 6 (`ip_forward=1`) on a host with Docker, the ping still fails. Where does the packet die, and what would `tcpdump` on the real NIC show?
2. Why doesn't the lab need a rule that rewrites the *destination* of replies?
3. You delete the `RELATED,ESTABLISHED` rule and keep the others. On a Docker host, what happens to the ping, and where?
4. The ping ran 20 seconds, yet the MASQUERADE rule's counter shows 1 packet. Is the rule broken?
5. Why MASQUERADE rather than `SNAT --to-source` on a laptop?
6. Docker's `nat` table has `-A POSTROUTING -s 172.17.0.0/16 ! -o docker0 -j MASQUERADE`. What does it do, and what does `! -o docker0` protect?

<details>
<summary>Answers</summary>

1. In the host's `FORWARD` chain: the packet is routed toward the NIC, matches no accept rule and hits Docker's `DROP` policy. `tcpdump` on the NIC shows nothing from `10.200.0.11`. (Without Docker, the packet leaves with source `10.200.0.11` and no reply comes back.)
2. conntrack recorded the translation when the first packet went out. It recognises replies by their addresses and ports or ICMP id, and rewrites their destination back to `10.200.0.11` automatically.
3. The requests still leave (the `-i lab-br0` rule accepts them) and are masqueraded, and the replies reach the host and are translated back. Then, heading out to `lab-br0`, they match no rule in `FORWARD` and are dropped by the policy. `tcpdump` on the NIC shows requests and replies, and on `lab-br0` only requests.
4. No. A ping is one connection to conntrack; only its first packet passes the `nat` table. The rest are translated from the conntrack entry.
5. A laptop's address changes with the network. MASQUERADE uses the interface's current address for each new connection and drops stale entries when the interface goes down; SNAT would keep using a fixed, possibly wrong, address.
6. It lets containers on `docker0` reach the outside world by rewriting their source to the host's outgoing address. `! -o docker0` keeps traffic between containers on the same bridge untranslated, so they see each other's real addresses. It's the same rule as this lab's, with Docker's names.

</details>

## Further reading

- [`iptables-extensions(8)`](https://man7.org/linux/man-pages/man8/iptables-extensions.8.html): the `MASQUERADE`, `SNAT` and `conntrack` sections
- [`conntrack(8)`](https://man7.org/linux/man-pages/man8/conntrack.8.html)
- [`ip-netns(8)`](https://man7.org/linux/man-pages/man8/ip-netns.8.html): the `/etc/netns` convention
- [RFC 1918: Address allocation for private internets](https://datatracker.ietf.org/doc/html/rfc1918)
- [Docker: Packet filtering and firewalls](https://docs.docker.com/engine/network/packet-filtering-firewalls/)
- Next: lab 7 [`bridge-cni-in-bash`](../bridge-cni-in-bash/) does all of this, and lab 4's bridge, from one script with `add` and `del`.
