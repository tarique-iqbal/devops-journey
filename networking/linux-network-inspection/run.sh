#!/usr/bin/env bash
# Linux network inspection - a read-only tour of interfaces, addresses, routes and the neighbor table.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    nothing to clean up (this lab changes no system state)
#
# Every command is printed before it runs, so you can copy it and try it by hand.
set -euo pipefail

# ---- Configuration (keep in sync with README.md) ----
# Destination used to ask the kernel which route a packet would take.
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

# Return success if the given command is on PATH.
have() { command -v "$1" >/dev/null 2>&1; }

# Step 1: Check the tools.
# Stops if 'ip' (from iproute2) or 'ping' is missing. Every other command in this
# lab is a subcommand of 'ip', which talks to the kernel over netlink and replaces
# the older ifconfig, route and arp tools. None of the steps needs root.
check_tools() {
  step "Step 1: Check the tools"
  have ip || { echo "ip not found, install iproute2 first" >&2; exit 1; }
  have ping || { echo "ping not found, install iputils-ping first" >&2; exit 1; }
  show ip -V
}

# Step 2: Inspect the interfaces.
# Lists the network devices the kernel knows about: the loopback 'lo', your real
# NIC, and any virtual ones (Docker bridges, veth ends, VPN tunnels). The flags show
# the state: UP means administratively enabled, LOWER_UP means a link is present.
# The MAC address on each line is the layer 2 identity that ARP resolves to.
inspect_links() {
  step "Step 2: Inspect the interfaces"
  show ip -br link
  show ip link show
}

# Step 3: Inspect the IP addresses.
# Shows which addresses are assigned to which interface. An interface can carry
# several, and each is written as address/prefix-length (for example 192.168.1.20/24,
# where /24 says which part is the network). The brief form is easy to scan, and the
# IPv4-only form shows details such as the broadcast address and the scope.
inspect_addresses() {
  step "Step 3: Inspect the IP addresses"
  show ip -br addr
  show ip -4 addr show
}

# Step 4: Inspect the routing table.
# Prints the main routing table: the 'default via <gateway>' line is where packets
# go when no more specific route matches, and the lines with 'scope link' are the
# directly connected subnets, reachable without a gateway. The kernel always picks
# the most specific (longest prefix) matching route.
inspect_routes() {
  step "Step 4: Inspect the routing table"
  show ip route
}

# Step 5: Ask which route a packet to TARGET_IP takes.
# 'ip route get' runs the kernel's own route lookup without sending anything. The
# answer gives the next hop ('via'), the outgoing interface ('dev') and the source
# address the packet would carry ('src'). If the destination were on a directly
# connected subnet there would be no 'via'.
trace_route_choice() {
  step "Step 5: Ask which route a packet to $TARGET_IP takes"
  show ip route get "$TARGET_IP"
}

# Step 6: Inspect the neighbor table before sending anything.
# The neighbor table maps IP addresses on the local network to MAC addresses, which
# is what ARP (IPv4) fills in. Entries have a state: REACHABLE was confirmed
# recently, STALE is known but unconfirmed, DELAY and PROBE are being re-checked,
# and FAILED means nobody answered. An empty table is normal on a quiet host.
inspect_neighbors_before() {
  step "Step 6: Inspect the neighbor table before sending anything"
  show ip neigh
}

# Step 7: Ping the default gateway and watch its neighbor entry.
# Finds the gateway from the default route, shows its entry, sends one ping, then
# shows the entry again. To reach an on-link address the kernel must know its MAC, so
# it sends an ARP request first. The gateway's entry appears (or goes STALE to
# REACHABLE) as a result. A failed ping does not stop the lab, since some networks
# drop ICMP; the entry still shows whether ARP worked.
ping_gateway() {
  step "Step 7: Ping the default gateway and watch its neighbor entry"
  local gateway dev
  gateway=$(ip -4 route show default | awk '{print $3; exit}')
  dev=$(ip -4 route show default | awk '{print $5; exit}')
  if [[ -z "$gateway" ]]; then
    echo "No default route found, so there is no gateway to ping" >&2
    exit 1
  fi
  echo "Default gateway: $gateway on $dev"
  echo "Before:"
  show ip neigh show to "$gateway" dev "$dev" || true
  show ping -c 1 -W 2 "$gateway" || echo "(ping got no reply, ICMP may be blocked)"
  echo "After:"
  show ip neigh show to "$gateway" dev "$dev"
}

# Step 8: Summarize what the host would do.
# Pulls the answer to the lab's question out of 'ip route get': which interface,
# which gateway and which source address a packet to TARGET_IP uses. Reading it as a
# sentence is the point: the packet leaves through DEV, is addressed at layer 2 to the
# gateway's MAC (found by ARP in Step 7) and carries SRC as its source IP.
summarize() {
  step "Step 8: Summarize the path to $TARGET_IP"
  local route via dev src
  route=$(ip route get "$TARGET_IP" | head -n 1)
  via=$(awk '{for (i=1;i<NF;i++) if ($i=="via") print $(i+1)}' <<<"$route")
  dev=$(awk '{for (i=1;i<NF;i++) if ($i=="dev") print $(i+1)}' <<<"$route")
  src=$(awk '{for (i=1;i<NF;i++) if ($i=="src") print $(i+1)}' <<<"$route")
  echo "A packet to $TARGET_IP leaves through interface ${dev:-?}"
  echo "with source address ${src:-?}, next hop ${via:-<none, destination is on-link>}."
}

# This lab only reads state (and sends one ping), so there is nothing to remove.
# The neighbor entry Step 7 creates ages out by itself.
cleanup() {
  echo "Nothing to clean up: this lab changes no system state."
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
  inspect_links
  inspect_addresses
  inspect_routes
  trace_route_choice
  inspect_neighbors_before
  ping_gateway
  summarize

  echo
  echo "Done. Nothing was changed on this host."
}

main "$@"
