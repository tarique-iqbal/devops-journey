# veth Pairs

Connect two network namespaces with a veth pair, give each end an address in one subnet, and follow a single ping from the ARP request to the reply. It is lab 3 of the [networking labs](../README.md). The next lab replaces the direct cable with a Linux bridge.

## What you learn

- What a veth pair is and how `ip link add ... type veth peer name ...` creates one
- How `ip link set <dev> netns <ns>` moves an interface into a namespace
- Why two addresses in one subnet need no extra route: the connected route appears with the address
- What a ping does on the wire: ARP request, ARP reply, ICMP echo request, ICMP echo reply
- How to read each namespace's neighbor table and match its MACs to the interfaces

## Key concepts

- **veth pair:** two virtual Ethernet interfaces created together and linked like the ends of a cable. A frame sent into one end comes out of the other. It is the standard way to connect a namespace to the outside, so every container has one end of a veth pair inside it.
- **Peer:** the other end of a veth pair. Deleting one end deletes the other, and if one end is down the link has no carrier.
- **Moving an interface:** an interface belongs to exactly one namespace. `ip link set <dev> netns <ns>` moves it, and it keeps its peer link, but it loses its addresses and goes down, so you configure it after the move.
- **Connected route:** when you add `10.200.0.1/24` to an interface, the kernel adds the route `10.200.0.0/24 dev <iface>` by itself. That route says the whole subnet is directly reachable on that link, which is why the two namespaces can talk without a gateway.
- **ARP on the wire:** before sending to `10.200.0.2`, the sender broadcasts "who has 10.200.0.2? tell 10.200.0.1". The owner replies with its MAC, and both sides cache the answer in their neighbor table. After that the ICMP packets go out in frames addressed to that MAC.
- **tcpdump:** a packet capture tool. With `-e` it prints the MAC addresses, with `-n` it skips name lookups and `-i` picks the interface to listen on.

## Prerequisites

- Linux with `iproute2` (the `ip` command) and `ping`
- `sudo`. Creating namespaces and links needs root.
- `tcpdump` is optional. Without it, Step 9 is skipped and the rest still works.
- Labs 1 and 2 first are recommended. This lab reuses the namespace names from lab 2 and creates them if they are missing.

## Safety

This lab creates two namespaces (`lab-ns1`, `lab-ns2`) and one veth pair (`lab-veth1`, `lab-veth2`) and deletes them on cleanup. It uses `10.200.0.0/24`, which doesn't clash with Docker's 172.17-172.21.0.0/16 bridges. It doesn't change your real interfaces, routes, `ip_forward` or `iptables` rules. The objects stay until you delete them or reboot.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # delete lab-ns1, lab-ns2 and the veth pair
```

## Steps

`./run.sh` runs steps 1-9. Step 10 runs only with `./run.sh cleanup`. Steps that create something are skipped if it already exists, so the script is safe to re-run.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools | Verifies `ip`, `sudo` and `ping`, notes whether `tcpdump` is present, and asks for your sudo password once |
| 2 | Create the namespaces | `ip netns add` for `lab-ns1` and `lab-ns2` |
| 3 | Create the veth pair | `ip link add lab-veth1 type veth peer name lab-veth2`: both ends start in the host namespace |
| 4 | Move each end into its namespace | `ip link set ... netns ...`: the ends leave the host and appear inside the namespaces, still DOWN |
| 5 | Assign addresses and bring the interfaces up | `10.200.0.1/24` on `lab-veth1` and `10.200.0.2/24` on `lab-veth2`, plus `lo` |
| 6 | Inspect both namespaces | Address, routes and neighbor table of each: one connected route, no default route, empty neighbors |
| 7 | Ask which route a packet takes | `ip route get 10.200.0.2` from `lab-ns1`: no `via`, the peer is on-link |
| 8 | Ping across and read the neighbor tables | Flushes the neighbor tables, pings, then shows each side's entry for the other and the MACs of both ends |
| 9 | Watch the packets | `tcpdump` on `lab-veth2` while `lab-ns1` pings: ARP request and reply, then ICMP echo request and reply |
| 10 | Clean up | Deletes the leftover host-side ends (if any), then both namespaces, which removes the pair |

## Running the commands by hand

```bash
sudo ip netns add lab-ns1
sudo ip netns add lab-ns2
sudo ip link add lab-veth1 type veth peer name lab-veth2      # both ends in the host namespace
sudo ip link set lab-veth1 netns lab-ns1                      # move one end into each namespace
sudo ip link set lab-veth2 netns lab-ns2
sudo ip netns exec lab-ns1 ip addr add 10.200.0.1/24 dev lab-veth1
sudo ip netns exec lab-ns2 ip addr add 10.200.0.2/24 dev lab-veth2
sudo ip netns exec lab-ns1 ip link set lab-veth1 up
sudo ip netns exec lab-ns2 ip link set lab-veth2 up
sudo ip netns exec lab-ns1 ip route                           # the connected route 10.200.0.0/24
sudo ip netns exec lab-ns1 ping -c 3 10.200.0.2
sudo ip netns exec lab-ns1 ip neigh                           # 10.200.0.2 with the MAC of lab-veth2
# in a second terminal, before the ping:
sudo ip netns exec lab-ns2 tcpdump -n -e -i lab-veth2 arp or icmp
sudo ip netns delete lab-ns1                                  # clean up
sudo ip netns delete lab-ns2
```

## What the capture shows

```
ARP, Request who-has 10.200.0.2 tell 10.200.0.1, length 28
ARP, Reply 10.200.0.2 is-at <MAC of lab-veth2>, length 28
IP 10.200.0.1 > 10.200.0.2: ICMP echo request, id ..., seq 1, length 64
IP 10.200.0.2 > 10.200.0.1: ICMP echo reply, id ..., seq 1, length 64
```

The ARP request is a broadcast (`ff:ff:ff:ff:ff:ff`), the reply is addressed to the sender's MAC, and the ICMP frames carry the MACs that ARP just learned.

## You've got it when

You can follow one ping from `lab-ns1` to `lab-ns2`: which route the kernel picks (the connected one, with no gateway), the ARP request and reply you saw in `tcpdump`, and the matching entries in each namespace's `ip neigh`, whose MACs equal the `ip link` MACs of the two veth ends.

## Troubleshooting

- **`RTNETLINK answers: File exists`:** the pair or an address is already there. Run `./run.sh cleanup`, or re-run `./run.sh`, which skips what exists.
- **The ping fails and `ip -br link` shows `NO-CARRIER` or `DOWN`:** one end isn't up. Both ends must be up, including the one in the other namespace.
- **Step 9 prints no packets:** `tcpdump` needs to start before the ping. The script waits one second, but a slow host may need more. Run the manual two-terminal version.
- **`tcpdump: no suitable device found` or a permission error:** run it through `sudo ip netns exec lab-ns2 ...`, since the interface lives in that namespace and the host can't see it.
- **Interface names are limited to 15 characters.** `lab-veth1` fits; longer names fail.
