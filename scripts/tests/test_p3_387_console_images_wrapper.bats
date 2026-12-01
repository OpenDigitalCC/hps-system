#!/usr/bin/env bats
#
# console and images through the operator API (docs/TENANTS.md "Console and images"): the auth hook lets a tenant
# credential run `hps-tenant <its tenant> console <workload> [--vm NAME] [--lines N] [--json]` and
# `hps-tenant <its tenant> images [--json]` and denies another tenant's; the ips-admin wrapper passes --vm and
# --lines with their values as plain tokens and refuses anything that is not one. The tool is a shim in a fake HPS
# tree named by hps.conf; logger is a shim.

bats_require_minimum_version 1.5.0

FULL="hpsop_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
TENT="hpsop_cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"

hash_of() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-387.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export ROOT
  W="$ROOT/ips-admin"
  mkdir -p "$TEST_DIR/sys/bin" "$TEST_DIR/bin" "$TEST_DIR/conf" "$TEST_DIR/launch"
  export HPS_BASE="$TEST_DIR"
  printf 'HPS_SYSTEM_BASE=%s\nHPS_CONFIG_BASE=%s/config\n' "$TEST_DIR/sys" "$TEST_DIR" > "$TEST_DIR/hps.conf"
  for t in hps-tenant; do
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
  printf 'ips_agent = ips.lab.hps\nscripts = hps-tenant hps-tenant-define hps-tenant-admin hps-onboard hps-workload\n' > "$TEST_DIR/conf/hps-operator.conf"
  {
    printf 'alice %s\n' "$(hash_of "$FULL")"
    printf 'tina %s acme\n' "$(hash_of "$TENT")"
  } > "$TEST_DIR/conf/hps-operators"
  # shellcheck disable=SC2016  # the launcher runs $HOOK itself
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

@test "the wrapper passes console with --vm and --lines, and images, to hps-tenant, and logs them" {
  run "$W/hps-tenant" acme console web --vm web-vm --lines 60 --json
  [ "$status" -eq 0 ] || { echo "refused: $output"; false; }
  [[ "$output" == *"tool=hps-tenant args=acme console web --vm web-vm --lines 60 --json"* ]]
  grep -q 'ips-admin.*run tool=hps-tenant args=acme console web --vm web-vm --lines 60 --json' "$TEST_DIR/syslog"
  run "$W/hps-tenant" acme console web --lines=500
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-tenant args=acme console web --lines=500"* ]]
  run "$W/hps-tenant" acme images --json
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-tenant args=acme images --json"* ]]
}

@test "the wrapper refuses a value that is not a plain token (exit 2), and runs nothing" {
  local h
  # shellcheck disable=SC2016  # the shell metacharacters are the test
  for h in 'web;id' 'web$(id)' 'we b' 'web|x' '../web' 'web/x' $'web\nx' 'web`id`'; do
    run "$W/hps-tenant" acme console web --vm "$h"
    [ "$status" -eq 2 ] || { echo "accepted: [$h] $status $output"; false; }
    [[ "$output" != *"tool="* ]]
    run "$W/hps-tenant" acme console "$h" --lines 5
    [ "$status" -eq 2 ] || { echo "accepted as a workload: [$h] $status $output"; false; }
    [[ "$output" != *"tool="* ]]
  done
}

@test "the auth hook: a tenant credential runs console and images for its own tenant, and not for another" {
  run treq "$TENT" hps-tenant '["acme","console","web"]'
  [ "$status" -eq 0 ]
  run treq "$TENT" hps-tenant '["acme","console","web","--vm","web-vm","--lines","60","--json"]'
  [ "$status" -eq 0 ]
  run treq "$TENT" hps-tenant '["acme","images"]'
  [ "$status" -eq 0 ]
  run treq "$TENT" hps-tenant '["acme","images","--json"]'
  [ "$status" -eq 0 ]
  run treq "$TENT" hps-tenant '["beta","console","web"]'
  [ "$status" -eq 3 ]
  run treq "$TENT" hps-tenant '["beta","images"]'
  [ "$status" -eq 3 ]
  run treq "$TENT" hps-tenant '["console","acme","web"]'
  [ "$status" -eq 3 ]
  run treq "$TENT" hps-tenant '["images"]'
  [ "$status" -eq 3 ]
  run treq "$TENT" hps-tenant '["acme","console","web","--lines",60]'
  [ "$status" -eq 3 ]
}

@test "the auth hook: a tenant credential still cannot run the operator's console, and a full operator runs both verbs" {
  run treq "$TENT" hps-workload '["console","web"]'
  [ "$status" -eq 3 ]
  run treq "$TENT" hps-workload '["images"]'
  [ "$status" -eq 3 ]
  run treq "$FULL" hps-tenant '["acme","console","web"]'
  [ "$status" -eq 0 ]
  run treq "$FULL" hps-tenant '["acme","images"]'
  [ "$status" -eq 0 ]
}
