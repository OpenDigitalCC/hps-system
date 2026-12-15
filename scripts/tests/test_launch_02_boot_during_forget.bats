#!/usr/bin/env bats
#
# A boot request in the same second as hps-onboard forget (launch-layer fault): the host existed when the boot path
# checked, was forgotten, and the writes of last_boot_at and boot_mac_last would leave a bare registry entry (no STATE,
# no TYPE). The boot path must end with a complete new entry (HELD, or OFFERED with onboard_new_machines=offer).
# Real registry in a temp directory (as test_p3_601); the forget is shimmed into the hps_log call that follows the
# existence check.

bats_require_minimum_version 1.5.0

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/launch-02.XXXXXX")"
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
  M1=52:54:00:00:62:01
  # The forget: the log line that follows the existence check destroys the host, once, when the marker file exists.
  hps_log() {
    echo "$*" >> "$HPS_LOG"
    if [[ "$*" == "info Found config for $M1" && -f "$TEST_DIR/forget-now" ]]; then
      rm -f "$TEST_DIR/forget-now"
      host_registry "$M1" destroy
    fi
  }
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
  export REMOTE_ADDR=10.99.1.77
}

teardown() {
  rm -rf "$TEST_DIR"
}

@test "a boot that finds the host forgotten while it records leaves a complete HELD entry" {
  host_initialise_config "$M1" x86_64 HELD
  : > "$TEST_DIR/forget-now"
  run ipxe_init_handler "$M1"
  [ "$status" -eq 0 ]
  [ "$(host_registry "$M1" get STATE)" = "HELD" ]
  run host_registry "$M1" exists last_boot_at
  [ "$status" -eq 0 ]
  run host_registry "$M1" exists initialised_at
  [ "$status" -eq 0 ]
  grep -q "the host was forgotten while this boot was recorded" "$HPS_LOG"
}

@test "the same with onboard_new_machines=offer: the entry is OFFERED" {
  printf 'offer' > "$TEST_DIR/cfg/ck/onboard_new_machines"
  host_initialise_config "$M1" x86_64 OFFERED
  : > "$TEST_DIR/forget-now"
  run ipxe_init_handler "$M1"
  [ "$status" -eq 0 ]
  [ "$(host_registry "$M1" get STATE)" = "OFFERED" ]
  run host_registry "$M1" exists last_boot_at
  [ "$status" -eq 0 ]
  grep -q "the host was forgotten while this boot was recorded" "$HPS_LOG"
}

@test "a boot of a host that is not forgotten registers nothing again" {
  host_initialise_config "$M1" x86_64 HELD
  run ipxe_init_handler "$M1"
  [ "$status" -eq 0 ]
  [ "$(host_registry "$M1" get STATE)" = "HELD" ]
  run ! grep -q "forgotten while this boot" "$HPS_LOG"
}
