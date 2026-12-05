#!/usr/bin/env bash
# VXLAN overlay - connect containers on two "hosts" with a tunnel over a routed underlay.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    delete the namespaces and links created by the lab (Step 9)
#
# Every command is printed before it runs, so you can copy it and try it by hand.
# Namespace and link commands need root, so they run through sudo. The two "hosts" are
# network namespaces on this machine, so the lab changes no host interface, route, sysctl or firewall rule.
set -euo pipefail

# ---- Configuration (keep in sync with README.md) ----
# Prefixed with 'lab-' so cleanup can never touch anything you made for something else.
# Interface names are limited to 15 characters.
H1="lab-h1"           # first "host"
H2="lab-h2"           # second "host"
C1="lab-c1"           # a "container" on the first host
C2="lab-c2"           # a "container" on the second host

# Underlay: the network between the two hosts, which knows nothing about the containers.
U1="lab-u1"
U2="lab-u2"
UIP1="10.200.10.1"
UIP2="10.200.10.2"
UPREFIX="24"

# Overlay: the network the containers share, carried inside the tunnel.
OVBR="lab-ovbr"       # bridge on each host that the container and the tunnel plug into
VXLAN="lab-vx100"     # the VXLAN device on each host
VNI="100"             # VXLAN network identifier
VXPORT="4789"         # the UDP port VXLAN uses
C1_ETH="lab-c1-eth"   # container end of each veth pair
C1_PORT="lab-c1-port" # bridge end of each veth pair
C2_ETH="lab-c2-eth"
C2_PORT="lab-c2-port"
CIP1="10.200.100.1"
CIP2="10.200.100.2"
CPREFIX="24"
# VXLAN adds 50 bytes of headers, so a container packet must be 50 bytes smaller than the underlay MTU (1500).
CMTU="1450"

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
# Stops if 'ip', 'bridge' (both from iproute2), 'sudo' or 'ping' is missing. 'tcpdump' is
# optional: without it Step 7 is skipped. The VXLAN kernel module is loaded
# automatically the first time a VXLAN device is created, and Step 6 explains the error
# to look for if the kernel has no support.
check_tools() {
  step "Step 1: Check the tools"
  have ip || { echo "ip not found, install iproute2 first" >&2; exit 1; }
  have bridge || { echo "bridge not found, install iproute2 first" >&2; exit 1; }
  have sudo || { echo "sudo not found, install it or run the commands as root" >&2; exit 1; }
  have ping || { echo "ping not found, install iputils-ping first" >&2; exit 1; }
  have tcpdump || echo "tcpdump not found: Step 7 will be skipped (install it to watch the tunnel)"
  show sudo -v
  show uname -r
}

# Step 2: Create the namespaces.
# Four empty network stacks: two stand in for physical hosts ($H1 and $H2) and two for
# containers running on them ($C1 and $C2). Using namespaces for the hosts keeps the
# whole lab on one machine, and it also means nothing in your own network setup is changed.
# They are created only if missing.
create_namespaces() {
  step "Step 2: Create the namespaces $H1, $H2, $C1 and $C2"
  local ns
  for ns in "$H1" "$H2" "$C1" "$C2"; do
    if ns_exists "$ns"; then
      echo "Namespace $ns already exists"
    else
      show sudo ip netns add "$ns"
    fi
  done
  show ip netns list
}

# Step 3: Build the underlay.
# The underlay is the ordinary network between the two hosts: one veth pair with an
# address in 10.200.10.0/24 on each end, as if the hosts were on one LAN. The overlay
# built later needs only this: the hosts can reach each other's IP. Existing
# interfaces and addresses are not created twice. The step ends with a ping across it.
build_underlay() {
  step "Step 3: Build the underlay between $H1 and $H2"
  if ! host_link_exists "$U1" && ! host_link_exists "$U2" && ! ns_link_exists "$H1" "$U1" && ! ns_link_exists "$H2" "$U2"; then
    show sudo ip link add "$U1" type veth peer name "$U2"
  fi
  if host_link_exists "$U1"; then
    show sudo ip link set "$U1" netns "$H1"
  fi
  if host_link_exists "$U2"; then
    show sudo ip link set "$U2" netns "$H2"
  fi
  local pair ns dev addr
  for pair in "$H1:$U1:$UIP1" "$H2:$U2:$UIP2"; do
    IFS=: read -r ns dev addr <<<"$pair"
    if sudo ip netns exec "$ns" ip -br addr show dev "$dev" | grep -q "$addr/"; then
      echo "$dev already has $addr"
    else
      inns "$ns" ip addr add "$addr/$UPREFIX" dev "$dev"
    fi
    inns "$ns" ip link set "$dev" up
    inns "$ns" ip link set lo up
  done
  inns "$H1" ping -c 2 -W 1 "$UIP2"
}

# Connect a container to its host's bridge: connect_container <host> <container> <eth> <port> <ip>.
# Creates a veth pair, moves the container end into the container namespace and the other end into
# the host namespace, plugs that end into the host's bridge, then configures the
# container end with its overlay address and the reduced MTU. A pair that already exists
# is not created twice.
connect_container() {
  local host="$1" container="$2" eth="$3" port="$4" addr="$5"
  if ! host_link_exists "$eth" && ! host_link_exists "$port" \
     && ! ns_link_exists "$container" "$eth" && ! ns_link_exists "$host" "$port"; then
    show sudo ip link add "$port" type veth peer name "$eth"
  fi
  if host_link_exists "$eth"; then
    show sudo ip link set "$eth" netns "$container"
  fi
  if host_link_exists "$port"; then
    show sudo ip link set "$port" netns "$host"
  fi
  inns "$host" ip link set "$port" mtu "$CMTU"
  inns "$host" ip link set "$port" master "$OVBR"
  inns "$host" ip link set "$port" up
  if sudo ip netns exec "$container" ip -br addr show dev "$eth" | grep -q "$addr/"; then
    echo "$eth already has $addr"
  else
    inns "$container" ip addr add "$addr/$CPREFIX" dev "$eth"
  fi
  inns "$container" ip link set "$eth" mtu "$CMTU"
  inns "$container" ip link set "$eth" up
  inns "$container" ip link set lo up
}

# Step 4: Build the containers and the overlay bridges.
# Each host gets a bridge ($OVBR), and each container is plugged into its host's bridge
# with a veth pair, as the bridge lab did. The containers get addresses in one subnet,
# 10.200.100.0/24, which exists nowhere on the underlay. The container interfaces use
# an MTU of 1450 because the tunnel will wrap every packet in 50 bytes of headers.
build_containers() {
  step "Step 4: Build the containers and the bridges on both hosts"
  local host
  for host in "$H1" "$H2"; do
    if ns_link_exists "$host" "$OVBR"; then
      echo "Bridge $OVBR already exists in $host"
    else
      inns "$host" ip link add "$OVBR" type bridge
    fi
    inns "$host" ip link set "$OVBR" up
  done
  connect_container "$H1" "$C1" "$C1_ETH" "$C1_PORT" "$CIP1"
  connect_container "$H2" "$C2" "$C2_ETH" "$C2_PORT" "$CIP2"
}

# Step 5: Ping without the tunnel.
# The containers share a subnet but sit on two separate bridges in two separate
# hosts, with nothing joining the bridges, so $C1's ARP request for $CIP2 is never answered
# and the ping fails with "Destination Host Unreachable". The underlay between the hosts
# works, but nothing carries the container traffic across it yet.
ping_without_tunnel() {
  step "Step 5: Ping $C2 from $C1 before the tunnel exists"
  inns "$C1" ip neigh flush dev "$C1_ETH"
  inns "$C1" ping -c 2 -W 1 "$CIP2" || echo "(failed as expected: the two bridges are not connected)"
}

# Step 6: Create the VXLAN tunnel.
# A VXLAN device wraps each Ethernet frame it receives in a VXLAN header and a UDP packet
# addressed to the other host, and unwraps the ones it receives from there. 'id 100' is
# the VXLAN network identifier (VNI), which separates this overlay from any others on
# the same underlay. 'local' and 'remote' name the two hosts' underlay addresses, so
# every frame goes to the one peer, and 'dstport 4789' is the standard VXLAN UDP port.
# The device is plugged into the bridge, which makes it a port like the container's: from
# the bridge's view the other host's containers are simply behind that port. If this
# command fails with "Operation not supported", the kernel has no VXLAN module.
create_tunnel() {
  step "Step 6: Create the VXLAN tunnel and ping through it"
  local pair ns local_ip remote_ip dev
  for pair in "$H1:$UIP1:$UIP2:$U1" "$H2:$UIP2:$UIP1:$U2"; do
    IFS=: read -r ns local_ip remote_ip dev <<<"$pair"
    if ns_link_exists "$ns" "$VXLAN"; then
      echo "$VXLAN already exists in $ns"
    else
      inns "$ns" ip link add "$VXLAN" type vxlan id "$VNI" local "$local_ip" remote "$remote_ip" dstport "$VXPORT" dev "$dev"
    fi
    inns "$ns" ip link set "$VXLAN" master "$OVBR"
    inns "$ns" ip link set "$VXLAN" up
  done
  inns "$H1" ip -d link show dev "$VXLAN"
  inns "$C1" ping -c 3 -W 1 "$CIP2"
}

# Step 7: Watch the encapsulation on the underlay.
# Captures on the underlay interface of $H2 while $C1 pings $C2. The underlay carries
# no container addresses: tcpdump shows UDP packets between 10.200.10.1 and 10.200.10.2
# on port 4789, decodes the VXLAN header with the VNI, and then shows the inner frame,
# which is the ARP and ICMP between 10.200.100.1 and 10.200.100.2. The neighbor cache is flushed
# first so the ARP request crosses the tunnel too. It stops after 8 packets or 5 seconds.
capture_underlay() {
  step "Step 7: Watch the encapsulation on the underlay"
  if ! have tcpdump; then
    echo "tcpdump not installed, skipping"
    return
  fi
  inns "$C1" ip neigh flush dev "$C1_ETH"
  inns "$C2" ip neigh flush dev "$C2_ETH"
  echo "Capturing in the background, then pinging:"
  show sudo ip netns exec "$H2" timeout 5 tcpdump -l -n -c 8 -i "$U2" "udp port $VXPORT" &
  local capture_pid=$!
  sleep 1
  inns "$C1" ping -c 1 -W 1 "$CIP2"
  wait "$capture_pid" || true
}

# Step 8: Read the forwarding tables.
# 'bridge fdb show dev <vxlan>' lists the VXLAN device's forwarding entries. The all-zero MAC
# 00:00:00:00:00:00 with 'dst <remote>' is the default entry: frames for any MAC not
# learned yet, and every broadcast such as an ARP request, go to that remote host. The
# bridge's own table shows the container MACs, each against the port it was learned on:
# the local container behind its veth, the remote container behind the VXLAN device.
read_tables() {
  step "Step 8: Read the forwarding tables"
  echo "The tunnel's own entries on $H1:"
  inns "$H1" bridge fdb show dev "$VXLAN"
  echo "The bridge's table on $H1 (a MAC learned over the tunnel sits behind $VXLAN):"
  inns "$H1" bridge fdb show br "$OVBR"
  echo "The MAC addresses of the two container interfaces, to match against it:"
  inns "$C1" ip -br link show "$C1_ETH"
  inns "$C2" ip -br link show "$C2_ETH"
}

# Step 9: Clean up (removes the namespaces and links).
# Deleting a namespace destroys the interfaces inside it, which removes every veth pair, bridge
# and VXLAN device the lab created. The step still looks for leftover ends in the host
# namespace in case the lab stopped between creating a pair and moving it. Only the
# lab-named objects are touched, and it is safe to run when nothing exists.
cleanup() {
  step "Step 9: Clean up (removes the namespaces and links)"
  local link ns
  for link in "$U1" "$U2" "$C1_ETH" "$C1_PORT" "$C2_ETH" "$C2_PORT"; do
    if host_link_exists "$link"; then
      show sudo ip link delete "$link"
    fi
  done
  for ns in "$H1" "$H2" "$C1" "$C2"; do
    if ns_exists "$ns"; then
      show sudo ip netns delete "$ns"
    else
      echo "Namespace $ns does not exist"
    fi
  done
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
  create_namespaces
  build_underlay
  build_containers
  ping_without_tunnel
  create_tunnel
  capture_underlay
  read_tables

  echo
  echo "Done. Run './run.sh cleanup' to remove $H1, $H2, $C1 and $C2."
}

main "$@"
