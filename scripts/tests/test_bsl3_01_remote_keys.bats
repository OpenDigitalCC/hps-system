#!/usr/bin/env bats
#
# The state key steps that need no terminal (bootstrap-fixes-3): state-key init --generate, the recovery key record
# (status, refusals, recovery-add at the console), and the two fixed-call wrappers the boot server may start
# (state-key-remote, key-server-remote). Fakes for cryptsetup, clevis, curl and the rest (state2_helpers).

bats_require_minimum_version 1.5.0
load state2_helpers

setup() {
  state2_setup
  SKR=$ROOT/bootstrap/scripts/state-key-remote
  KSR=$ROOT/bootstrap/scripts/key-server-remote
}

teardown() {
  state2_teardown
}

LAST='fallback: 2 key servers, threshold 1: any 1 opens the volume; start the recovery key server to open it when the others are down'
LAST_ONE='fallback: none; the volume has no fallback; the way is a second key server with state-key servers URL... (operator: hps-bootstrap state-key HOST servers URL...); the other way is a recovery key at the console (state-key recovery-add)'

@test "init --generate: no terminal, volume made and closed, state.jwe written, last line says there is no recovery key" {
  run setsid -w bash "$SK" init --generate < /dev/null
  [ "$status" -eq 0 ]
  [ -s "$HPS_PERSIST/state.jwe" ]
  [ -f "$W/hdr.fake-state" ]
  [ -f "$W/fs.hps-state" ]
  [ ! -e "$W/active.hps-state" ]
  [ "$(printf '%s\n' "$output" | tail -n 1)" = "$LAST" ]
  [ ! -e "$HPS_PERSIST/state.recovery" ]
  [[ "$output" != *"RECOVERY KEY"* ]]
  state2_keydir_gone
}

@test "init --generate: the key is never an argument, a reply, a log line or a file left behind" {
  run setsid -w bash "$SK" init --generate < /dev/null
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$W/hdr.fake-state")" -eq 1 ]
  local hex b64
  hex=$(state2_hex "$W/lastkey.bin")
  b64=$(state2_b64 "$W/lastkey.bin")
  [ "${#hex}" -eq 64 ]
  [[ "$output" != *"$hex"* ]]
  [[ "$output" != *"$b64"* ]]
  run grep -rlF -e "$hex" -e "$b64" "$W/calls.log" "$HPS_PERSIST" "$HPS_RUN"
  [ "$status" -eq 1 ]
  state2_keydir_gone
}

@test "init --generate takes no other argument (2)" {
  run bash "$SK" init --generate --yes
  [ "$status" -eq 2 ]
  state2_key k1 11
  run bash "$SK" init --generate --key-file "$KD/k1"
  [ "$status" -eq 2 ]
  [ ! -e "$W/hdr.fake-state" ]
}

@test "init --generate on a volume that already holds a LUKS header: refused (3), nothing written" {
  echo ab > "$W/hdr.fake-state"
  run setsid -w bash "$SK" init --generate < /dev/null
  [ "$status" -eq 3 ]
  [[ "$output" == *"already holds a LUKS header"* ]]
  [ ! -e "$HPS_PERSIST/state.jwe" ]
  run grep -E '^(cryptsetup luksFormat|clevis encrypt|mkfs)' "$W/calls.log"
  [ "$status" -eq 1 ]
  [ "$(cat "$W/hdr.fake-state")" = ab ]
  state2_keydir_gone
}

@test "init --generate with no reachable key server: refused before anything is written" {
  : > "$W/up"
  run setsid -w bash "$SK" init --generate < /dev/null
  [ "$status" -ne 0 ]
  [[ "$output" == *"key server"* ]]
  [ ! -e "$W/hdr.fake-state" ]
  [ ! -e "$HPS_PERSIST/state.jwe" ]
  run grep -E '^(cryptsetup luksFormat|mkfs)' "$W/calls.log"
  [ "$status" -eq 1 ]
  state2_keydir_gone
}

@test "init --generate with no KEY_SERVERS: refused (3) before anything is written" {
  state2_conf "KEY_SERVERS="
  run setsid -w bash "$SK" init --generate < /dev/null
  [ "$status" -eq 3 ]
  [ ! -e "$W/hdr.fake-state" ]
}

@test "init --generate with one key server: the last line says there is no fallback and names the second key server" {
  state2_conf "KEY_SERVERS=http://tang-a.local"
  run setsid -w bash "$SK" init --generate < /dev/null
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | tail -n 1)" = "$LAST_ONE" ]
}

@test "status with two key servers says the fallback and does not tell the reader to add a recovery key" {
  run setsid -w bash "$SK" init --generate < /dev/null
  [ "$status" -eq 0 ]
  run bash "$SK" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"recovery key:  none"* ]]
  [[ "$output" == *"$LAST"* ]]
  [[ "$output" != *"add one at the console"* ]]
}

@test "status with one key server and no recovery key: no fallback, the second key server is the way" {
  state2_conf "KEY_SERVERS=http://tang-a.local"
  run setsid -w bash "$SK" init --generate < /dev/null
  [ "$status" -eq 0 ]
  run bash "$SK" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"$LAST_ONE"* ]]
  [[ "$output" == *"policy:        threshold 1 of 1"* ]]
}

@test "status with one key server and a recovery key says the recovery key is the fallback" {
  state2_conf "KEY_SERVERS=http://tang-a.local"
  run setsid -w bash "$SK" init --generate < /dev/null
  [ "$status" -eq 0 ]
  printf 'kind=slot\n' > "$HPS_PERSIST/state.recovery"
  run bash "$SK" status
  [[ "$output" == *"fallback: a recovery key exists (log in on the console and run: state-key open --recovery)"* ]]
  [[ "$output" != *"fallback: none"* ]]
}

@test "status says plainly when the volume has no recovery key, in text and in json" {
  run setsid -w bash "$SK" init --generate < /dev/null
  [ "$status" -eq 0 ]
  run bash "$SK" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"recovery key:  none"* ]]
  run bash "$SK" status --json
  [[ "$output" == *'"recovery_key":"none"'* ]]
}

@test "a refusal that needs the recovery key says the volume has none" {
  run setsid -w bash "$SK" init --generate < /dev/null
  [ "$status" -eq 0 ]
  : > "$W/up"
  run timeout 30 bash "$SK" rewrap
  [ "$status" -ne 0 ]
  [[ "$output" == *"this volume has no recovery key"* ]]
  run timeout 30 bash "$SK" open --once
  [ "$status" -ne 0 ]
  [[ "$output" == *"waiting for key servers (fallback: 2 key servers, threshold 1"* ]]
}

@test "recovery-add without a terminal: refused (3), nothing changed" {
  run setsid -w bash "$SK" init --generate < /dev/null
  [ "$status" -eq 0 ]
  run setsid -w bash "$SK" recovery-add < /dev/null
  [ "$status" -eq 3 ]
  [[ "$output" == *"no terminal"* ]]
  [ "$(wc -l < "$W/hdr.fake-state")" -eq 1 ]
  [ ! -e "$HPS_PERSIST/state.recovery" ]
}

@test "recovery-add at the console: a second slot, the key shown once on the terminal only, status says present, it opens the volume" {
  run setsid -w bash "$SK" init --generate < /dev/null
  [ "$status" -eq 0 ]
  run script -qefc "printf '\\n' | bash $SK recovery-add > $TEST_DIR/out.txt 2> $TEST_DIR/err.txt" "$TEST_DIR/typescript"
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$W/hdr.fake-state")" -eq 2 ]
  [ -f "$HPS_PERSIST/state.recovery" ]
  local b64
  b64=$(grep -oE '[A-Za-z0-9+/]{43}=' "$TEST_DIR/typescript" | head -n 1)
  [ -n "$b64" ]
  [ "$(grep -cF "$b64" "$TEST_DIR/typescript")" -eq 1 ]
  ! grep -qF "$b64" "$TEST_DIR/out.txt"
  ! grep -qF "$b64" "$TEST_DIR/err.txt"
  ! grep -qF "$b64" "$W/calls.log"
  run bash "$SK" status
  [[ "$output" == *"recovery key:  present"* ]]
  [[ "$output" == *"key slots:     2 in use"* ]]
  printf '%s\n' "$b64" > "$TEST_DIR/rk.txt"
  run timeout 30 bash "$SK" open --recovery < "$TEST_DIR/rk.txt"
  [ "$status" -eq 0 ]
  [ -f "$W/active.hps-state" ]
  state2_keydir_gone
}

@test "recovery-add on a volume that has a recovery key: refused" {
  run setsid -w bash "$SK" init --generate < /dev/null
  run script -qefc "printf '\\n' | bash $SK recovery-add > $TEST_DIR/out.txt 2> $TEST_DIR/err.txt" "$TEST_DIR/typescript"
  [ "$status" -eq 0 ]
  run script -qefc "printf '\\n' | bash $SK recovery-add > $TEST_DIR/out2.txt 2> $TEST_DIR/err2.txt" "$TEST_DIR/typescript2"
  grep -q "already has a recovery key" "$TEST_DIR/err2.txt"
  [ "$(wc -l < "$W/hdr.fake-state")" -eq 2 ]
}

@test "the interactive init records that a recovery key was shown" {
  run script -qefc "bash $SK init --yes > $TEST_DIR/out.txt 2> $TEST_DIR/err.txt" "$TEST_DIR/typescript"
  [ "$status" -eq 0 ]
  run bash "$SK" status
  [[ "$output" == *"recovery key:  present"* ]]
}

# ---- the wrappers the boot server may start

stub_script() {
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s"\nexit "${STUB_RC:-0}"\n' "$TEST_DIR/stub.log" > "$TEST_DIR/stub"
  chmod +x "$TEST_DIR/stub"
}

@test "state-key-remote: check, init and status are three fixed calls of state-key" {
  stub_script
  export HPS_STATE_KEY=$TEST_DIR/stub
  run bash "$SKR" check
  [ "$status" -eq 0 ]
  run bash "$SKR" init
  [ "$status" -eq 0 ]
  run bash "$SKR" status
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_DIR/stub.log")" = $'check\ninit --generate\nstatus' ]
}

@test "state-key-remote: no other word and no argument gets through; the exit of state-key is passed on" {
  stub_script
  export HPS_STATE_KEY=$TEST_DIR/stub
  local w
  for w in rotate wrap close recovery-add; do
    run bash "$SKR" "$w"
    [ "$status" -eq 2 ] || { echo "$w: $status"; return 1; }
  done
  run bash "$SKR" init --yes
  [ "$status" -eq 2 ]
  run bash "$SKR"
  [ "$status" -eq 2 ]
  [ ! -e "$TEST_DIR/stub.log" ]
  STUB_RC=3 run bash "$SKR" init
  [ "$status" -eq 3 ]
}

@test "state-key-remote: open is one fixed call, open --once, through systemd-run; no argument, so no recovery key" {
  stub_script
  export HPS_STATE_KEY=$TEST_DIR/stub
  printf '#!/usr/bin/env bash\nopts=()\nwhile [ "$1" != "--" ]; do opts+=("$1"); shift; done\nshift\nprintf "%%s\\n" "${opts[*]}" >> "%s"\nexec "$@"\n' "$TEST_DIR/run.log" > "$TEST_DIR/systemd-run"
  chmod +x "$TEST_DIR/systemd-run"
  export HPS_STATE_KEY_SYSTEMD_RUN=$TEST_DIR/systemd-run
  run bash "$SKR" open --recovery
  [ "$status" -eq 2 ]
  run bash "$SKR" open x
  [ "$status" -eq 2 ]
  [ ! -e "$TEST_DIR/stub.log" ]
  [ ! -e "$TEST_DIR/run.log" ]
  run bash "$SKR" open
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_DIR/stub.log")" = "open --once" ]
  [ "$(cat "$TEST_DIR/run.log")" = "--wait --collect --quiet --pipe --expand-environment=no" ]
  STUB_RC=1 run bash "$SKR" open
  [ "$status" -eq 1 ]
}

@test "key-server-remote: setup keeps the Tang keys on hps-persist, status changes nothing; nothing else" {
  stub_script
  export HPS_KEY_SERVER_SETUP=$TEST_DIR/stub
  run bash "$KSR" setup
  [ "$status" -eq 0 ]
  run bash "$KSR" status
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_DIR/stub.log")" = "--key-dir $HPS_PERSIST/tang"$'\n--status' ]
  run bash "$KSR" setup --port 81
  [ "$status" -eq 2 ]
  run bash "$KSR" --name x
  [ "$status" -eq 2 ]
  [ "$(wc -l < "$TEST_DIR/stub.log")" -eq 2 ]
}

@test "key-server-remote: setup --port N sends the port to key-server-setup; every other form is a usage error (2) and calls nothing" {
  stub_script
  export HPS_KEY_SERVER_SETUP=$TEST_DIR/stub
  run bash "$KSR" setup --port 7500
  [ "$status" -eq 0 ]
  run bash "$KSR" setup --port 1024
  [ "$status" -eq 0 ]
  run bash "$KSR" setup --port 65535
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_DIR/stub.log")" = "--key-dir $HPS_PERSIST/tang --port 7500"$'\n'"--key-dir $HPS_PERSIST/tang --port 1024"$'\n'"--key-dir $HPS_PERSIST/tang --port 65535" ]
  local bad
  for bad in "setup --port" "setup --port 80" "setup --port 1023" "setup --port 65536" "setup --port 99999" "setup --port 100000" "setup --port 75x0" "setup --port -7500" \
    "setup --port +7500" "setup --port 7500.0" "setup --port 7500 --name x" "setup --port 7500 7501" "setup --port=7500" "setup 7500" "setup --name x" \
    "status --port 7500" "status 7500" "--port 7500" "setup --port 0x1F90"; do
    # shellcheck disable=SC2086  # the words are the test
    run bash "$KSR" $bad
    [ "$status" -eq 2 ] || { echo "$bad: $status"; false; }
  done
  run bash "$KSR" setup --port ""
  [ "$status" -eq 2 ]
  [ "$(wc -l < "$TEST_DIR/stub.log")" -eq 3 ]
}

@test "key-server-remote: setup --port N --keep-port M sends both; a bad M, M equal to N and --keep-port alone are usage errors (2)" {
  stub_script
  export HPS_KEY_SERVER_SETUP=$TEST_DIR/stub
  run bash "$KSR" setup --port 7500 --keep-port 80
  [ "$status" -eq 0 ]
  run bash "$KSR" setup --port 7500 --keep-port 7501
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_DIR/stub.log")" = "--key-dir $HPS_PERSIST/tang --port 7500 --keep-port 80"$'\n'"--key-dir $HPS_PERSIST/tang --port 7500 --keep-port 7501" ]
  local bad
  for bad in "setup --port 7500 --keep-port 7500" "setup --port 7500 --keep-port 81" "setup --port 7500 --keep-port 1023" "setup --port 7500 --keep-port 65536" \
    "setup --port 7500 --keep-port x" "setup --port 7500 --keep-port" "setup --port 7500 --keep-port -80" "setup --port 7500 --keep-port 80 80" \
    "setup --keep-port 80" "setup --keep-port 80 --port 7500" "setup --port 7500 --keep 80" "setup --port 7500 --keep-port=80" "status --keep-port 80"; do
    # shellcheck disable=SC2086  # the words are the test
    run bash "$KSR" $bad
    [ "$status" -eq 2 ] || { echo "$bad: $status"; false; }
  done
  [ "$(wc -l < "$TEST_DIR/stub.log")" -eq 2 ]
}

@test "the allowlist names the two wrappers and neither state-key nor key-server-setup" {
  run grep -E '^(state-key-remote|key-server-remote) profile=bootstrap$' "$ROOT/bootstrap/allowlist"
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | wc -l)" -eq 2 ]
  run grep -E '^(state-key|key-server-setup)([[:space:]]|$)' "$ROOT/bootstrap/allowlist"
  [ "$status" -eq 1 ]
}
