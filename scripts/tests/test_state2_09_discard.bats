#!/usr/bin/env bats
#
# state-key discard: undo a volume that init left half made (LUKS header, mapping open and mounted, no state.jwe).

bats_require_minimum_version 1.5.0
load state2_helpers

setup() {
  state2_setup
  half_made
  : > "$W/calls.log"
}

teardown() {
  state2_teardown
}

# half_made: the state of the host: a LUKS header with one slot, the mapping open, mounted at STATE_MOUNT, no state.jwe.
half_made() {
  printf 'aabbcc\n' > "$W/hdr.fake-state"
  printf '%s\n' "$DEV" > "$W/active.hps-state"
  mkdir -p "$TEST_DIR/mnt/state/lost+found"
  printf '%s\t%s\n' "$TEST_DIR/mnt/state" /dev/mapper/hps-state >> "$W/mounts"
}

# unchanged: none of the commands that change the host was called (a plain `! cmd` would not fail a bats test)
unchanged() {
  if grep -qE '^(umount|wipefs|cryptsetup close)' "$W/calls.log"; then
    return 1
  fi
}

# never CALL-PATTERN: no line of the call log starts with the pattern
never() {
  if grep -q "^$1" "$W/calls.log"; then
    return 1
  fi
}

@test "discard: a dry run says what it would do and changes nothing" {
  run timeout 30 bash "$SK" discard
  [ "$status" -eq 0 ]
  [[ "$output" == *"would unmount $TEST_DIR/mnt/state"* ]]
  [[ "$output" == *"would close the mapping hps-state"* ]]
  [[ "$output" == *"would erase the LUKS header"* ]]
  [[ "$output" == *"nothing was changed"* ]]
  unchanged
  [ -f "$W/hdr.fake-state" ]
  [ -e "$W/active.hps-state" ]
  grep -qF "$TEST_DIR/mnt/state" "$W/mounts"
}

@test "discard: refused with state.jwe present, and with .new or .prev; the file is named" {
  local f
  for f in state.jwe state.jwe.new state.jwe.prev; do
    : > "$HPS_PERSIST/$f"
    run timeout 30 bash "$SK" discard --apply
    [ "$status" -eq 3 ] || { echo "$f: $status"; false; }
    [[ "$output" == *"$HPS_PERSIST/$f exists"* ]]
    rm -f "$HPS_PERSIST/$f"
  done
  unchanged
  [ -f "$W/hdr.fake-state" ]
}

@test "discard: refused when a recovery key is recorded" {
  printf 'kind=slot\n' > "$HPS_PERSIST/state.recovery"
  run timeout 30 bash "$SK" discard --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"recovery key"* ]]
  unchanged
  [ -f "$W/hdr.fake-state" ]
}

@test "discard: refused when the device holds no LUKS header" {
  rm -f "$W/hdr.fake-state"
  run timeout 30 bash "$SK" discard --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"no LUKS2 header"* ]]
  unchanged
}

@test "discard: refused when the state device does not exist" {
  rm -f "$W/exists.fake-state"
  run timeout 30 bash "$SK" discard --apply
  [ "$status" -eq 3 ]
  unchanged
}

@test "discard: refused when the mounted volume holds a file; the file is named" {
  : > "$TEST_DIR/mnt/state/data.db"
  run timeout 30 bash "$SK" discard --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"data.db"* ]]
  unchanged
  [ -f "$W/hdr.fake-state" ]
  [ -e "$W/active.hps-state" ]
}

@test "discard --apply: the receiver's lock, incoming and replica do not stop it (copies the boot server pushes again)" {
  : > "$TEST_DIR/mnt/state/.receive.lock"
  mkdir -p "$TEST_DIR/mnt/state/incoming" "$TEST_DIR/mnt/state/replica/gen-7" "$TEST_DIR/mnt/state/lost+found" "$TEST_DIR/mnt/state/containers/storage"
  : > "$TEST_DIR/mnt/state/image-loaded"
  run timeout 30 bash "$SK" discard --apply
  [ "$status" -eq 0 ]
  [ ! -f "$W/hdr.fake-state" ]
  [[ "${lines[-1]}" == *"discard done:"* ]]
}

@test "discard: refused when the volume holds a boot server's live state beside a replica" {
  mkdir -p "$TEST_DIR/mnt/state/replica" "$TEST_DIR/mnt/state/live"
  run timeout 30 bash "$SK" discard --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"/live"* ]]
  unchanged
  [ -f "$W/hdr.fake-state" ]
}

@test "discard: refused when the volume holds an archive" {
  mkdir -p "$TEST_DIR/mnt/state/archive"
  run timeout 30 bash "$SK" discard
  [ "$status" -eq 3 ]
  [[ "$output" == *"/archive"* ]]
  unchanged
}

@test "discard: an argument other than --apply is a usage error" {
  run timeout 30 bash "$SK" discard --yes
  [ "$status" -eq 2 ]
  unchanged
}

@test "discard --apply: unmounts, closes, erases the header, and says init can be run again" {
  run timeout 30 bash "$SK" discard --apply
  [ "$status" -eq 0 ]
  [ ! -e "$W/active.hps-state" ]
  [ ! -f "$W/hdr.fake-state" ]
  [ ! -s "$W/mounts" ]
  [ "$(grep -nE '^(umount|cryptsetup close|wipefs)' "$W/calls.log" | cut -d: -f2 | cut -d' ' -f1-2 | tr '\n' ',')" = "umount $TEST_DIR/mnt/state,cryptsetup close,wipefs --all," ]
  [[ "${lines[-1]}" == *"discard done:"*"init can be run again"* ]]
}

@test "discard --apply: an open mapping that is not mounted is closed and wiped" {
  : > "$W/mounts"
  run timeout 30 bash "$SK" discard --apply
  [ "$status" -eq 0 ]
  never umount
  [ ! -e "$W/active.hps-state" ]
  [ ! -f "$W/hdr.fake-state" ]
}

@test "discard --apply: a busy mount is refused and nothing after it runs" {
  : > "$W/busy"
  run timeout 30 bash "$SK" discard --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"busy"* ]]
  never wipefs
  [ -f "$W/hdr.fake-state" ]
}

@test "discard --apply: a header that wipefs leaves behind is a failure (1)" {
  : > "$W/fail_wipefs"
  run timeout 30 bash "$SK" discard --apply
  [ "$status" -eq 1 ]
  [[ "$output" != *"discard done"* ]]
}

@test "discard --apply, then init --generate succeeds on the same device" {
  run timeout 30 bash "$SK" discard --apply
  [ "$status" -eq 0 ]
  run timeout 30 bash "$SK" init --generate
  [ "$status" -eq 0 ]
  [ -f "$HPS_PERSIST/state.jwe" ]
  [ -f "$W/hdr.fake-state" ]
  [ ! -e "$W/active.hps-state" ]
}

@test "discard is not a verb of state-key-remote with any other argument; --apply and none are passed on" {
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s"\n' "$TEST_DIR/stub.log" > "$TEST_DIR/stub"
  chmod +x "$TEST_DIR/stub"
  export HPS_STATE_KEY=$TEST_DIR/stub
  # the acting call leaves the agent's mount namespace through systemd-run: the fake logs its options and runs what follows "--"
  printf '#!/usr/bin/env bash\nopts=()\nwhile [ "$1" != "--" ]; do opts+=("$1"); shift; done\nshift\nprintf "%%s\\n" "${opts[*]}" >> "%s"\nexec "$@"\n' "$TEST_DIR/run.log" > "$TEST_DIR/systemd-run"
  chmod +x "$TEST_DIR/systemd-run"
  export HPS_STATE_KEY_SYSTEMD_RUN=$TEST_DIR/systemd-run
  SKR=$ROOT/bootstrap/scripts/state-key-remote
  run bash "$SKR" discard
  [ "$status" -eq 0 ]
  run bash "$SKR" discard --apply
  [ "$status" -eq 0 ]
  run bash "$SKR" discard --yes
  [ "$status" -eq 2 ]
  run bash "$SKR" discard --apply --apply
  [ "$status" -eq 2 ]
  [ "$(cat "$TEST_DIR/stub.log")" = $'discard\ndiscard --apply' ]
  # only the acting call went through systemd-run, once, waited for and with its output piped back
  [ "$(cat "$TEST_DIR/run.log")" = "--wait --collect --quiet --pipe --expand-environment=no" ]
}
