# VLANs on a Bridge

Split one virtual switch into isolated VLANs. Two endpoints share VLAN 10, one sits in VLAN 20, and a trunk port carries tagged traffic. All four have addresses in the same subnet, so you see that the VLAN, and not the IP address, decides who can talk. It is lab 8 of the [networking labs](../README.md) and builds on the bridge lab.

## What you learn

- What a VLAN is and how it separates traffic at layer 2 on one switch
- How to turn a Linux bridge into a VLAN-aware switch with `vlan_filtering 1`
- The difference between an access port (untagged, one VLAN) and a trunk port (tagged, several VLANs)
- How `bridge vlan add ... pvid untagged` and `bridge vlan add ... vid N` configure each kind
- How an endpoint joins a VLAN with an 802.1Q sub-interface (`ip link add link ... type vlan id N`)
- How to see the tag on the wire with `tcpdump -e`, and where the switch removes it

## Key concepts

- **VLAN (virtual LAN):** a logical broadcast domain on a shared switch. Ports in different VLANs can't exchange frames, even when their IP addresses are in the same subnet, because the switch never delivers a frame to a port outside its VLAN. Routing is what connects VLANs (see the forwarding lab).
- **VLAN ID (VID):** a number from 1 to 4094 that names a VLAN. Every frame belongs to exactly one VLAN, and VLAN 1 is the default.
- **802.1Q tag:** a 4-byte field inserted into an Ethernet frame to carry its VLAN ID across a link. A frame with a tag is tagged. A frame without one is untagged and belongs to whichever VLAN the receiving port assigns.
- **Access port:** a switch port that belongs to one VLAN and carries untagged frames. The switch adds the VLAN when a frame comes in and removes the tag when it goes out, so the endpoint never knows VLANs exist. In Linux: `bridge vlan add dev <port> vid 10 pvid untagged`.
- **PVID (port VLAN ID):** the VLAN given to untagged frames that arrive on a port. `pvid` sets it, and `untagged` strips the tag when frames leave the port.
- **Trunk port:** a port that carries several VLANs, with the tags kept. It joins two switches, or a switch and a host that understands VLANs. In Linux: `bridge vlan add dev <port> vid 10` and again for each VLAN, with no `pvid` or `untagged`.
- **`vlan_filtering`:** the bridge option that makes the bridge enforce VLANs. Without it a Linux bridge ignores tags and treats all ports as one domain.
- **VLAN sub-interface:** a virtual interface on top of a real one that sends and accepts only frames of one VLAN, adding or removing the tag itself. Hypervisors and servers use these to join a trunk.
- **VLAN-aware forwarding database:** with filtering on, the bridge records each learned MAC together with its VLAN, so the same MAC can exist in two VLANs without a clash.

## Layout

```
   lab-va1 .1 (VLAN 10)   lab-va2 .2 (VLAN 10)   lab-vb1 .3 (VLAN 20)   lab-vt .4 (trunk, tagged 10)
        | access               | access               | access                 | trunk (10, 20 tagged)
   +----+----------------------+----------------------+------------------------+----+
   |                    lab-vbr  (vlan_filtering 1)   in namespace lab-sw             |
   +----------------------------------------------------------------------------------+
   all four endpoints use addresses in 10.200.30.0/24
```

## Prerequisites

- Linux with `iproute2` (`ip` and `bridge`) and `ping`; the `8021q` module is loaded automatically when the sub-interface is created
- `sudo`. Creating namespaces and links needs root.
- `tcpdump` is optional. Without it, Step 9 is skipped and the rest still works.
- Lab 4 (the bridge) first is recommended. This lab uses its own names and addresses, so it can run next to the others.

## Safety

This lab creates five namespaces (`lab-sw`, `lab-va1`, `lab-va2`, `lab-vb1`, `lab-vt`) with the links and the bridge inside them, and deletes them on cleanup. The bridge lives in `lab-sw`, not in your host namespace. It doesn't touch the host's interfaces, routes, `ip_forward` or `iptables` rules. The only effect outside the namespaces is that the kernel may load the `8021q` module, which stays loaded until reboot and is harmless.

Addresses are in `10.200.30.0/24`, which doesn't clash with the other labs or with Docker's 172.17-172.21.0.0/16.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # delete the five namespaces
```

## Steps

`./run.sh` runs steps 1-10. Step 11 runs only with `./run.sh cleanup`. Steps that create something are skipped if it already exists, so the script is safe to re-run. Run `./run.sh cleanup` first if you want to see the "before VLANs" results of Step 6 again.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools | Verifies `ip`, `bridge`, `sudo` and `ping`, notes whether `tcpdump` is present, and asks for your sudo password once |
| 2 | Create the namespaces | The switch `lab-sw` and four endpoints |
| 3 | Create the VLAN-aware bridge | `ip link add lab-vbr type bridge vlan_filtering 1` in `lab-sw` |
| 4 | Plug in the endpoints | A veth pair per endpoint, the switch end plugged into the bridge; every port starts in VLAN 1 |
| 5 | Assign addresses | `10.200.30.1` to `.3` on the access endpoints, and `.4` on the trunk endpoint's VLAN 10 sub-interface |
| 6 | Show that all ports share VLAN 1 | Before any VLAN is set, `lab-va1` reaches both `lab-va2` and `lab-vb1` |
| 7 | Assign the VLANs | Access ports for VLAN 10 and 20 with `pvid untagged`, and a trunk port carrying 10 and 20 tagged |
| 8 | Test the isolation | Same VLAN works, different VLANs fail although the subnet is the same, and the trunk endpoint reaches VLAN 10 |
| 9 | Watch the VLAN tags | `tcpdump -e` on the trunk endpoint shows `vlan 10`, and on an access port the same frames have no tag |
| 10 | Read the VLAN and forwarding tables | `bridge vlan show`, and `bridge fdb show` with the VLAN on every learned MAC |
| 11 | Clean up | Deletes the five namespaces, which removes every link inside them |

## Running the commands by hand

```bash
for ns in lab-sw lab-va1 lab-va2 lab-vb1 lab-vt; do sudo ip netns add $ns; done
sudo ip netns exec lab-sw ip link add lab-vbr type bridge vlan_filtering 1
sudo ip netns exec lab-sw ip link set lab-vbr up
# one cable per endpoint (shown for lab-va1; repeat for va2, vb1 and vt)
sudo ip link add lab-va1-eth type veth peer name lab-va1-sw
sudo ip link set lab-va1-eth netns lab-va1; sudo ip link set lab-va1-sw netns lab-sw
sudo ip netns exec lab-sw ip link set lab-va1-sw master lab-vbr
sudo ip netns exec lab-sw ip link set lab-va1-sw up; sudo ip netns exec lab-va1 ip link set lab-va1-eth up
sudo ip netns exec lab-va1 ip addr add 10.200.30.1/24 dev lab-va1-eth
# trunk endpoint: an 802.1Q sub-interface for VLAN 10
sudo ip netns exec lab-vt ip link add link lab-vt-eth name lab-vt-eth.10 type vlan id 10
sudo ip netns exec lab-vt ip addr add 10.200.30.4/24 dev lab-vt-eth.10
sudo ip netns exec lab-vt ip link set lab-vt-eth.10 up
# VLANs: drop the default VLAN 1, then add the real ones
sudo ip netns exec lab-sw bridge vlan del dev lab-va1-sw vid 1
sudo ip netns exec lab-sw bridge vlan add dev lab-va1-sw vid 10 pvid untagged     # access, VLAN 10
sudo ip netns exec lab-sw bridge vlan add dev lab-vb1-sw vid 20 pvid untagged     # access, VLAN 20
sudo ip netns exec lab-sw bridge vlan add dev lab-vt-sw vid 10                    # trunk: tagged 10
sudo ip netns exec lab-sw bridge vlan add dev lab-vt-sw vid 20                    # trunk: tagged 20
sudo ip netns exec lab-sw bridge vlan show
sudo ip netns exec lab-va1 ping -c 2 10.200.30.2        # same VLAN: works
sudo ip netns exec lab-va1 ping -c 2 10.200.30.3        # VLAN 20: fails
sudo ip netns exec lab-vt tcpdump -n -e -i lab-vt-eth icmp          # shows "vlan 10"
sudo ip netns exec lab-sw bridge fdb show br lab-vbr    # MACs with their VLANs
for ns in lab-sw lab-va1 lab-va2 lab-vb1 lab-vt; do sudo ip netns delete $ns; done
```

## What the capture shows

On the trunk endpoint, `tcpdump -e` prints the VLAN with each frame:

```
<MAC of lab-vt-eth> > <MAC of lab-va1-eth>, ethertype 802.1Q (0x8100), length 102: vlan 10, p 0, ethertype IPv4, 10.200.30.4 > 10.200.30.1: ICMP echo request ...
```

On `lab-va1-eth` the same ping arrives as ordinary frames, `ethertype IPv4 (0x0800)`, with no `vlan`, because the access port removes the tag on the way out.

## You've got it when

You can explain why `lab-va1` reaches `lab-va2` but not `lab-vb1`, although all three are in one subnet, and what an unanswered ARP request looks like. You can say what `pvid untagged` does on an access port and why the trunk port has neither flag, and you can point to the `vlan 10` tag in the capture on the trunk and its absence on the access port.

## Troubleshooting

- **All pings work after Step 7:** the VLAN rules were not applied, or `vlan_filtering` is off. Check `ip -d link show lab-vbr` in `lab-sw` for `vlan_filtering 1`, and `bridge vlan show` for the ports.
- **Step 6's ping to `lab-vb1` fails:** the VLANs are left over from an earlier run. Run `./run.sh cleanup` first to see the "before" picture.
- **The trunk endpoint's ping fails:** check that `lab-vt-sw` carries VID 10 and that `lab-vt-eth.10` is up and has `10.200.30.4`. A trunk port without the VLAN drops the tagged frames.
- **`RTNETLINK answers: Operation not supported` creating the VLAN sub-interface:** the kernel lacks the `8021q` module. Try `sudo modprobe 8021q`.
- **`bridge vlan add` complains the device is not a bridge port:** the port was not plugged into `lab-vbr` first. Re-run Step 4.
- **`RTNETLINK answers: File exists`:** an object is already there. Re-run `./run.sh`, which skips what exists, or run `./run.sh cleanup`.
- **Failures in Step 8 are expected.** They are the point of the step, so the script carries on.
