#!/usr/bin/env bats
bats_require_minimum_version 1.5.0
#
# The planned move of the floating boot server, the layer side (docs/adr/0013-the-boot-server-floats.md, "The person's verbs"; docs/BOOTSTRAP.md,
# "The planned move"): bootstrap/scripts/bootstrap-ips-move. --grant stores <state>/float.grant (host, from, generation, nonce, mac, until = now + 120)
# and --stop-active makes the mark <state>/float.moving and has systemd stop hps-ips.service a few seconds later (here a shim that records the call).
# A dry run unless --apply; refusals write nothing. The allowlist names the script.

load bsl2_helpers

setup() {
  bsl2_setup
  S="$ROOT/bootstrap/scripts/bootstrap-ips-move"
  STATE="$TEST_DIR/state"
  mkdir -p "$STATE"
  export HPS_IPSCMD_NO_ROOT_CHECK=1 HPS_IPSCMD_STATE_MOUNTED=1 HPS_IPS_DIR="$STATE"
  export HPS_IPSCMD_SYSTEMCTL="$TEST_DIR/bin/systemctl" HPS_IPSCMD_SYSTEMD_RUN="$TEST_DIR/bin/systemd-run"
  printf '%s\n' 'HOST_NAME=bsl2' 'IPS_IMAGE=hps-ips:1' "STATE_MOUNT=$STATE" > "$TEST_DIR/persist/bootstrap.conf"
  printf '#!/bin/bash\necho "systemctl $*" >> "$TEST_DIR/calls"\n' > "$TEST_DIR/bin/systemctl"
  printf '#!/bin/bash\necho "systemd-run $*" >> "$TEST_DIR/calls"\n' > "$TEST_DIR/bin/systemd-run"
  chmod +x "$TEST_DIR/bin/systemctl" "$TEST_DIR/bin/systemd-run"
  : > "$TEST_DIR/calls"
  NONCE=0123456789abcdef0123456789abcdef
  MAC=$(printf 'ab%.0s' {1..32})
}

teardown() { bsl2_teardown; }

grant() { bash "$S" --grant --from bsl1 --generation 41 --nonce "$NONCE" --mac "$MAC" "$@"; }

@test "the script is executable and is in the allowlist of the layer" {
  [ -x "$S" ]
  grep -qx 'bootstrap-ips-move profile=bootstrap' "$ROOT/bootstrap/allowlist"
}

@test "--grant is a dry run unless --apply: it says what it would store and writes nothing" {
  run grant
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"IPS-MOVE grant from=bsl1 generation=41 until="*" dry-run"* ]]
  [[ "$output" == *"DRY-RUN nothing was changed"* ]]
  [ ! -e "$STATE/float.grant" ]
}

@test "--grant --apply stores the grant with its fields and an expiry of 120 seconds by this host's clock" {
  before=$(date +%s)
  run grant --apply
  after=$(date +%s)
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"IPS-MOVE grant from=bsl1 generation=41 until="*" done"* ]]
  grep -qx 'host=bsl2' "$STATE/float.grant"
  grep -qx 'from=bsl1' "$STATE/float.grant"
  grep -qx 'generation=41' "$STATE/float.grant"
  grep -qx "nonce=$NONCE" "$STATE/float.grant"
  grep -qx "mac=$MAC" "$STATE/float.grant"
  until=$(sed -n 's/^until=//p' "$STATE/float.grant")
  [ "$until" -ge $((before + 120)) ] && [ "$until" -le $((after + 120)) ]
  [ "$(stat -c %a "$STATE/float.grant")" == 644 ]
  [ -z "$(compgen -G "$STATE/float.grant.new*" || true)" ]
  [ ! -s "$TEST_DIR/calls" ]
}

@test "--grant refuses a host name, generation, nonce or MAC that is not one, and writes nothing" {
  for bad in "--from bad/name" "--generation x1" "--nonce zz" "--mac abc"; do
    run bash -c "bash '$S' --grant --from bsl1 --generation 41 --nonce $NONCE --mac $MAC $bad --apply"
    [ "$status" -eq 3 ] || { echo "$bad: $status $output"; return 1; }
    [[ "$output" == *"refused: "* ]]
  done
  [ ! -e "$STATE/float.grant" ]
}

@test "usage: --grant needs all four fields, --stop-active takes none, one form at a time" {
  run bash "$S" --grant --from bsl1
  [ "$status" -eq 2 ]
  run bash "$S" --stop-active --from bsl1
  [ "$status" -eq 2 ]
  run bash "$S" --grant --stop-active
  [ "$status" -eq 2 ]
  run bash "$S"
  [ "$status" -eq 2 ]
}

@test "--stop-active is a dry run unless --apply" {
  : > "$STATE/live.holder"
  run bash "$S" --stop-active
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"IPS-MOVE stop-active host=bsl2 dry-run"* ]]
  [ ! -e "$STATE/float.moving" ]
  [ ! -s "$TEST_DIR/calls" ]
}

@test "--stop-active --apply makes the mark and asks systemd for a stop a few seconds later, and waits for nothing" {
  : > "$STATE/live.holder"
  run bash "$S" --stop-active --apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"IPS-MOVE stop-active host=bsl2 done"* ]]
  grep -q '^since=[0-9]*$' "$STATE/float.moving"
  grep -qx 'by=bootstrap-ips-move' "$STATE/float.moving"
  grep -q -- "^systemd-run --quiet --collect --no-block --on-active=5s -- $TEST_DIR/bin/systemctl stop --no-block hps-ips.service$" "$TEST_DIR/calls"
  [ "$(grep -c . "$TEST_DIR/calls")" -eq 1 ]
}

@test "--stop-active refuses a host that does not serve and a host that is moving already" {
  run bash "$S" --stop-active --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"does not serve"* ]]
  [ ! -e "$STATE/float.moving" ]
  : > "$STATE/live.holder"
  printf 'since=1\n' > "$STATE/float.moving"
  run bash "$S" --stop-active --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"float.moving exists"* ]]
  [ ! -s "$TEST_DIR/calls" ]
}

@test "--stop-active takes the mark away again when systemd cannot be asked at all" {
  : > "$STATE/live.holder"
  printf '#!/bin/bash\nexit 1\n' > "$TEST_DIR/bin/systemd-run"
  printf '#!/bin/bash\nexit 1\n' > "$TEST_DIR/bin/systemctl"
  run bash "$S" --stop-active --apply
  [ "$status" -eq 1 ]
  [ ! -e "$STATE/float.moving" ]
}

@test "refused: no deployment, no image named, no host name, a state volume that is not mounted" {
  HPS_IPSCMD_STATE_MOUNTED=0 run grant --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"the state volume is not mounted"* ]]
  printf '%s\n' 'HOST_NAME=bsl2' > "$TEST_DIR/persist/bootstrap.conf"
  run grant --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"names no boot server image"* ]]
  printf '%s\n' 'IPS_IMAGE=hps-ips:1' > "$TEST_DIR/persist/bootstrap.conf"
  run grant --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"no usable HOST_NAME"* ]]
  rm -f "$TEST_DIR/persist/bootstrap.conf"
  run grant --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"no bootstrap.conf"* ]]
  [ ! -e "$STATE/float.grant" ]
}
