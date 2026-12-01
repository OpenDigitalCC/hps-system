#!/usr/bin/env bats
#
# Labels through the operator API (docs/TENANTS.md "Labels"): the ips-admin wrappers pass the labels of
# hps-tenant-admin set --label and of hps-onboard label-add, label-remove and labels as plain tokens (name=value
# included) and refuse anything that is not one; the auth hook lets a tenant credential run
# `hps-tenant <its tenant> labels` and denies it another tenant's, hps-tenant-admin and hps-onboard (the labels of a
# host are the operator's); a full operator runs the label verbs. The tools are shims in a fake HPS tree named by
# hps.conf; logger is a shim.

bats_require_minimum_version 1.5.0

FULL="hpsop_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
TENT="hpsop_cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"

hash_of() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-371.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export ROOT
  W="$ROOT/ips-admin"
  mkdir -p "$TEST_DIR/sys/bin" "$TEST_DIR/bin" "$TEST_DIR/conf" "$TEST_DIR/launch"
  export HPS_BASE="$TEST_DIR"
  printf 'HPS_SYSTEM_BASE=%s\nHPS_CONFIG_BASE=%s/config\n' "$TEST_DIR/sys" "$TEST_DIR" > "$TEST_DIR/hps.conf"
  for t in hps-tenant-admin hps-tenant hps-onboard; do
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
  printf 'ips_agent = ips.lab.hps\nscripts = hps-tenant hps-tenant-define hps-tenant-admin hps-onboard\n' > "$TEST_DIR/conf/hps-operator.conf"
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

@test "the wrapper runs hps-tenant-admin set with --label, name and name=value, and logs them" {
  local a="set acme --mem-mib 4096 --vcpus 4 --disk-gib 100 --workloads 3 --net mgmt --host ca --single-copy --label gpu --label location=rack-a"
  # shellcheck disable=SC2086  # word splitting of the argument list is the point
  run "$W/hps-tenant-admin" $a
  [ "$status" -eq 0 ] || { echo "refused: $output"; false; }
  [[ "$output" == *"tool=hps-tenant-admin args=$a"* ]]
  grep -q 'ips-admin.*run tool=hps-tenant-admin args=set acme .*--label gpu --label location=rack-a' "$TEST_DIR/syslog"
}

@test "the wrapper refuses a label that is not a plain token (exit 2), and runs nothing" {
  local h
  # shellcheck disable=SC2016  # the shell metacharacters are the test
  for h in 'gpu;id' 'gpu$(id)' 'gp u' 'gpu|x' '../gpu' 'gpu/x' $'gpu\nx' 'gpu`id`'; do
    run "$W/hps-tenant-admin" set acme --label "$h"
    [ "$status" -eq 2 ] || { echo "accepted: [$h] $status $output"; false; }
    [[ "$output" != *"tool="* ]]
    run "$W/hps-onboard" label-add 525400000001 "$h"
    [ "$status" -eq 2 ] || { echo "accepted by hps-onboard: [$h] $status $output"; false; }
    [[ "$output" != *"tool="* ]]
  done
}

@test "the wrapper runs the hps-onboard label verbs, with name=value" {
  run "$W/hps-onboard" label-add 525400000001 location=rack-a
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-onboard args=label-add 525400000001 location=rack-a"* ]]
  run "$W/hps-onboard" label-remove 525400000001 gpu=a100
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-onboard args=label-remove 525400000001 gpu=a100"* ]]
  run "$W/hps-onboard" labels --json
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-onboard args=labels --json"* ]]
  grep -q 'ips-admin.*run tool=hps-onboard args=label-add 525400000001 location=rack-a' "$TEST_DIR/syslog"
}

@test "the wrapper passes a host name as the host of the label verbs" {
  run "$W/hps-onboard" label-add tch-001 gpu=nvidia-a100-pcie-40gb
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-onboard args=label-add tch-001 gpu=nvidia-a100-pcie-40gb"* ]]
  run "$W/hps-onboard" label-remove sch-001.lab location=rack-a
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-onboard args=label-remove sch-001.lab location=rack-a"* ]]
  run "$W/hps-onboard" labels tch-001 --json
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-onboard args=labels tch-001 --json"* ]]
  run "$W/hps-onboard" label-add 'tch-001;id' gpu
  [ "$status" -eq 2 ]
  [[ "$output" != *"tool="* ]]
}

@test "the auth hook: a full operator runs the label verbs with a host name, a tenant credential does not" {
  run treq "$FULL" hps-onboard '["label-add","tch-001","gpu"]'
  [ "$status" -eq 0 ]
  run treq "$FULL" hps-onboard '["labels","tch-001"]'
  [ "$status" -eq 0 ]
  run treq "$TENT" hps-onboard '["label-add","tch-001","gpu"]'
  [ "$status" -eq 3 ]
}

@test "the auth hook: a tenant credential runs labels for its own tenant, and not for another" {
  run treq "$TENT" hps-tenant '["acme","labels"]'
  [ "$status" -eq 0 ]
  run treq "$TENT" hps-tenant '["acme","labels","--json"]'
  [ "$status" -eq 0 ]
  run treq "$TENT" hps-tenant '["beta","labels"]'
  [ "$status" -eq 3 ]
  run treq "$TENT" hps-tenant '["labels","acme"]'
  [ "$status" -eq 3 ]
  run treq "$TENT" hps-tenant '[]'
  [ "$status" -eq 3 ]
}

@test "the auth hook: a tenant credential is denied the labels of a host and the allocation, whatever the arguments" {
  local j
  for j in '["label-add","525400000001","gpu"]' '["labels"]' '["acme","label-add","525400000001","gpu"]' '["label-remove","525400000001","gpu"]'; do
    run treq "$TENT" hps-onboard "$j"
    [ "$status" -eq 3 ] || { echo "not denied: hps-onboard $j"; false; }
  done
  for j in '["set","acme","--label","gpu"]' '["show","acme"]' '["acme","set","--label","gpu"]'; do
    run treq "$TENT" hps-tenant-admin "$j"
    [ "$status" -eq 3 ] || { echo "not denied: hps-tenant-admin $j"; false; }
  done
}

@test "a full operator runs the label verbs and set --label" {
  run treq "$FULL" hps-onboard '["label-add","525400000001","gpu"]'
  [ "$status" -eq 0 ]
  run treq "$FULL" hps-onboard '["labels"]'
  [ "$status" -eq 0 ]
  run treq "$FULL" hps-tenant-admin '["set","acme","--label","gpu","--net","mgmt"]'
  [ "$status" -eq 0 ]
}

@test "a tenant credential still defines for its own tenant: needs travels in the definition, not the arguments" {
  run treq "$TENT" hps-tenant '["acme","define","web"]'
  [ "$status" -eq 0 ]
  run treq "$TENT" hps-tenant '["beta","define","web"]'
  [ "$status" -eq 3 ]
}
