#!/usr/bin/env bats
#
# A boot that follows a hold loop starts from fresh firmware (15 and 16 December 2026: after about 24 hold rounds the
# 1.5 GB audit initrd failed with EFI_OUT_OF_RESOURCES). The hold script asks with held=1; when the answer is no
# longer a hold, the boot manager answers `reboot`, and the request after the restart (no held=1) gets the boot at
# once. Real registry in a temp directory (as test_p3_601).

bats_require_minimum_version 1.5.0

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-604.XXXXXX")"
  export TEST_DIR
  export HPS_CONFIG_BASE="$TEST_DIR/cfg"
  export HPS_SYSTEM_REGISTRY="$TEST_DIR/cfg/system.db"
  export HPS_AUDIT_LOCK="$TEST_DIR/audit.lock"
  export LC_ALL=C
  HOSTS="$TEST_DIR/cfg/clusters/lab/hosts"
  export HOSTS
  mkdir -p "$HOSTS" "$TEST_DIR/cfg/ck" "$TEST_DIR/res/nixos/pin1/audit" "$TEST_DIR/res/nixos/pin1/node-base"
  export HPS_LOG="$TEST_DIR/hps.log"
  : > "$HPS_LOG"
  hps_log() { echo "$*" >> "$HPS_LOG"; }
  hps_event() { :; }
  cgi_header_plain() { printf 'Content-Type: text/plain\n\n'; }
  cgi_fail() { cgi_header_plain; printf '%s' "$1"; }
  cgi_success() { cgi_header_plain; printf '%s' "$1"; }
  cgi_auto_fail() { cgi_header_plain; printf 'FAIL: %s\n' "$1"; }
  make_timestamp() { echo "2026-12-15 12:00:00 UTC"; }
  hps_get_config() {
    case "$1" in
      active_cluster) echo lab ;;
      cluster_hosts)  echo "$HOSTS" ;;
      config_base)    echo "$TEST_DIR/cfg" ;;
      resources)      echo "$TEST_DIR/res" ;;
      *) return 1 ;;
    esac
  }
  export -f hps_log hps_event cgi_header_plain cgi_fail cgi_success cgi_auto_fail make_timestamp hps_get_config
  # shellcheck disable=SC1091
  source "$ROOT/lib/hps-registry.sh"
  # shellcheck disable=SC1091
  source "$ROOT/lib/functions.d/network-functions.sh"
  # shellcheck disable=SC1091
  source "$ROOT/lib/functions.d/host-functions.sh"
  # shellcheck disable=SC1091
  source "$ROOT/lib/functions.d/ipxe-menu-functions.sh"
  # shellcheck disable=SC1091
  source "$ROOT/lib/functions.d/nixos-boot-functions.sh"
  cluster_registry() {
    [[ "$2" == get && -f "$TEST_DIR/cfg/ck/$3" ]] || return 1
    cat "$TEST_DIR/cfg/ck/$3"
  }
  list_cluster_hosts() { host_registry list_all; }
  nixos_pairing_boot_begin() { :; }
  ipxe_network_boot() { echo "network-boot $1"; }
  # the query string of the request: held=1 when HELD_ROUND is 1 (what the hold script's chain adds)
  cgi_param() {
    [[ "$1" == get && "$2" == held && "${HELD_ROUND:-}" == 1 ]] || return 1
    echo 1
  }
  printf '{"kernel":"bzImage","initrd":"initrd","init":"/x/init","cmdline":"console=ttyS0","profile":"audit","pin":"pin1"}\n' \
    > "$TEST_DIR/res/nixos/pin1/audit/boot.json"
  printf '{"kernel":"bzImage","initrd":"initrd","init":"/x/init","cmdline":"console=ttyS0","profile":"node-base","pin":"pin1"}\n' \
    > "$TEST_DIR/res/nixos/pin1/node-base/boot.json"
  printf 'pin1' > "$TEST_DIR/cfg/ck/nixos_default_pin"
  printf '10.0.0.1' > "$TEST_DIR/cfg/ck/network_dhcp_ip"
  printf 'offer' > "$TEST_DIR/cfg/ck/onboard_new_machines"
  M1=52:54:00:00:64:01
  M2=52:54:00:00:64:02
  M3=52:54:00:00:64:03
  export REMOTE_ADDR=10.99.1.77
  unset HELD_ROUND
}

teardown() {
  rm -rf "$TEST_DIR"
}

got_audit() { [[ "$output" == *"/audit/bzImage"* ]]; }
got_reboot() { [[ "$output" == *$'\nreboot\n'* ]]; }
got_hold() { [[ "$output" == *"goto retry"* && "$output" != *$'\nreboot\n'* ]]; }

@test "the first request of an adopted machine gets the audit boot at once, with no reboot" {
  host_registry "$M1" set STATE HELD
  run ipxe_init_handler "$M1"
  [ "$status" -eq 0 ]
  got_audit
  [[ "$output" != *"starts from fresh firmware"* ]]
}

@test "the hold script asks with held=1 and frees the image of each round" {
  run ipxe_init_handler "$M1"
  [[ "$output" == *"chain --replace --autofree http://"*"/cgi-bin/boot_manager.sh?cmd=init&held=1&manufacturer="*" || goto failed"* ]]
}

@test "an offered machine that is still offered keeps holding, round after round" {
  run ipxe_init_handler "$M1"
  got_hold
  export HELD_ROUND=1
  run ipxe_init_handler "$M1"
  got_hold
  run ipxe_init_handler "$M1"
  got_hold
  [ "$(host_registry "$M1" get STATE)" = "OFFERED" ]
}

@test "a holding machine that has been adopted is told to reboot, not given the audit boot" {
  run ipxe_init_handler "$M1"
  export HELD_ROUND=1
  run ipxe_init_handler "$M1"
  got_hold
  host_registry "$M1" set STATE HELD
  run ipxe_init_handler "$M1"
  [ "$status" -eq 0 ]
  got_reboot
  ! got_audit
  [[ "$output" != *"kernel "* ]]
  [[ "$output" != *"initrd "* ]]
  [[ "$output" != *"goto retry"* ]]
}

@test "the request after the reboot (no held=1) gets the audit boot at once" {
  run ipxe_init_handler "$M1"
  export HELD_ROUND=1
  host_registry "$M1" set STATE HELD
  run ipxe_init_handler "$M1"
  got_reboot
  unset HELD_ROUND
  run ipxe_init_handler "$M1"
  got_audit
  [[ "$output" != *"starts from fresh firmware"* ]]
}

@test "the reboot answer never exits; if reboot returns it asks for the boot without held=1" {
  run ipxe_init_handler "$M1"
  export HELD_ROUND=1
  host_registry "$M1" set STATE HELD
  run ipxe_init_handler "$M1"
  [[ "$output" != *$'\nexit'* ]]
  [[ "$output" == *$'\nreboot\necho HPS: the restart failed; asking the IPS to boot\nchain --replace --autofree http://'*"/cgi-bin/boot_manager.sh?cmd=init" ]]
  [[ "$output" != *"held=1"* ]]
}

@test "an assigned holding machine (NETWORK_BOOT) is told to reboot, then boots its role" {
  host_registry "$M1" set STATE HELD
  host_registry "$M1" set audit '{"schema":"hps-audit/1"}'
  export HELD_ROUND=1
  run ipxe_init_handler "$M1"
  got_hold
  host_registry "$M1" set STATE NETWORK_BOOT
  run ipxe_init_handler "$M1"
  got_reboot
  [[ "$output" != *"network-boot"* ]]
  unset HELD_ROUND
  run ipxe_init_handler "$M1"
  [ "$output" = "network-boot $M1" ]
}

@test "a holding machine with its audit stored that is still held keeps holding" {
  host_registry "$M1" set STATE HELD
  host_registry "$M1" set audit '{"schema":"hps-audit/1"}'
  export HELD_ROUND=1
  run ipxe_init_handler "$M1"
  got_hold
  [[ "$output" == *"is held; waiting for a role"* ]]
}

@test "a layer host that is added and not deployed yet keeps holding; its deploy boot brings the reboot, then the boot" {
  host_registry "$M1" set STATE UNMANAGED
  host_registry "$M1" set TYPE BSL
  host_registry "$M1" set deploy_pending true
  export HELD_ROUND=1
  run ipxe_init_handler "$M1"
  got_hold
  [[ "$output" == *"not deployed yet"* ]]
  run ipxe_init_handler "$M1"
  got_hold
  host_registry "$M1" set RESCUE true
  run ipxe_init_handler "$M1"
  got_reboot
  unset HELD_ROUND
  run ipxe_init_handler "$M1"
  [ "$output" = "network-boot $M1" ]
}

@test "a holding machine in rescue mode is told to reboot first" {
  host_registry "$M1" set STATE HELD
  host_registry "$M1" set audit '{"schema":"hps-audit/1"}'
  host_registry "$M1" set RESCUE true
  export HELD_ROUND=1
  run ipxe_init_handler "$M1"
  got_reboot
  [[ "$output" != *"network-boot"* ]]
}

@test "a holding machine that is ignored is handed back to its disk at once, without a reboot" {
  run ipxe_init_handler "$M1"
  host_registry "$M1" set STATE IGNORED
  export HELD_ROUND=1
  run ipxe_init_handler "$M1"
  [[ "$output" == *"iseq \${platform} efi && exit 1 ||"* ]]
  [[ "$output" != *$'\nreboot\n'* ]]
}

@test "a holding machine that waited for an audit slot is told to reboot when the slot comes; the request after gets the audit" {
  printf '1' > "$TEST_DIR/cfg/ck/audit_max_concurrent"
  run ipxe_init_handler "$M1"
  run ipxe_init_handler "$M2"
  host_registry "$M1" set STATE HELD
  host_registry "$M2" set STATE HELD
  run ipxe_init_handler "$M1"
  got_audit
  export HELD_ROUND=1
  run ipxe_init_handler "$M2"
  [[ "$output" == *"waiting for an audit slot (1 running"* ]]
  got_hold
  # the first machine's audit is stored: its slot is free
  host_registry "$M1" delete audit_started_at
  host_registry "$M1" set audit '{"schema":"hps-audit/1"}'
  run ipxe_init_handler "$M2"
  got_reboot
  ! got_audit
  unset HELD_ROUND
  run ipxe_init_handler "$M2"
  got_audit
}

@test "a hold round is logged as any boot request is, and sets neither adopted_at nor audit_started_at" {
  run ipxe_init_handler "$M1"
  export HELD_ROUND=1
  run ipxe_init_handler "$M1"
  [ "$(grep -c "\[$M1\] iPXE Initialisation requested" "$HPS_LOG")" -eq 2 ]
  run host_registry "$M1" exists last_boot_at
  [ "$status" -eq 0 ]
  run host_registry "$M1" exists audit_started_at
  [ "$status" -ne 0 ]
  run host_registry "$M1" exists adopted_at
  [ "$status" -ne 0 ]
}

@test "the reboot answer writes neither audit_started_at (state NETWORK_BOOT) nor changes last_boot_at semantics" {
  host_registry "$M1" set STATE NETWORK_BOOT
  host_registry "$M1" set assigned_at "2026-12-15 12:00:00 UTC"
  export HELD_ROUND=1
  run ipxe_init_handler "$M1"
  got_reboot
  run host_registry "$M1" exists audit_started_at
  [ "$status" -ne 0 ]
  [ "$(host_registry "$M1" get assigned_at)" = "2026-12-15 12:00:00 UTC" ]
  run host_registry "$M1" exists last_boot_at
  [ "$status" -eq 0 ]
}

@test "a chain that returns success with an empty answer keeps looping (no exit in the hold script)" {
  run ipxe_init_handler "$M1"
  [[ "$output" != *$'\nexit'* ]]
  [[ "$output" == *$'|| goto failed\necho HPS: the IPS answer ended without a boot\n:failed\n'* ]]
  [[ "$output" == *$'asking the IPS again in 30 s\nsleep 30\ngoto retry'* ]]
}

@test "a request without a cgi_param function (no query) is not a hold round" {
  unset -f cgi_param
  host_registry "$M1" set STATE HELD
  run ipxe_init_handler "$M1"
  got_audit
}
