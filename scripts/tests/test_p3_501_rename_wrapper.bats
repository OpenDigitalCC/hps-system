#!/usr/bin/env bats
#
# hps-workload rename and hps-tenant <tenant> rename through the operator API (docs/WORKLOADS.md "Renaming a workload"): the
# ips-admin wrapper passes `rename <old> <new> [--dry-run] [--json]` as plain tokens and logs them, and refuses anything that
# is not one; the auth hook lets a full operator run hps-workload, denies a tenant credential hps-workload altogether, and
# lets it reach hps-tenant for its own tenant only, where rename is a verb of the tool. The tools are shims in a fake HPS tree
# named by hps.conf; logger is a shim. (Admission is by tool, as for every verb: there is no verb list to count here.)

bats_require_minimum_version 1.5.0

FULL="hpsop_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
TENT="hpsop_cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"

hash_of() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-501.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export ROOT
  W="$ROOT/ips-admin"
  mkdir -p "$TEST_DIR/sys/bin" "$TEST_DIR/bin" "$TEST_DIR/conf" "$TEST_DIR/launch"
  export HPS_BASE="$TEST_DIR"
  printf 'HPS_SYSTEM_BASE=%s\nHPS_CONFIG_BASE=%s/config\n' "$TEST_DIR/sys" "$TEST_DIR" > "$TEST_DIR/hps.conf"
  for t in hps-workload hps-tenant; do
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
  printf 'ips_agent = ips.lab.hps\nscripts = hps-workload hps-tenant hps-tenant-define\n' > "$TEST_DIR/conf/hps-operator.conf"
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

@test "the wrapper runs hps-workload rename with --dry-run and --json, and logs it" {
  local a="rename web shop --dry-run --json"
  # shellcheck disable=SC2086  # word splitting of the argument list is the point
  run "$W/hps-workload" $a
  [ "$status" -eq 0 ] || { echo "refused: $output"; false; }
  [[ "$output" == *"tool=hps-workload args=$a"* ]]
  grep -q 'ips-admin.*run tool=hps-workload args=rename web shop --dry-run --json' "$TEST_DIR/syslog"
}

@test "the wrapper refuses a name that is not a plain token (exit 2), and runs nothing" {
  local h
  # shellcheck disable=SC2016  # the shell metacharacters are the test
  for h in 'cb;id' 'cb$(id)' 'c b' 'cb|x' 'cb/x' $'cb\nx' 'cb`id`'; do
    run "$W/hps-workload" rename web "$h"
    [ "$status" -eq 2 ] || { echo "accepted new name: [$h] $status $output"; false; }
    [[ "$output" != *"tool="* ]]
    run "$W/hps-workload" rename "$h" shop
    [ "$status" -eq 2 ] || { echo "accepted old name: [$h] $status $output"; false; }
    [[ "$output" != *"tool="* ]]
  done
}

@test "the wrapper runs hps-tenant <tenant> rename and logs it" {
  run "$W/hps-tenant" acme rename web shop --dry-run
  [ "$status" -eq 0 ] || { echo "refused: $output"; false; }
  [[ "$output" == *"tool=hps-tenant args=acme rename web shop --dry-run"* ]]
}

@test "the auth hook: a full operator runs hps-workload rename" {
  run treq "$FULL" hps-workload '["rename","web","shop"]'
  [ "$status" -eq 0 ]
  run treq "$FULL" hps-workload '["rename","web","shop","--dry-run","--json"]'
  [ "$status" -eq 0 ]
}

@test "the auth hook: a tenant credential is denied hps-workload, rename included" {
  local j
  for j in '["rename","web","shop"]' '["acme","rename","web","shop"]'; do
    run treq "$TENT" hps-workload "$j"
    [ "$status" -eq 3 ] || { echo "not denied: hps-workload $j"; false; }
  done
}

@test "the auth hook: a tenant credential reaches hps-tenant rename for its own tenant only" {
  run treq "$TENT" hps-tenant '["acme","rename","web","shop"]'
  [ "$status" -eq 0 ]
  run treq "$TENT" hps-tenant '["beta","rename","web","shop"]'
  [ "$status" -eq 3 ]
}
