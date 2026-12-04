#!/usr/bin/env bats
#
# Growing a mirrored disk: mirror-grow (md --grow --size=max once both legs are bigger),
# leg-rescan (the initiator sees the grown LUN) and iscsi-lun-size (what the storage host's
# LIO presents). Shims: mdadm, blockdev, iscsiadm, zfs, targetcli (p2_30/p3_10 helpers).
#
# State of the shims, files under $STATE:
#   detail.<mirror>        what mdadm --detail prints (Used Dev Size is rewritten by --grow)
#   examine.<dev>          what mdadm --examine prints for a leg
#   size.<dev>             what blockdev --getsize64 prints for the device
#   lun.<dev>              the size the device reads once its sysfs rescan file holds "1"

bats_require_minimum_version 1.5.0
load p2_30_helpers
load p3_10_helpers

GB=$((1 << 30))

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-480.XXXXXX")"
  export TEST_DIR
  p3_setup
  p2_shim_zfs
  p2_shim_targetcli
  p3_make_local
  p3_make_remote
  export HPS_RESCAN_WAIT=2 HPS_LUN_WAIT=1
  cat > "$TEST_DIR/bin/mdadm" <<'SHIM'
#!/usr/bin/env bash
echo "mdadm $*" >> "$SHIM_LOG"
case "$1" in
  --examine)
    f="$STATE/examine.$(basename "${*: -1}")"
    [[ -e "$f" ]] && { cat "$f"; exit 0; }
    echo "mdadm: No md superblock detected on ${*: -1}." >&2; exit 1 ;;
  --detail)
    n=$(basename "$2")
    [[ -e "$STATE/detail.$n" ]] && { cat "$STATE/detail.$n"; exit 0; }
    echo "mdadm: cannot open $2: No such file or directory" >&2; exit 1 ;;
  --grow)
    # mdadm --grow /dev/md/<n> --size=max
    n=$(basename "$2")
    [[ "${FAKE_GROW_RC:-0}" -ne 0 ]] && exit "$FAKE_GROW_RC"
    to=$(cat "$STATE/grow-to" 2> /dev/null || echo 0)
    sed -i -E "s/^( *Used Dev Size : )[0-9]+/\1$to/" "$STATE/detail.$n"
    [[ -e "$STATE/grow-noop" ]] && sed -i -E "s/^( *Used Dev Size : )[0-9]+/\1$(cat "$STATE/grow-noop")/" "$STATE/detail.$n"
    sed -i -E 's/^( *State : )clean/\1clean, resyncing/' "$STATE/detail.$n"
    exit 0 ;;
esac
exit 0
SHIM
  cat > "$TEST_DIR/bin/blockdev" <<'SHIM'
#!/usr/bin/env bash
echo "blockdev $*" >> "$SHIM_LOG"
dev="${@: -1}"; n="${dev##*/}"
if [[ -e "$STATE/lun.$n" && -s "$HPS_SYS/block/$n/device/rescan" ]]; then cat "$STATE/lun.$n"; exit 0; fi
cat "$STATE/size.$n" 2> /dev/null || exit 1
SHIM
  cat > "$TEST_DIR/bin/iscsiadm" <<'SHIM'
#!/usr/bin/env bash
echo "iscsiadm $*" >> "$SHIM_LOG"
exit "${FAKE_ISCSI_RC:-0}"
SHIM
  chmod +x "$TEST_DIR"/bin/*
  MIRROR=vm1-disk0
  mkdir -p "$HPS_SYS/block/$P3_REM_NAME/device"
  : > "$HPS_SYS/block/$P3_REM_NAME/device/rescan"
}

teardown() {
  rm -rf "$TEST_DIR"
}

# a whole array of two legs: both active sync, State clean, Used Dev Size <kib>
md_whole() {
  local kib=$1 state=${2:-clean}
  {
    echo "           State : $state"
    echo "   Active Devices : 2"
    echo "   Used Dev Size : $kib (x GiB)"
    echo "    Intent Bitmap : Internal"
    echo "       0       8       16        0      active sync   $LOCDEV"
    echo "       1       8       32        1      active sync writemostly   $REMDEV"
  } > "$STATE/detail.$MIRROR"
}

# legs offering <sectors>: mdadm --examine Avail Dev Size, and the device size in bytes
legs_are() {
  local sectors=$1 bytes=$2
  printf '          Magic : a92b4efc\n Avail Dev Size : %s sectors (x GiB)\n' "$sectors" > "$STATE/examine.$(basename "$LOCDEV")"
  printf '          Magic : a92b4efc\n Avail Dev Size : %s sectors (x GiB)\n' "$sectors" > "$STATE/examine.$(basename "$REMDEV")"
  echo "$bytes" > "$STATE/size.$(basename "$LOCDEV")"
  echo "$bytes" > "$STATE/size.$(basename "$REMDEV")"
}

# sectors of a leg of n GiB (less 1 MiB of md metadata): what Avail Dev Size shows
sect() { echo $(($1 * 2097152 - 2048)); }
kib() { echo $(($1 * 1048576 - 1024)); }

@test "the three scripts: executable, env shebang, set -euo pipefail, one run() logger, shellcheck clean" {
  local s
  for s in mirror-grow leg-rescan iscsi-lun-size; do
    [ -x "$S/$s" ]
    [ "$(head -1 "$S/$s")" = "#!/usr/bin/env bash" ]
    grep -q '^set -euo pipefail' "$S/$s"
    grep -q '^run() {' "$S/$s"
    run ! grep -E '^[[:space:]]*(source|\.) ' "$S/$s"
    shellcheck -S warning "$S/$s"
  done
}

@test "--probe prints one PROBE line and exits 0 without touching anything" {
  run bash "$S/mirror-grow" --probe
  [ "$status" -eq 0 ]
  [ "$output" = "PROBE mirror-grow 1" ]
  run bash "$S/leg-rescan" --probe
  [ "$output" = "PROBE leg-rescan 1" ]
  run bash "$S/iscsi-lun-size" --probe
  [ "$output" = "PROBE iscsi-lun-size 1" ]
  [ ! -s "$SHIM_LOG" ]
}

@test "usage errors exit 2" {
  run bash "$S/mirror-grow"
  [ "$status" -eq 2 ]
  run bash "$S/mirror-grow" "$MIRROR" --leg "$P3_LOC_SPEC"
  [ "$status" -eq 2 ]
  run bash "$S/mirror-grow" "$MIRROR" --leg "$P3_LOC_SPEC" --leg "$P3_REM_SPEC" --size 3g
  [ "$status" -eq 2 ]
  run bash "$S/mirror-grow" "$MIRROR" --leg "$P3_LOC_SPEC" --leg "$P3_REM_SPEC" --bogus
  [ "$status" -eq 2 ]
  run bash "$S/mirror-grow" "$MIRROR" --probe
  [ "$status" -eq 2 ]
  run bash "$S/leg-rescan"
  [ "$status" -eq 2 ]
  run bash "$S/leg-rescan" "$P3_REM_SPEC" --size
  [ "$status" -eq 2 ]
  run bash "$S/leg-rescan" "$P3_REM_SPEC" --size 3x
  [ "$status" -eq 2 ]
  run bash "$S/iscsi-lun-size" lab/enc/vm/x
  [ "$status" -eq 2 ]
  run bash "$S/iscsi-lun-size" lab/enc/vm/x --iqn iqn.2026-01.hps.example:x --size 3
  [ "$status" -eq 2 ]
}

@test "bad names and specs are refused (3) before any command" {
  run bash "$S/mirror-grow" 'bad name' --leg "$P3_LOC_SPEC" --leg "$P3_REM_SPEC"
  [ "$status" -eq 3 ]
  run bash "$S/mirror-grow" "$MIRROR" --leg "$P3_LOC_SPEC" --leg "$P3_LOC_SPEC"
  [ "$status" -eq 3 ]
  run bash "$S/mirror-grow" "$MIRROR" --leg "$P3_LOC_SPEC" --leg 'nfs:x'
  [ "$status" -eq 3 ]
  run bash "$S/leg-rescan" 'nfs:x'
  [ "$status" -eq 3 ]
  run bash "$S/leg-rescan" 'iscsi:999.1.1.1:iqn.2026-01.x.y:z'
  [ "$status" -eq 3 ]
  run bash "$S/iscsi-lun-size" lab/t0 --iqn iqn.2026-01.hps.example:x
  [ "$status" -eq 3 ]
  run bash "$S/iscsi-lun-size" lab/enc/vm/x --iqn 'iqn.bad'
  [ "$status" -eq 3 ]
  [ ! -s "$SHIM_LOG" ]
}

# ---- mirror-grow -------------------------------------------------------------------

@test "mirror-grow: both legs bigger, the array whole: mdadm --grow --size=max, last line says grown and resyncing" {
  md_whole "$(kib 2)"
  legs_are "$(sect 3)" $((3 * GB))
  echo "$(kib 3)" > "$STATE/grow-to"
  run --separate-stderr bash "$S/mirror-grow" "$MIRROR" --leg "$P3_LOC_SPEC" --leg "$P3_REM_SPEC" --size 3G
  [ "$status" -eq 0 ]
  grep -qxF "mdadm --grow /dev/md/$MIRROR --size=max" "$SHIM_LOG"
  [ "${lines[-1]}" = "MIRROR-GROW $MIRROR used_kib=$(kib 3) was_kib=$(kib 2) grown=yes resync=yes" ]
  [[ "$stderr" == *"+ mdadm --grow /dev/md/$MIRROR --size=max"* ]]
}

@test "mirror-grow: never removes or adds the bitmap, never stops the array, never fails or removes a leg" {
  md_whole "$(kib 2)"
  legs_are "$(sect 3)" $((3 * GB))
  echo "$(kib 3)" > "$STATE/grow-to"
  bash "$S/mirror-grow" "$MIRROR" --leg "$P3_LOC_SPEC" --leg "$P3_REM_SPEC" --size 3G > /dev/null 2>&1
  run ! grep -E -- '--bitmap|--stop|--fail|--remove|--add|--re-add|--force|--assemble|--create|--zero-superblock|--update' "$SHIM_LOG"
  [ "$(grep -c -- '--grow' "$SHIM_LOG")" -eq 1 ]
}

@test "mirror-grow: one leg not yet bigger is refused (3), nothing grown (the array keeps the smaller size)" {
  md_whole "$(kib 2)"
  legs_are "$(sect 3)" $((3 * GB))
  echo $((2 * GB)) > "$STATE/size.$(basename "$REMDEV")"
  run --separate-stderr bash "$S/mirror-grow" "$MIRROR" --leg "$P3_LOC_SPEC" --leg "$P3_REM_SPEC" --size 3G
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"has not grown yet"* ]]
  run ! grep -q -- '--grow' "$SHIM_LOG"
}

@test "mirror-grow: a degraded array, a leg out of the array, a rebuilding leg are refused (3) with the reason; nothing grown" {
  legs_are "$(sect 3)" $((3 * GB))
  md_whole "$(kib 2)" "clean, degraded"
  run --separate-stderr bash "$S/mirror-grow" "$MIRROR" --leg "$P3_LOC_SPEC" --leg "$P3_REM_SPEC" --size 3G
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"is degraded"* ]]
  md_whole "$(kib 2)"
  sed -i "s#active sync writemostly   $REMDEV#faulty   $REMDEV#" "$STATE/detail.$MIRROR"
  run --separate-stderr bash "$S/mirror-grow" "$MIRROR" --leg "$P3_LOC_SPEC" --leg "$P3_REM_SPEC" --size 3G
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"not an active in-sync member"* ]]
  md_whole "$(kib 2)"
  sed -i "s#active sync writemostly   $REMDEV#spare rebuilding   $REMDEV#" "$STATE/detail.$MIRROR"
  run --separate-stderr bash "$S/mirror-grow" "$MIRROR" --leg "$P3_LOC_SPEC" --leg "$P3_REM_SPEC" --size 3G
  [ "$status" -eq 3 ]
  md_whole "$(kib 2)"
  sed -i "/$P3_REM_NAME/d" "$STATE/detail.$MIRROR"
  run --separate-stderr bash "$S/mirror-grow" "$MIRROR" --leg "$P3_LOC_SPEC" --leg "$P3_REM_SPEC" --size 3G
  [ "$status" -eq 3 ]
  run ! grep -q -- '--grow' "$SHIM_LOG"
}

@test "mirror-grow: a resync running while the legs are bigger is refused (3); at the legs' size it is fine" {
  legs_are "$(sect 3)" $((3 * GB))
  md_whole "$(kib 2)" "clean, resyncing"
  run --separate-stderr bash "$S/mirror-grow" "$MIRROR" --leg "$P3_LOC_SPEC" --leg "$P3_REM_SPEC" --size 3G
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"is resyncing"* ]]
  run ! grep -q -- '--grow' "$SHIM_LOG"
  # the resync of the grow itself: the array is at the legs' size, so a second run is a no-op, not a refusal
  md_whole "$(kib 3)" "clean, resyncing"
  printf ' Resync Status : 40%% complete\n' >> "$STATE/detail.$MIRROR"
  run --separate-stderr bash "$S/mirror-grow" "$MIRROR" --leg "$P3_LOC_SPEC" --leg "$P3_REM_SPEC" --size 3G
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "MIRROR-GROW $MIRROR used_kib=$(kib 3) was_kib=$(kib 3) grown=no resync=yes" ]
  run ! grep -q -- '--grow' "$SHIM_LOG"
}

@test "mirror-grow: sysfs sync_action other than idle counts as a resync" {
  legs_are "$(sect 3)" $((3 * GB))
  md_whole "$(kib 2)"
  mkdir -p "$HPS_DEV/md" "$HPS_SYS/block/md127/md"
  touch "$HPS_DEV/md127"
  ln -s ../md127 "$HPS_DEV/md/$MIRROR"
  echo resync > "$HPS_SYS/block/md127/md/sync_action"
  run --separate-stderr bash "$S/mirror-grow" "$MIRROR" --leg "$P3_LOC_SPEC" --leg "$P3_REM_SPEC" --size 3G
  [ "$status" -eq 3 ]
  echo idle > "$HPS_SYS/block/md127/md/sync_action"
  echo "$(kib 3)" > "$STATE/grow-to"
  run --separate-stderr bash "$S/mirror-grow" "$MIRROR" --leg "$P3_LOC_SPEC" --leg "$P3_REM_SPEC" --size 3G
  [ "$status" -eq 0 ]
}

@test "mirror-grow: an array that is not assembled is refused (3)" {
  legs_are "$(sect 3)" $((3 * GB))
  run --separate-stderr bash "$S/mirror-grow" "$MIRROR" --leg "$P3_LOC_SPEC" --leg "$P3_REM_SPEC" --size 3G
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"is not assembled"* ]]
}

@test "mirror-grow: run again at the new size changes nothing (idempotent), also with no --size" {
  md_whole "$(kib 3)"
  legs_are "$(sect 3)" $((3 * GB))
  run --separate-stderr bash "$S/mirror-grow" "$MIRROR" --leg "$P3_LOC_SPEC" --leg "$P3_REM_SPEC" --size 3G
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "MIRROR-GROW $MIRROR used_kib=$(kib 3) was_kib=$(kib 3) grown=no resync=no" ]
  run --separate-stderr bash "$S/mirror-grow" "$MIRROR" --leg "$P3_LOC_SPEC" --leg "$P3_REM_SPEC"
  [ "$status" -eq 0 ]
  run ! grep -q -- '--grow' "$SHIM_LOG"
}

@test "mirror-grow: --size larger than the legs is refused even when the array is at the legs' size (no claim of a size the legs lack)" {
  md_whole "$(kib 2)"
  legs_are "$(sect 2)" $((2 * GB))
  run --separate-stderr bash "$S/mirror-grow" "$MIRROR" --leg "$P3_LOC_SPEC" --leg "$P3_REM_SPEC" --size 3G
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"has not grown yet"* ]]
}

@test "mirror-grow --check: read-only; says need=yes or no; refuses what a grow would refuse" {
  md_whole "$(kib 2)"
  legs_are "$(sect 3)" $((3 * GB))
  run --separate-stderr bash "$S/mirror-grow" "$MIRROR" --leg "$P3_LOC_SPEC" --leg "$P3_REM_SPEC" --check
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "MIRROR-GROW-CHECK $MIRROR used_kib=$(kib 2) avail_kib=$(kib 3) need=yes intend=yes" ]
  # the legs are not grown yet: --check does not insist on a size
  legs_are "$(sect 2)" $((2 * GB))
  run --separate-stderr bash "$S/mirror-grow" "$MIRROR" --leg "$P3_LOC_SPEC" --leg "$P3_REM_SPEC" --check
  [ "${lines[-1]}" = "MIRROR-GROW-CHECK $MIRROR used_kib=$(kib 2) avail_kib=$(kib 2) need=no intend=no" ]
  legs_are "$(sect 3)" $((3 * GB))
  md_whole "$(kib 2)" "clean, degraded"
  run --separate-stderr bash "$S/mirror-grow" "$MIRROR" --leg "$P3_LOC_SPEC" --leg "$P3_REM_SPEC" --check
  [ "$status" -eq 3 ]
  run ! grep -q -- '--grow' "$SHIM_LOG"
}

@test "mirror-grow --check --size: the grow is intended before the legs have grown, so a degraded or resyncing mirror is refused at once" {
  legs_are "$(sect 2)" $((2 * GB))
  md_whole "$(kib 2)" "clean, degraded"
  run --separate-stderr bash "$S/mirror-grow" "$MIRROR" --leg "$P3_LOC_SPEC" --leg "$P3_REM_SPEC" --size 3G --check
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"is degraded"* ]]
  md_whole "$(kib 2)" "clean, resyncing"
  run --separate-stderr bash "$S/mirror-grow" "$MIRROR" --leg "$P3_LOC_SPEC" --leg "$P3_REM_SPEC" --size 3G --check
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"is resyncing"* ]]
  md_whole "$(kib 2)"
  run --separate-stderr bash "$S/mirror-grow" "$MIRROR" --leg "$P3_LOC_SPEC" --leg "$P3_REM_SPEC" --size 3G --check
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "MIRROR-GROW-CHECK $MIRROR used_kib=$(kib 2) avail_kib=$(kib 2) need=no intend=yes" ]
  # the grow is done and resyncing: --check passes (the resync of the grow is normal)
  md_whole "$(kib 3)" "clean, resyncing"
  run --separate-stderr bash "$S/mirror-grow" "$MIRROR" --leg "$P3_LOC_SPEC" --leg "$P3_REM_SPEC" --size 3G --check
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "MIRROR-GROW-CHECK $MIRROR used_kib=$(kib 3) avail_kib=$(kib 2) need=no intend=no" ]
  run ! grep -q -- '--grow' "$SHIM_LOG"
}

@test "mirror-grow: mdadm --grow failing exits 1; an array that did not change is a failure (1) too" {
  md_whole "$(kib 2)"
  legs_are "$(sect 3)" $((3 * GB))
  FAKE_GROW_RC=1 run --separate-stderr bash "$S/mirror-grow" "$MIRROR" --leg "$P3_LOC_SPEC" --leg "$P3_REM_SPEC" --size 3G
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"keeps its size"* ]]
  echo "$(kib 2)" > "$STATE/grow-to"
  run --separate-stderr bash "$S/mirror-grow" "$MIRROR" --leg "$P3_LOC_SPEC" --leg "$P3_REM_SPEC" --size 3G
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"still uses"* ]]
}

@test "mirror-grow: a leg with no superblock is refused (3)" {
  md_whole "$(kib 2)"
  legs_are "$(sect 3)" $((3 * GB))
  rm "$STATE/examine.$(basename "$REMDEV")"
  run bash "$S/mirror-grow" "$MIRROR" --leg "$P3_LOC_SPEC" --leg "$P3_REM_SPEC" --size 3G
  [ "$status" -eq 3 ]
}

# ---- leg-rescan --------------------------------------------------------------------

@test "leg-rescan: the iSCSI leg is rescanned (iscsiadm node --rescan and the device's sysfs rescan) and the new size is read" {
  echo $((2 * GB)) > "$STATE/size.$P3_REM_NAME"
  echo $((3 * GB)) > "$STATE/lun.$P3_REM_NAME"
  run --separate-stderr bash "$S/leg-rescan" "$P3_REM_SPEC" --size 3G
  [ "$status" -eq 0 ]
  grep -qxF "iscsiadm -m node -T iqn.2026-01.hps.example:vm1-disk0 -p 10.99.1.2 --rescan" "$SHIM_LOG"
  [ "$(cat "$HPS_SYS/block/$P3_REM_NAME/device/rescan")" = "1" ]
  [ "${lines[-1]}" = "LEG-RESCAN $P3_REM_SPEC dev=$REMDEV bytes=$((3 * GB)) was=$((2 * GB))" ]
  # a rescan never logs in, out, discovers or deletes a record
  run ! grep -E -- '--login|--logout|discovery|-o delete|-o update' "$SHIM_LOG"
}

@test "leg-rescan: a LUN that still reads the old size after the wait is refused (3)" {
  echo $((2 * GB)) > "$STATE/size.$P3_REM_NAME"
  run --separate-stderr bash "$S/leg-rescan" "$P3_REM_SPEC" --size 3G
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"does not present the new size yet"* ]]
  [ "$(grep -c -- '--rescan' "$SHIM_LOG")" -ge 2 ]
}

@test "leg-rescan: no session (device absent) is refused (3) and nothing is logged in" {
  rm "$REMDEV"
  run --separate-stderr bash "$S/leg-rescan" "$P3_REM_SPEC" --size 3G
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"no session"* ]]
  run ! grep -q iscsiadm "$SHIM_LOG"
}

@test "leg-rescan: without --size it only rescans; a failing iscsiadm rescan is not fatal when the device rescan works" {
  echo $((2 * GB)) > "$STATE/size.$P3_REM_NAME"
  FAKE_ISCSI_RC=7 run --separate-stderr bash "$S/leg-rescan" "$P3_REM_SPEC"
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"iscsiadm --rescan"* ]]
  [ "${lines[-1]}" = "LEG-RESCAN $P3_REM_SPEC dev=$REMDEV bytes=$((2 * GB)) was=$((2 * GB))" ]
}

@test "leg-rescan: a local leg needs no rescan: no iscsiadm call, size read and checked" {
  echo $((3 * GB)) > "$STATE/size.$(basename "$LOCDEV")"
  run --separate-stderr bash "$S/leg-rescan" "$P3_LOC_SPEC" --size 3G
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "LEG-RESCAN $P3_LOC_SPEC dev=$LOCDEV bytes=$((3 * GB)) was=$((3 * GB))" ]
  run ! grep -q iscsiadm "$SHIM_LOG"
  echo $((2 * GB)) > "$STATE/size.$(basename "$LOCDEV")"
  run bash "$S/leg-rescan" "$P3_LOC_SPEC" --size 3G
  [ "$status" -eq 3 ]
}

# ---- iscsi-lun-size ----------------------------------------------------------------

IQN="iqn.2026-01.hps.example:vm1-disk0"
ZV="lab/enc/vm/vm1-disk0"

lun_exported() {
  echo "$ZV" >> "$STATE/zvols"
  echo "  o- lab_enc_vm_vm1-disk0 ...... [/dev/zvol/$ZV (3.0GiB) write-thru activated]" > "$STATE/ls/_backstores_block"
  mkdir -p "$STATE/ls"
  echo "  o- lun0 ...... [block/lab_enc_vm_vm1-disk0 (/dev/zvol/$ZV) (default_tg_pt_gp)]" > "$STATE/ls/_iscsi_${IQN}_tpg1_luns"
  echo $((3 * GB)) > "$STATE/size.vm1-disk0"
}

@test "iscsi-lun-size: an exported zvol grown to 3G: LUN-SIZE line with the device bytes, volsize and targetcli's text; read-only" {
  lun_exported
  run --separate-stderr bash "$S/iscsi-lun-size" "$ZV" --iqn "$IQN" --size 3G
  [ "$status" -eq 0 ]
  [[ "${lines[-1]}" == "LUN-SIZE $ZV iqn=$IQN backstore=lab_enc_vm_vm1-disk0 bytes=$((3 * GB)) volsize="* ]]
  [[ "${lines[-1]}" == *"lio=3.0GiB" ]]
  run ! grep -E 'targetcli (/backstores|/iscsi).* (create|delete)|saveconfig|zfs (set|create)' "$SHIM_LOG"
}

@test "iscsi-lun-size: the zvol not yet grown on the host (device smaller than --size) is refused (3) after the wait" {
  lun_exported
  echo $((2 * GB)) > "$STATE/size.vm1-disk0"
  run --separate-stderr bash "$S/iscsi-lun-size" "$ZV" --iqn "$IQN" --size 3G
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"has not grown on this host"* ]]
}

@test "iscsi-lun-size: not exported (no backstore, no LUN under that iqn) and not a zvol are refused (3)" {
  echo "$ZV" >> "$STATE/zvols"
  run --separate-stderr bash "$S/iscsi-lun-size" "$ZV" --iqn "$IQN"
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"it is not exported"* ]]
  lun_exported
  rm "$STATE/ls/_iscsi_${IQN}_tpg1_luns"
  run --separate-stderr bash "$S/iscsi-lun-size" "$ZV" --iqn "$IQN"
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"has no LUN"* ]]
  run bash "$S/iscsi-lun-size" lab/enc/vm/other --iqn "$IQN"
  [ "$status" -eq 3 ]
  echo "lab/enc/ds" >> "$STATE/datasets"
  run bash "$S/iscsi-lun-size" lab/enc/ds --iqn "$IQN"
  [ "$status" -eq 3 ]
}

@test "wiring: allowlisted once each under profile node (nix module and bundle allowlist), no raw input, no --force, no literal address" {
  local s nix="$S/../../../nix/modules/hps-ctrl-exec.nix" al="$S/../../bundle/allowlist"
  for s in mirror-grow leg-rescan iscsi-lun-size; do
    [ "$(grep -cF "$s.source = mkScript \"$s\" (scriptsDir + \"/$s\");" "$nix")" -eq 1 ]
    [ "$(grep -cF "$s.options.profile = \"node\";" "$nix")" -eq 1 ]
    run ! grep -qF "$s.options.input" "$nix"
    [ "$(grep -cE "^$s( |$)" "$al")" -eq 1 ]
    run ! bash -c "grep -v '^[[:space:]]*#' '$S/$s' | grep -E -- '--force'"
    run ! grep -nE '(^|[^0-9.])(1[0-9]{2}|2[0-4][0-9]|[0-9]{1,2})\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}([^0-9]|$)' "$S/$s"
    run ! grep -nE -- '--approval-file|--declaration-file|hmac|password|PRIVATE KEY' "$S/$s"
  done
  [ "$(grep -cE '^(mirror-grow|leg-rescan|iscsi-lun-size|vm-disk-resize)( |$)' "$al")" -eq 4 ]
}

@test "a grow never opens an issue: the monitor's events for the resync it starts (RebuildStarted, progress) write nothing, and its end only resolves" {
  local EV="$S/../boot/hps-md-event.sh" e
  export HPS_DEV="$TEST_DIR/dev" HPS_SYS="$TEST_DIR/sys" HPS_HOSTNAME_FILE="$TEST_DIR/hostname"
  echo "cnh-001.lab.example" > "$HPS_HOSTNAME_FILE"
  mkdir -p "$HPS_DEV/md" "$HPS_SYS/block/md127/md"
  : > "$HPS_DEV/md127"
  ln -s ../md127 "$HPS_DEV/md/vm1-disk0"
  echo 0 > "$HPS_SYS/block/md127/md/degraded"
  printf '#!/usr/bin/env bash\necho "logger $*" >> "$SHIM_LOG"\n' > "$TEST_DIR/bin/logger"
  printf '#!/usr/bin/env bash\necho "mdadm $*" >> "$SHIM_LOG"\nexit 1\n' > "$TEST_DIR/bin/mdadm"
  chmod +x "$TEST_DIR/bin/logger" "$TEST_DIR/bin/mdadm"
  for e in RebuildStarted Rebuild20 Rebuild40 Rebuild60 Rebuild80 NewArray; do
    run bash "$EV" "$e" /dev/md/vm1-disk0
    [ "$status" -eq 0 ]
  done
  run ! grep '^logger' "$SHIM_LOG"
  run bash "$EV" RebuildFinished /dev/md/vm1-disk0
  [ "$status" -eq 0 ]
  run ! grep -E 'HPS-ISSUE open' "$SHIM_LOG"
}

# ---- the lab proof of 3 December 2026 (G1, G5, G6): the superblock's size is stale, the legs are not --------------------

# the md sysfs tree of the array: /dev/md/<mirror> -> md127, and a size file for each leg's member directory
md_sysfs() {
  local dev
  mkdir -p "$HPS_DEV/md" "$HPS_SYS/block/md127/md"
  touch "$HPS_DEV/md127"
  ln -sf ../md127 "$HPS_DEV/md/$MIRROR"
  echo idle > "$HPS_SYS/block/md127/md/sync_action"
  for dev in "$LOCDEV" "$REMDEV"; do
    mkdir -p "$HPS_SYS/block/md127/md/dev-$(basename "$(readlink -f "$dev")")"
    echo 2094080 > "$HPS_SYS/block/md127/md/dev-$(basename "$(readlink -f "$dev")")/size"
  done
}

@test "mirror-grow: both legs read 3G, the superblock still says 2G (Avail Dev Size stale): the grow is tried, members refreshed, grown=yes" {
  md_whole "$(kib 2)"
  legs_are "$(sect 2)" $((3 * GB))
  md_sysfs
  echo "$(kib 3)" > "$STATE/grow-to"
  run --separate-stderr bash "$S/mirror-grow" "$MIRROR" --leg "$P3_LOC_SPEC" --leg "$P3_REM_SPEC" --size 3G
  [ "$status" -eq 0 ]
  grep -qxF "mdadm --grow /dev/md/$MIRROR --size=max" "$SHIM_LOG"
  [ "${lines[-1]}" = "MIRROR-GROW $MIRROR used_kib=$(kib 3) was_kib=$(kib 2) grown=yes resync=yes" ]
  [ "$(cat "$HPS_SYS/block/md127/md/dev-$(basename "$(readlink -f "$LOCDEV")")/size")" = 0 ]
  [ "$(cat "$HPS_SYS/block/md127/md/dev-$(basename "$(readlink -f "$REMDEV")")/size")" = 0 ]
  [[ "$stderr" == *"+ echo 0 > "* ]]
}

@test "mirror-grow: the same stale superblock, no --size: the devices' size alone says the array is short, and it is grown" {
  md_whole "$(kib 2)"
  legs_are "$(sect 2)" $((3 * GB))
  md_sysfs
  echo "$(kib 3)" > "$STATE/grow-to"
  run --separate-stderr bash "$S/mirror-grow" "$MIRROR" --leg "$P3_LOC_SPEC" --leg "$P3_REM_SPEC"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "MIRROR-GROW $MIRROR used_kib=$(kib 3) was_kib=$(kib 2) grown=yes resync=yes" ]
}

@test "mirror-grow: the array stays at 2G after the grow and the second try: exit 1, last line MIRROR-GROW-FAILED, never grown=no exit 0" {
  md_whole "$(kib 2)"
  legs_are "$(sect 2)" $((3 * GB))
  md_sysfs
  echo "$(kib 2)" > "$STATE/grow-to"
  run --separate-stderr bash "$S/mirror-grow" "$MIRROR" --leg "$P3_LOC_SPEC" --leg "$P3_REM_SPEC" --size 3G
  [ "$status" -eq 1 ]
  [[ "$stdout" != *"grown=no"* ]]
  [[ "$stderr" == *"MIRROR-GROW-FAILED $MIRROR "* ]]
  last=$(tail -n 1 <<< "$stderr")
  [[ "$last" == "MIRROR-GROW-FAILED $MIRROR "* ]]
  [[ "$last" == *"still uses"* ]]
  # the explicit second try: the member's size file holds a KiB figure (the device's), and mdadm --grow ran twice
  [ "$(grep -c -- '--grow' "$SHIM_LOG")" -eq 2 ]
  [ "$(cat "$HPS_SYS/block/md127/md/dev-$(basename "$(readlink -f "$LOCDEV")")/size")" = $((3 * GB / 1024)) ]
}

@test "mirror-grow: an array that grew, but not to the size asked, is a failure (1), not grown=yes" {
  md_whole "$(kib 2)"
  legs_are "$(sect 2)" $((3 * GB))
  md_sysfs
  echo $(($(kib 2) + 524288)) > "$STATE/grow-to"
  run --separate-stderr bash "$S/mirror-grow" "$MIRROR" --leg "$P3_LOC_SPEC" --leg "$P3_REM_SPEC" --size 3G
  [ "$status" -eq 1 ]
  last=$(tail -n 1 <<< "$stderr")
  [[ "$last" == "MIRROR-GROW-FAILED $MIRROR "* ]]
  [[ "$last" == *"not the 3G asked"* ]]
}

@test "mirror-grow: mdadm --grow failing prints the marked failure line last" {
  md_whole "$(kib 2)"
  legs_are "$(sect 3)" $((3 * GB))
  FAKE_GROW_RC=1 run --separate-stderr bash "$S/mirror-grow" "$MIRROR" --leg "$P3_LOC_SPEC" --leg "$P3_REM_SPEC" --size 3G
  [ "$status" -eq 1 ]
  last=$(tail -n 1 <<< "$stderr")
  [[ "$last" == "MIRROR-GROW-FAILED $MIRROR mdadm --grow --size=max failed"* ]]
}
