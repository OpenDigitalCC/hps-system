#!/usr/bin/env bats
#
# net-bridge-ensure, the boot bridge branch on a NetworkManager host (docs/VM-LIFECYCLE.md "The
# boot bridge"): a stored profile that lacks ipv4.dhcp-timeout infinity gets it with
# `nmcli connection modify`, one output line says so, and the running device is never activated,
# deactivated, disconnected or reapplied (this host's connection to the IPS runs over the bridge).
# The adapter's `connection add` carries the setting for a new profile (test_p3_291).
# bridge exists and never touches its members, address or networkd files.

bats_require_minimum_version 1.5.0

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$ROOT/node-manager/nixos-26/scripts/net-bridge-ensure"
  T="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-81.XXXXXX")"
  mkdir -p "$T/bin" "$T/links" "$T/net"
  export T
  export SHIM_LOG="$T/shim.log"
  : > "$SHIM_LOG"
  export HPS_NETWORK_DIR="$T/net"
  printf 'console=ttyS1 hps.ips=192.0.2.1 hps.mac=aa:bb:cc:00:00:01 hps.profile=CONVERGED hps.bridge=br-prov\n' > "$T/cmdline"
  export HPS_CMDLINE="$T/cmdline"
  cat > "$T/layout" <<'JSON'
{
  "prov": {"cidr": "10.100.1.0/24", "vlan": null, "bridge": "br-prov", "purpose": "provisioning", "uplink": "boot"},
  "flat": {"cidr": "10.42.0.0/24", "vlan": null, "bridge": "br-flat", "purpose": "workload"},
  "p2":   {"cidr": "10.45.0.0/24", "vlan": null, "bridge": "br-p2", "purpose": "provisioning"},
  "pn":   {"cidr": "10.46.0.0/24", "vlan": null, "bridge": "br-pn", "purpose": "provisioning", "uplink": "boot", "nic": "aa:bb:cc:00:00:02"},
  "wb":   {"cidr": "10.47.0.0/24", "vlan": null, "bridge": "br-wb", "purpose": "workload", "uplink": "boot"}
}
JSON
  new_link eth0 "" "" up
  # hps-net's work: the bridge, with the boot NIC as its member and an address.
  new_link br-prov aa:bb:cc:00:00:01 bridge up
  echo br-prov > "$T/links/eth0/master"
  echo 10.100.1.55/24 > "$T/links/br-prov/addr"
  printf 'aa:bb:cc:00:00:01' > "$T/links/eth0/mac"
  write_shims
  export PATH="$T/bin:$PATH"
}

teardown() {
  rm -rf "$T"
}

new_link() {
  mkdir -p "$T/links/$1"
  printf '%s' "$2" > "$T/links/$1/mac"
  [[ -z "$3" ]] || printf '%s' "$3" > "$T/links/$1/kind"
  printf '%s' "$4" > "$T/links/$1/state"
}

write_shims() {
  cat > "$T/bin/ip" <<'SHIM'
#!/usr/bin/env bash
echo "ip $*" >> "$SHIM_LOG"
emit() {
  local n="$1" d="$T/links/$1"
  jq -n --arg n "$n" --arg mac "$(cat "$d/mac" 2>/dev/null || true)" \
    --arg st "$(cat "$d/state" 2>/dev/null || echo down)" \
    --arg master "$(cat "$d/master" 2>/dev/null || true)" \
    --arg kind "$(cat "$d/kind" 2>/dev/null || true)" \
    '{ifname:$n, address:$mac, flags:(if $st=="up" then ["UP"] else [] end),
      master:(if $master=="" then null else $master end),
      linkinfo:(if $kind=="" then {} else {info_kind:$kind} end)}'
}
if [[ "$1" == "-j" && "$2" == "link" && "$3" == "show" ]]; then
  list=()
  for d in "$T"/links/*; do list+=("$(emit "${d##*/}")"); done
  printf '%s\n' "${list[@]}" | jq -s '.'
  exit 0
fi
if [[ "$1" == "-j" && "$2" == "-d" && "$3" == "link" && "$4" == "show" && "$5" == "dev" ]]; then
  [[ -d "$T/links/$6" ]] || exit 1
  emit "$6" | jq -s '.'
  exit 0
fi
if [[ "$1" == "link" && "$2" == "add" && "$3" == "name" ]]; then
  mkdir -p "$T/links/$4"
  echo bridge > "$T/links/$4/kind"
  echo down > "$T/links/$4/state"
  exit 0
fi
if [[ "$1" == "link" && "$2" == "set" && "$3" == "dev" && "$5" == "up" ]]; then
  echo up > "$T/links/$4/state"
  exit 0
fi
if [[ "$1" == "link" && "$2" == "set" && "$3" == "dev" && "$5" == "addrgenmode" ]]; then
  exit 0
fi
echo "ip shim: unhandled (a change?): $*" >&2
exit 99
SHIM
  cat > "$T/bin/curl" <<'SHIM'
#!/usr/bin/env bash
echo "curl $*" >> "$SHIM_LOG"
url="${*: -1}"
case "$url" in
  *cmd=host_variable\&name=nets) [[ -f "$T/nets" ]] || exit 22; cat "$T/nets" ;;
  *cmd=cluster_variable\&name=network_layout) cat "$T/layout" ;;
  *) exit 22 ;;
esac
SHIM
  chmod +x "$T/bin/ip" "$T/bin/curl"
}

attach() {
  printf '%s' "$1" > "$T/nets"
}


# NetworkManager shim: the profile's stored ipv4.dhcp-timeout is the file $T/nm/timeout (absent: no profile).
nm_shims() {
  mkdir -p "$T/nm"
  cat > "$T/bin/systemctl" <<'SHIM'
#!/usr/bin/env bash
echo "systemctl $*" >> "$SHIM_LOG"
[[ "$1" == is-active ]] || exit 1
u="${*: -1}"
[[ " ${FAKE_ACTIVE:-} " == *" $u "* ]]
SHIM
  cat > "$T/bin/nmcli" <<'SHIM'
#!/usr/bin/env bash
echo "nmcli $*" >> "$SHIM_LOG"
case "$*" in
  "-g GENERAL.CONNECTION device show br-prov") echo hps-boot-bridge ;;
  "-g ipv4.dhcp-timeout connection show hps-boot-bridge") [[ -f "$T/nm/timeout" ]] || exit 10; cat "$T/nm/timeout" ;;
  "connection modify hps-boot-bridge ipv4.dhcp-timeout "*) [[ -z "${FAKE_NMCLI_FAIL:-}" ]] || exit 1; printf '%s\n' "${*: -1}" > "$T/nm/timeout" ;;
  *) ;;
esac
SHIM
  chmod +x "$T/bin/systemctl" "$T/bin/nmcli"
}

@test "a profile without the setting gets infinity, one line says what was set and that the device was not re-activated" {
  nm_shims
  export FAKE_ACTIVE="NetworkManager.service"
  echo 0 > "$T/nm/timeout"
  attach '["prov"]'
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"boot bridge br-prov: profile hps-boot-bridge: ipv4.dhcp-timeout set to infinity (2147483647, was 0); the running device was not re-activated and takes it at its next activation"* ]]
  [ "$(cat "$T/nm/timeout")" = "2147483647" ]
  grep -qx 'nmcli connection modify hps-boot-bridge ipv4.dhcp-timeout 2147483647' "$SHIM_LOG"
}

@test "the boot bridge, its member and its address are never activated, deactivated, disconnected or reapplied" {
  nm_shims
  export FAKE_ACTIVE="NetworkManager.service"
  echo 0 > "$T/nm/timeout"
  attach '["prov"]'
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  run ! grep -E '^nmcli (-[a-z0-9]+ [0-9]+ )?(connection (up|down|reload|delete)|device (disconnect|reapply|connect))' "$SHIM_LOG"
  run ! grep -E '^ip (-[a-z] )*(link (add|set|del)|addr|route)' "$SHIM_LOG"
  [ "$(cat "$T/links/eth0/master")" = "br-prov" ]
  [ "$(cat "$T/links/br-prov/addr")" = "10.100.1.55/24" ]
}

@test "a profile that has it already is left alone, with no line" {
  nm_shims
  export FAKE_ACTIVE="NetworkManager.service"
  echo 2147483647 > "$T/nm/timeout"
  attach '["prov"]'
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" != *"dhcp-timeout"* ]]
  run ! grep -F 'connection modify' "$SHIM_LOG"
}

@test "idempotent: the second run changes nothing and says nothing" {
  nm_shims
  export FAKE_ACTIVE="NetworkManager.service"
  echo 0 > "$T/nm/timeout"
  attach '["prov"]'
  run "$SCRIPT"
  [[ "$output" == *"set to infinity"* ]]
  : > "$SHIM_LOG"
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" != *"dhcp-timeout"* ]]
  run ! grep -F 'connection modify' "$SHIM_LOG"
}

@test "a node with no such profile says so in the log and changes nothing" {
  nm_shims
  export FAKE_ACTIVE="NetworkManager.service"
  attach '["prov"]'
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no NetworkManager profile 'hps-boot-bridge'"* ]]
  run ! grep -F 'connection modify' "$SHIM_LOG"
}

@test "nmcli failing to modify is said in one line and does not fail the run" {
  nm_shims
  export FAKE_ACTIVE="NetworkManager.service"
  export FAKE_NMCLI_FAIL=1
  echo 0 > "$T/nm/timeout"
  attach '["prov"]'
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ipv4.dhcp-timeout NOT set (nmcli failed)"* ]]
}

@test "a systemd-networkd host (no NetworkManager) is not asked anything of nmcli" {
  nm_shims
  export FAKE_ACTIVE="systemd-networkd.service"
  attach '["prov"]'
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  run ! grep -E '^nmcli' "$SHIM_LOG"
}

@test "hps-net.sh (systemd-networkd) makes the bridge as a .netdev: no activation to fail, so nothing to set there" {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  run grep -c 'dhcp-timeout\|DHCP' "$ROOT/node-manager/nixos-26/boot/hps-net.sh"
  [ "$status" -eq 0 ]
  grep -q 'Kind=bridge' "$ROOT/node-manager/nixos-26/boot/hps-net.sh"
}
