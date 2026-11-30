#!/usr/bin/env bats
#
# Segment verbs: net-vxlan-remove takes one VXLAN workload network away from a host: vxlan<vni> and
# its bridge are deleted, the per-bridge unmanaged files go, the shared firewall rules stay; it is
# idempotent, an absent link or bridge is success, and a bridge with a port other than vxlan<vni>
# (a guest) is refused with nothing changed. The `ip` and `bridge` shims are those of
# test_p3_201_net_vxlan_ensure.bats (stateful: links under $T/links/<name>/, FDB under $T/fdb/<link>),
# so a network is built with net-vxlan-ensure and then removed.

bats_require_minimum_version 1.5.0

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$ROOT/node-manager/nixos-26/scripts/net-vxlan-ensure"
  REMOVE="$ROOT/node-manager/nixos-26/scripts/net-vxlan-remove"
  T="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-353.XXXXXX")"
  mkdir -p "$T/bin" "$T/links" "$T/net" "$T/fdb"
  export T
  export SHIM_LOG="$T/shim.log"
  : > "$SHIM_LOG"
  export HPS_NETWORK_DIR="$T/net"
  export HPS_NM_CONF_DIR="$T/nmconf"
  mklink eth0 1500 up
  mklink eth0.112 9000 up vlan
  echo 10.11.2.12/24 > "$T/links/eth0.112/addrs"
  write_shims
  export PATH="$T/bin:$PATH"
}

teardown() {
  rm -rf "$T"
}

# mklink <name> <mtu> <up|down> [kind] [master]
mklink() {
  local d="$T/links/$1"
  mkdir -p "$d"
  printf '%s' "$2" > "$d/mtu"
  printf '%s' "$3" > "$d/state"
  [[ -z "${4:-}" ]] || printf '%s' "$4" > "$d/kind"
  [[ -z "${5:-}" ]] || printf '%s' "$5" > "$d/master"
  : >> "$d/addrs"
}

# mkvxlan <vni> <local> <port> <learning> [master]
mkvxlan() {
  mklink "vxlan$1" 8950 up vxlan "${5:-}"
  printf '%s' "$1" > "$T/links/vxlan$1/id"
  printf '%s' "$2" > "$T/links/vxlan$1/local"
  printf '%s' "$3" > "$T/links/vxlan$1/port"
  printf '%s' "$4" > "$T/links/vxlan$1/learning"
  : > "$T/fdb/vxlan$1"
}

write_shims() {
  cat > "$T/bin/ip" <<'SHIM'
#!/usr/bin/env bash
echo "ip $*" >> "$SHIM_LOG"
L="$T/links"
f() { cat "$L/$1/$2" 2>/dev/null || true; }
emit() {
  local n="$1"
  jq -n --arg n "$n" --arg mtu "$(f "$n" mtu)" --arg st "$(f "$n" state)" --arg kind "$(f "$n" kind)" \
    --arg master "$(f "$n" master)" --arg id "$(f "$n" id)" --arg local "$(f "$n" local)" \
    --arg port "$(f "$n" port)" --arg learning "$(f "$n" learning)" '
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
case "$*" in
  "-j -4 addr show")
    for d in "$L"/*; do emit_addr "$(basename "$d")"; done | jq -s . ;;
  "-j -d link show")
    for d in "$L"/*; do emit "$(basename "$d")"; done | jq -s . ;;
  "-j -d link show dev "*)
    [[ -d "$L/$6" ]] || { echo "Device \"$6\" does not exist." >&2; exit 1; }
    emit "$6" | jq -s . ;;
  "link add name "*" type bridge")
    mkdir -p "$L/$4"; echo bridge > "$L/$4/kind"; echo 1500 > "$L/$4/mtu"; echo down > "$L/$4/state"; : > "$L/$4/addrs" ;;
  "link add "*" type vxlan "*)
    [[ "${FAKE_VXLAN_ADD_RC:-0}" -eq 0 ]] || exit "$FAKE_VXLAN_ADD_RC"
    n="$3"; shift 5
    mkdir -p "$L/$n"; echo vxlan > "$L/$n/kind"; echo 1500 > "$L/$n/mtu"; echo down > "$L/$n/state"
    echo true > "$L/$n/learning"; : > "$L/$n/addrs"; : > "$T/fdb/$n"
    while [[ $# -gt 0 ]]; do
      case "$1" in
        id) echo "$2" > "$L/$n/id"; shift 2 ;;
        local) echo "$2" > "$L/$n/local"; shift 2 ;;
        dstport) echo "$2" > "$L/$n/port"; shift 2 ;;
        nolearning) echo false > "$L/$n/learning"; shift ;;
        *) echo "ip shim: vxlan option $1" >&2; exit 98 ;;
      esac
    done ;;
  "link del dev "*)
    rm -rf "${L:?}/$4" "$T/fdb/$4" ;;
  "link set dev "*" addrgenmode none") ;;
  "link set dev "*" mtu "*) echo "$6" > "$L/$4/mtu" ;;
  "link set dev "*" master "*) echo "$6" > "$L/$4/master" ;;
  "link set dev "*" up") echo up > "$L/$4/state" ;;
  *) echo "ip shim: unhandled: $*" >&2; exit 99 ;;
esac
SHIM
  cat > "$T/bin/bridge" <<'SHIM'
#!/usr/bin/env bash
echo "bridge $*" >> "$SHIM_LOG"
case "$*" in
  "-j fdb show dev "*)
    # the link's own MAC entry (as the kernel lists it), then the all-zero ones
    { jq -n --arg d "$5" '{mac: "aa:bb:cc:dd:ee:01", master: "br-x", state: "permanent", ifname: $d}'
      while IFS= read -r dst; do
        [[ -n "$dst" ]] && jq -n --arg dst "$dst" '{mac: "00:00:00:00:00:00", dst: $dst, state: "permanent", flags: []}'
      done < "$T/fdb/$5"; } | jq -s . ;;
  "fdb append 00:00:00:00:00:00 dev "*" dst "*)
    grep -qxF "$7" "$T/fdb/$5" || echo "$7" >> "$T/fdb/$5" ;;
  "fdb del 00:00:00:00:00:00 dev "*" dst "*)
    grep -vxF "$7" "$T/fdb/$5" > "$T/fdb/$5.new" || true
    mv "$T/fdb/$5.new" "$T/fdb/$5" ;;
  *) echo "bridge shim: unhandled: $*" >&2; exit 99 ;;
esac
SHIM
  cat > "$T/bin/networkctl" <<'SHIM'
#!/usr/bin/env bash
echo "networkctl $*" >> "$SHIM_LOG"
SHIM
  # iptables: chains as files under $T/ipt/<chain> (one rule per line);
  # nixos-fw exists unless NO_FW is set.
  mkdir -p "$T/ipt"
  [[ -n "${NO_FW:-}" ]] || : > "$T/ipt/nixos-fw"
  cat > "$T/bin/iptables" <<'SHIM'
#!/usr/bin/env bash
echo "iptables $*" >> "$SHIM_LOG"
[[ "$1" == -w ]] && shift
op="$1"; chain="$2"; shift 2
case "$op" in
  -n) [[ -f "$T/ipt/$1" ]] ;;
  -N) : > "$T/ipt/$chain" ;;
  -C) [[ -f "$T/ipt/$chain" ]] && grep -qxF -- "$*" "$T/ipt/$chain" ;;
  -A) echo "$*" >> "$T/ipt/$chain" ;;
  -I) shift; { echo "$*"; cat "$T/ipt/$chain"; } > "$T/ipt/$chain.new" && mv "$T/ipt/$chain.new" "$T/ipt/$chain" ;;
  *) exit 2 ;;
esac
SHIM
  # which network service runs: FAKE_MANAGER=networkd (default, a pinned image) or nm (the starter)
  cat > "$T/bin/systemctl" <<'SHIM'
#!/usr/bin/env bash
m="${FAKE_MANAGER:-networkd}"
case "$*" in
  "is-active --quiet NetworkManager.service") [[ "$m" == nm ]] ;;
  "is-active --quiet systemd-networkd.service") [[ "$m" == networkd ]] ;;
  *) exit 0 ;;
esac
SHIM
  cat > "$T/bin/nmcli" <<'SHIM'
#!/usr/bin/env bash
echo "nmcli $*" >> "$SHIM_LOG"
SHIM
  chmod +x "$T"/bin/*
}

fdb() { sort "$T/fdb/$1" | tr '\n' ' '; }
lf() { cat "$T/links/$1/$2"; }
changes() { grep -E '^(ip link (add|del|set)|bridge fdb (append|del)|networkctl)' "$SHIM_LOG" || true; }

ARGS=(1100 br-client --local 10.11.2.12 --peer 10.11.2.13 --peer 10.11.2.14 --peer 10.11.2.15 --mtu 8950)

# --- usage (exit 2) -------------------------------------------------------------

@test "1: usage errors exit 2 and change nothing" {
  for args in "" "1100" "1100 br-client extra" "0 br-client" "16777216 br-client" "x br-client" \
      "1100 client" "1100 br-ABC" "1100;rm br-client"; do
    # shellcheck disable=SC2086  # the words are the arguments
    run "$REMOVE" $args
    [ "$status" -eq 2 ] || { echo "args: $args -> $status $output"; return 1; }
  done
  [ ! -s "$SHIM_LOG" ]
}

# --- the normal path -------------------------------------------------------------

@test "2: removes what net-vxlan-ensure built: both links, the unmanaged file" {
  "$SCRIPT" "${ARGS[@]}"
  [ -d "$T/links/vxlan1100" ]
  [ -f "$T/net/05-hps-br-client.network" ]
  : > "$SHIM_LOG"
  run "$REMOVE" 1100 br-client
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "net-vxlan-remove: vxlan1100 and br-client (vni 1100): removed" ]
  [ ! -e "$T/links/vxlan1100" ]
  [ ! -e "$T/links/br-client" ]
  [ ! -e "$T/net/05-hps-br-client.network" ]
  # the transit link and its address are untouched
  [ -d "$T/links/eth0.112" ]
  grep -qx '10.11.2.12/24' "$T/links/eth0.112/addrs"
  # the VXLAN link goes first, then the bridge
  run changes
  [ "${lines[0]}" = "ip link del dev vxlan1100" ]
  [ "${lines[1]}" = "ip link del dev br-client" ]
}

@test "3: a second run changes nothing and succeeds" {
  "$SCRIPT" "${ARGS[@]}"
  "$REMOVE" 1100 br-client
  : > "$SHIM_LOG"
  run "$REMOVE" 1100 br-client
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "net-vxlan-remove: vxlan1100 and br-client (vni 1100): absent" ]
  [ -z "$(changes)" ]
}

@test "4: an absent VXLAN link or an absent bridge alone is success" {
  mklink br-client 1500 up bridge
  run "$REMOVE" 1100 br-client
  [ "$status" -eq 0 ]
  [ ! -e "$T/links/br-client" ]
  mkvxlan 1100 10.11.2.12 4789 false
  run "$REMOVE" 1100 br-client
  [ "$status" -eq 0 ]
  [ ! -e "$T/links/vxlan1100" ]
}

@test "5: the firewall rules are shared by every VXLAN of the host and stay" {
  "$SCRIPT" "${ARGS[@]}"
  before="$(cat "$T/ipt/hps-vxlan")"
  [ -n "$before" ]
  : > "$SHIM_LOG"
  "$REMOVE" 1100 br-client
  [ "$(cat "$T/ipt/hps-vxlan")" = "$before" ]
  run grep -q '^iptables' "$SHIM_LOG"
  [ "$status" -eq 1 ]
}

@test "6: a guest on the bridge: refused with exit 1, nothing deleted" {
  "$SCRIPT" "${ARGS[@]}"
  mklink vnet7 1500 up tap br-client
  : > "$SHIM_LOG"
  run "$REMOVE" 1100 br-client
  [ "$status" -eq 1 ]
  [[ "$output" == *"still has a port other than vxlan1100 (vnet7)"* ]]
  [ -d "$T/links/vxlan1100" ]
  [ -d "$T/links/br-client" ]
  [ -f "$T/net/05-hps-br-client.network" ]
  [ -z "$(changes)" ]
}

@test "7: a link that is not ours is refused (exit 3): another kind, another VNI, another bridge" {
  mklink vxlan1100 1500 up dummy
  run "$REMOVE" 1100 br-client
  [ "$status" -eq 3 ]
  [ -d "$T/links/vxlan1100" ]
  rm -rf "$T/links/vxlan1100"
  mkvxlan 1100 10.11.2.12 4789 false
  echo 999 > "$T/links/vxlan1100/id"
  run "$REMOVE" 1100 br-client
  [ "$status" -eq 3 ]
  echo 1100 > "$T/links/vxlan1100/id"
  echo br-other > "$T/links/vxlan1100/master"
  run "$REMOVE" 1100 br-client
  [ "$status" -eq 3 ]
  [ -d "$T/links/vxlan1100" ]
  mklink br-client 1500 up dummy
  rm -rf "$T/links/vxlan1100"
  run "$REMOVE" 1100 br-client
  [ "$status" -eq 3 ]
  [ -d "$T/links/br-client" ]
}

@test "8: the NetworkManager file of the bridge goes too" {
  export FAKE_MANAGER=nm
  "$SCRIPT" "${ARGS[@]}"
  [ -f "$T/nmconf/92-hps-br-client.conf" ]
  run "$REMOVE" 1100 br-client
  [ "$status" -eq 0 ]
  [ ! -e "$T/nmconf/92-hps-br-client.conf" ]
}

@test "9: another network on the same host is left alone" {
  "$SCRIPT" "${ARGS[@]}"
  "$SCRIPT" 1101 br-other --local 10.11.2.12 --peer 10.11.2.13 --mtu 8950
  run "$REMOVE" 1100 br-client
  [ "$status" -eq 0 ]
  [ -d "$T/links/vxlan1101" ]
  [ -d "$T/links/br-other" ]
  [ -f "$T/net/05-hps-br-other.network" ]
}
