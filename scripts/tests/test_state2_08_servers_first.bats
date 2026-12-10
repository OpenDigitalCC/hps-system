#!/usr/bin/env bats
# shellcheck disable=SC2016
#
# state-key servers URL... on a host that has no state.jwe and no volume yet (deployed with no --key-server, before init):
# the first key server list is written to bootstrap.conf (the old file kept as .prev) after every URL answered, nothing is
# wrapped, and the output says that init is next. The cases with a state.jwe or with a volume and no state.jwe are those of
# test_state2_07_servers.bats and are only checked here to be unchanged. Fakes of the state2 tests (state2_helpers).

bats_require_minimum_version 1.5.0
load state2_helpers

setup() {
  state2_setup
  CONF_FILE=$HPS_PERSIST/bootstrap.conf
  # a host deployed with no --key-server: the conf has no KEY_SERVERS line
  state2_conf "# settings of this host" "RETRY_SECONDS=20" "SOMETHING_ELSE=kept as it is"
  cp -p "$CONF_FILE" "$TEST_DIR/conf.before"
  : > "$W/calls.log"
}

teardown() {
  state2_teardown
}

nothing_written() {
  cmp "$CONF_FILE" "$TEST_DIR/conf.before"
  [ ! -e "$CONF_FILE.prev" ]
  [ ! -e "$HPS_PERSIST/state.jwe" ]
  run ls "$HPS_PERSIST"
  [[ "$output" != *".new."* ]]
  [[ "$output" != *".undo."* ]]
  [[ "$output" != *".tmp."* ]]
  run grep -c '^clevis encrypt' "$W/calls.log"
  [ "$output" = 0 ]
  state2_keydir_gone
}

@test "servers on a fresh host: init refuses with no key server, servers writes the list and keeps the old conf as .prev" {
  run timeout 30 bash "$SK" init --generate
  [ "$status" -eq 3 ]
  [[ "$output" == *"KEY_SERVERS is empty"* ]]
  run timeout 30 bash "$SK" servers http://tang-a.local http://tang-b.local
  [ "$status" -eq 0 ]
  grep -qxF 'KEY_SERVERS="http://tang-a.local http://tang-b.local"' "$CONF_FILE"
  cmp "$CONF_FILE.prev" "$TEST_DIR/conf.before"
  grep -vF 'KEY_SERVERS=' "$CONF_FILE" > "$TEST_DIR/rest.after"
  cmp "$TEST_DIR/rest.after" "$TEST_DIR/conf.before"
  [ ! -e "$HPS_PERSIST/state.jwe" ]
  [ ! -e "$HPS_PERSIST/state.jwe.prev" ]
  run grep -c '^clevis encrypt' "$W/calls.log"
  [ "$output" = 0 ]
  state2_keydir_gone
}

@test "servers on a fresh host: the output names init as the next step and says nothing was wrapped" {
  run timeout 30 bash "$SK" servers http://tang-a.local
  [ "$status" -eq 0 ]
  [[ "$output" == *"key server http://tang-a.local answers"* ]]
  [[ "$output" == *"nothing was wrapped: run state-key init next"* ]]
  [ "$(printf '%s\n' "$output" | grep -c 'init next')" -eq 1 ]
}

@test "servers on a fresh host, then init succeeds" {
  run timeout 30 bash "$SK" servers http://tang-a.local http://tang-b.local
  [ "$status" -eq 0 ]
  state2_key k1 11
  state2_init k1
  [ -f "$HPS_PERSIST/state.jwe" ]
  run timeout 30 bash "$SK" status
  [[ "$output" == *"key server:    http://tang-a.local reachable"* ]]
  state2_assert_key_not_in_calls k1
}

@test "servers on a fresh host: a URL that does not answer is refused (3) and nothing is written" {
  printf '%s\n' http://tang-a.local > "$W/up"
  run timeout 30 bash "$SK" servers http://tang-a.local http://tang-c.local
  [ "$status" -eq 3 ]
  [[ "$output" == *"http://tang-c.local does not answer"* ]]
  [[ "$output" == *"nothing was changed"* ]]
  nothing_written
}

@test "servers on a fresh host: a bad URL and a duplicate are refused (3), nothing is written" {
  run timeout 30 bash "$SK" servers http://tang-a.local "https://tang-c.local"
  [ "$status" -eq 3 ]
  nothing_written
  run timeout 30 bash "$SK" servers http://tang-a.local http://tang-a.local
  [ "$status" -eq 3 ]
  nothing_written
}

@test "servers on a fresh host: no state device is refused (3) as before" {
  rm -f "$W/exists.fake-state"
  run timeout 30 bash "$SK" servers http://tang-a.local
  [ "$status" -eq 3 ]
  [[ "$output" == *"does not exist"* ]]
  nothing_written
}

@test "servers with a state.jwe rewraps as before (the old wrap kept as .prev)" {
  run timeout 30 bash "$SK" servers http://tang-a.local http://tang-b.local
  [ "$status" -eq 0 ]
  state2_key k1 11
  state2_init k1
  cp -p "$CONF_FILE" "$TEST_DIR/conf.second"
  cp -p "$HPS_PERSIST/state.jwe" "$TEST_DIR/jwe.before"
  run timeout 30 bash "$SK" servers http://tang-a.local http://tang-c.local
  [ "$status" -eq 0 ]
  [[ "$output" == *"rewrapped"* ]]
  [[ "$output" != *"run state-key init next"* ]]
  cmp "$CONF_FILE.prev" "$TEST_DIR/conf.second"
  cmp "$HPS_PERSIST/state.jwe.prev" "$TEST_DIR/jwe.before"
}

@test "servers with a volume and no state.jwe (a lost wrap) is still refused (3), nothing is changed" {
  run timeout 30 bash "$SK" servers http://tang-a.local
  [ "$status" -eq 0 ]
  state2_key k1 11
  state2_init k1
  rm -f "$HPS_PERSIST/state.jwe"
  cp -p "$CONF_FILE" "$TEST_DIR/conf.second"
  run timeout 30 bash "$SK" servers http://tang-b.local
  [ "$status" -eq 3 ]
  [[ "$output" == *"no wrapped key"* ]]
  cmp "$CONF_FILE" "$TEST_DIR/conf.second"
  [ ! -e "$HPS_PERSIST/state.jwe" ]
}
