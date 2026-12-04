#!/usr/bin/env bats
#
# storage-zvol-snapshot (take, list, destroy of ONE snapshot) and storage-zvol-rollback (roll a zvol back, refusing, as ZFS does, to pass a
# later snapshot unless --destroy-later is given). The zfs shim models snapshots: state files under $STATE, zvols ("<name> <bytes>") and
# snaps ("<dataset>@<name> <used> <referenced> <creation>" in creation order); a rollback past a later snapshot fails without -r.

bats_require_minimum_version 1.5.0
load p2_30_helpers

DS=lab/enc/vm/web-web-vm-root

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-514.XXXXXX")"
  export TEST_DIR
  p2_setup_dirs
  ROOT="${BATS_TEST_DIRNAME}/../.."
  SNAPSH="$S/storage-zvol-snapshot"
  ROLLSH="$S/storage-zvol-rollback"
  echo "$DS $((10 << 30))" > "$STATE/zvols"
  : > "$STATE/snaps"
  echo "disk" > "$STATE/lsblk"
  cat > "$TEST_DIR/bin/zfs" <<'SHIM'
#!/usr/bin/env bash
echo "zfs $*" >> "$SHIM_LOG"
verb=$1
last="${!#}"
snaps_of() { awk -v d="$1" '{ split($1, a, "@"); if (a[1] == d) print }' "$STATE/snaps"; }
case "$verb" in
  list)
    if [[ "$*" == *"-o type"* ]]; then
      awk -v n="$last" '$1 == n { f = 1 } END { exit !f }' "$STATE/zvols" && { echo volume; exit 0; }
      grep -qxF "$last" "$STATE/datasets" 2> /dev/null && { echo filesystem; exit 0; }
      exit 1
    fi
    if [[ "$*" == *"-t snapshot"* && "$last" == *@* ]]; then
      grep -q "^$last " "$STATE/snaps" && { echo "$last"; exit 0; }
      exit 1
    fi
    if [[ "$*" == *"-o name,used,referenced,creation"* ]]; then
      snaps_of "$last" | awk '{ printf "%s\t%s\t%s\t%s\n", $1, $2, $3, $4 }'
      exit 0
    fi
    if [[ "$*" == *"-o name"* ]]; then
      snaps_of "$last" | awk '{ print $1 }'
      exit 0
    fi
    exit 0 ;;
  get)
    awk -v n="$last" '$1 == n { print $2 }' "$STATE/zvols"
    exit 0 ;;
  snapshot)
    [[ "${FAKE_ZFS_SNAP_RC:-0}" -ne 0 ]] && exit "$FAKE_ZFS_SNAP_RC"
    echo "$last 0 0 $(($(wc -l < "$STATE/snaps") + 1000))" >> "$STATE/snaps"
    exit 0 ;;
  destroy)
    grep -v "^$last " "$STATE/snaps" > "$STATE/snaps.new" || true
    mv "$STATE/snaps.new" "$STATE/snaps"
    exit 0 ;;
  rollback)
    rec=0
    [[ "$2" == "-r" ]] && rec=1
    ds=${last%@*}
    later=$(snaps_of "$ds" | awk -v t="$last" 'f { print $1 } $1 == t { f = 1 }')
    if [[ -n "$later" && $rec -eq 0 ]]; then
      echo "cannot rollback to '$last': more recent snapshots or bookmarks exist" >&2
      exit 1
    fi
    for l in $later; do grep -v "^$l " "$STATE/snaps" > "$STATE/snaps.new" || true; mv "$STATE/snaps.new" "$STATE/snaps"; done
    echo "rolled $last" >> "$STATE/rolled"
    exit 0 ;;
esac
exit 0
SHIM
  chmod +x "$TEST_DIR/bin/zfs"
  cat > "$TEST_DIR/bin/lsblk" <<'SHIM'
#!/usr/bin/env bash
cat "$STATE/lsblk"
SHIM
  chmod +x "$TEST_DIR/bin/lsblk"
}

teardown() {
  rm -rf "$TEST_DIR"
}

seed() {
  printf '%s@one 4096 10000 1001\n%s@two 8192 10000 1002\n%s@three 0 10000 1003\n' "$DS" "$DS" "$DS" > "$STATE/snaps"
}

@test "both scripts: executable, env shebang, set -euo pipefail, one run() logger, no sourcing, shellcheck clean" {
  local f
  for f in "$SNAPSH" "$ROLLSH"; do
    [ -x "$f" ]
    [ "$(head -1 "$f")" = "#!/usr/bin/env bash" ]
    grep -q '^set -euo pipefail' "$f"
    grep -q '^run() {' "$f"
    run ! grep -E '^[[:space:]]*(source|\.) ' "$f"
    shellcheck -S warning "$f"
  done
}

@test "both scripts are allowlisted under profile node in the images and in the bundle, once each, taking no raw input" {
  local s
  for s in storage-zvol-snapshot storage-zvol-rollback; do
    [ "$(grep -c "^      $s\.source = mkScript \"$s\" (scriptsDir + \"/$s\");" "$ROOT/nix/modules/hps-ctrl-exec.nix")" -eq 1 ]
    [ "$(grep -c "^      $s\.options\.profile = \"node\";" "$ROOT/nix/modules/hps-ctrl-exec.nix")" -eq 1 ]
    run ! grep -q "^      $s\.options\.input" "$ROOT/nix/modules/hps-ctrl-exec.nix"
    [ "$(grep -c "^$s profile=node\$" "$ROOT/node-manager/bundle/allowlist")" -eq 1 ]
  done
}

@test "neither script names -R, a recursive destroy or a clone" {
  run ! grep -E 'rollback -R|destroy -[rR]|zfs clone|zfs send|zfs receive' "$SNAPSH" "$ROLLSH"
}

@test "take: zfs snapshot of dataset@name, the last line says so" {
  run --separate-stderr bash "$SNAPSH" take "$DS" before-upgrade
  [ "$status" -eq 0 ]
  [ "$output" = "SNAP-TAKEN $DS@before-upgrade" ]
  grep -qxF "zfs snapshot $DS@before-upgrade" "$SHIM_LOG"
  grep -q "^$DS@before-upgrade " "$STATE/snaps"
}

@test "take: an existing snapshot of that name is refused (3), never replaced" {
  seed
  run bash "$SNAPSH" take "$DS" two
  [ "$status" -eq 3 ]
  [[ "$output" == *"exists already"* ]]
  run ! grep -q '^zfs snapshot' "$SHIM_LOG"
}

@test "take: an unknown dataset, a filesystem, a bad name and a bad dataset are refused (3); usage is 2" {
  run bash "$SNAPSH" take lab/enc/vm/nosuch one
  [ "$status" -eq 3 ]
  echo "lab/enc/fs0" > "$STATE/datasets"
  run bash "$SNAPSH" take lab/enc/fs0 one
  [ "$status" -eq 3 ]
  [[ "$output" == *"not a zvol"* ]]
  run bash "$SNAPSH" take "$DS" 'Bad_Name'
  [ "$status" -eq 3 ]
  run bash "$SNAPSH" take 'lab/other/x' one
  [ "$status" -eq 3 ]
  run bash "$SNAPSH" take "$DS"
  [ "$status" -eq 2 ]
  run bash "$SNAPSH" frob "$DS" one
  [ "$status" -eq 2 ]
  run bash "$SNAPSH" take "$DS" one --force
  [ "$status" -eq 2 ]
  run ! grep -q '^zfs snapshot' "$SHIM_LOG"
}

@test "take: a failing zfs snapshot is a failure (1)" {
  FAKE_ZFS_SNAP_RC=1 run bash "$SNAPSH" take "$DS" one
  [ "$status" -eq 1 ]
}

@test "list: one SNAP line per snapshot in creation order, then the SNAPS total with the volsize; read-only" {
  seed
  run --separate-stderr bash "$SNAPSH" list "$DS"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "SNAP one used=4096 referenced=10000 creation=1001" ]
  [ "${lines[1]}" = "SNAP two used=8192 referenced=10000 creation=1002" ]
  [ "${lines[2]}" = "SNAP three used=0 referenced=10000 creation=1003" ]
  [ "${lines[3]}" = "SNAPS $DS count=3 used=12288 volsize=$((10 << 30))" ]
  run ! grep -E '^zfs (snapshot|destroy|rollback|set)' "$SHIM_LOG"
}

@test "list: a zvol with none says count=0" {
  run --separate-stderr bash "$SNAPSH" list "$DS"
  [ "$status" -eq 0 ]
  [ "$output" = "SNAPS $DS count=0 used=0 volsize=$((10 << 30))" ]
}

@test "destroy: only that snapshot goes, never the zvol, never recursively" {
  seed
  run bash "$SNAPSH" destroy "$DS" two
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "SNAP-DESTROYED $DS@two" ]
  grep -qxF "zfs destroy $DS@two" "$SHIM_LOG"
  run ! grep -E '^zfs destroy (-|[^@ ]*$)' "$SHIM_LOG"
  [ "$(wc -l < "$STATE/snaps")" -eq 2 ]
  grep -q "^$DS " "$STATE/zvols"
}

@test "destroy: a snapshot that is not there is nothing to do (0), no destroy" {
  run bash "$SNAPSH" destroy "$DS" nosuch
  [ "$status" -eq 0 ]
  [[ "$output" == *"nothing to do"* ]]
  run ! grep -q '^zfs destroy' "$SHIM_LOG"
}

@test "rollback to the latest snapshot: zfs rollback without -r, the last line says what was destroyed (none)" {
  seed
  run bash "$ROLLSH" "$DS" three
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "ZVOL-ROLLBACK $DS@three destroyed_later=0 volsize=$((10 << 30))" ]
  grep -qxF "zfs rollback $DS@three" "$SHIM_LOG"
  [ "$(wc -l < "$STATE/snaps")" -eq 3 ]
}

@test "rollback past a later snapshot is refused (3), naming them, and nothing is run" {
  seed
  run bash "$ROLLSH" "$DS" one
  [ "$status" -eq 3 ]
  [[ "$output" == *"would destroy the later snapshot(s) two three"* ]]
  [[ "$output" == *"--destroy-later"* ]]
  run ! grep -q '^zfs rollback' "$SHIM_LOG"
  [ "$(wc -l < "$STATE/snaps")" -eq 3 ]
  [ ! -e "$STATE/rolled" ]
}

@test "rollback with --destroy-later: zfs rollback -r, the later ones are gone, the older ones and the one rolled to stay" {
  seed
  run bash "$ROLLSH" "$DS" one --destroy-later
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "ZVOL-ROLLBACK $DS@one destroyed_later=2 volsize=$((10 << 30))" ]
  grep -qxF "zfs rollback -r $DS@one" "$SHIM_LOG"
  [ "$(wc -l < "$STATE/snaps")" -eq 1 ]
  grep -q "^$DS@one " "$STATE/snaps"
  run ! grep -E 'rollback -R' "$SHIM_LOG"
}

@test "rollback: --destroy-later with nothing later does not use -r" {
  seed
  run bash "$ROLLSH" "$DS" three --destroy-later
  [ "$status" -eq 0 ]
  grep -qxF "zfs rollback $DS@three" "$SHIM_LOG"
}

@test "rollback: an unknown snapshot, an unknown zvol and a zvol that is in use are refused (3); usage is 2" {
  seed
  run bash "$ROLLSH" "$DS" nosuch
  [ "$status" -eq 3 ]
  [[ "$output" == *"does not exist"* ]]
  run bash "$ROLLSH" lab/enc/vm/nosuch one
  [ "$status" -eq 3 ]
  printf 'disk\nmd\n' > "$STATE/lsblk"
  run bash "$ROLLSH" "$DS" three
  [ "$status" -eq 3 ]
  [[ "$output" == *"in use (md holder"* ]]
  printf 'disk /mnt/x\n' > "$STATE/lsblk"
  run bash "$ROLLSH" "$DS" three
  [ "$status" -eq 3 ]
  [[ "$output" == *"mounted at /mnt/x"* ]]
  run bash "$ROLLSH" "$DS"
  [ "$status" -eq 2 ]
  run bash "$ROLLSH" "$DS" three --force
  [ "$status" -eq 2 ]
  run ! grep -q '^zfs rollback' "$SHIM_LOG"
}
