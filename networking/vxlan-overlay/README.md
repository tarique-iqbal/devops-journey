# VXLAN Overlay

Connect containers on two hosts with a VXLAN tunnel. The two "hosts" are network namespaces on this machine, joined by an ordinary underlay network. The containers share a subnet that exists only inside the tunnel. It is lab 9 of the [networking labs](../README.md) and builds on the bridge and VLAN labs.

New to this topic? Read the [lesson](LESSON.md) first: why an overlay asks the least of the network between hosts, the VXLAN device's options, the bridge and VXLAN forwarding tables and flooding, where the 50 bytes of MTU go and why oversized packets vanish silently, how clusters with more than two hosts fill the tables, and overlays versus routing in Kubernetes.

## What you learn

- What an overlay network is, and why a container subnet can span hosts that only share an IP network
- How a VXLAN device wraps Ethernet frames in UDP, and what the VNI, `local`, `remote` and `dstport` options mean
- How the VXLAN device and the container both plug into a bridge, so the tunnel looks like one more switch port
- How to see the encapsulation on the wire: UDP port 4789 on the underlay, with the container's ARP and ICMP inside
- Why the container MTU must be 50 bytes smaller than the underlay MTU
- How to read the VXLAN forwarding entries and the bridge table

## Key concepts

- **Underlay and overlay:** the underlay is the real network between the hosts, which only needs to deliver IP packets from one host to the other. The overlay is a virtual network built on top of it. Containers on different hosts get addresses in one overlay subnet, and the underlay never sees those addresses.
- **VXLAN (Virtual eXtensible LAN):** a tunnelling protocol that carries Ethernet frames inside UDP packets (standard port 4789). The receiving host unwraps the frame and delivers it as if both ends were on the same switch. It is how many Kubernetes networks, such as Flannel's VXLAN mode, connect pods across nodes.
- **VNI (VXLAN network identifier):** a 24-bit number in the VXLAN header. It separates overlays that share one underlay, as a VLAN ID does. Both ends must use the same VNI (100 here).
- **VTEP (VXLAN tunnel endpoint):** the device that wraps and unwraps frames. Here it is the `lab-vx100` device on each host, with `local` its own underlay address and `remote` the peer's.
- **Encapsulation overhead:** the outer Ethernet, IP, UDP and VXLAN headers add 50 bytes to every frame. A 1500-byte underlay therefore carries 1450-byte container packets, and the container interfaces are set to MTU 1450. Without this, large packets are fragmented or dropped.
- **Point-to-point tunnel:** this lab sets a single `remote` address, so every frame the VXLAN device cannot place (every broadcast, and any MAC not yet learned) goes to that one peer. With more than two hosts, clusters use a multicast group or a table of peers instead.
- **Bridge as the meeting point:** on each host the container's veth and the VXLAN device are ports of the same bridge. The bridge learns the remote container's MAC behind the VXLAN port, exactly as it learns a local one behind a veth.

## Layout

```
 lab-h1 (host 1)                                        lab-h2 (host 2)
 +--------------------------------+                     +--------------------------------+
 | lab-c1  10.200.100.1           |                     | lab-c2  10.200.100.2           |
 |    | veth                      |                     |    | veth                      |
 | lab-ovbr (bridge)              |                     | lab-ovbr (bridge)              |
 |    | lab-vx100 (VNI 100)       |                     |    | lab-vx100 (VNI 100)       |
 | lab-u1  10.200.10.1 ===========|=== UDP 4789 =========|=== lab-u2  10.200.10.2        |
 +--------------------------------+   underlay          +--------------------------------+
```

## Prerequisites

- Linux with `iproute2` (`ip` and `bridge`), `ping` and VXLAN support in the kernel (standard on common distributions)
- `sudo`. Creating namespaces and links needs root.
- `tcpdump` is optional. Without it, Step 7 is skipped and the rest still works.
- Labs 2 to 4 are recommended first. This lab uses its own names and addresses, so it can run next to the others.

## Safety

This lab creates four namespaces (`lab-h1`, `lab-h2`, `lab-c1`, `lab-c2`) with the links and bridges inside them, and deletes them on cleanup. Everything, including the VXLAN devices, the bridges and UDP port 4789, lives inside those namespaces. It doesn't touch the host's interfaces, routes, `ip_forward` or `iptables` rules, and it needs no firewall change. The only effect outside the namespaces is that the kernel may load the `vxlan` module, which stays loaded until reboot and is harmless.

Addresses are `10.200.10.0/24` (underlay) and `10.200.100.0/24` (overlay), which don't clash with the other labs or with Docker's 172.17-172.21.0.0/16.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # delete the four namespaces
```

## Steps

`./run.sh` runs steps 1-8. Step 9 runs only with `./run.sh cleanup`. Steps that create something are skipped if it already exists, so the script is safe to re-run.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools | Verifies `ip`, `bridge`, `sudo` and `ping`, notes whether `tcpdump` is present, and asks for your sudo password once |
| 2 | Create the namespaces | `lab-h1` and `lab-h2` as hosts, `lab-c1` and `lab-c2` as containers |
| 3 | Build the underlay | A veth pair between the hosts with `10.200.10.1` and `10.200.10.2`, then a ping across it |
| 4 | Build the containers and the bridges | A bridge on each host, a veth pair per container, container addresses `10.200.100.1` and `.2`, MTU 1450 |
| 5 | Ping without the tunnel | Fails: the two bridges are not connected |
| 6 | Create the VXLAN tunnel | `ip link add ... type vxlan id 100 local ... remote ... dstport 4789`, plug it into the bridge, then ping through it |
| 7 | Watch the encapsulation | `tcpdump` on the underlay: UDP 4789 with the VNI, and the container's ARP and ICMP inside |
| 8 | Read the forwarding tables | The VXLAN default entry (`00:00:00:00:00:00 dst <peer>`) and the bridge's learned MACs |
| 9 | Clean up | Deletes the four namespaces, which removes every link inside them |

## Running the commands by hand

```bash
for ns in lab-h1 lab-h2 lab-c1 lab-c2; do sudo ip netns add $ns; done
# underlay: a veth pair between the two hosts
sudo ip link add lab-u1 type veth peer name lab-u2
sudo ip link set lab-u1 netns lab-h1; sudo ip link set lab-u2 netns lab-h2
sudo ip netns exec lab-h1 ip addr add 10.200.10.1/24 dev lab-u1
sudo ip netns exec lab-h2 ip addr add 10.200.10.2/24 dev lab-u2
sudo ip netns exec lab-h1 ip link set lab-u1 up; sudo ip netns exec lab-h2 ip link set lab-u2 up
sudo ip netns exec lab-h1 ping -c 1 10.200.10.2
# a bridge on each host, and a container on each bridge
sudo ip netns exec lab-h1 ip link add lab-ovbr type bridge; sudo ip netns exec lab-h1 ip link set lab-ovbr up
sudo ip netns exec lab-h2 ip link add lab-ovbr type bridge; sudo ip netns exec lab-h2 ip link set lab-ovbr up
sudo ip link add lab-c1-port type veth peer name lab-c1-eth
sudo ip link set lab-c1-eth netns lab-c1; sudo ip link set lab-c1-port netns lab-h1
sudo ip netns exec lab-h1 ip link set lab-c1-port master lab-ovbr
sudo ip netns exec lab-h1 ip link set lab-c1-port up
sudo ip netns exec lab-c1 ip addr add 10.200.100.1/24 dev lab-c1-eth
sudo ip netns exec lab-c1 ip link set lab-c1-eth mtu 1450 up
# repeat for lab-c2 / lab-h2 with lab-c2-port, lab-c2-eth and 10.200.100.2
sudo ip netns exec lab-c1 ping -c 1 10.200.100.2                 # fails: nothing joins the bridges
# the tunnel, on each host (swap local and remote on the second)
sudo ip netns exec lab-h1 ip link add lab-vx100 type vxlan id 100 local 10.200.10.1 remote 10.200.10.2 dstport 4789 dev lab-u1
sudo ip netns exec lab-h1 ip link set lab-vx100 master lab-ovbr
sudo ip netns exec lab-h1 ip link set lab-vx100 up
sudo ip netns exec lab-c1 ping -c 3 10.200.100.2                 # works through the tunnel
# in a second terminal, before the ping:
sudo ip netns exec lab-h2 tcpdump -n -i lab-u2 udp port 4789
sudo ip netns exec lab-h1 bridge fdb show dev lab-vx100         # 00:00:00:00:00:00 dst 10.200.10.2
sudo ip netns exec lab-h1 bridge fdb show br lab-ovbr           # container MACs and their ports
for ns in lab-h1 lab-h2 lab-c1 lab-c2; do sudo ip netns delete $ns; done
```

## What the capture shows

```
IP 10.200.10.1.xxxxx > 10.200.10.2.4789: VXLAN, flags [I] (0x08), vni 100
ARP, Request who-has 10.200.100.2 tell 10.200.100.1, length 28
IP 10.200.10.2.xxxxx > 10.200.10.1.4789: VXLAN, flags [I] (0x08), vni 100
ARP, Reply 10.200.100.2 is-at <MAC of lab-c2-eth>, length 28
IP 10.200.10.1.xxxxx > 10.200.10.2.4789: VXLAN, flags [I] (0x08), vni 100
IP 10.200.100.1 > 10.200.100.2: ICMP echo request, id ..., seq 1, length 64
```

Each pair of lines is one underlay packet: the outer IP and UDP header, the VXLAN header with the VNI, then the container's frame. The container addresses appear only inside the VXLAN payload.

## You've got it when

You can explain what the underlay carries (UDP packets between the two host addresses) and what it never sees (the `10.200.100.0/24` addresses). You can find the VNI and port 4789 in the capture, say why the container MTU is 1450, and show where each container's MAC sits in `bridge fdb show` (behind its veth on its own host, behind `lab-vx100` on the other).

## Troubleshooting

- **`RTNETLINK answers: Operation not supported` when creating the VXLAN device:** the kernel has no VXLAN support. Try `sudo modprobe vxlan`, and check `uname -r` and your distribution's kernel modules.
- **Step 6's ping fails:** check that both sides use the same VNI and port, that `local` and `remote` are swapped correctly on the second host (`ip -d link show lab-vx100`), and that the underlay ping in Step 3 works.
- **Step 5 succeeds:** the tunnel exists from an earlier run. Run `./run.sh cleanup` first.
- **Large pings or file transfers hang while small ones work:** an MTU problem. Check that both container interfaces and their veth ports use MTU 1450 (`ip -br link`), or lower the container MTU further if the underlay MTU is below 1500.
- **Step 7 prints no packets:** `tcpdump` needs to start before the ping. The script waits one second, but a slow host may need more. Run the manual two-terminal version.
- **`RTNETLINK answers: File exists`:** an object is already there. Re-run `./run.sh`, which skips what exists, or run `./run.sh cleanup`.
- **Failures in Step 5 are expected.** They are the point of the step, so the script carries on.
