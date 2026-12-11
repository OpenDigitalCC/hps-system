#!/usr/bin/env bats
bats_require_minimum_version 1.5.0
#
# hps-bootstrap ips-carry and hps-node carry-publish through the ips-admin gate (ips-admin/ips-admin-exec): the one URL form the gate admits after
# ips-carry --from (http:// and an IPv4 address and an optional port, nothing wider, and nowhere else), the options of the verb, and the freeze:
# with --apply the verb is refused while the state is frozen, the dry run is open.

W_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
M=$(printf 'ab%.0s' {1..32})

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/bsl4-25.XXXXXX")"
  export TEST_DIR
  W="$W_ROOT/ips-admin"
  mkdir -p "$TEST_DIR/sys/bin" "$TEST_DIR/bin" "$TEST_DIR/config"
  export HPS_BASE="$TEST_DIR"
  printf 'HPS_SYSTEM_BASE=%s\nHPS_CONFIG_BASE=%s/config\n' "$TEST_DIR/sys" "$TEST_DIR" > "$TEST_DIR/hps.conf"
  for t in hps-node hps-bootstrap; do
    printf '#!/bin/bash\necho "tool=${0##*/} args=$*"\n' > "$TEST_DIR/sys/bin/$t"
    chmod +x "$TEST_DIR/sys/bin/$t"
  done
  printf '#!/bin/bash\n' > "$TEST_DIR/bin/logger"
  chmod +x "$TEST_DIR/bin/logger"
  export PATH="$TEST_DIR/bin:$PATH"
}

teardown() {
  rm -rf "$TEST_DIR"
}

@test "ips-carry --from admits http://<IPv4>[:port] and passes its options" {
  run "$W/hps-bootstrap" ips-carry bsl1 --from http://192.0.2.9 --manifest "$M"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"args=ips-carry bsl1 --from http://192.0.2.9 --manifest $M"* ]]
  run "$W/hps-bootstrap" ips-carry bsl1 --from http://192.0.2.9:8080 --manifest "$M" --no-restart --apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"args=ips-carry bsl1 --from http://192.0.2.9:8080 --manifest $M --no-restart --apply"* ]]
}

@test "after ips-carry --from nothing wider than http://<IPv4>[:port] is admitted" {
  for bad in http://carry.example http://carry.example:8080 http://box.local http://192.0.2.9/ http://192.0.2.9/x http://192.0.2.9:8080/x https://192.0.2.9 \
    http://user@192.0.2.9 http://192.0.2.9:80x http://192.0.2.9: ftp://192.0.2.9 file:///etc/passwd /srv/x http://192.0.2.9/../x 'http://192.0.2.9 x' http://192.0.2.9,http://192.0.2.10; do
    run "$W/hps-bootstrap" ips-carry bsl1 --from "$bad" --manifest "$M" --apply
    [ "$status" -eq 2 ] || { echo "$bad: $status $output"; return 1; }
  done
  run "$W/hps-bootstrap" ips-carry bsl1 "--from=http://192.0.2.9" --manifest "$M"
  [ "$status" -eq 2 ]
  run "$W/hps-bootstrap" ips-carry bsl1 --manifest "$M" http://192.0.2.9
  [ "$status" -eq 2 ]
  run "$W/hps-bootstrap" ips-carry bsl1 --from "$(printf 'http://192.0.2.9:%s' 1234567890123456789012345)" --manifest "$M"
  [ "$status" -eq 2 ]
}

@test "the URL form of --from is open for ips-carry only" {
  run "$W/hps-bootstrap" ips-seed bsl1 --from http://192.0.2.9 --code
  [ "$status" -eq 2 ]
  run "$W/hps-bootstrap" ips-resources bsl1 --from http://192.0.2.9 --all
  [ "$status" -eq 2 ]
  run "$W/hps-bootstrap" ips-net bsl1 http://192.0.2.9
  [ "$status" -eq 2 ]
  run "$W/hps-bootstrap" ips-image bsl1 --from http://192.0.2.9
  [ "$status" -eq 2 ]
  run "$W/hps-bootstrap" ips-float bsl1 --from http://192.0.2.9
  [ "$status" -eq 2 ]
  run "$W/hps-bootstrap" deploy --host bsl1 --from http://192.0.2.9
  [ "$status" -eq 2 ]
  run "$W/hps-node" carry-in cnh-001 --from http://192.0.2.9
  [ "$status" -eq 2 ]
  run "$W/hps-node" carry-publish --from http://192.0.2.9
  [ "$status" -eq 2 ]
}

@test "ips-carry takes no other option: a path option and an unknown one are refused" {
  for opt in --out --work --resources --system --debs --tree --keyring --bogus --force --ctrl-exec; do
    run "$W/hps-bootstrap" ips-carry bsl1 --from http://192.0.2.9 --manifest "$M" "$opt" x
    [ "$status" -eq 2 ] || { echo "$opt: $status $output"; return 1; }
  done
}

@test "while the state is frozen ips-carry with --apply is refused and the dry run is open" {
  touch "$TEST_DIR/config/FREEZE"
  run "$W/hps-bootstrap" ips-carry bsl1 --from http://192.0.2.9 --manifest "$M" --apply
  [ "$status" -eq 2 ]
  [[ "$output" == *"refused: the state is frozen"* ]]
  run "$W/hps-bootstrap" ips-carry bsl1 --from http://192.0.2.9 --manifest "$M" --no-restart --apply
  [ "$status" -eq 2 ]
  run "$W/hps-bootstrap" ips-carry bsl1 --from http://192.0.2.9 --manifest "$M"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"args=ips-carry bsl1 --from http://192.0.2.9 --manifest $M"* ]]
  rm "$TEST_DIR/config/FREEZE"
  run "$W/hps-bootstrap" ips-carry bsl1 --from http://192.0.2.9 --manifest "$M" --apply
  [ "$status" -eq 0 ]
}

@test "hps-node carry-publish passes its options (a package set as NAME:VERSION) and the dry run" {
  run "$W/hps-node" carry-publish --dry-run --package debian-bsl:13.7 --package ips-image:cafe0002
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"args=carry-publish --dry-run --package debian-bsl:13.7 --package ips-image:cafe0002"* ]]
  run "$W/hps-node" carry-publish --package packages/debian-bsl/13.7
  [ "$status" -eq 2 ]
  run "$W/hps-node" carry-publish --system /srv/x
  [ "$status" -eq 2 ]
}
