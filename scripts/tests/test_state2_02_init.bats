#!/usr/bin/env bats
#
# state-key init: refusals, the key never an argument, the clear key removed on success and at every
# failure point, the policy for one, two and three servers, the recovery key on the terminal only.

bats_require_minimum_version 1.5.0
load state2_helpers

setup() {
  state2_setup
  state2_key k1 11
}

teardown() {
  state2_teardown
}

@test "init with --key-file: LUKS2 volume with ext4 inside, closed again, state.jwe written, no recovery key printed" {
  run bash "$SK" init --yes --key-file "$KD/k1"
  [ "$status" -eq 0 ]
  [ -f "$HPS_PERSIST/state.jwe" ]
  [ -s "$HPS_PERSIST/state.jwe" ]
  [ -f "$W/hdr.fake-state" ]
  [ -f "$W/fs.hps-state" ]
  [ ! -e "$W/active.hps-state" ]
  grep -q "^cryptsetup luksFormat --type luks2 --pbkdf pbkdf2 --pbkdf-force-iterations 1000 --batch-mode --key-file .* $DEV\$" "$W/calls.log"
  grep -q "^mkfs.ext4 -q -L hps-state /dev/mapper/hps-state\$" "$W/calls.log"
  grep -q "^cryptsetup close hps-state\$" "$W/calls.log"
  [[ "$output" != *"RECOVERY KEY"* ]]
  [ "$(cat "$W/hdr.fake-state")" = "$(state2_hex "$KD/k1")" ]
  state2_keydir_gone
  [ ! -e "$HPS_PERSIST/state.jwe.prev" ]
  [ -z "$(ls "$HPS_PERSIST" | grep 'tmp')" ]
}

@test "init takes a bare partition (blkid -p ends 0 with the table's PART_ENTRY_ tags only): a single boot disk" {
  touch "$W/part.fake-state"
  run bash "$SK" init --yes --key-file "$KD/k1"
  [ "$status" -eq 0 ]
  [ -s "$HPS_PERSIST/state.jwe" ]
  [ -f "$W/hdr.fake-state" ]
}

@test "the key is never an argument (hex, base64 and raw), and never in the output" {
  run bash "$SK" init --yes --key-file "$KD/k1"
  [ "$status" -eq 0 ]
  state2_assert_key_not_in_calls k1
  [[ "$output" != *"$(state2_b64 "$KD/k1")"* ]]
  [[ "$output" != *"$(state2_hex "$KD/k1")"* ]]
}

@test "the wrapped key is proved by unwrapping before the device is touched" {
  run bash "$SK" init --yes --key-file "$KD/k1"
  [ "$status" -eq 0 ]
  local enc dec fmt
  enc=$(grep -n '^clevis encrypt' "$W/calls.log" | head -1 | cut -d: -f1)
  dec=$(grep -n '^clevis decrypt' "$W/calls.log" | head -1 | cut -d: -f1)
  fmt=$(grep -n '^cryptsetup luksFormat' "$W/calls.log" | head -1 | cut -d: -f1)
  [ "$enc" -lt "$dec" ]
  [ "$dec" -lt "$fmt" ]
}

@test "the policy: one server t=1, two t=1, three t=2, four t=2, explicit threshold kept" {
  local conf expect n=0
  local -a confs=(
    "KEY_SERVERS=http://tang-a.local"
    "KEY_SERVERS=http://tang-a.local http://tang-b.local"
    "KEY_SERVERS=http://tang-a.local http://tang-b.local http://tang-c.local"
    "KEY_SERVERS=http://tang-a.local http://tang-b.local http://tang-c.local http://tang-d.local"
  )
  local -a expects=(
    '{"t":1,"pins":{"tang":[{"url":"http://tang-a.local"}]}}'
    '{"t":1,"pins":{"tang":[{"url":"http://tang-a.local"},{"url":"http://tang-b.local"}]}}'
    '{"t":2,"pins":{"tang":[{"url":"http://tang-a.local"},{"url":"http://tang-b.local"},{"url":"http://tang-c.local"}]}}'
    '{"t":2,"pins":{"tang":[{"url":"http://tang-a.local"},{"url":"http://tang-b.local"},{"url":"http://tang-c.local"},{"url":"http://tang-d.local"}]}}'
  )
  for conf in "${confs[@]}"; do
    rm -f "$W"/hdr.* "$HPS_PERSIST/state.jwe"
    : > "$W/calls.log"
    state2_conf "$conf"
    run bash "$SK" init --yes --key-file "$KD/k1"
    [ "$status" -eq 0 ]
    expect=${expects[$n]}
    grep -qxF "clevis encrypt sss $expect -y" "$W/calls.log" || { cat "$W/calls.log"; return 1; }
    n=$((n + 1))
  done
  rm -f "$W"/hdr.* "$HPS_PERSIST/state.jwe"
  : > "$W/calls.log"
  state2_conf "KEY_SERVERS=http://tang-a.local http://tang-b.local http://tang-c.local" "KEY_THRESHOLD=3"
  run bash "$SK" init --yes --key-file "$KD/k1"
  [ "$status" -eq 0 ]
  grep -q '^clevis encrypt sss {"t":3,' "$W/calls.log"
}

@test "refuses a device that holds a LUKS header (3), touching nothing" {
  echo ab > "$W/hdr.fake-state"
  run bash "$SK" init --yes --key-file "$KD/k1"
  [ "$status" -eq 3 ]
  [ ! -e "$HPS_PERSIST/state.jwe" ]
  run grep -E '^(cryptsetup luksFormat|clevis encrypt|mkfs)' "$W/calls.log"
  [ "$status" -ne 0 ]
  [ "$(cat "$W/hdr.fake-state")" = ab ]
  state2_keydir_gone
}

@test "refuses a device that carries a filesystem signature (3)" {
  touch "$W/sig.fake-state"
  run bash "$SK" init --yes --key-file "$KD/k1"
  [ "$status" -eq 3 ]
  [[ "$output" == *"signature"* ]]
  run grep -E '^(cryptsetup luksFormat|clevis encrypt|mkfs)' "$W/calls.log"
  [ "$status" -ne 0 ]
}

@test "refuses when state.jwe exists (3)" {
  echo old > "$HPS_PERSIST/state.jwe"
  run bash "$SK" init --yes --key-file "$KD/k1"
  [ "$status" -eq 3 ]
  [ "$(cat "$HPS_PERSIST/state.jwe")" = old ]
  [ ! -e "$W/hdr.fake-state" ]
}

@test "refuses a missing device, a name already open, an empty server list, a bad key file (3)" {
  rm "$W/exists.fake-state"
  run bash "$SK" init --yes --key-file "$KD/k1"
  [ "$status" -eq 3 ]
  touch "$W/exists.fake-state" "$W/active.hps-state"
  run bash "$SK" init --yes --key-file "$KD/k1"
  [ "$status" -eq 3 ]
  rm "$W/active.hps-state"
  state2_conf "RETRY_SECONDS=15"
  run bash "$SK" init --yes --key-file "$KD/k1"
  [ "$status" -eq 3 ]
  state2_conf "KEY_SERVERS=http://tang-a.local"
  head -c 31 /dev/urandom > "$KD/short"
  run bash "$SK" init --yes --key-file "$KD/short"
  [ "$status" -eq 3 ]
  touch "$W/notmpfs"
  run bash "$SK" init --yes --key-file "$KD/k1"
  [ "$status" -eq 3 ]
  state2_keydir_gone
}

@test "without a terminal and without --key-file: refused (3) before anything changes" {
  run setsid -w bash "$SK" init --yes < /dev/null
  [ "$status" -eq 3 ]
  [[ "$output" == *"no terminal"* ]]
  [ ! -e "$W/hdr.fake-state" ]
  [ ! -e "$HPS_PERSIST/state.jwe" ]
}

@test "failure points: the clear key is gone, no state.jwe or temporary file is left" {
  local point
  for point in fail_encrypt fail_decrypt_wrong fail_format fail_open fail_mkfs busy; do
    rm -f "$W"/fail_* "$W/busy" "$W"/hdr.* "$W"/active.* "$W"/fs.* "$HPS_PERSIST"/state.jwe*
    touch "$W/$point"
    : > "$W/calls.log"
    run bash "$SK" init --yes --key-file "$KD/k1"
    [ "$status" -eq 1 ] || { echo "$point: status $status"; return 1; }
    state2_keydir_gone || { echo "$point: key dir left"; return 1; }
    [ ! -e "$HPS_PERSIST/state.jwe" ] || { echo "$point: state.jwe written"; return 1; }
    [ -z "$(ls "$HPS_PERSIST" | grep -v '^bootstrap.conf$')" ] || { echo "$point: leftovers"; return 1; }
    [ ! -e "$W/active.hps-state" ] || [ "$point" = busy ] || { echo "$point: still open"; return 1; }
    state2_assert_key_not_in_calls k1
  done
}

@test "a key server that does not answer: failed (1) before the device is touched" {
  grep -vx 'http://tang-b.local' "$W/up" > "$W/up.new"
  mv "$W/up.new" "$W/up"
  run bash "$SK" init --yes --key-file "$KD/k1"
  [ "$status" -eq 1 ]
  [ ! -e "$W/hdr.fake-state" ]
  run grep '^cryptsetup luksFormat' "$W/calls.log"
  [ "$status" -ne 0 ]
  state2_keydir_gone
}

@test "a failure after formatting says what is left" {
  touch "$W/fail_mkfs"
  run bash "$SK" init --yes --key-file "$KD/k1"
  [ "$status" -eq 1 ]
  [[ "$output" == *"LUKS header"* ]]
  [ -f "$W/hdr.fake-state" ]
}

@test "interrupted by a signal: the clear key is gone" {
  cat > "$W/on_sleep.1" <<'EOF'
EOF
  # a slow fake encrypt stands in for a long step
  mv "$BIN/clevis" "$BIN/clevis.real"
  cat > "$BIN/clevis" <<EOF
#!/usr/bin/env bash
if [[ \$1 == encrypt ]]; then touch "$W/in_encrypt"; read -r -t 20 _ < /dev/zero 2>/dev/null; exec /usr/bin/sleep 20; fi
exec "$BIN/clevis.real" "\$@"
EOF
  chmod +x "$BIN/clevis"
  bash "$SK" init --yes --key-file "$KD/k1" > /dev/null 2>&1 &
  local pid=$!
  local i
  for i in $(seq 1 100); do
    [ -e "$W/in_encrypt" ] && break
    /usr/bin/sleep 0.2
  done
  [ -e "$W/in_encrypt" ]
  kill -TERM "$pid"
  wait "$pid" || true
  state2_keydir_gone
}

@test "with a terminal: the recovery key is shown once on the terminal only, and is the volume's key" {
  run script -qefc "bash $SK init --yes > $TEST_DIR/out.txt 2> $TEST_DIR/err.txt" "$TEST_DIR/typescript"
  [ "$status" -eq 0 ]
  local b64
  b64=$(base64 -w0 "$W/lastkey.bin")
  grep -qF "$b64" "$TEST_DIR/typescript"
  [ "$(grep -cF "$b64" "$TEST_DIR/typescript")" -eq 1 ]
  grep -qi 'store it offline' "$TEST_DIR/typescript"
  ! grep -qF "$b64" "$TEST_DIR/out.txt"
  ! grep -qF "$b64" "$TEST_DIR/err.txt"
  [ "$(cat "$W/hdr.fake-state")" = "$(state2_hex "$W/lastkey.bin")" ]
  ! grep -qF "$b64" "$W/calls.log"
  ! grep -qF "$(state2_hex "$W/lastkey.bin")" "$W/calls.log"
  state2_keydir_gone
}

@test "with a terminal and no --yes: waits for Enter" {
  run script -qefc "printf '\\n' | bash $SK init > $TEST_DIR/out.txt 2> $TEST_DIR/err.txt" "$TEST_DIR/typescript"
  # Enter comes from /dev/tty, which script feeds from its standard input
  [ "$status" -eq 0 ]
  [ -f "$HPS_PERSIST/state.jwe" ]
  grep -q "Press Enter" "$TEST_DIR/typescript"
}

@test "init: udev is settled before the close, and a close that is busy at first is tried again" {
  echo 2 > "$W/close_fail_n"
  run bash "$SK" init --yes --key-file "$KD/k1"
  [ "$status" -eq 0 ]
  [ "$(grep -c '^cryptsetup close hps-state$' "$W/calls.log")" -eq 3 ]
  [ "$(grep -c '^udevadm settle$' "$W/calls.log")" -eq 3 ]
  local mk first
  mk=$(grep -n '^mkfs.ext4' "$W/calls.log" | head -1 | cut -d: -f1)
  first=$(grep -n '^udevadm settle$' "$W/calls.log" | head -1 | cut -d: -f1)
  [ "$first" -gt "$mk" ]
  [ -f "$HPS_PERSIST/state.jwe" ]
  [ ! -e "$W/active.hps-state" ]
}
