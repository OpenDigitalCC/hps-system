#!/usr/bin/env bats
#
# cnh-ips-bootstrap carrying a starter and its package repository (hps-cnh-publish
# --starter; docs/STARTER.md "A nested IPS with no upstream"): the new paths are
# accepted with the same checks as the others, and the inner IPS's own
# `hps-starter verify` passes on what arrived. The manifest side is t/292-cnh-publish-starter.t.

bats_require_minimum_version 1.5.0
load p2_30_helpers
load p3_171_helpers

BASE=http://10.99.1.1
PIN=nixos-26.05-20261111-0123456-abcdef0
HPS_STARTER="${BATS_TEST_DIRNAME}/../../bin/hps-starter"

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-302.XXXXXX")"
  export TEST_DIR
  p3_171_setup
  I="$HPS_CNH_ROOT/var/lib/hps-ips"
  RES="$I/srv/hps-resources"
  mkdir -p "$I"
  p3_171_mount "$I" "$HPS_CNH_ROOT/var/lib/containers/hps-ips"
  rm -rf "$TEST_DIR/tree"
  mkdir -p "$TEST_DIR/tree/scripts" "$STATE/www/packages/cnh"
  printf '#!/bin/bash\necho v1\n' > "$TEST_DIR/tree/scripts/run-hps.sh"
  chmod 0755 "$TEST_DIR/tree/scripts/run-hps.sh"
  tar -C "$TEST_DIR/tree" -czf "$STATE/www/packages/cnh/hps-system-v1.tar.gz" .
  p3_171_serve "nixos/$PIN/SHA256SUMS" "sums"
  make_sets
}

teardown() {
  rm -rf "$TEST_DIR"
}

# set_manifest <served dir> <schema> <file>...: serve <dir>/manifest.json in the shape a sync writes.
set_manifest() {
  local dir=$1 schema=$2 f files='{}'
  shift 2
  for f in "$@"; do
    files=$(jq -c --arg n "$f" --arg s "$(p3_171_sha "$STATE/www/$dir/$f")" --argjson z "$(stat -c %s "$STATE/www/$dir/$f")" \
      '. + {($n): {size: $z, sha256: $s}}' <<< "$files")
  done
  jq -n --arg schema "$schema" --argjson files "$files" \
    '{schema: $schema, os: "nixos", version: "26.05", release: "26.05.1.abc", files: $files, synced_at: "2026-11-17T17:16:00Z"}' \
    > "$TEST_DIR/set.json"
  p3_171_serve "$dir/manifest.json" "$(cat "$TEST_DIR/set.json")"
}

# make_sets: a starter and a repository, served under starter/ and packages/.
make_sets() {
  p3_171_serve starter/nixos/26.05/bzImage "kernel-bytes"
  p3_171_serve starter/nixos/26.05/initrd "initrd-bytes-0123456789"
  p3_171_serve starter/nixos/26.05/netboot.ipxe "#!ipxe"
  set_manifest starter/nixos/26.05 hps-starter/1 bzImage initrd netboot.ipxe
  p3_171_serve packages/nixos/26.05/nix-cache-info "StoreDir: /nix/store"
  p3_171_serve packages/nixos/26.05/aaaa.narinfo "StorePath: /nix/store/aaaa-x"
  p3_171_serve packages/nixos/26.05/nar/aaaa.nar.xz "nar-bytes"
  set_manifest packages/nixos/26.05 hps-repo/1 nix-cache-info aaaa.narinfo nar/aaaa.nar.xz
}

# entry <dest path> <url path>
entry() {
  jq -n -c --arg p "$1" --arg u "$2" --arg s "$(p3_171_sha "$STATE/www/$2")" --argjson z "$(stat -c %s "$STATE/www/$2")" \
    '{path:$p, url:$u, sha256:$s, size:$z}'
}

# publish [extra entry json...]: the tarball, one pin file, then both sets (each manifest.json last), then the extras.
publish() {
  local files f
  files=$( {
    entry hps-system.tar.gz packages/cnh/hps-system-v1.tar.gz
    entry "srv/hps-resources/nixos/$PIN/SHA256SUMS" "nixos/$PIN/SHA256SUMS"
    for f in bzImage initrd netboot.ipxe manifest.json; do entry "srv/hps-resources/starter/nixos/26.05/$f" "starter/nixos/26.05/$f"; done
    for f in nix-cache-info aaaa.narinfo nar/aaaa.nar.xz manifest.json; do entry "srv/hps-resources/packages/nixos/26.05/$f" "packages/nixos/26.05/$f"; done
    local e
    for e in "$@"; do printf '%s\n' "$e"; done
  } | jq -s -c . )
  printf '%s\n' "$(jq -n -c --argjson f "$files" '{schema:"hps-cnh-manifest/1", created_at:"2026-11-27T00:00:00Z", source:{}, files:$f}')" > "$TEST_DIR/manifest.json"
  MSUM=$(p3_171_sha "$TEST_DIR/manifest.json")
  cp "$TEST_DIR/manifest.json" "$STATE/www/packages/cnh/manifest-$MSUM.json"
}

@test "starter and repository paths are accepted, fetched and verified, and the inner IPS's hps-starter verify passes" {
  publish
  run bash "$S/cnh-ips-bootstrap" "$BASE" "$MSUM"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "BOOTSTRAP $MSUM files=10 fetched=10 present=0 replaced=0" ]
  [ "$(cat "$RES/starter/nixos/26.05/initrd")" = "initrd-bytes-0123456789" ]
  [ "$(cat "$RES/packages/nixos/26.05/nar/aaaa.nar.xz")" = "nar-bytes" ]
  [ -f "$RES/starter/nixos/26.05/manifest.json" ]
  [ -f "$RES/packages/nixos/26.05/manifest.json" ]
  run perl "$HPS_STARTER" verify nixos --release 26.05 --resources "$RES"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "VERIFY ok sets=2 bad=0" ]
  run perl "$HPS_STARTER" list --resources "$RES"
  [ "$status" -eq 0 ]
  [[ "$output" == *"starter"*"nixos"*"26.05"* && "$output" == *"repository"* ]]
}

@test "a second run fetches nothing and the set still verifies" {
  publish
  run bash "$S/cnh-ips-bootstrap" "$BASE" "$MSUM"
  [ "$status" -eq 0 ]
  : > "$SHIM_LOG"
  run bash "$S/cnh-ips-bootstrap" "$BASE" "$MSUM"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "BOOTSTRAP $MSUM files=10 fetched=0 present=10 replaced=0" ]
  run ! grep -q '^curl' "$SHIM_LOG"
  run perl "$HPS_STARTER" verify --resources "$RES"
  [ "$status" -eq 0 ]
}

@test "a changed file on disk is replaced and the set verifies again" {
  publish
  run bash "$S/cnh-ips-bootstrap" "$BASE" "$MSUM"
  [ "$status" -eq 0 ]
  echo damaged > "$RES/starter/nixos/26.05/bzImage"
  run perl "$HPS_STARTER" verify --resources "$RES"
  [ "$status" -eq 1 ]
  run bash "$S/cnh-ips-bootstrap" "$BASE" "$MSUM"
  [ "$status" -eq 0 ]
  [[ "$output" == *"replacing srv/hps-resources/starter/nixos/26.05/bzImage"* ]]
  run perl "$HPS_STARTER" verify --resources "$RES"
  [ "$status" -eq 0 ]
}

@test "starter paths with traversal, too deep, outside the subtree or oddly named refuse the whole manifest (3) before any download" {
  local bad a
  a=$(printf 'a%.0s' {1..64})
  for bad in \
    'srv/hps-resources/starter/nixos/26.05/../x' \
    'srv/hps-resources/starter/../nixos/x' \
    'srv/hps-resources/starter/nixos/26.05/sub/file' \
    'srv/hps-resources/starter/nixos/file' \
    'srv/hps-resources/starter/x' \
    'srv/hps-resources/starter/nixos/26.05/a.part' \
    'srv/hps-resources/starter/nixos/26.05/.hidden' \
    'srv/hps-resources/starter/Nixos/26.05/a' \
    'srv/hps-resources/starter/nixos/v26/a' \
    'srv/hps-resources/starter/nixos/26.05/' \
    'srv/hps-resources/starters/nixos/26.05/a' \
    'srv/hps-resources/other/nixos/26.05/a' \
    'srv/hps-resources/local/nixos/26.05/a' \
    'starter/nixos/26.05/a' \
    'srv/hps-resources/packages/nixos/26.05/../../../x'; do
    publish '{"path":"'"$bad"'","url":"x","sha256":"'"$a"'","size":1}'
    : > "$SHIM_LOG"
    run bash "$S/cnh-ips-bootstrap" "$BASE" "$MSUM"
    [ "$status" -eq 3 ] || { echo "not refused: $bad"; false; }
    [ "$(grep -c '^curl' "$SHIM_LOG")" -eq 1 ]
    [ ! -e "$RES/starter" ]
  done
}

@test "a starter file that does not match its hash fails the run (1), is removed, and its set has no manifest.json" {
  publish
  p3_171_serve starter/nixos/26.05/initrd "tampered-on-the-wire"
  run bash "$S/cnh-ips-bootstrap" "$BASE" "$MSUM"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAILED srv/hps-resources/starter/nixos/26.05/initrd: sha256 mismatch"* ]]
  [ ! -e "$RES/starter/nixos/26.05/initrd" ]
  [ ! -e "$RES/starter/nixos/26.05/initrd.part" ]
  [ ! -e "$RES/starter/nixos/26.05/manifest.json" ]
  [ ! -e "$RES/packages/nixos/26.05/manifest.json" ]
  [ ! -e "$I/bootstrap/applied" ]
  run perl "$HPS_STARTER" list --resources "$RES"
  [ "$status" -eq 0 ]
  [[ "$output" == "Nothing synced." ]]
  # the next run, with the right file served, completes it
  make_sets
  run bash "$S/cnh-ips-bootstrap" "$BASE" "$MSUM"
  [ "$status" -eq 0 ]
  run perl "$HPS_STARTER" verify --resources "$RES"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "VERIFY ok sets=2 bad=0" ]
}

@test "a bad repository file leaves the repository without a manifest.json, the starter set complete" {
  publish
  p3_171_serve packages/nixos/26.05/nar/aaaa.nar.xz "tampered"
  run bash "$S/cnh-ips-bootstrap" "$BASE" "$MSUM"
  [ "$status" -eq 1 ]
  [ ! -e "$RES/packages/nixos/26.05/manifest.json" ]
  [ ! -e "$RES/packages/nixos/26.05/nar/aaaa.nar.xz" ]
  [ -f "$RES/starter/nixos/26.05/manifest.json" ]
}
