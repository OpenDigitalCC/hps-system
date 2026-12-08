#!/usr/bin/env bats
#
# storage-pool-adopt: imports a pool that another host id left active. Proves: argument checks before
# any command; a pool imported here, not listed, not ONLINE, or with a missing or faulted device is a
# refusal that imports nothing; the plain import comes first and is what runs when ZFS does not ask for
# force; without --force-foreign a refusal for force is reported (zfs-asked-force=yes, the last host that
# had the pool) and nothing is imported; with it, and only then, the one `zpool import -f -N` runs, after
# the listing and the plain attempt; no other node script of the product carries -f; the pool is never
# mounted and a missing log is never discarded.

bats_require_minimum_version 1.5.0
load p2_30_helpers

DISK=ata-DISK-A

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/storage-pool-adopt.XXXXXX")"
  export TEST_DIR
  p2_setup_dirs
  cat > "$TEST_DIR/bin/zpool" <<'SHIM'
#!/usr/bin/env bash
echo "zpool $*" >> "$SHIM_LOG"
case "$1" in
  list) [[ -e "$STATE/pool-imported" ]] && exit 0; exit 1 ;;
  import)
    if [[ "$*" == "import -d /dev/disk/by-id" ]]; then
      [[ -e "$STATE/import-listing" ]] && cat "$STATE/import-listing"
      exit 0
    fi
    if [[ "$2" == "-f" ]]; then touch "$STATE/pool-imported"; exit 0; fi
    if [[ -e "$STATE/import-broken" ]]; then echo "cannot import 'lab': I/O error" >&2; exit 1; fi
    if [[ -e "$STATE/needs-force" ]]; then
      echo "cannot import 'lab': pool was previously in use from another system." >&2
      echo "Last accessed by sch-001 (hostid=0badcafe) at Mon Dec  7 10:00:00 2026" >&2
      echo "The pool can be imported, use 'zpool import -f' to import the pool." >&2
      exit 1
    fi
    touch "$STATE/pool-imported"; exit 0 ;;
  status) echo "  pool: lab"; exit 0 ;;
  get) echo "lab	health	ONLINE	-"; exit 0 ;;
esac
exit 0
SHIM
  chmod +x "$TEST_DIR/bin/zpool"
  SCRIPT="$S/storage-pool-adopt"
  listing ONLINE "$DISK-part1 ONLINE" foreign > "$STATE/import-listing"
  touch "$STATE/needs-force"
}

teardown() {
  rm -rf "$TEST_DIR"
}

# listing <pool state> <leaf row> [foreign]: a zpool import -d listing of pool lab.
listing() {
  local pstate=$1 row=$2 foreign=${3:-}
  printf '   pool: lab\n     id: 1234567890\n  state: %s\n' "$pstate"
  if [[ -n "$foreign" ]]; then
    printf ' status: The pool was last accessed by another system.\n'
    printf ' action: The pool can be imported using its name or numeric identifier and the '"'"'-f'"'"' flag.\n'
  fi
  printf ' config:\n\n\tlab            %s\n\t  %s\n' "$pstate" "$row"
}

no_import() {
  run ! grep -E '^zpool import (-N|-f)' "$SHIM_LOG"
}

@test "is executable, env shebang, set -euo pipefail, run() logger, shellcheck clean, allowlisted in both lists" {
  [ -x "$SCRIPT" ]
  [ "$(head -1 "$SCRIPT")" = "#!/usr/bin/env bash" ]
  grep -q '^set -euo pipefail' "$SCRIPT"
  grep -q '^run() {' "$SCRIPT"
  shellcheck -S warning "$SCRIPT"
  local ctrl="$BATS_TEST_DIRNAME/../../nix/modules/hps-ctrl-exec.nix"
  [ "$(grep -c '^      storage-pool-adopt\.source = mkScript "storage-pool-adopt" (scriptsDir + "/storage-pool-adopt");' "$ctrl")" -eq 1 ]
  [ "$(grep -c '^      storage-pool-adopt\.options\.profile = "node";' "$ctrl")" -eq 1 ]
  run ! grep -q '^      storage-pool-adopt\.options\.input' "$ctrl"
  [ "$(grep -c '^storage-pool-adopt profile=node$' "$BATS_TEST_DIRNAME/../../node-manager/bundle/allowlist")" -eq 1 ]
}

@test "the forced read-write import is here once; the other forced imports stay destroy's and inspect's; storage-pool-import has none" {
  grep -v '^[[:space:]]*#' "$SCRIPT" > "$TEST_DIR/code-only"
  [ "$(grep -c '^  run zpool import -f' "$TEST_DIR/code-only")" -eq 1 ]
  [ "$(grep -c 'zpool import .*-f' "$TEST_DIR/code-only")" -eq 2 ]    # the run and the test of ZFS's own words
  run ! grep -E 'zpool import .*-m|zpool import .* -N .*-f' "$TEST_DIR/code-only"
  run bash -c 'grep -rlE "zpool import (-[A-Za-z]+ )*-f|import -f" "$1" | LC_ALL=C sort' _ "$S"
  [ "$status" -eq 0 ]
  [ "$output" = "$S/storage-pool-adopt
$S/storage-pool-destroy
$S/storage-pool-inspect" ]
  run ! grep -E 'import .*-f' "$S/storage-pool-import"
}

@test "usage: no pool, two pools and unknown options exit 2; a bad name exits 3; nothing runs" {
  run bash "$SCRIPT"
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" lab other
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" lab --force
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" 'Lab;x' --force-foreign
  [ "$status" -eq 3 ]
  [ ! -s "$SHIM_LOG" ]
}

@test "a pool imported here already is a refusal, said on stdout, nothing imported" {
  touch "$STATE/pool-imported"
  run --separate-stderr bash "$SCRIPT" lab --force-foreign
  [ "$status" -eq 3 ]
  [[ "$output" == *"POOL-ADOPT lab already-imported-here"* ]]
  no_import
}

@test "a pool that is not listed is a refusal and the listing is shown" {
  : > "$STATE/import-listing"
  run bash "$SCRIPT" lab --force-foreign
  [ "$status" -eq 3 ]
  [[ "$output" == *"not importable"* ]]
  no_import
}

@test "a pool that is not ONLINE, or has a missing, unavailable or faulted device, is refused whatever the flag" {
  local row
  for row in "$DISK-part1 UNAVAIL  cannot open" "$DISK-part1 FAULTED  too many errors" "$DISK-part1 OFFLINE" "$DISK-part1 REMOVED" "$DISK-part1 MISSING"; do
    listing ONLINE "$row" foreign > "$STATE/import-listing"
    : > "$SHIM_LOG"
    run bash "$SCRIPT" lab --force-foreign
    [ "$status" -eq 3 ]
    [[ "$output" == *"missing or faulted"* ]]
    no_import
  done
  for row in DEGRADED FAULTED UNAVAIL; do
    listing "$row" "$DISK-part1 ONLINE" foreign > "$STATE/import-listing"
    : > "$SHIM_LOG"
    run bash "$SCRIPT" lab --force-foreign
    [ "$status" -eq 3 ]
    [[ "$output" == *"not ONLINE"* ]]
    no_import
  done
  { listing ONLINE "$DISK-part1 ONLINE" foreign; echo ' status: One or more devices are missing from the system.'; } > "$STATE/import-listing"
  : > "$SHIM_LOG"
  run bash "$SCRIPT" lab --force-foreign
  [ "$status" -eq 3 ]
  no_import
}

@test "the listing is reported: state and the host that last had the pool, where it shows" {
  run --separate-stderr bash "$SCRIPT" lab
  [ "$status" -eq 3 ]
  [[ "$output" == *"POOL-ADOPT lab listed state=ONLINE last-host-name=unknown last-host-id=unknown"* ]]
  { listing ONLINE "$DISK-part1 ONLINE" foreign; echo '  hostid=0badcafe hostname=sch-001'; } > "$STATE/import-listing"
  run --separate-stderr bash "$SCRIPT" lab
  [[ "$output" == *"last-host-name=sch-001 last-host-id=0badcafe"* ]]
}

@test "the plain import comes first and is all that runs when ZFS does not ask for force, with the flag too" {
  rm -f "$STATE/needs-force"
  run --separate-stderr bash "$SCRIPT" lab --force-foreign
  [ "$status" -eq 0 ]
  [[ "$output" == *"POOL-ADOPT lab imported plain zfs-asked-force=no"* ]]
  grep -qx 'zpool import -N -d /dev/disk/by-id lab' "$SHIM_LOG"
  run ! grep -E 'import -f| -m ' "$SHIM_LOG"
  [ -e "$STATE/pool-imported" ]
}

@test "without --force-foreign a refusal for force is reported and nothing is imported" {
  run --separate-stderr bash "$SCRIPT" lab
  [ "$status" -eq 3 ]
  [[ "$output" == *"POOL-ADOPT lab force-needed zfs-asked-force=yes last-host-name=sch-001 last-host-id=0badcafe"* ]]
  grep -qx 'zpool import -N -d /dev/disk/by-id lab' "$SHIM_LOG"
  run ! grep -E 'import -f' "$SHIM_LOG"
  [ ! -e "$STATE/pool-imported" ]
}

@test "with --force-foreign, and only after the listing and the plain attempt, the one forced import runs" {
  run --separate-stderr bash "$SCRIPT" lab --force-foreign
  [ "$status" -eq 0 ]
  [[ "$output" == *"POOL-ADOPT lab imported forced zfs-asked-force=yes last-host-name=sch-001 last-host-id=0badcafe"* ]]
  [ "$(grep -c '^zpool import -f' "$SHIM_LOG")" -eq 1 ]
  grep -qx 'zpool import -f -N -d /dev/disk/by-id lab' "$SHIM_LOG"
  [ "$(grep -n '^zpool import -d /dev/disk/by-id$' "$SHIM_LOG" | cut -d: -f1)" -lt "$(grep -n '^zpool import -N -d' "$SHIM_LOG" | cut -d: -f1)" ]
  [ "$(grep -n '^zpool import -N -d' "$SHIM_LOG" | cut -d: -f1)" -lt "$(grep -n '^zpool import -f' "$SHIM_LOG" | cut -d: -f1)" ]
  [ -e "$STATE/pool-imported" ]
}

@test "a plain import that fails for another reason is a failure and never forced" {
  rm -f "$STATE/needs-force"
  touch "$STATE/import-broken"
  run --separate-stderr bash "$SCRIPT" lab --force-foreign
  [ "$status" -eq 1 ]
  [[ "$output" == *"failed zfs-asked-force=no"* ]]
  run ! grep -E 'import -f' "$SHIM_LOG"
}

@test "the pool is never mounted and a missing log is never discarded" {
  run bash "$SCRIPT" lab --force-foreign
  [ "$status" -eq 0 ]
  run ! grep -E 'zfs mount| -m |zpool create|zpool destroy|wipefs|labelclear' "$SHIM_LOG"
  [ "$(grep -c '^zpool import -[fN]' "$SHIM_LOG")" -ge 1 ]
  run ! grep -E '^zpool import -f -d|^zpool import -d /dev/disk/by-id [a-z]' "$SHIM_LOG"
}
