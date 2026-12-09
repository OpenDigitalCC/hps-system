#!/usr/bin/env bats
#
# Step 12 batch 3b: ce_approve_pair_request gains one case (a hand-opened window
# for an UNMANAGED host, test_p3_401). This file pins what the function does for
# every other STATE and every other refusal, so a change that touches them fails
# here. It was written and run against the function BEFORE the new case was added.
#
# Pinned: for each STATE the return code and CE_PAIR_REASON; the checks that
# follow check 1 (window, already paired, no reqid, source address, FQDN, malformed
# reqid, dispatcher failure); what is recorded on approval.

setup() {
  id() { if [[ "${1:-}" == -u ]]; then echo 0; else command id "$@"; fi; }
  export -f id
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-400.XXXXXX")"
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
  export -f hps_log host_registry
  host_fqdn() {
    local h
    h=$(host_registry "$1" get HOSTNAME) || return 1
    printf '%s.lab.hps\n' "${h%%.*}"
  }
  export -f host_fqdn
  export TEST_DIR
  source "${BATS_TEST_DIRNAME}/../../lib/functions.d/ctrl-exec-functions.sh"
  MAC="52:54:00:11:22:33"
}

teardown() {
  rm -rf "$TEST_DIR"
}

seed() {
  local state="$1" booted_ago="${2-}"
  host_registry "$MAC" set STATE "$state"
  host_registry "$MAC" set IP "10.0.0.50"
  host_registry "$MAC" set HOSTNAME "node-50"
  if [[ -n "$booted_ago" ]]; then
    host_registry "$MAC" set pair_window_at "$(( $(date +%s) - booted_ago ))"
  fi
}

seed_request() {
  jq -n '{id:"abc123", hostname:"node-50.lab.hps", ip:"10.0.0.50", source_ip:"10.0.0.50"}' \
    > "$CTRL_EXEC_PAIRING_DIR/abc123.json"
}

# absent <cmd...>: fails when the command succeeds (a bare "! cmd" is not checked by bats).
absent() { if "$@"; then return 1; fi; }

# approve <args>: run in this shell so CE_PAIR_REASON is visible; RC holds the status.
approve() {
  RC=0
  ce_approve_pair_request "$@" > /dev/null 2>&1 || RC=$?
}

@test "every enrolment-eligible STATE is approved inside its window, reason paired" {
  local st
  for st in INSTALLING CONFIGURING NETWORK_BOOT; do
    : > "$REG_FILE"
    : > "$CE_LOG"
    seed "$st" 30
    seed_request
    approve "$MAC" abc123
    [ "$RC" -eq 0 ]
    [ "$CE_PAIR_REASON" = paired ]
    grep -q "^approve abc123" "$CE_LOG"
    host_registry "$MAC" get ctrl_exec_paired_at > /dev/null
    host_registry "$MAC" get ctrl_exec_paired > /dev/null
  done
}

@test "a HELD host is approved, bound to the API caller address when it has no allocation" {
  host_registry "$MAC" set STATE HELD
  host_registry "$MAC" set pair_window_at "$(( $(date +%s) - 30 ))"
  seed_request
  approve "$MAC" abc123 10.0.0.50
  [ "$RC" -eq 0 ]
  [ "$CE_PAIR_REASON" = paired ]
  approve "$MAC" abc123
  # second call: already paired this cycle
  [ "$RC" -eq 1 ]
}

@test "a HELD host with no allocation and no caller address is refused" {
  host_registry "$MAC" set STATE HELD
  host_registry "$MAC" set pair_window_at "$(( $(date +%s) - 30 ))"
  seed_request
  approve "$MAC" abc123
  [ "$RC" -eq 1 ]
  [ "$CE_PAIR_REASON" = refused ]
}

@test "every other STATE is refused with reason refused, whatever its keys say" {
  local st
  for st in CONFIGURED INSTALLED DISK_BOOT UNCONFIGURED REINSTALL FAILED INSTALL_FAILED RUNNING SOMETHING_ELSE; do
    : > "$REG_FILE"
    : > "$CE_LOG"
    seed "$st" 30
    seed_request
    approve "$MAC" abc123
    [ "$RC" -eq 1 ]
    [ "$CE_PAIR_REASON" = refused ]
    [[ "$CE_PAIR_DETAIL" == *"STATE ${st} is not enrolment-eligible"* ]]
    absent grep -q "^approve" "$CE_LOG"
  done
}

@test "an UNMANAGED host that never had a hand-opened window is refused (not approved by a fresh last_boot_at)" {
  seed UNMANAGED 30
  seed_request
  approve "$MAC" abc123
  [ "$RC" -eq 1 ]
  absent grep -q "^approve" "$CE_LOG"
}

@test "an unknown MAC is refused" {
  seed_request
  approve "$MAC" abc123
  [ "$RC" -eq 1 ]
  [ "$CE_PAIR_REASON" = refused ]
  [[ "$CE_PAIR_DETAIL" == *"no registry entry"* ]]
}

@test "outside the window: 4, outside_window, pair_reboots counted" {
  seed NETWORK_BOOT 400
  seed_request
  approve "$MAC" abc123
  [ "$RC" -eq 4 ]
  [ "$CE_PAIR_REASON" = outside_window ]
  [ "$(host_registry "$MAC" get pair_reboots)" = 1 ]
}

@test "outside the window after the allowed reboots: 1, reboots_exhausted, pair_failed_at" {
  seed NETWORK_BOOT 400
  host_registry "$MAC" set pair_reboots 3
  seed_request
  approve "$MAC" abc123
  [ "$RC" -eq 1 ]
  [ "$CE_PAIR_REASON" = reboots_exhausted ]
  host_registry "$MAC" get pair_failed_at > /dev/null
}

@test "no pair_window_at: 4, outside_window (no window until the boot fetch ends), nothing approved" {
  seed NETWORK_BOOT
  seed_request
  approve "$MAC" abc123
  [ "$RC" -eq 4 ]
  [ "$CE_PAIR_REASON" = outside_window ]
}

@test "an unusable pair_window_at: 1, refused" {
  seed NETWORK_BOOT
  host_registry "$MAC" set pair_window_at yesterday
  seed_request
  approve "$MAC" abc123
  [ "$RC" -eq 1 ]
  [ "$CE_PAIR_REASON" = refused ]
  [[ "$CE_PAIR_DETAIL" == *"pair_window_at"* ]]
}

@test "already paired this cycle: 1, refused (both key names)" {
  seed NETWORK_BOOT 30
  seed_request
  host_registry "$MAC" set ctrl_exec_paired_at "$(date +%s)"
  approve "$MAC" abc123
  [ "$RC" -eq 1 ]
  [[ "$CE_PAIR_DETAIL" == *"already paired"* ]]
  : > "$REG_FILE"
  seed NETWORK_BOOT 30
  host_registry "$MAC" set ctrl_exec_paired "$(date +%s)"
  approve "$MAC" abc123
  [ "$RC" -eq 1 ]
}

@test "no reqid yet: 3, no_request, with the window left" {
  seed NETWORK_BOOT 100
  approve "$MAC" ""
  [ "$RC" -eq 3 ]
  [ "$CE_PAIR_REASON" = no_request ]
  [ "$CE_PAIR_WINDOW_LEFT" -gt 150 ]
}

@test "a reqid the dispatcher does not hold: 3, unknown_request" {
  seed NETWORK_BOOT 30
  approve "$MAC" abc999
  [ "$RC" -eq 3 ]
  [ "$CE_PAIR_REASON" = unknown_request ]
}

@test "a malformed reqid: 1, refused, before anything else" {
  seed NETWORK_BOOT 30
  approve "$MAC" "../etc/passwd"
  [ "$RC" -eq 1 ]
  [ "$CE_PAIR_REASON" = refused ]
  [[ "$CE_PAIR_DETAIL" == *"malformed"* ]]
}

@test "a request from another source address: 1, refused" {
  seed NETWORK_BOOT 30
  jq -n '{id:"abc123", hostname:"node-50.lab.hps", ip:"10.0.0.50", source_ip:"10.0.0.99"}' > "$CTRL_EXEC_PAIRING_DIR/abc123.json"
  approve "$MAC" abc123
  [ "$RC" -eq 1 ]
  [[ "$CE_PAIR_DETAIL" == *"source address"* ]]
}

@test "a request under another name: 1, refused" {
  seed NETWORK_BOOT 30
  jq -n '{id:"abc123", hostname:"other.lab.hps", ip:"10.0.0.50", source_ip:"10.0.0.50"}' > "$CTRL_EXEC_PAIRING_DIR/abc123.json"
  approve "$MAC" abc123
  [ "$RC" -eq 1 ]
  [[ "$CE_PAIR_DETAIL" == *"hostname"* ]]
}

@test "a dispatcher that fails the approve: 1, refused, nothing recorded" {
  seed NETWORK_BOOT 30
  seed_request
  export FAKE_CED_RC=1
  approve "$MAC" abc123
  [ "$RC" -eq 1 ]
  absent host_registry "$MAC" get ctrl_exec_paired_at
}

@test "approval clears pair_reboots, pair_failed_at and powered_off_at" {
  seed NETWORK_BOOT 30
  host_registry "$MAC" set pair_reboots 2
  host_registry "$MAC" set pair_failed_at 5
  host_registry "$MAC" set powered_off_at 5
  seed_request
  approve "$MAC" abc123
  [ "$RC" -eq 0 ]
  absent host_registry "$MAC" get pair_reboots
  absent host_registry "$MAC" get pair_failed_at
  absent host_registry "$MAC" get powered_off_at
}
