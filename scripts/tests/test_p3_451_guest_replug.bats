#!/usr/bin/env bats
#
# net-guest-replug (hps-node net-replug), vm-start --vlans-only and check_guest_nics: a guest tap that
# fell off its bridge is put back, with its VLAN port settings, and the monitor check names it.
# Stubs for virsh, ip and bridge; nothing reaches a real service.

bats_require_minimum_version 1.5.0

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$ROOT/node-manager/nixos-26/scripts/net-guest-replug"
  VMSTART="$ROOT/node-manager/nixos-26/scripts/vm-start"
  PLUG="$ROOT/node-manager/nixos-26/plugins/check_guest_nics"
  T="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-451.XXXXXX")"
  mkdir -p "$T/bin" "$T/links" "$T/dom" "$T/sys"
  export T
  export SHIM_LOG="$T/shim.log"
  : > "$SHIM_LOG"
  : > "$T/running"
  export HPS_VIRSH="$T/bin/virsh"
  export HPS_VM_START="$T/bin/vm-start-stub"
  export HPS_HOSTNAME=sch-001
  export HPS_SYS_NET="$T/sys"
  write_shims
  export PATH="$T/bin:$PATH"
}

teardown() {
  rm -rf "$T"
}

# link <name> [master]: a link of the fake host; its master is a symlink in the fake /sys/class/net too
link() {
  mkdir -p "$T/links/$1" "$T/sys/$1"
  if [[ -n "${2:-}" ]]; then
    printf '%s' "$2" > "$T/links/$1/master"
    ln -sfn "../$2" "$T/sys/$1/master"
  fi
}

# guest <name> <tap:bridge[:type]>...: a running guest with those NICs ("-" tap: none)
guest() {
  local vm=$1 nic tap br type
  shift
  echo "$vm" >> "$T/running"
  {
    printf ' Interface   Type   Source   Model   MAC\n'
    printf -- '-------------------------------------------------------\n'
    for nic in "$@"; do
      IFS=: read -r tap br type <<< "$nic"
      printf ' %s   %s   %s   virtio   52:54:00:00:00:01\n' "$tap" "${type:-bridge}" "$br"
    done
  } > "$T/dom/$vm"
}

write_shims() {
  cat > "$T/bin/virsh" <<'SHIM'
#!/usr/bin/env bash
echo "virsh $*" >> "$SHIM_LOG"
[[ "$1" == -c ]] && shift 2
case "$1" in
  list) cat "$T/running" ;;
  domiflist) [[ -f "$T/dom/$2" ]] || { echo "error: failed to get domain '$2'" >&2; exit 1; }; cat "$T/dom/$2" ;;
  domstate) [[ -f "$T/dom/$2" ]] || exit 1; grep -qx "$2" "$T/running" && echo running || echo "shut off" ;;
  dumpxml) cat "$T/xml/$2" ;;
  *) exit 99 ;;
esac
SHIM
  cat > "$T/bin/ip" <<'SHIM'
#!/usr/bin/env bash
echo "ip $*" >> "$SHIM_LOG"
if [[ "$1" == -j && "$2" == link && "$3" == show && "$4" == dev ]]; then
  [[ -d "$T/links/$5" ]] || exit 1
  jq -n --arg n "$5" --arg m "$(cat "$T/links/$5/master" 2>/dev/null || true)" '[{ifname:$n, master:(if $m=="" then null else $m end)}]'
  exit 0
fi
if [[ "$1" == link && "$2" == set && "$3" == dev && "$5" == master ]]; then
  [[ -z "${FAKE_IP_FAIL:-}" ]] || exit 2
  printf '%s' "$6" > "$T/links/$4/master"
  mkdir -p "$T/sys/$4"
  ln -sfn "../$6" "$T/sys/$4/master"
  exit 0
fi
if [[ "$1" == link && "$2" == set && "$3" == dev && "$5" == up ]]; then exit 0; fi
echo "ip shim: unhandled: $*" >&2
exit 99
SHIM
  cat > "$T/bin/vm-start-stub" <<'SHIM'
#!/usr/bin/env bash
echo "vm-start $*" >> "$SHIM_LOG"
[[ -z "${FAKE_VMSTART_FAIL:-}" ]]
SHIM
  cat > "$T/bin/bridge" <<'SHIM'
#!/usr/bin/env bash
echo "bridge $*" >> "$SHIM_LOG"
if [[ "$1" == vlan && "$2" == show ]]; then printf 'port    vlan-id\n%s   1 PVID Egress Untagged\n' "$4"; fi
exit 0
SHIM
  chmod +x "$T/bin/virsh" "$T/bin/ip" "$T/bin/vm-start-stub" "$T/bin/bridge"
}

# --- net-guest-replug --------------------------------------------------------------------------

@test "a tap that fell off its bridge is put back; one line per NIC and the summary line" {
  link br-prov
  link vnet0
  link vnet1 br-prov
  guest web vnet0:br-prov
  guest db vnet1:br-prov
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"NIC web vnet0 br-prov replugged off the bridge (was none)"* ]]
  [[ "$output" == *"NIC db vnet1 br-prov ok"* ]]
  [ "${lines[-1]}" = "NET-REPLUG sch-001 checked=2 replugged=1 failed=0" ]
  [ "$(cat "$T/links/vnet0/master")" = "br-prov" ]
  grep -qx 'ip link set dev vnet0 master br-prov' "$SHIM_LOG"
}

@test "the VLAN port settings are restored once per replugged guest, through vm-start --vlans-only, and not for a guest that was fine" {
  link br-fab
  link vnet0
  link vnet1
  link vnet2 br-fab
  guest a vnet0:br-fab vnet1:br-fab
  guest b vnet2:br-fab
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(grep -c '^vm-start a --vlans-only$' "$SHIM_LOG")" -eq 1 ]
  [ "${lines[-1]}" = "NET-REPLUG sch-001 checked=3 replugged=2 failed=0" ]
  run ! grep -F 'vm-start b' "$SHIM_LOG"
}

@test "idempotent: the second run finds every NIC ok and touches nothing" {
  link br-prov
  link vnet0
  guest web vnet0:br-prov
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  : > "$SHIM_LOG"
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"NIC web vnet0 br-prov ok"* ]]
  [ "${lines[-1]}" = "NET-REPLUG sch-001 checked=1 replugged=0 failed=0" ]
  run ! grep -E '^(ip link set|vm-start)' "$SHIM_LOG"
}

@test "a tap that cannot be put back is failed, with the reason, and the exit is 1" {
  link br-prov
  link vnet0
  guest web vnet0:br-prov
  export FAKE_IP_FAIL=1
  run "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"NIC web vnet0 br-prov failed ip could not make it a port of br-prov"* ]]
  [ "${lines[-1]}" = "NET-REPLUG sch-001 checked=1 replugged=0 failed=1" ]
}

@test "a NIC with no tap, a tap that does not exist and a bridge that does not exist are failed, named" {
  link br-prov
  guest a -:br-prov
  guest b vnet9:br-prov
  link vnet5
  guest c vnet5:br-gone
  run "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"NIC a - br-prov failed the guest has no tap for this NIC"* ]]
  [[ "$output" == *"NIC b vnet9 br-prov failed no such tap device"* ]]
  [[ "$output" == *"NIC c vnet5 br-gone failed no such bridge"* ]]
  [ "${lines[-1]}" = "NET-REPLUG sch-001 checked=3 replugged=0 failed=3" ]
}

@test "a restore of the VLAN settings that fails turns the NIC into a failed one" {
  link br-fab
  link vnet0
  guest a vnet0:br-fab
  export FAKE_VMSTART_FAIL=1
  run "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"NIC a vnet0 br-fab failed off the bridge (was none); its VLAN port settings could not be restored"* ]]
  [ "${lines[-1]}" = "NET-REPLUG sch-001 checked=1 replugged=0 failed=1" ]
}

@test "a NIC that is not on a bridge (a user NIC) is not counted; no guest is a clean zero" {
  link br-prov
  link vnet0 br-prov
  guest web vnet0:br-prov tap1:default:network
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "NET-REPLUG sch-001 checked=1 replugged=0 failed=0" ]
  : > "$T/running"
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$output" = "NET-REPLUG sch-001 checked=0 replugged=0 failed=0" ]
}

@test "--check changes nothing and reports the NIC; an unknown argument is usage (2)" {
  link br-prov
  link vnet0
  guest web vnet0:br-prov
  run "$SCRIPT" --check
  [ "$status" -eq 1 ]
  [[ "$output" == *"(--check: not changed)"* ]]
  run ! grep -E '^(ip link set|vm-start)' "$SHIM_LOG"
  run "$SCRIPT" --force
  [ "$status" -eq 2 ]
}

@test "the script never touches a bridge, an address or a route" {
  run grep -nE 'ip (link (add|del)|addr|route)|nmcli|bridge vlan|link set dev "?\$bridge"? ' "$SCRIPT"
  [ "$status" -ne 0 ]
}

@test "allowlisted for the node profile and in the nix module; shellcheck clean and executable" {
  grep -qx 'net-guest-replug profile=node' "$ROOT/node-manager/bundle/allowlist"
  grep -qF 'net-guest-replug.source = mkScript "net-guest-replug"' "$ROOT/nix/modules/hps-ctrl-exec.nix"
  [ -x "$SCRIPT" ]
  run shellcheck -s bash -S style "$SCRIPT"
  [ "$status" -eq 0 ]
}

# --- vm-start --vlans-only ----------------------------------------------------------------------

@test "vm-start --vlans-only on a running guest applies the VLANs and records no stop order" {
  mkdir -p "$T/xml" "$T/order"
  guest a vnet0:br-fab
  cat > "$T/xml/a" <<'XML'
<domain><metadata><hps:vm xmlns:hps="urn:hps:vm"><hps:nic index="0" pvid="40" tagged="50,60"/></hps:vm></metadata>
<devices><interface type='bridge'><source bridge='br-fab'/><target dev='vnet0'/></interface></devices></domain>
XML
  export HPS_GUEST_ORDER_DIR="$T/order"
  run "$VMSTART" a --vlans-only
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "VM a vlans applied" ]
  grep -qx 'bridge vlan add dev vnet0 vid 40 pvid untagged' "$SHIM_LOG"
  grep -qx 'bridge vlan add dev vnet0 vid 50' "$SHIM_LOG"
  grep -qx 'bridge vlan add dev vnet0 vid 60' "$SHIM_LOG"
  [ -z "$(ls "$T/order")" ]
  run ! grep -F 'virsh -c qemu:///system start' "$SHIM_LOG"
}

@test "vm-start --vlans-only on a guest that is not running is refused (3) and starts nothing" {
  mkdir -p "$T/xml"
  guest a vnet0:br-fab
  : > "$T/running"
  run "$VMSTART" a --vlans-only
  [ "$status" -eq 3 ]
  [[ "$output" == *"--vlans-only is for a running guest"* ]]
  run ! grep -F 'virsh -c qemu:///system start' "$SHIM_LOG"
}

# --- check_guest_nics ---------------------------------------------------------------------------

@test "check_guest_nics: every NIC on its bridge is OK, one label per guest" {
  link br-prov
  link vnet0 br-prov
  link vnet1 br-prov
  guest web vnet0:br-prov
  guest db vnet1:br-prov
  run "$PLUG"
  [ "$status" -eq 0 ]
  [ "$output" = "GUEST_NICS OK - 2 NICs of 2 running guests are on their bridges | guests=2 nics=2 off=0 web_nic_off=0 db_nic_off=0" ]
}

@test "check_guest_nics: a NIC off its bridge is WARNING, names the guest, the tap, the bridge and the verb" {
  link br-prov
  link vnet0
  link vnet1 br-prov
  guest web vnet0:br-prov
  guest db vnet1:br-prov
  run "$PLUG"
  [ "$status" -eq 1 ]
  [ "$output" = "GUEST_NICS WARNING - 1 NIC off its bridge: web vnet0 br-prov; repair: hps-node net-replug sch-001 | guests=2 nics=2 off=1 web_nic_off=1 db_nic_off=0" ]
}

@test "check_guest_nics: several NICs of one guest give one label; a NIC with no tap is off; a user NIC is ignored" {
  link br-a
  link vnet0 br-a
  link vnet1
  guest g vnet0:br-a vnet1:br-a -:br-a x:y:network
  run "$PLUG"
  [ "$status" -eq 1 ]
  [[ "$output" == *"2 NICs off their bridge: g vnet1 br-a, g - br-a;"* ]]
  [[ "$output" == *"| guests=1 nics=3 off=2 g_nic_off=1" ]]
}

@test "check_guest_nics: no guest is OK; a failing virsh is UNKNOWN; options are refused; the file is a usage plugin" {
  run "$PLUG"
  [ "$status" -eq 0 ]
  [ "$output" = "GUEST_NICS OK - no running guest has a bridge NIC | guests=0 nics=0 off=0" ]
  printf '#!/bin/sh\necho "error: no connection" >&2\nexit 1\n' > "$T/bin/virsh"
  run "$PLUG"
  [ "$status" -eq 3 ]
  [ "$output" = "GUEST_NICS UNKNOWN - virsh list failed: error: no connection" ]
  run "$PLUG" -i 1
  [ "$status" -eq 3 ]
  [ -x "$PLUG" ]
  run shellcheck -s bash -S warning "$PLUG"
  [ "$status" -eq 0 ]
  grep -qxF '# @HPS_PATH@' "$PLUG"
}

@test "wiring: installed and named in checks.conf only where guests run (role_runs_guests)" {
  grep -qF 'role_runs_guests && plugs="$plugs check_vms check_guest_nics"' "$ROOT/node-manager/bundle/role"
  grep -qF "printf 'vms = check_vms\\nguest_nics = check_guest_nics\\n'" "$ROOT/node-manager/bundle/role"
  run grep -q 'guest_nics' "$ROOT/nix/modules/hps-monitor.nix"
  [ "$status" -ne 0 ]
}
