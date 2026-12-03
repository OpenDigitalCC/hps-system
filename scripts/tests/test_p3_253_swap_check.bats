#!/usr/bin/env bats
#
# Node check swap (check_swap_use: /proc/meminfo and two /proc/vmstat samples;
# no swap is OK). The sleep shim copies the "after" vmstat in place of waiting.

bats_require_minimum_version 1.5.0

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  P="$ROOT/node-manager/nixos-26/plugins"
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-253.XXXXXX")"
  export TEST_DIR
  mkdir -p "$TEST_DIR/proc" "$TEST_DIR/bin"
  printf '#!/bin/sh\ncp "%s/vmstat.after" "%s/proc/vmstat"\n' "$TEST_DIR" "$TEST_DIR" > "$TEST_DIR/bin/sleep-shim"
  chmod +x "$TEST_DIR/bin/sleep-shim"
  export HPS_SLEEP="$TEST_DIR/bin/sleep-shim"
  export HPS_PROC="$TEST_DIR/proc"
}

teardown() {
  rm -rf "$TEST_DIR"
}

# swap_fixture <SwapTotal kB> <SwapFree kB> <pswpin before> <after> <pswpout before> <after>
swap_fixture() {
  printf 'MemTotal: 16000000 kB\nSwapTotal: %s kB\nSwapFree: %s kB\n' "$1" "$2" > "$TEST_DIR/proc/meminfo"
  printf 'nr_free_pages 1\npswpin %s\npswpout %s\n' "$3" "$5" > "$TEST_DIR/proc/vmstat"
  printf 'nr_free_pages 1\npswpin %s\npswpout %s\n' "$4" "$6" > "$TEST_DIR/vmstat.after"
}

@test "the plugin is shellcheck clean, has the PATH marker, and refuses bad usage (UNKNOWN)" {
  shellcheck -s bash -S warning "$P/check_swap_use"
  grep -qx '# @HPS_PATH@' "$P/check_swap_use"
  run "$P/check_swap_use" -i 9
  [ "$status" -eq 3 ]
  run "$P/check_swap_use" -w 90 -c 80
  [ "$status" -eq 3 ]
}

@test "swap: no swap configured is OK with swap_total=0 (never UNKNOWN or WARNING)" {
  swap_fixture 0 0 0 0 0 0
  run "$P/check_swap_use"
  [ "$status" -eq 0 ]
  [[ "$output" == "SWAP OK - no swap configured | used_pct=0%;50;80;0;100 swap_total=0B swap_used=0B swap_free=0B swap_in_Bps=0 swap_out_Bps=0" ]]
}

@test "swap: little used, nothing swapped in: OK with totals and rates" {
  swap_fixture 1048576 1015808 100 100 200 205
  run "$P/check_swap_use"
  [ "$status" -eq 0 ]
  [[ "$output" == "SWAP OK - 3.1% used (32.0 MiB of 1.0 GiB), in 0.0 KiB/s out 20.0 KiB/s | used_pct=3.1%;50;80;0;100 swap_total=1073741824B swap_used=33554432B swap_free=1040187392B swap_in_Bps=0 swap_out_Bps=20480" ]]
}

@test "swap: pages swapped in during the sample is WARNING (memory pressure)" {
  swap_fixture 1048576 1015808 100 140 200 200
  run "$P/check_swap_use" -i 2
  [ "$status" -eq 1 ]
  [[ "$output" == "SWAP WARNING - 3.1% used"*"in 80.0 KiB/s out 0.0 KiB/s, swapping in (memory pressure) |"*"swap_in_Bps=81920 swap_out_Bps=0" ]]
}

@test "swap: a node with swap (lab DL360: 4 GiB), idle, is OK; the page size scales the rates" {
  swap_fixture 4194300 4194300 0 0 10 12
  HPS_PAGESIZE=16384 run "$P/check_swap_use"
  [ "$status" -eq 0 ]
  [[ "$output" == "SWAP OK - 0.0% used (0.0 MiB of 4.0 GiB), in 0.0 KiB/s out 32.0 KiB/s |"*"swap_total=4294963200B"*"swap_out_Bps=32768" ]]
}

@test "swap: used 50% is WARNING, 80% CRITICAL; -w and -c move them" {
  swap_fixture 1000 500 0 0 0 0
  run "$P/check_swap_use"
  [ "$status" -eq 1 ]
  [[ "$output" == "SWAP WARNING - 50.0% used"* ]]
  swap_fixture 1000 200 0 0 0 0
  run "$P/check_swap_use"
  [ "$status" -eq 2 ]
  [[ "$output" == "SWAP CRITICAL - 80.0% used"* ]]
  run "$P/check_swap_use" -w 85 -c 95
  [ "$status" -eq 0 ]
}

@test "swap: unreadable /proc files are UNKNOWN" {
  run "$P/check_swap_use"
  [ "$status" -eq 3 ]
  [[ "$output" == "SWAP UNKNOWN - cannot read"* ]]
}
