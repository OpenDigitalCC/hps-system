#!/usr/bin/env bats
#
# A guest's card is given the MTU of the bridge it is attached to (docs/WORKLOADS.md "Network cards and
# MTU"): vm-define reads $HPS_SYS_NET/<bridge>/mtu (a fake /sys/class/net here) and writes
# <mtu size='N'/> in each <interface>; vm-status prints it on the NIC line; net-vxlan-ensure sets the
# bridge to the VXLAN's own MTU before the VXLAN joins it.

bats_require_minimum_version 1.5.0
load p2_30_helpers
load p3_20_helpers

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-388.XXXXXX")"
  export TEST_DIR
  p3_20_setup
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
}

teardown() {
  rm -rf "$TEST_DIR"
}

# mtus <vm>: the <mtu size=> values of the defined XML, in order, space separated.
mtus() {
  sed -n -E "s/.*<mtu size='([0-9]+)'\/>.*/\1/p" "$STATE/xml.$1" | paste -sd' ' -
}

#--- vm-define ------------------------------------------------------------------------------------

@test "vm-define: one card on a 1450 bridge gets <mtu size='1450'/> inside its <interface>" {
  p3_20_bridge br-seg 1450
  run bash "$S/vm-define" n1 --boot network --memory 4096 --vcpus 2 --net br-seg
  [ "$status" -eq 0 ]
  [ "$(mtus n1)" = "1450" ]
  # inside the interface element, not elsewhere
  [ "$(awk '/<interface/{i=1} i&&/<mtu size=.1450.\/>/{n++} /<\/interface>/{i=0} END{print n}' "$STATE/xml.n1")" = 1 ]
}

@test "vm-define: 1500 is written too, so the XML always states it" {
  run bash "$S/vm-define" n1 --boot network --memory 4096 --vcpus 2 --net br-prov
  [ "$status" -eq 0 ]
  [ "$(mtus n1)" = "1500" ]
}

@test "vm-define: two cards on bridges of different sizes each get their own bridge's value" {
  p3_20_bridge br-seg 1450
  p3_20_bridge br-jumbo 8950
  run bash "$S/vm-define" n1 --boot network --memory 4096 --vcpus 2 --net br-seg --net br-prov --net br-jumbo
  [ "$status" -eq 0 ]
  [ "$(mtus n1)" = "1450 1500 8950" ]
}

@test "vm-define: a disk-boot guest with two NICs on different bridges (create's shape)" {
  p3_20_bridge br-work 1450
  run p3_20_define
  [ "$status" -eq 0 ]
  [ "$(mtus vm1)" = "1450 1500" ]
}

@test "vm-define: a bridge whose MTU cannot be read is refused (3), named, and nothing is defined" {
  run bash "$S/vm-define" n1 --boot network --memory 4096 --vcpus 2 --net br-prov --net br-gone
  [ "$status" -eq 3 ]
  [[ "$output" == *"bridge 'br-gone'"* ]]
  [[ "$output" == *"MTU cannot be read"* ]]
  run ! grep -q '^virsh define' "$SHIM_LOG"
  [ ! -e "$STATE/xml.n1" ]
}

@test "vm-define: a bridge MTU that is not a number is refused (3), named" {
  p3_20_bridge br-seg bogus
  run bash "$S/vm-define" n1 --boot network --memory 4096 --vcpus 2 --net br-seg
  [ "$status" -eq 3 ]
  [[ "$output" == *"bridge 'br-seg'"* ]]
  [ ! -e "$STATE/xml.n1" ]
}

@test "vm-define: the MTU is read on the node, never taken from an argument" {
  run bash "$S/vm-define" n1 --boot network --memory 4096 --vcpus 2 --net br-prov --mtu 1450
  [ "$status" -eq 2 ]
  [[ "$output" == *"unknown argument: --mtu"* ]]
}

@test "vm-define: the same arguments again change nothing" {
  p3_20_bridge br-seg 1450
  run bash "$S/vm-define" n1 --boot network --memory 4096 --vcpus 2 --net br-seg
  [ "$status" -eq 0 ]
  : > "$SHIM_LOG"
  run bash "$S/vm-define" n1 --boot network --memory 4096 --vcpus 2 --net br-seg
  [ "$status" -eq 0 ]
  [[ "$output" == *"nothing to do"* ]]
  run ! grep -q '^virsh define' "$SHIM_LOG"
}

@test "vm-define: a guest defined before the element existed is not refused and keeps its XML; --replace applies it" {
  p3_20_bridge br-seg 1450
  run bash "$S/vm-define" n1 --boot network --memory 4096 --vcpus 2 --net br-seg
  [ "$status" -eq 0 ]
  # the XML of a machine defined by the older script: no <mtu> element (the hash does not cover it)
  grep -v "<mtu size=" "$STATE/xml.n1" > "$TEST_DIR/old.xml"
  cp "$TEST_DIR/old.xml" "$STATE/xml.n1"
  [ -z "$(mtus n1)" ]
  : > "$SHIM_LOG"
  run bash "$S/vm-define" n1 --boot network --memory 4096 --vcpus 2 --net br-seg
  [ "$status" -eq 0 ]
  [[ "$output" == *"without the NIC MTUs 1450"* ]]
  run ! grep -q '^virsh define' "$SHIM_LOG"
  [ -z "$(mtus n1)" ]
  run bash "$S/vm-define" n1 --boot network --memory 4096 --vcpus 2 --net br-seg --replace
  [ "$status" -eq 0 ]
  grep -q '^virsh define' "$SHIM_LOG"
  [ "$(mtus n1)" = "1450" ]
}

@test "vm-define: --replace also applies a bridge MTU that changed since the definition" {
  p3_20_bridge br-seg 1450
  run bash "$S/vm-define" n1 --boot network --memory 4096 --vcpus 2 --net br-seg
  [ "$status" -eq 0 ]
  p3_20_bridge br-seg 1400
  run bash "$S/vm-define" n1 --boot network --memory 4096 --vcpus 2 --net br-seg --replace
  [ "$status" -eq 0 ]
  [ "$(mtus n1)" = "1400" ]
}

#--- vm-status ------------------------------------------------------------------------------------

# bridge: the kernel's VLAN table is empty for these taps (vm-status asks for it per tap).
no_vlans() {
  printf '#!/usr/bin/env bash\nexit 0\n' > "$TEST_DIR/bin/bridge"
  chmod +x "$TEST_DIR/bin/bridge"
}

@test "vm-status: the NIC line ends with mtu=<n> per card, after vlans=" {
  p3_20_bridge br-seg 1450
  run bash "$S/vm-define" n1 --boot network --memory 4096 --vcpus 2 --net br-seg --net br-prov
  [ "$status" -eq 0 ]
  no_vlans
  p3_20_fake_dom n1 running
  run -0 bash "$S/vm-status" n1
  [[ "$output" == *"NIC n1 0 vnet1 br-seg 52:54:00:00:00:01 vlans=- mtu=1450"* ]]
  [[ "$output" == *"NIC n1 1 vnet2 br-prov 52:54:00:00:00:02 vlans=- mtu=1500"* ]]
  [ "${lines[-1]}" = "VM n1 running" ]
}

@test "vm-status: a guest defined before the element existed shows mtu=-" {
  no_vlans
  p3_20_fake_dom vm1 running
  printf "<domain>\n<interface type='bridge'>\n<mac address='52:54:00:aa:00:01'/>\n<source bridge='br-fab'/>\n</interface>\n</domain>\n" > "$STATE/xml.vm1"
  run -0 bash "$S/vm-status" vm1
  [[ "$output" == *"NIC vm1 0 vnet1 br-fab 52:54:00:aa:00:01 vlans=- mtu=-"* ]]
}

@test "vm-status: the one Perl reader of the NIC line (HPS::Workload::_status_macs) still reads the MACs" {
  p3_20_bridge br-seg 1450
  bash "$S/vm-define" n1 --boot network --memory 4096 --vcpus 2 --net br-seg --net br-prov
  no_vlans
  p3_20_fake_dom n1 running
  bash "$S/vm-status" n1 > "$TEST_DIR/status.out" 2> /dev/null
  run perl -I"$ROOT/lib/perl" -MHPS::Workload -e '
    local $/; open my $f, "<", $ARGV[0] or die; my $o = <$f>;
    print join(",", HPS::Workload::_status_macs($o, "n1")), "\n"' "$TEST_DIR/status.out"
  [ "$status" -eq 0 ]
  [ "$output" = "52:54:00:00:00:01,52:54:00:00:00:02" ]
}

#--- net-vxlan-ensure: the bridge has the VXLAN's MTU, set by hand --------------------------------

vx_shims() {
  T="$TEST_DIR/vx"
  export T
  mkdir -p "$T/bin" "$T/links" "$T/net" "$T/fdb" "$T/ipt"
  : > "$T/links/.keep"
  cat > "$T/bin/ip" <<'SHIM'
#!/usr/bin/env bash
echo "ip $*" >> "$SHIM_LOG"
L="$T/links"
f() { cat "$L/$1/$2" 2>/dev/null || true; }
emit() {
  jq -n --arg n "$1" --arg mtu "$(f "$1" mtu)" --arg st "$(f "$1" state)" --arg kind "$(f "$1" kind)" \
    --arg master "$(f "$1" master)" --arg id "$(f "$1" id)" --arg local "$(f "$1" local)" \
    --arg port "$(f "$1" port)" --arg learning "$(f "$1" learning)" '
    {ifname: $n, mtu: ($mtu|tonumber), flags: (["BROADCAST"] + (if $st == "up" then ["UP"] else [] end))}
    + (if $master != "" then {master: $master} else {} end)
    + (if $kind != "" then {linkinfo: ({info_kind: $kind}
        + (if $kind == "vxlan" then {info_data: {id: ($id|tonumber), local: $local, port: ($port|tonumber),
             learning: ($learning == "true")}} else {} end))} else {} end)'
}
emit_addr() {
  jq -n --arg n "$1" --arg mtu "$(f "$1" mtu)" --rawfile a "$L/$1/addrs" '
    {ifname: $n, mtu: ($mtu|tonumber), addr_info: [$a | split("\n")[] | select(. != "") | split("/") | {local: .[0], prefixlen: (.[1]|tonumber)}]}'
}
# The kernel's bridge: until its MTU is set by hand it follows the smallest MTU of its ports
# (a bridge with no port reports 1500); set by hand, it keeps the value (flag "pinned").
autoadjust() {
  local br="$1" min="" d
  [[ -e "$L/$br/pinned" ]] && return 0
  for d in "$L"/*/; do
    [[ "$(cat "$d/master" 2>/dev/null)" == "$br" ]] || continue
    m=$(cat "$d/mtu")
    [[ -z "$min" || "$m" -lt "$min" ]] && min=$m
  done
  [[ -n "$min" ]] && echo "$min" > "$L/$br/mtu"
  return 0
}
case "$*" in
  "-j -4 addr show") for d in "$L"/*/; do emit_addr "$(basename "$d")"; done | jq -s . ;;
  "-j -d link show") for d in "$L"/*/; do emit "$(basename "$d")"; done | jq -s . ;;
  "-j -d link show dev "*)
    [[ -d "$L/$6" ]] || { echo "Device \"$6\" does not exist." >&2; exit 1; }
    emit "$6" | jq -s . ;;
  "link add name "*" type bridge")
    mkdir -p "$L/$4"; echo bridge > "$L/$4/kind"; echo 1500 > "$L/$4/mtu"; echo down > "$L/$4/state"; : > "$L/$4/addrs" ;;
  "link add "*" type vxlan "*)
    n="$3"; shift 5
    mkdir -p "$L/$n"; echo vxlan > "$L/$n/kind"; echo 1500 > "$L/$n/mtu"; echo down > "$L/$n/state"
    echo true > "$L/$n/learning"; : > "$L/$n/addrs"; : > "$T/fdb/$n"
    while [[ $# -gt 0 ]]; do
      case "$1" in
        id) echo "$2" > "$L/$n/id"; shift 2 ;;
        local) echo "$2" > "$L/$n/local"; shift 2 ;;
        dstport) echo "$2" > "$L/$n/port"; shift 2 ;;
        nolearning) echo false > "$L/$n/learning"; shift ;;
        *) exit 98 ;;
      esac
    done ;;
  "link set dev "*" addrgenmode none") ;;
  "link set dev "*" mtu "*)
    # dev_set_mtu does nothing when the value is the same: the by-hand flag is set only by a change
    if [[ "$(cat "$L/$4/mtu")" != "$6" ]]; then
      echo "$6" > "$L/$4/mtu"
      [[ "$(cat "$L/$4/kind")" == bridge ]] && : > "$L/$4/pinned"
    fi
    m=$(cat "$L/$4/master" 2>/dev/null || true); [[ -z "$m" ]] || autoadjust "$m" ;;
  "link set dev "*" master "*) echo "$6" > "$L/$4/master"; autoadjust "$6" ;;
  "link set dev "*" up") echo up > "$L/$4/state" ;;
  *) echo "ip shim: unhandled: $*" >&2; exit 99 ;;
esac
SHIM
  cat > "$T/bin/bridge" <<'SHIM'
#!/usr/bin/env bash
case "$*" in
  "-j fdb show dev "*) echo '[]' ;;
  *) exit 0 ;;
esac
SHIM
  printf '#!/usr/bin/env bash\nexit 0\n' > "$T/bin/networkctl"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$T/bin/iptables"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$T/bin/systemctl"
  chmod +x "$T"/bin/*
  export PATH="$T/bin:$PATH"
  export HPS_NETWORK_DIR="$T/net" HPS_NM_CONF_DIR="$T/nmconf"
  mkdir -p "$T/links/eth0.112"
  printf 9000 > "$T/links/eth0.112/mtu"; printf up > "$T/links/eth0.112/state"
  echo 10.11.2.12/24 > "$T/links/eth0.112/addrs"
}

lf() { cat "$T/links/$1/$2"; }

@test "net-vxlan-ensure: the bridge is set to the VXLAN's MTU (not the transit's) before the VXLAN joins it" {
  vx_shims
  run "$S/net-vxlan-ensure" 1100 br-seg --local 10.11.2.12 --peer 10.11.2.13 --mtu 1450
  [ "$status" -eq 0 ]
  [ "$(lf vxlan1100 mtu)" = 1450 ]
  [ "$(lf br-seg mtu)" = 1450 ]
  [ -e "$T/links/br-seg/pinned" ]
  b=$(grep -n '^ip link set dev br-seg mtu 1450$' "$SHIM_LOG" | head -1 | cut -d: -f1)
  m=$(grep -n '^ip link set dev vxlan1100 master br-seg$' "$SHIM_LOG" | head -1 | cut -d: -f1)
  [ -n "$b" ] && [ -n "$m" ] && [ "$b" -lt "$m" ]
}

@test "net-vxlan-ensure: a bridge that already carries the VXLAN but reports 1500 is set to 1450 by hand" {
  vx_shims
  mkdir -p "$T/links/br-seg" "$T/links/vxlan1100"
  printf bridge > "$T/links/br-seg/kind"; printf 1500 > "$T/links/br-seg/mtu"; printf up > "$T/links/br-seg/state"; : > "$T/links/br-seg/addrs"
  printf vxlan > "$T/links/vxlan1100/kind"; printf 1450 > "$T/links/vxlan1100/mtu"; printf up > "$T/links/vxlan1100/state"
  printf br-seg > "$T/links/vxlan1100/master"; printf 1100 > "$T/links/vxlan1100/id"; printf 10.11.2.12 > "$T/links/vxlan1100/local"
  printf 4789 > "$T/links/vxlan1100/port"; printf false > "$T/links/vxlan1100/learning"; : > "$T/links/vxlan1100/addrs"; : > "$T/fdb/vxlan1100"
  run "$S/net-vxlan-ensure" 1100 br-seg --local 10.11.2.12 --mtu 1450
  [ "$status" -eq 0 ]
  [ "$(lf br-seg mtu)" = 1450 ]
  [ -e "$T/links/br-seg/pinned" ]
}

@test "net-vxlan-ensure: a port with less MTU added afterwards does not pull the bridge down" {
  vx_shims
  run "$S/net-vxlan-ensure" 1100 br-seg --local 10.11.2.12 --mtu 1450
  [ "$status" -eq 0 ]
  # a guest's tap of an older definition: 1400, joins the bridge
  mkdir -p "$T/links/tap0"
  printf 1400 > "$T/links/tap0/mtu"; printf up > "$T/links/tap0/state"; : > "$T/links/tap0/addrs"
  ip link set dev tap0 master br-seg
  [ "$(lf br-seg mtu)" = 1450 ]
}
