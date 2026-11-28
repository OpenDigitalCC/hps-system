#!/usr/bin/env bats
#
# A read-only report of a starter node's addresses, routes and resolver (docs/BUNDLE.md "Other
# NICs", "Boot notes"; docs/QUICKREF.md net-status):
#   1. the other-NICs step (the NixOS adapter's net_others_off) sends one boot note just before it
#      sets ports aside and one just after: each NIC's IPv4 addresses, the IPv4 default routes and
#      the resolver's DNS servers and search domains; a missing tool says "unknown" and never fails
#      the step;
#   2. the node script net-status prints two more sections, "routes" and "resolver", after the
#      three it had.
# `ip`, `nmcli`, `resolvectl` and resolv.conf are stubs.

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-335.XXXXXX")"
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export TEST_DIR ROOT
  export CALLS="$TEST_DIR/calls.log" NET="$TEST_DIR/net"
  : > "$CALLS"
  mkdir -p "$TEST_DIR/bin" "$NET" "$TEST_DIR/sysnet" "$TEST_DIR/root"
  export PATH="$TEST_DIR/bin:$PATH"
  export HPS_ROOT="$TEST_DIR/root" HPS_SYS_NET="$TEST_DIR/sysnet"
  export HPS_RESOLV_CONF="$TEST_DIR/resolv.conf"
  : > "$NET/links"
  dev enp1s0 aa:bb:cc:dd:ee:ff physical
  dev enp2s0 aa:bb:cc:00:00:02 physical
  dev enp3s0 aa:bb:cc:00:00:03 physical
  echo "10.100.1.10/24" > "$NET/enp1s0.addr"
  echo "192.168.1.55/24" > "$NET/enp2s0.addr"
  printf 'default via 10.100.1.1 dev enp1s0\n' > "$NET/routes4"
  printf 'default via 192.168.1.1 dev enp2s0 metric 50\n' >> "$NET/routes4"
  printf 'nameserver 10.100.1.1\nnameserver 192.168.1.1\nsearch foreign.test\n' > "$HPS_RESOLV_CONF"
  shims
  cat > "$TEST_DIR/h.sh" <<'H'
log() { echo "log: $*" >> "$CALLS"; }
run() { echo "+ $*" >> "$CALLS"; "$@"; }
prog_note() { echo "note: $1: $2" >> "$CALLS"; }
sleep() { :; }
source "$ROOT/node-manager/bundle/adapter/nixos.sh"
# the seam for a missing program: FAKE_MISSING="ip resolvectl"
_no_have() { [[ " ${FAKE_MISSING:-} " != *" $1 "* ]] && command -v "$1" > /dev/null 2>&1; }
"$@"
H
}

teardown() {
  rm -rf "$TEST_DIR"
}

dev() {
  printf '%s %s\n' "$1" "$2" >> "$NET/links"
  mkdir -p "$TEST_DIR/sysnet/$1"
  [[ "${3:-}" != physical ]] || mkdir -p "$TEST_DIR/sysnet/$1/device"
  echo 1 > "$TEST_DIR/sysnet/$1/type"
  echo "$2" > "$TEST_DIR/sysnet/$1/address"
}

shims() {
  cat > "$TEST_DIR/bin/ip" <<'EOF'
#!/bin/bash
echo "ip $*" >> "$CALLS"
i=1
case "$*" in
  "-o link show")
    while read -r n m; do
      echo "$i: $n: <BROADCAST,MULTICAST,UP> mtu 1500 qdisc fq state UP mode DEFAULT group default qlen 1000\\    link/ether $m brd ff:ff:ff:ff:ff:ff"
      i=$((i + 1))
    done < "$NET/links" ;;
  "-o link show dev "*)
    n="${*: -1}"
    echo "2: $n: <BROADCAST,MULTICAST,UP> mtu 1500 qdisc fq $( [[ -s "$NET/$n.master" ]] && echo "master $(cat "$NET/$n.master")" ) state UP" ;;
  "addr flush dev "*) : > "$NET/${*: -1}.addr" ;;
  "-4 route flush dev "*) n="${*: -1}"; grep -v " dev $n\( \|\$\)" "$NET/routes4" > "$NET/r.new" || true; mv "$NET/r.new" "$NET/routes4" ;;
  "-o addr show dev "*" scope global") n="$5"; [[ -s "$NET/$n.addr" ]] && echo "2: $n    inet $(cat "$NET/$n.addr") scope global $n" ;;
  "-o -4 addr show dev "*" scope global") n="$6"; [[ -s "$NET/$n.addr" ]] && echo "2: $n    inet $(cat "$NET/$n.addr") scope global $n" ;;
  "-o -4 route show default") cat "$NET/routes4" ;;
  "-4 route show default") cat "$NET/routes4" ;;
  "-4 route del default dev "*) n="${*: -1}"; grep -v " dev $n\( \|\$\)" "$NET/routes4" > "$NET/r.new" || true; mv "$NET/r.new" "$NET/routes4" ;;
  *) ;;
esac
exit 0
EOF
  # a disconnect of the foreign NIC takes its DNS server and domain out of resolv.conf, as NetworkManager does
  cat > "$TEST_DIR/bin/nmcli" <<'EOF'
#!/bin/bash
echo "nmcli $*" >> "$CALLS"
a="$*"; a="${a#-w * }"
case "$a" in
  "-t general status") echo "connected:full" ;;
  "device disconnect enp2s0") if [[ -s "$NET/enp2s0.addr" ]]; then sed -i '/192.168.1.1/d; /^search/d' "$HPS_RESOLV_CONF"; fi ;;
esac
exit 0
EOF
  chmod +x "$TEST_DIR/bin/ip" "$TEST_DIR/bin/nmcli"
}

others() {
  bash "$TEST_DIR/h.sh" net_others_off aa:bb:cc:dd:ee:ff "${1:-}"
}

# the nth line of CALLS that matches, as a line number
at() { grep -n "$1" "$CALLS" | head -1 | cut -d: -f1; }

# --- the notes of the other-NICs step ---------------------------------------------------------

@test "a foreign default route, DNS server and domain: the note before shows them, the note after does not" {
  run others
  [ "$status" -eq 0 ]
  grep -qF "note: other NICs: report before: nics: enp1s0=10.100.1.10/24 enp2s0=192.168.1.55/24 enp3s0=none; default: via 10.100.1.1 dev enp1s0; via 192.168.1.1 dev enp2s0 metric 50; dns: 10.100.1.1 192.168.1.1; search: foreign.test" "$CALLS"
  grep -qF "note: other NICs: report after: nics: enp1s0=10.100.1.10/24 enp2s0=none enp3s0=none; default: via 10.100.1.1 dev enp1s0; dns: 10.100.1.1; search: none" "$CALLS"
}

@test "the note before comes before the first thing set aside, the note after is the last of the step" {
  run others
  [ "$status" -eq 0 ]
  local b a d
  b="$(at 'report before:')"
  d="$(at 'device disconnect enp2s0')"
  a="$(at 'report after:')"
  [ -n "$b" ] && [ -n "$d" ] && [ -n "$a" ]
  [ "$b" -lt "$d" ]
  [ "$d" -lt "$a" ]
  [ "$(grep -c 'report before:' "$CALLS")" -eq 2 ]   # the console line (log) and the report (prog_note)
  [ "$(grep -n 'set aside: enp2s0 enp3s0; now:' "$CALLS" | tail -1 | cut -d: -f1)" -lt "$a" ]
}

@test "no foreign route, DNS server or domain: both notes say the boot NIC's only, and no default route at all says none" {
  printf 'default via 10.100.1.1 dev enp1s0\n' > "$NET/routes4"
  : > "$NET/enp2s0.addr"
  printf 'nameserver 10.100.1.1\n' > "$HPS_RESOLV_CONF"
  run others
  [ "$status" -eq 0 ]
  grep -qF "report before: nics: enp1s0=10.100.1.10/24 enp2s0=none enp3s0=none; default: via 10.100.1.1 dev enp1s0; dns: 10.100.1.1; search: none" "$CALLS"
  grep -qF "report after: nics: enp1s0=10.100.1.10/24 enp2s0=none enp3s0=none; default: via 10.100.1.1 dev enp1s0; dns: 10.100.1.1; search: none" "$CALLS"
  : > "$NET/routes4"
  : > "$CALLS"
  run others
  [ "$status" -eq 0 ]
  grep -qF "report before: nics: enp1s0=10.100.1.10/24 enp2s0=none enp3s0=none; default: none;" "$CALLS"
}

@test "the boot bridge is listed with the NICs" {
  dev br-prov aa:bb:cc:dd:ee:ff
  echo "br-prov" > "$NET/enp1s0.master"
  : > "$NET/enp1s0.addr"
  echo "10.100.1.10/24" > "$NET/br-prov.addr"
  run others br-prov
  [ "$status" -eq 0 ]
  grep -qF "report before: nics: enp1s0=none enp2s0=192.168.1.55/24 enp3s0=none br-prov=10.100.1.10/24;" "$CALLS"
}

@test "ip missing: the notes say unknown and the step still succeeds" {
  export FAKE_MISSING="ip"
  run others
  [ "$status" -eq 0 ]
  grep -qF "report before: nics: enp1s0=unknown enp2s0=unknown enp3s0=unknown; default: unknown; dns:" "$CALLS"
  grep -qF "report after: nics: enp1s0=unknown enp2s0=unknown enp3s0=unknown; default: unknown; dns:" "$CALLS"
}

@test "resolv.conf unreadable: dns and search say unknown and the step still succeeds" {
  rm -f "$HPS_RESOLV_CONF"
  run others
  [ "$status" -eq 0 ]
  grep -qF "report before: nics: enp1s0=10.100.1.10/24 enp2s0=192.168.1.55/24 enp3s0=none; default: via 10.100.1.1 dev enp1s0; via 192.168.1.1 dev enp2s0 metric 50; dns: unknown; search: unknown" "$CALLS"
  grep -qF "report after:" "$CALLS"
}

@test "the stub resolver of systemd-resolved: resolvectl's servers and domains are reported; with resolvectl missing, the stub address is" {
  printf 'nameserver 127.0.0.53\nsearch .\n' > "$HPS_RESOLV_CONF"
  cat > "$TEST_DIR/bin/resolvectl" <<'EOF'
#!/bin/bash
case "$1" in
  dns) printf 'Global:\nLink 2 (enp1s0): 10.100.1.1\nLink 4 (enp3s0): 10.140.0.53 fe80::1\n' ;;
  domain) printf 'Global:\nLink 2 (enp1s0):\nLink 4 (enp3s0): foreign.test ~.\n' ;;
esac
exit 0
EOF
  chmod +x "$TEST_DIR/bin/resolvectl"
  run others
  [ "$status" -eq 0 ]
  grep -qF "report before: nics: enp1s0=10.100.1.10/24 enp2s0=192.168.1.55/24 enp3s0=none; default: via 10.100.1.1 dev enp1s0; via 192.168.1.1 dev enp2s0 metric 50; dns: 10.100.1.1 10.140.0.53 fe80::1; search: foreign.test ~." "$CALLS"
  : > "$CALLS"
  printf 'nameserver 127.0.0.53\nsearch .\n' > "$HPS_RESOLV_CONF"
  FAKE_MISSING="resolvectl" run others
  [ "$status" -eq 0 ]
  grep -qF "dns: 127.0.0.53; search: ." "$CALLS"
}

@test "a note is cut to 900 characters" {
  local i
  { printf 'nameserver 10.100.1.1\nsearch'; for i in $(seq 1 200); do printf ' very-long-domain-name-%s.example.test' "$i"; done; printf '\n'; } > "$HPS_RESOLV_CONF"
  run others
  [ "$status" -eq 0 ]
  local n
  n="$(grep '^note: other NICs: report before:' "$CALLS" | head -1 | cut -d' ' -f4- | wc -c)"
  [ "$n" -le 910 ]
  [ "$n" -gt 800 ]
}

@test "no report when the boot NIC has no address: the port that holds an address is not set aside and the step fails as before" {
  : > "$NET/enp1s0.addr"
  HPS_BOOT_NIC_ADDR_WAIT=2 run others
  [ "$status" -eq 1 ]
  ! grep -q "report before:" "$CALLS"
  ! grep -q "device disconnect enp2s0" "$CALLS"
}

@test "a spare port with no address yet is set aside even when the wait for the boot NIC ends in failure; the port that holds a lease is not" {
  : > "$NET/enp1s0.addr"
  HPS_BOOT_NIC_ADDR_WAIT=0 run others
  [ "$status" -eq 1 ]
  [ -n "$(at 'device disconnect enp3s0')" ]
  [ -z "$(at 'device disconnect enp2s0')" ]
}

# --- net-status ----------------------------------------------------------------------------------

status_shims() {
  cat > "$TEST_DIR/bin/ip" <<'EOF'
#!/bin/bash
case "$*" in
  "-4 route show"*) [[ -z "${FAKE_ROUTE_FAIL:-}" ]] || exit 1 ;;
esac
case "$*" in
  "-j -d link show") echo '[]' ;;
  "-j -d addr show") echo '[]' ;;
  "-4 route show default") cat "$NET/routes4" ;;
  "-4 route show dev "*) n="${*: -1}"; cat "$NET/$n.routes" 2> /dev/null || true ;;
esac
exit 0
EOF
  chmod +x "$TEST_DIR/bin/ip"
}

@test "net-status keeps its three sections and prints routes and resolver after them" {
  status_shims
  printf '10.100.1.0/24 proto kernel scope link src 10.100.1.10\n' > "$NET/enp1s0.routes"
  printf '192.168.1.0/24 proto kernel scope link src 192.168.1.55\ndefault via 192.168.1.1 metric 50\n' > "$NET/enp2s0.routes"
  mkdir -p "$TEST_DIR/sysnet/enp3s0/master"
  echo "10.9.9.0/24 dev enp3s0" > "$NET/enp3s0.routes"
  run "$ROOT/node-manager/nixos-26/scripts/net-status"
  [ "$status" -eq 0 ]
  [[ "$output" == *"=== bridges ==="*"=== vlans ==="*"=== addresses on bridges and vlans ==="*"=== routes ==="*"=== resolver ==="* ]]
  [[ "$output" == *"default: via 10.100.1.1 dev enp1s0; via 192.168.1.1 dev enp2s0 metric 50"* ]]
  [[ "$output" == *"port enp1s0: 10.100.1.0/24 proto kernel scope link src 10.100.1.10"* ]]
  [[ "$output" == *"port enp2s0: 192.168.1.0/24 proto kernel scope link src 192.168.1.55; default via 192.168.1.1 metric 50"* ]]
  # a port of a bridge is not listed
  [[ "$output" != *"port enp3s0"* ]]
  [[ "$output" == *"dns: 10.100.1.1 192.168.1.1"* ]]
  [[ "$output" == *"search: foreign.test"* ]]
}

@test "net-status: a port with no routes says none; no default route says none; no DNS says none" {
  status_shims
  : > "$NET/routes4"
  printf 'search\n' > "$HPS_RESOLV_CONF"
  run "$ROOT/node-manager/nixos-26/scripts/net-status"
  [ "$status" -eq 0 ]
  [[ "$output" == *"default: none"* ]]
  [[ "$output" == *"port enp2s0: none"* ]]
  [[ "$output" == *"dns: none"* ]]
  [[ "$output" == *"search: none"* ]]
}

@test "net-status: a route query that fails or an unreadable resolv.conf says unknown and the exit is still 0" {
  status_shims
  rm -f "$HPS_RESOLV_CONF"
  FAKE_ROUTE_FAIL=1 run "$ROOT/node-manager/nixos-26/scripts/net-status"
  [ "$status" -eq 0 ]
  [[ "$output" == *"default: unknown"* ]]
  [[ "$output" == *"port enp1s0: unknown"* ]]
  [[ "$output" == *"dns: unknown"* ]]
  [[ "$output" == *"search: unknown"* ]]
}

@test "net-status: the stub resolver of systemd-resolved is read through resolvectl" {
  status_shims
  printf 'nameserver 127.0.0.53\n' > "$HPS_RESOLV_CONF"
  cat > "$TEST_DIR/bin/resolvectl" <<'EOF'
#!/bin/bash
case "$1" in
  dns) printf 'Link 2 (enp1s0): 10.100.1.1\n' ;;
  domain) printf 'Link 2 (enp1s0): lab.test\n' ;;
esac
EOF
  chmod +x "$TEST_DIR/bin/resolvectl"
  run "$ROOT/node-manager/nixos-26/scripts/net-status"
  [ "$status" -eq 0 ]
  [[ "$output" == *"dns: 10.100.1.1"* ]]
  [[ "$output" == *"search: lab.test"* ]]
}

@test "net-status still takes no arguments" {
  status_shims
  run "$ROOT/node-manager/nixos-26/scripts/net-status" x
  [ "$status" -eq 2 ]
}
