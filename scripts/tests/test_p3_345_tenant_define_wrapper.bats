#!/usr/bin/env bats
#
# ips-admin: hps-tenant-define maps to `hps-tenant <tenant> define <workload> [--replace]
# [--dry-run] [--json]` with the definition as its input (input=raw), the tenant staying
# the FIRST argument (the auth hook binds a tenant credential to it); and hps-tenant-admin
# (the allocation) is an ordinary operator tool. The tools are shims in a fake HPS tree
# named by hps.conf; logger is a shim.

bats_require_minimum_version 1.5.0

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-345.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export ROOT
  W="$ROOT/ips-admin"
  mkdir -p "$TEST_DIR/sys/bin" "$TEST_DIR/bin"
  export HPS_BASE="$TEST_DIR"
  printf 'HPS_SYSTEM_BASE=%s\nHPS_CONFIG_BASE=%s/config\n' "$TEST_DIR/sys" "$TEST_DIR" > "$TEST_DIR/hps.conf"
  for t in hps-tenant hps-tenant-admin hps-workload; do
    cat > "$TEST_DIR/sys/bin/$t" <<'EOT'
#!/bin/bash
echo "tool=${0##*/} args=$*"
echo "stdin=[$(cat)]"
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

@test "hps-tenant-define runs hps-tenant <tenant> define <workload>, the tenant first, the definition on its stdin, never in the log" {
  run bash -c "printf '{\"name\":\"w1\",\"note\":\"Zz9-marker\"}' | '$W/hps-tenant-define' acme w1 --dry-run"
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-tenant args=acme define w1 --dry-run"* ]]
  [[ "$output" == *'Zz9-marker'* ]]
  run ! grep -q 'Zz9-marker' "$TEST_DIR/syslog"
  grep -q 'ips-admin.*run tool=hps-tenant-define args=acme define w1 --dry-run' "$TEST_DIR/syslog"
  run bash -c "printf '{}' | '$W/hps-tenant-define' acme w1 --replace --json"
  [ "$status" -eq 0 ]
  [[ "$output" == *"args=acme define w1 --replace --json"* ]]
  run bash -c "printf '{}' | '$W/hps-tenant-define' acme --replace w1"
  [ "$status" -eq 0 ]
  [[ "$output" == *"args=acme define --replace w1"* ]]
}

@test "hps-tenant-define takes a tenant, one workload and only --dry-run, --replace and --json" {
  for args in "" "acme" "acme w1 w2" "acme w1 --forget" "acme w1 --resume" "acme --dry-run" "acme w1 --cluster" "acme w1 -x" \
    "acme define w1" "acme w1 define" "acme w1 --vm x" "acme w1 --tenant beta"; do
    # shellcheck disable=SC2086  # word splitting of the argument list is the point
    run "$W/hps-tenant-define" $args
    [ "$status" -eq 2 ] || { echo "accepted: [$args]"; false; }
    [[ "$output" != *"tool="* ]]
  done
  run "$W/hps-tenant-define" acme ../w1
  [ "$status" -eq 2 ]
  run "$W/hps-tenant-define" 'acme;id' w1
  [ "$status" -eq 2 ]
  run "$W/hps-tenant-define" acme 'w1;id'
  [ "$status" -eq 2 ]
  run "$W/hps-tenant-define" acme 'w1 w2'
  [ "$status" -eq 2 ]
  run "$W/hps-tenant-define" acme w1/w2
  [ "$status" -eq 2 ]
}

@test "plain hps-tenant and hps-tenant-admin read no input: their stdin is /dev/null" {
  run bash -c "printf '{\"name\":\"w1\"}' | '$W/hps-tenant' acme define w1"
  [ "$status" -eq 0 ]
  [[ "$output" == *"args=acme define w1"* ]]
  [[ "$output" == *"stdin=[]"* ]]
  run bash -c "printf 'x' | '$W/hps-tenant-admin' set acme --mem-mib 4096 --net mgmt"
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-tenant-admin args=set acme --mem-mib 4096 --net mgmt"* ]]
  [[ "$output" == *"stdin=[]"* ]]
}

@test "hps-tenant-admin passes its arguments through the gate, and a metacharacter is refused here" {
  run "$W/hps-tenant-admin" show acme --json
  [ "$status" -eq 0 ]
  [[ "$output" == *"args=show acme --json"* ]]
  run "$W/hps-tenant-admin" set acme --net 'mgmt;id'
  [ "$status" -eq 2 ]
  run "$W/hps-tenant-admin" set acme --host ../x
  [ "$status" -eq 2 ]
}

@test "the two scripts are allowlisted, with wrappers; only hps-tenant-define is input=raw" {
  source "$ROOT/lib/functions.d/ips-admin-functions.sh"
  [[ " ${IPS_ADMIN_SCRIPTS[*]} " == *" hps-tenant-define "* ]]
  [[ " ${IPS_ADMIN_SCRIPTS[*]} " == *" hps-tenant-admin "* ]]
  [[ " ${IPS_ADMIN_RAW_SCRIPTS[*]} " == *" hps-tenant-define "* ]]
  [[ " ${IPS_ADMIN_RAW_SCRIPTS[*]} " != *" hps-tenant-admin "* ]]
  [[ " ${IPS_ADMIN_RAW_SCRIPTS[*]} " != *" hps-tenant "* ]]
  for s in hps-tenant-define hps-tenant-admin; do
    [ -x "$W/$s" ]
    grep -qx "exec \"\${0%/\*}/ips-admin-exec\" $s \"\$@\"" "$W/$s"
  done
}

@test "hps-op names both tools and the input path" {
  grep -q 'hps-tenant, hps-tenant-define,' "$ROOT/bin/hps-op"
  grep -q 'hps-tenant-admin[,)]' "$ROOT/bin/hps-op"
  grep -q 'hps-issues-input, hps-tenant-define); never in an argument or a log' "$ROOT/bin/hps-op"
}

@test "hps-tenant stop and restart pass --force through the gate; hps-workload forget is an ordinary operator verb" {
  run "$W/hps-tenant" acme stop web --force --json
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-tenant args=acme stop web --force --json"* ]]
  run "$W/hps-tenant" acme restart web --force
  [ "$status" -eq 0 ]
  [[ "$output" == *"args=acme restart web --force"* ]]
  run "$W/hps-workload" forget old1 --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-workload args=forget old1 --dry-run"* ]]
}
