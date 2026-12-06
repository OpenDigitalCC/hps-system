#!/usr/bin/env bats
#
# Fault of 2026-12-01: `hps-onboard pair-open` of a second host failed while the first host's window was
# open ("Stop it first with: ctrl-exec-dispatcher pairing-mode stop"), and that host was refused no_window
# for an hour. The dispatcher's pairing listener is one shared process that cannot be asked for its time
# or extended; a host's window is its own record. ce_pairing_window_ensure (the hook's pair-window) makes
# the listener last to the end of the longest window open: it starts it when it is off, leaves it when HPS
# noted that it lasts long enough, restarts it when it ends too soon or its end is not known, and does not
# restart while an approved pairing is being handed over. With two hand windows, the first pairing leaves
# the listener on and the second closes it. The dispatcher is a stand-in that keeps a real background
# process and a pidfile, as the real one does.

bats_require_minimum_version 1.5.0

setup() {
  id() { if [[ "${1:-}" == -u ]]; then echo "${FAKE_UID:-0}"; else command id "$@"; fi; }
  export -f id
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/rebuild-r2-pair.XXXXXX")"
  # the caller can read the dispatcher key (root with its capabilities): the dispatcher is called directly
  export CTRL_EXEC_DISPATCHER_CONF_DIR="$TEST_DIR/ced-conf"
  mkdir -p "$CTRL_EXEC_DISPATCHER_CONF_DIR"
  : > "$CTRL_EXEC_DISPATCHER_CONF_DIR/dispatcher.key"
  export CTRL_EXEC_PAIRING_DIR="$TEST_DIR/pairing"
  mkdir -p "$CTRL_EXEC_PAIRING_DIR"
  export CTRL_EXEC_PAIR_WINDOW=300
  export CTRL_EXEC_PAIR_CLOSE_DELAY=0
  export CTRL_EXEC_PAIR_RESTART_WAIT=2
  export CTRL_EXEC_PAIRING_PIDFILE="$TEST_DIR/pairing-mode.pid"
  export CTRL_EXEC_PAIRING_UNTIL_FILE="$TEST_DIR/hps-pairing-until"
  export CE_LOG="$TEST_DIR/ced.log"
  export CTRL_EXEC_DISPATCHER="$TEST_DIR/fake-ced"
  cat > "$CTRL_EXEC_DISPATCHER" <<'EOT'
#!/usr/bin/env bash
echo "$*" >> "$CE_LOG"
PIDF="$CTRL_EXEC_PAIRING_PIDFILE"
case "$1 ${2:-}" in
  "pairing-mode start")
    if [[ -f "$PIDF" ]] && kill -0 "$(cat "$PIDF")" 2> /dev/null; then
      echo "Pairing mode is already running in the background (PID $(cat "$PIDF"))." >&2
      echo "Stop it first with: ctrl-exec-dispatcher pairing-mode stop" >&2
      exit 1
    fi
    if [[ "${FAKE_START_RC:-0}" != 0 ]]; then exit "$FAKE_START_RC"; fi
    sleep 600 < /dev/null > /dev/null 2>&1 &
    echo $! > "$PIDF"
    echo "Pairing mode started in the background."
    exit 0 ;;
  "pairing-mode stop")
    if [[ -f "$PIDF" ]]; then kill "$(cat "$PIDF")" 2> /dev/null || true; rm -f "$PIDF"; fi
    exit "${FAKE_STOP_RC:-0}" ;;
esac
exit 0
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
  A="52:54:00:00:00:a1"
  B="52:54:00:00:00:b2"
}

teardown() {
  if [[ -f "$CTRL_EXEC_PAIRING_PIDFILE" ]]; then kill "$(cat "$CTRL_EXEC_PAIRING_PIDFILE")" 2> /dev/null || true; fi
  rm -rf "$TEST_DIR"
}

absent() { if "$@"; then return 1; fi; }

# a host registered by hand with its window opened <ago> seconds ago for <secs> seconds
hand_host() {
  local mac="$1" name="$2" ip="$3" ago="$4" secs="$5"
  host_registry "$mac" set STATE UNMANAGED
  host_registry "$mac" set TYPE BSL
  host_registry "$mac" set IP "$ip"
  host_registry "$mac" set HOSTNAME "$name"
  host_registry "$mac" set pair_open_by tester
  host_registry "$mac" set pair_open_seconds "$secs"
  host_registry "$mac" set pair_open_at "$(( $(date +%s) - ago ))"
}

request() {
  local id="$1" name="$2" ip="$3"
  jq -n --arg id "$id" --arg h "$name.lab.hps" --arg ip "$ip" '{id:$id, hostname:$h, ip:$ip, source_ip:$ip}' > "$CTRL_EXEC_PAIRING_DIR/$id.json"
}

starts() { grep -c '^pairing-mode start' "$CE_LOG" || true; }
stops() { grep -c '^pairing-mode stop' "$CE_LOG" || true; }
listener_alive() { [[ -f "$CTRL_EXEC_PAIRING_PIDFILE" ]] && kill -0 "$(cat "$CTRL_EXEC_PAIRING_PIDFILE")" 2> /dev/null; }

# the seconds of the last "pairing-mode start --timeout N"
last_timeout() { grep '^pairing-mode start' "$CE_LOG" | tail -n1 | sed 's/.*--timeout //'; }

@test "the listener is off: it is started for the window, and its pid and end are noted" {
  hand_host "$A" bsl-a 10.0.0.50 0 300
  run ce_pairing_window_ensure 300
  [ "$status" -eq 0 ]
  [ "$(starts)" -eq 1 ]
  [ "$(last_timeout)" -eq 300 ]
  [ "$(stops)" -eq 0 ]
  listener_alive
  read -r npid nuntil < "$CTRL_EXEC_PAIRING_UNTIL_FILE"
  [ "$npid" = "$(cat "$CTRL_EXEC_PAIRING_PIDFILE")" ]
  [ "$nuntil" -ge $(( $(date +%s) + 295 )) ]
  [ "$nuntil" -le $(( $(date +%s) + 305 )) ]
}

@test "the second host while the first window is open (the incident): the listener is restarted for the longer remaining window and both windows stay" {
  hand_host "$A" bsl-a 10.0.0.50 0 300
  ce_pairing_window_ensure 300 > /dev/null
  first=$(cat "$CTRL_EXEC_PAIRING_PIDFILE")
  sleep 1
  hand_host "$B" bsl-b 10.0.0.51 0 300
  run ce_pairing_window_ensure 300
  [ "$status" -eq 0 ]
  [ "$(stops)" -eq 1 ]
  [ "$(starts)" -eq 2 ]
  [ "$(last_timeout)" -ge 299 ]
  [ "$(last_timeout)" -le 300 ]
  listener_alive
  [ "$(cat "$CTRL_EXEC_PAIRING_PIDFILE")" != "$first" ]
  read -r npid nuntil < "$CTRL_EXEC_PAIRING_UNTIL_FILE"
  [ "$npid" = "$(cat "$CTRL_EXEC_PAIRING_PIDFILE")" ]
  # nothing of the first host's record was touched
  [ "$(host_registry "$A" get pair_open_seconds)" = 300 ]
  absent host_registry "$A" get pair_open_used_at
}

@test "a second window that ends before the listener does: the listener is left alone" {
  hand_host "$A" bsl-a 10.0.0.50 0 600
  ce_pairing_window_ensure 600 > /dev/null
  hand_host "$B" bsl-b 10.0.0.51 0 120
  run ce_pairing_window_ensure 120
  [ "$status" -eq 0 ]
  [ "$(starts)" -eq 1 ]
  [ "$(stops)" -eq 0 ]
  grep -q "left as it is" "$TEST_DIR/hps.log"
}

@test "a listener whose end HPS did not note (started by the boot path or by hand) is restarted, not trusted" {
  hand_host "$A" bsl-a 10.0.0.50 0 300
  "$CTRL_EXEC_DISPATCHER" pairing-mode start --timeout 60 > /dev/null
  absent test -e "$CTRL_EXEC_PAIRING_UNTIL_FILE"
  run ce_pairing_window_ensure 300
  [ "$status" -eq 0 ]
  [ "$(stops)" -eq 1 ]
  [ "$(starts)" -eq 2 ]
  [ "$(last_timeout)" -ge 299 ]
  grep -q "its remaining time cannot be extended: restarting" "$TEST_DIR/hps.log"
}

@test "a note that belongs to another process is not trusted" {
  hand_host "$A" bsl-a 10.0.0.50 0 300
  "$CTRL_EXEC_DISPATCHER" pairing-mode start --timeout 60 > /dev/null
  printf '%s %s\n' 1 "$(( $(date +%s) + 900 ))" > "$CTRL_EXEC_PAIRING_UNTIL_FILE"
  run ce_pairing_window_ensure 300
  [ "$status" -eq 0 ]
  [ "$(stops)" -eq 1 ]
  [ "$(starts)" -eq 2 ]
}

@test "the longest window of every host still open sets the length, not only this host's" {
  hand_host "$A" bsl-a 10.0.0.50 100 500
  hand_host "$B" bsl-b 10.0.0.51 0 120
  run ce_pairing_window_ensure 120
  [ "$status" -eq 0 ]
  [ "$(starts)" -eq 1 ]
  # host A has 400 s left, host B 120: the listener runs for 400
  [ "$(last_timeout)" -ge 399 ]
  [ "$(last_timeout)" -le 400 ]
}

@test "the length is never more than the dispatcher takes (600) nor less than this window" {
  hand_host "$A" bsl-a 10.0.0.50 0 600
  hand_host "$B" bsl-b 10.0.0.51 0 600
  run ce_pairing_window_ensure 600
  [ "$status" -eq 0 ]
  [ "$(last_timeout)" -le 600 ]
  [ "$(last_timeout)" -ge 599 ]
}

@test "an approved pairing still being handed over: the listener is not restarted, 6, with the reason" {
  hand_host "$A" bsl-a 10.0.0.50 0 300
  ce_pairing_window_ensure 300 > /dev/null
  hand_host "$B" bsl-b 10.0.0.51 0 300
  # the second window ends after the first listener does; an approved request is waiting for its agent
  printf '{"status":"approved"}' > "$CTRL_EXEC_PAIRING_DIR/abc123.approved"
  printf '%s %s\n' "$(cat "$CTRL_EXEC_PAIRING_PIDFILE")" "$(( $(date +%s) + 10 ))" > "$CTRL_EXEC_PAIRING_UNTIL_FILE"
  run --separate-stderr ce_pairing_window_ensure 300
  [ "$status" -eq 6 ]
  [[ "$stderr" == *"approved pairing is being handed over"* ]]
  [ "$(stops)" -eq 0 ]
  [ "$(starts)" -eq 1 ]
  listener_alive
}

@test "the handover finishes while it waits: then the listener is restarted" {
  hand_host "$A" bsl-a 10.0.0.50 0 300
  ce_pairing_window_ensure 300 > /dev/null
  hand_host "$B" bsl-b 10.0.0.51 0 300
  printf '%s %s\n' "$(cat "$CTRL_EXEC_PAIRING_PIDFILE")" "$(( $(date +%s) + 10 ))" > "$CTRL_EXEC_PAIRING_UNTIL_FILE"
  printf '{"status":"approved"}' > "$CTRL_EXEC_PAIRING_DIR/abc123.approved"
  ( sleep 1; rm -f "$CTRL_EXEC_PAIRING_DIR/abc123.approved" ) &
  CTRL_EXEC_PAIR_RESTART_WAIT=10 run ce_pairing_window_ensure 300
  [ "$status" -eq 0 ]
  [ "$(stops)" -eq 1 ]
  [ "$(starts)" -eq 2 ]
}

@test "a pending request that is not approved does not stop a restart (its agent asks again)" {
  hand_host "$A" bsl-a 10.0.0.50 0 300
  ce_pairing_window_ensure 300 > /dev/null
  hand_host "$B" bsl-b 10.0.0.51 0 300
  printf '%s %s\n' "$(cat "$CTRL_EXEC_PAIRING_PIDFILE")" "$(( $(date +%s) + 10 ))" > "$CTRL_EXEC_PAIRING_UNTIL_FILE"
  request pend1 bsl-b 10.0.0.51
  run ce_pairing_window_ensure 300
  [ "$status" -eq 0 ]
  [ "$(stops)" -eq 1 ]
}

@test "a listener that cannot start is 1; one that cannot be stopped is 1 and nothing is started over it" {
  hand_host "$A" bsl-a 10.0.0.50 0 300
  FAKE_START_RC=1 run ce_pairing_window_ensure 300
  [ "$status" -eq 1 ]
  absent test -e "$CTRL_EXEC_PAIRING_UNTIL_FILE"
  ce_pairing_window_ensure 300 > /dev/null
  hand_host "$B" bsl-b 10.0.0.51 0 300
  printf '%s %s\n' "$(cat "$CTRL_EXEC_PAIRING_PIDFILE")" "$(( $(date +%s) + 10 ))" > "$CTRL_EXEC_PAIRING_UNTIL_FILE"
  : > "$CE_LOG"
  FAKE_STOP_RC=1 run --separate-stderr ce_pairing_window_ensure 300
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"could not be stopped"* ]]
  [ "$(starts)" -eq 0 ]
}

@test "the seconds are checked: 0, 601, text and nothing are refused without any call" {
  local s
  for s in 0 601 abc 3.5 -5; do
    run ce_pairing_window_ensure "$s"
    [ "$status" -eq 1 ] || { echo "accepted: $s"; false; }
  done
  [ ! -s "$CE_LOG" ]
}

@test "as non-root the job runner's single step is used: ce_pairing_window_open is called, nothing else" {
  FAKE_UID=1000
  ce_pairing_window_open() { echo "open $1" >> "$TEST_DIR/open.log"; return 0; }
  run ce_pairing_window_ensure 240
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_DIR/open.log")" = "open 240" ]
  [ ! -s "$CE_LOG" ]
}

@test "the hook's pair-window verb calls ce_pairing_window_ensure and relays its exit status" {
  local hook="${BATS_TEST_DIRNAME}/../../scripts/hps-forget-hook.sh"
  grep -q 'ce_pairing_window_ensure "\$2"' "$hook"
  run ! grep -q 'ce_pairing_window_open' <(grep -v '^#' "$hook")
}

@test "two hand windows: the first pairing leaves the listener on, the second one closes it" {
  hand_host "$A" bsl-a 10.0.0.50 0 300
  ce_pairing_window_ensure 300 > /dev/null
  sleep 1
  hand_host "$B" bsl-b 10.0.0.51 0 300
  ce_pairing_window_ensure 300 > /dev/null
  listener_alive
  request a0a001 bsl-a 10.0.0.50
  request b0b002 bsl-b 10.0.0.51
  : > "$CE_LOG"
  RC=0
  ce_approve_pair_request "$A" a0a001 > /dev/null 2>&1 || RC=$?
  [ "$RC" -eq 0 ]
  host_registry "$A" get pair_open_used_at > /dev/null
  absent grep -q '^pairing-mode stop' "$CE_LOG"
  listener_alive
  grep -q 'pairing window kept open: 1 host' "$TEST_DIR/hps.log"
  RC=0
  ce_approve_pair_request "$B" b0b002 > /dev/null 2>&1 || RC=$?
  [ "$RC" -eq 0 ]
  grep -q '^pairing-mode stop' "$CE_LOG"
  absent listener_alive
}

@test "two hand windows, the second opened last: the second host pairs first, the first is still served" {
  hand_host "$A" bsl-a 10.0.0.50 0 300
  ce_pairing_window_ensure 300 > /dev/null
  hand_host "$B" bsl-b 10.0.0.51 0 300
  ce_pairing_window_ensure 300 > /dev/null
  request a0a001 bsl-a 10.0.0.50
  request b0b002 bsl-b 10.0.0.51
  RC=0
  ce_approve_pair_request "$B" b0b002 > /dev/null 2>&1 || RC=$?
  [ "$RC" -eq 0 ]
  listener_alive
  RC=0
  ce_approve_pair_request "$A" a0a001 > /dev/null 2>&1 || RC=$?
  [ "$RC" -eq 0 ]
  absent listener_alive
}

@test "a host whose window ended or was used is not waited for: its pairing closes the listener" {
  hand_host "$A" bsl-a 10.0.0.50 0 300
  hand_host "$B" bsl-b 10.0.0.51 400 300
  ce_pairing_window_ensure 300 > /dev/null
  request a0a001 bsl-a 10.0.0.50
  ce_approve_pair_request "$A" a0a001 > /dev/null 2>&1
  absent listener_alive
  : > "$REG_FILE"
  hand_host "$A" bsl-a 10.0.0.50 0 300
  hand_host "$B" bsl-b 10.0.0.51 5 300
  host_registry "$B" set pair_open_used_at "$(date +%s)"
  ce_pairing_window_ensure 300 > /dev/null
  request a0a001 bsl-a 10.0.0.50
  ce_approve_pair_request "$A" a0a001 > /dev/null 2>&1
  absent listener_alive
}
