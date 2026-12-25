# iptables NAT and MASQUERADE

Give two namespaces on a bridge access to the internet through the host: a default route to the bridge, host forwarding, `FORWARD` accept rules, a `MASQUERADE` rule and DNS. It is lab 6 of the [networking labs](../README.md). The last lab wraps all of this into a script that does a CNI plugin's job.

New to this topic? Read the [lesson](LESSON.md) first: why each of the four changes is needed and what the ping's failure looks like without it, how MASQUERADE and conntrack translate both directions from one rule, Docker's `FORWARD` policy, and why DNS is a separate step.

## What you learn

- Why a private address like `10.200.0.11` can't reach the internet on its own, and what NAT changes
- How a default route to the bridge sends off-subnet traffic to the host
- What `net.ipv4.ip_forward` and the `FORWARD` chain each decide, and why both are needed
- What `MASQUERADE` does in the `nat` table's `POSTROUTING` chain
- How to give a namespace DNS with `/etc/netns/<name>/resolv.conf`
- How `conntrack` records a translated flow

## Key concepts

- **Gateway on the bridge:** the bridge now has an address, `10.200.0.1/24`. It is the host's interface in the lab subnet and the next hop for the namespaces' default route.
- **Host forwarding:** `net.ipv4.ip_forward=1` lets the host pass a packet that arrived on one interface (the bridge) out of another (the real NIC). Unlike lab 5, this is the host's own setting, so the lab records the original value and restores it on cleanup.
- **`FORWARD` chain:** the `iptables` filter chain that every forwarded packet passes through. If its policy is `DROP` (Docker sets this), forwarded traffic is discarded unless a rule accepts it. The lab adds two rules, one for traffic coming in from the bridge and one for replies going back out to it.
- **NAT (network address translation):** rewriting the addresses in a packet as it crosses a boundary. Private ranges such as `10.0.0.0/8` aren't routed on the internet, so a packet with a private source never gets a reply.
- **MASQUERADE:** a target of the `nat` table's `POSTROUTING` chain that replaces the source address with the outgoing interface's address and remembers the mapping so replies can be translated back. It is source NAT that follows the interface's current address, which suits a laptop with a changing IP.
- **Connection tracking (conntrack):** the kernel table of flows that NAT depends on. Each entry holds the original direction and the reply direction, and the difference between the two is the translation. `ESTABLISHED,RELATED` in a rule means "packets belonging to a flow already in this table".
- **Namespace DNS:** a namespace shares no resolver configuration with the host. `ip netns exec` bind-mounts `/etc/netns/<name>/resolv.conf` over `/etc/resolv.conf` for the command it runs. Pointing it at a public server avoids the host's local resolver, which listens on an address (such as `127.0.0.53`) that doesn't exist inside the namespace.

## Layout

```
 lab-ns1 10.200.0.11 --+                                +-- (internet)
                       |-- lab-br0 10.200.0.1 -- host --+
 lab-ns2 10.200.0.12 --+     (gateway)      forward + MASQUERADE
```

## Prerequisites

- Linux with `iproute2` (`ip` and `bridge`), `iptables` and `ping`
- `sudo`
- A working internet connection on the host
- Optional: `conntrack` (package `conntrack` or `conntrack-tools`) for Step 10, and `getent` for the DNS check in Step 9
- Labs 2 to 5 are recommended first. If lab 4's bridge or an earlier lab's interfaces are still around, the script stops and tells you which lab to clean up.

## Safety

**This lab changes your host's networking state.** It changes two things outside the lab objects:

- `net.ipv4.ip_forward`. The original value is saved to `.ip_forward.orig` in this directory in Step 2 and restored by `./run.sh cleanup`. Docker normally sets it to 1 already, in which case nothing changes.
- Three `iptables` rules, listed below. Each is checked with `iptables -C` before it is added and deleted with `iptables -D` on cleanup, so only these exact rules are touched.

| Table | Chain | Rule |
|-------|-------|------|
| filter | `FORWARD` | `-i lab-br0 -j ACCEPT` |
| filter | `FORWARD` | `-o lab-br0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT` |
| nat | `POSTROUTING` | `-s 10.200.0.0/24 ! -o lab-br0 -j MASQUERADE` |

It also writes `/etc/netns/lab-ns1/resolv.conf` and `/etc/netns/lab-ns2/resolv.conf`, which cleanup removes. It never touches your real interface, its default route or Docker's own rules. The rules and `ip_forward` don't survive a reboot, but the `.ip_forward.orig` file does, so run cleanup rather than relying on a reboot.

The lab uses the legacy `iptables` command. On hosts that use `nftables` (`iptables v1.8.x (nf_tables)`), the command works the same way.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # remove the rules, restore ip_forward, delete the bridge and namespaces
```

Run `./run.sh cleanup` before running the lab a second time. Re-running without it skips the setup, so the "before" tests in Steps 5 to 7 succeed straight away.

## Steps

`./run.sh` runs steps 1-10. Step 11 runs only with `./run.sh cleanup`.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools | Verifies `ip`, `bridge`, `iptables`, `sudo` and `ping`, and stops on leftovers from earlier labs |
| 2 | Record and inspect the host state | Saves the original `ip_forward`, then prints the `FORWARD` policy and the `nat` `POSTROUTING` rules |
| 3 | Build the bridge network | Two namespaces, the bridge `lab-br0` with gateway `10.200.0.1/24`, and a veth pair per namespace |
| 4 | Configure the namespaces | Addresses `10.200.0.11` and `.12`, loopback up, default route via `10.200.0.1` |
| 5 | Test before any host change | The gateway answers; `8.8.8.8` doesn't |
| 6 | Turn on IP forwarding | `sysctl -w net.ipv4.ip_forward=1`; the ping still fails because the source address is private |
| 7 | Accept forwarded traffic | Two `FORWARD` rules for `lab-br0`; the ping still fails because nothing translates the source |
| 8 | Add the MASQUERADE rule | The source is rewritten and `8.8.8.8` replies |
| 9 | Give the namespaces DNS | `/etc/netns/<ns>/resolv.conf`, then resolve and ping `example.com` |
| 10 | Look at the translation | Rule packet counters and `conntrack -L` for a live ping |
| 11 | Clean up | Deletes the three rules, restores `ip_forward`, removes the `resolv.conf` files, the bridge and the namespaces |

## Running the commands by hand

```bash
cat /proc/sys/net/ipv4/ip_forward                              # note the original value
sudo ip netns add lab-ns1; sudo ip netns add lab-ns2
sudo ip link add lab-br0 type bridge
sudo ip addr add 10.200.0.1/24 dev lab-br0                     # the gateway address
sudo ip link set lab-br0 up
sudo ip link add lab-v1 type veth peer name lab-v1-br
sudo ip link add lab-v2 type veth peer name lab-v2-br
sudo ip link set lab-v1 netns lab-ns1; sudo ip link set lab-v2 netns lab-ns2
sudo ip link set lab-v1-br master lab-br0 up
sudo ip link set lab-v2-br master lab-br0 up
sudo ip netns exec lab-ns1 ip addr add 10.200.0.11/24 dev lab-v1
sudo ip netns exec lab-ns2 ip addr add 10.200.0.12/24 dev lab-v2
sudo ip netns exec lab-ns1 ip link set lab-v1 up            # likewise lo and lab-v2
sudo ip netns exec lab-ns1 ip route add default via 10.200.0.1
sudo ip netns exec lab-ns2 ip route add default via 10.200.0.1
sudo ip netns exec lab-ns1 ping -c 2 8.8.8.8                   # fails
sudo sysctl -w net.ipv4.ip_forward=1
sudo iptables -I FORWARD -i lab-br0 -j ACCEPT
sudo iptables -I FORWARD -o lab-br0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
sudo iptables -t nat -A POSTROUTING -s 10.200.0.0/24 ! -o lab-br0 -j MASQUERADE
sudo ip netns exec lab-ns1 ping -c 2 8.8.8.8                   # works
sudo mkdir -p /etc/netns/lab-ns1
echo "nameserver 8.8.8.8" | sudo tee /etc/netns/lab-ns1/resolv.conf
sudo ip netns exec lab-ns1 ping -c 2 example.com               # works by name
sudo conntrack -L -p icmp                                      # the translated flow
# clean up: delete the three rules with -D, restore ip_forward, then delete the links and namespaces
```

## You've got it when

You can say why the ping failed at each stage: before forwarding, the host wouldn't pass the packet on. With forwarding on but no `FORWARD` accept rule, a firewall policy of `DROP` could discard it. With both, the packet left with a private source address and no reply could return. `MASQUERADE` fixes that, and `conntrack -L` shows the original `10.200.0.11` flow and the reply addressed to the host's own address. You can also explain why DNS needed a separate step.

## Troubleshooting

- **The gateway ping in Step 5 fails:** the host's `INPUT` firewall (for example `ufw`) may be dropping traffic from `lab-br0`. Allow it with `sudo iptables -I INPUT -i lab-br0 -j ACCEPT` (and delete it afterwards), or continue: the later steps don't need the gateway ping.
- **The ping fails even after Step 8:** check that the host itself has internet access, that `sudo iptables -t nat -S POSTROUTING` lists the rule, and that the `FORWARD` rules from Step 7 are at the top of `sudo iptables -S FORWARD`. A `DOCKER-USER` rule or another firewall tool (`firewalld`, `ufw`) may be dropping the traffic first.
- **The name doesn't resolve but pings by IP work:** UDP port 53 to `8.8.8.8` may be blocked on your network. Change `DNS_SERVER` in `run.sh` to your network's resolver.
- **`conntrack` finds nothing:** the entry expires seconds after the ping ends. Step 10 keeps a ping running; if the table is still empty, check that `conntrack` is installed and run it with `sudo`.
- **Tests succeed in Steps 5 to 7 on a second run:** the earlier setup is still in place. Run `./run.sh cleanup` first.
- **The script stops about an earlier lab:** run that lab's `./run.sh cleanup` (for example `../linux-bridge` or `../ip-forwarding-routing`) and start again.
- **Failures in Steps 5 to 7 are expected.** They show what each missing piece costs, so the script carries on.
