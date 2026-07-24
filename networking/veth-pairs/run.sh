#!/usr/bin/env bash
# veth pairs - connect two network namespaces with a virtual cable and follow one ping.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    delete the namespaces and veth pair created by the lab (Step 10)
#
# Every command is printed before it runs, so you can copy it and try it by hand.
# Namespace and link commands need root, so they run through sudo.
set -euo pipefail

# ---- Configuration (keep in sync with README.md) ----
# Prefixed with 'lab-' so cleanup can never touch anything you made for something else.
NS1="lab-ns1"
NS2="lab-ns2"
# Interface names are limited to 15 characters.
VETH1="lab-veth1"
VETH2="lab-veth2"
# Both ends sit in one subnet, chosen to avoid Docker's 172.17-172.21.0.0/16 and typical LANs.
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

# Step 1: Check the tools.
# Stops if 'ip' or 'sudo' is missing. 'ping' is needed for the test and 'tcpdump' is
# optional: without it Step 9 is skipped and the rest still works. Creating
# namespaces and links needs root, so the commands that change anything use sudo.
check_tools() {
  step "Step 1: Check the tools"
  have ip || { echo "ip not found, install iproute2 first" >&2; exit 1; }
  have sudo || { echo "sudo not found, install it or run the commands as root" >&2; exit 1; }
  have ping || { echo "ping not found, install iputils-ping first" >&2; exit 1; }
  have tcpdump || echo "tcpdump not found: Step 9 will be skipped (install it to watch the packets)"
  show sudo -v
}

# Step 2: Create the namespaces.
# Each namespace is an empty network stack, as in the previous lab. They are created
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

# Step 3: Create the veth pair.
# A veth pair is two virtual interfaces joined like the ends of a cable: whatever is
# sent into one end comes out of the other. Both ends start in the host namespace.
# The step is skipped if either end already exists, in the host or in a namespace.
create_veth_pair() {
  step "Step 3: Create the veth pair $VETH1 <-> $VETH2"
  if host_link_exists "$VETH1" || ns_link_exists "$NS1" "$VETH1" || ns_link_exists "$NS2" "$VETH2"; then
    echo "The veth pair already exists"
  else
    show sudo ip link add "$VETH1" type veth peer name "$VETH2"
  fi
  echo "Both ends, wherever they are right now:"
  show ip -br link show type veth
}

# Step 4: Move each end into its namespace.
# 'ip link set <dev> netns <ns>' hands an interface to another namespace. It
# disappears from the host and shows up inside the namespace, still connected to its
# peer. This is how a container gets its network device: one end stays outside
# and the other goes into the container. Ends that are already inside are left alone.
move_ends() {
  step "Step 4: Move $VETH1 into $NS1 and $VETH2 into $NS2"
  if host_link_exists "$VETH1"; then
    show sudo ip link set "$VETH1" netns "$NS1"
  else
    echo "$VETH1 is already in a namespace"
  fi
  if host_link_exists "$VETH2"; then
    show sudo ip link set "$VETH2" netns "$NS2"
  else
    echo "$VETH2 is already in a namespace"
  fi
  echo "The host no longer sees them:"
  show ip -br link show type veth || true
  echo "Each namespace sees its own end, and it is DOWN:"
  inns "$NS1" ip -br link
  inns "$NS2" ip -br link
}

# Step 5: Assign addresses and bring the interfaces up.
# Both ends get an address in one subnet (10.200.0.0/24), and 'ip link set up' enables
# them; the loopback goes up too. Adding an address with a prefix also adds the
# connected route 10.200.0.0/24 dev <veth> automatically, which is why no 'ip route add' is
# needed for two hosts on the same subnet. Existing addresses are not added twice.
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

# Step 6: Inspect each side.
# Shows the interface, address and routes in each namespace. Each side has only its own
# end of the cable and one connected route for 10.200.0.0/24. There is no default
# route, so only addresses in that subnet are reachable. The neighbor table is empty
# because nothing has talked yet.
inspect_both() {
  step "Step 6: Inspect both namespaces"
  local ns
  for ns in "$NS1" "$NS2"; do
    echo "--- $ns ---"
    inns "$ns" ip -br addr
    inns "$ns" ip route
    inns "$ns" ip neigh
  done
}

# Step 7: Ask which route a packet takes.
# 'ip route get' runs the kernel's route lookup for the peer's address from inside
# $NS1. The answer has no 'via': the destination is on a directly connected subnet,
# so the packet goes straight out of the veth and no gateway is involved.
trace_route_choice() {
  step "Step 7: Ask which route a packet from $NS1 to $IP2 takes"
  inns "$NS1" ip route get "$IP2"
}

# Step 8: Ping across the cable and read the neighbor tables.
# The first ping makes $NS1 send an ARP request ("who has 10.200.0.2?") out of its end of
# the cable, and $NS2's end answers with its MAC address. Both namespaces cache what
# they learned in their neighbor tables. Any stale entries are flushed first, so the
# table is empty before the ping and is filled by it.
ping_across() {
  step "Step 8: Ping $IP2 from $NS1 and read the neighbor tables"
  inns "$NS1" ip neigh flush dev "$VETH1"
  inns "$NS2" ip neigh flush dev "$VETH2"
  echo "Neighbor table before:"
  inns "$NS1" ip neigh
  inns "$NS1" ping -c 3 -W 1 "$IP2"
  echo "Neighbor table after (compare the MACs with 'ip -br link' of each end):"
  inns "$NS1" ip neigh
  inns "$NS2" ip neigh
  inns "$NS1" ip -br link show "$VETH1"
  inns "$NS2" ip -br link show "$VETH2"
}

# Step 9: Watch the packets on the cable.
# Starts tcpdump on $NS2's end of the cable, flushes the neighbor cache so ARP happens
# again, and pings from $NS1. The capture shows the ARP request and reply, then the ICMP
# echo request and reply, with MAC addresses (-e) and no name lookups (-n). It stops
# after 6 packets or 5 seconds, whichever comes first. Skipped without tcpdump.
capture_packets() {
  step "Step 9: Watch the packets on $VETH2"
  if ! have tcpdump; then
    echo "tcpdump not installed, skipping"
    return
  fi
  inns "$NS1" ip neigh flush dev "$VETH1"
  inns "$NS2" ip neigh flush dev "$VETH2"
  echo "Capturing in the background, then pinging:"
  show sudo ip netns exec "$NS2" timeout 5 tcpdump -l -n -e -c 6 -i "$VETH2" "arp or icmp" &
  local capture_pid=$!
  sleep 1
  inns "$NS1" ping -c 1 -W 1 "$IP2"
  wait "$capture_pid" || true
}

# Step 10: Clean up (removes the namespaces and the veth pair).
# Deleting a namespace destroys the interfaces inside it, and removing one end of a
# veth pair removes the other. The step still looks for a leftover end in the host
# namespace in case the lab stopped between creating and moving it. Only the
# lab-named objects are touched, and it is safe to run when nothing exists.
cleanup() {
  step "Step 10: Clean up (removes the namespaces and the veth pair)"
  local veth ns
  for veth in "$VETH1" "$VETH2"; do
    if host_link_exists "$veth"; then
      show sudo ip link delete "$veth"
    fi
  done
  for ns in "$NS1" "$NS2"; do
    if ns_exists "$ns"; then
      show sudo ip netns delete "$ns"
    else
      echo "Namespace $ns does not exist"
    fi
  done
  show ip netns list
  show ip -br link show type veth || true
}

# Parse flags, then either run cleanup or execute steps 1-9 in order.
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
  create_veth_pair
  move_ends
  configure_interfaces
  inspect_both
  trace_route_choice
  ping_across
  capture_packets

  echo
  echo "Done. Run './run.sh cleanup' to remove $NS1, $NS2 and the veth pair."
}

main "$@"
