#!/usr/bin/env bash
# Network namespaces - create two isolated network stacks and see what is (and isn't) inside them.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    delete the namespaces created by the lab (Step 8)
#
# Every command is printed before it runs, so you can copy it and try it by hand.
# Namespace commands need root, so they run through sudo.
set -euo pipefail

# ---- Configuration (keep in sync with README.md) ----
# Prefixed with 'lab-' so cleanup can never touch a namespace you made for something else.
NS1="lab-ns1"
NS2="lab-ns2"
# Destination used to find the host's own source address for the isolation test.
TARGET_IP="8.8.8.8"

# Set to true by -y/--yes to skip the pause before each step.
AUTO_YES=false

# Print a step banner and, unless -y was given, wait for Enter before continuing.
step() {
  echo
  echo "=== $* ==="
  if [[ "$AUTO_YES" == false ]]; then
    read -r -p "Press Enter to run this step (Ctrl+C to abort)... "
  fi
}

# Print a command with a leading '$' and then run it, so the output can be matched to the command.
show() {
  echo "\$ $*"
  "$@"
}

# Run a command inside a namespace: inns <namespace> <command...>.
inns() {
  local ns="$1"
  shift
  show sudo ip netns exec "$ns" "$@"
}

# Return success if the given command is on PATH.
have() { command -v "$1" >/dev/null 2>&1; }

# Return success if the named namespace exists (each one is a bind-mounted file in /run/netns).
ns_exists() { [[ -e "/run/netns/$1" ]]; }

# Step 1: Check the tools.
# Stops if 'ip' (from iproute2) or 'sudo' is missing. Creating a network namespace
# needs the CAP_SYS_ADMIN capability, which in practice means root, so the commands
# that change anything run as 'sudo ip ...'. sudo may ask for your password once.
check_tools() {
  step "Step 1: Check the tools"
  have ip || { echo "ip not found, install iproute2 first" >&2; exit 1; }
  have sudo || { echo "sudo not found, install it or run the commands as root" >&2; exit 1; }
  show ip -V
  show sudo -v
}

# Step 2: List the namespaces that exist before the lab.
# 'ip netns list' shows the named network namespaces on the host. Everything you have
# seen so far, including Docker's bridges, lives in the host's own (initial)
# namespace, which has no name. Containers started by Docker are usually not listed
# either, because Docker keeps their namespaces anonymous instead of under /run/netns.
list_namespaces_before() {
  step "Step 2: List the namespaces that exist before the lab"
  show ip netns list
  show ls -l /run/netns || echo "(/run/netns does not exist yet, so there are no named namespaces)"
}

# Step 3: Create the two namespaces.
# 'ip netns add' creates a fresh network stack and keeps it alive by bind-mounting a
# file at /run/netns/<name>, so the namespace outlives any process in it. Each
# namespace gets its own interfaces, routing table, neighbor table, firewall rules
# and sockets. It is skipped for a namespace that already exists, so re-running is safe.
create_namespaces() {
  step "Step 3: Create the namespaces $NS1 and $NS2"
  local ns
  for ns in "$NS1" "$NS2"; do
    if ns_exists "$ns"; then
      echo "Namespace $ns already exists"
    else
      show sudo ip netns add "$ns"
    fi
  done
  show ip netns list
  show ls -l /run/netns
}

# Step 4: Inspect inside a namespace.
# 'ip netns exec <ns> <command>' runs the command with that namespace's network
# stack. The new namespace holds only a loopback interface 'lo', and it is DOWN: there
# is no NIC, no address, no route and no neighbor entry. Compare this with the host,
# which shows your real interfaces from Step 2 of the previous lab.
inspect_inside() {
  step "Step 4: Inspect inside $NS1"
  echo "Host, for comparison:"
  show ip -br link
  echo "Inside $NS1:"
  inns "$NS1" ip -br link
  inns "$NS1" ip -br addr
  inns "$NS1" ip route
  inns "$NS1" ip neigh
  echo "(the last two print nothing: the namespace has no routes and no neighbors)"
}

# Step 5: Compare the namespace IDs.
# Every process points at its network namespace through /proc/<pid>/ns/net, a symlink
# that reads like net:[4026531840]. The number is the namespace's inode, so two
# processes share a network stack only if their numbers match. The host, $NS1 and $NS2
# all print different numbers, which is the proof that they are separate stacks.
compare_namespace_ids() {
  step "Step 5: Compare the namespace IDs"
  echo "Host:"
  show readlink /proc/self/ns/net
  inns "$NS1" readlink /proc/self/ns/net
  inns "$NS2" readlink /proc/self/ns/net
}

# Step 6: Bring up the loopback interface.
# A new namespace's 'lo' starts DOWN, so even 127.0.0.1 does not work yet. Setting it
# up (it already carries 127.0.0.1/8 and ::1/128 once up) makes local connections
# inside that namespace possible. Each namespace has its own loopback, so a service
# bound to 127.0.0.1 in $NS1 cannot be reached from $NS2 or from the host.
bring_up_loopback() {
  step "Step 6: Bring up the loopback interface in $NS1 and $NS2"
  local ns
  for ns in "$NS1" "$NS2"; do
    inns "$ns" ip link set lo up
  done
  inns "$NS1" ip -br addr
  echo "Ping the namespace's own loopback:"
  inns "$NS1" ping -c 1 -W 1 127.0.0.1
}

# Step 7: Show the isolation.
# Finds the host's own source address from 'ip route get' and pings it from inside
# $NS1. The ping fails with "Network is unreachable" because the namespace has no
# route to anything but itself; having a host address does not help when the packet
# has nowhere to go. $NS1 and $NS2 cannot reach each other either, and connecting them
# is what the next lab does with a veth pair.
show_isolation() {
  step "Step 7: Show the isolation"
  local host_ip
  host_ip=$(ip route get "$TARGET_IP" 2>/dev/null | awk '{for (i=1;i<NF;i++) if ($i=="src") print $(i+1); exit}')
  if [[ -z "$host_ip" ]]; then
    echo "No host source address found (no default route), skipping the ping test"
    return
  fi
  echo "The host's address is $host_ip. From inside $NS1:"
  inns "$NS1" ping -c 1 -W 1 "$host_ip" || echo "(failed as expected: $NS1 has no route to the host)"
}

# Step 8: Clean up (removes the namespaces).
# Deletes only $NS1 and $NS2. 'ip netns delete' unmounts the file in /run/netns and
# the kernel frees the namespace once no process is left in it, along with anything
# inside it. This lab never touches the host's interfaces, routes, ip_forward or
# iptables, so nothing else needs undoing. It is safe to run when the namespaces
# are already gone.
cleanup() {
  step "Step 8: Clean up (removes the namespaces)"
  local ns
  for ns in "$NS1" "$NS2"; do
    if ns_exists "$ns"; then
      show sudo ip netns delete "$ns"
    else
      echo "Namespace $ns does not exist"
    fi
  done
  show ip netns list
}

# Parse flags, then either run cleanup or execute steps 1-7 in order.
main() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      -y|--yes) AUTO_YES=true ;;
      cleanup) ;;
      *) echo "Unknown argument: $arg" >&2; exit 1 ;;
    esac
  done

  if [[ " $* " == *" cleanup "* ]]; then
    cleanup
    exit 0
  fi

  check_tools
  list_namespaces_before
  create_namespaces
  inspect_inside
  compare_namespace_ids
  bring_up_loopback
  show_isolation

  echo
  echo "Done. Run './run.sh cleanup' to remove $NS1 and $NS2 (they persist until deleted or reboot)."
}

main "$@"
