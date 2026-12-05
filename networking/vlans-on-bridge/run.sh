#!/usr/bin/env bash
# VLANs on a bridge - split one virtual switch into isolated VLANs with access and trunk ports.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    delete the namespaces and links created by the lab (Step 11)
#
# Every command is printed before it runs, so you can copy it and try it by hand.
# Namespace and link commands need root, so they run through sudo. The switch is a bridge
# inside its own namespace, so the lab changes no host interface, route, sysctl or firewall rule.
set -euo pipefail

# ---- Configuration (keep in sync with README.md) ----
# Prefixed with 'lab-' so cleanup can never touch anything you made for something else.
# Interface names are limited to 15 characters.
SW="lab-sw"          # the switch: a namespace that holds the bridge
BR="lab-vbr"         # the VLAN-aware bridge
# Endpoints, each in its own namespace: two on VLAN 10, one on VLAN 20, and one on a trunk.
VA1="lab-va1"
VA2="lab-va2"
VB1="lab-vb1"
VT="lab-vt"
# Endpoint side and switch side of each veth pair.
VA1_ETH="lab-va1-eth"; VA1_PORT="lab-va1-sw"
VA2_ETH="lab-va2-eth"; VA2_PORT="lab-va2-sw"
VB1_ETH="lab-vb1-eth"; VB1_PORT="lab-vb1-sw"
VT_ETH="lab-vt-eth";   VT_PORT="lab-vt-sw"
# The trunk endpoint talks VLAN 10 through a tagged sub-interface of its veth.
VT_SUB="lab-vt-eth.10"
VLAN_A="10"
VLAN_B="20"
# All endpoints share one subnet on purpose: only the VLAN decides who can reach whom.
VA1_IP="10.200.30.1"
VA2_IP="10.200.30.2"
VB1_IP="10.200.30.3"
VT_IP="10.200.30.4"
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

# Return success if a switch port already carries a VLAN ID: port_has_vid <port> <vid>.
port_has_vid() {
  sudo ip netns exec "$SW" bridge vlan show dev "$1" | awk -v v="$2" '$1==v || $2==v {found=1} END {exit !found}'
}

# Step 1: Check the tools.
# Stops if 'ip', 'bridge' (both from iproute2), 'sudo' or 'ping' is missing. 'tcpdump' is
# optional: without it Step 9 is skipped. The VLAN features used here (a bridge with
# vlan_filtering, 802.1Q sub-interfaces) are built into standard kernels.
check_tools() {
  step "Step 1: Check the tools"
  have ip || { echo "ip not found, install iproute2 first" >&2; exit 1; }
  have bridge || { echo "bridge not found, install iproute2 first" >&2; exit 1; }
  have sudo || { echo "sudo not found, install it or run the commands as root" >&2; exit 1; }
  have ping || { echo "ping not found, install iputils-ping first" >&2; exit 1; }
  have tcpdump || echo "tcpdump not found: Step 9 will be skipped (install it to see the VLAN tags)"
  show sudo -v
}

# Step 2: Create the namespaces.
# One namespace for the switch and one per endpoint, so each endpoint is a separate network
# stack that can only reach the others through the switch. Everything, including the
# bridge, lives in namespaces, so the host's own network is never involved. Namespaces are
# created only if missing.
create_namespaces() {
  step "Step 2: Create the namespaces $SW, $VA1, $VA2, $VB1 and $VT"
  local ns
  for ns in "$SW" "$VA1" "$VA2" "$VB1" "$VT"; do
    if ns_exists "$ns"; then
      echo "Namespace $ns already exists"
    else
      show sudo ip netns add "$ns"
    fi
  done
  show ip netns list
}

# Step 3: Create the VLAN-aware bridge.
# 'vlan_filtering 1' turns the bridge from a plain switch into one that enforces VLANs:
# every port carries a list of VLAN IDs, and a frame is accepted or delivered only if its
# VLAN is on that list. Without the option the bridge ignores VLAN tags. The new bridge
# has no ports yet, so the VLAN table below is empty.
create_switch() {
  step "Step 3: Create the VLAN-aware bridge $BR in $SW"
  if ns_link_exists "$SW" "$BR"; then
    echo "Bridge $BR already exists in $SW"
  else
    inns "$SW" ip link add "$BR" type bridge vlan_filtering 1
  fi
  inns "$SW" ip link set "$BR" up
  inns "$SW" bridge vlan show
}

# Connect one endpoint to the switch: connect_endpoint <namespace> <endpoint-end> <switch-end>.
# Creates a veth pair, moves one end into the endpoint's namespace and the other into the
# switch namespace, and plugs the switch end into the bridge, like a cable into a switch
# port. A new port starts in VLAN 1 (untagged), which Step 7 changes. A pair that
# already exists is not created twice.
connect_endpoint() {
  local ns="$1" eth="$2" port="$3"
  if ! host_link_exists "$eth" && ! host_link_exists "$port" \
     && ! ns_link_exists "$ns" "$eth" && ! ns_link_exists "$SW" "$port"; then
    show sudo ip link add "$eth" type veth peer name "$port"
  fi
  if host_link_exists "$eth"; then
    show sudo ip link set "$eth" netns "$ns"
  fi
  if host_link_exists "$port"; then
    show sudo ip link set "$port" netns "$SW"
  fi
  inns "$SW" ip link set "$port" master "$BR"
  inns "$SW" ip link set "$port" up
  inns "$ns" ip link set "$eth" up
  inns "$ns" ip link set lo up
}

# Step 4: Plug in the endpoints.
# Four cables, four switch ports. At this point the switch ports are all in the default
# VLAN 1, as on an unconfigured managed switch, and the endpoints have no addresses yet.
connect_endpoints() {
  step "Step 4: Plug the endpoints into the switch"
  connect_endpoint "$VA1" "$VA1_ETH" "$VA1_PORT"
  connect_endpoint "$VA2" "$VA2_ETH" "$VA2_PORT"
  connect_endpoint "$VB1" "$VB1_ETH" "$VB1_PORT"
  connect_endpoint "$VT" "$VT_ETH" "$VT_PORT"
  inns "$SW" ip -br link show master "$BR"
}

# Step 5: Assign addresses.
# Three endpoints get an address on their veth and all four addresses share 10.200.30.0/24,
# which makes it clear that the VLAN, not the subnet, decides who can talk. The trunk
# endpoint has no address on its veth: it gets an 802.1Q sub-interface, which tags every
# frame it sends with VLAN 10 and accepts only frames tagged VLAN 10, and the address
# goes on that. Addresses and the sub-interface are created only if missing.
assign_addresses() {
  step "Step 5: Assign addresses and create the VLAN 10 sub-interface on $VT"
  local pair ns dev addr
  for pair in "$VA1:$VA1_ETH:$VA1_IP" "$VA2:$VA2_ETH:$VA2_IP" "$VB1:$VB1_ETH:$VB1_IP"; do
    IFS=: read -r ns dev addr <<<"$pair"
    if sudo ip netns exec "$ns" ip -br addr show dev "$dev" | grep -q "$addr/"; then
      echo "$dev already has $addr"
    else
      inns "$ns" ip addr add "$addr/$PREFIX" dev "$dev"
    fi
  done
  if ns_link_exists "$VT" "$VT_SUB"; then
    echo "$VT_SUB already exists"
  else
    inns "$VT" ip link add link "$VT_ETH" name "$VT_SUB" type vlan id "$VLAN_A"
  fi
  if sudo ip netns exec "$VT" ip -br addr show dev "$VT_SUB" | grep -q "$VT_IP/"; then
    echo "$VT_SUB already has $VT_IP"
  else
    inns "$VT" ip addr add "$VT_IP/$PREFIX" dev "$VT_SUB"
  fi
  inns "$VT" ip link set "$VT_SUB" up
  inns "$VT" ip -d -br link show "$VT_SUB"
}

# Step 6: Ping before any VLANs are assigned.
# Every port is still in VLAN 1, so the switch is one flat broadcast domain and any
# endpoint reaches any other. The ping from $VA1 to $VB1 works now and is the one that
# stops working in Step 8. The trunk endpoint is left out, because its tagged frames
# are dropped until the trunk port carries VLAN 10 (Step 7).
ping_before_vlans() {
  step "Step 6: Show that all ports share VLAN 1 before any VLAN is assigned"
  inns "$SW" bridge vlan show
  inns "$VA1" ping -c 1 -W 1 "$VA2_IP"
  inns "$VA1" ping -c 1 -W 1 "$VB1_IP" || echo "(no reply: VLANs are already assigned from an earlier run, run cleanup for the 'before' picture)"
}

# Step 7: Assign the VLANs.
# Removes the default VLAN 1 from each port and then adds the real ones. An access port
# ('vid 10 pvid untagged') belongs to one VLAN: frames arriving from the endpoint are
# untagged and are given the port's VLAN (the PVID), and frames sent back to it lose
# their tag, so the endpoint never knows VLANs exist. $VA1 and $VA2 go in VLAN 10 and
# $VB1 in VLAN 20. The trunk port ('vid 10' and 'vid 20' without pvid or untagged)
# carries both VLANs tagged, as the link between two switches would.
assign_vlans() {
  step "Step 7: Assign the VLANs (access ports for $VLAN_A and $VLAN_B, a trunk for both)"
  local port vid
  for port in "$VA1_PORT" "$VA2_PORT" "$VB1_PORT" "$VT_PORT"; do
    if port_has_vid "$port" 1; then
      inns "$SW" bridge vlan del dev "$port" vid 1
    fi
  done
  for port in "$VA1_PORT" "$VA2_PORT"; do
    if ! port_has_vid "$port" "$VLAN_A"; then
      inns "$SW" bridge vlan add dev "$port" vid "$VLAN_A" pvid untagged
    fi
  done
  if ! port_has_vid "$VB1_PORT" "$VLAN_B"; then
    inns "$SW" bridge vlan add dev "$VB1_PORT" vid "$VLAN_B" pvid untagged
  fi
  for vid in "$VLAN_A" "$VLAN_B"; do
    if ! port_has_vid "$VT_PORT" "$vid"; then
      inns "$SW" bridge vlan add dev "$VT_PORT" vid "$vid"
    fi
  done
  inns "$SW" bridge vlan show
}

# Step 8: Test the isolation.
# $VA1 and $VA2 share VLAN 10, so they still reach each other. $VB1 has an address in the
# same subnet but sits in VLAN 20, so the ARP request from $VA1 is never delivered to it
# and the ping fails: a VLAN separates endpoints at layer 2 whatever their IP addresses.
# The trunk endpoint, which tags VLAN 10 itself, reaches $VA1 through the trunk port.
# The neighbor cache is flushed first so the results do not depend on earlier pings.
test_isolation() {
  step "Step 8: Test the isolation"
  inns "$VA1" ip neigh flush dev "$VA1_ETH"
  echo "Same VLAN (10 and 10):"
  inns "$VA1" ping -c 2 -W 1 "$VA2_IP"
  echo "Different VLANs (10 and 20), same subnet:"
  inns "$VA1" ping -c 2 -W 1 "$VB1_IP" || echo "(failed as expected: different VLANs)"
  inns "$VA1" ip neigh show "$VB1_IP"
  echo "The trunk endpoint (tagged 10) to an access port in VLAN 10:"
  inns "$VT" ping -c 2 -W 1 "$VA1_IP"
  echo "The trunk endpoint cannot reach VLAN 20, which it has no sub-interface for:"
  inns "$VT" ping -c 1 -W 1 "$VB1_IP" || echo "(failed as expected: it only tags VLAN 10)"
}

# Capture ICMP on one interface while the trunk endpoint pings: capture_icmp <namespace> <interface>.
# Runs tcpdump with link-level headers (-e) in the background for at most 5 seconds,
# waits one second so it is listening, then sends one ping.
capture_icmp() {
  local ns="$1" dev="$2"
  show sudo ip netns exec "$ns" timeout 5 tcpdump -l -n -e -c 2 -i "$dev" icmp &
  local capture_pid=$!
  sleep 1
  inns "$VT" ping -c 1 -W 1 "$VA1_IP"
  wait "$capture_pid" || true
}

# Step 9: Watch the VLAN tags.
# The same ping is captured twice. On the trunk endpoint's veth the frames carry an 802.1Q
# tag, which tcpdump prints as 'vlan 10'. On $VA1's veth, the access port, the same frames
# arrive with no tag, because the switch removes it on the way out and adds it on the way
# in. This shows what the 'untagged' flag does and what tagging means on the wire. It is
# skipped without tcpdump.
watch_tags() {
  step "Step 9: Watch the VLAN tags on the trunk and on an access port"
  if ! have tcpdump; then
    echo "tcpdump not installed, skipping"
    return
  fi
  echo "On the trunk side ($VT_ETH): look for 'vlan $VLAN_A':"
  capture_icmp "$VT" "$VT_ETH"
  echo "On the access side ($VA1_ETH): the same frames have no tag:"
  capture_icmp "$VA1" "$VA1_ETH"
}

# Step 10: Read the tables.
# 'bridge vlan show' lists each port's VLANs and their flags (PVID, Egress Untagged). 'bridge
# fdb show' is the forwarding table, and with VLAN filtering on every learned MAC is
# recorded together with its VLAN: the same MAC address could exist in two VLANs
# without clashing. Match the MACs to the endpoint interfaces listed below.
read_tables() {
  step "Step 10: Read the VLAN and forwarding tables"
  inns "$SW" bridge vlan show
  inns "$SW" bridge fdb show br "$BR"
  echo "Endpoint MAC addresses, to match against it:"
  inns "$VA1" ip -br link show "$VA1_ETH"
  inns "$VA2" ip -br link show "$VA2_ETH"
  inns "$VB1" ip -br link show "$VB1_ETH"
  inns "$VT" ip -br link show "$VT_ETH"
}

# Step 11: Clean up (removes the namespaces and links).
# Deleting a namespace destroys the interfaces inside it, which removes every veth pair,
# the bridge and the VLAN sub-interface. The step still looks for leftover ends in the
# host namespace in case the lab stopped between creating a pair and moving it. Only the
# lab-named objects are touched, and it is safe to run when nothing exists.
cleanup() {
  step "Step 11: Clean up (removes the namespaces and links)"
  local link ns
  for link in "$VA1_ETH" "$VA1_PORT" "$VA2_ETH" "$VA2_PORT" "$VB1_ETH" "$VB1_PORT" "$VT_ETH" "$VT_PORT"; do
    if host_link_exists "$link"; then
      show sudo ip link delete "$link"
    fi
  done
  for ns in "$SW" "$VA1" "$VA2" "$VB1" "$VT"; do
    if ns_exists "$ns"; then
      show sudo ip netns delete "$ns"
    else
      echo "Namespace $ns does not exist"
    fi
  done
  show ip netns list
}

# Parse flags, then either run cleanup or execute steps 1-10 in order.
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
  create_switch
  connect_endpoints
  assign_addresses
  ping_before_vlans
  assign_vlans
  test_isolation
  watch_tags
  read_tables

  echo
  echo "Done. Run './run.sh cleanup' to remove $SW and the four endpoint namespaces."
}

main "$@"
