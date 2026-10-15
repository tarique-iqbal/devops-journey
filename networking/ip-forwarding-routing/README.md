# IP Forwarding and Routing

Put a router namespace between two subnets. Ping fails with forwarding off, works with it on, and fails again when the return route is missing. It is lab 5 of the [networking labs](../README.md). The next lab uses these ideas to give the namespaces internet access with NAT.

## What you learn

- Why hosts on different subnets need a router, and what a default route does
- What `net.ipv4.ip_forward` controls, and why a Linux host doesn't forward by default
- That `ip_forward` is a per-namespace setting, so a router namespace can forward without touching the host
- Why every side needs a route back: a request that arrives can still go unanswered
- How to read a ping's TTL to see that a router handled the packet

## Key concepts

- **Subnet boundary:** a host sends directly only to addresses in its own subnet. For anything else it needs a route that names a next hop (a gateway) inside its own subnet.
- **Default route:** `default via <gateway>`, the route used when nothing more specific matches. Here `lab-ns1` sends everything outside `10.200.1.0/24` to the router at `10.200.1.1`.
- **Router:** a machine with an interface in each subnet that passes packets between them. In Linux that is any host (or namespace) with forwarding enabled and routes for both sides.
- **`net.ipv4.ip_forward`:** the sysctl that lets the kernel forward a packet that arrived on one interface out of another. At 0 (the default for a new namespace) the router receives the packet and drops it. At 1 it forwards by its routing table.
- **Per-namespace sysctl:** every network namespace has its own `ip_forward`. Setting it inside `lab-router` leaves the host's value alone, so this lab changes no host networking settings.
- **Return route:** a reply is a new packet with the addresses swapped, so the destination needs a route back to the sender's subnet. A missing return route is a common cause of "the request arrives but there is no answer".
- **TTL:** a counter in the IP header that every router decrements by one. A direct ping reply has TTL 64, and one that crossed the router shows 63.

## Layout

```
 10.200.1.0/24                     10.200.2.0/24
 lab-ns1                lab-router                lab-ns2
 lab-a1  ------ lab-r1 [forwarding] lab-r2 ------ lab-b2
 .1.2             .1.1            .2.1             .2.2
```

## Prerequisites

- Linux with `iproute2` (the `ip` command) and `ping`
- `sudo`. Creating namespaces and links needs root.
- Labs 2 to 4 are recommended first. This lab reuses `lab-ns1` and `lab-ns2`. If an earlier lab left its interfaces in them, the script stops and tells you which lab to clean up.

## Safety

This lab creates three namespaces (`lab-ns1`, `lab-ns2`, `lab-router`) and two veth pairs, and deletes them on cleanup. Subnets are `10.200.1.0/24` and `10.200.2.0/24`, which don't clash with Docker's 172.17-172.21.0.0/16. It doesn't change your real interfaces, routes, `iptables` rules or the host's `ip_forward`: Step 7 prints the host value before and after to show it's untouched.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # delete the three namespaces
```

## Steps

`./run.sh` runs steps 1-8. Step 9 runs only with `./run.sh cleanup`. Steps that create something are skipped if it already exists, so the script is safe to re-run.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools | Verifies `ip`, `sudo` and `ping`, and stops if an earlier lab left interfaces in `lab-ns1` or `lab-ns2` |
| 2 | Create the namespaces | `ip netns add` for `lab-ns1`, `lab-ns2` and `lab-router` |
| 3 | Connect each host to the router | A veth pair from each host namespace to the router namespace |
| 4 | Assign addresses and bring the interfaces up | One subnet per side, with the router holding `.1` in both |
| 5 | Ping before any routes exist | Fails at once with "Network is unreachable" |
| 6 | Add default routes and ping with forwarding off | The packet reaches the router, which drops it because `ip_forward` is 0 |
| 7 | Turn forwarding on and ping again | `sysctl -w net.ipv4.ip_forward=1` in `lab-router`; the ping works with TTL 63 |
| 8 | Break the return route | Delete `lab-ns2`'s default route: the request arrives but there is no reply; then restore it |
| 9 | Clean up | Deletes the three namespaces, which removes the veth pairs and the router's sysctl |

## Running the commands by hand

```bash
for ns in lab-ns1 lab-ns2 lab-router; do sudo ip netns add $ns; done
sudo ip link add lab-a1 type veth peer name lab-r1
sudo ip link add lab-b2 type veth peer name lab-r2
sudo ip link set lab-a1 netns lab-ns1
sudo ip link set lab-r1 netns lab-router
sudo ip link set lab-b2 netns lab-ns2
sudo ip link set lab-r2 netns lab-router
sudo ip netns exec lab-ns1 ip addr add 10.200.1.2/24 dev lab-a1
sudo ip netns exec lab-router ip addr add 10.200.1.1/24 dev lab-r1
sudo ip netns exec lab-ns2 ip addr add 10.200.2.2/24 dev lab-b2
sudo ip netns exec lab-router ip addr add 10.200.2.1/24 dev lab-r2
# bring every interface up (lo and the four veth ends) with: ip link set <dev> up
sudo ip netns exec lab-ns1 ping -c 1 10.200.2.2                     # Network is unreachable
sudo ip netns exec lab-ns1 ip route add default via 10.200.1.1
sudo ip netns exec lab-ns2 ip route add default via 10.200.2.1
sudo ip netns exec lab-ns1 ping -c 2 10.200.2.2                     # no reply: forwarding is 0
sudo ip netns exec lab-router sysctl -w net.ipv4.ip_forward=1
sudo ip netns exec lab-ns1 ping -c 2 10.200.2.2                     # works, ttl=63
sudo ip netns exec lab-ns2 ip route del default                     # break the way back
sudo ip netns exec lab-ns1 ping -c 2 10.200.2.2                     # no reply again
for ns in lab-ns1 lab-ns2 lab-router; do sudo ip netns delete $ns; done
```

## You've got it when

You can explain the three failures in order: "Network is unreachable" (no route at the sender), a silent timeout (the router received the packet but `ip_forward` was 0), and a second timeout (the request got through but the destination had no route back). You can also say why the working ping shows TTL 63 and why the host's own `ip_forward` never changed.

## Troubleshooting

- **The script stops about interfaces from an earlier lab:** run that lab's `./run.sh cleanup` (for example `../veth-pairs` or `../linux-bridge`) and start again.
- **Step 7's ping still fails:** check the forwarding value inside the router, `sudo ip netns exec lab-router sysctl net.ipv4.ip_forward`, and that every interface is up with `ip -br addr` in each namespace.
- **Step 5 succeeds:** a default route from an earlier run is still there. The script removes it at the start of the step, so re-run it.
- **`RTNETLINK answers: File exists`:** an object is already there. Re-run `./run.sh`, which skips what exists, or run `./run.sh cleanup`.
- **Failures in Steps 5, 6 and 8 are expected.** They are the point of those steps, so the script carries on.
