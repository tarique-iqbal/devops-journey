#!/usr/bin/env bash
# Linux bridge - connect two network namespaces through a virtual switch.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    delete the bridge, namespaces and rule created by the lab (Step 9)
#
# Every command is printed before it runs, so you can copy it and try it by hand.
# Namespace, link and firewall commands need root, so they run through sudo.
set -euo pipefail

# ---- Configuration (keep in sync with README.md) ----
# Prefixed with 'lab-' so cleanup can never touch anything you made for something else.
NS1="lab-ns1"
NS2="lab-ns2"
BRIDGE="lab-br0"
# Namespace-side and bridge-side ends of each veth pair (interface names are limited to
# 15 characters). They differ from lab 3's names so the two labs never collide.
VETH1="lab-v1"
VETH1_BR="lab-v1-br"
VETH2="lab-v2"
VETH2_BR="lab-v2-br"
# Both namespaces sit in one subnet, chosen to avoid Docker's 172.17-172.21.0.0/16 and typical LANs.
IP1="10.200.0.1"
IP2="10.200.0.2"
PREFIX="24"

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

# Return success if a link exists in the host namespace: host_link_exists <link>.
host_link_exists() { ip link show "$1" >/dev/null 2>&1; }

# Return success if a link exists inside a namespace: ns_link_exists <namespace> <link>.
ns_link_exists() { sudo ip netns exec "$1" ip link show "$2" >/dev/null 2>&1; }

# Return success if the FORWARD accept rule for bridged traffic is installed.
bridge_rule_exists() { sudo iptables -C FORWARD -i "$BRIDGE" -o "$BRIDGE" -j ACCEPT >/dev/null 2>&1; }

# Return success if bridged frames are passed through iptables (the br_netfilter module).
bridge_netfilter_on() { [[ "$(cat /proc/sys/net/bridge/bridge-nf-call-iptables 2>/dev/null || echo 0)" == 1 ]]; }

# Step 1: Check the tools.
# Stops if 'ip', 'bridge' (both from iproute2), 'sudo' or 'ping' is missing. Creating
# namespaces, bridges and links needs root, so the commands that change anything use
# sudo. It also stops if the veth pair from lab 3 is still around, since two
# interfaces in one subnet inside the same namespace would confuse the results.
check_tools() {
  step "Step 1: Check the tools"
  have ip || { echo "ip not found, install iproute2 first" >&2; exit 1; }
  have bridge || { echo "bridge not found, install iproute2 first" >&2; exit 1; }
  have sudo || { echo "sudo not found, install it or run the commands as root" >&2; exit 1; }
  have ping || { echo "ping not found, install iputils-ping first" >&2; exit 1; }
  show sudo -v
  if ns_exists "$NS1" && ns_link_exists "$NS1" "lab-veth1"; then
    echo "The veth pair from lab 3 is still in $NS1. Run ../veth-pairs/run.sh cleanup first." >&2
    exit 1
  fi
}

# Step 2: Create the namespaces.
# Each namespace is an empty network stack, as in the earlier labs. They are created
# only if missing, so the lab can follow lab 2 without clearing it first.
create_namespaces() {
  step "Step 2: Create the namespaces $NS1 and $NS2"
  local ns
  for ns in "$NS1" "$NS2"; do
    if ns_exists "$ns"; then
      echo "Namespace $ns already exists"
    else
      show sudo ip netns add "$ns"
    fi
  done
  show ip netns list
}

# Step 3: Create the bridge.
# A Linux bridge is a virtual layer 2 switch inside the kernel. It learns which MAC
# address sits behind which port and forwards frames only there, flooding to every
# port when it does not know the destination yet. It is created in the host
# namespace, then brought up. It gets no IP address: a switch needs none to forward
# frames, and addressing the bridge is what the NAT lab does later.
create_bridge() {
  step "Step 3: Create the bridge $BRIDGE"
  if host_link_exists "$BRIDGE"; then
    echo "Bridge $BRIDGE already exists"
  else
    show sudo ip link add "$BRIDGE" type bridge
  fi
  show sudo ip link set "$BRIDGE" up
  show ip -br link show type bridge
}

# Connect one namespace to the bridge: connect_namespace <namespace> <ns-end> <bridge-end>.
# Creates a veth pair, moves one end into the namespace and plugs the other into the
# bridge with 'ip link set <dev> master <bridge>', which makes it a bridge port. A
# pair that already exists is not created twice.
connect_namespace() {
  local ns="$1" veth="$2" veth_br="$3"
  if ! host_link_exists "$veth_br" && ! ns_link_exists "$ns" "$veth"; then
    show sudo ip link add "$veth" type veth peer name "$veth_br"
  fi
  if host_link_exists "$veth"; then
    show sudo ip link set "$veth" netns "$ns"
  fi
  show sudo ip link set "$veth_br" master "$BRIDGE"
  show sudo ip link set "$veth_br" up
}

# Step 4: Connect the namespaces to the bridge.
# Each namespace gets its own cable (a veth pair) with one end inside the namespace and
# the other plugged into the bridge, like patching a host into a switch port. There
# is no direct link between the namespaces any more: every frame between them now
# goes through the bridge. The two ends of each pair stay linked even though they
# live in different namespaces.
connect_namespaces() {
  step "Step 4: Connect $NS1 and $NS2 to $BRIDGE"
  connect_namespace "$NS1" "$VETH1" "$VETH1_BR"
  connect_namespace "$NS2" "$VETH2" "$VETH2_BR"
}

# Step 5: Assign addresses and bring the interfaces up.
# Only the namespace ends carry IP addresses, both in 10.200.0.0/24. Adding an address
# with a prefix also adds the connected route for the subnet, so no 'ip route add' is
# needed. The loopback goes up too. Existing addresses are not added twice.
configure_interfaces() {
  step "Step 5: Assign addresses and bring the interfaces up"
  local pair ns veth addr
  for pair in "$NS1:$VETH1:$IP1" "$NS2:$VETH2:$IP2"; do
    IFS=: read -r ns veth addr <<<"$pair"
    if sudo ip netns exec "$ns" ip -br addr show dev "$veth" | grep -q "$addr/"; then
      echo "$veth already has $addr"
    else
      inns "$ns" ip addr add "$addr/$PREFIX" dev "$veth"
    fi
    inns "$ns" ip link set "$veth" up
    inns "$ns" ip link set lo up
  done
}

# Step 6: Inspect the bridge and its ports.
# 'ip link show master <bridge>' lists the interfaces plugged into the bridge, and
# 'bridge link' shows each port's state (forwarding means it passes frames). Only the
# bridge-side ends are visible from the host; the namespace ends are inside their
# namespaces. The bridge itself has no address.
inspect_bridge() {
  step "Step 6: Inspect the bridge and its ports"
  show ip -br link show master "$BRIDGE"
  show bridge link show
  show ip -br addr show dev "$BRIDGE"
}

# Step 7: Allow bridged traffic through the firewall, if needed.
# When the br_netfilter module is loaded (Docker usually loads it) and
# bridge-nf-call-iptables is 1, frames crossing a bridge also pass through the iptables
# FORWARD chain, where Docker's default policy is DROP. Then the ping in the next step
# would fail for a reason that has nothing to do with the bridge. In that case the
# step inserts one rule that accepts traffic entering and leaving $BRIDGE; cleanup
# removes exactly that rule. Nothing is changed when the setting is off.
allow_bridged_traffic() {
  step "Step 7: Allow bridged traffic through the firewall, if needed"
  if ! bridge_netfilter_on; then
    echo "bridge-nf-call-iptables is off (or br_netfilter is not loaded): nothing to do"
    return
  fi
  echo "bridge-nf-call-iptables is 1: bridged frames pass through iptables FORWARD"
  have iptables || { echo "iptables not found, so the rule cannot be added" >&2; return; }
  if bridge_rule_exists; then
    echo "The accept rule for $BRIDGE already exists"
  else
    show sudo iptables -I FORWARD -i "$BRIDGE" -o "$BRIDGE" -j ACCEPT
  fi
}

# Step 8: Ping through the bridge and read its forwarding table.
# $NS1 pings $NS2: the ARP request is broadcast, so the bridge floods it out of every
# port; the reply is unicast, so it goes only where the bridge learned that MAC. The
# bridge records the source MAC of every frame against the port it arrived on, and
# 'bridge fdb show' (the forwarding database) prints that table. Comparing it with the
# MACs of the namespace ends shows which port holds which address.
ping_through_bridge() {
  step "Step 8: Ping $IP2 from $NS1 through $BRIDGE and read the forwarding table"
  inns "$NS1" ping -c 3 -W 1 "$IP2"
  echo "Namespace ends, for their MAC addresses:"
  inns "$NS1" ip -br link show "$VETH1"
  inns "$NS2" ip -br link show "$VETH2"
  echo "The bridge's forwarding database (learned MACs sit on the ports they arrived from):"
  show bridge fdb show br "$BRIDGE"
  echo "Neighbor table of $NS1:"
  inns "$NS1" ip neigh
}

# Step 9: Clean up (removes the bridge, the namespaces and the firewall rule).
# Deletes the iptables rule if Step 7 added it, then the bridge-side veth ends (which
# removes each pair), the bridge, and the namespaces. Only the lab-named objects are
# touched. Every part is skipped if it does not exist, so it is safe to run twice.
cleanup() {
  step "Step 9: Clean up (removes the bridge, the namespaces and the firewall rule)"
  local veth ns
  if have iptables && bridge_rule_exists; then
    show sudo iptables -D FORWARD -i "$BRIDGE" -o "$BRIDGE" -j ACCEPT
  fi
  for veth in "$VETH1_BR" "$VETH2_BR"; do
    if host_link_exists "$veth"; then
      show sudo ip link delete "$veth"
    fi
  done
  if host_link_exists "$BRIDGE"; then
    show sudo ip link delete "$BRIDGE" type bridge
  else
    echo "Bridge $BRIDGE does not exist"
  fi
  for ns in "$NS1" "$NS2"; do
    if ns_exists "$ns"; then
      show sudo ip netns delete "$ns"
    else
      echo "Namespace $ns does not exist"
    fi
  done
  show ip netns list
  show ip -br link show type bridge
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
  create_namespaces
  create_bridge
  connect_namespaces
  configure_interfaces
  inspect_bridge
  allow_bridged_traffic
  ping_through_bridge

  echo
  echo "Done. Run './run.sh cleanup' to remove $BRIDGE, $NS1 and $NS2."
}

main "$@"
