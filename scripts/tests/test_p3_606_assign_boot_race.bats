#!/usr/bin/env bats
#
# A boot request that arrives while hps-onboard assign is part way (host_network_configure writes IP, NETMASK,
# HOSTNAME, TYPE and STATE one after another, about six seconds) is answered with a retry script, never a server error
# (17 December 2026, host 525400f19182). Real registry in a temp directory (as test_p3_604).

bats_require_minimum_version 1.5.0

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-606.XXXXXX")"
  export TEST_DIR
  export HPS_CONFIG_BASE="$TEST_DIR/cfg"
  export HPS_SYSTEM_REGISTRY="$TEST_DIR/cfg/system.db"
  export HPS_AUDIT_LOCK="$TEST_DIR/audit.lock"
  export LC_ALL=C
  HOSTS="$TEST_DIR/cfg/clusters/lab/hosts"
  export HOSTS
  mkdir -p "$HOSTS" "$TEST_DIR/cfg/ck" "$TEST_DIR/res"
  export HPS_LOG="$TEST_DIR/hps.log"
  : > "$HPS_LOG"
  hps_log() { echo "$*" >> "$HPS_LOG"; }
  hps_event() { :; }
  cgi_header_plain() { printf 'Content-Type: text/plain\n\n'; }
  cgi_fail() { cgi_header_plain; printf '%s' "$1"; }
  cgi_success() { cgi_header_plain; printf '%s' "$1"; }
  cgi_auto_fail() { cgi_header_plain; printf 'FAIL: %s\n' "$1"; }
  make_timestamp() { echo "2026-12-17 12:00:00 UTC"; }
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
  cluster_registry() { return 1; }
  list_cluster_hosts() { host_registry list_all; }
  ipxe_network_boot() { echo "network-boot $1"; }
  cgi_param() { return 1; }
  M1=52:54:00:00:65:01
  export REMOTE_ADDR=10.99.1.77
  unset HELD_ROUND
}

teardown() {
  rm -rf "$TEST_DIR"
}

got_retry() {
  [[ "$output" == "Content-Type: text/plain"$'\n\n#!ipxe\n'* ]] \
    && [[ "$output" == *$'\nsleep 5\n:retry\nchain --replace --autofree http://'*"/cgi-bin/boot_manager.sh?cmd=init&manufacturer="*" || goto failed"* ]] \
    && [[ "$output" == *"HPS: this machine is being assigned; asking again in 5 s"* ]]
}

@test "host_network_configure sets the marker while it writes and clears it when it ends" {
  host_registry "$M1" set TYPE TCH
  host_registry "$M1" set STATE HELD
  hps_get_config() {
    case "$1" in
      active_cluster) echo lab ;;
      cluster_hosts)  echo "$HOSTS" ;;
      *) return 1 ;;
    esac
  }
  cluster_registry() {
    case "$3" in
      network_dhcp_ip) echo 10.150.1.1 ;;
      network_cidr) echo 10.150.1.0/24 ;;
      network_static_start) echo 10.150.1.10 ;;
      network_static_end) echo 10.150.1.99 ;;
    esac
  }
  validate_ip_address() { return 0; }
  validate_hostname() { return 0; }
  cidr_to_netmask() { echo 255.255.255.0; }
  fqdn_join() { echo "$1.x"; }
  cluster_dns_domain() { echo x; }
  _find_available_ip() { echo 10.150.1.12; }
  _find_available_hostname() { echo tch-003; }
  # the marker is there when the last key is written
  host_post_config_hooks() { host_assign_in_progress "$M1" || return 9; }
  run host_network_configure "$M1"
  [ "$status" -eq 0 ]
  run grep -c "host_post_config_hooks failed" "$HPS_LOG"
  [ "$output" = 0 ]
  run host_registry "$M1" exists assign_started_at
  [ "$status" -ne 0 ]
  [ "$(host_registry "$M1" get STATE)" = CONFIGURED ]
  [ "$(host_registry "$M1" get IP)" = 10.150.1.12 ]
}

@test "a refusal that writes nothing leaves no marker" {
  host_registry "$M1" set TYPE TCH
  cluster_registry() { return 1; }
  run host_network_configure "$M1"
  [ "$status" -eq 1 ]
  run host_registry "$M1" exists assign_started_at
  [ "$status" -ne 0 ]
}

@test "the marker is cleared when the configuration fails, and the failure is returned" {
  _host_network_configure() { host_assign_begin "$1"; host_assign_in_progress "$1" || return 9; return 1; }
  host_registry "$M1" set TYPE TCH
  run host_network_configure "$M1"
  [ "$status" -eq 1 ]
  run host_registry "$M1" exists assign_started_at
  [ "$status" -ne 0 ]
}

@test "the marker is cleared when the configuration fails under set -e" {
  host_registry "$M1" set TYPE TCH
  cat > "$TEST_DIR/hook.sh" <<EOF
set -euo pipefail
_host_network_configure() { host_assign_begin "$M1"; false; return 3; }
host_network_configure "$M1" || echo "rc=\$?"
EOF
  run bash -c "source '$ROOT/lib/hps-registry.sh'; source '$ROOT/lib/functions.d/network-functions.sh'; source '$ROOT/lib/functions.d/host-functions.sh'; source '$TEST_DIR/hook.sh'"
  [[ "$output" == *"rc=3"* ]]
  run host_registry "$M1" exists assign_started_at
  [ "$status" -ne 0 ]
}

@test "a marker older than 120 s is ignored; a younger one counts" {
  host_registry "$M1" set TYPE TCH
  host_registry "$M1" set assign_started_at "$(( $(date +%s) - 121 ))"
  run host_assign_in_progress "$M1"
  [ "$status" -ne 0 ]
  host_registry "$M1" set assign_started_at "$(( $(date +%s) - 20 ))"
  run host_assign_in_progress "$M1"
  [ "$status" -eq 0 ]
  host_registry "$M1" set assign_started_at "not a number"
  run host_assign_in_progress "$M1"
  [ "$status" -ne 0 ]
}

@test "init during an assignment answers the retry script and logs one warning naming the host" {
  host_registry "$M1" set STATE HELD
  host_registry "$M1" set TYPE TCH
  host_assign_begin "$M1"
  run ipxe_init_handler "$M1"
  [ "$status" -eq 0 ]
  got_retry
  [[ "$output" != *"held=1"* ]]
  [ "$(grep -c "^warn \[$M1\] boot request while the host is being assigned" "$HPS_LOG")" -eq 1 ]
  [ "$(host_registry "$M1" get STATE)" = HELD ]
  run host_registry "$M1" exists last_boot_at
  [ "$status" -ne 0 ]
}

@test "init with a stale marker answers as before" {
  host_registry "$M1" set STATE NETWORK_BOOT
  host_registry "$M1" set assign_started_at "$(( $(date +%s) - 300 ))"
  run ipxe_init_handler "$M1"
  [ "$output" = "network-boot $M1" ]
}

@test "init after the assignment answers as before" {
  host_registry "$M1" set STATE HELD
  host_registry "$M1" set TYPE TCH
  host_assign_begin "$M1"
  host_assign_end "$M1"
  host_registry "$M1" set STATE NETWORK_BOOT
  run ipxe_init_handler "$M1"
  [ "$output" = "network-boot $M1" ]
  run grep -c "being assigned" "$HPS_LOG"
  [ "$output" = 0 ]
}

@test "an init request that ended with no header is answered with a retry in 10 s and a warning" {
  unset CGI_HEADER_SENT
  run ipxe_init_unanswered "$M1"
  [ "$status" -eq 0 ]
  [[ "$output" == "Content-Type: text/plain"$'\n\n#!ipxe\n'* ]]
  [[ "$output" == *$'\nsleep 10\n:retry\nchain --replace --autofree http://'*"/cgi-bin/boot_manager.sh?cmd=init&manufacturer="*" || goto failed"* ]]
  [[ "$output" == *"asking again in 10 s"* ]]
  grep -q "^warn \[$M1\] the init request ended without an answer" "$HPS_LOG"
}

@test "an init request that answered is left alone, and cgi_header_plain records the answer" {
  # shellcheck disable=SC1091
  source "$ROOT/lib/functions.d/cgi-functions.sh"
  unset CGI_HEADER_SENT
  cgi_header_plain > /dev/null
  [ "$CGI_HEADER_SENT" = 1 ]
  run ipxe_init_unanswered "$M1"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}

@test "the CGI answers a retry when the handler stops before any header (exit trap)" {
  cat > "$TEST_DIR/cgi-trap.sh" <<EOF
set -euo pipefail
source "$ROOT/lib/functions.d/cgi-functions.sh"
source "$ROOT/lib/functions.d/ipxe-menu-functions.sh"
hps_log() { echo "\$*" >> "$HPS_LOG"; }
boot_mac=$M1
ipxe_init_handler() { false; echo unreachable; }
trap 'if ipxe_init_unanswered "\$boot_mac"; then exit 0; fi' EXIT
ipxe_init_handler "\$boot_mac"
exit \$?
EOF
  run bash "$TEST_DIR/cgi-trap.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == "Content-Type: text/plain"$'\n\n#!ipxe\n'* ]]
  [[ "$output" != *unreachable* ]]
}

@test "the CGI keeps the status of a handler that answered (exit trap)" {
  cat > "$TEST_DIR/cgi-trap2.sh" <<EOF
set -euo pipefail
source "$ROOT/lib/functions.d/cgi-functions.sh"
source "$ROOT/lib/functions.d/ipxe-menu-functions.sh"
hps_log() { echo "\$*" >> "$HPS_LOG"; }
boot_mac=$M1
ipxe_init_handler() { cgi_header_plain; echo refused; return 1; }
trap 'if ipxe_init_unanswered "\$boot_mac"; then exit 0; fi' EXIT
ipxe_init_handler "\$boot_mac"
exit \$?
EOF
  run bash "$TEST_DIR/cgi-trap2.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *refused* ]]
  [[ "$output" != *"#!ipxe"* ]]
}
