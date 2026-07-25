# Linux Bridge

Connect two network namespaces through a Linux bridge instead of a direct cable, then ping between them and read the bridge's forwarding table to see which port holds which MAC address. It is lab 4 of the [networking labs](../README.md). The next lab adds a router between two subnets and `ip_forward`.

## What you learn

- What a Linux bridge is and how `ip link add ... type bridge` creates one
- How `ip link set <dev> master <bridge>` plugs an interface in as a bridge port
- Why the bridge needs no IP address to forward frames between its ports
- How a bridge learns MACs: `bridge link` shows the ports and `bridge fdb show` shows the forwarding table
- Why bridged traffic can be dropped by `iptables` (the `br_netfilter` setting), and how to tell

## Key concepts

- **Linux bridge:** a virtual layer 2 switch in the kernel. It connects interfaces (ports) into one broadcast domain and forwards Ethernet frames between them by MAC address. Docker's `docker0` and the `br-<id>` networks are Linux bridges, and many CNI plugins use one.
- **Bridge port:** an interface attached to the bridge with `master <bridge>`. A port is in one bridge at a time, and the bridge handles its frames, not the host's IP stack.
- **Forwarding database (FDB):** the bridge's MAC table. For every frame it records the source MAC against the port it came in on. A frame for a known MAC goes only to that port. A frame for an unknown MAC, or a broadcast such as an ARP request, is flooded to every other port. `bridge fdb show br <bridge>` prints it.
- **Layer 2 versus layer 3:** the bridge works on MAC addresses only and has no IP. The two namespaces reach each other because they share one subnet (`10.200.0.0/24`), so ARP and ping work across the switch. Routing between different subnets is lab 5.
- **Bridge-side and namespace-side veth ends:** each namespace gets a veth pair. One end sits in the namespace and carries the IP address, and the other end is a port on the bridge in the host and carries nothing.
- **`br_netfilter`:** a kernel module that sends bridged frames through `iptables`. When `net.bridge.bridge-nf-call-iptables` is 1 (Docker usually loads the module), the `FORWARD` chain also sees frames that only cross the bridge, and Docker's default `FORWARD` policy of `DROP` can drop them.

## Prerequisites

- Linux with `iproute2` (`ip` and `bridge`) and `ping`
- `sudo`. Creating namespaces, bridges and links needs root.
- `iptables` is used only if `bridge-nf-call-iptables` is 1 (see Safety).
- Labs 2 and 3 first are recommended. This lab reuses the namespace names and `10.200.0.0/24`. If the veth pair from lab 3 is still in `lab-ns1`, run `../veth-pairs/run.sh cleanup` first. The script stops and tells you.

## Safety

This lab creates two namespaces (`lab-ns1`, `lab-ns2`), one bridge (`lab-br0`) and two veth pairs (`lab-v1`/`lab-v1-br`, `lab-v2`/`lab-v2-br`), and deletes them on cleanup. It doesn't change your real interfaces, routes or `ip_forward`.

The one possible firewall change is Step 7. If `bridge-nf-call-iptables` is 1, it inserts a single rule, `iptables -I FORWARD -i lab-br0 -o lab-br0 -j ACCEPT`, which only matches traffic entering and leaving the lab bridge. Cleanup deletes exactly that rule with `iptables -D`. If the setting is off, no rule is added.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # delete the bridge, both namespaces and the firewall rule
```

## Steps

`./run.sh` runs steps 1-8. Step 9 runs only with `./run.sh cleanup`. Steps that create something are skipped if it already exists, so the script is safe to re-run.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools | Verifies `ip`, `bridge`, `sudo` and `ping`, asks for your sudo password once, and stops if lab 3's veth pair is still in `lab-ns1` |
| 2 | Create the namespaces | `ip netns add` for `lab-ns1` and `lab-ns2` |
| 3 | Create the bridge | `ip link add lab-br0 type bridge` and bring it up; it has no IP address |
| 4 | Connect the namespaces to the bridge | A veth pair per namespace: one end moved into the namespace, the other plugged into `lab-br0` with `master` |
| 5 | Assign addresses and bring the interfaces up | `10.200.0.1/24` in `lab-ns1` and `10.200.0.2/24` in `lab-ns2`, plus `lo` |
| 6 | Inspect the bridge and its ports | `ip link show master lab-br0` and `bridge link show`: two ports in the forwarding state |
| 7 | Allow bridged traffic through the firewall, if needed | Adds one `FORWARD` accept rule only when `bridge-nf-call-iptables` is 1 |
| 8 | Ping through the bridge and read the forwarding table | `lab-ns1` pings `lab-ns2`, then `bridge fdb show br lab-br0` lists each learned MAC and its port |
| 9 | Clean up | Removes the rule if added, the bridge-side ends, the bridge and both namespaces |

## Running the commands by hand

```bash
sudo ip netns add lab-ns1
sudo ip netns add lab-ns2
sudo ip link add lab-br0 type bridge                          # the virtual switch
sudo ip link set lab-br0 up
sudo ip link add lab-v1 type veth peer name lab-v1-br         # one cable per namespace
sudo ip link add lab-v2 type veth peer name lab-v2-br
sudo ip link set lab-v1 netns lab-ns1                         # namespace end goes inside
sudo ip link set lab-v2 netns lab-ns2
sudo ip link set lab-v1-br master lab-br0                     # other end becomes a bridge port
sudo ip link set lab-v2-br master lab-br0
sudo ip link set lab-v1-br up
sudo ip link set lab-v2-br up
sudo ip netns exec lab-ns1 ip addr add 10.200.0.1/24 dev lab-v1
sudo ip netns exec lab-ns2 ip addr add 10.200.0.2/24 dev lab-v2
sudo ip netns exec lab-ns1 ip link set lab-v1 up
sudo ip netns exec lab-ns2 ip link set lab-v2 up
bridge link show                                              # the two ports and their state
cat /proc/sys/net/bridge/bridge-nf-call-iptables              # 1 means iptables sees bridged traffic
sudo ip netns exec lab-ns1 ping -c 3 10.200.0.2
bridge fdb show br lab-br0                                    # learned MACs and the ports they sit on
sudo ip netns exec lab-ns1 ip -br link show lab-v1            # compare these MACs with the fdb
# clean up (the sysctl line only matters if you added the rule)
sudo ip link delete lab-v1-br
sudo ip link delete lab-v2-br
sudo ip link delete lab-br0 type bridge
sudo ip netns delete lab-ns1
sudo ip netns delete lab-ns2
```

## You've got it when

You can explain how the bridge forwarded the ping: the ARP request was flooded to all ports because the bridge hadn't learned the MAC yet, the reply went to a single port, and `bridge fdb show` now lists each namespace end's MAC against the port it sits behind. You can also say why the bridge needs no IP address.

## Troubleshooting

- **The ping fails and `bridge-nf-call-iptables` is 1:** Docker's `FORWARD` policy is dropping bridged frames. Step 7 adds the accept rule, or add it by hand: `sudo iptables -I FORWARD -i lab-br0 -o lab-br0 -j ACCEPT`.
- **The script stops about lab 3:** `lab-veth1` is still in `lab-ns1`. Run `../veth-pairs/run.sh cleanup` and start again.
- **`bridge fdb show` lists only `permanent` entries:** no traffic has crossed the bridge yet, or the entries have aged out (about 5 minutes). Ping again and re-run it.
- **`RTNETLINK answers: File exists`:** an object is already there. Re-run `./run.sh`, which skips what exists, or run `./run.sh cleanup`.
- **The bridge ports show `disabled` or `blocking`:** the link isn't up. Both the bridge and each port must be up.
