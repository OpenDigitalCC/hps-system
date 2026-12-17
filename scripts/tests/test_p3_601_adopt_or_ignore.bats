#!/usr/bin/env bats
#
# Adopt or ignore, audit, then role (docs/OPERATOR.md "Adopt, audit, role"): what the boot server answers an unknown,
# an offered, an adopted and an ignored machine. Real registry in a temp directory (as test_p3_179); the audit image
# and the hold script are the real emitters. The cluster key onboard_new_machines decides: unset or audit is today's
# behaviour (pinned here), offer is the new one.

bats_require_minimum_version 1.5.0

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-601.XXXXXX")"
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
  hps_event() { local pri=$1 kind=$2 subject=$3 state=$4; shift 4; echo "EVENT pri=$pri kind=$kind subject=$subject state=$state $*" >> "$HPS_LOG"; }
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
  printf '{"kernel":"bzImage","initrd":"initrd","init":"/x/init","cmdline":"console=ttyS0","profile":"audit","pin":"pin1"}\n' \
    > "$TEST_DIR/res/nixos/pin1/audit/boot.json"
  printf '{"kernel":"bzImage","initrd":"initrd","init":"/x/init","cmdline":"console=ttyS0","profile":"node-base","pin":"pin1"}\n' \
    > "$TEST_DIR/res/nixos/pin1/node-base/boot.json"
  printf 'pin1' > "$TEST_DIR/cfg/ck/nixos_default_pin"
  printf '10.0.0.1' > "$TEST_DIR/cfg/ck/network_dhcp_ip"
  M1=52:54:00:00:61:01
  M2=52:54:00:00:61:02
  M3=52:54:00:00:61:03
  export REMOTE_ADDR=10.99.1.77
}

teardown() {
  rm -rf "$TEST_DIR"
}

offer_mode() { printf 'offer' > "$TEST_DIR/cfg/ck/onboard_new_machines"; }

got_audit() { [[ "$output" == *"/audit/bzImage"* ]]; }

# --- offer: a machine the registry does not know is offered, not audited ----------------------------------

@test "offer: an unknown MAC becomes OFFERED and is not audited" {
  offer_mode
  run ipxe_init_handler "$M1"
  [ "$status" -eq 0 ]
  [ "$(host_registry "$M1" get STATE)" = "OFFERED" ]
  ! got_audit
  [[ "$output" != *"kernel "* ]]
  run host_registry "$M1" exists audit
  [ "$status" -ne 0 ]
}

@test "offer: the offered machine is answered with the hold script that waits and asks again" {
  offer_mode
  run ipxe_init_handler "$M1"
  [[ "$output" == *"#!ipxe"* ]]
  [[ "$output" == *"HPS: $M1 is offered; waiting for the person to adopt or ignore it (retry in 30 s)"* ]]
  [[ "$output" == *$'\nsleep 30\n'* ]]
  [[ "$output" == *"chain --replace --autofree http://"*"cmd=init&held=1&manufacturer="*" || goto failed"* ]]
  [[ "$output" == *$'\n:retry\n'* ]]
  [[ "$output" == *"goto retry"* ]]
}

@test "offer: the hold script has no exit, so a chain that returns success does not leave to the firmware shell" {
  offer_mode
  run ipxe_init_handler "$M1"
  [[ "$output" != *$'\nexit'* ]]
  [[ "$output" == *$'|| goto failed\necho HPS: the IPS answer ended without a boot\n:failed\n'* ]]
  [[ "$output" == *$'asking the IPS again in 30 s\nsleep 30\ngoto retry'* ]]
}

@test "offer: the retry interval is hold_retry_seconds" {
  offer_mode
  printf '45' > "$TEST_DIR/cfg/ck/hold_retry_seconds"
  run ipxe_init_handler "$M1"
  [[ "$output" == *"(retry in 45 s)"* ]]
  [[ "$output" == *$'\nsleep 45\n'* ]]
}

@test "offer: what is known without an audit is recorded; one event line at the first request only" {
  offer_mode
  run ipxe_init_handler "$M1"
  [ "$(host_registry "$M1" get offer_ip)" = "10.99.1.77" ]
  [ "$(host_registry "$M1" get offer_count)" = "1" ]
  run host_registry "$M1" exists initialised_at
  [ "$status" -eq 0 ]
  run host_registry "$M1" exists last_boot_at
  [ "$status" -eq 0 ]
  run ipxe_init_handler "$M1"
  run ipxe_init_handler "$M1"
  [ "$(host_registry "$M1" get offer_count)" = "3" ]
  [ "$(grep -c "EVENT pri=notice kind=node subject=$M1 state=offered" "$HPS_LOG")" -eq 1 ]
  grep -q "hps-onboard adopt $M1 or hps-onboard ignore $M1" "$HPS_LOG"
}

@test "offer: a boot request that carries SMBIOS text records it, cleaned" {
  offer_mode
  cgi_param() {
    case "$2" in
      manufacturer) printf 'ACME;`id`$(x)' ;;
      product) printf 'Box 1' ;;
      serial) printf 'SN123' ;;
      *) return 1 ;;
    esac
  }
  run ipxe_init_handler "$M1"
  [ "$(host_registry "$M1" get offer_vendor)" = "ACMEidx" ]
  [ "$(host_registry "$M1" get offer_product)" = "Box 1" ]
  [ "$(host_registry "$M1" get offer_serial)" = "SN123" ]
}

@test "offer: two machines are two records, each offered" {
  offer_mode
  run ipxe_init_handler "$M1"
  run ipxe_init_handler "$M2"
  [ "$(host_registry "$M1" get STATE)" = "OFFERED" ]
  [ "$(host_registry "$M2" get STATE)" = "OFFERED" ]
}

# --- today's behaviour, pinned -----------------------------------------------------------------------------

@test "key unset: an unknown MAC is HELD and gets the audit image at once (today's answer)" {
  run ipxe_init_handler "$M1"
  [ "$status" -eq 0 ]
  [ "$(host_registry "$M1" get STATE)" = "HELD" ]
  got_audit
  [[ "$output" == *"kernel http://10.0.0.1/nixos/pin1/audit/bzImage "* ]]
  [[ "$output" == *"hps.profile=audit"* ]]
  run host_registry "$M1" exists offer_count
  [ "$status" -ne 0 ]
  ! grep -q 'state=offered' "$HPS_LOG"
}

@test "key audit: the same as unset" {
  printf 'audit' > "$TEST_DIR/cfg/ck/onboard_new_machines"
  run ipxe_init_handler "$M1"
  [ "$(host_registry "$M1" get STATE)" = "HELD" ]
  got_audit
}

@test "key with a value that is neither: audit" {
  printf 'whatever' > "$TEST_DIR/cfg/ck/onboard_new_machines"
  run ipxe_onboard_mode
  [ "$output" = "audit" ]
}

@test "key offer written as a JSON string is offer" {
  printf '"offer"' > "$TEST_DIR/cfg/ck/onboard_new_machines"
  run ipxe_onboard_mode
  [ "$output" = "offer" ]
}

@test "a held host with its audit stored is still given the hold script that says held" {
  host_registry "$M1" set STATE HELD
  host_registry "$M1" set audit '{"schema":"hps-audit/1"}'
  run ipxe_init_handler "$M1"
  [[ "$output" == *"HPS: $M1 is held; waiting for a role (retry in 30 s)"* ]]
}

# --- adopt: the machine goes to the audit path ---------------------------------------------------------------

@test "adopt (STATE HELD) leads to the audit answer on the next request" {
  offer_mode
  run ipxe_init_handler "$M1"
  ! got_audit
  host_registry "$M1" set STATE HELD
  run ipxe_init_handler "$M1"
  got_audit
}

@test "two adopted machines are admitted to audits together, up to audit_max_concurrent; nothing else serialises them" {
  offer_mode
  for m in "$M1" "$M2" "$M3"; do
    run ipxe_init_handler "$m"
  done
  host_registry "$M1" set STATE HELD
  host_registry "$M2" set STATE HELD
  run ipxe_init_handler "$M1"
  got_audit
  run ipxe_init_handler "$M2"
  got_audit
  # a machine still offered is not counted as auditing, and not audited
  run ipxe_init_handler "$M3"
  ! got_audit
  host_registry "$M3" set STATE HELD
  run ipxe_init_handler "$M3"
  [[ "$output" == *"waiting for an audit slot (2 running"* ]]
}

@test "with audit_max_concurrent 0 every adopted machine audits at once" {
  offer_mode
  printf '0' > "$TEST_DIR/cfg/ck/audit_max_concurrent"
  for m in "$M1" "$M2" "$M3"; do
    run ipxe_init_handler "$m"
    host_registry "$m" set STATE HELD
  done
  for m in "$M1" "$M2" "$M3"; do
    run ipxe_init_handler "$m"
    got_audit
  done
}

# --- ignore: the way back to its own disk -------------------------------------------------------------------

@test "ignored: every request is answered with the way back to the machine's own disk" {
  offer_mode
  run ipxe_init_handler "$M1"
  host_registry "$M1" set STATE IGNORED
  for i in 1 2 3; do
    run ipxe_init_handler "$M1"
    [ "$status" -eq 0 ]
    [[ "$output" == *"echo Handing back to the firmware to boot from disk"* ]]
    [[ "$output" == *$'\nsleep 5\niseq ${platform} efi && exit 1 ||\nexit'* ]]
    ! got_audit
    [[ "$output" != *"kernel "* ]]
  done
  [ "$(host_registry "$M1" get STATE)" = "IGNORED" ]
}

@test "ignored: the answer is the one a disk host gets, apart from the header's log call-back" {
  host_registry "$M2" set STATE UNMANAGED
  run ipxe_init_handler "$M2"
  disk_tail="${output#*Handing back}"
  host_registry "$M1" set STATE IGNORED
  run ipxe_init_handler "$M1"
  [[ "${output#*Handing back}" == "$disk_tail" ]]
  [[ "$output" != *"imgfetch --name log"* ]]
}

@test "ignored: nothing is recorded or audited by a request" {
  host_registry "$M1" set STATE IGNORED
  run ipxe_init_handler "$M1"
  run host_registry "$M1" exists last_boot_at
  [ "$status" -ne 0 ]
  run host_registry "$M1" exists audit_started_at
  [ "$status" -ne 0 ]
  run host_registry "$M1" exists audit
  [ "$status" -ne 0 ]
}

@test "ignored: one log line a day at most" {
  host_registry "$M1" set STATE IGNORED
  run ipxe_init_handler "$M1"
  run ipxe_init_handler "$M1"
  run ipxe_init_handler "$M1"
  [ "$(grep -c "\[$M1\] ignored: sent back to its own disk" "$HPS_LOG")" -eq 1 ]
  host_registry "$M1" set ignore_log_day 2000-01-01
  run ipxe_init_handler "$M1"
  [ "$(grep -c "\[$M1\] ignored: sent back to its own disk" "$HPS_LOG")" -eq 2 ]
  [ "$(host_registry "$M1" get ignore_log_day)" = "$(date -u +%Y-%m-%d)" ]
}

@test "unignore (STATE OFFERED) is answered with the offered hold script again" {
  offer_mode
  run ipxe_init_handler "$M1"
  host_registry "$M1" set STATE IGNORED
  run ipxe_init_handler "$M1"
  host_registry "$M1" set STATE OFFERED
  run ipxe_init_handler "$M1"
  [[ "$output" == *"is offered; waiting for the person to adopt or ignore it"* ]]
}

@test "ignored machines are ignored whatever the cluster key says" {
  host_registry "$M1" set STATE IGNORED
  run ipxe_init_handler "$M1"
  [[ "$output" == *"Handing back to the firmware"* ]]
  offer_mode
  run ipxe_init_handler "$M1"
  [[ "$output" == *"Handing back to the firmware"* ]]
}

@test "other states are unchanged: UNCONFIGURED menu, NETWORK_BOOT role boot" {
  ipxe_configure_main_menu() { echo "MENU-SHOWN"; }
  host_registry "$M1" set STATE UNCONFIGURED
  run ipxe_init_handler "$M1"
  [[ "$output" == *"MENU-SHOWN"* ]]
  host_registry "$M2" set STATE NETWORK_BOOT
  run ipxe_init_handler "$M2"
  [[ "$output" == *"network-boot"* ]]
}

