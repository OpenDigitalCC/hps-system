#!/usr/bin/env bats
bats_require_minimum_version 1.5.0
#
# The freeze of the IPS state (docs/STATE.md, "The freeze"), the operator gate (ips-admin/ips-admin-exec): while the
# state is frozen the gate lets through what only reads, the push of the state and the freeze verbs, and refuses every
# other call with the freeze line (exit 2) before the tool runs. A verb that is not named in the gate's list is refused.
# Not frozen, nothing changes. hps-state freeze and thaw are open to the gate with their one option.

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/bsl4-16.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  W="$ROOT/ips-admin"
  mkdir -p "$TEST_DIR/sys/bin" "$TEST_DIR/bin" "$TEST_DIR/config"
  ln -s "$ROOT/lib" "$TEST_DIR/sys/lib"
  export HPS_BASE="$TEST_DIR"
  printf 'HPS_SYSTEM_BASE=%s\nHPS_CONFIG_BASE=%s/config\n' "$TEST_DIR/sys" "$TEST_DIR" > "$TEST_DIR/hps.conf"
  local t
  for t in hps-onboard hps-node hps-storage hps-workload hps-cluster-config hps-state hps-state-push-queued hps-log hps-metrics hps-issues hps-pins hps-tenant hps-bmc hps-monitor; do
    cat > "$TEST_DIR/sys/bin/$t" << 'EOT'
#!/bin/bash
echo "tool=${0##*/} args=$*"
EOT
    chmod +x "$TEST_DIR/sys/bin/$t"
  done
  cat > "$TEST_DIR/bin/logger" << 'EOT'
#!/bin/bash
echo "$*" >> "$TEST_DIR/syslog"
EOT
  chmod +x "$TEST_DIR/bin/logger"
  export PATH="$TEST_DIR/bin:$PATH"
  printf 'since=1800000000\nby=tester\nreason=cutover\n' > "$TEST_DIR/config/FREEZE"
  LINE='ips-admin: refused: the state is frozen since 2027-01-15T08:00:00Z by tester (reason cutover): hps-state thaw ends the freeze'
}

teardown() { rm -rf "$TEST_DIR"; }

# shellcheck disable=SC2154
blocked() { # the call is refused with the freeze line, exit 2, and the tool did not run
  run --separate-stderr "$W/$1" "${@:2}"
  [ "$status" -eq 2 ] || { echo "$*: exit $status: $output"; false; }
  [ "$stderr" == "$LINE" ] || { echo "$*: stderr: $stderr"; false; }
  [[ "$output" != *"tool="* ]]
}

open() { # the call runs
  run "$W/$1" "${@:2}"
  [ "$status" -eq 0 ] || { echo "$*: exit $status: $output"; false; }
  [[ "$output" == *"tool="* ]]
}

@test "frozen: the verbs that change things are refused with the freeze line and the tool does not run" {
  blocked hps-onboard assign 525400aabb01 --type SCH --profile x
  blocked hps-onboard set-key bsl1 --host-key a=b
  blocked hps-cluster-config set workload_autostart off
  blocked hps-cluster-config --cluster lab set workload_autostart off
  blocked hps-cluster-config apply f
  blocked hps-cluster-config sysadmin-key add f
  blocked hps-node net-up bsl1
  blocked hps-node power-off bsl1
  blocked hps-storage bsl1 up
  blocked hps-storage bsl1 create pool
  blocked hps-workload start t0
  blocked hps-workload create t0
  blocked hps-workload destroy t0
  blocked hps-issues resolve 20261201-001
  blocked hps-pins delete p
  blocked hps-monitor run
  blocked hps-tenant acme start t0
  blocked hps-bmc on bsl1
}

@test "frozen: the reads are open" {
  open hps-onboard list
  open hps-onboard show bsl1
  open hps-cluster-config show
  open hps-cluster-config --cluster lab show
  open hps-cluster-config get workload_autostart
  open hps-cluster-config sysadmin-key list
  open hps-node net-status bsl1
  open hps-node disks bsl1
  open hps-node disks bsl1 --json
  open hps-storage bsl1 status
  open hps-workload list
  open hps-workload status t0
  open hps-issues list
  open hps-pins list
  open hps-log events
  open hps-metrics usage --hours 1 --json
  open hps-metrics last all
  open hps-metrics series all
  open hps-tenant acme list
  open hps-bmc status bsl1
}

@test "frozen: hps-state reads, push, freeze and thaw are open; the push is the queued job" {
  open hps-state generation
  open hps-state status
  open hps-state targets --json
  run "$W/hps-state" push --json
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-state-push-queued args=--json"* ]]
  run "$W/hps-state" freeze --reason cutover
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-state args=freeze --reason cutover"* ]]
  run "$W/hps-state" thaw
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-state args=thaw"* ]]
}

@test "hps-state freeze and thaw take only what they take" {
  run "$W/hps-state" freeze --root /x
  [ "$status" -eq 2 ]
  [[ "$output" == *"not open to ips-admin"* ]]
  run "$W/hps-state" freeze --bogus
  [ "$status" -eq 2 ]
  [[ "$output" == *"freeze takes only --reason"* ]]
  run "$W/hps-state" freeze --reason
  [ "$status" -eq 2 ]
  [[ "$output" == *"--reason needs a text token"* ]]
  run "$W/hps-state" thaw now
  [ "$status" -eq 2 ]
  [[ "$output" == *"thaw takes no argument"* ]]
}

@test "not frozen: the same verbs run as before" {
  rm -f "$TEST_DIR/config/FREEZE"
  open hps-onboard assign 525400aabb01 --type SCH --profile x
  open hps-cluster-config set workload_autostart off
  open hps-node net-up bsl1
  open hps-workload start t0
  open hps-monitor run
}

@test "frozen and the line cannot be built: the gate still refuses" {
  rm -f "$TEST_DIR/sys/lib"
  run --separate-stderr "$W/hps-node" net-up bsl1
  [ "$status" -eq 2 ]
  [ "$stderr" == "ips-admin: refused: the state is frozen: hps-state thaw ends the freeze" ]
}
