# Bridge CNI in Bash

The milestone of the networking labs: `cni.sh`, a shell script with `add` and `del` commands that does what a bridge CNI plugin does. It creates a bridge, attaches namespaces to it with veth pairs, hands out IP addresses, and gives the namespaces internet access through NAT. It is lab 7 of the [networking labs](../README.md) and uses everything from labs 1 to 6.

New to this topic? Read the [lesson](LESSON.md) first: what the runtime does and what the plugin does, the CNI contract compared with `cni.sh`, each `add` command traced back to labs 2 to 6, shared versus per-attachment state, IPAM and leaked addresses, why DEL must tolerate missing pieces, and how real plugins such as kindnet differ.

## What you learn

- That a CNI plugin is automation of the commands you ran by hand: bridge, veth pair, address, route, NAT
- What a plugin's `ADD` and `DEL` operations must do, and what they must leave alone (the shared bridge)
- How to allocate IP addresses from a simple file and release them again
- How to make setup idempotent and split it into one-time host setup and per-namespace work
- How to check that a teardown left nothing behind

## Key concepts

- **CNI (Container Network Interface):** a specification for plugins that a container runtime calls to set up a container's network. The runtime creates the network namespace and calls the plugin with `ADD` (give this namespace an interface) and later `DEL` (take it away). The plugin returns the assigned address.
- **Bridge plugin:** the simplest CNI plugin. It creates (or reuses) a bridge on the host, creates a veth pair per container with one end in the container's namespace and the other on the bridge, assigns an address, and sets a default route through the bridge. Kubernetes' default networks and Docker's default bridge work this way.
- **IPAM (IP address management):** allocating addresses to attachments and releasing them again. Real plugins delegate to an IPAM plugin; here a plain file holds one `<netns> <name> <ip> <created>` line per attachment, and a lock stops two commands from receiving the same address.
- **Shared versus per-namespace state:** the bridge, `ip_forward` and the NAT rules are shared by every attachment, so `add` creates them only if missing and `del` leaves them alone. Only `reset` removes them.
- **Idempotency:** running `add` twice for the same namespace reports the existing attachment instead of failing or creating a second interface. This matters because runtimes retry.
- **Naming rules:** namespaces must start with `lab-` and the name is 1 to 8 lowercase letters or digits, so the plugin can only touch lab objects. The host end of each veth pair is `lab-h-<name>`, and the namespace end is `eth0`.

## What `cni.sh` does

`./cni.sh add <netns> <name>`:

1. One-time host setup, skipped if done: the bridge `lab-br0` with the gateway `10.200.0.1/24`, `ip_forward=1` (the original value saved first), the two `FORWARD` rules and the `MASQUERADE` rule from lab 6.
2. Creates the namespace if it is missing, and records that it did.
3. Allocates the lowest free address from `10.200.0.11` to `10.200.0.254`.
4. Creates the veth pair with the far end already in the namespace as `eth0`, and plugs the near end into the bridge.
5. Inside the namespace: sets the address, brings `eth0` and `lo` up, adds the default route via `10.200.0.1` and writes `/etc/netns/<netns>/resolv.conf` for DNS.

`./cni.sh del <netns> <name>`: deletes the veth pair, releases the address, removes the `resolv.conf`, and deletes the namespace only if `add` created it.

`./cni.sh list` shows the allocations and the bridge ports, and `./cni.sh reset` detaches everything and undoes the shared setup.

## Prerequisites

- Linux with `iproute2` (`ip` and `bridge`), `iptables`, `flock` (from `util-linux`) and `ping`
- `sudo`
- A working internet connection on the host, for the internet and DNS tests
- Labs 2 to 6 are recommended first, especially lab 6, whose NAT steps `cni.sh` repeats in code. If a lab left `lab-br0` without the gateway address, or its rules, run that lab's cleanup first.

## Safety

**This lab changes your host's networking state, through `cni.sh`.** It creates the bridge `lab-br0`, changes `net.ipv4.ip_forward` and adds three `iptables` rules (the same three as lab 6, with the same names and matches):

| Table | Chain | Rule |
|-------|-------|------|
| filter | `FORWARD` | `-i lab-br0 -j ACCEPT` |
| filter | `FORWARD` | `-o lab-br0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT` |
| nat | `POSTROUTING` | `-s 10.200.0.0/24 ! -o lab-br0 -j MASQUERADE` |

The original `ip_forward` value is saved in `.cni-state/ip_forward.orig` before it is changed. `./run.sh cleanup` (which runs `./cni.sh reset`) restores it, deletes exactly these rules with `iptables -D`, removes the bridge and deletes the state directory. Nothing outside `lab-` names is touched. Don't run lab 6 and this lab at the same time, since they share the bridge name and the rules.

## Files

| File | Purpose |
|------|---------|
| [`cni.sh`](cni.sh) | The plugin: `add`, `del`, `list` and `reset`. Every command it runs is echoed to stderr with a leading `$` |
| [`run.sh`](run.sh) | The demo: runs `cni.sh` step by step with pauses, and tests the result |
| `.cni-state/` | Created at run time: the allocation table, the saved `ip_forward` value and a lock. Removed by `reset` |

## Quick start

```bash
./run.sh          # run the demo, pausing before each step
./run.sh -y       # run the demo without pausing
./run.sh cleanup  # undo the shared host setup (bridge, rules, ip_forward)
```

You can also use the plugin directly:

```bash
./cni.sh add lab-web web
./cni.sh list
sudo ip netns exec lab-web ping -c 1 8.8.8.8
./cni.sh del lab-web web
./cni.sh reset
```

## Steps

`./run.sh` runs steps 1-8. Step 9 runs only with `./run.sh cleanup`.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools and read the plugin | Verifies the tools, prints `cni.sh help` and the current `ip_forward` |
| 2 | Attach the first namespace | `cni.sh add lab-web web`: host setup, namespace, address, veth pair, route and DNS |
| 3 | Attach the second namespace | `cni.sh add lab-db db`, then the same command again to show it is idempotent |
| 4 | Inspect the result | `cni.sh list`, then address and routes inside each namespace |
| 5 | Ping between the namespaces | Both directions across the bridge, then the bridge's forwarding table |
| 6 | Reach the internet from both namespaces | Ping `8.8.8.8` from both and resolve `example.com` |
| 7 | Detach one namespace | `cni.sh del lab-web web`: the other keeps working and the bridge stays |
| 8 | Detach the second and check nothing is left | No allocations, no lab namespaces, no `lab-h-*` links |
| 9 | Clean up | `cni.sh reset`: removes the rules, restores `ip_forward`, deletes the bridge and state |

## You've got it when

You can read `cni.sh add` as the lab 2 to 6 commands in order, explain why `del` leaves the bridge and NAT rules in place while `reset` removes them, and show that after the last `del` there are no namespaces, no `lab-h-*` links and no allocations left.

## Stretch: publish a port

Not scripted. To reach a service inside a namespace from the host, run a server in `lab-web` and add a `DNAT` rule. Locally generated traffic skips `PREROUTING`, so use the `OUTPUT` chain to test from the host itself:

```bash
sudo ip netns exec lab-web python3 -m http.server 8000 --bind <ip-of-lab-web> &
sudo iptables -t nat -A OUTPUT -p tcp -m addrtype --dst-type LOCAL --dport 8080 -j DNAT --to-destination <ip-of-lab-web>:8000
curl http://<host-ip>:8080/
# remove it again
sudo iptables -t nat -D OUTPUT -p tcp -m addrtype --dst-type LOCAL --dport 8080 -j DNAT --to-destination <ip-of-lab-web>:8000
kill %1
```

For traffic from other machines the rule goes in `PREROUTING` instead, with `-i <real-interface>`. Delete any rule you add before running `./run.sh cleanup`.

## Troubleshooting

- **`add` stops with "already exists but has no allocation":** a host-side veth end was left over (for example after an interrupted run). Run `./cni.sh del <netns> <name>` and `add` again.
- **The internet ping fails:** check that the host itself has internet access, that `sudo iptables -t nat -S POSTROUTING` lists the `MASQUERADE` rule, and that the two `FORWARD` rules are at the top of `sudo iptables -S FORWARD`. A `DOCKER-USER` rule or another firewall tool may drop the traffic first.
- **The name doesn't resolve but pings by IP work:** UDP port 53 to `8.8.8.8` may be blocked. Change `DNS_SERVER` in `cni.sh` to your network's resolver.
- **A second `add` hangs:** another `cni.sh` is holding the lock (`.cni-state/lock`). Wait for it, or check for a stuck process.
- **`reset` was skipped and the rules remain:** run `./cni.sh reset` or `./run.sh cleanup` from this directory. If `.cni-state` was deleted by hand, the saved `ip_forward` value is gone, so set it yourself with `sudo sysctl -w net.ipv4.ip_forward=<value>`.
- **The first `ping` in a new namespace is slow:** the first packet waits for ARP and the NAT entry. Later ones are fast.
