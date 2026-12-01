#!/usr/bin/env bats
#
# state-key: the files are in place, bootstrap.conf is parsed and never executed, each refusal, the
# tmpfs and root checks, and the check verb. Fake commands stand in for cryptsetup, clevis and the rest.

bats_require_minimum_version 1.5.0
load state2_helpers

setup() {
  state2_setup
}

teardown() {
  state2_teardown
}

@test "scripts are executable, env shebang, set -euo pipefail, shellcheck clean" {
  local f
  for f in state-key key-server-setup; do
    [ -x "$ROOT/bootstrap/scripts/$f" ]
    [ "$(head -1 "$ROOT/bootstrap/scripts/$f")" = "#!/usr/bin/env bash" ]
    grep -q '^set -euo pipefail' "$ROOT/bootstrap/scripts/$f"
    shellcheck -S warning "$ROOT/bootstrap/scripts/$f"
  done
}

@test "the units and the README are in place and no unit logs or sandboxes" {
  [ -f "$ROOT/bootstrap/README.md" ]
  grep -q '^Type=oneshot' "$ROOT/bootstrap/units/hps-state-unlock.service"
  grep -q '^RemainAfterExit=yes' "$ROOT/bootstrap/units/hps-state-unlock.service"
  grep -q '^TimeoutStartSec=infinity' "$ROOT/bootstrap/units/hps-state-unlock.service"
  grep -q '^StandardOutput=journal+console' "$ROOT/bootstrap/units/hps-state-unlock.service"
  grep -q 'tangd.socket' "$ROOT/bootstrap/units/hps-state-unlock.service"
  grep -q 'network-online.target' "$ROOT/bootstrap/units/hps-state-unlock.service"
  grep -q 'state-key open$' "$ROOT/bootstrap/units/hps-state-unlock.service"
  run grep -E '^(PrivateTmp|ProtectSystem|PrivateMounts|ProtectHome)=' "$ROOT"/bootstrap/units/*
  [ "$status" -ne 0 ]
  [ ! -e "$ROOT/bootstrap/units/hps-state-console.service" ]
  [ ! -e "$ROOT/bootstrap/scripts/state-key-console" ]
  run grep -E "console\.service|ExecStartPost" "$ROOT/bootstrap/units/hps-state-unlock.service"
  [ "$status" -ne 0 ]
}

@test "no verb: usage, 2; unknown verb: 2" {
  run bash "$SK"
  [ "$status" -eq 2 ]
  run bash "$SK" frobnicate
  [ "$status" -eq 2 ]
}

@test "no bootstrap.conf: refused (3)" {
  rm "$HPS_PERSIST/bootstrap.conf"
  run bash "$SK" status
  [ "$status" -eq 3 ]
  [[ "$output" == *"no configuration file"* ]]
}

@test "a line that is not NAME=value is refused and never executed" {
  state2_conf "KEY_SERVERS=\$(touch $TEST_DIR/pwned)"
  run bash "$SK" status
  [ "$status" -eq 3 ]
  [ ! -e "$TEST_DIR/pwned" ]
  state2_conf "echo hello; touch $TEST_DIR/pwned"
  run bash "$SK" status
  [ "$status" -eq 3 ]
  [ ! -e "$TEST_DIR/pwned" ]
  state2_conf 'RETRY_SECONDS=`touch /nonexistent`'
  run bash "$SK" status
  [ "$status" -eq 3 ]
  state2_conf 'lower=case'
  run bash "$SK" status
  [ "$status" -eq 3 ]
}

@test "comments, blank lines, quoted values and names this script does not use are accepted" {
  {
    printf '# a comment\n\n'
    printf 'STATE_DEVICE="%s"\n' "$DEV"
    printf 'TWIN_ADDRESS=10.0.0.2\n'
    printf 'KEY_SERVERS="http://tang-a.local http://tang-b.local"\n'
  } > "$HPS_PERSIST/bootstrap.conf"
  run bash "$SK" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"tang-a.local"* ]]
}

@test "a name set twice is refused" {
  state2_conf "STATE_NAME=a" "STATE_NAME=b"
  run bash "$SK" status
  [ "$status" -eq 3 ]
  [[ "$output" == *"twice"* ]]
}

@test "STATE_DEVICE is required and must be a path under /dev" {
  printf 'KEY_SERVERS=http://tang-a.local\n' > "$HPS_PERSIST/bootstrap.conf"
  run bash "$SK" status
  [ "$status" -eq 3 ]
  [[ "$output" == *"STATE_DEVICE is required"* ]]
  state2_conf "STATE_DEVICE=/tmp/x"
  run bash "$SK" status
  [ "$status" -eq 3 ]
}

@test "key server URLs: https, a path, a bare name, a duplicate and this host are refused" {
  local bad
  for bad in "https://tang-a.local" "http://tang-a.local/adv" "tang-a.local" "http://" "http://tang-a.local http://tang-a.local" "http://localhost" "http://127.0.0.1:81" "http://$(hostname -s).local" "http://$(hostname -s):8080"; do
    printf 'STATE_DEVICE=%s\nKEY_SERVERS=%s\n' "$DEV" "$bad" > "$HPS_PERSIST/bootstrap.conf"
    run bash "$SK" status
    [ "$status" -eq 3 ] || { echo "accepted: $bad"; return 1; }
  done
  state2_conf "KEY_SERVERS=http://10.1.2.3:8080 http://tang-b.local"
  run bash "$SK" status
  [ "$status" -eq 0 ]
}

@test "KEY_THRESHOLD: default 1 with one or two servers, 2 with three or more; larger than the servers or below 1 refused" {
  state2_conf "KEY_SERVERS=http://tang-a.local"
  run bash "$SK" status --json
  [[ "$output" == *'"threshold":1'* ]]
  state2_conf "KEY_SERVERS=http://tang-a.local http://tang-b.local"
  run bash "$SK" status --json
  [[ "$output" == *'"threshold":1'* ]]
  state2_conf "KEY_SERVERS=http://tang-a.local http://tang-b.local http://tang-c.local"
  run bash "$SK" status --json
  [[ "$output" == *'"threshold":2'* ]]
  state2_conf "KEY_SERVERS=http://tang-a.local http://tang-b.local http://tang-c.local http://tang-d.local"
  run bash "$SK" status --json
  [[ "$output" == *'"threshold":2'* ]]
  state2_conf "KEY_SERVERS=http://tang-a.local http://tang-b.local http://tang-c.local" "KEY_THRESHOLD=3"
  run bash "$SK" status --json
  [[ "$output" == *'"threshold":3'* ]]
  local t
  for t in 4 0 x -1; do
    state2_conf "KEY_SERVERS=http://tang-a.local http://tang-b.local http://tang-c.local" "KEY_THRESHOLD=$t"
    run bash "$SK" status
    [ "$status" -eq 3 ] || { echo "accepted threshold $t"; return 1; }
  done
}

@test "bad STATE_NAME, STATE_MOUNT, RETRY_SECONDS and RECOVERY_LABEL are refused" {
  local line
  for line in "STATE_NAME=a b" "STATE_NAME=a/b" "STATE_MOUNT=relative" "STATE_MOUNT=/" "RETRY_SECONDS=soon" "RETRY_SECONDS=-1" "RECOVERY_LABEL=a b"; do
    state2_conf "KEY_SERVERS=http://tang-a.local" "$line"
    run bash "$SK" status
    [ "$status" -eq 3 ] || { echo "accepted: $line"; return 1; }
  done
}

@test "a key directory that is not on a tmpfs is refused (3) and left no trace" {
  touch "$W/notmpfs"
  run bash "$SK" unwrap --check
  [ "$status" -eq 3 ]
  [[ "$output" == *"not on a tmpfs"* ]]
  state2_keydir_gone
}

@test "not root: refused (3) unless the test hook is set" {
  run env -u HPS_STATE_KEY_NO_ROOT_CHECK bash "$SK" status
  [ "$status" -eq 3 ]
  [[ "$output" == *"must run as root"* ]]
}

@test "check: one line per check, 0 when everything passes, changes nothing" {
  run bash "$SK" check
  [ "$status" -eq 0 ]
  [[ "$output" == *"ok   command cryptsetup"* ]]
  [[ "$output" == *"ok   configuration"* ]]
  [[ "$output" == *"ok   device $DEV exists"* ]]
  [[ "$output" == *"ok   key server http://tang-a.local answers"* ]]
  [[ "$output" == *"ok   key server http://tang-b.local answers"* ]]
  run grep -E '^FAIL' <<< "$output"
  [ "$status" -ne 0 ]
  run grep -E 'luks|mkfs|encrypt|decrypt|mount|systemctl' "$W/calls.log"
  [ "$status" -ne 0 ]
  [ -z "$(ls -A "$HPS_PERSIST" | grep -v '^bootstrap.conf$')" ]
  state2_keydir_gone
}

@test "check: a server that does not answer, a missing device and a bad configuration each fail it (1)" {
  : > "$W/up"
  run bash "$SK" check
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAIL key server http://tang-a.local does not answer GET /adv"* ]]
  printf '%s\n' http://tang-a.local http://tang-b.local > "$W/up"
  rm "$W/exists.fake-state"
  run bash "$SK" check
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAIL device"* ]]
  state2_conf "KEY_SERVERS=https://x"
  run bash "$SK" check
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAIL configuration"* ]]
}

@test "check: a missing command is named" {
  rm "$BIN/clevis"
  run env PATH="$BIN:/usr/bin:/bin" bash "$SK" check
  # clevis may be installed on the host running the tests; only the failing case is asserted
  if ! command -v clevis > /dev/null 2>&1; then
    [ "$status" -eq 1 ]
    [[ "$output" == *"FAIL command clevis: not found"* ]]
  fi
}
