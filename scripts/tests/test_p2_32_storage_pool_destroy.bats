#!/usr/bin/env bats
#
# CS-2.1: storage-pool-destroy. Proves: it runs with no approval and reads no
# input (ADR 0007), the announce lines, the order (devices
# recorded -> export -> forced import -> destroy -> labelclear), that -f and -m
# appear here and only here, and that a refusal after the import exports again.

bats_require_minimum_version 1.5.0
load p2_30_helpers

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p2-32.XXXXXX")"
  export TEST_DIR
  p2_setup_dirs
  p2_shim_xxd
  p2_shim_zpool
  SCRIPT="$S/storage-pool-destroy"
  printf '\tmirror-0\n\t  /dev/disk/by-id/%s-part1  ONLINE\n\t  /dev/disk/by-id/%s-part1  ONLINE\n\tlogs\n\t  mirror-1  UNAVAIL\n\t    12345678901234  UNAVAIL\n' "$P2_DISK_A" "$P2_DISK_B" > "$STATE/status-pool"
  printf '   pool: zp03\n' > "$STATE/import-listing"
}

teardown() {
  rm -rf "$TEST_DIR"
}

# destroy [stdin text]: run the script for zp03 (stdin empty unless given).
destroy() {
  run --separate-stderr bash "$SCRIPT" zp03 <<< "${1:-}"
}

nothing_destroyed() {
  run ! grep -E '^(zpool destroy|zpool labelclear|zpool export|zpool import -f)' "$SHIM_LOG"
}

@test "is executable, env shebang, set -euo pipefail, shellcheck clean" {
  [ -x "$SCRIPT" ]
  [ "$(head -1 "$SCRIPT")" = "#!/usr/bin/env bash" ]
  grep -q '^set -euo pipefail' "$SCRIPT"
  shellcheck -S warning "$SCRIPT"
}

@test "usage errors exit 2, a bad name 3, nothing runs" {
  run bash "$SCRIPT"
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" zp03 other
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" zp03 --approval-file -
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" 'Z;P'
  [ "$status" -eq 3 ]
  [ ! -s "$SHIM_LOG" ]
}

@test "runs with no approval; whatever is on stdin is not read" {
  destroy '{"anything":"the request context ctrl-exec writes"}'
  [ "$status" -eq 0 ]
  grep -qxF 'zpool destroy zp03' "$SHIM_LOG"
  [[ "$stderr" != *"approv"* ]]
  run ! grep -nE '\$\(cat\)|\bjq\b' "$SCRIPT"
}

@test "imported pool: devices recorded, announced, exported, force-imported, destroyed, labels cleared" {
  touch "$STATE/pool-imported"
  destroy
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"WILL DESTROY: pool zp03"* ]]
  [[ "$stderr" == *"WILL DESTROY: device /dev/disk/by-id/$P2_DISK_A-part1"* ]]
  grep -qxF 'zpool export zp03' "$SHIM_LOG"
  grep -qxF 'zpool import -f -N -d /dev/disk/by-id zp03' "$SHIM_LOG"
  grep -qxF 'zpool destroy zp03' "$SHIM_LOG"
  grep -qxF "zpool labelclear -f /dev/disk/by-id/$P2_DISK_A-part1" "$SHIM_LOG"
  grep -qxF "zpool labelclear -f /dev/disk/by-id/$P2_DISK_B-part1" "$SHIM_LOG"
  # order
  local e i d
  e=$(grep -n '^zpool export' "$SHIM_LOG" | head -1 | cut -d: -f1)
  i=$(grep -n '^zpool import -f' "$SHIM_LOG" | head -1 | cut -d: -f1)
  d=$(grep -n '^zpool destroy' "$SHIM_LOG" | head -1 | cut -d: -f1)
  [ "$e" -lt "$i" ]
  [ "$i" -lt "$d" ]
  # only the two by-id devices, not the missing log guid
  [ "$(grep -c '^zpool labelclear' "$SHIM_LOG")" -eq 2 ]
}

@test "exported pool: imported with -f -N, no export, destroyed" {
  destroy
  [ "$status" -eq 0 ]
  run ! grep -q '^zpool export' "$SHIM_LOG"
  grep -qxF 'zpool import -f -N -d /dev/disk/by-id zp03' "$SHIM_LOG"
  grep -qxF 'zpool destroy zp03' "$SHIM_LOG"
  run ! grep -E 'zpool import .* -m ' "$SHIM_LOG"
}

@test "-m only when the forced import alone fails (missing log), and only in destroy" {
  touch "$STATE/import-needs-m"
  destroy
  [ "$status" -eq 0 ]
  grep -qxF 'zpool import -f -N -d /dev/disk/by-id zp03' "$SHIM_LOG"
  grep -qxF 'zpool import -f -m -N -d /dev/disk/by-id zp03' "$SHIM_LOG"
  grep -qxF 'zpool destroy zp03' "$SHIM_LOG"
}

@test "an import that fails even with -m destroys nothing (exit 1)" {
  touch "$STATE/import-fail"
  destroy
  [ "$status" -eq 1 ]
  run ! grep -E '^(zpool destroy|zpool labelclear)' "$SHIM_LOG"
}

@test "a pool that is not importable and not imported: exit 3 with the listing" {
  printf '   pool: other\n' > "$STATE/import-listing"
  destroy
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"pool: other"* ]]
  nothing_destroyed
}

@test "it leaves no file behind" {
  destroy
  [ "$status" -eq 0 ]
  [ -z "$(find "$TMPDIR" "$WORK" -mindepth 1)" ]
}

@test "no node script other than destroy uses zpool import -f or -m, or destroys" {
  local f
  for f in storage-pool-import storage-pool-create dataset-unlock storage-trim-check iscsi-export iscsi-unexport iscsi-status storage-disks node-facts node-dmesg; do
    run ! grep -E 'zpool (import .* -[fm]\b|destroy)' "$S/$f"
  done
}

# Lab 2026-11-17: the node keeps lab/enc/images mounted in PID 1's mount namespace and an
# action (this script) runs in a namespace of its own: the export from here said "pool is
# busy" four times running. The export of an imported pool is made from PID 1's namespace.
@test "imported pool in another mount namespace than PID 1's: the export is made from PID 1's namespace (nsenter), the rest as before" {
  touch "$STATE/pool-imported"
  printf '#!/usr/bin/env bash\necho "nsenter $*" >> "$SHIM_LOG"\nshift; shift; exec "$@"\n' > "$TEST_DIR/bin/nsenter"
  chmod +x "$TEST_DIR/bin/nsenter"
  ln -s /dev/null "$TEST_DIR/pid1-ns"
  HPS_PID1_MNT_NS="$TEST_DIR/pid1-ns" destroy
  [ "$status" -eq 0 ]
  grep -qxF "nsenter --mount=$TEST_DIR/pid1-ns -- zpool export zp03" "$SHIM_LOG"
  grep -qxF 'zpool export zp03' "$SHIM_LOG"
  grep -qxF 'zpool destroy zp03' "$SHIM_LOG"
}

@test "imported pool, PID 1's namespace is this one (or not readable): plain zpool export, no nsenter" {
  touch "$STATE/pool-imported"
  printf '#!/usr/bin/env bash\necho "nsenter $*" >> "$SHIM_LOG"\nexit 9\n' > "$TEST_DIR/bin/nsenter"
  chmod +x "$TEST_DIR/bin/nsenter"
  HPS_PID1_MNT_NS="$TEST_DIR/no-such-ns" destroy
  [ "$status" -eq 0 ]
  grep -qxF 'zpool export zp03' "$SHIM_LOG"
  run ! grep -q '^nsenter' "$SHIM_LOG"
}
