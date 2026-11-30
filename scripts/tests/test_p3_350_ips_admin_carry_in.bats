#!/usr/bin/env bats
#
# hps-node carry-in through the ips-admin gate: hps-node is open as a whole, so the verb needs no
# wrapper of its own; the one thing the gate learns is that the value after --image is an image
# reference (docker.io/library/ips-hps:latest), which a token rule would refuse for its "/".

bats_require_minimum_version 1.5.0

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-350.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  W="$ROOT/ips-admin"
  mkdir -p "$TEST_DIR/sys/bin" "$TEST_DIR/bin"
  export HPS_BASE="$TEST_DIR"
  printf 'HPS_SYSTEM_BASE=%s\nHPS_CONFIG_BASE=%s/config\n' "$TEST_DIR/sys" "$TEST_DIR" > "$TEST_DIR/hps.conf"
  for t in hps-node hps-storage; do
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

@test "hps-node carry-in passes its options, an image reference with slashes and an address CIDR" {
  run "$W/hps-node" carry-in cnh-001 --dry-run --no-restart --wait 120
  [ "$status" -eq 0 ]
  [[ "$output" == *"args=carry-in cnh-001 --dry-run --no-restart --wait 120"* ]]
  run "$W/hps-node" carry-in cnh-001 --image docker.io/library/ips-hps:latest --iface enp2s0 --address 10.15.0.1/24
  [ "$status" -eq 0 ]
  [[ "$output" == *"args=carry-in cnh-001 --image docker.io/library/ips-hps:latest --iface enp2s0 --address 10.15.0.1/24"* ]]
}

@test "a slash is accepted only after --image, and only as an image reference" {
  run "$W/hps-node" carry-in cnh-001 docker.io/library/ips-hps:latest
  [ "$status" -eq 2 ]
  run "$W/hps-node" carry-in cnh-001 --iface docker.io/x
  [ "$status" -eq 2 ]
  run "$W/hps-node" carry-in cnh-001 --image 'a/b;c'
  [ "$status" -eq 2 ]
  run "$W/hps-node" carry-in cnh-001 --image '../x'
  [ "$status" -eq 2 ]
  run "$W/hps-node" carry-in cnh-001 --image '/abs/path'
  [ "$status" -eq 2 ]
  run "$W/hps-node" carry-in cnh-001 --image 'Up/Case'
  [ "$status" -eq 2 ]
  run "$W/hps-storage" status --image docker.io/library/ips-hps:latest
  [ "$status" -eq 2 ]
}
