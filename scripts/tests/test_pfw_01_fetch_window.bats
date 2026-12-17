#!/usr/bin/env bats
#
# The pairing window of a netbooted host starts when the boot server has seen the host finish fetching its boot
# image (ADR 0002, amendment 2026-12-09), not when it issued the boot script:
#  - the boot script notes the boot (pair_fetch_at), clears the old window (pair_window_at) and opens nothing
#  - the end of the fetch (ce_pairing_window_start) writes pair_window_at and opens the dispatcher's listener once
#  - a host that never finishes the fetch has no window; a slow boot is not cut short by the time it took
#  - the approver counts the window from pair_window_at
#  - the iPXE script of a kernel and initrd boot tells the boot server the fetch ended, after the last initrd
#  - cmd=boot_fetched and cmd=node_bootstrap (the Debian hook) are the two ends of a fetch

bats_require_minimum_version 1.5.0

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/pfw-01.XXXXXX")"
  export CTRL_EXEC_DISPATCHER_CONF_DIR="$TEST_DIR/ced-conf"
  mkdir -p "$CTRL_EXEC_DISPATCHER_CONF_DIR"
  : > "$CTRL_EXEC_DISPATCHER_CONF_DIR/dispatcher.key"
  export TEST_DIR ROOT
  id() { if [[ "${1:-}" == -u ]]; then echo 0; else command id "$@"; fi; }
  export -f id
  export CTRL_EXEC_PAIRING_DIR="$TEST_DIR/pairing"
  mkdir -p "$CTRL_EXEC_PAIRING_DIR" "$TEST_DIR/reg"
  export CTRL_EXEC_PAIR_WINDOW=300
  export CTRL_EXEC_PAIR_CLOSE_DELAY=0
  export CE_LOG="$TEST_DIR/ced.log"
  export CTRL_EXEC_DISPATCHER="$TEST_DIR/fake-ced"
  printf '#!/usr/bin/env bash\necho "$*" >> "%s"\nexit 0\n' "$CE_LOG" > "$CTRL_EXEC_DISPATCHER"
  chmod +x "$CTRL_EXEC_DISPATCHER"
  hps_log() { echo "$*" >> "$TEST_DIR/hps.log"; }
  host_registry() {
    local f="$TEST_DIR/reg/$1/$3"
    case "$2" in
      get) [[ -f "$f" ]] && cat "$f" ;;
      set) mkdir -p "$TEST_DIR/reg/$1"; printf '%s\n' "$4" > "$f" ;;
      delete) rm -f "$f" ;;
    esac
  }
  list_cluster_hosts() { ls "$TEST_DIR/reg"; }
  host_fqdn() { printf '%s.lab.hps\n' "$(host_registry "$1" get HOSTNAME)"; }
  export -f hps_log host_registry list_cluster_hosts host_fqdn
  source "$ROOT/lib/functions.d/ctrl-exec-functions.sh"
  source "$ROOT/lib/functions.d/nixos-boot-functions.sh"
  MAC=525400000001
  CGI_URL="http://\${next-server}/cgi-bin/boot_manager.sh"
}

teardown() {
  rm -rf "$TEST_DIR"
}

# host <mac> [ip] [name]: a netbooted host that was issued a boot script
host() {
  host_registry "$1" set STATE NETWORK_BOOT
  host_registry "$1" set IP "${2:-10.0.0.50}"
  host_registry "$1" set HOSTNAME "${3:-node-50}"
  host_registry "$1" set last_boot_at "$(date +%s)"
}

request() {
  jq -n --arg ip "${2:-10.0.0.50}" --arg h "${3:-node-50.lab.hps}" '{id:"abc123", hostname:$h, source_ip:$ip}' \
    > "$CTRL_EXEC_PAIRING_DIR/${1:-abc123}.json"
}

starts() { grep -c '^pairing-mode start' "$CE_LOG" || true; }

@test "the boot script notes the boot, clears the old window and the pairing record, and opens no listener" {
  host "$MAC"
  host_registry "$MAC" set pair_window_at 1700000000
  host_registry "$MAC" set ctrl_exec_paired_at 1700000000
  host_registry "$MAC" set ctrl_exec_paired 1700000000
  nixos_pairing_boot_begin "$MAC"
  [[ "$(host_registry "$MAC" get pair_fetch_at)" =~ ^[0-9]+$ ]]
  [ -z "$(host_registry "$MAC" get pair_window_at)" ]
  [ -z "$(host_registry "$MAC" get ctrl_exec_paired_at)" ]
  [ -z "$(host_registry "$MAC" get ctrl_exec_paired)" ]
  [ ! -e "$CE_LOG" ]
}

@test "the end of the fetch starts the window: pair_window_at written, pair_fetch_at removed, listener opened for the window" {
  host "$MAC"
  nixos_pairing_boot_begin "$MAC"
  ce_pairing_window_start "$MAC"
  [[ "$(host_registry "$MAC" get pair_window_at)" =~ ^[0-9]+$ ]]
  [ -z "$(host_registry "$MAC" get pair_fetch_at)" ]
  grep -q '^pairing-mode start --timeout 300$' "$CE_LOG"
}

@test "a second end-of-fetch for the same boot starts nothing (the window is not extended)" {
  host "$MAC"
  nixos_pairing_boot_begin "$MAC"
  ce_pairing_window_start "$MAC"
  host_registry "$MAC" set pair_window_at 1700000000
  ce_pairing_window_start "$MAC"
  [ "$(host_registry "$MAC" get pair_window_at)" = 1700000000 ]
  [ "$(starts)" -eq 1 ]
  grep -q "no pairing window is waiting" "$TEST_DIR/hps.log"
}

@test "an end-of-fetch from a host that was handed no pairing boot script starts nothing" {
  host "$MAC"
  ce_pairing_window_start "$MAC"
  [ -z "$(host_registry "$MAC" get pair_window_at)" ]
  [ ! -e "$CE_LOG" ]
}

@test "a host that never finishes the fetch has no window: told to reboot, nothing approved, however fresh its boot script" {
  host "$MAC"
  nixos_pairing_boot_begin "$MAC"
  request
  rc=0
  ce_approve_pair_request "$MAC" abc123 || rc=$?
  [ "$rc" -eq 4 ]
  [ "$CE_PAIR_REASON" = outside_window ]
  ! grep -q '^approve' "$CE_LOG"
}

@test "a slow boot pairs: the boot script was 900 s ago, the fetch ended 20 s ago" {
  host "$MAC"
  host_registry "$MAC" set last_boot_at "$(( $(date +%s) - 900 ))"
  host_registry "$MAC" set pair_window_at "$(( $(date +%s) - 20 ))"
  request
  ce_approve_pair_request "$MAC" abc123
  [ "$CE_PAIR_REASON" = paired ]
  (( CE_PAIR_WINDOW_LEFT > 270 && CE_PAIR_WINDOW_LEFT <= 280 ))
}

@test "the window has the same length as before, counted from the end of the fetch: 400 s after it is outside" {
  host "$MAC"
  host_registry "$MAC" set pair_window_at "$(( $(date +%s) - 400 ))"
  request
  rc=0
  ce_approve_pair_request "$MAC" abc123 || rc=$?
  [ "$rc" -eq 4 ]
  [ "$CE_PAIR_REASON" = outside_window ]
}

@test "a second fetch by the same host starts a new window: the boot script ends the old one, the next end of fetch opens another" {
  host "$MAC"
  nixos_pairing_boot_begin "$MAC"
  ce_pairing_window_start "$MAC"
  host_registry "$MAC" set pair_window_at "$(( $(date +%s) - 100 ))"
  nixos_pairing_boot_begin "$MAC"
  request
  rc=0
  ce_approve_pair_request "$MAC" abc123 || rc=$?
  [ "$rc" -eq 4 ]
  ce_pairing_window_start "$MAC"
  [ "$(starts)" -eq 2 ]
  ce_approve_pair_request "$MAC" abc123
  [ "$CE_PAIR_REASON" = paired ]
}

@test "a host with a boot script and no end of fetch does not hold the listener open for others" {
  host 525400000001 10.0.0.51 n1
  host 525400000002 10.0.0.52 n2
  host_registry 525400000001 set pair_window_at "$(date +%s)"
  nixos_pairing_boot_begin 525400000002
  request a1 10.0.0.51 n1.lab.hps
  ce_approve_pair_request 525400000001 a1
  [ "$CE_PAIR_REASON" = paired ]
  grep -q '^pairing-mode stop' "$CE_LOG"
}

@test "a host whose fetch has ended and is unpaired holds the listener open" {
  host 525400000001 10.0.0.51 n1
  host 525400000002 10.0.0.52 n2
  host_registry 525400000001 set pair_window_at "$(date +%s)"
  host_registry 525400000002 set pair_window_at "$(date +%s)"
  request a1 10.0.0.51 n1.lab.hps
  ce_approve_pair_request 525400000001 a1
  ! grep -q '^pairing-mode stop' "$CE_LOG"
  grep -q 'pairing window kept open: 1 host' "$TEST_DIR/hps.log"
}

@test "an unusable pair_window_at is a refusal, not a window" {
  host "$MAC"
  host_registry "$MAC" set pair_window_at later
  request
  rc=0
  ce_approve_pair_request "$MAC" abc123 || rc=$?
  [ "$rc" -eq 1 ]
  host_registry "$MAC" set pair_window_at "$(( $(date +%s) + 600 ))"
  rc=0
  ce_approve_pair_request "$MAC" abc123 || rc=$?
  [ "$rc" -eq 1 ]
}

@test "ipxe_with_fetch_done puts the end-of-fetch request after the last initrd and before boot, and frees its image" {
  lines=$'kernel http://10.0.0.1/nixos/p/a/bzImage console=ttyS0\ninitrd http://10.0.0.1/nixos/firmware/fw.cpio\ninitrd http://10.0.0.1/nixos/p/a/initrd\nboot'
  run ipxe_with_fetch_done "$lines"
  [ "$status" -eq 0 ]
  # kernel, initrd and boot go to the failure label (ipxe_boot_guard, test_bfr_01_boot_failed_retries.bats); the fetch lines are as they were
  expected=$'kernel http://10.0.0.1/nixos/p/a/bzImage console=ttyS0 || goto bootfailed\ninitrd http://10.0.0.1/nixos/firmware/fw.cpio || goto bootfailed\ninitrd http://10.0.0.1/nixos/p/a/initrd || goto bootfailed\nimgfetch --name hpsfetched http://${next-server}/cgi-bin/boot_manager.sh?cmd=boot_fetched || echo HPS: the boot server was not told the fetch ended\nimgfree hpsfetched || echo\nboot || goto bootfailed\n:bootfailed'
  [ "${output%%$'\n'echo HPS: the boot failed*}" = "$expected" ]
}

@test "ipxe_with_fetch_done leaves lines that do not end in boot as they are (but for the failure guard), and logs it" {
  run ipxe_with_fetch_done $'kernel k\ninitrd i'
  [ "$status" -eq 0 ]
  [ "${output%%$'\n':bootfailed*}" = $'kernel k || goto bootfailed\ninitrd i || goto bootfailed' ]
  grep -q "do not end in boot" "$TEST_DIR/hps.log"
}

@test "the boot manager answers cmd=boot_fetched and cmd=node_bootstrap with the start of the window" {
  run grep -A3 'cmd" == "boot_fetched"' "$ROOT/http/cgi-bin/boot_manager.sh"
  [[ "$output" == *'ce_pairing_window_start "$mac"'* ]]
  run grep -A12 'cmd" == "node_bootstrap"' "$ROOT/http/cgi-bin/boot_manager.sh"
  [[ "$output" == *'ce_pairing_window_start "$mac"'* ]]
}

# The built-image first request (cmd=get_remote_functions) is the handler's call of ce_pairing_window_start "$mac":
# the wiring is read from the boot manager, the effect is run here.
@test "the first request of a built image (cmd=get_remote_functions) calls ce_pairing_window_start before it builds the bundle" {
  run grep -A16 'cmd" == "get_remote_functions"' "$ROOT/http/cgi-bin/boot_manager.sh"
  [[ "$output" == *'ce_pairing_window_start "$mac" || true'* ]]
  [[ "$output" == *'hps_get_remote_functions'* ]]
  [[ "${output%%ce_pairing_window_start*}" != *'hps_get_remote_functions'* ]]
}

@test "a built image's first request with pair_fetch_at pending opens the window: pair_window_at set, pair_fetch_at removed" {
  host "$MAC"
  nixos_pairing_boot_begin "$MAC"
  ce_pairing_window_start "$MAC" || true
  [[ "$(host_registry "$MAC" get pair_window_at)" =~ ^[0-9]+$ ]]
  [ -z "$(host_registry "$MAC" get pair_fetch_at)" ]
  [ "$(starts)" -eq 1 ]
}

@test "a built image's first request with nothing pending changes nothing" {
  host "$MAC"
  ce_pairing_window_start "$MAC" || true
  [ -z "$(host_registry "$MAC" get pair_window_at)" ]
  [ -z "$(host_registry "$MAC" get pair_fetch_at)" ]
  [ ! -e "$CE_LOG" ]
}

@test "a second request in the same boot does not move pair_window_at" {
  host "$MAC"
  nixos_pairing_boot_begin "$MAC"
  ce_pairing_window_start "$MAC" || true
  host_registry "$MAC" set pair_window_at 1700000000
  ce_pairing_window_start "$MAC" || true
  [ "$(host_registry "$MAC" get pair_window_at)" = 1700000000 ]
  [ "$(starts)" -eq 1 ]
}

@test "cmd=boot_fetched logs one line for every request, before it acts" {
  run grep -A3 'cmd" == "boot_fetched"' "$ROOT/http/cgi-bin/boot_manager.sh"
  [[ "$output" == *'hps_log info "[$mac] boot_fetched from ${REMOTE_ADDR:-?}"'* ]]
  [[ "${output%%ce_pairing_window_start*}" == *'boot_fetched from'* ]]
}

@test "the Debian boot script carries no end-of-fetch request (its squashfs comes after iPXE ends); the pairing functions do not open the listener" {
  run grep -c 'boot_fetched' "$ROOT/lib/functions.d/debian-boot-functions.sh"
  [ "$output" = 0 ]
  run grep -n 'ce_pairing_window_open' "$ROOT/lib/functions.d/nixos-boot-functions.sh" "$ROOT/lib/functions.d/alpine-boot-functions.sh" "$ROOT/lib/functions.d/debian-boot-functions.sh"
  [ "$status" -eq 1 ]
}
