#!/usr/bin/env bats
#
# state-key status: the facts, the policy read from the JWE header, and no secret anywhere: a known key is
# fed through every verb and its base64, hex and raw forms are searched for in all output, every recorded
# argument list and every file the scripts leave behind.

bats_require_minimum_version 1.5.0
load state2_helpers

setup() {
  state2_setup
  state2_key k1 11
  state2_key k2 22
  state2_init k1
  : > "$W/calls.log"
}

teardown() {
  state2_teardown
}

@test "status, closed: device, LUKS2, one key slot, closed, not mounted, the jwe files, servers reachable" {
  run bash "$SK" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"luks2:         yes"* ]]
  [[ "$output" == *"key slots:     1 in use"* ]]
  [[ "$output" == *"volume:        closed"* ]]
  [[ "$output" == *"mounted:       no"* ]]
  [[ "$output" == *"state.jwe:     present"* ]]
  [[ "$output" == *"state.jwe.new: absent"* ]]
  [[ "$output" == *"state.jwe.prev: absent"* ]]
  [[ "$output" == *"policy:        threshold 1 of 2 (from the jwe)"* ]]
  [[ "$output" == *"key server:    http://tang-a.local reachable"* ]]
  state2_keydir_gone
}

@test "status, open and rotating: open, mounted, two slots, .new present; an unreachable server is shown" {
  run timeout 30 bash "$SK" open
  run timeout 30 bash "$SK" rotate-add --key-file "$KD/k2"
  grep -vx 'http://tang-b.local' "$W/up" > "$W/up.new"
  mv "$W/up.new" "$W/up"
  run bash "$SK" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"volume:        open as hps-state"* ]]
  [[ "$output" == *"mounted:       yes"* ]]
  [[ "$output" == *"key slots:     2 in use"* ]]
  [[ "$output" == *"state.jwe.new: present"* ]]
  [[ "$output" == *"key server:    http://tang-b.local unreachable"* ]]
}

@test "status --json is valid JSON with the same facts" {
  run bash "$SK" status --json
  [ "$status" -eq 0 ]
  echo "$output" | jq -e . > /dev/null
  [ "$(echo "$output" | jq -r .luks2)" = yes ]
  [ "$(echo "$output" | jq -r .key_slots)" = 1 ]
  [ "$(echo "$output" | jq -r .open)" = no ]
  [ "$(echo "$output" | jq -r .policy_source)" = jwe ]
  [ "$(echo "$output" | jq -r '.servers | length')" = 2 ]
  [ "$(echo "$output" | jq -r '.servers[0].state')" = reachable ]
}

@test "status reads the policy from the JWE, not the configuration, when it can" {
  state2_conf "KEY_SERVERS=http://tang-c.local"
  run bash "$SK" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"from the jwe"* ]]
  [[ "$output" == *"tang-a.local"* ]]
  [[ "$output" == *"tang-b.local"* ]]
  [[ "$output" != *"tang-c.local"* ]]
}

@test "status reads threshold 2 of 3 from the JWE of a three-server wrap" {
  state2_conf "KEY_SERVERS=http://tang-a.local http://tang-b.local http://tang-c.local"
  run timeout 30 bash "$SK" rewrap
  [ "$status" -eq 0 ]
  state2_conf "KEY_SERVERS=http://tang-d.local"
  run bash "$SK" status
  [[ "$output" == *"threshold 2 of 3 (from the jwe)"* ]]
}

@test "status falls back to the configuration with no JWE, or an unreadable one" {
  rm "$HPS_PERSIST/state.jwe"
  run bash "$SK" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"(from the configuration)"* ]]
  [[ "$output" == *"state.jwe:     absent"* ]]
  echo garbage > "$HPS_PERSIST/state.jwe"
  run bash "$SK" status
  [[ "$output" == *"(from the configuration)"* ]]
}

@test "status with no device: says so, exit 0" {
  rm "$W/exists.fake-state"
  run bash "$SK" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"(no)"* ]]
}

@test "status: bad arguments are usage errors (2)" {
  run bash "$SK" status --yaml
  [ "$status" -eq 2 ]
  run bash "$SK" status --json extra
  [ "$status" -eq 2 ]
}

@test "no secret anywhere: every verb is run with known keys and their forms are searched for" {
  local out="$TEST_DIR/all.out"
  : > "$out"
  run timeout 30 bash "$SK" check; echo "$output" >> "$out"
  run bash "$SK" status; echo "$output" >> "$out"
  run bash "$SK" status --json; echo "$output" >> "$out"
  run bash "$SK" unwrap --check; echo "$output" >> "$out"
  run timeout 30 bash "$SK" open; echo "$output" >> "$out"
  run bash "$SK" is-open; echo "$output" >> "$out"
  run timeout 30 bash "$SK" rotate-add --key-file "$KD/k2"; echo "$output" >> "$out"
  run timeout 30 bash "$SK" rotate-prove; echo "$output" >> "$out"
  run timeout 30 bash "$SK" rotate-abort; echo "$output" >> "$out"
  run timeout 30 bash "$SK" rotate-add --key-file "$KD/k2"; echo "$output" >> "$out"
  run timeout 30 bash "$SK" rotate-finish; echo "$output" >> "$out"
  run timeout 30 bash "$SK" rewrap; echo "$output" >> "$out"
  run timeout 30 bash "$SK" close; echo "$output" >> "$out"
  base64 -w0 "$KD/k2" > "$TEST_DIR/stdin"
  run timeout 30 bash "$SK" open --recovery < "$TEST_DIR/stdin"; echo "$output" >> "$out"
  [ "$(wc -l < "$out")" -gt 20 ]
  local k
  for k in k1 k2; do
    ! grep -qF "$(state2_hex "$KD/$k")" "$out"
    ! grep -qF "$(state2_b64 "$KD/$k")" "$out"
    ! grep -qF "$(state2_hex "$KD/$k")" "$W/calls.log"
    ! grep -qF "$(state2_b64 "$KD/$k")" "$W/calls.log"
    # the raw bytes (a run of 32 identical bytes) in no output, argument list or file left behind
    ! grep -qaF "$(head -c 8 "$KD/$k")" "$out"
    ! grep -qaF "$(head -c 8 "$KD/$k")" "$W/calls.log"
    run grep -rlaF "$(state2_b64 "$KD/$k")" "$HPS_PERSIST" "$HPS_RUN"
    [ "$status" -ne 0 ]
    run grep -rlaF "$(head -c 8 "$KD/$k")" "$HPS_PERSIST" "$HPS_RUN"
    [ "$status" -ne 0 ]
  done
  state2_keydir_gone
}

@test "the calls the script makes carry no key: only file paths on the tmpfs" {
  run timeout 30 bash "$SK" open
  run timeout 30 bash "$SK" rotate-add --key-file "$KD/k2"
  local line
  while IFS= read -r line; do
    case $line in
      "cryptsetup open "* | "cryptsetup luksAddKey "* | "cryptsetup luksRemoveKey "*)
        [[ $line == *"$HPS_RUN/hps-state-key/"* || $line == *"$KD/"* || $line == *--test-passphrase* ]] || { echo "key file not on the tmpfs: $line"; return 1; }
        ;;
    esac
  done < "$W/calls.log"
}
