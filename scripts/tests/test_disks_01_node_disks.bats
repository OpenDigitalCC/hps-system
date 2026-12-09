#!/usr/bin/env bats
#
# node-disks (node-manager/nixos-26/scripts): the read-only disk facts of a running node, for `hps-node disks HOST`.
# PATH shims for lsblk, ls, blkid, zpool, virsh and jq-free helpers; HPS_DEV and HPS_PROC point into the test directory.
# Proves: no argument (2), the document's keys (the audit's own block, disk_by_id, blkid, zpool_import plus the live ones),
# every command logged, a failing command leaves its part empty and does not fail the script, the guests of virsh, the scratch
# directory removed, no write verb anywhere in the script, and the script is in the node bundle's allowlist and the pinned
# images' module.
bats_require_minimum_version 1.5.0

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/disks-01.XXXXXX")"
  export TEST_DIR
  export SHIM_LOG="$TEST_DIR/shim.log"
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  S="$ROOT/node-manager/nixos-26/scripts/node-disks"
  mkdir -p "$TEST_DIR/bin" "$TEST_DIR/dev/disk/by-id" "$TEST_DIR/proc" "$TEST_DIR/tmp"
  export HPS_DEV="$TEST_DIR/dev" HPS_PROC="$TEST_DIR/proc" HPS_NODE_DISKS_TMP="$TEST_DIR/tmp"
  printf 'md0 : active raid1 sdb1[1] sda1[0]\n' > "$TEST_DIR/proc/mdstat"
  export PATH="$TEST_DIR/bin:$PATH"
  cat > "$TEST_DIR/bin/lsblk" << 'SHIM'
#!/usr/bin/env bash
echo "lsblk $*" >> "$SHIM_LOG"
if [[ -n "${FAKE_LSBLK_FILE:-}" ]]; then cat "$FAKE_LSBLK_FILE"; exit 0; fi
echo '{"blockdevices":[{"name":"sda","type":"disk","size":"447.1G","model":"MK000480","serial":"S1","rota":false,"pttype":"gpt","children":[{"name":"sda1","type":"part","mountpoints":["/boot"]}]}]}'
SHIM
  cat > "$TEST_DIR/bin/ls" << 'SHIM'
#!/usr/bin/env bash
echo "ls $*" >> "$SHIM_LOG"
echo 'lrwxrwxrwx 1 root root 9 Dec  9 10:00 ata-MK000480_S1 -> ../../sda'
SHIM
  cat > "$TEST_DIR/bin/blkid" << 'SHIM'
#!/usr/bin/env bash
echo "blkid $*" >> "$SHIM_LOG"
echo '/dev/sda1: UUID="u" TYPE="ext4" LABEL="boot"'
SHIM
  cat > "$TEST_DIR/bin/zpool" << 'SHIM'
#!/usr/bin/env bash
echo "zpool $*" >> "$SHIM_LOG"
[[ -z "${FAKE_ZPOOL_RC:-}" ]] || { echo "zpool: boom" >&2; exit "$FAKE_ZPOOL_RC"; }
case "$1" in
  status) printf '  pool: tank\n config:\n\t  /dev/disk/by-id/ata-MK000480_S1-part2  ONLINE\n' ;;
  *) echo "no pools available to import" ;;
esac
SHIM
  cat > "$TEST_DIR/bin/virsh" << 'SHIM'
#!/usr/bin/env bash
echo "virsh $*" >> "$SHIM_LOG"
case "$*" in
  *"list --all --name"*) printf 'vm1\n\n' ;;
  *domblklist*) printf ' file   disk   vda   /dev/sda3\n cdrom   cdrom   sda   -\n' ;;
esac
SHIM
  chmod +x "$TEST_DIR"/bin/*
}

teardown() { rm -rf "$TEST_DIR"; }

@test "node-disks is executable, set -euo pipefail, takes no argument (2) and runs nothing then" {
  [ -x "$S" ]
  [ "$(head -1 "$S")" = "#!/usr/bin/env bash" ]
  grep -q '^set -euo pipefail' "$S"
  run bash "$S" x
  [ "$status" -eq 2 ]
  [ ! -s "$SHIM_LOG" ]
}

@test "node-disks prints one JSON document with the audit's keys and the live ones" {
  run --separate-stderr bash "$S"
  [ "$status" -eq 0 ]
  run jq -r '[.schema, (.block.blockdevices[0].name), (.disk_by_id | test("ata-MK000480_S1")), (.blkid | test("ext4")), (.zpool_import | test("no pools")), (.zpool_status | test("pool: tank")), (.mdstat | test("md0"))] | join(" ")' <<< "$output"
  [ "$output" = "hps-node-disks/1 sda true true true true true" ]
}

@test "node-disks runs the audit's four commands, the live reads, logs each, and nothing writes" {
  run --separate-stderr bash "$S"
  [ "$status" -eq 0 ]
  grep -qx 'lsblk -O -J' "$SHIM_LOG"
  grep -qx "ls -l $HPS_DEV/disk/by-id" "$SHIM_LOG"
  grep -qx 'blkid ?' "$SHIM_LOG" || grep -q '^blkid' "$SHIM_LOG"
  grep -qx 'zpool import' "$SHIM_LOG"
  grep -qx 'zpool status -P' "$SHIM_LOG"
  [[ "$stderr" != *"+ lsblk"* ]]
  [[ "$stderr" != *"+ zpool"* ]]
  [[ "$output" != *"+ lsblk"* ]]
  run grep -E '(zpool (create|import [a-z]|destroy|export|labelclear|add|attach)|wipefs|mdadm|dd |parted|mkfs|sgdisk|virsh (start|destroy|undefine|define))' "$SHIM_LOG"
  [ "$status" -eq 1 ]
}

@test "node-disks gives the disks its machines use" {
  run --separate-stderr bash "$S"
  [ "$status" -eq 0 ]
  run jq -c '.guests' <<< "$output"
  [ "$output" = '[{"domain":"vm1","source":"/dev/sda3"}]' ]
}

@test "a failing zpool leaves its part empty, is noted, and the document is still given" {
  FAKE_ZPOOL_RC=1 run --separate-stderr bash "$S"
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"failed"* ]]
  run jq -r '[.zpool_import, .zpool_status, .block.blockdevices[0].name] | join("|")' <<< "$output"
  [ "$output" = "||sda" ]
}

# Fault 1 of the real-host fixes: lsblk -O -J of a real host passed to jq as an argument failed with "Argument list too long".
@test "an lsblk output larger than 256 KiB is carried (files to jq, no argument) and nothing is traced" {
  jq -n '{blockdevices: [range(0; 600) | {name: "sd\(.)", type: "disk", model: ("M" * 400), serial: ("S" * 100), pad: ("p" * 100)}]}' > "$TEST_DIR/big.json"
  [ "$(stat -c %s "$TEST_DIR/big.json")" -gt 262144 ]
  FAKE_LSBLK_FILE="$TEST_DIR/big.json" run --separate-stderr bash "$S"
  [ "$status" -eq 0 ]
  [ -z "$stderr" ]
  run jq -r '[.schema, (.block.blockdevices | length), .block.blockdevices[599].name, (.mdstat | test("md0"))] | join(" ")' <<< "$output"
  [ "$output" = "hps-node-disks/1 600 sd599 true" ]
}

@test "the script passes no collected text as a jq argument" {
  run grep -nE -- '--(arg|argjson) ' "$S"
  [ "$status" -eq 1 ]
}

@test "the scratch directory is removed" {
  run --separate-stderr bash "$S"
  [ "$status" -eq 0 ]
  [ -z "$(find "$TEST_DIR/tmp" -mindepth 1)" ]
}

@test "the script has no write verb" {
  run grep -nE '(wipefs|mdadm|zpool (create|destroy|export|labelclear)|\bdd\b|parted|mkfs|sgdisk|zfs (set|create|destroy)|virsh (start|destroy|undefine))' "$S"
  [ "$status" -eq 1 ]
}

@test "node-disks is allowlisted in the node bundle and in the pinned images' module" {
  grep -qx 'node-disks profile=node' "$ROOT/node-manager/bundle/allowlist"
  grep -q 'node-disks.source = mkScript "node-disks"' "$ROOT/nix/modules/hps-ctrl-exec.nix"
  grep -q 'node-disks.options.profile = "node"' "$ROOT/nix/modules/hps-ctrl-exec.nix"
}
