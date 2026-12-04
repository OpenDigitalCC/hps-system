#!/usr/bin/env bats
#
# router-image/ce-seed-add.sh: one named plugin or agent version is copied from a release directory into
# the seed layout that ce-packages.sh reads, each file verified against the .sha256 beside it first.
# Made-up files only; no network.

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/dnsup-04.XXXXXX")"
  export TEST_DIR
  SRC="$TEST_DIR/dist"
  SEED="$TEST_DIR/seed"
  mkdir -p "$SRC" "$SEED"
  for f in ctrl-exec-plugin-openwrt_0.3.30_all.apk ctrl-exec-plugin-openwrt_0.3.30_all.ipk ce-agent-plugins-0.3.30.tar.gz \
    ctrl-exec-plugin-openwrt_0.3.31_all.apk ctrl-exec-agent_0.14.30_x86_64.apk ctrl-exec-agent_0.14.30_aarch64.apk; do
    printf 'made up %s\n' "$f" > "$SRC/$f"
    (cd "$SRC" && sha256sum "$f" > "$f.sha256")
  done
  AD="$ROOT/router-image/ce-seed-add.sh"
}

teardown() {
  rm -rf "$TEST_DIR"
}

@test "a plugin version is copied into plugins-<version> with a SHA256SUMS, and only that version" {
  run bash "$AD" plugin 0.3.30 "$SRC" "$SEED"
  [ "$status" -eq 0 ]
  [ -f "$SEED/plugins-0.3.30/ctrl-exec-plugin-openwrt_0.3.30_all.apk" ]
  [ -f "$SEED/plugins-0.3.30/ce-agent-plugins-0.3.30.tar.gz" ]
  [ ! -e "$SEED/plugins-0.3.30/ctrl-exec-plugin-openwrt_0.3.31_all.apk" ]
  [ ! -e "$SEED/plugins-0.3.30/ctrl-exec-agent_0.14.30_x86_64.apk" ]
  (cd "$SEED/plugins-0.3.30" && sha256sum -c SHA256SUMS)
  [ "$(wc -l < "$SEED/plugins-0.3.30/SHA256SUMS")" -eq 3 ]
}

@test "the seed it makes is the one ce-packages.sh reads" {
  run bash "$AD" plugin 0.3.30 "$SRC" "$SEED"
  [ "$status" -eq 0 ]
  run bash "$AD" agent 0.14.30 "$SRC" "$SEED"
  [ "$status" -eq 0 ]
  [ -f "$SEED/0.14.30/ctrl-exec-agent_0.14.30_x86_64.apk" ]
  run bash "$ROOT/router-image/ce-packages.sh" "$SEED" 0.14.30 0.3.30 "$TEST_DIR/out"
  [ "$status" -eq 0 ]
  [[ "$output" == *"plugin 0.3.30 "* ]]
}

@test "--dry-run lists what would be copied and changes nothing" {
  run bash "$AD" --dry-run plugin 0.3.30 "$SRC" "$SEED"
  [ "$status" -eq 0 ]
  [[ "$output" == *"dry run: nothing copied"* ]]
  [[ "$output" == *"ctrl-exec-plugin-openwrt_0.3.30_all.apk"* ]]
  [ -z "$(ls -A "$SEED")" ]
}

@test "a mismatch refuses the whole add and copies nothing" {
  printf 'tampered\n' > "$SRC/ce-agent-plugins-0.3.30.tar.gz"
  run bash "$AD" plugin 0.3.30 "$SRC" "$SEED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"ce-agent-plugins-0.3.30.tar.gz is "*"its .sha256 says"* ]]
  [ -z "$(ls -A "$SEED")" ]
}

@test "a missing checksum refuses, naming the file" {
  rm "$SRC/ctrl-exec-plugin-openwrt_0.3.30_all.ipk.sha256"
  run bash "$AD" plugin 0.3.30 "$SRC" "$SEED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no checksum beside ctrl-exec-plugin-openwrt_0.3.30_all.ipk"* ]]
  [ -z "$(ls -A "$SEED")" ]
}

@test "a version the source does not hold refuses" {
  run bash "$AD" plugin 0.3.99 "$SRC" "$SEED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"holds no plugin 0.3.99"* ]]
  run bash "$AD" agent 0.14.99 "$SRC" "$SEED"
  [ "$status" -eq 1 ]
}

@test "a file already in the seed that differs is never replaced" {
  mkdir -p "$SEED/plugins-0.3.30"
  printf 'something else\n' > "$SEED/plugins-0.3.30/ctrl-exec-plugin-openwrt_0.3.30_all.apk"
  run bash "$AD" plugin 0.3.30 "$SRC" "$SEED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"exists and differs"* ]]
  [ "$(cat "$SEED/plugins-0.3.30/ctrl-exec-plugin-openwrt_0.3.30_all.apk")" = "something else" ]
}

@test "adding twice is harmless" {
  run bash "$AD" plugin 0.3.30 "$SRC" "$SEED"
  [ "$status" -eq 0 ]
  run bash "$AD" plugin 0.3.30 "$SRC" "$SEED"
  [ "$status" -eq 0 ]
  [[ "$output" == *"already held"* ]]
}

@test "usage errors exit 2: a bad kind, a malformed version, a missing source, extra arguments" {
  run bash "$AD" thing 0.3.30 "$SRC" "$SEED"
  [ "$status" -eq 2 ]
  run bash "$AD" plugin 0.3 "$SRC" "$SEED"
  [ "$status" -eq 2 ]
  run bash "$AD" plugin 0.3.30 "$TEST_DIR/nope" "$SEED"
  [ "$status" -eq 2 ]
  run bash "$AD" plugin 0.3.30 "$SRC" "$SEED" extra
  [ "$status" -eq 2 ]
}

@test "the script makes no network call" {
  ! grep -E '\b(curl|wget|ssh|scp|rsync|nc)\b' "$AD"
}

@test "the real release directory verifies (dry run, read only), whichever plugin version it holds" {
  D=/srv/projects/ctrl-exec/plugins/dist
  [ -d "$D" ] || skip "no release directory on this host"
  apk=$(ls "$D"/ctrl-exec-plugin-openwrt_*_all.apk 2> /dev/null | head -n 1)
  [ -n "$apk" ] || skip "the release directory holds no openwrt plugin package"
  v=${apk##*openwrt_}
  v=${v%_all.apk}
  run bash "$AD" --dry-run plugin "$v" "$D" "$TEST_DIR/seed2"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ctrl-exec-plugin-openwrt_${v}_all.apk"* ]]
  [ ! -e "$TEST_DIR/seed2" ]
}
