#!/usr/bin/env bats
#
# storage-pool-detach: takes one disk out of a two-disk mirrored pool and does nothing else.
# Proves: argument checks before any command; the pool must be one mirror of exactly two disks,
# both ONLINE with no error, the pool ONLINE with no resilver or scrub and "No known data errors",
# and the disk one of the two - each refusal changes nothing (no zpool detach); the detach is
# exactly `zpool detach <pool> <vdev as zpool status names it>`; nothing is wiped, label-cleared,
# destroyed or removed; a pool that still lists the disk afterwards is a failure.

bats_require_minimum_version 1.5.0
load p2_30_helpers

DA=ata-DISK-A
DB=ata-DISK-B

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/rebuild-r2-detach.XXXXXX")"
  export TEST_DIR
  p2_setup_dirs
  cat > "$TEST_DIR/bin/zpool" <<'SHIM'
#!/usr/bin/env bash
echo "zpool $*" >> "$SHIM_LOG"
case "$1" in
  list)
    [[ -e "$STATE/pool-imported" ]] || exit 1
    if [[ "$*" == *health* ]]; then
      if [[ -e "$STATE/changed" && -e "$STATE/health-after" ]]; then cat "$STATE/health-after"; else cat "$STATE/health"; fi
    fi
    exit 0 ;;
  status)
    if [[ -e "$STATE/changed" && -e "$STATE/status-after" ]]; then cat "$STATE/status-after"; else cat "$STATE/status"; fi
    exit 0 ;;
  detach) touch "$STATE/changed"; exit "${FAKE_DETACH_RC:-0}" ;;
esac
exit 0
SHIM
  chmod +x "$TEST_DIR/bin/zpool"
  touch "$STATE/pool-imported"
  echo ONLINE > "$STATE/health"
  echo ONLINE > "$STATE/health-after"
  mirror_status > "$STATE/status"
  single_status > "$STATE/status-after"
  SCRIPT="$S/storage-pool-detach"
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

SCAN='  scan: scrub repaired 0B in 00:10:01 with 0 errors on Sun Nov 29 03:10:01 2026'
OK='No known data errors'
RA="/dev/disk/by-id/$DA-part1"
RB="/dev/disk/by-id/$DB-part1"

mirror_status() {
  status_text ONLINE "$SCAN" "$OK" 'lab ONLINE 0 0 0' '  mirror-0 ONLINE 0 0 0' "    $RA ONLINE 0 0 0" "    $RB ONLINE 0 0 0"
}

single_status() {
  status_text ONLINE "$SCAN" "$OK" 'lab ONLINE 0 0 0' "  $RA ONLINE 0 0 0"
}

# only the detach may change anything
no_other_change() {
  run ! grep -E '^zpool (labelclear|destroy|remove|offline|export|import -f|create|attach|replace|split|clear|add)|^wipefs|^zfs |^dd ' "$SHIM_LOG"
}

no_detach() {
  run ! grep -q '^zpool detach' "$SHIM_LOG"
}

@test "is executable, env shebang, set -euo pipefail, run() logger, shellcheck clean, allowlisted in both lists" {
  [ -x "$SCRIPT" ]
  [ "$(head -1 "$SCRIPT")" = "#!/usr/bin/env bash" ]
  grep -q '^set -euo pipefail' "$SCRIPT"
  grep -q '^run() {' "$SCRIPT"
  shellcheck -S warning "$SCRIPT"
  local ctrl="$BATS_TEST_DIRNAME/../../nix/modules/hps-ctrl-exec.nix"
  [ "$(grep -c '^      storage-pool-detach\.source = mkScript "storage-pool-detach" (scriptsDir + "/storage-pool-detach");' "$ctrl")" -eq 1 ]
  [ "$(grep -c '^      storage-pool-detach\.options\.profile = "node";' "$ctrl")" -eq 1 ]
  run ! grep -q '^      storage-pool-detach\.options\.input' "$ctrl"
  [ "$(grep -c '^storage-pool-detach profile=node$' "$BATS_TEST_DIRNAME/../../node-manager/bundle/allowlist")" -eq 1 ]
}

@test "the script runs no command that wipes, clears a label, destroys or removes" {
  # comments are not commands
  grep -v '^[[:space:]]*#' "$SCRIPT" > "$TEST_DIR/code-only"
  run ! grep -E 'zpool (labelclear|destroy|remove|offline|clear|create|attach|replace|split)|wipefs|sgdisk|parted|dd if|mkfs' "$TEST_DIR/code-only"
  [ "$(grep -c 'run zpool detach' "$TEST_DIR/code-only")" -eq 1 ]
}

@test "usage: wrong argument counts and options exit 2; bad names exit 3; nothing runs" {
  run bash "$SCRIPT"
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" lab
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" lab "$DA" extra
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" -f "$DA"
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" lab --force
  [ "$status" -eq 2 ]
  [ ! -s "$SHIM_LOG" ]
  for v in "../$DA" "a..b" "$DA;id" "$DA x" '$(id)' "_x" "$(printf 'a%.0s' $(seq 1 129))"; do
    run bash "$SCRIPT" lab "$v"
    [ "$status" -eq 3 ] || { echo "accepted: [$v]"; false; }
  done
  run bash "$SCRIPT" 'LAB;x' "$DA"
  [ "$status" -eq 3 ]
  [ ! -s "$SHIM_LOG" ]
}

@test "a pool that is not imported is refused (3), nothing changed" {
  rm "$STATE/pool-imported"
  run bash "$SCRIPT" lab "$DA"
  [ "$status" -eq 3 ]
  [[ "$output" == *"not imported"* ]]
  no_detach
  no_other_change
}

@test "a two-disk mirror, both ONLINE, no errors: the named disk is detached, and only that" {
  run --separate-stderr bash "$SCRIPT" lab "$DB"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "DETACHED lab $DB remaining=$DA" ]
  [ "${lines[1]}" = "POOL lab ONLINE redundancy=none" ]
  [ "$(grep -c '^zpool detach' "$SHIM_LOG")" -eq 1 ]
  grep -qxF "zpool detach lab $RB" "$SHIM_LOG"
  [[ "$stderr" == *"+ zpool detach lab $RB"* ]]
  no_other_change
}

@test "the disk may be given with its directory; the first disk detaches as well" {
  status_text ONLINE "$SCAN" "$OK" 'lab ONLINE 0 0 0' "  $RB ONLINE 0 0 0" > "$STATE/status-after"
  run --separate-stderr bash "$SCRIPT" lab "/dev/disk/by-id/$DA"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "DETACHED lab $DA remaining=$DB" ]
  grep -qxF "zpool detach lab $RA" "$SHIM_LOG"
  no_other_change
}

@test "a disk that is not one of the two is refused, also a name that only starts like one" {
  for v in ata-OTHER "${DA}2" "${DA%-A}"; do
    : > "$SHIM_LOG"
    run --separate-stderr bash "$SCRIPT" lab "$v"
    [ "$status" -eq 3 ] || { echo "accepted: $v"; false; }
    [[ "$stderr" == *"is not one of the two disks"* ]]
    no_detach
    no_other_change
  done
}

@test "a pool that is not ONLINE is refused: DEGRADED health, a state line that is not ONLINE" {
  echo DEGRADED > "$STATE/health"
  run --separate-stderr bash "$SCRIPT" lab "$DB"
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"is DEGRADED, not ONLINE"* ]]
  no_detach
  echo ONLINE > "$STATE/health"
  status_text DEGRADED "$SCAN" "$OK" 'lab ONLINE 0 0 0' '  mirror-0 ONLINE 0 0 0' "    $RA ONLINE 0 0 0" "    $RB ONLINE 0 0 0" > "$STATE/status"
  run --separate-stderr bash "$SCRIPT" lab "$DB"
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"does not report state ONLINE"* ]]
  no_detach
}

@test "a disk that is not ONLINE, or has a read, write or checksum error, is refused" {
  local row
  for row in "$RB OFFLINE 0 0 0" "$RB DEGRADED 0 0 0" "$RB FAULTED 0 0 0" "$RB UNAVAIL 0 0 0" "$RB REMOVED 0 0 0" "$RB ONLINE 1 0 0" "$RB ONLINE 0 2 0" "$RB ONLINE 0 0 3" "$RB ONLINE 12K 0 0"; do
    : > "$SHIM_LOG"
    status_text ONLINE "$SCAN" "$OK" 'lab ONLINE 0 0 0' '  mirror-0 ONLINE 0 0 0' "    $RA ONLINE 0 0 0" "    $row" > "$STATE/status"
    run --separate-stderr bash "$SCRIPT" lab "$DA"
    [ "$status" -eq 3 ] || { echo "accepted: $row"; false; }
    [[ "$stderr" == *"both disks must be ONLINE with no errors"* ]]
    no_detach
  done
  # the other disk, the one that would stay, is just as checked
  status_text ONLINE "$SCAN" "$OK" 'lab ONLINE 0 0 0' '  mirror-0 ONLINE 0 0 0' "    $RA ONLINE 0 0 1" "    $RB ONLINE 0 0 0" > "$STATE/status"
  run bash "$SCRIPT" lab "$DB"
  [ "$status" -eq 3 ]
  no_detach
}

@test "a resilver or a scrub running is refused, also a paused one" {
  local scan
  for scan in '  scan: resilver in progress since Thu Nov 12 15:20:01 2026' '  scan: scrub in progress since Thu Nov 12 15:20:01 2026' '  scan: scrub paused since Thu Nov 12 15:20:01 2026'; do
    : > "$SHIM_LOG"
    status_text ONLINE "$scan" "$OK" 'lab ONLINE 0 0 0' '  mirror-0 ONLINE 0 0 0' "    $RA ONLINE 0 0 0" "    $RB ONLINE 0 0 0" > "$STATE/status"
    run --separate-stderr bash "$SCRIPT" lab "$DB"
    [ "$status" -eq 3 ] || { echo "accepted: $scan"; false; }
    [[ "$stderr" == *"resilver or scrub running"* ]]
    no_detach
  done
}

@test "an errors line that is not 'No known data errors' (or missing) is refused" {
  status_text ONLINE "$SCAN" 'Permanent errors have been detected in the following files:' 'lab ONLINE 0 0 0' '  mirror-0 ONLINE 0 0 0' "    $RA ONLINE 0 0 0" "    $RB ONLINE 0 0 0" > "$STATE/status"
  run --separate-stderr bash "$SCRIPT" lab "$DB"
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"No known data errors"* ]]
  no_detach
  mirror_status | grep -v '^errors:' > "$STATE/status"
  run bash "$SCRIPT" lab "$DB"
  [ "$status" -eq 3 ]
  no_detach
}

@test "a pool that is not one mirror of exactly two disks is refused: one disk, three, two mirrors, raidz, extra vdevs" {
  local name
  : > "$SHIM_LOG"
  single_status > "$STATE/status"
  run --separate-stderr bash "$SCRIPT" lab "$DA"
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"not one mirror of exactly two disks"* ]]
  no_detach

  status_text ONLINE "$SCAN" "$OK" 'lab ONLINE 0 0 0' '  mirror-0 ONLINE 0 0 0' "    $RA ONLINE 0 0 0" "    $RB ONLINE 0 0 0" "    /dev/disk/by-id/ata-DISK-C-part1 ONLINE 0 0 0" > "$STATE/status"
  run --separate-stderr bash "$SCRIPT" lab "$DA"
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"not one mirror of exactly two disks"* ]]

  status_text ONLINE "$SCAN" "$OK" 'lab ONLINE 0 0 0' '  mirror-0 ONLINE 0 0 0' "    $RA ONLINE 0 0 0" "    $RB ONLINE 0 0 0" \
    '  mirror-1 ONLINE 0 0 0' '    /dev/disk/by-id/ata-DISK-C-part1 ONLINE 0 0 0' '    /dev/disk/by-id/ata-DISK-D-part1 ONLINE 0 0 0' > "$STATE/status"
  run --separate-stderr bash "$SCRIPT" lab "$DA"
  [ "$status" -eq 3 ]

  status_text ONLINE "$SCAN" "$OK" 'lab ONLINE 0 0 0' '  raidz1-0 ONLINE 0 0 0' "    $RA ONLINE 0 0 0" "    $RB ONLINE 0 0 0" > "$STATE/status"
  run --separate-stderr bash "$SCRIPT" lab "$DA"
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"is not a mirror"* ]]

  for name in logs cache spares special dedup; do
    status_text ONLINE "$SCAN" "$OK" 'lab ONLINE 0 0 0' '  mirror-0 ONLINE 0 0 0' "    $RA ONLINE 0 0 0" "    $RB ONLINE 0 0 0" \
      "  $name" '    /dev/disk/by-id/ata-DISK-C-part1 ONLINE 0 0 0' > "$STATE/status"
    run bash "$SCRIPT" lab "$DA"
    [ "$status" -eq 3 ] || { echo "accepted with $name"; false; }
  done
  no_detach
  no_other_change
}

@test "the config of another pool's name in its first row is refused" {
  status_text ONLINE "$SCAN" "$OK" 'other ONLINE 0 0 0' '  mirror-0 ONLINE 0 0 0' "    $RA ONLINE 0 0 0" "    $RB ONLINE 0 0 0" > "$STATE/status"
  run bash "$SCRIPT" lab "$DA"
  [ "$status" -eq 3 ]
  no_detach
}

@test "a failing zpool detach is exit 1; a pool that still lists the disk afterwards is exit 1" {
  FAKE_DETACH_RC=1 run bash "$SCRIPT" lab "$DB"
  [ "$status" -eq 1 ]
  [[ "$output" != *"DETACHED"* ]]
  : > "$SHIM_LOG"
  rm -f "$STATE/changed"
  mirror_status > "$STATE/status-after"
  run --separate-stderr bash "$SCRIPT" lab "$DB"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"is still listed"* ]]
}

@test "a pool that is not ONLINE after the detach is exit 1, and says so" {
  echo DEGRADED > "$STATE/health-after"
  run --separate-stderr bash "$SCRIPT" lab "$DB"
  [ "$status" -eq 1 ]
  [ "${lines[1]}" = "POOL lab DEGRADED redundancy=none" ]
}
