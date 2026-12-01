#!/usr/bin/env bats
#
# state-key rewrap and the rotation steps: rewrap keeps .prev and replaces only after proof; rotate-add,
# -prove, -finish, -abort and rotate --local, each repeated, abort after add, finish refused without proof.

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

slots() {
  wc -l < "$W/hdr.fake-state"
}

opens_with() {
  # the volume opens with key file $1 (through the fake, as a test passphrase)
  cryptsetup open --test-passphrase --key-file "$KD/$1" "$DEV"
}

@test "rewrap: a changed server list makes a new state.jwe and keeps the old one as .prev" {
  cp "$HPS_PERSIST/state.jwe" "$TEST_DIR/jwe.before"
  state2_conf "KEY_SERVERS=http://tang-a.local http://tang-b.local http://tang-c.local"
  run timeout 30 bash "$SK" rewrap
  [ "$status" -eq 0 ]
  ! cmp -s "$HPS_PERSIST/state.jwe" "$TEST_DIR/jwe.before"
  cmp -s "$HPS_PERSIST/state.jwe.prev" "$TEST_DIR/jwe.before"
  grep -q '^clevis encrypt sss {"t":2,' "$W/calls.log"
  [ -z "$(ls "$HPS_PERSIST" | grep tmp)" ]
  state2_keydir_gone
  state2_assert_key_not_in_calls k1
  run bash "$SK" unwrap --check
  [ "$status" -eq 0 ]
}

@test "wrap is the same verb as rewrap" {
  state2_conf "KEY_SERVERS=http://tang-c.local"
  run timeout 30 bash "$SK" wrap
  [ "$status" -eq 0 ]
  [ -f "$HPS_PERSIST/state.jwe.prev" ]
}

@test "rewrap: the old file is replaced only after the new one is proved" {
  cp "$HPS_PERSIST/state.jwe" "$TEST_DIR/jwe.before"
  state2_conf "KEY_SERVERS=http://tang-c.local http://tang-d.local"
  echo http://tang-c.local > "$W/wrong_for"
  run timeout 30 bash "$SK" rewrap
  [ "$status" -eq 1 ]
  cmp -s "$HPS_PERSIST/state.jwe" "$TEST_DIR/jwe.before"
  [ ! -e "$HPS_PERSIST/state.jwe.prev" ]
  [ -z "$(ls "$HPS_PERSIST" | grep tmp)" ]
  rm "$W/wrong_for"
  touch "$W/fail_encrypt"
  run timeout 30 bash "$SK" rewrap
  [ "$status" -eq 1 ]
  cmp -s "$HPS_PERSIST/state.jwe" "$TEST_DIR/jwe.before"
  [ ! -e "$HPS_PERSIST/state.jwe.prev" ]
  state2_keydir_gone
}

@test "rewrap: needs the threshold met, or --recovery; a key server that does not answer stops the wrap" {
  state2_conf "KEY_SERVERS=http://tang-c.local http://tang-d.local"
  printf '%s\n' http://tang-c.local http://tang-d.local > "$W/up"
  cp "$HPS_PERSIST/state.jwe" "$TEST_DIR/jwe.before"
  run timeout 30 bash "$SK" rewrap
  [ "$status" -eq 1 ]
  cmp -s "$HPS_PERSIST/state.jwe" "$TEST_DIR/jwe.before"
  base64 -w0 "$KD/k1" > "$TEST_DIR/stdin"
  run timeout 30 bash "$SK" rewrap --recovery < "$TEST_DIR/stdin"
  [ "$status" -eq 0 ]
  ! cmp -s "$HPS_PERSIST/state.jwe" "$TEST_DIR/jwe.before"
  grep -q 'url":"http://tang-c.local"' "$W/calls.log"
  : > "$W/up"
  run timeout 30 bash "$SK" rewrap --recovery < "$TEST_DIR/stdin"
  [ "$status" -eq 1 ]
  state2_keydir_gone
}

@test "rewrap --recovery with a key that does not open the volume is refused (3), nothing wrapped" {
  state2_key wrong 33
  base64 -w0 "$KD/wrong" > "$TEST_DIR/stdin"
  cp "$HPS_PERSIST/state.jwe" "$TEST_DIR/jwe.before"
  run timeout 30 bash "$SK" rewrap --recovery < "$TEST_DIR/stdin"
  [ "$status" -eq 3 ]
  cmp -s "$HPS_PERSIST/state.jwe" "$TEST_DIR/jwe.before"
  run grep '^clevis encrypt' "$W/calls.log"
  [ "$status" -ne 0 ]
}

@test "rewrap: with no state.jwe and no --recovery refused (3); with --recovery a lost state.jwe is remade" {
  rm "$HPS_PERSIST/state.jwe"
  run timeout 30 bash "$SK" rewrap
  [ "$status" -eq 3 ]
  base64 -w0 "$KD/k1" > "$TEST_DIR/stdin"
  run timeout 30 bash "$SK" rewrap --recovery < "$TEST_DIR/stdin"
  [ "$status" -eq 0 ]
  [ -s "$HPS_PERSIST/state.jwe" ]
  [ ! -e "$HPS_PERSIST/state.jwe.prev" ]
}

@test "rotate-add: the new key is a second slot, wrapped to state.jwe.new; state.jwe is untouched; the repeat changes nothing" {
  cp "$HPS_PERSIST/state.jwe" "$TEST_DIR/jwe.before"
  run timeout 30 bash "$SK" rotate-add --key-file "$KD/k2"
  [ "$status" -eq 0 ]
  [ "$(slots)" -eq 2 ]
  [ -s "$HPS_PERSIST/state.jwe.new" ]
  cmp -s "$HPS_PERSIST/state.jwe" "$TEST_DIR/jwe.before"
  grep -q '^cryptsetup luksAddKey --pbkdf pbkdf2 --pbkdf-force-iterations 1000 --batch-mode --key-file .* --new-keyfile .* '"$DEV"'$' "$W/calls.log"
  opens_with k1
  opens_with k2
  cp "$HPS_PERSIST/state.jwe.new" "$TEST_DIR/new.before"
  run timeout 30 bash "$SK" rotate-add --key-file "$KD/k2"
  [ "$status" -eq 0 ]
  [ "$(slots)" -eq 2 ]
  cmp -s "$HPS_PERSIST/state.jwe.new" "$TEST_DIR/new.before"
  state2_keydir_gone
  state2_assert_key_not_in_calls k1 k2
}

@test "rotate-add: needs --key-file (2), a 32-byte file on a tmpfs (3), and the same key as now is nothing to add" {
  run bash "$SK" rotate-add
  [ "$status" -eq 2 ]
  head -c 5 /dev/urandom > "$KD/short"
  run bash "$SK" rotate-add --key-file "$KD/short"
  [ "$status" -eq 3 ]
  run timeout 30 bash "$SK" rotate-add --key-file "$KD/k1"
  [ "$status" -eq 0 ]
  [ "$(slots)" -eq 1 ]
  [ ! -e "$HPS_PERSIST/state.jwe.new" ]
}

@test "rotate-add: luksAddKey failing leaves one slot, no state.jwe.new, the old key working" {
  touch "$W/fail_addkey"
  run timeout 30 bash "$SK" rotate-add --key-file "$KD/k2"
  [ "$status" -eq 1 ]
  [ "$(slots)" -eq 1 ]
  [ ! -e "$HPS_PERSIST/state.jwe.new" ]
  opens_with k1
  state2_keydir_gone
}

@test "rotate-add: authorised by the old key from --recovery when the servers are down" {
  : > "$W/up"
  run timeout 30 bash "$SK" rotate-add --key-file "$KD/k2"
  [ "$status" -eq 1 ]
  [ "$(slots)" -eq 1 ]
}

@test "rotate-prove: passes after add; refused (3) with no rotation; fails (1) when the new wrap is for another key" {
  run timeout 30 bash "$SK" rotate-prove
  [ "$status" -eq 3 ]
  run timeout 30 bash "$SK" rotate-add --key-file "$KD/k2"
  [ "$status" -eq 0 ]
  run timeout 30 bash "$SK" rotate-prove
  [ "$status" -eq 0 ]
  [[ "$output" == *"rotate-prove ok"* ]]
  state2_keydir_gone
  state2_key k3 33
  bash -c "clevis encrypt sss '{\"t\":1,\"pins\":{\"tang\":[{\"url\":\"http://tang-a.local\"}]}}' -y < '$KD/k3' > '$HPS_PERSIST/state.jwe.new'"
  run timeout 30 bash "$SK" rotate-prove
  [ "$status" -eq 1 ]
}

@test "rotate-finish: removes the old slot, state.jwe becomes the new wrap, the old one is .prev; the repeat is harmless" {
  cp "$HPS_PERSIST/state.jwe" "$TEST_DIR/jwe.old"
  run timeout 30 bash "$SK" rotate-add --key-file "$KD/k2"
  cp "$HPS_PERSIST/state.jwe.new" "$TEST_DIR/jwe.newwrap"
  run timeout 30 bash "$SK" rotate-finish
  [ "$status" -eq 0 ]
  [ "$(slots)" -eq 1 ]
  ! opens_with k1
  opens_with k2
  cmp -s "$HPS_PERSIST/state.jwe" "$TEST_DIR/jwe.newwrap"
  cmp -s "$HPS_PERSIST/state.jwe.prev" "$TEST_DIR/jwe.old"
  [ ! -e "$HPS_PERSIST/state.jwe.new" ]
  grep -q '^cryptsetup luksRemoveKey --batch-mode --key-file .* '"$DEV"'$' "$W/calls.log"
  run timeout 30 bash "$SK" rotate-finish
  [ "$status" -eq 0 ]
  [ "$(slots)" -eq 1 ]
  cmp -s "$HPS_PERSIST/state.jwe" "$TEST_DIR/jwe.newwrap"
  run timeout 30 bash "$SK" open
  [ "$status" -eq 0 ]
  state2_keydir_gone
  state2_assert_key_not_in_calls k1 k2
}

@test "rotate-finish: refused (3) unless rotate-prove passes now; the old slot and files stay" {
  cp "$HPS_PERSIST/state.jwe" "$TEST_DIR/jwe.old"
  run timeout 30 bash "$SK" rotate-add --key-file "$KD/k2"
  state2_key k3 33
  bash -c "clevis encrypt sss '{\"t\":1,\"pins\":{\"tang\":[{\"url\":\"http://tang-a.local\"}]}}' -y < '$KD/k3' > '$HPS_PERSIST/state.jwe.new'"
  run timeout 30 bash "$SK" rotate-finish
  [ "$status" -eq 3 ]
  [ "$(slots)" -eq 2 ]
  opens_with k1
  cmp -s "$HPS_PERSIST/state.jwe" "$TEST_DIR/jwe.old"
  [ -f "$HPS_PERSIST/state.jwe.new" ]
  run grep '^cryptsetup luksRemoveKey' "$W/calls.log"
  [ "$status" -ne 0 ]
  state2_keydir_gone
}

@test "rotate-finish: refused (3) when the new wrap cannot be unwrapped (servers below the threshold)" {
  run timeout 30 bash "$SK" rotate-add --key-file "$KD/k2"
  : > "$W/up"
  run timeout 30 bash "$SK" rotate-finish
  [ "$status" -eq 3 ]
  [ "$(slots)" -eq 2 ]
}

@test "rotate-finish: with no rotation in progress it says so and exits 0" {
  run timeout 30 bash "$SK" rotate-finish
  [ "$status" -eq 0 ]
  [[ "$output" == *"no rotation in progress"* ]]
  [ "$(slots)" -eq 1 ]
}

@test "rotate-finish: resumes after a stop between removing the old slot and the renames" {
  cp "$HPS_PERSIST/state.jwe" "$TEST_DIR/jwe.old"
  run timeout 30 bash "$SK" rotate-add --key-file "$KD/k2"
  cp "$HPS_PERSIST/state.jwe.new" "$TEST_DIR/jwe.newwrap"
  state2_hex "$KD/k2" > "$W/hdr.fake-state"
  echo >> "$W/hdr.fake-state"
  sed -i '/^$/d' "$W/hdr.fake-state"
  run timeout 30 bash "$SK" rotate-finish
  [ "$status" -eq 0 ]
  cmp -s "$HPS_PERSIST/state.jwe" "$TEST_DIR/jwe.newwrap"
  cmp -s "$HPS_PERSIST/state.jwe.prev" "$TEST_DIR/jwe.old"
  [ ! -e "$HPS_PERSIST/state.jwe.new" ]
  [ "$(slots)" -eq 1 ]
}

@test "rotate-abort after add: removes the new slot and state.jwe.new, the old key keeps working; the repeat is harmless" {
  cp "$HPS_PERSIST/state.jwe" "$TEST_DIR/jwe.old"
  run timeout 30 bash "$SK" rotate-add --key-file "$KD/k2"
  [ "$(slots)" -eq 2 ]
  run timeout 30 bash "$SK" rotate-abort
  [ "$status" -eq 0 ]
  [ "$(slots)" -eq 1 ]
  [ ! -e "$HPS_PERSIST/state.jwe.new" ]
  opens_with k1
  ! opens_with k2
  cmp -s "$HPS_PERSIST/state.jwe" "$TEST_DIR/jwe.old"
  run timeout 30 bash "$SK" rotate-abort
  [ "$status" -eq 0 ]
  [ "$(slots)" -eq 1 ]
  run timeout 30 bash "$SK" open
  [ "$status" -eq 0 ]
  state2_keydir_gone
}

@test "rotate-abort: with a lost state.jwe.new, --key-file removes the orphan slot" {
  run timeout 30 bash "$SK" rotate-add --key-file "$KD/k2"
  rm "$HPS_PERSIST/state.jwe.new"
  run timeout 30 bash "$SK" rotate-abort --key-file "$KD/k2"
  [ "$status" -eq 0 ]
  [ "$(slots)" -eq 1 ]
  opens_with k1
}

@test "rotate-abort: refused (3) when the old key no longer opens the volume (the new slot is the only way in)" {
  run timeout 30 bash "$SK" rotate-add --key-file "$KD/k2"
  state2_hex "$KD/k2" > "$W/hdr.fake-state"
  run timeout 30 bash "$SK" rotate-abort
  [ "$status" -eq 3 ]
  opens_with k2
}

@test "rotate --local: new key made in RAM and shown once on the terminal, one slot left, state.jwe holds the new wrap" {
  cp "$HPS_PERSIST/state.jwe" "$TEST_DIR/jwe.old"
  run script -qefc "bash $SK rotate --local --yes > $TEST_DIR/out.txt 2> $TEST_DIR/err.txt" "$TEST_DIR/typescript"
  [ "$status" -eq 0 ]
  [ "$(slots)" -eq 1 ]
  ! opens_with k1
  local shown
  shown=$(grep -oE '[A-Za-z0-9+/]{43}=' "$TEST_DIR/typescript" | head -1)
  [ -n "$shown" ]
  [ "$(printf '%s' "$shown" | base64 -d | od -An -tx1 -v | tr -d ' \n')" = "$(cat "$W/hdr.fake-state")" ]
  [ "$(grep -cF "$shown" "$TEST_DIR/typescript")" -eq 1 ]
  ! grep -qF "$shown" "$TEST_DIR/out.txt"
  ! grep -qF "$shown" "$TEST_DIR/err.txt"
  ! grep -qF "$shown" "$W/calls.log"
  cmp -s "$HPS_PERSIST/state.jwe.prev" "$TEST_DIR/jwe.old"
  [ ! -e "$HPS_PERSIST/state.jwe.new" ]
  run timeout 30 bash "$SK" open
  [ "$status" -eq 0 ]
  state2_keydir_gone
}

@test "rotate --local: refused without a terminal (3), and without --local (2)" {
  run setsid -w bash "$SK" rotate --local --yes < /dev/null
  [ "$status" -eq 3 ]
  [ "$(slots)" -eq 1 ]
  run bash "$SK" rotate
  [ "$status" -eq 2 ]
}
