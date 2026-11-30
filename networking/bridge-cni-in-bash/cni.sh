#!/usr/bin/env bash
# cni.sh - a bridge "CNI plugin" written in shell: it does by script what the earlier labs did by hand.
#
# Usage:
#   ./cni.sh add <netns> <name>    attach a namespace to the bridge network
#   ./cni.sh del <netns> <name>    detach it again and release its IP
#   ./cni.sh list                  show the allocated IPs and the bridge ports
#   ./cni.sh reset                 detach everything and undo the shared host setup
#
# <netns> must start with 'lab-' (so this script can only ever touch lab namespaces) and
# <name> is 1-8 lowercase letters or digits (it names the host side of the veth pair).
#
# The first 'add' also does the one-time host setup: it creates the bridge with the gateway
# address, turns on ip_forward (saving the original value) and adds the NAT rules. 'reset'
# undoes exactly that. Every command is echoed to stderr with a leading '$'.
set -euo pipefail

# ---- Configuration (keep in sync with README.md) ----
BRIDGE="lab-br0"
SUBNET="10.200.0.0/24"
GW_IP="10.200.0.1"
IP_BASE="10.200.0"
PREFIX="24"
# Addresses handed out to namespaces: 10.200.0.11 to 10.200.0.254.
FIRST_HOST=11
LAST_HOST=254
# Public resolver written to each namespace (the host's own resolver is not reachable from inside).
DNS_SERVER="8.8.8.8"

# State lives next to the script: the allocation table, the saved ip_forward value and a lock.
STATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/.cni-state"
ALLOC="$STATE_DIR/allocations"
ORIG_FORWARD="$STATE_DIR/ip_forward.orig"
LOCK="$STATE_DIR/lock"

# Print an error and stop.
die() { echo "cni: $*" >&2; exit 1; }

# Print a command to stderr with a leading '$' and then run it.
run() {
  echo "\$ $*" >&2
  "$@"
}

# Return success if the given command is on PATH.
have() { command -v "$1" >/dev/null 2>&1; }

# Return success if the named namespace exists (each one is a bind-mounted file in /run/netns).
ns_exists() { [[ -e "/run/netns/$1" ]]; }

# Return success if a link exists in the host namespace: host_link_exists <link>.
host_link_exists() { ip link show "$1" >/dev/null 2>&1; }

# Return success if a link exists inside a namespace: ns_link_exists <namespace> <link>.
ns_link_exists() { sudo ip netns exec "$1" ip link show "$2" >/dev/null 2>&1; }

# Print the usage text.
usage() {
  sed -n '2,11p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

# Check the tools and the arguments, and take the lock that serialises every command.
# The lock matters because IP allocation reads and then writes the allocation table, so two
# 'add' commands running at once could be handed the same address.
prepare() {
  local tool
  for tool in ip bridge iptables sudo flock; do
    have "$tool" || die "$tool not found, please install it first"
  done
  sudo -v
  mkdir -p "$STATE_DIR"
  touch "$ALLOC"
  exec 9>"$LOCK"
  flock 9
}

# Check that the namespace and name are acceptable: validate <netns> <name>.
validate() {
  [[ "$1" =~ ^lab-[a-z0-9-]{1,20}$ ]] || die "netns must start with 'lab-' and use lowercase letters, digits or '-' (got '$1')"
  [[ "$2" =~ ^[a-z0-9]{1,8}$ ]] || die "name must be 1-8 lowercase letters or digits (got '$2')"
}

# Name of the host side of the veth pair for an attachment: host_end <name>. At most 14 characters.
host_end() { echo "lab-h-$1"; }

# Print the IP allocated to a namespace and name, or nothing: lookup_ip <netns> <name>.
lookup_ip() {
  awk -v n="$1" -v m="$2" '$1==n && $2==m {print $3; exit}' "$ALLOC"
}

# Print the lowest unused address in the range. The table is a plain file with one
# "<netns> <name> <ip> <created>" line per attachment.
allocate_ip() {
  local i ip
  for i in $(seq "$FIRST_HOST" "$LAST_HOST"); do
    ip="$IP_BASE.$i"
    if ! awk -v ip="$ip" '$3==ip {found=1} END {exit !found}' "$ALLOC"; then
      echo "$ip"
      return 0
    fi
  done
  return 1
}

# Add an iptables rule unless it already exists: ensure_rule <table> <chain> <-I|-A> <rule...>.
ensure_rule() {
  local table="$1" chain="$2" action="$3"
  shift 3
  if ! sudo iptables -t "$table" -C "$chain" "$@" 2>/dev/null; then
    run sudo iptables -t "$table" "$action" "$chain" "$@"
  fi
}

# Delete an iptables rule if it exists: delete_rule <table> <chain> <rule...>.
delete_rule() {
  local table="$1" chain="$2"
  shift 2
  if sudo iptables -t "$table" -C "$chain" "$@" 2>/dev/null; then
    run sudo iptables -t "$table" -D "$chain" "$@"
  fi
}

# One-time host setup, safe to repeat: the bridge with its gateway address, ip_forward on
# (the original value is saved the first time), and the three NAT rules. These are the
# same ones the earlier labs added by hand: accept traffic from the bridge, accept replies
# to it, and MASQUERADE traffic leaving the subnet.
ensure_host_setup() {
  if ! host_link_exists "$BRIDGE"; then
    run sudo ip link add "$BRIDGE" type bridge
  fi
  if ! ip -br addr show dev "$BRIDGE" | grep -q "$GW_IP/"; then
    run sudo ip addr add "$GW_IP/$PREFIX" dev "$BRIDGE"
  fi
  run sudo ip link set "$BRIDGE" up
  if [[ ! -f "$ORIG_FORWARD" ]]; then
    cat /proc/sys/net/ipv4/ip_forward >"$ORIG_FORWARD"
  fi
  run sudo sysctl -q -w net.ipv4.ip_forward=1
  ensure_rule filter FORWARD -I -i "$BRIDGE" -j ACCEPT
  ensure_rule filter FORWARD -I -o "$BRIDGE" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
  ensure_rule nat POSTROUTING -A -s "$SUBNET" ! -o "$BRIDGE" -j MASQUERADE
}

# ADD: give a namespace a network interface on the bridge network.
# The steps match a real CNI plugin's ADD: make sure the shared bridge exists, create the
# namespace if needed, allocate an IP, create the veth pair with its far end already
# inside the namespace and named eth0, plug the near end into the bridge, then configure
# eth0 (address, default route via the bridge, DNS). The result is printed on stdout.
do_add() {
  local netns="$1" name="$2" host ip created=0
  host=$(host_end "$name")
  ip=$(lookup_ip "$netns" "$name")
  if [[ -n "$ip" ]]; then
    echo "already attached: $netns $name ip=$ip"
    return 0
  fi
  host_link_exists "$host" && die "$host already exists but has no allocation; run './cni.sh del $netns $name' first"

  ensure_host_setup
  if ! ns_exists "$netns"; then
    run sudo ip netns add "$netns"
    created=1
  fi
  ns_link_exists "$netns" eth0 && die "$netns already has an eth0"
  ip=$(allocate_ip) || die "no free address left in $SUBNET"

  run sudo ip link add "$host" type veth peer name eth0 netns "$netns"
  run sudo ip link set "$host" master "$BRIDGE"
  run sudo ip link set "$host" up
  run sudo ip netns exec "$netns" ip addr add "$ip/$PREFIX" dev eth0
  run sudo ip netns exec "$netns" ip link set eth0 up
  run sudo ip netns exec "$netns" ip link set lo up
  run sudo ip netns exec "$netns" ip route add default via "$GW_IP"
  run sudo mkdir -p "/etc/netns/$netns"
  echo "\$ echo 'nameserver $DNS_SERVER' | sudo tee /etc/netns/$netns/resolv.conf" >&2
  echo "nameserver $DNS_SERVER" | sudo tee "/etc/netns/$netns/resolv.conf" >/dev/null

  echo "$netns $name $ip $created" >>"$ALLOC"
  echo "attached: $netns $name ip=$ip gateway=$GW_IP"
}

# DEL: undo one ADD.
# Deleting the host end of the veth pair removes the far end too. The IP goes back to the
# pool by dropping the line from the allocation table, the resolv.conf written by ADD is
# removed, and the namespace is deleted only if ADD created it (so a namespace you made
# yourself is left alone). Each part is skipped if it is already gone.
do_del() {
  local netns="$1" name="$2" host line created=0
  host=$(host_end "$name")
  line=$(awk -v n="$netns" -v m="$name" '$1==n && $2==m {print; exit}' "$ALLOC")
  if [[ -n "$line" ]]; then
    created=$(awk '{print $4}' <<<"$line")
  fi
  if host_link_exists "$host"; then
    run sudo ip link delete "$host"
  fi
  if [[ -n "$line" ]]; then
    awk -v n="$netns" -v m="$name" '!($1==n && $2==m)' "$ALLOC" >"$ALLOC.tmp"
    mv "$ALLOC.tmp" "$ALLOC"
    if [[ -f "/etc/netns/$netns/resolv.conf" ]]; then
      run sudo rm -f "/etc/netns/$netns/resolv.conf"
      run sudo rmdir --ignore-fail-on-non-empty "/etc/netns/$netns"
    fi
    if [[ "$created" == 1 ]] && ns_exists "$netns"; then
      run sudo ip netns delete "$netns"
    fi
    echo "detached: $netns $name (released $(awk '{print $3}' <<<"$line"))"
  else
    echo "nothing recorded for $netns $name"
  fi
}

# LIST: show the allocations and the ports on the bridge.
do_list() {
  echo "Allocations (netns name ip created-by-cni):"
  if [[ -s "$ALLOC" ]]; then
    cat "$ALLOC"
  else
    echo "(none)"
  fi
  if host_link_exists "$BRIDGE"; then
    echo "Ports on $BRIDGE:"
    ip -br link show master "$BRIDGE" || true
  else
    echo "Bridge $BRIDGE does not exist"
  fi
}

# RESET: undo everything, including the shared host setup.
# Detaches every recorded attachment, deletes exactly the three iptables rules that the
# first ADD inserted, restores the saved ip_forward value, deletes the bridge and removes
# the state directory. Safe to run when nothing exists.
do_reset() {
  local netns name rest orig
  while read -r netns name rest; do
    if [[ -n "$netns" ]]; then
      do_del "$netns" "$name"
    fi
  done < <(cat "$ALLOC")
  delete_rule nat POSTROUTING -s "$SUBNET" ! -o "$BRIDGE" -j MASQUERADE
  delete_rule filter FORWARD -o "$BRIDGE" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
  delete_rule filter FORWARD -i "$BRIDGE" -j ACCEPT
  if [[ -f "$ORIG_FORWARD" ]]; then
    orig=$(cat "$ORIG_FORWARD")
    run sudo sysctl -q -w "net.ipv4.ip_forward=$orig"
  fi
  if host_link_exists "$BRIDGE"; then
    run sudo ip link delete "$BRIDGE" type bridge
  fi
  rm -rf "$STATE_DIR"
  echo "reset: bridge, NAT rules and state removed, ip_forward restored"
}

# Dispatch the command.
main() {
  local cmd="${1:-}"
  case "$cmd" in
    add|del)
      [[ $# -eq 3 ]] || { usage >&2; exit 1; }
      validate "$2" "$3"
      prepare
      if [[ "$cmd" == add ]]; then do_add "$2" "$3"; else do_del "$2" "$3"; fi
      ;;
    list)
      prepare
      do_list
      ;;
    reset)
      prepare
      do_reset
      ;;
    -h|--help|help)
      usage
      ;;
    *)
      usage >&2
      exit 1
      ;;
  esac
}

main "$@"
