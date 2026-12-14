#!/usr/bin/env bats
#
# ips-admin: hps-storage pool-detach and pool-attach go through the operator API's own argument
# filter (ips-admin/ips-admin-exec): the pool and the disk are plain tokens (a disk is a
# /dev/disk/by-id name without its directory: a "/" is refused there), --wipe and --dry-run pass,
# a path to a disk does not. The tool is a shim in a fake HPS tree named by hps.conf.

bats_require_minimum_version 1.5.0

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/rebuild-r2-gate.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export ROOT
  W="$ROOT/ips-admin"
  mkdir -p "$TEST_DIR/sys/bin" "$TEST_DIR/bin"
  export HPS_BASE="$TEST_DIR"
  printf 'HPS_SYSTEM_BASE=%s\nHPS_CONFIG_BASE=%s/config\n' "$TEST_DIR/sys" "$TEST_DIR" > "$TEST_DIR/hps.conf"
  for t in hps-storage; do
    cat > "$TEST_DIR/sys/bin/$t" <<'EOT'
#!/bin/bash
echo "tool=${0##*/} args=$*"
EOT
    chmod +x "$TEST_DIR/sys/bin/$t"
  done
  cat > "$TEST_DIR/bin/logger" <<'EOT'
#!/bin/bash
echo "$*" >> "$TEST_DIR/syslog"
EOT
  chmod +x "$TEST_DIR/bin/logger"
  export PATH="$TEST_DIR/bin:$PATH"
}

teardown() {
  rm -rf "$TEST_DIR"
}

@test "hps-storage pool-detach passes the gate with a pool and a plain by-id name; the run is logged" {
  run "$W/hps-storage" sch-001 pool-detach lab ata-Samsung_SSD_870_QVO_1TB_S5RRNF0W123456V
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"tool=hps-storage args=sch-001 pool-detach lab ata-Samsung_SSD_870_QVO_1TB_S5RRNF0W123456V"* ]]
  run "$W/hps-storage" sch-001 pool-detach lab ata-SSD2 --dry-run --json
  [ "$status" -eq 0 ]
  grep -q 'ips-admin.*run tool=hps-storage args=sch-001 pool-detach lab ata-SSD2 --dry-run --json' "$TEST_DIR/syslog"
}

@test "hps-storage pool-attach passes with --wipe and --allow-any-pool-name" {
  run "$W/hps-storage" sch-001 pool-attach lab ata-SSD2 --wipe
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"tool=hps-storage args=sch-001 pool-attach lab ata-SSD2 --wipe"* ]]
  run "$W/hps-storage" sch-001 pool-attach lab ata-SSD2 --allow-any-pool-name --dry-run
  [ "$status" -eq 0 ]
}

@test "hps-storage down passes with --no-consumer-check and --dry-run; a path or a stray token does not" {
  run "$W/hps-storage" sch-001 down --no-consumer-check
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"tool=hps-storage args=sch-001 down --no-consumer-check"* ]]
  run "$W/hps-storage" sch-001 down --dry-run --json
  [ "$status" -eq 0 ]
  grep -q 'ips-admin.*run tool=hps-storage args=sch-001 down --dry-run --json' "$TEST_DIR/syslog"
  run "$W/hps-storage" sch-001 down '--no-consumer-check;id'
  [ "$status" -eq 2 ]
  [[ "$output" != *"tool="* ]]
}

@test "a path to the disk is refused by the filter for both verbs, and the tool does not run" {
  local op a
  for op in pool-detach pool-attach; do
    for a in /dev/disk/by-id/ata-SSD2 ../ata-SSD2 'ata-SSD2;id' 'ata SSD2' ata..SSD2 '$(id)'; do
      run "$W/hps-storage" sch-001 "$op" lab "$a"
      [ "$status" -eq 2 ] || { echo "accepted: $op [$a]"; false; }
      [[ "$output" != *"tool="* ]]
    done
  done
}
