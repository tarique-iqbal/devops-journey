# Linux Network Inspection

A read-only tour of how a Linux host sees its network: interfaces, IP addresses, the routing table, and the ARP/neighbor table. It is lab 1 of the [networking labs](../README.md); the later labs (namespaces, veth pairs, bridges, NAT) build on these commands.

## What you learn

- Read `ip link`, `ip addr`, `ip route` and `ip neigh` and know what each column means
- Ask the kernel which route a packet takes with `ip route get`, without sending anything
- See ARP at work: the default gateway's MAC address in the neighbor table

## Key concepts

- **Network interface:** a point where the host attaches to a network. It can be physical (an Ethernet or Wi-Fi card) or virtual (loopback `lo`, a Linux bridge, one end of a veth pair, a VPN tunnel). Each interface has a name, an up/down state, an MTU (the largest frame it sends) and, for most types, a MAC address. `ip link` shows interfaces at layer 2.
- **MAC address:** a 48-bit hardware address such as `34:e1:2d:1e:d1:10`, used to deliver frames between devices on the same link. It only matters on the local network segment and is rewritten at every router hop.
- **IP address:** a layer 3 address such as `192.168.2.128` that identifies a host across networks. An interface can have several. It is written with a prefix length (`/24`), which splits it into a network part (which subnet) and a host part (which device on it). `ip addr` shows them.
- **Subnet and prefix length:** the set of addresses that share the same network part. Hosts in the same subnet are on-link, which means they can be reached directly with no router. For `192.168.2.128/24` that is `192.168.2.0` to `192.168.2.255`.
- **Routing table:** the kernel's list of rules that answers "where do I send a packet for this destination?". Each route has a destination prefix, an outgoing interface and, for remote networks, a next-hop gateway (`via`). A route marked `scope link` is directly connected. The kernel picks the most specific (longest prefix) match, and `default` (`0.0.0.0/0`) catches everything else. `ip route` shows it, and `ip route get` shows the answer for one address.
- **Default gateway:** the router named by the `default via` route. Packets for any destination without a more specific route are handed to it, and it forwards them toward the internet.
- **ARP and the neighbor table:** an Ethernet frame needs a destination MAC, but routing only gives an IP next hop. ARP (Address Resolution Protocol, ND for IPv6) asks the local link "who has this IP?", and the owner replies with its MAC. The kernel caches the answers in the neighbor table, and `ip neigh` shows it. Entries age through states: `REACHABLE` (recently confirmed), `STALE` (known but not recently confirmed), `DELAY`/`PROBE` (being re-checked) and `FAILED` (no answer).

How they fit together: the routing table picks the next-hop IP and the outgoing interface, the neighbor table turns that next-hop IP into a MAC address, and the interface sends the frame to that MAC.

## Prerequisites

- Linux with `iproute2` (the `ip` command) and `ping`
- A default route (a working network connection) for Step 7
- No root, no AWS, nothing to install

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # nothing to clean up, this lab changes no system state
```

## Steps

`./run.sh` runs steps 1-8. The lab is read-only apart from one `ping`.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools | Verifies that `ip` and `ping` are installed |
| 2 | Inspect the interfaces | `ip -br link` and `ip link show`: devices, state flags and MAC addresses |
| 3 | Inspect the IP addresses | `ip -br addr` and `ip -4 addr show`: which address and prefix length sit on which interface |
| 4 | Inspect the routing table | `ip route`: the default route and the directly connected subnets |
| 5 | Ask which route a packet to 8.8.8.8 takes | `ip route get 8.8.8.8`: next hop, outgoing interface and source address |
| 6 | Inspect the neighbor table | `ip neigh`: IP to MAC mappings and their states |
| 7 | Ping the default gateway | Shows the gateway's neighbor entry before and after one ping |
| 8 | Summarize the path | Prints a one-sentence answer: interface, source address and next hop for 8.8.8.8 |

## Running the commands by hand

```bash
ip -br link                 # one line per device: name, state, MAC, flags
ip -br addr                 # one line per device: addresses with prefix length
ip route                    # routing table; 'default via' is the gateway
ip route get 8.8.8.8        # which route, interface and source address a packet would use
ip neigh                    # IP to MAC table filled in by ARP
ping -c 1 <gateway-ip>      # then run 'ip neigh' again and find the gateway's entry
```

## Reading the output

- **Interface flags:** `UP` means enabled by an administrator, `LOWER_UP` means a link is present. `NO-CARRIER` with `UP` means enabled but nothing connected (for example an unplugged cable).
- **Addresses, routes and neighbor states** are defined under Key concepts above.

Virtual devices show up too. If Docker runs on the host you will see `docker0`, `br-<id>` bridges and `veth...` interfaces; they are the same kinds of objects you build by hand in the next labs.

## You've got it when

You can say, for a packet to 8.8.8.8, which interface it leaves through, which source address it carries, and which next-hop MAC the host must know, and you can find that MAC in the neighbor table.

## Troubleshooting

- **Step 7 says there is no default route:** you have no working network connection, so there is no gateway to ping. Connect and run again.
- **The ping gets no reply:** some networks drop ICMP. The script carries on, and the neighbor entry still shows whether ARP worked.
- **The gateway entry already exists in Step 7:** it is normal on a busy host. Compare the state before and after the ping (for example `STALE` to `REACHABLE`).
