#!/usr/bin/env bats
#
# The freeze of the IPS state (docs/STATE.md, "The freeze"), the boot manager: a node that boots while the state is
# frozen still boots (the iPXE init of a known host answers as always) and the boot records nothing of itself; a host
# the registry does not know is not registered and is answered with the freeze line; a REINSTALL is not started; the
# commands of the boot manager that write what a node tells the boot server are refused at once (503) before anything
# is written, and the commands that read still answer.

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/bsl4-15.XXXXXX")"
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  load p1_50_helpers
  export HPS_CONFIG_BASE="$TEST_DIR/cfg"
  mkdir -p "$HPS_CONFIG_BASE"
  # shellcheck source=/dev/null
  source "$ROOT/lib/hps-state.sh"
  # shellcheck source=/dev/null
  source "$ROOT/lib/functions.d/ipxe-menu-functions.sh"
  # shellcheck source=/dev/null
  source "$ROOT/lib/functions.d/host-functions.sh"
  # shellcheck source=/dev/null
  source "$ROOT/lib/functions.d/nixos-boot-functions.sh"
  # shellcheck source=/dev/null
  source "$ROOT/lib/functions.d/os-function-helpers.sh"
  # shellcheck source=/dev/null
  source "$ROOT/lib/functions.d/cgi-functions.sh"
  p1_50_stubs
  ipxe_configure_main_menu() { echo "MENU-SHOWN"; }
  ipxe_boot_installer() { echo "installer"; }
  ipxe_network_boot() { echo "network-boot"; }
  ipxe_boot_from_disk() { echo "disk-boot"; }
  export -f ipxe_configure_main_menu ipxe_boot_installer ipxe_network_boot ipxe_boot_from_disk
  p1_50_manifest pin1 audit
  printf 'pin1' > "$TEST_DIR/cluster/nixos_default_pin"
  printf '10.0.0.1' > "$TEST_DIR/cluster/network_dhcp_ip"
  printf 'since=1800000000\nby=tester\nreason=cutover\n' > "$HPS_CONFIG_BASE/FREEZE"
  FROZEN_RE='the state is frozen since 2027-01-15T08:00:00Z by tester (reason cutover)'
}

teardown() {
  rm -rf "$TEST_DIR"
}

@test "not frozen: a known host's boot records itself (the control)" {
  rm -f "$HPS_CONFIG_BASE/FREEZE"
  p1_50_host 52:54:00:aa:bb:02 STATE INSTALLED
  : > "$CALL_LOG"
  run ipxe_init_handler "52:54:00:aa:bb:02"
  [ "$status" -eq 0 ]
  [[ "$output" == *"disk-boot"* ]]
  grep -q 'set 52:54:00:aa:bb:02 last_boot_at' "$CALL_LOG"
}

@test "frozen: a known host still boots, and nothing of the boot is recorded" {
  local st want
  for st in INSTALLED:disk-boot NETWORK_BOOT:network-boot CONFIGURED:installer INSTALLING:installer UNCONFIGURED:MENU-SHOWN; do
    p1_50_host 52:54:00:aa:bb:02 STATE "${st%%:*}"
    : > "$CALL_LOG"
    run ipxe_init_handler "52:54:00:aa:bb:02"
    [ "$status" -eq 0 ] || { echo "${st%%:*}: $output"; false; }
    want=${st##*:}
    [[ "$output" == *"$want"* ]] || { echo "${st%%:*}: $output"; false; }
    [ ! -s "$CALL_LOG" ] || { echo "${st%%:*}: wrote: $(cat "$CALL_LOG")"; false; }
  done
}

@test "frozen: a held host gets its audit boot and the boot records nothing of itself" {
  p1_50_manifest pin1 audit
  p1_50_host 52:54:00:aa:bb:02 STATE HELD
  : > "$CALL_LOG"
  run ipxe_init_handler "52:54:00:aa:bb:02"
  [ "$status" -eq 0 ]
  [[ "$output" == *"/audit/bzImage"* ]]
  # the init handler writes nothing of the boot; the audit admission notes its slot (audit_started_at) through the
  # registry, which refuses while frozen, and the audit boot goes on (that write's failure is ignored by its caller)
  ! grep -qE 'last_boot_at|boot_mac_last|STATE' "$CALL_LOG"
}

@test "frozen: a host the registry does not know is not registered, and is answered with the freeze line" {
  run ipxe_init_handler "52:54:00:aa:bb:01"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAIL: refused: "*"$FROZEN_RE"*"hps-state thaw ends the freeze"* ]]
  [ ! -d "$TEST_DIR/hosts/525400aabb01" ]
  [ ! -s "$CALL_LOG" ]
}

@test "frozen: a REINSTALL is not started and writes nothing" {
  p1_50_host 52:54:00:aa:bb:02 STATE REINSTALL
  run ipxe_init_handler "52:54:00:aa:bb:02"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAIL: refused: "*"$FROZEN_RE"* ]]
  [ ! -s "$CALL_LOG" ]
  [ "$(cat "$TEST_DIR/hosts/525400aabb02/STATE")" == REINSTALL ]
}

@test "frozen: the boot manager commands that write are refused (503, the freeze line) and the reads go on" {
  local c
  for c in set_status config_host host_allocate_networks host_audit node_audit host_init_result boot_failed; do
    run cgi_frozen_refuse "$c" 52:54:00:aa:bb:02
    [ "$status" -eq 1 ] || { echo "$c: $status $output"; false; }
    [[ "$output" == *"FAIL: refused: "*"$FROZEN_RE"* ]] || { echo "$c: $output"; false; }
  done
  for c in determine_state init host_variable cluster_variable os_variable node_bundle node_packages get_remote_functions kickstart host_get_config log_message host_init_progress; do
    run cgi_frozen_refuse "$c" 52:54:00:aa:bb:02
    [ "$status" -eq 0 ] || { echo "$c: $status $output"; false; }
    [ -z "$output" ]
  done
  [ ! -s "$CALL_LOG" ]
}

@test "not frozen: the boot manager commands that write go ahead" {
  rm -f "$HPS_CONFIG_BASE/FREEZE"
  run cgi_frozen_refuse set_status 52:54:00:aa:bb:02
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}
