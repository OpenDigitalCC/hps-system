#!/usr/bin/env bats
#
# A host that boots from its own disk never network-boots or pairs again, so its boot
# progress report and its init result clear the power-off mark (host key powered_off_at)
# once the mark is older than the guard. A mark inside the guard, or in the future, stays.
# The network boot handler and the pairing approver clear it as before (they are pinned in
# t/324-monitor-powered-off.t and test_p3_400_approver_states_pinned.bats).

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/pom-clear.XXXXXX")"
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  load p1_50_helpers
  source "$ROOT/lib/functions.d/host-functions.sh"
  p1_50_stubs
  # the shared stub has no delete: this file's fake removes the key file
  host_registry() {
    local mac=$1 op=$2 key=${3:-} val=${4:-}
    local d="$TEST_DIR/hosts/${mac//:/}"
    case "$op" in
      exists) if [[ -z "$key" ]]; then [[ -d "$d" ]]; else [[ -f "$d/$key" ]]; fi
              return $? ;;
      get)    [[ -f "$d/$key" ]] || return 1
              cat "$d/$key" ;;
      set)    mkdir -p "$d"; printf '%s' "$val" > "$d/$key" ;;
      delete) rm -f "$d/$key" ;;
    esac
    return 0
  }
  MAC=52:54:00:aa:bb:01
  p1_50_host "$MAC" STATE UNMANAGED
  p1_50_host "$MAC" HOSTNAME base-001
  export REQUEST_METHOD=POST
  unset CONTENT_LENGTH HTTP_X_HPS_MAC HPS_PROGRESS_MAX_BYTES HPS_POWEROFF_GUARD_SECONDS
  H="$TEST_DIR/hosts/525400aabb01"
  : > "$TEST_DIR/hps.log"
}

teardown() {
  rm -rf "$TEST_DIR"
}

mark_ago() { printf '%s' "$(( $(date +%s) - $1 ))" > "$H/powered_off_at"; }

progress() { host_progress_intake "$MAC" <<< '{"phase":"start","step":"sysadmin","rc":0,"seconds":0,"tail":"","nics":[]}'; }

init_result() { host_init_intake "$MAC" <<< '{"boot_id":"b","steps":[{"name":"a","rc":0}]}'; }

@test "a progress report after the guard clears the mark and logs one line" {
  mark_ago 1000
  run progress
  [ "$status" -eq 0 ]
  [ ! -e "$H/powered_off_at" ]
  grep -qx "info hps-monitor: host=base-001 power-off mark cleared: the host answers again (boot progress report)" "$TEST_DIR/hps.log"
  [ "$(grep -c 'power-off mark cleared' "$TEST_DIR/hps.log")" -eq 1 ]
}

@test "an init result after the guard clears the mark" {
  mark_ago 1000
  run init_result
  [ "$status" -eq 0 ]
  [ ! -e "$H/powered_off_at" ]
  grep -q "power-off mark cleared: the host answers again (init result)" "$TEST_DIR/hps.log"
}

@test "a report inside the guard window keeps the mark: the host is still going down" {
  mark_ago 60
  run progress
  [ "$status" -eq 0 ]
  [ -e "$H/powered_off_at" ]
  ! grep -q 'power-off mark cleared' "$TEST_DIR/hps.log"
  mark_ago 299
  run init_result
  [ -e "$H/powered_off_at" ]
}

@test "a mark in the future (a report older than the mark) is kept" {
  mark_ago -500
  run progress
  [ -e "$H/powered_off_at" ]
}

@test "a mark that is not epoch digits is kept" {
  printf 'sometime' > "$H/powered_off_at"
  run progress
  [ -e "$H/powered_off_at" ]
}

@test "the guard is HPS_POWEROFF_GUARD_SECONDS" {
  mark_ago 100
  HPS_POWEROFF_GUARD_SECONDS=50 run progress
  [ ! -e "$H/powered_off_at" ]
}

@test "a host with no mark: nothing is logged about it" {
  run progress
  [ "$status" -eq 0 ]
  ! grep -q 'power-off mark' "$TEST_DIR/hps.log"
}

@test "an unknown caller is refused and nothing is cleared" {
  mark_ago 1000
  run host_progress_intake 52:54:00:00:00:99 <<< '{"phase":"start","step":"x"}'
  [ "$status" -eq 1 ]
  [ -e "$H/powered_off_at" ]
}
