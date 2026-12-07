#!/usr/bin/env bats
# shellcheck disable=SC2016
#
# state-key servers URL...: the key server list of a deployed host changes without a redeploy. The conf and state.jwe
# change together or not at all. Fakes of the state2 tests (state2_helpers); the real cryptsetup, clevis and curl are
# never run. state-key-remote servers: only URL-shaped arguments reach state-key.

bats_require_minimum_version 1.5.0
load state2_helpers

setup() {
  state2_setup
  SKR=$ROOT/bootstrap/scripts/state-key-remote
  CONF_FILE=$HPS_PERSIST/bootstrap.conf
  # a conf with lines of other scripts, a comment and a blank line around KEY_SERVERS
  state2_conf "# settings of this host" "RETRY_SECONDS=20" 'KEY_SERVERS="http://tang-a.local http://tang-b.local"' "" "SOMETHING_ELSE=kept as it is"
  state2_key k1 11
  state2_init k1
  cp -p "$CONF_FILE" "$TEST_DIR/conf.before"
  cp -p "$HPS_PERSIST/state.jwe" "$TEST_DIR/jwe.before"
  : > "$W/calls.log"
}

teardown() {
  state2_teardown
}

# nothing_changed: conf and state.jwe are as they were, no .prev of the conf, no temporary file, no wrap made.
nothing_changed() {
  cmp "$CONF_FILE" "$TEST_DIR/conf.before"
  cmp "$HPS_PERSIST/state.jwe" "$TEST_DIR/jwe.before"
  [ ! -e "$CONF_FILE.prev" ]
  [ ! -e "$HPS_PERSIST/state.jwe.prev" ]
  run ls "$HPS_PERSIST"
  [[ "$output" != *".new."* ]]
  [[ "$output" != *".undo."* ]]
  [[ "$output" != *".tmp."* ]]
  run grep -c '^clevis encrypt' "$W/calls.log"
  [ "$output" = 0 ]
  state2_keydir_gone
}

@test "servers: conf rewritten, the old conf kept as .prev, state.jwe rewrapped and proved, the old one kept as .prev" {
  printf '%s\n' http://tang-a.local http://tang-b.local http://tang-c.local:7500 > "$W/up"
  run timeout 30 bash "$SK" servers http://tang-a.local http://tang-c.local:7500
  [ "$status" -eq 0 ]
  printf '%s\n' http://tang-a.local http://tang-c.local:7500 > "$W/up"
  grep -qxF 'KEY_SERVERS="http://tang-a.local http://tang-c.local:7500"' "$CONF_FILE"
  cmp "$CONF_FILE.prev" "$TEST_DIR/conf.before"
  cmp "$HPS_PERSIST/state.jwe.prev" "$TEST_DIR/jwe.before"
  [[ "$output" == *"the new wrap is proved"* ]]
  [[ "$output" == *"rewrapped"* ]]
  run ! cmp -s "$HPS_PERSIST/state.jwe" "$TEST_DIR/jwe.before"
  # the new wrap is for the new list: tang-b is no longer needed, the volume opens with a and c only
  run timeout 30 bash "$SK" status
  [[ "$output" == *"key server:    http://tang-c.local:7500 reachable"* ]]
  [[ "$output" != *"tang-b"* ]]
  run timeout 30 bash "$SK" open --once
  [ "$status" -eq 0 ]
  [ -f "$W/active.hps-state" ]
  state2_keydir_gone
}

@test "servers: every other line of bootstrap.conf is kept byte for byte" {
  run timeout 30 bash "$SK" servers http://tang-c.local
  [ "$status" -eq 0 ]
  grep -vF 'KEY_SERVERS=' "$CONF_FILE" > "$TEST_DIR/rest.after"
  grep -vF 'KEY_SERVERS=' "$TEST_DIR/conf.before" > "$TEST_DIR/rest.before"
  cmp "$TEST_DIR/rest.after" "$TEST_DIR/rest.before"
  [ "$(wc -l < "$CONF_FILE")" -eq "$(wc -l < "$TEST_DIR/conf.before")" ]
  [ "$(stat -c %a "$CONF_FILE")" = "$(stat -c %a "$TEST_DIR/conf.before")" ]
}

@test "servers: a conf whose last line has no newline keeps that line as it was; a conf with no KEY_SERVERS line gets one" {
  printf 'STATE_DEVICE=%s\nSTATE_MOUNT=%s/mnt/state\nKEY_SERVERS="http://tang-a.local http://tang-b.local"\nRETRY_SECONDS=20' "$DEV" "$TEST_DIR" > "$CONF_FILE"
  run timeout 30 bash "$SK" servers http://tang-c.local
  [ "$status" -eq 0 ]
  [ "$(tail -c 16 "$CONF_FILE")" = "RETRY_SECONDS=20" ]
  grep -qxF 'KEY_SERVERS="http://tang-c.local"' "$CONF_FILE"
  printf 'STATE_DEVICE=%s\nSTATE_MOUNT=%s/mnt/state\nRETRY_SECONDS=20\n' "$DEV" "$TEST_DIR" > "$CONF_FILE"
  run timeout 30 bash "$SK" servers http://tang-c.local
  [ "$status" -eq 0 ]
  [ "$(tail -n 1 "$CONF_FILE")" = 'KEY_SERVERS="http://tang-c.local"' ]
  grep -qxF 'RETRY_SECONDS=20' "$CONF_FILE"
}

@test "servers: a new key server that does not answer: refused before anything is changed (1)" {
  printf '%s\n' http://tang-a.local http://tang-b.local > "$W/up"
  run timeout 30 bash "$SK" servers http://tang-a.local http://tang-c.local
  [ "$status" -eq 1 ]
  [[ "$output" == *"http://tang-c.local does not answer"* ]]
  [[ "$output" == *"nothing was changed"* ]]
  nothing_changed
}

@test "servers: the present key cannot be unwrapped: nothing is changed (1)" {
  printf '%s\n' http://tang-c.local http://tang-d.local > "$W/up"
  run timeout 30 bash "$SK" servers http://tang-c.local http://tang-d.local
  [ "$status" -eq 1 ]
  [[ "$output" == *"did not unwrap"* ]]
  nothing_changed
}

@test "servers: the present key does not open the volume: refused (3), nothing is changed" {
  : > "$W/fail_decrypt_wrong"
  run timeout 30 bash "$SK" servers http://tang-c.local
  [ "$status" -eq 3 ]
  [[ "$output" == *"does not open the volume"* ]]
  nothing_changed
}

@test "servers: the rewrap fails after the conf was written: the old conf is back, the old state.jwe is in place, and the output says so" {
  : > "$W/fail_encrypt"
  run timeout 30 bash "$SK" servers http://tang-a.local http://tang-c.local
  [ "$status" -eq 1 ]
  [[ "$output" == *"KEY_SERVERS of $CONF_FILE is now: http://tang-a.local http://tang-c.local"* ]]
  [[ "$output" == *"clevis encrypt failed"* ]]
  [[ "$output" == *"restored: $CONF_FILE is the old file again; state.jwe was not replaced, so conf and state.jwe agree"* ]]
  cmp "$CONF_FILE" "$TEST_DIR/conf.before"
  cmp "$HPS_PERSIST/state.jwe" "$TEST_DIR/jwe.before"
  [ ! -e "$CONF_FILE.prev" ]
  [ ! -e "$HPS_PERSIST/state.jwe.prev" ]
  run ls "$HPS_PERSIST"
  [[ "$output" != *".undo."* ]]
  [[ "$output" != *".new."* ]]
  [[ "$output" != *".tmp."* ]]
  state2_keydir_gone
}

@test "servers: a bad URL, an option, a bare name, this host, a duplicate: each refused (3), nothing is changed" {
  local own bad
  own=$(hostname -s)
  for bad in "https://tang-c.local" "tang-c.local" "http://tang-c.local/adv" "http://" "--yes" "http://localhost" "http://127.0.0.1:81" "http://$own.local" "http://$own:8080"; do
    run timeout 30 bash "$SK" servers http://tang-c.local "$bad"
    [ "$status" -eq 3 ] || { echo "$bad: $status: $output"; return 1; }
    nothing_changed
  done
  run timeout 30 bash "$SK" servers http://tang-c.local http://tang-c.local
  [ "$status" -eq 3 ]
  [[ "$output" == *"lists http://tang-c.local twice"* ]]
  nothing_changed
}

@test "servers: a list shorter than KEY_THRESHOLD: refused (3), nothing is changed" {
  state2_conf "KEY_SERVERS=http://tang-a.local http://tang-b.local" "KEY_THRESHOLD=2"
  cp -p "$CONF_FILE" "$TEST_DIR/conf.before"
  run timeout 30 bash "$SK" servers http://tang-c.local
  [ "$status" -eq 3 ]
  [[ "$output" == *"shorter than the threshold"* ]]
  nothing_changed
  run timeout 30 bash "$SK" servers http://tang-c.local http://tang-d.local
  [ "$status" -eq 0 ]
  grep -qxF 'KEY_THRESHOLD=2' "$CONF_FILE"
}

@test "servers: no URL is a usage error (2); a host with no state.jwe is refused (3)" {
  run bash "$SK" servers
  [ "$status" -eq 2 ]
  rm -f "$HPS_PERSIST/state.jwe"
  run timeout 30 bash "$SK" servers http://tang-c.local
  [ "$status" -eq 3 ]
  [[ "$output" == *"no wrapped key"* ]]
  cmp "$CONF_FILE" "$TEST_DIR/conf.before"
}

@test "servers: the key is in no argument, no output line and no file left behind" {
  run timeout 30 bash "$SK" servers http://tang-a.local http://tang-c.local
  [ "$status" -eq 0 ]
  local hex b64
  hex=$(state2_hex "$KD/k1")
  b64=$(state2_b64 "$KD/k1")
  [[ "$output" != *"$hex"* ]]
  [[ "$output" != *"$b64"* ]]
  state2_assert_key_not_in_calls k1
  run grep -rlF -e "$hex" -e "$b64" "$HPS_PERSIST" "$HPS_RUN"
  [ "$status" -eq 1 ]
  state2_keydir_gone
}

# ---- state-key-remote servers

stub_script() {
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s"\nexit "${STUB_RC:-0}"\n' "$TEST_DIR/stub.log" > "$TEST_DIR/stub"
  chmod +x "$TEST_DIR/stub"
  export HPS_STATE_KEY=$TEST_DIR/stub
}

@test "state-key-remote servers: URL-shaped arguments are passed on, in order, to state-key servers" {
  stub_script
  run bash "$SKR" servers http://tang-a.local http://192.0.2.7:7500
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_DIR/stub.log")" = "servers http://tang-a.local http://192.0.2.7:7500" ]
}

@test "state-key-remote servers: at most 8 URLs; a ninth is refused (3) and state-key is not run" {
  stub_script
  run bash "$SKR" servers http://a1 http://a2 http://a3 http://a4 http://a5 http://a6 http://a7 http://a8
  [ "$status" -eq 0 ]
  rm -f "$TEST_DIR/stub.log"
  run bash "$SKR" servers http://a1 http://a2 http://a3 http://a4 http://a5 http://a6 http://a7 http://a8 http://a9
  [ "$status" -eq 3 ]
  [ ! -e "$TEST_DIR/stub.log" ]
}

@test "state-key-remote servers: any argument that is not a URL is refused (3) before state-key runs" {
  stub_script
  local bad
  for bad in "https://tang-a.local" "tang-a.local" "--yes" "-h" "http://tang-a.local/x" "http://a;b" 'http://a$(id)' "http://a b" "" "http://tang-a.local:abc" "http://-a" "http://a.local:123456"; do
    run bash "$SKR" servers http://tang-b.local "$bad"
    [ "$status" -eq 3 ] || { echo "[$bad]: $status"; return 1; }
    run bash "$SKR" servers "$bad"
    [ "$status" -eq 3 ] || { echo "[$bad] alone: $status"; return 1; }
  done
  [ ! -e "$TEST_DIR/stub.log" ]
}

@test "state-key-remote servers: no URL is a usage error (2); check, init and status still take no argument" {
  stub_script
  run bash "$SKR" servers
  [ "$status" -eq 2 ]
  run bash "$SKR" check http://tang-a.local
  [ "$status" -eq 2 ]
  run bash "$SKR" status http://tang-a.local
  [ "$status" -eq 2 ]
  run bash "$SKR" init http://tang-a.local
  [ "$status" -eq 2 ]
  [ ! -e "$TEST_DIR/stub.log" ]
}

@test "state-key-remote servers: the exit of state-key is passed on" {
  stub_script
  STUB_RC=3 run bash "$SKR" servers http://tang-a.local
  [ "$status" -eq 3 ]
  STUB_RC=1 run bash "$SKR" servers http://tang-a.local
  [ "$status" -eq 1 ]
}
