#!/usr/bin/env bats
#
# hps-cnh-publish --code-only -> cnh-ips-bootstrap: a manifest of the hps-system tree alone is
# accepted as it is, fetches one file, and never removes or invalidates a pin, a package, an
# image, a starter set or any state that is already on the CNH's disk and not in the manifest.

bats_require_minimum_version 1.5.0
load p2_30_helpers
load p3_171_helpers

ROOT="${BATS_TEST_DIRNAME}/../.."

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-349.XXXXXX")"
  export TEST_DIR
  p3_171_setup
  res="$STATE/www"
  sys="$TEST_DIR/sys"
  pin=nixos-26.05-20261111-0123456-abcdef0
  I="$HPS_CNH_ROOT/var/lib/hps-ips"
  mkdir -p "$sys/scripts" "$res/packages/ctrl-exec" "$I"
  printf '#!/bin/bash\n' > "$sys/scripts/run-hps.sh"
  printf 'v1\n' > "$sys/marker.txt"
  printf 'ctrl-exec' > "$res/packages/ctrl-exec/ctrl-exec-latest.tar.gz"
  printf 'ce-api-plugins' > "$res/packages/ctrl-exec/ctrl-exec-api-plugins-latest.deb"
  local p bz rd
  for p in node-base node-cnh; do
    mkdir -p "$res/nixos/$pin/$p"
    printf 'k-%s' "$p" > "$res/nixos/$pin/$p/bzImage"
    printf 'i-%s' "$p" > "$res/nixos/$pin/$p/initrd"
    bz=$(p3_171_sha "$res/nixos/$pin/$p/bzImage")
    rd=$(p3_171_sha "$res/nixos/$pin/$p/initrd")
    jq -n --arg b "$bz" --arg r "$rd" --argjson bs "$(stat -c %s "$res/nixos/$pin/$p/bzImage")" --argjson rs "$(stat -c %s "$res/nixos/$pin/$p/initrd")" '{init:"/x", sha256:{bzImage:$b, initrd:$r}, size:{bzImage:$bs, initrd:$rs}}' > "$res/nixos/$pin/$p/boot.json"
  done
  p3_171_mount "$I" "$HPS_CNH_ROOT/var/lib/containers/hps-ips"
}

teardown() {
  rm -rf "$TEST_DIR"
}

publish() {
  run env HPS_CONFIG_BASE="$TEST_DIR/cfg" perl "$ROOT/bin/hps-cnh-publish" --resources "$res" --system "$sys" "$@"
  [ "$status" -eq 0 ]
  msum=$(printf '%s\n' "$output" | sed -n 's/^MANIFEST \([0-9a-f]\{64\}\) .*/\1/p')
  [ -n "$msum" ]
}

@test "a code-only manifest is accepted as it is: one file fetched, the tree unpacked, applied recorded" {
  publish --code-only
  run bash "$S/cnh-ips-bootstrap" http://10.99.1.1 "$msum"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "BOOTSTRAP $msum files=1 fetched=1 present=0 replaced=0" ]
  [ -f "$I/hps-system/scripts/run-hps.sh" ]
  [ "$(cat "$I/bootstrap/applied")" = "$msum" ]
  # the marker cnh-ips-restart compares is the manifest's tarball hash
  [ "$(cat "$I/hps-system/.hps-cnh-tarball-sha256")" = "$(jq -r '.files[0].sha256' "$I/bootstrap/manifest-$msum.json")" ]
  # nothing a code-only run does not carry is invented
  [ ! -e "$I/srv/hps-resources/nixos/$pin" ]
}

@test "a code-only bootstrap after a full one removes and invalidates nothing: pins, packages and state stay; the tree is replaced" {
  publish --pin "$pin"
  local full=$msum
  run bash "$S/cnh-ips-bootstrap" http://10.99.1.1 "$full"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "BOOTSTRAP $full files=9 fetched=9 present=0 replaced=0" ]
  # state a CNH holds that no manifest lists
  mkdir -p "$I/srv/hps-config" "$I/srv/hps-resources/nixos/other-pin" "$I/srv/hps-resources/images" "$I/srv/hps-resources/starter/nixos/26.05"
  printf 'registry' > "$I/srv/hps-config/cluster.db"
  printf 'extra' > "$I/srv/hps-resources/nixos/other-pin/bzImage"
  printf 'img' > "$I/srv/hps-resources/images/probe.qcow2"
  printf 'st' > "$I/srv/hps-resources/starter/nixos/26.05/manifest.json"
  printf 'env' > "$I/ips-run.args"
  ( cd "$I" && find . -type f ! -path './hps-system*' ! -path './bootstrap/*' -print0 | sort -z | xargs -0 sha256sum > "$TEST_DIR/before" )
  local oldtree
  oldtree=$(cat "$I/hps-system/.hps-cnh-tarball-sha256")
  printf 'v2\n' > "$sys/marker.txt"
  publish --code-only
  local code=$msum
  [ "$code" != "$full" ]
  run bash "$S/cnh-ips-bootstrap" http://10.99.1.1 "$code"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "BOOTSTRAP $code files=1 fetched=1 present=0 replaced=1" ]
  # no command of the run removes anything but the old .prev/.new trees: it logs each rm it runs
  run ! grep -E '^\+ rm .*(nixos|packages|images|starter|hps-config|ips-run)' <<< "$output"
  # every file outside the tree is byte for byte what it was
  ( cd "$I" && find . -type f ! -path './hps-system*' ! -path './bootstrap/*' -print0 | sort -z | xargs -0 sha256sum > "$TEST_DIR/after" )
  cmp "$TEST_DIR/before" "$TEST_DIR/after"
  grep -q 'node-cnh/bzImage' "$TEST_DIR/after"
  grep -q 'ctrl-exec-latest.tar.gz' "$TEST_DIR/after"
  grep -q 'other-pin/bzImage' "$TEST_DIR/after"
  # the tree is the new one and the old one is kept as .prev
  grep -qx 'v2' "$I/hps-system/marker.txt"
  grep -qx 'v1' "$I/hps-system.prev/marker.txt"
  [ "$(cat "$I/hps-system/.hps-cnh-tarball-sha256")" != "$oldtree" ]
  # the full manifest still verifies against the disk: a full bootstrap again fetches nothing but the tree
  run bash "$S/cnh-ips-bootstrap" http://10.99.1.1 "$full"
  [ "$status" -eq 0 ]
  [[ "${lines[-1]}" == "BOOTSTRAP $full files=9 fetched=1 present=8 replaced=1" ]]
}

@test "a second code-only bootstrap of the same tree fetches nothing" {
  publish --code-only
  run bash "$S/cnh-ips-bootstrap" http://10.99.1.1 "$msum"
  [ "$status" -eq 0 ]
  publish --code-only
  run bash "$S/cnh-ips-bootstrap" http://10.99.1.1 "$msum"
  [ "$status" -eq 0 ]
  [[ "${lines[-1]}" == "BOOTSTRAP $msum files=1 fetched=0 present=1 replaced=0" ]]
  [[ "$output" == *"already unpacked"* ]]
}

@test "the manifest holds exactly one file, and the disk-space refusal of cnh-ips-bootstrap still applies to it" {
  publish --code-only
  [ "$(jq '.files | length' "$res/packages/cnh/manifest-$msum.json")" -eq 1 ]
  [ "$(jq -r '.files[0].path' "$res/packages/cnh/manifest-$msum.json")" = hps-system.tar.gz ]
  # a bootstrap refuses when the disk lacks room, whatever the manifest
  echo "1000 2000" > "$STATE/df"
  run bash "$S/cnh-ips-bootstrap" http://10.99.1.1 "$msum"
  [ "$status" -eq 3 ]
  [[ "$output" == *"not enough space"* ]]
  [ ! -e "$I/hps-system" ]
}

# a real ctrl-exec release at <res>/packages/ctrl-exec/ctrl-exec-latest.tar.gz (a regular file: the
# lab resources hold a link to the versioned file, which a manifest carries under the link's name)
ce_release() {
  local ver=$1 src="$TEST_DIR/ce-src"
  rm -rf "$src"
  mkdir -p "$src/ctrl-exec-$ver"
  printf '#!/bin/sh\n' > "$src/ctrl-exec-$ver/install.sh"
  printf '%s\n' "$ver" > "$src/ctrl-exec-$ver/VERSION"
  tar -czf "$res/packages/ctrl-exec/ctrl-exec-$ver.tar.gz" -C "$src" "ctrl-exec-$ver"
  ln -sfn "ctrl-exec-$ver.tar.gz" "$res/packages/ctrl-exec/ctrl-exec-latest.tar.gz"
}

@test "a code-only manifest with the ctrl-exec tarball replaces that one file and the tree, and removes and invalidates nothing else" {
  publish --pin "$pin"
  local full=$msum
  run bash "$S/cnh-ips-bootstrap" http://10.99.1.1 "$full"
  [ "$status" -eq 0 ]
  mkdir -p "$I/srv/hps-config" "$I/srv/hps-resources/nixos/other-pin" "$I/srv/hps-resources/images" "$I/srv/hps-resources/starter/nixos/26.05"
  printf 'registry' > "$I/srv/hps-config/cluster.db"
  printf 'extra' > "$I/srv/hps-resources/nixos/other-pin/bzImage"
  printf 'img' > "$I/srv/hps-resources/images/probe.qcow2"
  printf 'st' > "$I/srv/hps-resources/starter/nixos/26.05/manifest.json"
  printf 'env' > "$I/ips-run.args"
  rm -f "$res/packages/ctrl-exec/ctrl-exec-latest.tar.gz"
  ce_release 0.14.10
  ( cd "$I" && find . -type f ! -path './hps-system*' ! -path './bootstrap/*' ! -name 'ctrl-exec-latest.tar.gz' -print0 | sort -z | xargs -0 sha256sum > "$TEST_DIR/before" )
  printf 'v2\n' > "$sys/marker.txt"
  publish --code-only --with-ctrl-exec
  local code=$msum
  [ "$(jq '.files | length' "$res/packages/cnh/manifest-$code.json")" -eq 2 ]
  [ "$(jq -r '.files[1].path' "$res/packages/cnh/manifest-$code.json")" = srv/hps-resources/packages/ctrl-exec/ctrl-exec-latest.tar.gz ]
  run bash "$S/cnh-ips-bootstrap" http://10.99.1.1 "$code"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "BOOTSTRAP $code files=2 fetched=2 present=0 replaced=2" ]
  run ! grep -E '^\+ rm .*(nixos|packages|images|starter|hps-config|ips-run)' <<< "$output"
  # the ctrl-exec tarball on the CNH is the release the outer IPS serves, as a regular file under the latest name
  [ ! -L "$I/srv/hps-resources/packages/ctrl-exec/ctrl-exec-latest.tar.gz" ]
  [ "$(p3_171_sha "$I/srv/hps-resources/packages/ctrl-exec/ctrl-exec-latest.tar.gz")" = "$(p3_171_sha "$res/packages/ctrl-exec/ctrl-exec-0.14.10.tar.gz")" ]
  # every other file outside the tree is byte for byte what it was (the api-plugins deb, the pins, the state)
  ( cd "$I" && find . -type f ! -path './hps-system*' ! -path './bootstrap/*' ! -name 'ctrl-exec-latest.tar.gz' -print0 | sort -z | xargs -0 sha256sum > "$TEST_DIR/after" )
  cmp "$TEST_DIR/before" "$TEST_DIR/after"
  grep -q 'ctrl-exec-api-plugins-latest.deb' "$TEST_DIR/after"
  grep -q 'other-pin/bzImage' "$TEST_DIR/after"
  grep -q 'node-cnh/bzImage' "$TEST_DIR/after"
  grep -qx 'v2' "$I/hps-system/marker.txt"
}

@test "when the far side already holds the same ctrl-exec tarball nothing is fetched for it" {
  ce_release 0.14.10
  publish --code-only --with-ctrl-exec
  run bash "$S/cnh-ips-bootstrap" http://10.99.1.1 "$msum"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "BOOTSTRAP $msum files=2 fetched=2 present=0 replaced=0" ]
  # a new tree, the same ctrl-exec release
  printf 'v2\n' > "$sys/marker.txt"
  : > "$SHIM_LOG"
  publish --code-only --with-ctrl-exec
  run bash "$S/cnh-ips-bootstrap" http://10.99.1.1 "$msum"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "BOOTSTRAP $msum files=2 fetched=1 present=1 replaced=1" ]
  run ! grep -E '^curl .*ctrl-exec-latest\.tar\.gz' "$SHIM_LOG"
  grep -qE '^curl .*hps-system-' "$SHIM_LOG"
}

@test "a ctrl-exec release that cannot be read is refused at publish and nothing is written" {
  printf 'not a tarball' > "$res/packages/ctrl-exec/ctrl-exec-latest.tar.gz"
  run env HPS_CONFIG_BASE="$TEST_DIR/cfg" perl "$ROOT/bin/hps-cnh-publish" --resources "$res" --system "$sys" --code-only --with-ctrl-exec
  [ "$status" -eq 3 ]
  [[ "$output" == *"cannot be read"* ]]
  [ -z "$(ls "$res/packages/cnh" 2> /dev/null)" ]
}
