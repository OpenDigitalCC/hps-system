#!/usr/bin/env bats
#
# storage-pool-attach: gives a single-disk pool a second disk. Proves: argument checks before any
# command; the pool must be a plain single-disk pool, ONLINE, no resilver or scrub, no errors; the
# new disk gets the checks of storage-pool-create (exists, whole disk, not mounted, no holder, not in
# an imported pool, no label or signature without --wipe), is not the pool's own disk and is at least
# as large; a refusal changes nothing; --wipe wipes only the named disk, before the attach; the
# attach is exactly `zpool attach <pool> <the pool's disk as zpool status names it> <new disk>`;
# it waits for nothing.

bats_require_minimum_version 1.5.0
load p2_30_helpers

DA=ata-DISK-A
DN=ata-DISK-NEW
RA="/dev/disk/by-id/$DA-part1"
SCAN='  scan: scrub repaired 0B in 00:10:01 with 0 errors on Sun Nov 29 03:10:01 2026'
OK='No known data errors'

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/rebuild-r2-attach.XXXXXX")"
  export TEST_DIR
  p2_setup_dirs
  p2_shim_disks
  # lsblk with sizes: "lsblk -bdn -o SIZE <dev>" prints the size file of the device
  cat > "$TEST_DIR/bin/lsblk" <<'SHIM'
#!/usr/bin/env bash
echo "lsblk $*" >> "$SHIM_LOG"
dev="${@: -1}"
name="${dev##*/}"
name="${name#fake-}"
if [[ "$*" == *SIZE* ]]; then
  if [[ -e "$STATE/size-unreadable.$name" ]]; then exit 1; fi
  if [[ -e "$STATE/size.$name" ]]; then cat "$STATE/size.$name"; else echo 1000204886016; fi
  exit 0
fi
if [[ -e "$STATE/lsblk.$name" ]]; then cat "$STATE/lsblk.$name"; else echo "disk "; fi
SHIM
  chmod +x "$TEST_DIR/bin/lsblk"
  cat > "$TEST_DIR/bin/zpool" <<'SHIM'
#!/usr/bin/env bash
echo "zpool $*" >> "$SHIM_LOG"
case "$1" in
  list)
    [[ -e "$STATE/pool-imported" ]] || exit 1
    if [[ "$*" == *health* ]]; then cat "$STATE/health"; fi
    exit 0 ;;
  import)
    [[ -e "$STATE/import-listing" ]] && cat "$STATE/import-listing"
    exit 0 ;;
  status)
    last="${@: -1}"
    if [[ "$last" == "-P" ]]; then cat "$STATE/status-all" 2> /dev/null; exit 0; fi
    if [[ -e "$STATE/changed" && -e "$STATE/status-after" ]]; then cat "$STATE/status-after"; else cat "$STATE/status"; fi
    exit 0 ;;
  attach) touch "$STATE/changed"; exit "${FAKE_ATTACH_RC:-0}" ;;
  labelclear) exit 0 ;;
esac
exit 0
SHIM
  chmod +x "$TEST_DIR/bin/zpool"
  touch "$STATE/pool-imported"
  echo ONLINE > "$STATE/health"
  single_status > "$STATE/status"
  pair_status > "$STATE/status-after"
  SCRIPT="$S/storage-pool-attach"
}

teardown() {
  rm -rf "$TEST_DIR"
}

# status_text <pool state> <scan line> <errors> <row>...: a zpool status -P text.
status_text() {
  local pstate=$1 scan=$2 errs=$3 r
  shift 3
  printf '  pool: lab\n state: %s\n' "$pstate"
  [[ -n "$scan" ]] && printf '%s\n' "$scan"
  printf 'config:\n\n\tNAME                          STATE     READ WRITE CKSUM\n'
  for r in "$@"; do printf '\t%s\n' "$r"; done
  printf '\nerrors: %s\n' "$errs"
}

single_status() {
  status_text ONLINE "$SCAN" "$OK" 'lab ONLINE 0 0 0' "  $RA ONLINE 0 0 0"
}

# after the attach: a mirror, resilvering
pair_status() {
  status_text ONLINE '  scan: resilver in progress since Thu Nov 12 15:20:01 2026' "$OK" 'lab ONLINE 0 0 0' '  mirror-0 ONLINE 0 0 0' "    $RA ONLINE 0 0 0" "    /dev/disk/by-id/$DN-part1 ONLINE 0 0 0"
}

no_attach() {
  run ! grep -q '^zpool attach' "$SHIM_LOG"
}

# nothing that changes a disk or the pool before a refusal ends
nothing_changed() {
  run ! grep -E '^zpool (attach|labelclear|destroy|detach|remove|create|export|replace|add)|^wipefs' "$SHIM_LOG"
}

@test "is executable, env shebang, set -euo pipefail, run() logger, shellcheck clean, allowlisted in both lists" {
  [ -x "$SCRIPT" ]
  [ "$(head -1 "$SCRIPT")" = "#!/usr/bin/env bash" ]
  grep -q '^set -euo pipefail' "$SCRIPT"
  grep -q '^run() {' "$SCRIPT"
  shellcheck -S warning "$SCRIPT"
  local ctrl="$BATS_TEST_DIRNAME/../../nix/modules/hps-ctrl-exec.nix"
  [ "$(grep -c '^      storage-pool-attach\.source = mkScript "storage-pool-attach" (scriptsDir + "/storage-pool-attach");' "$ctrl")" -eq 1 ]
  [ "$(grep -c '^      storage-pool-attach\.options\.profile = "node";' "$ctrl")" -eq 1 ]
  run ! grep -q '^      storage-pool-attach\.options\.input' "$ctrl"
  [ "$(grep -c '^storage-pool-attach profile=node$' "$BATS_TEST_DIRNAME/../../node-manager/bundle/allowlist")" -eq 1 ]
}

@test "the script waits for nothing: no wait, sleep or loop on the resilver" {
  grep -v '^[[:space:]]*#' "$SCRIPT" > "$TEST_DIR/code-only"
  run ! grep -E '\bsleep\b|\bwait\b|zpool wait|until |while .*resilver' "$TEST_DIR/code-only"
  [ "$(grep -c 'run zpool attach' "$TEST_DIR/code-only")" -eq 1 ]
}

@test "usage: missing disk or pool, unknown options, a second pool exit 2; bad names exit 3; nothing runs" {
  run bash "$SCRIPT"
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" lab
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" --disk "$DN"
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" lab --disk
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" lab other --disk "$DN"
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" lab --disk "$DN" --force
  [ "$status" -eq 2 ]
  [ ! -s "$SHIM_LOG" ]
  for v in "../$DN" "a..b" "$DN;id" "$DN x" '$(id)' "_x" "$(printf 'a%.0s' $(seq 1 129))"; do
    run bash "$SCRIPT" lab --disk "$v"
    [ "$status" -eq 3 ] || { echo "accepted: [$v]"; false; }
  done
  run bash "$SCRIPT" 'LAB;x' --disk "$DN"
  [ "$status" -eq 3 ]
  run bash "$SCRIPT" lab --disk "$DN" --disk ata-X
  [ "$status" -eq 3 ]
  [ ! -s "$SHIM_LOG" ]
}

@test "a clean, whole, unused disk that is as large: attached to the pool's disk, as zpool status names it" {
  run --separate-stderr bash "$SCRIPT" lab --disk "$DN"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "ATTACHED lab $DN existing=$DA" ]
  [ "${lines[1]}" = "POOL lab ONLINE resilver=yes" ]
  [ "$(grep -c '^zpool attach' "$SHIM_LOG")" -eq 1 ]
  grep -qxF "zpool attach lab $RA /dev/disk/by-id/$DN" "$SHIM_LOG"
  [[ "$stderr" == *"+ zpool attach lab $RA /dev/disk/by-id/$DN"* ]]
  run ! grep -E '^(wipefs|zpool labelclear)' "$SHIM_LOG"
}

@test "the disk may be given with its directory; a larger disk is accepted" {
  echo 2000398934016 > "$STATE/size.$DN"
  run bash "$SCRIPT" lab --disk "/dev/disk/by-id/$DN"
  [ "$status" -eq 0 ]
  grep -qxF "zpool attach lab $RA /dev/disk/by-id/$DN" "$SHIM_LOG"
}

@test "a smaller disk is refused; so is one whose size cannot be read; the pool's own disk is refused" {
  echo 500107862016 > "$STATE/size.$DN"
  run --separate-stderr bash "$SCRIPT" lab --disk "$DN"
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"is smaller than the pool's disk"* ]]
  no_attach
  nothing_changed
  rm "$STATE/size.$DN"
  touch "$STATE/size-unreadable.$DN"
  run bash "$SCRIPT" lab --disk "$DN"
  [ "$status" -eq 3 ]
  no_attach
  rm "$STATE/size-unreadable.$DN"
  echo notanumber > "$STATE/size.$DN"
  run bash "$SCRIPT" lab --disk "$DN"
  [ "$status" -eq 3 ]
  no_attach
  : > "$SHIM_LOG"
  run --separate-stderr bash "$SCRIPT" lab --disk "$DA"
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"is the pool's own disk"* ]]
  no_attach
}

@test "a pool that is not imported, not ONLINE, with a resilver or scrub running or with errors is refused" {
  rm "$STATE/pool-imported"
  run bash "$SCRIPT" lab --disk "$DN"
  [ "$status" -eq 3 ]
  [[ "$output" == *"not imported"* ]]
  touch "$STATE/pool-imported"
  echo DEGRADED > "$STATE/health"
  run bash "$SCRIPT" lab --disk "$DN"
  [ "$status" -eq 3 ]
  echo ONLINE > "$STATE/health"
  local scan
  for scan in '  scan: resilver in progress since Thu Nov 12 15:20:01 2026' '  scan: scrub in progress since Thu Nov 12 15:20:01 2026'; do
    status_text ONLINE "$scan" "$OK" 'lab ONLINE 0 0 0' "  $RA ONLINE 0 0 0" > "$STATE/status"
    run --separate-stderr bash "$SCRIPT" lab --disk "$DN"
    [ "$status" -eq 3 ]
    [[ "$stderr" == *"resilver or scrub running"* ]]
  done
  status_text ONLINE "$SCAN" 'Permanent errors have been detected' 'lab ONLINE 0 0 0' "  $RA ONLINE 0 0 0" > "$STATE/status"
  run bash "$SCRIPT" lab --disk "$DN"
  [ "$status" -eq 3 ]
  status_text DEGRADED "$SCAN" "$OK" 'lab ONLINE 0 0 0' "  $RA ONLINE 0 0 0" > "$STATE/status"
  run bash "$SCRIPT" lab --disk "$DN"
  [ "$status" -eq 3 ]
  local row
  for row in "$RA ONLINE 1 0 0" "$RA ONLINE 0 1 0" "$RA ONLINE 0 0 1" "$RA OFFLINE 0 0 0" "$RA FAULTED 0 0 0"; do
    status_text ONLINE "$SCAN" "$OK" 'lab ONLINE 0 0 0' "  $row" > "$STATE/status"
    run --separate-stderr bash "$SCRIPT" lab --disk "$DN"
    [ "$status" -eq 3 ] || { echo "accepted: $row"; false; }
    [[ "$stderr" == *"must be ONLINE with no errors"* ]]
  done
  no_attach
  nothing_changed
}

@test "a pool that is not a plain single-disk pool is refused: a mirror, a mirror of three, raidz, with a log" {
  local rows
  status_text ONLINE "$SCAN" "$OK" 'lab ONLINE 0 0 0' '  mirror-0 ONLINE 0 0 0' "    $RA ONLINE 0 0 0" '    /dev/disk/by-id/ata-DISK-B-part1 ONLINE 0 0 0' > "$STATE/status"
  run --separate-stderr bash "$SCRIPT" lab --disk "$DN"
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"not a plain single-disk pool"* ]]
  status_text ONLINE "$SCAN" "$OK" 'lab ONLINE 0 0 0' '  raidz1-0 ONLINE 0 0 0' > "$STATE/status"
  run --separate-stderr bash "$SCRIPT" lab --disk "$DN"
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"is not a single disk pool"* ]]
  status_text ONLINE "$SCAN" "$OK" 'lab ONLINE 0 0 0' "  $RA ONLINE 0 0 0" '  logs' '    /dev/disk/by-id/ata-DISK-C-part1 ONLINE 0 0 0' > "$STATE/status"
  run bash "$SCRIPT" lab --disk "$DN"
  [ "$status" -eq 3 ]
  status_text ONLINE "$SCAN" "$OK" 'other ONLINE 0 0 0' "  $RA ONLINE 0 0 0" > "$STATE/status"
  run bash "$SCRIPT" lab --disk "$DN"
  [ "$status" -eq 3 ]
  no_attach
  nothing_changed
}

@test "the disk must exist, be a whole disk, unmounted, with no holder and not in an imported pool" {
  touch "$STATE/missing.$DN"
  run --separate-stderr bash "$SCRIPT" lab --disk "$DN"
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"does not exist"* ]]
  rm "$STATE/missing.$DN"
  printf 'part \n' > "$STATE/lsblk.$DN"
  run --separate-stderr bash "$SCRIPT" lab --disk "$DN"
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"is not a whole disk"* ]]
  printf 'disk \npart /mnt\n' > "$STATE/lsblk.$DN"
  run --separate-stderr bash "$SCRIPT" lab --disk "$DN"
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"is mounted"* ]]
  printf 'disk \nlvm \n' > "$STATE/lsblk.$DN"
  run --separate-stderr bash "$SCRIPT" lab --disk "$DN"
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"has a holder"* ]]
  rm "$STATE/lsblk.$DN"
  echo "/dev/disk/by-id/$DN-part1 ONLINE" > "$STATE/status-all"
  run --separate-stderr bash "$SCRIPT" lab --disk "$DN"
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"is a member of an imported pool"* ]]
  no_attach
  nothing_changed
}

@test "a disk with a signature, a ZFS label or in the import listing is refused without --wipe, with nothing changed" {
  touch "$STATE/blkid.$DN"
  run --separate-stderr bash "$SCRIPT" lab --disk "$DN"
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"--wipe is needed"* ]]
  rm "$STATE/blkid.$DN"
  touch "$STATE/zdb.$DN"
  run bash "$SCRIPT" lab --disk "$DN"
  [ "$status" -eq 3 ]
  rm "$STATE/zdb.$DN"
  echo "   pool: old  id: 1  state: ONLINE  config: $DN" > "$STATE/import-listing"
  run bash "$SCRIPT" lab --disk "$DN"
  [ "$status" -eq 3 ]
  no_attach
  nothing_changed
}

@test "--wipe on a dirty disk wipes exactly that disk, before the attach, and then attaches" {
  touch "$STATE/blkid.$DN" "$STATE/zdb.$DN"
  run --separate-stderr bash "$SCRIPT" lab --disk "$DN" --wipe
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"WILL WIPE: /dev/disk/by-id/$DN"* ]]
  grep -qxF "wipefs -a /dev/disk/by-id/$DN" "$SHIM_LOG"
  grep -qxF "zpool labelclear -f /dev/disk/by-id/$DN" "$SHIM_LOG"
  [ "$(grep -c '^wipefs' "$SHIM_LOG")" -eq 1 ]
  [ "$(grep -c '^zpool labelclear' "$SHIM_LOG")" -eq 1 ]
  [ "$(grep -nE '^(wipefs|zpool attach)' "$SHIM_LOG" | head -1 | cut -d: -f2- | cut -d' ' -f1)" = "wipefs" ]
  # the pool's own disk is never wiped
  run ! grep -F "$DA" <(grep -E '^(wipefs|zpool labelclear)' "$SHIM_LOG")
}

@test "--wipe on a clean disk wipes nothing" {
  run bash "$SCRIPT" lab --disk "$DN" --wipe
  [ "$status" -eq 0 ]
  run ! grep -E '^(wipefs|zpool labelclear)' "$SHIM_LOG"
}

@test "a failing zpool attach is exit 1 and says so" {
  FAKE_ATTACH_RC=1 run bash "$SCRIPT" lab --disk "$DN"
  [ "$status" -eq 1 ]
  [[ "$output" != *"ATTACHED"* ]]
}
