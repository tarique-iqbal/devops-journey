#!/usr/bin/env bash
# Bridge CNI in bash - demo of cni.sh: attach two namespaces, test them, detach them.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    undo the shared host setup that cni.sh added (Step 9)
#
# Every command is printed before it runs, so you can copy it and try it by hand.
# This lab CHANGES HOST STATE (bridge, ip_forward, iptables rules), through cni.sh. Cleanup
# restores the original ip_forward value and deletes exactly the rules cni.sh added.
set -euo pipefail

# ---- Configuration (keep in sync with README.md and cni.sh) ----
NS_A="lab-web"
NAME_A="web"
NS_B="lab-db"
NAME_B="db"
BRIDGE="lab-br0"
# Destination used for the internet tests, and a name to resolve.
TARGET_IP="8.8.8.8"
TARGET_NAME="example.com"

# Run from the lab directory so ./cni.sh is found whatever the caller's directory is.
cd "$(dirname "${BASH_SOURCE[0]}")"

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

# Print the IP that cni.sh allocated to a namespace: allocated_ip <netns>.
allocated_ip() {
  awk -v n="$1" '$1==n {print $3; exit}' .cni-state/allocations
}

# Step 1: Check the tools and read the plugin.
# Stops if a tool the plugin needs is missing, prints cni.sh's usage and shows the host
# state it will change: the current ip_forward value (cni.sh saves it before turning it on)
# and any leftover lab bridge. The plugin refuses namespace names that don't start
# with 'lab-', so it can only ever touch lab namespaces.
check_tools() {
  step "Step 1: Check the tools and read the plugin"
  local tool
  for tool in ip bridge iptables sudo flock ping; do
    have "$tool" || { echo "$tool not found, please install it first" >&2; exit 1; }
  done
  [[ -x ./cni.sh ]] || { echo "cni.sh is not executable (chmod +x cni.sh)" >&2; exit 1; }
  show ./cni.sh help
  show sysctl net.ipv4.ip_forward
  if ip link show "$BRIDGE" >/dev/null 2>&1; then
    echo "Note: $BRIDGE already exists (left by an earlier lab?). Run its cleanup first if the demo misbehaves."
  fi
}

# Step 2: Attach the first namespace.
# 'cni.sh add' does everything a CNI plugin's ADD does, in order. The first call also does
# the one-time host setup: it creates the bridge with the gateway address, turns on
# ip_forward and adds the FORWARD and MASQUERADE rules. Then it creates the namespace,
# allocates an address, creates a veth pair with one end already inside the namespace
# as eth0 and the other on the bridge, and sets the address, default route and DNS.
# Every command it runs is echoed above the result.
attach_first() {
  step "Step 2: Attach $NS_A with 'cni.sh add'"
  show ./cni.sh add "$NS_A" "$NAME_A"
}

# Step 3: Attach the second namespace.
# The same command with another name. The host setup is already in place, so only the
# per-namespace work happens, and the allocator hands out the next free address. Running
# the same 'add' twice is harmless: it reports the existing attachment.
attach_second() {
  step "Step 3: Attach $NS_B with 'cni.sh add'"
  show ./cni.sh add "$NS_B" "$NAME_B"
  echo "Repeating the same add is harmless:"
  show ./cni.sh add "$NS_B" "$NAME_B"
}

# Step 4: Inspect the result.
# 'cni.sh list' prints the allocation table and the bridge's ports. Each namespace has
# eth0 with its allocated address and a default route via the bridge's gateway
# address, and the host sees only the host ends of the veth pairs (lab-h-<name>).
inspect_result() {
  step "Step 4: Inspect the result"
  show ./cni.sh list
  local ns
  for ns in "$NS_A" "$NS_B"; do
    echo "--- $ns ---"
    inns "$ns" ip -br addr
    inns "$ns" ip route
  done
}

# Step 5: Ping between the namespaces.
# Both eth0 interfaces sit on the same bridge and subnet, so the ping crosses the
# bridge directly, with no routing by the host (as in the bridge lab). The bridge's
# forwarding table now holds both MAC addresses.
ping_between() {
  step "Step 5: Ping between the namespaces"
  local ip_a ip_b
  ip_a=$(allocated_ip "$NS_A")
  ip_b=$(allocated_ip "$NS_B")
  inns "$NS_A" ping -c 2 -W 2 "$ip_b"
  inns "$NS_B" ping -c 2 -W 2 "$ip_a"
  show bridge fdb show br "$BRIDGE"
}

# Step 6: Reach the internet from both namespaces.
# Off-subnet traffic follows the default route to the gateway, the host forwards it, and
# the MASQUERADE rule rewrites the source address. The name lookup shows that DNS works
# too, through the resolv.conf that cni.sh wrote for each namespace. Failures here usually
# mean the host itself has no internet or another firewall is dropping the traffic.
test_internet() {
  step "Step 6: Reach the internet from both namespaces"
  local ns
  for ns in "$NS_A" "$NS_B"; do
    inns "$ns" ping -c 2 -W 2 "$TARGET_IP" || echo "(no reply from $TARGET_IP in $ns, see the README troubleshooting)"
  done
  if have getent; then
    inns "$NS_A" getent hosts "$TARGET_NAME" || echo "(name did not resolve, see the README troubleshooting)"
  fi
}

# Step 7: Detach one namespace and check it again.
# 'cni.sh del' removes the veth pair (which removes eth0 inside the namespace), releases
# the address, removes the resolv.conf and deletes the namespace because 'add' created it.
# The other namespace is not affected, and the bridge stays: it is shared infrastructure,
# as a CNI plugin leaves it. The released address is handed out again by the next 'add'.
detach_first() {
  step "Step 7: Detach $NS_A with 'cni.sh del' and check the other one"
  show ./cni.sh del "$NS_A" "$NAME_A"
  show ./cni.sh list
  show ip netns list
  inns "$NS_B" ping -c 1 -W 2 "$TARGET_IP" || echo "(no reply from $TARGET_IP in $NS_B)"
}

# Step 8: Detach the second namespace and check nothing is left.
# After the last 'del' there are no allocations, no lab namespaces, no host-side veth
# ends and no ports on the bridge. The bridge, ip_forward and the NAT rules remain until
# the cleanup step, which is the same split as a real CNI: the plugin does not own the
# shared network.
detach_second() {
  step "Step 8: Detach $NS_B and check that nothing is left"
  show ./cni.sh del "$NS_B" "$NAME_B"
  show ./cni.sh list
  show ip netns list
  echo "Host-side veth ends left (none expected):"
  if ip -br link | grep '^lab-h-'; then
    echo "Some veth ends are still there" >&2
  else
    echo "none"
  fi
}

# Step 9: Clean up (undoes the shared host setup).
# 'cni.sh reset' detaches anything still recorded, deletes the three iptables rules the
# first 'add' inserted, restores ip_forward to the value saved before it was turned on,
# deletes the bridge and removes the plugin's state directory. It is safe to run when
# nothing exists.
cleanup() {
  step "Step 9: Clean up (undoes the shared host setup)"
  show ./cni.sh reset
  show sysctl net.ipv4.ip_forward
  show ip netns list
}

# Parse flags, then either run cleanup or execute steps 1-8 in order.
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
  attach_first
  attach_second
  inspect_result
  ping_between
  test_internet
  detach_first
  detach_second

  echo
  echo "Done. Run './run.sh cleanup' to remove the bridge and NAT rules and restore ip_forward."
}

main "$@"
