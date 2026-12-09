#!/usr/bin/env bats
#
# Batch 3b options through the operator API's own argument filter (ips-admin/ips-admin-exec, reached through the
# ips-admin wrapper and the auth hook the way test_p3_387 does): a value with a "/" is refused there unless it is an
# IPv4 CIDR (or --image of hps-node), so a package set is named NAME:VERSION through the API and packages/NAME/VERSION
# is refused there (it works only when the tool is run directly). Every value form of the options batch 3b added to
# hps-onboard and hps-node must pass the filter: a form that does not is a tool nobody can reach.
bats_require_minimum_version 1.5.0

FULL="hpsop_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
TENT="hpsop_cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"

hash_of() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-406.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export ROOT
  W="$ROOT/ips-admin"
  mkdir -p "$TEST_DIR/sys/bin" "$TEST_DIR/bin" "$TEST_DIR/conf" "$TEST_DIR/launch"
  export HPS_BASE="$TEST_DIR"
  printf 'HPS_SYSTEM_BASE=%s\nHPS_CONFIG_BASE=%s/config\n' "$TEST_DIR/sys" "$TEST_DIR" > "$TEST_DIR/hps.conf"
  for t in hps-tenant hps-node hps-onboard hps-state hps-state-push-queued hps-cluster-config; do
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
  printf 'ips_agent = ips.lab.hps\nscripts = hps-tenant hps-tenant-define hps-tenant-admin hps-onboard hps-node hps-state hps-workload\n' > "$TEST_DIR/conf/hps-operator.conf"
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

@test "hps-node carry-in --package NAME:VERSION passes the filter; the path form is refused there" {
  run "$W/hps-node" carry-in cnh-001 --package debian-bsl:13.7 --dry-run
  [ "$status" -eq 0 ] || { echo "refused: $output"; false; }
  [[ "$output" == *"tool=hps-node args=carry-in cnh-001 --package debian-bsl:13.7 --dry-run"* ]]
  run "$W/hps-node" carry-in cnh-001 --package debian-bsl:13.7 --package other-set:2~x.1 --no-restart
  [ "$status" -eq 2 ]    # '~' is not a token character: a version with a tilde is not nameable here (sets hold clean names)
  run "$W/hps-node" carry-in cnh-001 --package packages/debian-bsl/13.7 --dry-run
  [ "$status" -eq 2 ]
  [[ "$output" == *"a '/' is accepted only in an IPv4 CIDR"* ]]
  [[ "$output" != *"tool="* ]]
}

@test "the other hps-node carry-in options pass the filter" {
  run "$W/hps-node" carry-in cnh-001 --no-restart --no-ctrl-exec --wait 300 --json
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run "$W/hps-node" carry-in cnh-001 --image docker.io/library/ips-hps:latest --iface enp2s0 --address 10.15.0.1/24
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "hps-onboard add and pair-open: every value form passes the filter" {
  run "$W/hps-onboard" add 52:54:00:aa:bb:cc --type BSL --hostname bsl-001 --ip 10.99.1.40 --json
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"tool=hps-onboard args=add 52:54:00:aa:bb:cc --type BSL --hostname bsl-001 --ip 10.99.1.40 --json"* ]]
  run "$W/hps-onboard" add 525400aabbcc --type BSL --hostname bsl-001 --ip 10.99.1.40
  [ "$status" -eq 0 ]
  run "$W/hps-onboard" pair-open bsl-001 --seconds 300
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"args=pair-open bsl-001 --seconds 300"* ]]
  run "$W/hps-onboard" pair-open 52:54:00:aa:bb:cc --seconds=600
  [ "$status" -eq 0 ]
  run "$W/hps-onboard" pair-open bsl-001
  [ "$status" -eq 0 ]
  run "$W/hps-onboard" show bsl-001 --json
  [ "$status" -eq 0 ]
}

@test "hps-node net-apply: every form passes the filter; a path or a shell word does not" {
  run "$W/hps-node" net-apply bsl-001
  [ "$status" -eq 0 ] || { echo "refused: $output"; false; }
  [[ "$output" == *"tool=hps-node args=net-apply bsl-001"* ]]
  run "$W/hps-node" net-apply 52:54:00:aa:bb:cc --dry-run --json --wait 60
  [ "$status" -eq 0 ] || { echo "refused: $output"; false; }
  [[ "$output" == *"tool=hps-node args=net-apply 52:54:00:aa:bb:cc --dry-run --json --wait 60"* ]]
  run "$W/hps-node" net-apply bsl-001.lab.hps --wait=900
  [ "$status" -eq 0 ]
  local a
  for a in 'bsl-001;id' 'packages/bsl' '../bsl-001' 'bsl 001' '$(id)'; do
    run "$W/hps-node" net-apply "$a"
    [ "$status" -eq 2 ] || { echo "accepted: [$a]"; false; }
    [[ "$output" != *"tool="* ]]
  done
  grep -q 'ips-admin.*run tool=hps-node args=net-apply bsl-001' "$TEST_DIR/syslog"
}

@test "the auth hook lets a full operator run net-apply and the tenant credential not" {
  run treq "$FULL" hps-node '["net-apply","bsl-001","--dry-run"]'
  [ "$status" -eq 0 ]
  run treq "$FULL" hps-node '["net-apply","bsl-001","--json","--wait","60"]'
  [ "$status" -eq 0 ]
  run treq "$TENT" hps-node '["net-apply","bsl-001"]'
  [ "$status" -eq 3 ]
}

@test "the auth hook lets a full operator run these and the tenant credential none" {
  run treq "$FULL" hps-node '["carry-in","cnh-001","--package","debian-bsl:13.7","--dry-run"]'
  [ "$status" -eq 0 ]
  run treq "$FULL" hps-onboard '["add","52:54:00:aa:bb:cc","--type","BSL","--hostname","bsl-001","--ip","10.99.1.40"]'
  [ "$status" -eq 0 ]
  run treq "$FULL" hps-onboard '["pair-open","bsl-001","--seconds","300"]'
  [ "$status" -eq 0 ]
  run treq "$TENT" hps-onboard '["pair-open","bsl-001"]'
  [ "$status" -eq 3 ]
  run treq "$TENT" hps-node '["carry-in","cnh-001","--package","debian-bsl:13.7"]'
  [ "$status" -eq 3 ]
}

# --- hps-state: the operator's view and drive of the copy of the state to the bootstrap hosts
@test "hps-state generation, targets, status and push pass the filter; push goes to the queued tool" {
  run "$W/hps-state" generation
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"tool=hps-state args=generation"* ]]
  run "$W/hps-state" targets --json
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-state args=targets --json"* ]]
  run "$W/hps-state" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-state args=status"* ]]
  run "$W/hps-state" status --json
  [ "$status" -eq 0 ]
  run "$W/hps-state" push
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-state-push-queued args="* ]]
  run "$W/hps-state" push --json --target bsl-001 --target 52:54:00:aa:bb:cc --target bsl-002.lab.hps
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"tool=hps-state-push-queued args=--json --target bsl-001 --target 52:54:00:aa:bb:cc --target bsl-002.lab.hps"* ]]
}

@test "hps-state: the receiver verbs and anything with --root are refused with a plain line, and nothing runs" {
  local v
  for v in receive promote archive verify manifest sender-status bogus; do
    run "$W/hps-state" "$v" --json
    [ "$status" -eq 2 ] || { echo "accepted: $v $output"; false; }
    [[ "$output" == *"only generation, targets, status, push, freeze and thaw are open to ips-admin"* ]]
    [[ "$output" != *"tool="* ]]
  done
  run "$W/hps-state"
  [ "$status" -eq 2 ]
  [[ "$output" == *"a verb is needed"* ]]
  for v in "status --root /srv/state" "status --root=/srv/state" "generation --root=/x" "push --root /x" "targets --root /x" "push --chunk-size 5" "push --chunk-size=5"; do
    # shellcheck disable=SC2086  # the words are the test
    run "$W/hps-state" $v
    [ "$status" -eq 2 ] || { echo "accepted: $v $output"; false; }
    [[ "$output" == *"not open to ips-admin"* ]]
    [[ "$output" != *"tool="* ]]
  done
  for v in "generation --json" "targets --target x" "status x" "push --force" "push x" "push --target" "push --json --target"; do
    # shellcheck disable=SC2086
    run "$W/hps-state" $v
    [ "$status" -eq 2 ] || { echo "accepted: $v $output"; false; }
    [[ "$output" != *"tool="* ]]
  done
  run "$W/hps-state" push --target 'a;b'
  [ "$status" -eq 2 ]
  run "$W/hps-state" push --target packages/x
  [ "$status" -eq 2 ]
}

@test "hps-state: a full operator runs it through the hook, a tenant login none of it" {
  run treq "$FULL" hps-state '["targets","--json"]'
  [ "$status" -eq 0 ]
  run treq "$FULL" hps-state '["push","--target","bsl-001"]'
  [ "$status" -eq 0 ]
  run treq "$TENT" hps-state '["targets"]'
  [ "$status" -eq 3 ]
  run treq "$TENT" hps-state '["push"]'
  [ "$status" -eq 3 ]
  run treq "$TENT" hps-state '["generation"]'
  [ "$status" -eq 3 ]
  run treq "$TENT" hps-state '["status"]'
  [ "$status" -eq 3 ]
}

@test "hps-cluster-config set keyserver_recovery takes key server URLs, and a '/' nowhere else" {
  run "$W/hps-cluster-config" set keyserver_recovery http://10.100.1.2:7501
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"tool=hps-cluster-config args=set keyserver_recovery http://10.100.1.2:7501"* ]]
  run "$W/hps-cluster-config" set keyserver_recovery http://keys.local,http://10.100.1.2:7501
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  local bad
  for bad in http://10.100.1.2:7501/adv http://a@10.100.1.2 https://10.100.1.2 http://10.100.1.2:7501?x=1 \
    http:///etc http://-x http://a..b http://10.100.1.2:7501, /etc/passwd http://10.100.1.2/../x; do
    run "$W/hps-cluster-config" set keyserver_recovery "$bad"
    [ "$status" -eq 2 ] || { echo "admitted: $bad"; echo "$output"; false; }
    [[ "$output" != *"tool="* ]]
  done
  # the admission is for this key only: the same URL as the value of another key is refused as before
  run "$W/hps-cluster-config" set dns_domain http://10.100.1.2:7501
  [ "$status" -eq 2 ]
  [[ "$output" == *"a '/' is accepted only in an IPv4 CIDR"* ]]
  run "$W/hps-node" resources http://10.100.1.2:7501
  [ "$status" -eq 2 ]
}
