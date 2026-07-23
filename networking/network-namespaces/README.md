# Network Namespaces

Create two Linux network namespaces and see that each one is a separate, empty network stack. It is lab 2 of the [networking labs](../README.md). The next lab connects the two namespaces with a veth pair.

## What you learn

- What a network namespace is and how `ip netns add`, `ip netns list` and `ip netns exec` work
- What a fresh namespace contains (only a down `lo`) and what it lacks (interfaces, addresses, routes, neighbors)
- How to prove two processes use different network stacks
- Why a namespace can't reach the host or another namespace until you connect it

## Key concepts

- **Network namespace:** a kernel feature that gives a group of processes its own copy of the network stack: interfaces, IP addresses, routing table, neighbor table, firewall (`iptables`) rules and sockets. Processes in different namespaces can't see each other's network objects. Linux has other namespace types (PID, mount, user), and the network one is what this lab covers.
- **Initial (host) namespace:** the namespace everything lives in unless you create another one. Your real NICs, Docker's bridges and the routes from lab 1 are all in it. It has no name.
- **Named namespace:** a namespace created with `ip netns add <name>`. `ip` keeps it alive by bind-mounting a file at `/run/netns/<name>`, so it survives even with no process inside. Deleting it removes the mount, and the kernel frees the namespace when no process is left in it.
- **`ip netns exec <name> <command>`:** runs a command with that namespace's network stack. Everything the command does on the network, such as opening sockets or reading routes, happens inside the namespace.
- **Loopback (`lo`):** every namespace starts with a loopback interface that is down. Until it is up, even `127.0.0.1` doesn't work. Each namespace has its own loopback, so `127.0.0.1` in one namespace is a different thing from `127.0.0.1` in another.
- **Why this matters for containers:** a container's network is a network namespace, and a Kubernetes pod is one namespace shared by its containers. A CNI plugin's job is to create the interfaces, addresses and routes inside that namespace. The labs that follow build that by hand.

## Prerequisites

- Linux with `iproute2` (the `ip` command)
- `sudo`. Creating namespaces needs root.
- Lab 1 first is recommended: the commands here use the same `ip` subcommands.

## Safety

This lab only creates two namespaces named `lab-ns1` and `lab-ns2` and deletes them on cleanup. It doesn't change the host's interfaces, routes, `ip_forward` or `iptables` rules. The namespaces stay until you delete them or reboot.

## Files

| File | Purpose |
|------|---------|
| [`run.sh`](run.sh) | Runs the lab step by step; each command is printed before it runs, and each step is commented with what it does and how |

## Quick start

```bash
./run.sh          # run all steps, pausing before each one
./run.sh -y       # run all steps without pausing
./run.sh cleanup  # delete lab-ns1 and lab-ns2
```

## Steps

`./run.sh` runs steps 1-7. Step 8 runs only with `./run.sh cleanup`. Steps that create something are skipped if it already exists, so the script is safe to re-run.

| # | Step | What it does |
|---|------|--------------|
| 1 | Check the tools | Verifies `ip` and `sudo`, and asks for your sudo password once |
| 2 | List the namespaces that exist before the lab | `ip netns list` and `/run/netns`: the host namespace has no name |
| 3 | Create the namespaces | `ip netns add` for `lab-ns1` and `lab-ns2` |
| 4 | Inspect inside `lab-ns1` | Runs `ip -br link`, `addr`, `route` and `neigh` inside it: only a down `lo`, no routes |
| 5 | Compare the namespace IDs | Shows `/proc/self/ns/net` for the host, `lab-ns1` and `lab-ns2`: three different numbers |
| 6 | Bring up the loopback interface | `ip link set lo up` in both, then ping `127.0.0.1` inside `lab-ns1` |
| 7 | Show the isolation | Pings the host's own address from `lab-ns1`; it fails with "Network is unreachable" |
| 8 | Clean up | `ip netns delete` for the two lab namespaces |

## Running the commands by hand

```bash
sudo ip netns add lab-ns1                               # create a namespace
sudo ip netns add lab-ns2
ip netns list                                           # list named namespaces
sudo ip netns exec lab-ns1 ip -br link                  # only 'lo', and it is DOWN
sudo ip netns exec lab-ns1 ip route                     # empty
readlink /proc/self/ns/net                              # the host's namespace ID
sudo ip netns exec lab-ns1 readlink /proc/self/ns/net   # a different ID
sudo ip netns exec lab-ns1 ip link set lo up            # now 127.0.0.1 works inside
sudo ip netns exec lab-ns1 ping -c 1 127.0.0.1
sudo ip netns exec lab-ns1 ping -c 1 <host-ip>          # fails: Network is unreachable
sudo ip netns delete lab-ns1                            # clean up
sudo ip netns delete lab-ns2
```

Tip: `sudo ip netns exec lab-ns1 bash` opens a shell inside the namespace, so you can run several commands without repeating the prefix. Type `exit` to leave.

## You've got it when

You can explain why `lab-ns1` shows only `lo` while the host shows many interfaces, why pinging the host from inside fails with "Network is unreachable" (there is no route, rather than the host refusing), and how the three different `net:[...]` numbers in Step 5 prove the stacks are separate.

## Troubleshooting

- **`Cannot create namespace file "/run/netns/...": File exists`:** the namespace is already there. Run `./run.sh cleanup` or delete it with `sudo ip netns delete <name>`.
- **`mount --make-shared /run/netns failed: Operation not permitted`:** you are in an unprivileged container, which can't create namespaces. Run the lab on a real host or a VM, or start the container with `--privileged`.
- **`Operation not permitted` without that message:** you ran the command without `sudo`.
- **`Network is unreachable` in Step 7 is expected.** It is the point of the step, so the script carries on.
