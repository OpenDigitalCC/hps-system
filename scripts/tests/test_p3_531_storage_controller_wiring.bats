#!/usr/bin/env bats
#
# storage-controller wiring: the node script is on the pinned images' allowlist and in the node
# bundle's, is an executable file, carries the libraries the tool needs and unpacks it under /run;
# the operator API passes the verbs' arguments (and refuses a drive list that is not plain); a tenant
# credential never reaches hps-storage (test_p3_343_auth_hook_tenant.bats).

bats_require_minimum_version 1.5.0

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-531.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export ROOT
  W="$ROOT/ips-admin"
  mkdir -p "$TEST_DIR/sys/bin" "$TEST_DIR/bin"
  export HPS_BASE="$TEST_DIR"
  printf 'HPS_SYSTEM_BASE=%s\nHPS_CONFIG_BASE=%s/config\n' "$TEST_DIR/sys" "$TEST_DIR" > "$TEST_DIR/hps.conf"
  printf '#!/bin/bash\necho "tool=${0##*/} args=$*"\n' > "$TEST_DIR/sys/bin/hps-storage"
  chmod +x "$TEST_DIR/sys/bin/hps-storage"
  printf '#!/bin/bash\necho "$*" >> "$TEST_DIR/syslog"\n' > "$TEST_DIR/bin/logger"
  chmod +x "$TEST_DIR/bin/logger"
  export PATH="$TEST_DIR/bin:$PATH"
}

teardown() {
  rm -rf "$TEST_DIR"
}

@test "storage-controller is a node script on both allowlists and in the nix module, as an executable file" {
  [ -x "$ROOT/node-manager/nixos-26/scripts/storage-controller" ]
  grep -qx 'storage-controller profile=node' "$ROOT/node-manager/bundle/allowlist"
  grep -q 'storage-controller.source = mkScript "storage-controller" (scriptsDir + "/storage-controller");' "$ROOT/nix/modules/hps-ctrl-exec.nix"
  grep -q 'storage-controller.options.profile = "node";' "$ROOT/nix/modules/hps-ctrl-exec.nix"
}

@test "the node carries xz and the gcc runtime library the tool needs" {
  grep -qE '^[[:space:]]+xz stdenv\.cc\.cc\.lib$' "$ROOT/nix/modules/hps-common.nix"
}

@test "the script offers show, help and release and no other action, and never names a mode-changing form" {
  S="$ROOT/node-manager/nixos-26/scripts/storage-controller"
  run bash "$S" frobnicate
  [ "$status" -eq 2 ]
  run bash "$S" hbamode --slot 0
  [ "$status" -eq 2 ]
  # the script's executable lines never run a mode change, a clear of the configuration or a whole-controller delete
  # (the usage line names the help topics, among them "modify": words of the tool's own help, never a command it runs)
  run bash -c "grep -nE '^[^#]*\\b(tool|run)\\b[^#]*(hbamode|raidmode|portmode|clearconfig|modify)' \"\$1\" | grep -v -e --topic" _ "$S"
  [ "$status" -eq 1 ]
  run grep -nE 'plan_add "ctrl slot=\$SLOT (delete|array)' "$S"
  [ "$status" -eq 1 ]
  # the one clear is the per-drive clearconfigdata of a named drive (plan_add "ctrl slot=$SLOT pd $d modify clearconfigdata"); no controller-wide modify is ever planned
  run grep -nE 'plan_add "ctrl slot=\$SLOT modify' "$S"
  [ "$status" -eq 1 ]
  run grep -nE 'plan_add "ctrl slot=\$SLOT pd \$d modify clearconfigdata"' "$S"
  [ "$status" -eq 0 ]
}

@test "the tool is unpacked under /run and never written anywhere that persists" {
  S="$ROOT/node-manager/nixos-26/scripts/storage-controller"
  grep -q '\$HPS_RUN_ROOT/run/hps/vendor/hpe' "$S"
  run grep -nE '/var/|/etc/|/opt/ctrl' "$S"
  # /opt/smartstorageadmin is the path inside the package, the only /opt in the script
  [[ "$output" != *"/var/lib"* && "$output" != *"/etc/"* && "$output" != *"/opt/ctrl"* ]]
}

@test "hps-storage controller show and release pass the operator API's filter; the run is logged" {
  run "$W/hps-storage" sch-001 controller show --json
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"tool=hps-storage args=sch-001 controller show --json"* ]]
  run "$W/hps-storage" sch-001 controller release --slot 0 --drives 1I:1:1,1I:1:2 --confirm-drives 1I:1:1,1I:1:2 --apply
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -q 'ips-admin.*run tool=hps-storage args=sch-001 controller release --slot 0 --drives 1I:1:1,1I:1:2 --confirm-drives 1I:1:1,1I:1:2 --apply' "$TEST_DIR/syslog"
}

@test "a drive list that is not plain tokens is refused by the filter and the tool does not run" {
  local a
  for a in '1I:1:1;id,1I:1:2' '$(id),1I:1:2' '1I:1:1 1I:1:2' '../x,1I:1:2' '/dev/sda,/dev/sdb'; do
    run "$W/hps-storage" sch-001 controller release --slot 0 --drives "$a" --confirm-drives "$a"
    [ "$status" -eq 2 ] || { echo "accepted: [$a]"; false; }
    [[ "$output" != *"tool="* ]]
  done
}
