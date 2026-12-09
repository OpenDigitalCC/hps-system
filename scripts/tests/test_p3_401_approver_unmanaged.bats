#!/usr/bin/env bats
#
# Step 12 batch 3b, part B: ce_approve_pair_request approves a host registered by
# hand (STATE UNMANAGED) only inside the pairing window an operator opened with
# hps-onboard pair-open (host keys pair_open_at, pair_open_seconds), once, with the
# existing bindings unchanged (source address = registry IP, request name = the
# host's FQDN, not already paired). Without an open window the answer is refused,
# reason no_window, which the host-side script tells from the others. What every
# other STATE does is pinned in test_p3_400.

setup() {
  id() { if [[ "${1:-}" == -u ]]; then echo 0; else command id "$@"; fi; }
  export -f id
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-401.XXXXXX")"
  # the caller can read the dispatcher key (root with its capabilities): the dispatcher is called directly
  export CTRL_EXEC_DISPATCHER_CONF_DIR="$TEST_DIR/ced-conf"
  mkdir -p "$CTRL_EXEC_DISPATCHER_CONF_DIR"
  : > "$CTRL_EXEC_DISPATCHER_CONF_DIR/dispatcher.key"
  export CTRL_EXEC_PAIRING_DIR="$TEST_DIR/pairing"
  mkdir -p "$CTRL_EXEC_PAIRING_DIR"
  export CTRL_EXEC_PAIR_WINDOW=300
  export CTRL_EXEC_PAIR_CLOSE_DELAY=0
  export CE_LOG="$TEST_DIR/ced.log"
  export CTRL_EXEC_DISPATCHER="$TEST_DIR/fake-ced"
  cat > "$CTRL_EXEC_DISPATCHER" <<EOT
#!/usr/bin/env bash
echo "\$*" >> "$CE_LOG"
exit \${FAKE_CED_RC:-0}
EOT
  chmod +x "$CTRL_EXEC_DISPATCHER"

  export REG_FILE="$TEST_DIR/registry"
  : > "$REG_FILE"
  hps_log() { echo "$*" >> "$TEST_DIR/hps.log"; }
  hps_event() { echo "$*" >> "$TEST_DIR/events.log"; }
  host_registry() {
    local mac="$1" cmd="$2" key="${3:-}" value="${4:-}" line
    case "$cmd" in
      get)
        line=$(grep -F "${mac}|${key}=" "$REG_FILE" | tail -n1) || true
        [[ -n "$line" ]] || return 1
        printf '%s\n' "${line#*=}"
        ;;
      set) printf '%s|%s=%s\n' "$mac" "$key" "$value" >> "$REG_FILE" ;;
      delete) grep -vF "${mac}|${key}=" "$REG_FILE" > "$REG_FILE.n" || true; mv "$REG_FILE.n" "$REG_FILE" ;;
    esac
  }
  list_cluster_hosts() { cut -d'|' -f1 "$REG_FILE" | sort -u; }
  export -f hps_log hps_event host_registry list_cluster_hosts
  host_fqdn() {
    local h
    h=$(host_registry "$1" get HOSTNAME) || return 1
    printf '%s.lab.hps\n' "${h%%.*}"
  }
  export -f host_fqdn
  export TEST_DIR
  source "${BATS_TEST_DIRNAME}/../../lib/functions.d/ctrl-exec-functions.sh"
  MAC="52:54:00:11:22:33"
  OTHER="52:54:00:44:55:66"
}

teardown() {
  rm -rf "$TEST_DIR"
}

absent() { if "$@"; then return 1; fi; }

# a host registered by hand; the window opened <ago> seconds ago for <secs> seconds (none when ago is empty)
seed_bsl() {
  local ago="${1-}" secs="${2:-300}"
  host_registry "$MAC" set STATE UNMANAGED
  host_registry "$MAC" set TYPE BSL
  host_registry "$MAC" set IP "10.0.0.50"
  host_registry "$MAC" set HOSTNAME "bsl-50"
  if [[ -n "$ago" ]]; then
    host_registry "$MAC" set pair_open_at "$(( $(date +%s) - ago ))"
    host_registry "$MAC" set pair_open_seconds "$secs"
    host_registry "$MAC" set pair_open_by tester
  fi
}

seed_request() {
  jq -n '{id:"abc123", hostname:"bsl-50.lab.hps", ip:"10.0.0.50", source_ip:"10.0.0.50"}' \
    > "$CTRL_EXEC_PAIRING_DIR/abc123.json"
}

approve() {
  RC=0
  ce_approve_pair_request "$@" > /dev/null 2>&1 || RC=$?
}

@test "an UNMANAGED host is approved inside its hand-opened window, which is then used" {
  seed_bsl 60
  seed_request
  approve "$MAC" abc123
  [ "$RC" -eq 0 ]
  [ "$CE_PAIR_REASON" = paired ]
  grep -q "^approve abc123" "$CE_LOG"
  host_registry "$MAC" get ctrl_exec_paired_at > /dev/null
  host_registry "$MAC" get pair_open_used_at > /dev/null
  absent host_registry "$MAC" get last_boot_at
  grep -q "^pairing-mode stop" "$CE_LOG"
}

@test "the window serves one pairing: a second request is refused with no_window" {
  seed_bsl 60
  seed_request
  approve "$MAC" abc123
  [ "$RC" -eq 0 ]
  : > "$CE_LOG"
  approve "$MAC" abc123
  [ "$RC" -eq 1 ]
  [ "$CE_PAIR_REASON" = no_window ]
  [[ "$CE_PAIR_DETAIL" == *"used by an earlier pairing"* ]]
  absent grep -q "^approve" "$CE_LOG"
}

@test "used and paired marks both stop a reuse: with only the paired mark it is refused as already paired" {
  seed_bsl 60
  seed_request
  host_registry "$MAC" set ctrl_exec_paired_at "$(date +%s)"
  approve "$MAC" abc123
  [ "$RC" -eq 1 ]
  [[ "$CE_PAIR_DETAIL" == *"already paired"* ]]
  absent grep -q "^approve" "$CE_LOG"
}

@test "no window ever opened: 1, reason no_window, nothing approved, even with a fresh pairing window of the netbooted kind" {
  seed_bsl
  host_registry "$MAC" set pair_window_at "$(( $(date +%s) - 10 ))"
  seed_request
  approve "$MAC" abc123
  [ "$RC" -eq 1 ]
  [ "$CE_PAIR_REASON" = no_window ]
  [[ "$CE_PAIR_DETAIL" == *"hps-onboard pair-open"* ]]
  absent grep -q "^approve" "$CE_LOG"
}

@test "a window that has ended: 1, no_window; never the reboot answer (4) and no reboot is counted" {
  seed_bsl 400 300
  seed_request
  approve "$MAC" abc123
  [ "$RC" -eq 1 ]
  [ "$CE_PAIR_REASON" = no_window ]
  [[ "$CE_PAIR_DETAIL" == *"ended"* ]]
  absent host_registry "$MAC" get pair_reboots
  absent host_registry "$MAC" get pair_failed_at
  absent grep -q "^approve" "$CE_LOG"
}

@test "the window's edge: open ten seconds before its end, over one second after it" {
  # ten seconds of margin: with one, a slow machine ran past the end before the approval and the test failed
  seed_bsl 290 300
  seed_request
  approve "$MAC" abc123
  [ "$RC" -eq 0 ]
  : > "$REG_FILE"
  seed_bsl 301 300
  approve "$MAC" abc123
  [ "$RC" -eq 1 ]
}

@test "an unusable window is refused: future start, no seconds, 0, 601, text" {
  local bad
  for bad in 0 601 abc; do
    : > "$REG_FILE"
    seed_bsl 10 "$bad"
    seed_request
    approve "$MAC" abc123
    [ "$RC" -eq 1 ]
    [ "$CE_PAIR_REASON" = no_window ]
  done
  : > "$REG_FILE"
  seed_bsl
  host_registry "$MAC" set pair_open_at "$(( $(date +%s) + 600 ))"
  host_registry "$MAC" set pair_open_seconds 300
  approve "$MAC" abc123
  [ "$RC" -eq 1 ]
  [ "$CE_PAIR_REASON" = no_window ]
  : > "$REG_FILE"
  seed_bsl
  host_registry "$MAC" set pair_open_at yesterday
  host_registry "$MAC" set pair_open_seconds 300
  approve "$MAC" abc123
  [ "$RC" -eq 1 ]
}

@test "the bindings hold inside an open window: source address, name, malformed reqid" {
  seed_bsl 60
  jq -n '{id:"abc123", hostname:"bsl-50.lab.hps", ip:"10.0.0.50", source_ip:"10.0.0.99"}' > "$CTRL_EXEC_PAIRING_DIR/abc123.json"
  approve "$MAC" abc123
  [ "$RC" -eq 1 ]
  [[ "$CE_PAIR_DETAIL" == *"source address"* ]]
  jq -n '{id:"abc123", hostname:"other.lab.hps", ip:"10.0.0.50", source_ip:"10.0.0.50"}' > "$CTRL_EXEC_PAIRING_DIR/abc123.json"
  approve "$MAC" abc123
  [ "$RC" -eq 1 ]
  [[ "$CE_PAIR_DETAIL" == *"hostname"* ]]
  approve "$MAC" "../x"
  [ "$RC" -eq 1 ]
  absent grep -q "^approve" "$CE_LOG"
  absent host_registry "$MAC" get pair_open_used_at
}

@test "an UNMANAGED host with no registered address is refused even inside a window" {
  seed_bsl 60
  : > "$REG_FILE.x"
  grep -v "|IP=" "$REG_FILE" > "$REG_FILE.n"
  mv "$REG_FILE.n" "$REG_FILE"
  seed_request
  approve "$MAC" abc123
  [ "$RC" -eq 1 ]
  [[ "$CE_PAIR_DETAIL" == *"no allocated IP"* ]]
}

@test "an open window with no reqid yet: 3, no_request, with the seconds left" {
  seed_bsl 100 300
  approve "$MAC" ""
  [ "$RC" -eq 3 ]
  [ "$CE_PAIR_REASON" = no_request ]
  [ "$CE_PAIR_WINDOW_LEFT" -gt 150 ]
  [ "$CE_PAIR_WINDOW_LEFT" -le 200 ]
}

@test "an open window and a reqid the dispatcher does not hold: 3, unknown_request" {
  seed_bsl 100
  approve "$MAC" abc999
  [ "$RC" -eq 3 ]
  [ "$CE_PAIR_REASON" = unknown_request ]
}

@test "the window belongs to its host: another UNMANAGED host with no window is not approved" {
  seed_bsl 60
  host_registry "$OTHER" set STATE UNMANAGED
  host_registry "$OTHER" set IP 10.0.0.50
  host_registry "$OTHER" set HOSTNAME bsl-50
  seed_request
  approve "$OTHER" abc123
  [ "$RC" -eq 1 ]
  [ "$CE_PAIR_REASON" = no_window ]
}

@test "the hand-opened keys mean nothing for any other STATE" {
  local st
  for st in INSTALLED CONFIGURED DISK_BOOT; do
    : > "$REG_FILE"
    seed_bsl 60
    host_registry "$MAC" set STATE "$st"
    seed_request
    approve "$MAC" abc123
    [ "$RC" -eq 1 ]
    [[ "$CE_PAIR_DETAIL" == *"not enrolment-eligible"* ]]
  done
  # a netbooted host past its boot window is not saved by an open hand window
  : > "$REG_FILE"
  seed_bsl 60
  host_registry "$MAC" set STATE NETWORK_BOOT
  host_registry "$MAC" set pair_window_at "$(( $(date +%s) - 400 ))"
  seed_request
  approve "$MAC" abc123
  [ "$RC" -eq 4 ]
  [ "$CE_PAIR_REASON" = outside_window ]
}

@test "the dispatcher's window stays open for a waiting UNMANAGED host when another host pairs" {
  seed_bsl 60
  # a netbooted host pairs while the hand window of the first is open
  host_registry "$OTHER" set STATE NETWORK_BOOT
  host_registry "$OTHER" set IP 10.0.0.51
  host_registry "$OTHER" set HOSTNAME node-51
  host_registry "$OTHER" set pair_window_at "$(( $(date +%s) - 10 ))"
  jq -n '{id:"def456", hostname:"node-51.lab.hps", ip:"10.0.0.51", source_ip:"10.0.0.51"}' > "$CTRL_EXEC_PAIRING_DIR/def456.json"
  approve "$OTHER" def456
  [ "$RC" -eq 0 ]
  absent grep -q "^pairing-mode stop" "$CE_LOG"
  grep -q "pairing window kept open: 1 host" "$TEST_DIR/hps.log"
}

@test "the window closes after the UNMANAGED host's own approval when nobody else waits" {
  seed_bsl 60
  seed_request
  approve "$MAC" abc123
  [ "$RC" -eq 0 ]
  grep -q "^pairing-mode stop" "$CE_LOG"
}

@test "_ce_hosts_awaiting_pairing lists an open unused hand window and not a used, ended or paired one" {
  seed_bsl 60 300
  run _ce_hosts_awaiting_pairing
  [ "$status" -eq 0 ]
  [[ "$output" == "$MAC "* ]]
  host_registry "$MAC" set pair_open_used_at "$(date +%s)"
  run _ce_hosts_awaiting_pairing
  [ -z "$output" ]
  : > "$REG_FILE"
  seed_bsl 400 300
  run _ce_hosts_awaiting_pairing
  [ -z "$output" ]
  : > "$REG_FILE"
  seed_bsl 10 300
  host_registry "$MAC" set ctrl_exec_paired_at "$(date +%s)"
  run _ce_hosts_awaiting_pairing
  [ -z "$output" ]
}

@test "events: the approval is a paired event, a refusal for no window is a refused event" {
  seed_bsl 60
  seed_request
  approve "$MAC" abc123
  grep -q "notice pairing .* paired " "$TEST_DIR/events.log"
  : > "$TEST_DIR/events.log"
  approve "$MAC" abc123
  grep -q "warning pairing .* refused .*pairing window" "$TEST_DIR/events.log"
}
