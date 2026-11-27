#!/usr/bin/env bats
#
# The DHCP reservation follows the port a host booted from: the caller side of the
# job (allowlist in jobs-functions.sh) and dhcp_follow_boot (dns-dhcp-functions.sh),
# which queues it and waits, bounded, and never stops the boot.

bats_require_minimum_version 1.5.0

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-330.XXXXXX")"
  export TEST_DIR
  export HPS_JOBS_DIR="$TEST_DIR/jobs"
  hps_log() { echo "$*" >> "$TEST_DIR/hps.log"; }
  export -f hps_log
  source "${BATS_TEST_DIRNAME}/../../lib/hps-state.sh"
  source "${BATS_TEST_DIRNAME}/../../lib/functions.d/jobs-functions.sh"
  source "${BATS_TEST_DIRNAME}/../../lib/functions.d/dns-dhcp-functions.sh"
  hps_state_umask
}

teardown() {
  rm -rf "$TEST_DIR"
}

@test "dhcp-follow takes the host MAC and the previous reserved MAC, 12 lowercase hex each" {
  run hps_job_validate dhcp-follow 525400000001 38eaa73603d8
  [ "$status" -eq 0 ]
}

@test "dhcp-follow refuses one argument, three arguments, colons and upper case" {
  run hps_job_validate dhcp-follow 525400000001
  [ "$status" -eq 1 ]
  run hps_job_validate dhcp-follow 525400000001 38eaa73603d8 x
  [ "$status" -eq 1 ]
  run hps_job_validate dhcp-follow 52:54:00:00:00:01 38eaa73603d8
  [ "$status" -eq 1 ]
  run hps_job_validate dhcp-follow 525400000001 38EAA73603D8
  [ "$status" -eq 1 ]
}

@test "dhcp_follow_boot queues the job with the two MACs and waits for it" {
  hps_job_submit() { echo "$*" > "$TEST_DIR/submitted"; echo 0123abcd; }
  hps_job_wait() { echo "$*" > "$TEST_DIR/waited"; return 0; }
  run dhcp_follow_boot 525400000001 525400000001 38eaa73603d8
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_DIR/submitted")" = "dhcp-follow 525400000001 525400000001" ]
  [ "$(cat "$TEST_DIR/waited")" = "0123abcd 20" ]
  grep -q "moved to 38eaa73603d8" "$TEST_DIR/hps.log"
}

@test "the wait is bounded by HPS_DHCP_FOLLOW_WAIT" {
  hps_job_submit() { echo 0123abcd; }
  hps_job_wait() { echo "$2" > "$TEST_DIR/waited"; return 0; }
  HPS_DHCP_FOLLOW_WAIT=7 run dhcp_follow_boot 525400000001 525400000001 38eaa73603d8
  [ "$(cat "$TEST_DIR/waited")" = "7" ]
}

@test "a job that does not finish in time is logged and the boot goes on" {
  hps_job_submit() { echo 0123abcd; }
  hps_job_wait() { return 124; }
  run dhcp_follow_boot 525400000001 525400000001 38eaa73603d8
  [ "$status" -eq 0 ]
  grep -q "did not finish in time (exit 124)" "$TEST_DIR/hps.log"
}

@test "a job that cannot be queued is logged and the boot goes on" {
  hps_job_submit() { return 2; }
  run dhcp_follow_boot 525400000001 525400000001 38eaa73603d8
  [ "$status" -eq 0 ]
  grep -q "not queued" "$TEST_DIR/hps.log"
}
