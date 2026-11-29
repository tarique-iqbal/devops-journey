#!/usr/bin/env bash
# iptables NAT / MASQUERADE - give namespaces on a bridge access to the internet through the host.
#
# Usage:
#   ./run.sh            run all steps, pausing before each one
#   ./run.sh -y         run all steps without pausing
#   ./run.sh cleanup    undo everything the lab changed on the host (Step 11)
#
# Every command is printed before it runs, so you can copy it and try it by hand.
# This lab CHANGES HOST STATE (ip_forward and iptables rules). Cleanup restores the original
# ip_forward value and deletes exactly the rules this script added.
set -euo pipefail

# ---- Configuration (keep in sync with README.md) ----
# Prefixed with 'lab-' so cleanup can never touch anything you made for something else.
NS1="lab-ns1"
NS2="lab-ns2"
BRIDGE="lab-br0"
# Interface names are limited to 15 characters.
VETH1="lab-v1"
VETH1_BR="lab-v1-br"
VETH2="lab-v2"
VETH2_BR="lab-v2-br"
# One subnet inside 10.200.0.0/16 (avoids Docker's 172.17-172.21.0.0/16). The bridge
# holds the gateway address and the namespaces use it as their default route.
SUBNET="10.200.0.0/24"
GW_IP="10.200.0.1"
NS1_IP="10.200.0.11"
NS2_IP="10.200.0.12"
PREFIX="24"
# Destination for the internet tests, and a public resolver for the namespaces
# (the host's own resolver, often 127.0.0.53, is not reachable from inside a namespace).
TARGET_IP="8.8.8.8"
TARGET_NAME="example.com"
DNS_SERVER="8.8.8.8"

# The original ip_forward value is saved here so cleanup can restore it.
STATE_FILE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/.ip_forward.orig"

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

# Add an iptables rule unless it already exists: ensure_rule <table> <chain> <-I|-A> <rule...>.
ensure_rule() {
  local table="$1" chain="$2" action="$3"
  shift 3
  if sudo iptables -t "$table" -C "$chain" "$@" 2>/dev/null; then
    echo "Rule already present in $table/$chain: $*"
  else
    show sudo iptables -t "$table" "$action" "$chain" "$@"
  fi
}

# Delete an iptables rule if it exists: delete_rule <table> <chain> <rule...>.
delete_rule() {
  local table="$1" chain="$2"
  shift 2
  if sudo iptables -t "$table" -C "$chain" "$@" 2>/dev/null; then
    show sudo iptables -t "$table" -D "$chain" "$@"
  fi
}

# Step 1: Check the tools.
# Stops if 'ip', 'bridge', 'iptables', 'sudo' or 'ping' is missing. 'conntrack' and
# 'getent' are optional: without them Steps 9 and 10 print less. It also stops if an
# earlier lab left interfaces behind that would clash with this lab's addresses: a
# bridge without the gateway address (lab 4) or extra interfaces in the namespaces.
check_tools() {
  step "Step 1: Check the tools"
  have ip || { echo "ip not found, install iproute2 first" >&2; exit 1; }
  have bridge || { echo "bridge not found, install iproute2 first" >&2; exit 1; }
  have iptables || { echo "iptables not found, install it first" >&2; exit 1; }
  have sudo || { echo "sudo not found, install it or run the commands as root" >&2; exit 1; }
  have ping || { echo "ping not found, install iputils-ping first" >&2; exit 1; }
  have conntrack || echo "conntrack not found: Step 10 will skip the connection table (install conntrack or conntrack-tools)"
  show sudo -v
  show sudo iptables --version

  if host_link_exists "$BRIDGE" && ! ip -br addr show dev "$BRIDGE" | grep -q "$GW_IP/"; then
    echo "$BRIDGE exists without the gateway address $GW_IP (left by lab 4?)." >&2
    echo "Run ../linux-bridge/run.sh cleanup first." >&2
    exit 1
  fi
  local pair ns dev stray
  for pair in "$NS1:$VETH1" "$NS2:$VETH2"; do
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

# Step 2: Record and inspect the host's forwarding and firewall state.
# Saves the current value of the host's net.ipv4.ip_forward to a file (only the first
# time, so a re-run keeps the true original) so cleanup can restore it. Then prints what
# matters for NAT: the ip_forward value, the policy of the filter table's FORWARD chain
# (Docker sets it to DROP, which blocks forwarded traffic until accept rules exist), and
# the current NAT POSTROUTING rules.
record_host_state() {
  step "Step 2: Record and inspect the host's forwarding and firewall state"
  show sysctl net.ipv4.ip_forward
  if [[ -f "$STATE_FILE" ]]; then
    echo "Original ip_forward already recorded: $(cat "$STATE_FILE")"
  else
    cat /proc/sys/net/ipv4/ip_forward >"$STATE_FILE"
    echo "Recorded original ip_forward value: $(cat "$STATE_FILE") (in $STATE_FILE)"
  fi
  echo "FORWARD chain policy and first rules:"
  show sudo iptables -S FORWARD
  echo "NAT POSTROUTING rules:"
  show sudo iptables -t nat -S POSTROUTING
}

# Connect one namespace to the bridge: connect_namespace <namespace> <ns-end> <bridge-end>.
# Creates a veth pair, moves one end into the namespace and plugs the other into the
# bridge. A pair that already exists is not created twice.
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

# Step 3: Build the bridge network.
# Creates the two namespaces, a bridge and one veth pair per namespace, as in the bridge
# lab. The difference is that the bridge now carries the gateway address 10.200.0.1/24:
# the host gets an interface in the lab subnet, which is what the namespaces will send
# their off-subnet traffic to. Each piece is skipped if it already exists.
build_network() {
  step "Step 3: Build the bridge network"
  local ns
  for ns in "$NS1" "$NS2"; do
    if ns_exists "$ns"; then
      echo "Namespace $ns already exists"
    else
      show sudo ip netns add "$ns"
    fi
  done
  if host_link_exists "$BRIDGE"; then
    echo "Bridge $BRIDGE already exists"
  else
    show sudo ip link add "$BRIDGE" type bridge
  fi
  if ip -br addr show dev "$BRIDGE" | grep -q "$GW_IP/"; then
    echo "$BRIDGE already has $GW_IP"
  else
    show sudo ip addr add "$GW_IP/$PREFIX" dev "$BRIDGE"
  fi
  show sudo ip link set "$BRIDGE" up
  connect_namespace "$NS1" "$VETH1" "$VETH1_BR"
  connect_namespace "$NS2" "$VETH2" "$VETH2_BR"
  show ip -br addr show dev "$BRIDGE"
  show ip -br link show master "$BRIDGE"
}

# Step 4: Configure the namespaces.
# Each namespace gets an address in the subnet, its loopback up, and a default route via
# the bridge's gateway address. The default route is what sends 8.8.8.8 and every other
# off-subnet destination to the host. 'ip route replace' keeps the step repeatable.
configure_namespaces() {
  step "Step 4: Give the namespaces addresses and a default route via $GW_IP"
  local pair ns dev addr
  for pair in "$NS1:$VETH1:$NS1_IP" "$NS2:$VETH2:$NS2_IP"; do
    IFS=: read -r ns dev addr <<<"$pair"
    if sudo ip netns exec "$ns" ip -br addr show dev "$dev" | grep -q "$addr/"; then
      echo "$dev already has $addr"
    else
      inns "$ns" ip addr add "$addr/$PREFIX" dev "$dev"
    fi
    inns "$ns" ip link set "$dev" up
    inns "$ns" ip link set lo up
    inns "$ns" ip route replace default via "$GW_IP"
  done
  inns "$NS1" ip route
}

# Step 5: Test before any host changes.
# The gateway address belongs to the host itself, so $NS1 can reach it with no
# forwarding at all: that part works. A destination on the internet needs the host to
# forward the packet and rewrite its source address, and neither is set up yet, so the
# ping to $TARGET_IP gets no reply. The same test is repeated after each change below.
test_before_changes() {
  step "Step 5: Test connectivity before changing the host"
  echo "The gateway (the host's own address on the bridge):"
  inns "$NS1" ping -c 1 -W 2 "$GW_IP" || echo "(no reply: the host's INPUT firewall may be dropping ICMP from the bridge)"
  echo "The other namespace, through the bridge:"
  inns "$NS1" ping -c 1 -W 2 "$NS2_IP" || echo "(no reply: bridged traffic may be dropped by the FORWARD chain, see Step 7)"
  echo "The internet:"
  inns "$NS1" ping -c 2 -W 2 "$TARGET_IP" || echo "(failed as expected: nothing forwards or translates the traffic yet)"
}

# Step 6: Turn on IP forwarding on the host.
# 'sysctl -w net.ipv4.ip_forward=1' lets the host pass packets from the bridge out of
# its real interface. Docker usually sets it to 1 already, in which case nothing
# changes. Forwarding alone is not enough: the packets leave with the private source
# address 10.200.0.x, which the internet can't route back, so the ping still gets no
# reply. Cleanup restores the value recorded in Step 2.
enable_forwarding() {
  step "Step 6: Turn on IP forwarding on the host"
  show sudo sysctl -w net.ipv4.ip_forward=1
  inns "$NS1" ping -c 2 -W 2 "$TARGET_IP" || echo "(still failing: the source address 10.200.0.x is private and can't be routed back)"
}

# Step 7: Accept forwarded traffic in the FORWARD chain.
# If a firewall sets the FORWARD policy to DROP (Docker does), forwarded packets are
# discarded however ip_forward is set. Two rules are inserted at the top: accept
# everything coming in from the bridge, and accept traffic going out to the bridge only
# if it belongs to a connection that already exists (replies). Both are matched by the
# bridge's name, so no other traffic is affected, and cleanup deletes exactly these rules.
allow_forwarding() {
  step "Step 7: Accept forwarded traffic to and from $BRIDGE"
  ensure_rule filter FORWARD -I -i "$BRIDGE" -j ACCEPT
  ensure_rule filter FORWARD -I -o "$BRIDGE" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
  show sudo iptables -S FORWARD
  inns "$NS1" ping -c 2 -W 2 "$TARGET_IP" || echo "(still failing: the packets are forwarded, but their source address is not translated yet)"
}

# Step 8: Add the MASQUERADE rule.
# In the nat table's POSTROUTING chain, MASQUERADE rewrites the source address of packets
# leaving the subnet to the address of the outgoing interface, and remembers the mapping
# so replies are translated back. '! -o lab-br0' skips traffic that stays on the bridge,
# and naming the subnet means only lab traffic is translated. No interface name of the
# real NIC is needed, so the rule works whatever the uplink is.
add_masquerade() {
  step "Step 8: Add the MASQUERADE rule"
  ensure_rule nat POSTROUTING -A -s "$SUBNET" ! -o "$BRIDGE" -j MASQUERADE
  show sudo iptables -t nat -S POSTROUTING
  inns "$NS1" ping -c 3 -W 2 "$TARGET_IP" || echo "(no reply: check that the host itself has internet access and see Troubleshooting)"
  inns "$NS2" ping -c 1 -W 2 "$TARGET_IP" || true
}

# Step 9: Give the namespaces DNS.
# A namespace has no DNS configuration of its own. 'ip netns exec' bind-mounts
# /etc/netns/<name>/resolv.conf over /etc/resolv.conf for the command it runs, so
# writing that file gives each namespace a resolver. It points at a public server rather
# than the host's resolver, which often listens on 127.0.0.53 and is unreachable from
# inside a namespace. Cleanup deletes these files.
configure_dns() {
  step "Step 9: Give the namespaces DNS and resolve a name"
  local ns
  for ns in "$NS1" "$NS2"; do
    show sudo mkdir -p "/etc/netns/$ns"
    echo "+ writing /etc/netns/$ns/resolv.conf"
    echo "nameserver $DNS_SERVER" | sudo tee "/etc/netns/$ns/resolv.conf" >/dev/null
  done
  inns "$NS1" cat /etc/resolv.conf
  if have getent; then
    inns "$NS1" getent hosts "$TARGET_NAME" || echo "(name did not resolve: UDP port 53 to $DNS_SERVER may be blocked)"
  fi
  inns "$NS1" ping -c 2 -W 2 "$TARGET_NAME" || echo "(no reply: ICMP to $TARGET_NAME may be blocked, the name lookup above is the DNS test)"
}

# Step 10: Look at the translation.
# The NAT rule's packet counters show it has been hit. The connection tracking table
# (conntrack) holds the flow with both directions: the original tuple with the
# namespace's private address and the reply tuple addressed to the host's outgoing
# address. That second tuple is the translation. The step starts a ping in the
# background so the entry is still alive when the table is read.
show_translation() {
  step "Step 10: Look at the translation"
  show sudo iptables -t nat -L POSTROUTING -n -v
  if have conntrack; then
    sudo ip netns exec "$NS1" ping -c 4 -W 2 "$TARGET_IP" >/dev/null 2>&1 &
    local ping_pid=$!
    sleep 1
    show sudo conntrack -L -p icmp || echo "(no ICMP entries found)"
    wait "$ping_pid" || true
  else
    echo "conntrack not installed, skipping the connection table"
  fi
}

# Step 11: Clean up (undoes every host change).
# Deletes the NAT rule and the two FORWARD rules (only if they exist), restores
# ip_forward to the value saved in Step 2, removes the namespaces' resolv.conf files and
# their directories, then deletes the bridge-side veth ends, the bridge and both
# namespaces. Only lab-named objects are touched, and every part is skipped if it is
# already gone, so it is safe to run twice.
cleanup() {
  step "Step 11: Clean up (undoes every host change)"
  local ns veth orig
  if have iptables; then
    delete_rule nat POSTROUTING -s "$SUBNET" ! -o "$BRIDGE" -j MASQUERADE
    delete_rule filter FORWARD -o "$BRIDGE" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
    delete_rule filter FORWARD -i "$BRIDGE" -j ACCEPT
  fi
  if [[ -f "$STATE_FILE" ]]; then
    orig=$(cat "$STATE_FILE")
    show sudo sysctl -w "net.ipv4.ip_forward=$orig"
    rm -f "$STATE_FILE"
  else
    echo "No recorded ip_forward value, leaving it as it is"
  fi
  for ns in "$NS1" "$NS2"; do
    if [[ -f "/etc/netns/$ns/resolv.conf" ]]; then
      show sudo rm -f "/etc/netns/$ns/resolv.conf"
      show sudo rmdir --ignore-fail-on-non-empty "/etc/netns/$ns"
    fi
  done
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
  show sysctl net.ipv4.ip_forward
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
  record_host_state
  build_network
  configure_namespaces
  test_before_changes
  enable_forwarding
  allow_forwarding
  add_masquerade
  configure_dns
  show_translation

  echo
  echo "Done. Run './run.sh cleanup' to remove the rules, restore ip_forward and delete the namespaces."
}

main "$@"
