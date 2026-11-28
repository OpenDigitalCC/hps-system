#!/usr/bin/env bats
#
# ips-admin: `hps-workload set <name> --vm <vm> --provides-network on|off --priority N`
# passes the argument gate (plain tokens, no "/") and reaches the tool unchanged, so it
# works through the operator API; a "/" or ".." in the same places is still refused.

bats_require_minimum_version 1.5.0

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-305.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  W="$ROOT/ips-admin"
  mkdir -p "$TEST_DIR/sys/bin" "$TEST_DIR/bin"
  export HPS_BASE="$TEST_DIR"
  printf 'HPS_SYSTEM_BASE=%s\nHPS_CONFIG_BASE=%s/config\n' "$TEST_DIR/sys" "$TEST_DIR" > "$TEST_DIR/hps.conf"
  printf '#!/bin/bash\necho "tool=${0##*/} args=$*"\n' > "$TEST_DIR/sys/bin/hps-workload"
  chmod +x "$TEST_DIR/sys/bin/hps-workload"
  printf '#!/bin/bash\necho "$*" >> "$TEST_DIR/syslog"\n' > "$TEST_DIR/bin/logger"
  chmod +x "$TEST_DIR/bin/logger"
  export PATH="$TEST_DIR/bin:$PATH"
}

teardown() {
  rm -rf "$TEST_DIR"
}

@test "set with --vm, --provides-network and --priority reaches hps-workload" {
  run "$W/hps-workload" set router-s3 --vm router-s3 --provides-network on --priority 1 --dry-run --json
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-workload args=set router-s3 --vm router-s3 --provides-network on --priority 1 --dry-run --json"* ]]
}

@test "set with --boot-server: a plain name and the workload:vm form pass, workload/vm is refused at the gate" {
  run "$W/hps-workload" set s1-tch-001 --boot-server s1-ips --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"args=set s1-tch-001 --boot-server s1-ips --dry-run"* ]]
  run "$W/hps-workload" set s1-tch-001 --boot-server s1-ips:s1-ips
  [ "$status" -eq 0 ]
  [[ "$output" == *"--boot-server s1-ips:s1-ips"* ]]
  run "$W/hps-workload" set s1-tch-001 --boot-server s1-ips/s1-ips
  [ "$status" -ne 0 ]
  run "$W/hps-workload" set s1-tch-001 --boot-server none
  [ "$status" -eq 0 ]
}

@test "a slash or .. in the new options is refused" {
  run "$W/hps-workload" set router-s3 --vm ../x --priority 1
  [ "$status" -ne 0 ]
  run "$W/hps-workload" set router-s3 --vm a/b --provides-network on
  [ "$status" -ne 0 ]
}

@test "hps-workload set takes the new options in the tool itself" {
  run perl -I "$ROOT/lib/perl" -c "$ROOT/bin/hps-workload"
  [ "$status" -eq 0 ]
  run grep -c -- "--provides-network <on|off>" "$ROOT/bin/hps-workload"
  [ "$output" -ge 1 ]
  run grep -c -- "--boot-server <workload\[/vm\]|none>" "$ROOT/bin/hps-workload"
  [ "$output" -ge 1 ]
}

@test "set with --boot-nic: a number and none pass the gate and reach hps-workload unchanged" {
  run "$W/hps-workload" set s1-tch-004 --vm s1-tch-004 --boot-nic 1 --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-workload args=set s1-tch-004 --vm s1-tch-004 --boot-nic 1 --dry-run"* ]]
  run "$W/hps-workload" set s1-tch-004 --boot-nic none
  [ "$status" -eq 0 ]
  [[ "$output" == *"args=set s1-tch-004 --boot-nic none"* ]]
  run "$W/hps-workload" set s1-tch-004 --boot-nic 1/2
  [ "$status" -ne 0 ]
  run grep -c -- "--boot-nic <n|none>" "$ROOT/bin/hps-workload"
  [ "$output" -ge 1 ]
}

@test "set with --disk, --disk-mbps and --disk-iops: numbers, derived and none pass the gate and reach hps-workload unchanged" {
  run "$W/hps-workload" set s1-ips --vm s1-ips --disk root --disk-mbps 50 --disk-iops 2000 --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-workload args=set s1-ips --vm s1-ips --disk root --disk-mbps 50 --disk-iops 2000 --dry-run"* ]]
  run "$W/hps-workload" set s1-ips --disk-mbps derived --disk-iops none
  [ "$status" -eq 0 ]
  [[ "$output" == *"args=set s1-ips --disk-mbps derived --disk-iops none"* ]]
  run "$W/hps-workload" set s1-ips --disk a/b --disk-mbps 5
  [ "$status" -ne 0 ]
  run grep -c -- "--disk-mbps <n|derived>" "$ROOT/bin/hps-workload"
  [ "$output" -ge 1 ]
}
