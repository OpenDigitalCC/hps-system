#!/usr/bin/env bats
#
# A host that answers "script not permitted: not in scripts.conf" to hps-monitor's nagios-check call is reachable
# and NOT MONITORED (docs/MONITORING.md, "A host without nagios-check"). The wiring through the real tools: the
# monitor logs the state, hps-metrics prints it plainly and in JSON. The readings are t/568-monitor-not-monitored.t.

bats_require_minimum_version 1.5.0

ROOT="${BATS_TEST_DIRNAME}/../.."

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-568.XXXXXX")"
  mkdir -p "$TEST_DIR/log" "$TEST_DIR/cfg/clusters/lab/cluster.db" "$TEST_DIR/cfg/clusters/lab/hosts"
  export HPS_LOG="$TEST_DIR/log"
  export HPS_CONFIG_BASE="$TEST_DIR/cfg"
  export HPS_SYSTEM_REGISTRY="$TEST_DIR/cfg/system.db"
  NOW="$(date -u +%Y-%m-%dT%H:%M:%S).000000+00:00"
  printf '%s metric ips hps: HPS-EVENT pri=info kind=monitor subject=bsltest-1.lab.hps state=not-monitored hps-monitor: host=bsltest-1.lab.hps state=NOT_MONITORED nagios-check is not permitted on this host\n' \
    "$NOW" > "$TEST_DIR/log/metrics.log"
}

teardown() {
  rm -rf "$TEST_DIR"
}

@test "hps-metrics last prints NOT MONITORED plainly and never says unreachable" {
  run --separate-stderr "$ROOT/bin/hps-metrics" last all
  [ "$status" -eq 0 ]
  [[ "$output" == *"bsltest-1.lab.hps"*" NOT_MONITORED compound -%"* ]]
  [[ "$output" == *"  NOT MONITORED: nagios-check is not permitted on this host"* ]]
  [[ "$output" != *[Uu]nreachable* ]]
}

@test "hps-metrics last --json carries not_monitored and not_monitored_at, and no unreachable" {
  run --separate-stderr "$ROOT/bin/hps-metrics" last all --json
  [ "$status" -eq 0 ]
  [[ "$output" == *'"worst":"NOT_MONITORED"'* ]]
  [[ "$output" == *'"not_monitored":"nagios-check is not permitted on this host"'* ]]
  [[ "$output" == *'"not_monitored_at":"'* ]]
  [[ "$output" != *'"unreachable"'* ]]
}

@test "the issue rules resolve unreachable on the not monitored line, and the docs name the state" {
  grep -q 'state=not-monitored hps-monitor: host=(?<host>\\S+) state=NOT_MONITORED' "$ROOT/lib/hps-issue-rules.conf"
  grep -q 'NOT_MONITORED' "$ROOT/docs/MONITORING.md"
  grep -q 'NOT MONITORED' "$ROOT/docs/MONITORING.md"
  grep -q 'not-monitored' "$ROOT/docs/LOGGING.md"
}
