#!/usr/bin/env bash
# IP forwarding and routing - put a router namespace between two subnets.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    delete the namespaces created by the lab (Step 9)
#
# Every command is printed before it runs, so you can copy it and try it by hand.
# Namespace and link commands need root, so they run through sudo.
set -euo pipefail

# ---- Configuration (keep in sync with README.md) ----
# Prefixed with 'lab-' so cleanup can never touch anything you made for something else.
NS1="lab-ns1"
NS2="lab-ns2"
ROUTER="lab-router"
# Interface names are limited to 15 characters. Each veth pair joins a host namespace to the router.
NS1_DEV="lab-a1"
R1_DEV="lab-r1"
NS2_DEV="lab-b2"
R2_DEV="lab-r2"
# Two subnets inside 10.200.0.0/16, which avoids Docker's 172.17-172.21.0.0/16 and typical LANs.
NS1_IP="10.200.1.2"
R1_IP="10.200.1.1"
NS2_IP="10.200.2.2"
R2_IP="10.200.2.1"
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

# Print the links in a namespace other than lo and the allowed one: stray_links <namespace> <allowed>.
stray_links() {
  sudo ip netns exec "$1" ip -o link | awk -F': ' '{print $2}' | cut -d@ -f1 | grep -vx -e lo -e "$2" || true
}

# Step 1: Check the tools.
# Stops if 'ip', 'sudo' or 'ping' is missing. Creating namespaces and links needs root,
# so the commands that change anything use sudo. It also stops if an earlier lab left
# its own interfaces in lab-ns1 or lab-ns2, since this lab needs those namespaces to
# hold only the interface it creates.
check_tools() {
  step "Step 1: Check the tools"
  have ip || { echo "ip not found, install iproute2 first" >&2; exit 1; }
  have sudo || { echo "sudo not found, install it or run the commands as root" >&2; exit 1; }
  have ping || { echo "ping not found, install iputils-ping first" >&2; exit 1; }
  show sudo -v
  local pair ns dev stray
  for pair in "$NS1:$NS1_DEV" "$NS2:$NS2_DEV"; do
    IFS=: read -r ns dev <<<"$pair"
    if ns_exists "$ns"; then
      stray=$(stray_links "$ns" "$dev")
      if [[ -n "$stray" ]]; then
        echo "$ns still holds interfaces from an earlier lab: $stray" >&2
        echo "Run that lab's './run.sh cleanup' first." >&2
        exit 1
      fi
    fi
  done
}

# Step 2: Create the namespaces.
# Three empty network stacks: two hosts and a router. A router namespace is nothing
# special; it becomes a router because forwarding is switched on inside it and it
# has an interface in each subnet. They are created only if missing.
create_namespaces() {
  step "Step 2: Create the namespaces $NS1, $NS2 and $ROUTER"
  local ns
  for ns in "$NS1" "$NS2" "$ROUTER"; do
    if ns_exists "$ns"; then
      echo "Namespace $ns already exists"
    else
      show sudo ip netns add "$ns"
    fi
  done
  show ip netns list
}

# Connect a host namespace to the router: connect_router <namespace> <ns-end> <router-end>.
# Creates a veth pair, then moves one end into the host namespace and the other into the
# router namespace, so the cable runs between them. A pair that already exists is not
# created twice.
connect_router() {
  local ns="$1" veth="$2" router_end="$3"
  if ! host_link_exists "$veth" && ! host_link_exists "$router_end" \
     && ! ns_link_exists "$ns" "$veth" && ! ns_link_exists "$ROUTER" "$router_end"; then
    show sudo ip link add "$veth" type veth peer name "$router_end"
  fi
  if host_link_exists "$veth"; then
    show sudo ip link set "$veth" netns "$ns"
  fi
  if host_link_exists "$router_end"; then
    show sudo ip link set "$router_end" netns "$ROUTER"
  fi
}

# Step 3: Connect each host to the router.
# One veth pair per subnet: $NS1 to the router, and $NS2 to the router. The router
# ends up with two interfaces, one on each side, and the hosts never share a link, so
# the only way from $NS1 to $NS2 is through the router.
connect_namespaces() {
  step "Step 3: Connect $NS1 and $NS2 to $ROUTER with veth pairs"
  connect_router "$NS1" "$NS1_DEV" "$R1_DEV"
  connect_router "$NS2" "$NS2_DEV" "$R2_DEV"
  inns "$ROUTER" ip -br link
}

# Step 4: Assign addresses and bring the interfaces up.
# $NS1 and the router's first interface share 10.200.1.0/24, and $NS2 and the router's
# second interface share 10.200.2.0/24. Each address also creates a connected route for
# its subnet, so the router can reach both sides directly and each host can reach only
# the router. Existing addresses are not added twice.
configure_interfaces() {
  step "Step 4: Assign addresses and bring the interfaces up"
  local entry ns dev addr
  for entry in "$NS1:$NS1_DEV:$NS1_IP" "$ROUTER:$R1_DEV:$R1_IP" \
               "$NS2:$NS2_DEV:$NS2_IP" "$ROUTER:$R2_DEV:$R2_IP"; do
    IFS=: read -r ns dev addr <<<"$entry"
    if sudo ip netns exec "$ns" ip -br addr show dev "$dev" | grep -q "$addr/"; then
      echo "$dev already has $addr"
    else
      inns "$ns" ip addr add "$addr/$PREFIX" dev "$dev"
    fi
    inns "$ns" ip link set "$dev" up
  done
  for ns in "$NS1" "$NS2" "$ROUTER"; do
    inns "$ns" ip link set lo up
  done
  inns "$ROUTER" ip -br addr
}

# Step 5: Ping before there are any routes.
# $NS1 only knows its own subnet, so a packet for 10.200.2.2 has no route and the ping
# fails at once with "Network is unreachable": the packet never even leaves $NS1. Any
# default route from an earlier run is removed first so the result is the same every time.
ping_without_routes() {
  step "Step 5: Ping $NS2 from $NS1 before any routes exist"
  local ns
  for ns in "$NS1" "$NS2"; do
    if [[ -n "$(sudo ip netns exec "$ns" ip route show default)" ]]; then
      inns "$ns" ip route del default
    fi
  done
  inns "$NS1" ip route
  inns "$NS1" ping -c 1 -W 1 "$NS2_IP" || echo "(failed as expected: $NS1 has no route to $NS2_IP)"
}

# Step 6: Add default routes and ping with forwarding off.
# A default route tells each host to send everything it can't deliver locally to the
# router: 'default via 10.200.1.1' in $NS1 and 'default via 10.200.2.1' in $NS2. The ping
# now leaves $NS1 and reaches the router, but the router drops it, because ip_forward
# is 0 and a Linux host does not pass packets between interfaces unless told to. The
# sysctl is per network namespace, so this changes only the router namespace and
# never the host's own setting. The step sets it to 0 explicitly so reruns behave alike.
ping_with_forwarding_off() {
  step "Step 6: Add default routes and ping with forwarding off"
  inns "$NS1" ip route replace default via "$R1_IP"
  inns "$NS2" ip route replace default via "$R2_IP"
  inns "$ROUTER" sysctl -w net.ipv4.ip_forward=0
  inns "$NS1" ip route get "$NS2_IP"
  inns "$NS1" ping -c 2 -W 1 "$NS2_IP" || echo "(failed as expected: $ROUTER does not forward yet)"
}

# Step 7: Turn forwarding on and ping again.
# 'sysctl -w net.ipv4.ip_forward=1' inside the router namespace makes it pass packets
# from one interface to the other, following its routing table. The ping now works,
# and the reply's TTL is one lower than a direct ping would give (63 instead of 64),
# because the router decrements it once. The host's own ip_forward is printed before
# and after to show it was never touched.
ping_with_forwarding_on() {
  step "Step 7: Turn forwarding on in $ROUTER and ping again"
  echo "Host ip_forward before:"
  show cat /proc/sys/net/ipv4/ip_forward
  inns "$ROUTER" sysctl -w net.ipv4.ip_forward=1
  inns "$NS1" ping -c 3 -W 1 "$NS2_IP"
  echo "Host ip_forward after (unchanged):"
  show cat /proc/sys/net/ipv4/ip_forward
}

# Step 8: Break the return route.
# Routing has to work in both directions. Removing $NS2's default route lets the echo
# request still arrive (the router forwards it), but $NS2 has no route to 10.200.1.2
# for the reply, so it can't answer and the ping fails. 'ip route get' in $NS2 shows
# the missing route. The route is restored afterwards so the lab is left working.
break_return_route() {
  step "Step 8: Break the return route in $NS2"
  inns "$NS2" ip route del default
  inns "$NS2" ip route get "$NS1_IP" || echo "(no route from $NS2 back to $NS1_IP)"
  inns "$NS1" ping -c 2 -W 1 "$NS2_IP" || echo "(failed as expected: the request arrives, but $NS2 can't reply)"
  echo "Restoring the route:"
  inns "$NS2" ip route replace default via "$R2_IP"
  inns "$NS1" ping -c 1 -W 1 "$NS2_IP"
}

# Step 9: Clean up (removes the namespaces).
# Deleting a namespace destroys the interfaces inside it, which removes every veth
# pair, and the router's ip_forward setting disappears with its namespace. The host's
# interfaces, routes, ip_forward and iptables rules were never changed, so nothing
# else needs undoing. It is safe to run when the namespaces are already gone.
cleanup() {
  step "Step 9: Clean up (removes the namespaces)"
  local ns
  for ns in "$NS1" "$NS2" "$ROUTER"; do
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
  connect_namespaces
  configure_interfaces
  ping_without_routes
  ping_with_forwarding_off
  ping_with_forwarding_on
  break_return_route

  echo
  echo "Done. Run './run.sh cleanup' to remove $NS1, $NS2 and $ROUTER."
}

main "$@"
