#!/usr/bin/env bats
#
# Placement across hosts through the operator API (docs/TENANTS.md "Placement"): the ips-admin wrapper
# hps-tenant-admin passes the repeated --host of an allocation with several compute hosts as plain tokens
# and logs them; it still refuses anything that is not a plain token; a tenant credential is denied
# hps-tenant-admin (the allocation is the operator's), and runs `hps-tenant <its tenant> define` as before
# (apart_from travels in the definition on stdin, not in the arguments). The tools are shims in a fake HPS
# tree named by hps.conf; logger is a shim.

bats_require_minimum_version 1.5.0

FULL="hpsop_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
TENT="hpsop_cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"

hash_of() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-355.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export ROOT
  W="$ROOT/ips-admin"
  mkdir -p "$TEST_DIR/sys/bin" "$TEST_DIR/bin" "$TEST_DIR/conf" "$TEST_DIR/launch"
  export HPS_BASE="$TEST_DIR"
  printf 'HPS_SYSTEM_BASE=%s\nHPS_CONFIG_BASE=%s/config\n' "$TEST_DIR/sys" "$TEST_DIR" > "$TEST_DIR/hps.conf"
  for t in hps-tenant-admin hps-tenant; do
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

  HOOK="$TEST_DIR/conf/auth-hook-hps"
  export HOOK
  cp "$ROOT/scripts/ctrl-exec-auth-hook.sh" "$HOOK"
  chmod 0755 "$HOOK"
  printf 'ips_agent = ips.lab.hps\nscripts = hps-tenant hps-tenant-define hps-tenant-admin\n' > "$TEST_DIR/conf/hps-operator.conf"
  {
    printf 'alice %s\n' "$(hash_of "$FULL")"
    printf 'tina %s acme\n' "$(hash_of "$TENT")"
  } > "$TEST_DIR/conf/hps-operators"
  printf '#!/bin/bash\n"$HOOK"\nrc=$?\nexit "$rc"\n' > "$TEST_DIR/launch/ctrl-exec-api"
  chmod +x "$TEST_DIR/launch/ctrl-exec-api"
  API="$TEST_DIR/launch/ctrl-exec-api"
  unset ENVEXEC_PEER_UID ENVEXEC_TOKEN ENVEXEC_ARGS_JSON ENVEXEC_USERNAME ENVEXEC_CALLER ENVEXEC_LISTENER
}

teardown() {
  rm -rf "$TEST_DIR"
}

treq() {
  env -u ENVEXEC_ARGS_JSON ENVEXEC_CALLER=api ENVEXEC_LISTENER=tls ENVEXEC_ACTION=run ENVEXEC_SCRIPT="$2" \
    ENVEXEC_HOSTS=ips.lab.hps ENVEXEC_SOURCE_IP=10.99.1.50 ENVEXEC_TOKEN="$1" ENVEXEC_USERNAME=erin ENVEXEC_ARGS_JSON="$3" "$API"
}

@test "the wrapper runs hps-tenant-admin set with several --host options, and logs them" {
  local a="set acme --mem-mib 4096 --vcpus 4 --disk-gib 100 --workloads 3 --net mgmt --host ca --host cb --disk-host s1 --disk-host s2"
  # shellcheck disable=SC2086  # word splitting of the argument list is the point
  run "$W/hps-tenant-admin" $a
  [ "$status" -eq 0 ] || { echo "refused: $output"; false; }
  [[ "$output" == *"tool=hps-tenant-admin args=$a"* ]]
  grep -q 'ips-admin.*run tool=hps-tenant-admin args=set acme .*--host ca --host cb --disk-host s1' "$TEST_DIR/syslog"
}

@test "the wrapper refuses a host that is not a plain token (exit 2), and runs nothing" {
  local h
  for h in 'ca;id' 'ca$(id)' 'ca/cb' '../ca' 'ca|cb' $'ca\ncb'; do
    run "$W/hps-tenant-admin" set acme --host "$h"
    [ "$status" -eq 2 ] || { echo "accepted: [$h] $status $output"; false; }
    [[ "$output" != *"tool="* ]]
  done
}

@test "the auth hook: a tenant credential is denied hps-tenant-admin, whatever the arguments" {
  local j
  for j in '["set","acme","--host","ca","--host","cb"]' '["show","acme"]' '["acme","set","--host","ca"]' '[]'; do
    run treq "$TENT" hps-tenant-admin "$j"
    [ "$status" -eq 3 ] || { echo "not denied: $j"; false; }
  done
}

@test "the auth hook: a tenant credential defines for its own tenant only, apart_from or not (it is in the definition, not the arguments)" {
  run treq "$TENT" hps-tenant '["acme","define","web"]'
  [ "$status" -eq 0 ]
  run treq "$TENT" hps-tenant '["acme","define","web","--replace","--dry-run"]'
  [ "$status" -eq 0 ]
  run treq "$TENT" hps-tenant '["beta","define","web"]'
  [ "$status" -eq 3 ]
}

@test "a full operator runs hps-tenant-admin with several --host" {
  run treq "$FULL" hps-tenant-admin '["set","acme","--host","ca","--host","cb","--net","mgmt"]'
  [ "$status" -eq 0 ]
}
