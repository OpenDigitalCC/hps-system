#!/usr/bin/env bats
#
# Step 12 batch 3b part D: the cnh-ips-bootstrap in the repository (the container hosts that
# receive a package set run an older image whose copy of it cannot change) takes a code-only
# manifest that lists a package set, as hps-cnh-publish writes it: every path and url is in its
# rules, every file arrives verified, the set's manifest.json is fetched last, and a second run
# fetches nothing. The script is run unchanged.

bats_require_minimum_version 1.5.0
load p2_30_helpers
load p3_171_helpers

BASE=http://10.99.1.1

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-403.XXXXXX")"
  export TEST_DIR
  p3_171_setup
  I="$HPS_CNH_ROOT/var/lib/hps-ips"
  mkdir -p "$I"
  p3_171_mount "$I" "$HPS_CNH_ROOT/var/lib/containers/hps-ips"
  ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  RES="$TEST_DIR/res"
  SYS="$TEST_DIR/sys"
  mkdir -p "$RES/packages/cnh" "$RES/packages/bsl-base/1" "$SYS/scripts"
  printf '#!/bin/bash\n' > "$SYS/scripts/run-hps.sh"
  chmod 0755 "$SYS/scripts/run-hps.sh"
  printf 'tang' > "$RES/packages/bsl-base/1/tang_11-2_amd64.deb"
  printf 'uidmap' > "$RES/packages/bsl-base/1/uidmap_1%3a4.17.4-2+deb13u1_amd64.deb"
  printf 'libfoo' > "$RES/packages/bsl-base/1/libfoo1_2.0_amd64.deb"
  printf 'parser' > "$RES/packages/bsl-base/1/libhtml-parser-perl_3.83-2~deb13u1_amd64.deb"
  perl "$ROOT/bin/hps-cnh-publish" --index packages/bsl-base/1 --resources "$RES" > "$TEST_DIR/index.out"
  perl "$ROOT/bin/hps-cnh-publish" --code-only --package packages/bsl-base/1 --resources "$RES" --system "$SYS" > "$TEST_DIR/publish.out"
  MSUM="$(sed -n 's/^MANIFEST \([0-9a-f]\{64\}\) .*/\1/p' "$TEST_DIR/publish.out")"
  mkdir -p "$STATE/www"
  cp -r "$RES/packages" "$STATE/www/"
}

teardown() {
  rm -rf "$TEST_DIR"
}

@test "the index renames the encoded epoch and the manifest lists the clean names" {
  grep -q '^renamed: uidmap_1%3a4' "$TEST_DIR/index.out"
  jq -e '.files | has("uidmap_1_4.17.4-2+deb13u1_amd64.deb")' "$RES/packages/bsl-base/1/manifest.json"
}

@test "the unchanged cnh-ips-bootstrap accepts the manifest and puts the set under packages/NAME/VERSION" {
  run bash "$S/cnh-ips-bootstrap" "$BASE" "$MSUM"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "BOOTSTRAP $MSUM files=6 fetched=6 present=0 replaced=0" ]
  local d="$I/srv/hps-resources/packages/bsl-base/1"
  [ "$(cat "$d/tang_11-2_amd64.deb")" = tang ]
  [ "$(cat "$d/uidmap_1_4.17.4-2+deb13u1_amd64.deb")" = uidmap ]
  [ "$(cat "$d/libfoo1_2.0_amd64.deb")" = libfoo ]
  [ "$(cat "$d/libhtml-parser-perl_3.83-2_deb13u1_amd64.deb")" = parser ]
  cmp "$d/manifest.json" "$RES/packages/bsl-base/1/manifest.json"
  run ! bash -c "find '$I' -name '*.part' | grep ."
}

@test "a second run fetches nothing" {
  run bash "$S/cnh-ips-bootstrap" "$BASE" "$MSUM"
  [ "$status" -eq 0 ]
  run bash "$S/cnh-ips-bootstrap" "$BASE" "$MSUM"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "BOOTSTRAP $MSUM files=6 fetched=0 present=6 replaced=0" ]
}

@test "a name outside its path rule is refused whole, before any download (why the index refuses a tilde)" {
  local bad
  bad=$(jq -c '.files += [{path:"srv/hps-resources/packages/bsl-base/1/p_1.0~rc1_amd64.deb", url:"packages/bsl-base/1/p_1.0~rc1_amd64.deb", sha256:"0000000000000000000000000000000000000000000000000000000000000000", size:1}]' "$STATE/www/packages/cnh/manifest-$MSUM.json")
  printf '%s\n' "$bad" > "$TEST_DIR/bad.json"
  local bsum
  bsum=$(p3_171_sha "$TEST_DIR/bad.json")
  cp "$TEST_DIR/bad.json" "$STATE/www/packages/cnh/manifest-$bsum.json"
  run bash "$S/cnh-ips-bootstrap" "$BASE" "$bsum"
  [ "$status" -eq 3 ]
  [[ "$output" == *"outside hps-system.tar.gz"* ]]
}
