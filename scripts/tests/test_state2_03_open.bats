#!/usr/bin/env bats
#
# state-key open, close, unwrap --check, is-open: the unlock sequence of the design against fake commands.

bats_require_minimum_version 1.5.0
load state2_helpers

setup() {
  state2_setup
  state2_key k1 11
  state2_init k1
  : > "$W/calls.log"
}

teardown() {
  state2_teardown
}

mounted() {
  grep -qF "$TEST_DIR/mnt/state" "$W/mounts"
}

@test "open: the wrapped key opens the volume and it is mounted at STATE_MOUNT (created)" {
  run timeout 30 bash "$SK" open
  [ "$status" -eq 0 ]
  [ -e "$W/active.hps-state" ]
  mounted
  [ -d "$TEST_DIR/mnt/state" ]
  [[ "$output" != *"waiting for key servers"* ]]
  state2_keydir_gone
  state2_assert_key_not_in_calls k1
}

@test "open: already open and mounted says so, exit 0, no second open" {
  run timeout 30 bash "$SK" open
  [ "$status" -eq 0 ]
  : > "$W/calls.log"
  run timeout 30 bash "$SK" open
  [ "$status" -eq 0 ]
  [[ "$output" == *"already open and mounted"* ]]
  run grep -E '^(cryptsetup open|clevis decrypt|mount )' "$W/calls.log"
  [ "$status" -ne 0 ]
}

@test "open: open but not mounted is only mounted" {
  touch "$W/active.hps-state"
  run timeout 30 bash "$SK" open
  [ "$status" -eq 0 ]
  mounted
  run grep -E '^(cryptsetup open|clevis decrypt)' "$W/calls.log"
  [ "$status" -ne 0 ]
}

@test "open --once: open, not mounted and no state.jwe is an init's volume: not mounted, exit 1" {
  rm "$HPS_PERSIST/state.jwe"
  touch "$W/active.hps-state"
  run timeout 30 bash "$SK" open --once
  [ "$status" -eq 1 ]
  [[ "$output" == *"an init has it"* ]]
  run grep -E '^mount ' "$W/calls.log"
  [ "$status" -ne 0 ]
  ! mounted
}

@test "open --once: open and mounted with no state.jwe is already open, exit 0" {
  run timeout 30 bash "$SK" open
  [ "$status" -eq 0 ]
  rm "$HPS_PERSIST/state.jwe"
  : > "$W/calls.log"
  run timeout 30 bash "$SK" open --once
  [ "$status" -eq 0 ]
  [[ "$output" == *"already open and mounted"* ]]
  mounted
}

@test "open: retries every RETRY_SECONDS (default 15) printing 'waiting for key servers' until a server answers" {
  : > "$W/up"
  printf '%s\n' http://tang-b.local > "$W/up.later"
  echo 'cp "$W/up.later" "$W/up"' > "$W/on_sleep.2"
  run timeout 30 bash "$SK" open
  [ "$status" -eq 0 ]
  [ "$(grep -c 'waiting for key servers' <<< "$output")" -eq 2 ]
  [ "$(grep -c '^sleep 15$' "$W/calls.log")" -eq 2 ]
  mounted
  state2_keydir_gone
}

@test "open: RETRY_SECONDS from the configuration" {
  state2_conf "KEY_SERVERS=http://tang-a.local http://tang-b.local" "RETRY_SECONDS=3"
  : > "$W/up"
  echo 'printf "%s\n" http://tang-a.local > "$W/up"' > "$W/on_sleep.1"
  run timeout 30 bash "$SK" open
  [ "$status" -eq 0 ]
  grep -qx 'sleep 3' "$W/calls.log"
}

@test "open --once: one pass, exit 1 when the volume did not open, no sleep" {
  : > "$W/up"
  run timeout 30 bash "$SK" open --once
  [ "$status" -eq 1 ]
  [[ "$output" == *"waiting for key servers"* ]]
  run grep '^sleep' "$W/calls.log"
  [ "$status" -ne 0 ]
  [ ! -e "$W/active.hps-state" ]
  state2_keydir_gone
}

@test "open --once with the servers up: opens, exit 0" {
  run timeout 30 bash "$SK" open --once
  [ "$status" -eq 0 ]
  mounted
}

@test "open: the recovery device with a raw 32-byte state.key opens the volume, read-only mount, unmounted again" {
  : > "$W/up"
  echo /dev/fakerec > "$W/label.hps-recovery"
  touch "$W/recdev.fakerec"
  mkdir "$W/recfs.fakerec"
  cp "$KD/k1" "$W/recfs.fakerec/state.key"
  run timeout 30 bash "$SK" open --once
  [ "$status" -eq 0 ]
  mounted
  [[ "$output" == *"waiting for key servers"* ]]
  grep -q '^blkid -o device -t LABEL=hps-recovery$' "$W/calls.log"
  grep -q '^mount -o ro,nodev,nosuid,noexec /dev/fakerec ' "$W/calls.log"
  grep -q '^umount .*recovery-mnt$' "$W/calls.log"
  ! grep -q 'fakerec' "$W/mounts"
  state2_keydir_gone
  state2_assert_key_not_in_calls k1
}

@test "open: a recovery device key given as base64 (with a newline) is accepted" {
  : > "$W/up"
  echo /dev/fakerec > "$W/label.hps-recovery"
  touch "$W/recdev.fakerec"
  mkdir "$W/recfs.fakerec"
  base64 -w0 "$KD/k1" > "$W/recfs.fakerec/state.key"
  echo >> "$W/recfs.fakerec/state.key"
  run timeout 30 bash "$SK" open --once
  [ "$status" -eq 0 ]
  mounted
}

@test "open: a recovery device that appears while waiting is taken at the next pass" {
  : > "$W/up"
  echo 'echo /dev/fakerec > "$W/label.hps-recovery"; touch "$W/recdev.fakerec"; mkdir -p "$W/recfs.fakerec"; cp "$KD/k1" "$W/recfs.fakerec/state.key"' > "$W/on_sleep.1"
  run timeout 30 bash "$SK" open
  [ "$status" -eq 0 ]
  mounted
  [ "$(grep -c 'waiting for key servers' <<< "$output")" -eq 2 ]
}

@test "open: a recovery key that is not 32 bytes is refused without being tried" {
  : > "$W/up"
  echo /dev/fakerec > "$W/label.hps-recovery"
  touch "$W/recdev.fakerec"
  mkdir "$W/recfs.fakerec"
  head -c 31 "$KD/k1" > "$W/recfs.fakerec/state.key"
  run timeout 30 bash "$SK" open --once
  [ "$status" -eq 1 ]
  [[ "$output" == *"not tried"* ]]
  run grep '^cryptsetup open' "$W/calls.log"
  [ "$status" -ne 0 ]
  # base64 of 31 bytes
  base64 -w0 "$W/recfs.fakerec/state.key" > "$W/recfs.fakerec/state.key.b"
  mv "$W/recfs.fakerec/state.key.b" "$W/recfs.fakerec/state.key"
  run timeout 30 bash "$SK" open --once
  [ "$status" -eq 1 ]
  run grep '^cryptsetup open' "$W/calls.log"
  [ "$status" -ne 0 ]
  state2_keydir_gone
}

@test "open: a recovery device with a wrong 32-byte key: the volume refuses, exit 1" {
  : > "$W/up"
  echo /dev/fakerec > "$W/label.hps-recovery"
  touch "$W/recdev.fakerec"
  mkdir "$W/recfs.fakerec"
  state2_key wrong 22
  cp "$KD/wrong" "$W/recfs.fakerec/state.key"
  run timeout 30 bash "$SK" open --once
  [ "$status" -eq 1 ]
  [[ "$output" == *"refused the key on the recovery device"* ]]
  [ ! -e "$W/active.hps-state" ]
}

@test "open: a recovery device without state.key, or one that cannot be mounted, is skipped" {
  : > "$W/up"
  printf '%s\n' /dev/fakerec /dev/fakeother > "$W/label.hps-recovery"
  touch "$W/recdev.fakerec"
  mkdir "$W/recfs.fakerec"
  run timeout 30 bash "$SK" open --once
  [ "$status" -eq 1 ]
  [ -z "$(cat "$W/mounts")" ]
}

@test "open --recovery: the console key on standard input opens the volume" {
  : > "$W/up"
  base64 -w0 "$KD/k1" > "$TEST_DIR/stdin"
  echo >> "$TEST_DIR/stdin"
  run timeout 30 bash "$SK" open --recovery < "$TEST_DIR/stdin"
  [ "$status" -eq 0 ]
  mounted
  [[ "$output" != *"$(state2_b64 "$KD/k1")"* ]]
  state2_keydir_gone
  state2_assert_key_not_in_calls k1
}

@test "open --recovery: a key of the wrong length, or not base64, is refused (3) and not tried" {
  base64 -w0 "$KD/k1" | head -c 40 > "$TEST_DIR/stdin"
  run timeout 30 bash "$SK" open --recovery < "$TEST_DIR/stdin"
  [ "$status" -eq 3 ]
  head -c 31 "$KD/k1" | base64 -w0 > "$TEST_DIR/stdin"
  run timeout 30 bash "$SK" open --recovery < "$TEST_DIR/stdin"
  [ "$status" -eq 3 ]
  echo 'not base64 at all !!!' > "$TEST_DIR/stdin"
  run timeout 30 bash "$SK" open --recovery < "$TEST_DIR/stdin"
  [ "$status" -eq 3 ]
  { cat "$KD/k1"; printf x; } | base64 -w0 > "$TEST_DIR/stdin"
  run timeout 30 bash "$SK" open --recovery < "$TEST_DIR/stdin"
  [ "$status" -eq 3 ]
  : > "$TEST_DIR/stdin"
  run timeout 30 bash "$SK" open --recovery < "$TEST_DIR/stdin"
  [ "$status" -eq 3 ]
  run grep '^cryptsetup open' "$W/calls.log"
  [ "$status" -ne 0 ]
  [ ! -e "$W/active.hps-state" ]
  state2_keydir_gone
}

@test "open --recovery: a wrong key of the right length: exit 1" {
  state2_key wrong 22
  base64 -w0 "$KD/wrong" > "$TEST_DIR/stdin"
  run timeout 30 bash "$SK" open --recovery < "$TEST_DIR/stdin"
  [ "$status" -eq 1 ]
  [ ! -e "$W/active.hps-state" ]
}

@test "open: a mount that fails leaves the volume open and exits 1; the next open only mounts" {
  touch "$W/fail_mount"
  run timeout 30 bash "$SK" open
  [ "$status" -eq 1 ]
  [ -e "$W/active.hps-state" ]
  rm "$W/fail_mount"
  run timeout 30 bash "$SK" open
  [ "$status" -eq 0 ]
  mounted
}

@test "open: something else mounted at STATE_MOUNT is refused (3)" {
  touch "$W/active.hps-state"
  printf '%s\t%s\n' "$TEST_DIR/mnt/state" /dev/sdz9 >> "$W/mounts"
  run timeout 30 bash "$SK" open
  [ "$status" -eq 3 ]
}

@test "open with no state.jwe: only the fallbacks work and it says so" {
  rm "$HPS_PERSIST/state.jwe"
  run timeout 30 bash "$SK" open --once
  [ "$status" -eq 1 ]
  [[ "$output" == *"only the recovery fallbacks"* ]]
}

@test "close: unmounts and closes; a second close says already closed; busy is refused (3)" {
  run timeout 30 bash "$SK" open
  [ "$status" -eq 0 ]
  touch "$W/busy"
  run timeout 30 bash "$SK" close
  [ "$status" -eq 3 ]
  [ -e "$W/active.hps-state" ]
  mounted
  rm "$W/busy"
  run timeout 30 bash "$SK" close
  [ "$status" -eq 0 ]
  [ ! -e "$W/active.hps-state" ]
  ! mounted
  run timeout 30 bash "$SK" close
  [ "$status" -eq 0 ]
  [[ "$output" == *"already closed"* ]]
}

@test "close: refused (3) when the volume is open and busy but not mounted" {
  touch "$W/active.hps-state" "$W/busy"
  run timeout 30 bash "$SK" close
  [ "$status" -eq 3 ]
  [ -e "$W/active.hps-state" ]
}

@test "is-open: 1 when closed, 0 when open and mounted" {
  run bash "$SK" is-open
  [ "$status" -eq 1 ]
  run timeout 30 bash "$SK" open
  run bash "$SK" is-open
  [ "$status" -eq 0 ]
}

@test "unwrap --check: reports success without printing the key; failure when the servers are down (1); no file (3)" {
  run bash "$SK" unwrap --check
  [ "$status" -eq 0 ]
  [[ "$output" == *"unwrap ok: 32 bytes"* ]]
  [[ "$output" != *"$(state2_b64 "$KD/k1")"* ]]
  state2_keydir_gone
  : > "$W/up"
  run bash "$SK" unwrap --check
  [ "$status" -eq 1 ]
  touch "$W/fail_decrypt_wrong"
  printf '%s\n' http://tang-a.local > "$W/up"
  run bash "$SK" unwrap --check
  [ "$status" -eq 0 ]
  rm "$HPS_PERSIST/state.jwe"
  run bash "$SK" unwrap --check
  [ "$status" -eq 3 ]
}

@test "unwrap without --check is a usage error (2): the key is never printed" {
  run bash "$SK" unwrap
  [ "$status" -eq 2 ]
  run bash "$SK" unwrap --print
  [ "$status" -eq 2 ]
}

@test "unwrap --check: a result that is not 32 bytes is a failure (1)" {
  mv "$BIN/clevis" "$BIN/clevis.real"
  printf '#!/usr/bin/env bash\nhead -c 16 /dev/zero\n' > "$BIN/clevis"
  chmod +x "$BIN/clevis"
  run bash "$SK" unwrap --check
  [ "$status" -eq 1 ]
  [[ "$output" == *"not 32 bytes"* ]]
  state2_keydir_gone
}

@test "open: with two key servers the waiting line says any 1 opens the volume and names the recovery key server" {
  rm -f "$HPS_PERSIST/state.recovery"
  : > "$W/up"
  run timeout 30 bash "$SK" open --once
  [ "$status" -eq 1 ]
  [[ "$output" == *"waiting for key servers (fallback: 2 key servers, threshold 1: any 1 opens the volume; start the recovery key server to open it when the others are down)"* ]]
  [[ "$output" != *"add one at the console"* ]]
}

@test "open: with one key server and no recovery key the waiting line says there is no fallback and names state-key servers" {
  rm -f "$HPS_PERSIST/state.recovery"
  state2_conf "KEY_SERVERS=http://tang-a.local"
  : > "$W/up"
  run timeout 30 bash "$SK" open --once
  [ "$status" -eq 1 ]
  [[ "$output" == *"waiting for key servers (fallback: none; the volume has no fallback; the way is a second key server with state-key servers URL..."* ]]
}

@test "open: with one key server and a recovery key the waiting line says how to enter it" {
  state2_conf "KEY_SERVERS=http://tang-a.local"
  printf 'kind=slot\n' > "$HPS_PERSIST/state.recovery"
  : > "$W/up"
  run timeout 30 bash "$SK" open --once
  [ "$status" -eq 1 ]
  [[ "$output" == *"waiting for key servers (fallback: a recovery key exists (log in on the console and run: state-key open --recovery))"* ]]
}
