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
  for t in hps-onboard hps-node hps-storage hps-workload hps-cluster-config hps-state hps-state-push-queued hps-log hps-metrics hps-issues hps-maintenance hps-pins hps-tenant hps-bmc hps-monitor hps-bootstrap; do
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
  blocked hps-maintenance open --reason dl360-move
  blocked hps-maintenance close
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
  open hps-maintenance show
  open hps-maintenance show --json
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

@test "frozen: hps-bootstrap is open for its reads and dry runs only" {
  open hps-bootstrap disk-show bsl1
  open hps-bootstrap image-list --json
  open hps-bootstrap ips-status bsl1
  open hps-bootstrap ips-log bsl1 --lines 20
  open hps-bootstrap host-vm-list bsl1
  open hps-bootstrap host-vm-console bsl1 vm1 --lines 15
  open hps-bootstrap state-key bsl1 check
  open hps-bootstrap state-key bsl1 status
  open hps-bootstrap key-server bsl1 status
  open hps-bootstrap build --dry-run
  open hps-bootstrap build --rebuild-check
  open hps-bootstrap sync --dry-run
  # a dry run: the verbs that change nothing unless --apply, with no --apply
  open hps-bootstrap deploy --host bsl1 --boot-disk ata-X1 --host-address 10.9.0.5/24 --boot-nic-mac 52:54:00:aa:bb:cc
  open hps-bootstrap update bsl1 --dry-run
  open hps-bootstrap ips-net bsl1 --bridge br-ips --address 10.9.0.5/24
  open hps-bootstrap ips-resources bsl1 --all --dry-run
  open hps-bootstrap ips-float bsl1 --move
  open hps-bootstrap image-prune --keep 1
  open hps-bootstrap image-export
  open hps-bootstrap image-import
  # ips-op: open when the verb it runs in the container is open here
  open hps-bootstrap ips-op bsl1 hps-onboard list
  open hps-bootstrap ips-op bsl1 hps-state thaw
  open hps-bootstrap ips-op bsl1 hps-cluster-config show
  blocked hps-bootstrap ips-op bsl1 hps-onboard assign 525400aabb01 --type SCH
  blocked hps-bootstrap ips-op bsl1 hps-workload create t0
  blocked hps-bootstrap ips-op bsl1 hps-cluster-config set a b
  blocked hps-bootstrap ips-op bsl1 hps-bootstrap ips-net x --apply
  blocked hps-bootstrap ips-op bsl1
}

@test "frozen: hps-bootstrap with --apply, and the verbs that change a host, are refused with the freeze line" {
  blocked hps-bootstrap deploy --host bsl1 --boot-disk ata-X1 --apply
  blocked hps-bootstrap update bsl1 --apply
  blocked hps-bootstrap update bsl1 --rollback --apply
  blocked hps-bootstrap ips-net bsl1 --default --apply
  blocked hps-bootstrap ips-image bsl1 --apply
  blocked hps-bootstrap ips-seed bsl1 --code --apply
  blocked hps-bootstrap ips-seed bsl1 --new-cluster x1 --apply
  blocked hps-bootstrap ips-float bsl1 --enable --apply
  blocked hps-bootstrap host-vm-start bsl1 vm1 --apply
  blocked hps-bootstrap host-vm-resume bsl1 vm1 --apply
  blocked hps-bootstrap host-vm-add bsl1 vm1 --apply
  blocked hps-bootstrap cluster-vm bsl1 --remove --apply
  blocked hps-bootstrap image-prune --apply
  blocked hps-bootstrap image-export --apply
  blocked hps-bootstrap image-import --apply
  blocked hps-bootstrap state-key bsl1 init
  blocked hps-bootstrap state-key bsl1 discard
  blocked hps-bootstrap state-key bsl1 discard --apply
  blocked hps-bootstrap state-key bsl1 open
  blocked hps-bootstrap state-key bsl1 servers http://10.0.0.5
  blocked hps-bootstrap key-server bsl1 setup
  blocked hps-bootstrap key-server bsl1 setup --port 7500
  blocked hps-bootstrap key-server bsl1 setup --port 7500 --keep-port 80
  blocked hps-bootstrap ips-op bsl1 hps-onboard assign x
  blocked hps-bootstrap-ips-op-input bsl1 hps-workload-define w1
}

@test "frozen: the steps of the cutover that run frozen are open with --apply (the level seed, the resources, the way back, the arming)" {
  open hps-bootstrap ips-seed bsl1 --from-replica --max-behind 0 --apply
  open hps-bootstrap ips-resources bsl1 --all --apply
  open hps-bootstrap ips-resources bsl1 --set core --apply
  open hps-bootstrap ips-image bsl1 --remove --apply
  open hps-node bundle-refresh bsl1
}

@test "not frozen: hps-bootstrap runs with --apply" {
  rm -f "$TEST_DIR/config/FREEZE"
  open hps-bootstrap deploy --host bsl1 --boot-disk ata-X1 --apply
  open hps-bootstrap key-server bsl1 setup
  open hps-bootstrap key-server bsl1 setup --port 7500
  open hps-bootstrap key-server bsl1 setup --port 7500 --keep-port 80
  open hps-bootstrap image-import --apply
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
