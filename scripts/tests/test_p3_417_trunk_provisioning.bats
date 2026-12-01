#!/usr/bin/env bats
#
# net-bridge-ensure and net-status for a running host whose switch port is a trunk: the layout network
# with uplink=boot may carry "vlan" (and "untagged": keep|drop). The boot bridge gets <bootnic>.<vlan> as a
# second port; the boot NIC leaves the bridge only when the boot server's MAC is learnt on the tagged
# port (bridge fdb after one probe). Run against stateful ip, bridge, arping, curl, systemctl and nmcli
# shims; the forwarding table is a file the test writes (it needs a real node to be real).
#
# The safety property under test, in every case: the bridge keeps its address and is never restarted,
# flushed or deleted, and a refusal or failure leaves the host reachable the way it was.

bats_require_minimum_version 1.5.0

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$ROOT/node-manager/nixos-26/scripts/net-bridge-ensure"
  STATUS="$ROOT/node-manager/nixos-26/scripts/net-status"
  T="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-417.XXXXXX")"
  mkdir -p "$T/bin" "$T/links" "$T/net"
  export T
  export SHIM_LOG="$T/shim.log"
  : > "$SHIM_LOG"
  export HPS_NETWORK_DIR="$T/net"
  export HPS_NM_CONF_DIR="$T/nmconf"
  export HPS_ARPING=arping
  export FAKE_ACTIVE="systemd-networkd.service"
  printf 'console=ttyS1 hps.ips=192.0.2.1 hps.mac=aa:bb:cc:00:00:01 hps.profile=CONVERGED hps.bridge=br-prov\n' > "$T/cmdline"
  export HPS_CMDLINE="$T/cmdline"
  cat > "$T/layout" <<'JSON'
{
  "prov":  {"cidr": "10.100.1.0/24", "vlan": 110, "bridge": "br-prov", "purpose": "provisioning", "uplink": "boot"},
  "odoo":  {"cidr": "10.40.0.0/24", "vlan": 40, "bridge": "br-odoo", "purpose": "workload"},
  "flat":  {"cidr": "10.42.0.0/24", "vlan": null, "bridge": "br-flat", "purpose": "workload"}
}
JSON
  # what hps-net built: the boot NIC a port of br-prov, which holds the address
  new_link eth0 aa:bb:cc:00:00:01 "" up
  new_link br-prov aa:bb:cc:00:00:01 bridge up
  echo br-prov > "$T/links/eth0/master"
  echo 10.100.1.55/24 > "$T/links/br-prov/addr"
  echo 192.0.2.1 > "$T/route_target"
  echo br-prov > "$T/route_dev"
  # the boot server, as the neighbour table has it
  echo aa:bb:cc:00:00:99 > "$T/server_mac"
  write_shims
  export PATH="$T/bin:$PATH"
  attach '["prov"]'
}

teardown() {
  rm -rf "$T"
}

# new_link <name> <mac> <kind> <up|down>
new_link() {
  mkdir -p "$T/links/$1"
  echo "$1" >> "$T/order"
  printf '%s' "$2" > "$T/links/$1/mac"
  [[ -z "$3" ]] || printf '%s' "$3" > "$T/links/$1/kind"
  printf '%s' "$4" > "$T/links/$1/state"
}

attach() {
  printf '%s' "$1" > "$T/nets"
}

# set_layout_vlan <network> <json value>: change a field of the layout
layout_set() {
  jq "$1" "$T/layout" > "$T/layout.new"
  mv "$T/layout.new" "$T/layout"
}

# fdb_on <port>: the boot server's MAC is learnt on <port>; the host's own MAC is a permanent entry
fdb_on() {
  jq -n --arg p "$1" --arg m "$(cat "$T/server_mac")" '[
    {mac: "aa:bb:cc:00:00:01", ifname: "br-prov", master: "br-prov", flags: ["permanent"], state: "permanent"},
    {mac: $m, ifname: $p, master: "br-prov", flags: [], state: ""}]' > "$T/fdb"
}

fdb_empty() {
  echo '[]' > "$T/fdb"
}

write_shims() {
  cat > "$T/bin/ip" <<'SHIM'
#!/usr/bin/env bash
L="$T/links"
echo "ip $*" >> "$SHIM_LOG"
emit() {
  local n="$1" d="$T/links/$1"
  jq -n --arg n "$n" --arg mac "$(cat "$d/mac" 2>/dev/null || true)" \
    --arg st "$(cat "$d/state" 2>/dev/null || echo down)" \
    --arg master "$(cat "$d/master" 2>/dev/null || true)" \
    --arg kind "$(cat "$d/kind" 2>/dev/null || true)" \
    --arg id "$(cat "$d/id" 2>/dev/null || true)" \
    --arg parent "$(cat "$d/parent" 2>/dev/null || true)" \
    --arg mtu "$(cat "$d/mtu" 2>/dev/null || echo 1500)" \
    --arg addr6 "$(cat "$d/addr6" 2>/dev/null || true)" \
    --arg addr "$(cat "$d/addr" 2>/dev/null || true)" '
    {ifname: $n, flags: (["BROADCAST"] + (if $st == "up" then ["UP"] else [] end)),
     operstate: (if $st == "up" then "UP" else "DOWN" end), mtu: ($mtu|tonumber)}
    + (if $mac != "" then {address: $mac} else {} end)
    + (if $master != "" then {master: $master} else {} end)
    + (if $parent != "" then {link: $parent} else {} end)
    + (if $kind != "" then {linkinfo: ({info_kind: $kind} + (if $id != "" then {info_data: {id: ($id|tonumber)}} else {} end))} else {} end)
    + {addr_info: ((if $addr != "" then [{local: ($addr|split("/")[0]), prefixlen: 24}] else [] end) + (if $addr6 != "" then [{local: $addr6, prefixlen: 64, scope: "link"}] else [] end))}'
}
if [[ "$1" == "-j" ]]; then
  shift
  [[ "$1" == "-d" ]] && shift
  what="$1"
  if [[ "$what" == "route" && "$2" == "get" ]]; then
    jq -n --arg d "$(cat "$T/route_dev")" --arg t "$3" '[{dst: $t, dev: $d}] + []'
    exit 0
  fi
  if [[ "$what" == "route" ]]; then
    echo '[{"dst":"default","gateway":"192.0.2.1","dev":"br-prov"}]'
    exit 0
  fi
  if [[ "$what" == "neigh" ]]; then
    [[ -f "$T/server_mac" && ! -f "$T/neigh_none" ]] || { echo '[]'; exit 0; }
    jq -n --arg m "$(cat "$T/server_mac")" '[{dst: "192.0.2.1", dev: "br-prov", lladdr: $m, state: ["REACHABLE"]}]'
    exit 0
  fi
  [[ "$2" == "show" ]] || exit 1
  shift 2
  if [[ "$1" == "dev" ]]; then
    [[ -d "$L/$2" ]] || { echo "Device \"$2\" does not exist." >&2; exit 1; }
    emit "$2" | jq -s .
    exit 0
  fi
  # in the order the links were made, as the kernel lists them by index
  while IFS= read -r n; do [[ -d "$L/$n" ]] && emit "$n"; done < "$T/order" | jq -s .
  exit 0
fi
[[ -z "${FAKE_IP_FAIL:-}" ]] || { echo "ip: fake failure" >&2; exit 1; }
if [[ "$1" == "link" && "$2" == "add" ]]; then
  shift 2
  parent=""
  if [[ "$1" == "link" ]]; then parent="$2"; shift 2; fi
  [[ "$1" == "name" ]] && shift
  name="$1"; shift
  mkdir -p "$L/$name"
  echo "$name" >> "$T/order"
  echo down > "$L/$name/state"
  if [[ -n "$parent" ]]; then
    echo "$parent" > "$L/$name/parent"
    cat "$L/$parent/mtu" 2>/dev/null > "$L/$name/mtu" || echo 1500 > "$L/$name/mtu"
    cat "$L/$parent/mac" > "$L/$name/mac"
  fi
  while [[ $# -gt 0 ]]; do
    case "$1" in
      type) echo "$2" > "$L/$name/kind"; shift 2 ;;
      id) echo "$2" > "$L/$name/id"; shift 2 ;;
      *) shift ;;
    esac
  done
  exit 0
fi
if [[ "$1" == "link" && "$2" == "del" && "$3" == "dev" ]]; then
  rm -rf "$L/$4"
  exit 0
fi
if [[ "$1" == "link" && "$2" == "set" && "$3" == "dev" ]]; then
  dev="$4"; shift 4
  [[ -d "$L/$dev" ]] || exit 1
  case "$1" in
    master) [[ -z "${FAKE_ENSLAVE_FAIL:-}" || "$dev" != "$FAKE_ENSLAVE_FAIL" ]] || exit 1; echo "$2" > "$L/$dev/master" ;;
    nomaster) rm -f "$L/$dev/master" ;;
    addrgenmode) echo "$2" > "$L/$dev/addrgenmode" ;;
    mtu) echo "$2" > "$L/$dev/mtu" ;;
    up) echo up > "$L/$dev/state" ;;
    *) exit 1 ;;
  esac
  exit 0
fi
echo "ip shim: unhandled: $*" >&2
exit 99
SHIM
  cat > "$T/bin/bridge" <<'SHIM'
#!/usr/bin/env bash
echo "bridge $*" >> "$SHIM_LOG"
if [[ "$1" == "-j" && "$2" == "fdb" && "$3" == "show" ]]; then
  cat "$T/fdb" 2>/dev/null || echo '[]'
  exit 0
fi
echo "bridge shim: unhandled (a change?): $*" >&2
exit 99
SHIM
  # one ARP probe: answers unless the test says not; FAKE_ARPING_FAIL_DROPPED fails it once the boot NIC is out of the bridge
  cat > "$T/bin/arping" <<'SHIM'
#!/usr/bin/env bash
echo "arping $*" >> "$SHIM_LOG"
[[ ! -f "$T/arping_fail" ]] || exit 1
if [[ -n "${FAKE_ARPING_FAIL_DROPPED:-}" && ! -e "$T/links/eth0/master" ]]; then exit 1; fi
exit 0
SHIM
  cat > "$T/bin/curl" <<'SHIM'
#!/usr/bin/env bash
echo "curl $*" >> "$SHIM_LOG"
url="${*: -1}"
case "$url" in
  *cmd=host_variable\&name=nets) [[ -f "$T/nets" ]] || exit 22; cat "$T/nets" ;;
  *cmd=cluster_variable\&name=network_layout) [[ -f "$T/layout" ]] || exit 22; cat "$T/layout" ;;
  http://192.0.2.1/) [[ ! -f "$T/arping_fail" ]] || exit 28; exit 0 ;;
  *) exit 22 ;;
esac
SHIM
  cat > "$T/bin/systemctl" <<'SHIM'
#!/usr/bin/env bash
echo "systemctl $*" >> "$SHIM_LOG"
[[ "$1" == is-active ]] || exit 1
u="${*: -1}"
[[ " $FAKE_ACTIVE " == *" $u "* ]]
SHIM
  cat > "$T/bin/nmcli" <<'SHIM'
#!/usr/bin/env bash
echo "nmcli $*" >> "$SHIM_LOG"
SHIM
  chmod +x "$T/bin/ip" "$T/bin/bridge" "$T/bin/arping" "$T/bin/curl" "$T/bin/systemctl" "$T/bin/nmcli"
}

# every ip command that changes anything
ip_changes() {
  grep -E '^ip link (add|set|del)' "$SHIM_LOG" || true
}

# the bridge is never touched: not restarted, flushed, deleted or given another address; no address anywhere
bridge_untouched() {
  ! grep -qE '^ip link (set dev|del dev|del) br-prov' "$SHIM_LOG"
  ! grep -qE '^ip (-[a-z] )*(addr|route|neigh) (add|del|flush|replace|change)' "$SHIM_LOG"
  ! grep -qE 'flush' "$SHIM_LOG"
  [ "$(cat "$T/links/br-prov/addr")" = "10.100.1.55/24" ]
  [ "$(cat "$T/links/br-prov/state")" = "up" ]
}

# --- keep ----------------------------------------------------------------------------------------

@test "keep (the default): <bootnic>.<vlan> is made, up, with the bridge's MTU, and joins the bridge; the boot NIC stays in it" {
  echo 9000 > "$T/links/br-prov/mtu"
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(cat "$T/links/eth0.110/kind")" = "vlan" ]
  [ "$(cat "$T/links/eth0.110/id")" = "110" ]
  [ "$(cat "$T/links/eth0.110/parent")" = "eth0" ]
  [ "$(cat "$T/links/eth0.110/master")" = "br-prov" ]
  [ "$(cat "$T/links/eth0.110/state")" = "up" ]
  [ "$(cat "$T/links/eth0.110/mtu")" = "9000" ]
  [ "$(cat "$T/links/eth0.110/addrgenmode")" = "none" ]
  [ "$(cat "$T/links/eth0/master")" = "br-prov" ]
  [[ "$output" == *"network prov: bridge br-prov ready (boot NIC bridge, made by hps-net; tagged vlan 110 on eth0)"* ]]
  bridge_untouched
  ! grep -q 'nomaster' "$SHIM_LOG"
}

@test "keep: the VLAN device is complete (MTU, up) before it joins the bridge: the bridge only ever gains a finished port" {
  echo 9000 > "$T/links/br-prov/mtu"
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  add=$(grep -n '^ip link add link eth0 name eth0.110 type vlan id 110$' "$SHIM_LOG" | head -1 | cut -d: -f1)
  mtu=$(grep -n '^ip link set dev eth0.110 mtu 9000$' "$SHIM_LOG" | head -1 | cut -d: -f1)
  up=$(grep -n '^ip link set dev eth0.110 up$' "$SHIM_LOG" | head -1 | cut -d: -f1)
  master=$(grep -n '^ip link set dev eth0.110 master br-prov$' "$SHIM_LOG" | head -1 | cut -d: -f1)
  [ "$add" -lt "$mtu" ]
  [ "$mtu" -lt "$up" ]
  [ "$up" -lt "$master" ]
}

@test "keep given explicitly is the same as the default" {
  layout_set '.prov.untagged = "keep"'
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(cat "$T/links/eth0.110/master")" = "br-prov" ]
  [ "$(cat "$T/links/eth0/master")" = "br-prov" ]
}

@test "keep: no probe, no forwarding-table read (the boot NIC is not being touched)" {
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  ! grep -q '^arping' "$SHIM_LOG"
  ! grep -q '^bridge ' "$SHIM_LOG"
}

@test "keep, repeated: nothing changes" {
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  : > "$SHIM_LOG"
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ -z "$(ip_changes)" ]
}

@test "the bridge missing is refused as before (3), nothing is made" {
  rm -r "$T/links/br-prov"
  run "$SCRIPT"
  [ "$status" -eq 3 ]
  [[ "$output" == *"boot bridge br-prov does not exist"* ]]
  [ ! -e "$T/links/eth0.110" ]
}

@test "the VLAN device name taken by something else is refused (3) and the host is untouched" {
  mkdir -p "$T/links/eth0.110"
  echo dummy > "$T/links/eth0.110/kind"
  run "$SCRIPT"
  [ "$status" -eq 3 ]
  [[ "$output" == *"exists but is not vlan 110 on eth0"* ]]
  [ -z "$(ip_changes)" ]
}

@test "a VLAN device name longer than 15 characters is refused (3)" {
  mv "$T/links/eth0" "$T/links/enp130s0f0np0"
  sed -i "s/^eth0\$/enp130s0f0np0/" "$T/order"
  echo br-prov > "$T/links/enp130s0f0np0/master"
  printf 'hps.ips=192.0.2.1 hps.mac=aa:bb:cc:00:00:01 hps.bridge=br-prov\n' > "$T/cmdline"
  run "$SCRIPT"
  [ "$status" -eq 3 ]
  [[ "$output" == *"longer than the 15 characters"* ]]
  [ -z "$(ip_changes)" ]
}

@test "a failing step leaves the host as it was: no ip failing after the device exists takes anything out of the bridge" {
  FAKE_ENSLAVE_FAIL=eth0.110 run "$SCRIPT"
  [ "$status" -eq 1 ]
  [ "$(cat "$T/links/eth0/master")" = "br-prov" ]
  [ ! -e "$T/links/eth0.110/master" ]
  ! grep -q 'nomaster' "$SHIM_LOG"
  bridge_untouched
}

# --- drop ----------------------------------------------------------------------------------------

@test "drop allowed: the boot server's MAC is learnt on the tagged port (not on the untagged), so the boot NIC leaves the bridge" {
  layout_set '.prov.untagged = "drop"'
  fdb_on eth0.110
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -e "$T/links/eth0/master" ]
  [ "$(cat "$T/links/eth0/state")" = "up" ]
  [ "$(cat "$T/links/eth0.110/master")" = "br-prov" ]
  [[ "$output" == *"network prov: untagged dropped: eth0 is out of br-prov; the boot server aa:bb:cc:00:00:99 is reached over eth0.110"* ]]
  grep -q '^ip link set dev eth0 nomaster$' "$SHIM_LOG"
  grep -q '^arping -c 1 -w 3 -I br-prov 192.0.2.1$' "$SHIM_LOG"
  grep -q '^bridge -j fdb show br br-prov$' "$SHIM_LOG"
  bridge_untouched
}

@test "drop: the tagged port is in the bridge BEFORE the boot NIC leaves it, and the boot server is probed again after" {
  layout_set '.prov.untagged = "drop"'
  fdb_on eth0.110
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  master=$(grep -n '^ip link set dev eth0.110 master br-prov$' "$SHIM_LOG" | head -1 | cut -d: -f1)
  nomaster=$(grep -n '^ip link set dev eth0 nomaster$' "$SHIM_LOG" | head -1 | cut -d: -f1)
  [ "$master" -lt "$nomaster" ]
  [ "$(grep -c '^arping' "$SHIM_LOG")" -eq 2 ]
  last=$(grep -n '^arping' "$SHIM_LOG" | tail -1 | cut -d: -f1)
  [ "$last" -gt "$nomaster" ]
}

@test "drop refused (5): the boot server's MAC is learnt on the untagged port; provisioning still arrives untagged, nothing is taken out" {
  layout_set '.prov.untagged = "drop"'
  fdb_on eth0
  run "$SCRIPT"
  [ "$status" -eq 5 ]
  [[ "$output" == *"network prov: untagged DROP REFUSED: provisioning still arrives untagged"* ]]
  [[ "$output" == *"aa:bb:cc:00:00:99 is learnt on eth0, not on eth0.110"* ]]
  [[ "$output" == *"eth0 stays in br-prov, nothing changed"* ]]
  [[ "$output" == *"HELD:"* ]]
  [ "$(cat "$T/links/eth0/master")" = "br-prov" ]
  ! grep -q 'nomaster' "$SHIM_LOG"
  bridge_untouched
}

@test "drop refused (5): the boot server's MAC is not in the forwarding table at all (not seen)" {
  layout_set '.prov.untagged = "drop"'
  fdb_empty
  run "$SCRIPT"
  [ "$status" -eq 5 ]
  [[ "$output" == *"untagged DROP REFUSED: the boot server was not seen"* ]]
  [ "$(cat "$T/links/eth0/master")" = "br-prov" ]
  ! grep -q 'nomaster' "$SHIM_LOG"
}

@test "drop refused (5): the boot server does not answer the probe (not seen), even when a stale entry names the tagged port" {
  layout_set '.prov.untagged = "drop"'
  fdb_on eth0.110
  : > "$T/arping_fail"
  run "$SCRIPT"
  [ "$status" -eq 5 ]
  [[ "$output" == *"the boot server was not seen: 192.0.2.1 did not answer a probe on br-prov"* ]]
  [ "$(cat "$T/links/eth0/master")" = "br-prov" ]
}

@test "drop refused (5): no neighbour entry for the boot server" {
  layout_set '.prov.untagged = "drop"'
  fdb_on eth0.110
  : > "$T/neigh_none"
  run "$SCRIPT"
  [ "$status" -eq 5 ]
  [[ "$output" == *"no MAC for 192.0.2.1 in the neighbour table"* ]]
  [ "$(cat "$T/links/eth0/master")" = "br-prov" ]
}

@test "drop refused (5): the boot server is not reached through the bridge" {
  layout_set '.prov.untagged = "drop"'
  fdb_on eth0.110
  echo eth9 > "$T/route_dev"
  run "$SCRIPT"
  [ "$status" -eq 5 ]
  [[ "$output" == *"is not reached through br-prov"* ]]
  [ "$(cat "$T/links/eth0/master")" = "br-prov" ]
}

@test "drop refused (5): a forwarding-table entry for that MAC that is only the permanent one does not count" {
  layout_set '.prov.untagged = "drop"'
  jq -n --arg m "$(cat "$T/server_mac")" '[{mac: $m, ifname: "eth0.110", flags: ["permanent"], state: "permanent"}]' > "$T/fdb"
  run "$SCRIPT"
  [ "$status" -eq 5 ]
  [ "$(cat "$T/links/eth0/master")" = "br-prov" ]
}

@test "a drop refused still applies the other networks of the layout, and the tagged port is made; the exit tells it from success and from failure" {
  layout_set '.prov.untagged = "drop"'
  fdb_on eth0
  attach '["prov","flat","odoo"]'
  run "$SCRIPT"
  [ "$status" -eq 5 ]
  [ "$(cat "$T/links/br-flat/state")" = "up" ]
  [ "$(cat "$T/links/eth0.40/master")" = "br-odoo" ]
  [ "$(cat "$T/links/eth0.110/master")" = "br-prov" ]
  [[ "$output" != *"FAILED:"* ]]
}

@test "a refused network wins over a held drop: the exit is 3, the drop is still named" {
  layout_set '.prov.untagged = "drop"'
  fdb_on eth0
  attach '["prov","nosuch","flat"]'
  run "$SCRIPT"
  [ "$status" -eq 3 ]
  [[ "$output" == *"untagged DROP REFUSED"* ]]
  [[ "$output" == *"FAILED: 1 of 3 network(s) not built: nosuch; built: prov flat"* ]]
}

@test "drop, repeated: already dropped, nothing changes, exit 0" {
  layout_set '.prov.untagged = "drop"'
  fdb_on eth0.110
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  : > "$SHIM_LOG"
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ -z "$(ip_changes)" ]
  [[ "$output" == *"untagged already dropped: eth0 is not a port of br-prov"* ]]
}

@test "drop, refused then repeated after the switch change: the second run drops" {
  layout_set '.prov.untagged = "drop"'
  fdb_on eth0
  run "$SCRIPT"
  [ "$status" -eq 5 ]
  fdb_on eth0.110
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -e "$T/links/eth0/master" ]
}

@test "a drop that cuts the boot server off is undone at once: the probe after it fails, the boot NIC goes back into the bridge, exit 5" {
  layout_set '.prov.untagged = "drop"'
  fdb_on eth0.110
  FAKE_ARPING_FAIL_DROPPED=1 run "$SCRIPT"
  [ "$status" -eq 5 ]
  [ "$(cat "$T/links/eth0/master")" = "br-prov" ]
  [[ "$output" == *"putting eth0 back into br-prov"* ]]
  [[ "$output" == *"untagged DROP REFUSED: the boot server did not answer over eth0.110 after the drop (eth0 was put back)"* ]]
  grep -q '^ip link set dev eth0 nomaster$' "$SHIM_LOG"
  grep -q '^ip link set dev eth0 master br-prov$' "$SHIM_LOG"
}

@test "without arping the probe is one HTTP request to the boot server" {
  layout_set '.prov.untagged = "drop"'
  fdb_on eth0.110
  HPS_ARPING=no-such-arping run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -e "$T/links/eth0/master" ]
  grep -q '^curl -s -m 3 -o /dev/null http://192.0.2.1/$' "$SHIM_LOG"
  ! grep -q '^arping' "$SHIM_LOG"
}

@test "without arping and no answer from the boot server the drop is refused (5)" {
  layout_set '.prov.untagged = "drop"'
  fdb_on eth0.110
  : > "$T/arping_fail"
  HPS_ARPING=no-such-arping run "$SCRIPT"
  [ "$status" -eq 5 ]
  [ "$(cat "$T/links/eth0/master")" = "br-prov" ]
}

# --- keep after drop -----------------------------------------------------------------------------

@test "keep after drop: the boot NIC is put back into the bridge; the tagged port stays" {
  layout_set '.prov.untagged = "drop"'
  fdb_on eth0.110
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  layout_set '.prov.untagged = "keep"'
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(cat "$T/links/eth0/master")" = "br-prov" ]
  [ "$(cat "$T/links/eth0.110/master")" = "br-prov" ]
  [[ "$output" == *"untagged kept: eth0 is a port of br-prov again"* ]]
  bridge_untouched
}

@test "keep after drop, repeated: nothing changes" {
  layout_set '.prov.untagged = "drop"'
  fdb_on eth0.110
  run "$SCRIPT"
  layout_set '.prov.untagged = "keep"'
  run "$SCRIPT"
  : > "$SHIM_LOG"
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ -z "$(ip_changes)" ]
}

@test "keep with the boot NIC out of the bridge and carrying an address itself is refused (3): it is not put into the bridge" {
  rm "$T/links/eth0/master"
  echo 10.100.1.60/24 > "$T/links/eth0/addr"
  run "$SCRIPT"
  [ "$status" -eq 3 ]
  [[ "$output" == *"boot NIC eth0 carries an address itself"* ]]
  [ ! -e "$T/links/eth0/master" ]
}

@test "keep after drop: an IPv6 link-local address on the boot NIC is not an address of its own; the NIC is put back" {
  rm "$T/links/eth0/master"
  echo fe80::a8bb:ccff:fe00:1 > "$T/links/eth0/addr6"
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(cat "$T/links/eth0/master")" = "br-prov" ]
}

@test "the boot NIC a port of some other bridge is refused (3), and nothing is made" {
  echo br-other > "$T/links/eth0/master"
  run "$SCRIPT"
  [ "$status" -eq 3 ]
  [[ "$output" == *"boot NIC eth0 is a port of br-other, not of the boot bridge br-prov"* ]]
  [ -z "$(ip_changes)" ]
}

# --- the layout ----------------------------------------------------------------------------------

@test "untagged without a vlan is refused (3)" {
  layout_set '.prov.vlan = null | .prov.untagged = "keep"'
  run "$SCRIPT"
  [ "$status" -eq 3 ]
  [[ "$output" == *"untagged is only for an uplink boot network that has a vlan"* ]]
  [ -z "$(ip_changes)" ]
}

@test "untagged that is not keep or drop is refused (3)" {
  layout_set '.prov.untagged = "maybe"'
  run "$SCRIPT"
  [ "$status" -eq 3 ]
  [[ "$output" == *"untagged 'maybe' is not keep or drop"* ]]
  [ -z "$(ip_changes)" ]
}

@test "untagged on a network that is not the provisioning uplink is refused (3)" {
  layout_set '.flat.untagged = "keep"'
  attach '["flat"]'
  run "$SCRIPT"
  [ "$status" -eq 3 ]
  [[ "$output" == *"untagged is only for a provisioning network with uplink boot and a vlan"* ]]
  [ ! -e "$T/links/br-flat" ]
}

@test "uplink boot with a nic is still refused (3)" {
  layout_set '.prov.vlan = null | .prov.nic = "aa:bb:cc:00:00:02"'
  run "$SCRIPT"
  [ "$status" -eq 3 ]
  [[ "$output" == *"uplink boot takes no nic"* ]]
}

@test "the same VLAN number on the provisioning network and on another network is refused (3) for both, and nothing is built for them" {
  layout_set '.clash = {"cidr": "10.43.0.0/24", "vlan": 110, "bridge": "br-clash", "purpose": "workload"}'
  attach '["prov","clash"]'
  run "$SCRIPT"
  [ "$status" -eq 3 ]
  [[ "$output" == *"network 'prov': vlan 110 is also used by network 'clash'"* ]]
  [[ "$output" == *"network 'clash': vlan 110 is also used by network 'prov'"* ]]
  [ -z "$(ip_changes)" ]
}

@test "an ordinary VLAN network and the provisioning VLAN coexist on the boot NIC: two devices, two bridges" {
  attach '["prov","odoo"]'
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(cat "$T/links/eth0.110/master")" = "br-prov" ]
  [ "$(cat "$T/links/eth0.40/master")" = "br-odoo" ]
  [ "$(cat "$T/links/eth0.110/parent")" = "eth0" ]
  [ "$(cat "$T/links/eth0.40/parent")" = "eth0" ]
  [ "$(cat "$T/links/eth0/master")" = "br-prov" ]
  : > "$SHIM_LOG"
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ -z "$(ip_changes)" ]
}

@test "another network can never take the tagged port of the boot bridge: its device is not moved" {
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  layout_set '.clash = {"cidr": "10.43.0.0/24", "vlan": 110, "bridge": "br-clash", "purpose": "workload"} | .prov.vlan = null'
  attach '["clash"]'
  run "$SCRIPT"
  [ "$status" -eq 3 ]
  [[ "$output" == *"eth0.110 is a port of the boot bridge br-prov"* ]]
  [ "$(cat "$T/links/eth0.110/master")" = "br-prov" ]
}

# --- taking the vlan out of the layout -----------------------------------------------------------

@test "removing vlan, boot NIC in the bridge: the tagged port leaves the bridge and the device is removed; the NIC and the bridge are untouched" {
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  layout_set '.prov.vlan = null'
  : > "$SHIM_LOG"
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -e "$T/links/eth0.110" ]
  [ "$(cat "$T/links/eth0/master")" = "br-prov" ]
  grep -q '^ip link set dev eth0.110 nomaster$' "$SHIM_LOG"
  grep -q '^ip link del dev eth0.110$' "$SHIM_LOG"
  ! grep -q 'dev eth0 ' "$SHIM_LOG"
  [[ "$output" == *"tagged port removed: eth0.110 is out of br-prov and deleted"* ]]
  bridge_untouched
}

@test "removing vlan, repeated: nothing to remove, nothing changes" {
  run "$SCRIPT"
  layout_set '.prov.vlan = null'
  run "$SCRIPT"
  : > "$SHIM_LOG"
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ -z "$(ip_changes)" ]
}

@test "removing vlan while the boot NIC is out of the bridge is refused (3): it would cut the host off, nothing is changed" {
  layout_set '.prov.untagged = "drop"'
  fdb_on eth0.110
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  layout_set '.prov.vlan = null | del(.prov.untagged)'
  : > "$SHIM_LOG"
  run "$SCRIPT"
  [ "$status" -eq 3 ]
  [[ "$output" == *"taking it out would cut the host off"* ]]
  [[ "$output" == *"set untagged keep and apply first"* ]]
  [ "$(cat "$T/links/eth0.110/master")" = "br-prov" ]
  [ ! -e "$T/links/eth0/master" ]
  [ -z "$(ip_changes)" ]
}

@test "removing vlan leaves another VLAN's device on the boot NIC alone" {
  attach '["prov","odoo"]'
  run "$SCRIPT"
  layout_set '.prov.vlan = null'
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -e "$T/links/eth0.110" ]
  [ "$(cat "$T/links/eth0.40/master")" = "br-odoo" ]
}

# --- the network managers ------------------------------------------------------------------------

@test "networkd: the tagged port is listed Unmanaged in a file of its own, before hps-net's files; the boot bridge's units are not written" {
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qx 'Name=eth0.110' "$T/net/05-hps-br-prov-vlan.network"
  grep -qx 'Unmanaged=yes' "$T/net/05-hps-br-prov-vlan.network"
  [ ! -e "$T/net/05-hps-br-prov.network" ]
}

@test "networkd: removing vlan removes the file" {
  run "$SCRIPT"
  [ -f "$T/net/05-hps-br-prov-vlan.network" ]
  layout_set '.prov.vlan = null'
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -e "$T/net/05-hps-br-prov-vlan.network" ]
}

@test "NetworkManager: the VLAN device is in the unmanaged list and set unmanaged; the boot bridge is not" {
  export FAKE_ACTIVE="NetworkManager.service"
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -q 'interface-name:eth0.110' "$T/nmconf/91-hps-bridges.conf"
  ! grep -q 'interface-name:br-prov' "$T/nmconf/91-hps-bridges.conf"
  grep -q '^nmcli device set eth0.110 managed no$' "$SHIM_LOG"
}

@test "NetworkManager and an ordinary VLAN network: both devices are in the list" {
  export FAKE_ACTIVE="NetworkManager.service"
  attach '["prov","odoo"]'
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -q 'interface-name:eth0.110' "$T/nmconf/91-hps-bridges.conf"
  grep -q 'interface-name:eth0.40' "$T/nmconf/91-hps-bridges.conf"
  grep -q 'interface-name:br-odoo' "$T/nmconf/91-hps-bridges.conf"
}

# --- net-status ----------------------------------------------------------------------------------

@test "net-status: the boot bridge's ports, which is tagged with which VLAN, and where the boot server's MAC is learnt (untagged before the switch change)" {
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  fdb_on eth0
  run "$STATUS"
  [ "$status" -eq 0 ]
  [[ "$output" == *"=== boot bridge ==="* ]]
  [[ "$output" == *"bridge br-prov ports: eth0 (untagged), eth0.110 (tagged, vlan 110)"* ]]
  [[ "$output" == *"boot server 192.0.2.1 (aa:bb:cc:00:00:99) learnt on: eth0 (untagged)"* ]]
}

@test "net-status: after the switch change the boot server's MAC is learnt on the tagged port" {
  run "$SCRIPT"
  fdb_on eth0.110
  run "$STATUS"
  [ "$status" -eq 0 ]
  [[ "$output" == *"boot server 192.0.2.1 (aa:bb:cc:00:00:99) learnt on: eth0.110 (tagged, vlan 110)"* ]]
}

@test "net-status: a MAC not in the forwarding table says so; nothing is probed or changed" {
  run "$SCRIPT"
  fdb_empty
  : > "$SHIM_LOG"
  run "$STATUS"
  [ "$status" -eq 0 ]
  [[ "$output" == *"learnt on: not learnt"* ]]
  ! grep -q '^arping' "$SHIM_LOG"
  [ -z "$(ip_changes)" ]
}

@test "net-status: no hps.bridge on the command line says none; no hps.ips says unknown; the exit is 0" {
  printf 'hps.mac=aa:bb:cc:00:00:01\n' > "$T/cmdline"
  run "$STATUS"
  [ "$status" -eq 0 ]
  [[ "$output" == *"=== boot bridge ==="*"none (no hps.bridge= on the kernel command line)"* ]]
  printf 'hps.mac=aa:bb:cc:00:00:01 hps.bridge=br-prov\n' > "$T/cmdline"
  run "$STATUS"
  [ "$status" -eq 0 ]
  [[ "$output" == *"boot server: unknown (no hps.ips= on the kernel command line)"* ]]
}

# --- unchanged ground ----------------------------------------------------------------------------

@test "uplink boot without a vlan is as it was: only checked, no ip change, no file" {
  layout_set '.prov.vlan = null'
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"network prov: bridge br-prov ready (boot NIC bridge, made by hps-net)"* ]]
  [ -z "$(ip_changes)" ]
  [ -z "$(ls "$T/net")" ]
}
