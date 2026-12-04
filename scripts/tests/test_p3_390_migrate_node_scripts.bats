#!/usr/bin/env bats
#
# The node scripts of a warm migration (docs/WORKLOADS.md "Migrate a running workload"): iscsi-revoke (remove one initiator
# from a target, never the last), vm-compat (read-only: what the node can say about taking a saved state), vm-state-save and
# vm-state-restore (a guest's memory onto a scratch iSCSI volume and back). Shims: targetcli (stateful), virsh, iscsiadm, mount,
# umount, mkfs.ext4, df, and a leg-resolve stand-in named by HPS_LEG_RESOLVE.

bats_require_minimum_version 1.5.0
load p2_30_helpers

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-390.XXXXXX")"
  export TEST_DIR
  p2_setup_dirs
  p2_shim_targetcli
  export HPS_RUN_DIR="$TEST_DIR/run"
  mkdir -p "$HPS_RUN_DIR"
  IQN=iqn.2026-11.org.example:lab-t0
  OLD=iqn.2026-11.org.example:ca
  NEW=iqn.2026-11.org.example:cb
  LEG="iscsi:10.99.1.20:iqn.2026-11.org.example:lab-web-memstate"
}

teardown() {
  rm -rf "$TEST_DIR"
}

shims_state() {
  cat > "$TEST_DIR/bin/virsh" <<'SHIM'
#!/usr/bin/env bash
echo "virsh $*" >> "$SHIM_LOG"
shift 2
case "$1" in
  domstate) cat "$STATE/domstate.$2" 2> /dev/null || { echo "error: no domain" >&2; exit 1; } ;;
  dominfo) printf 'Name: %s\nUsed memory: %s KiB\n' "$2" "${FAKE_USED_KIB:-1048576}" ;;
  save)
    [[ -n "${FAKE_SAVE_RC:-}" ]] && exit "$FAKE_SAVE_RC"
    echo "shut off" > "$STATE/domstate.$3"
    # libvirtd runs in the host namespace: the file lands on the volume only when the volume is mounted THERE; else on the host's tmpfs,
    # which the executor's namespace (where a mount would hide it) does not show
    if [[ -e "$STATE/mounted_host" ]]; then head -c 4096 /dev/zero > "$4"; else head -c 4096 /dev/zero > "$STATE/leaked.save"; fi ;;
  domuuid) cat "$STATE/uuid.$2" 2> /dev/null || { echo "error: no domain" >&2; exit 1; } ;;
  save-image-dumpxml)
    u=$(sed -n 's/^uuid=//p' "$2" 2> /dev/null | head -n 1)
    printf "<domain type='kvm'>\n  <name>t-vm</name>\n  <uuid>%s</uuid>\n</domain>\n" "$u" ;;
  dumpxml)
    printf "<domain type='kvm'>\n  <name>%s</name>\n  <uuid>%s</uuid>\n  <disk source='/dev/md/%s-root'/>\n</domain>\n" "${@: -1}" "$(cat "$STATE/uuid.${@: -1}")" "${@: -1}" ;;
  undefine)
    # a UEFI guest's undefine fails without --nvram or --keep-nvram (the manual)
    [[ "$*" == *--keep-nvram* || "$*" == *--nvram* ]] || { echo "error: Requested operation is not valid: cannot undefine domain with nvram" >&2; exit 1; }
    rm -f "$STATE/uuid.${@: -1}" ;;
  define)
    [[ -n "${FAKE_DEFINE_RC:-}" && ! -e "$STATE/define_failed_once" ]] && { touch "$STATE/define_failed_once"; echo "error: define failed" >&2; exit "$FAKE_DEFINE_RC"; }
    sed -n 's|.*<uuid>\(.*\)</uuid>.*|\1|p' "$2" > "$STATE/uuid.t-vm" ;;
  restore)
    [[ -n "${FAKE_RESTORE_RC:-}" ]] && { echo "error: ${FAKE_RESTORE_ERR:-Failed to restore domain from $2}" >&2; exit "$FAKE_RESTORE_RC"; }
    [[ -f "$2" ]] || exit 1
    # libvirt restores into the XML of the image; a persistent domain of the same name and another uuid blocks it
    iu=$(sed -n 's/^uuid=//p' "$2" | head -n 1)
    if [[ -n "$iu" && -e "$STATE/uuid.t-vm" && "$(cat "$STATE/uuid.t-vm")" != "$iu" ]]; then
      echo "error: Failed to restore domain from $2" >&2
      echo "error: operation failed: domain 't-vm' already exists with uuid $(cat "$STATE/uuid.t-vm")" >&2
      exit 1
    fi
    echo running > "$STATE/domstate.t-vm" ;;
  resume) echo running > "$STATE/domstate.$2" ;;
esac
SHIM
  cat > "$TEST_DIR/bin/mkfs.ext4" <<'SHIM'
#!/usr/bin/env bash
echo "mkfs.ext4 $*" >> "$SHIM_LOG"
[[ -z "${FAKE_MKFS_RC:-}" ]] || exit "$FAKE_MKFS_RC"
SHIM
  cat > "$TEST_DIR/bin/mount" <<'SHIM'
#!/usr/bin/env bash
echo "mount $*" >> "$SHIM_LOG"
[[ -z "${FAKE_MOUNT_RC:-}" ]] || exit "$FAKE_MOUNT_RC"
echo "${HPS_FAKE_NS:-executor}" >> "$STATE/ns.mount"
[[ -n "${FAKE_MOUNT_INVISIBLE:-}" ]] || touch "$STATE/mounted"
# a mount made in the executor's namespace is not seen by the host's
if [[ "${HPS_FAKE_NS:-executor}" == host && -z "${FAKE_MOUNT_INVISIBLE:-}" ]]; then touch "$STATE/mounted_host"; fi
SHIM
  cat > "$TEST_DIR/bin/umount" <<'SHIM'
#!/usr/bin/env bash
echo "umount $*" >> "$SHIM_LOG"
[[ -z "${FAKE_UMOUNT_RC:-}" ]] || exit "$FAKE_UMOUNT_RC"
echo "${HPS_FAKE_NS:-executor}" >> "$STATE/ns.umount"
rm -f "$STATE/mounted" "$STATE/mounted_host"
SHIM
  cat > "$TEST_DIR/bin/iscsiadm" <<'SHIM'
#!/usr/bin/env bash
echo "iscsiadm $*" >> "$SHIM_LOG"
SHIM
  # systemd-run: the init system's transient unit, i.e. the host's mount namespace (what the node scripts leave the executor by)
  cat > "$TEST_DIR/bin/systemd-run" <<'SHIM'
#!/usr/bin/env bash
echo "systemd-run $*" >> "$SHIM_LOG"
while [[ $# -gt 0 && "$1" != -- ]]; do shift; done
shift
HPS_FAKE_NS=host exec "$@"
SHIM
  cat > "$TEST_DIR/bin/mountpoint" <<'SHIM'
#!/usr/bin/env bash
echo "mountpoint $*" >> "$SHIM_LOG"
[[ "${HPS_FAKE_NS:-executor}" == host ]] || exit 2
[[ -e "$STATE/mounted_host" ]]
SHIM
  cat > "$TEST_DIR/bin/df" <<'SHIM'
#!/usr/bin/env bash
echo "df $*" >> "$SHIM_LOG"
echo "${HPS_FAKE_NS:-executor}" >> "$STATE/ns.df"
printf 'Avail\n%s\n' "${FAKE_AVAIL:-4294967296}"
SHIM
  cat > "$TEST_DIR/bin/leg-resolve" <<'SHIM'
#!/usr/bin/env bash
echo "leg-resolve $*" >> "$SHIM_LOG"
[[ -z "${FAKE_RESOLVE_RC:-}" ]] || exit "$FAKE_RESOLVE_RC"
echo /dev/fake-state
SHIM
  chmod +x "$TEST_DIR"/bin/*
  export HPS_LEG_RESOLVE="$TEST_DIR/bin/leg-resolve"
  echo running > "$STATE/domstate.t-vm"
}

logged() {
  grep -c "$1" "$SHIM_LOG" || true
}

@test "the four scripts: executable, env shebang, set -euo pipefail, shellcheck clean" {
  local f
  for f in iscsi-revoke vm-compat vm-state-save vm-state-restore; do
    [ -x "$S/$f" ]
    [ "$(head -1 "$S/$f")" = "#!/usr/bin/env bash" ]
    grep -q '^set -euo pipefail' "$S/$f"
    shellcheck -S warning "$S/$f"
  done
}

@test "--check on each: prints its name and ok, runs nothing" {
  local f
  export HPS_SYSTEMD_RUN=true
  for f in iscsi-revoke vm-compat vm-state-save vm-state-restore; do
    run bash "$S/$f" --check
    [ "$status" -eq 0 ]
    [ "$output" = "$f ok" ]
  done
  [ ! -s "$SHIM_LOG" ]
}

@test "--check of save and restore: a node with no way into the host namespace is refused (3), before anything is changed" {
  local f
  export HPS_SYSTEMD_RUN=/nonexistent/systemd-run
  for f in vm-state-save vm-state-restore; do
    run bash "$S/$f" --check
    [ "$status" -eq 3 ]
    [[ "$output" == *"cannot be mounted where libvirtd sees it"* ]]
  done
  [ ! -s "$SHIM_LOG" ]
}

# --- iscsi-revoke ---------------------------------------------------------------------

two_acls() {
  mkdir -p "$STATE/ls"
  printf '  o- %s ...... [TPGs: 1]\n' "$IQN" > "$STATE/ls/_iscsi"
  printf '  o- %s ...... [Mapped LUNs: 1]\n  o- %s ...... [Mapped LUNs: 1]\n' "$OLD" "$NEW" > "$STATE/ls/_iscsi_${IQN}_tpg1_acls"
}

@test "revoke: removes one initiator, keeps the other, saves the config" {
  two_acls
  run bash "$S/iscsi-revoke" "$IQN" --initiator "$OLD"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "REVOKE $IQN $OLD removed" ]
  grep -qxF "targetcli /iscsi/$IQN/tpg1/acls delete $OLD" "$SHIM_LOG"
  grep -qxF 'targetcli saveconfig' "$SHIM_LOG"
  ! grep -qF "o- $OLD " "$STATE/ls/_iscsi_${IQN}_tpg1_acls"
  grep -qF "o- $NEW " "$STATE/ls/_iscsi_${IQN}_tpg1_acls"
}

@test "revoke: the only initiator is refused (exit 3) and nothing is deleted" {
  two_acls
  bash "$S/iscsi-revoke" "$IQN" --initiator "$OLD"
  : > "$SHIM_LOG"
  run bash "$S/iscsi-revoke" "$IQN" --initiator "$NEW"
  [ "$status" -eq 3 ]
  [[ "$output" == *"the only initiator"* ]]
  [ "$(logged ' delete ')" -eq 0 ]
  grep -qF "o- $NEW " "$STATE/ls/_iscsi_${IQN}_tpg1_acls"
}

@test "revoke: an initiator that is not admitted, and a target that is not there, exit 0 with nothing done" {
  two_acls
  run bash "$S/iscsi-revoke" "$IQN" --initiator iqn.2026-11.org.example:other
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "REVOKE $IQN iqn.2026-11.org.example:other absent" ]
  run bash "$S/iscsi-revoke" iqn.2026-11.org.example:nothing --initiator "$OLD"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "REVOKE iqn.2026-11.org.example:nothing $OLD no-target" ]
  [ "$(logged ' delete ')" -eq 0 ]
}

@test "revoke: argument checks" {
  run bash "$S/iscsi-revoke"
  [ "$status" -eq 2 ]
  run bash "$S/iscsi-revoke" "$IQN"
  [ "$status" -eq 2 ]
  run bash "$S/iscsi-revoke" "$IQN" --initiator
  [ "$status" -eq 2 ]
  run bash "$S/iscsi-revoke" "$IQN" --bogus x
  [ "$status" -eq 2 ]
  run bash "$S/iscsi-revoke" "$IQN" extra --initiator "$OLD"
  [ "$status" -eq 2 ]
  run bash "$S/iscsi-revoke" 'not an iqn' --initiator "$OLD"
  [ "$status" -eq 3 ]
  run bash "$S/iscsi-revoke" "$IQN" --initiator 'x y'
  [ "$status" -eq 3 ]
  [ ! -s "$SHIM_LOG" ] || ! grep -q ' delete ' "$SHIM_LOG"
}

# --- vm-compat -----------------------------------------------------------------------

compat_shims() {
  mkdir -p "$TEST_DIR/proc"
  printf 'processor\t: 0\nvendor_id\t: GenuineIntel\ncpu family\t: 6\nmodel\t\t: 85\nmodel name\t: Xeon\nstepping\t: 7\n' > "$TEST_DIR/proc/cpuinfo"
  export HPS_PROC="$TEST_DIR/proc"
  cat > "$TEST_DIR/bin/virsh" <<'SHIM'
#!/usr/bin/env bash
echo "virsh $*" >> "$SHIM_LOG"
shift 2
case "$1" in
  capabilities) cat <<'XML'
<capabilities><host><cpu><arch>x86_64</arch><model>Cascadelake-Server</model><feature name='avx'/><feature name='avx2'/><feature name='sse4.2'/></cpu></host>
<guest><arch name='x86_64'><machine maxCpus='288'>pc-i440fx-9.2</machine><machine canonical='pc-q35-9.2' maxCpus='288'>q35</machine></arch></guest></capabilities>
XML
  ;;
  version) printf 'Compiled against library: libvirt 11.0.0\nRunning hypervisor: QEMU 9.2.0\n' ;;
  dumpxml)
    [[ -e "$STATE/domstate.$2" ]] || exit 1
    printf "<domain><os><type arch='x86_64' machine='pc-q35-9.2'>hvm</type></os><cpu mode='host-passthrough'/></domain>\n" ;;
esac
SHIM
  chmod +x "$TEST_DIR/bin/virsh"
  cat > "$TEST_DIR/bin/mkfs.ext4" <<'SHIM'
#!/usr/bin/env bash
SHIM
  chmod +x "$TEST_DIR/bin/mkfs.ext4"
}

@test "compat: says the CPU, features, QEMU, machine types and the tool; nothing is changed" {
  compat_shims
  run bash "$S/vm-compat"
  [ "$status" -eq 0 ]
  [[ "$output" == *"COMPAT-CPU vendor=GenuineIntel family=6 model=85 stepping=7 name=Cascadelake-Server"* ]]
  [[ "$output" == *"COMPAT-FEATURES avx avx2 sse4.2"* ]]
  [[ "$output" == *"COMPAT-QEMU 9.2.0"* ]]
  [[ "$output" == *"COMPAT-MACHINES pc-i440fx-9.2 pc-q35-9.2"* ]]
  [[ "$output" == *"COMPAT-TOOL mkfs.ext4 present"* ]]
  [[ "$output" != *"COMPAT-VM"* ]]
  ! grep -qE 'virsh .* (define|start|destroy|save|restore)' "$SHIM_LOG"
}

@test "compat: with a VM, its machine type and CPU mode; an undefined VM exits 4" {
  compat_shims
  echo running > "$STATE/domstate.t-vm"
  run bash "$S/vm-compat" t-vm
  [ "$status" -eq 0 ]
  [[ "$output" == *"COMPAT-VM t-vm machine=pc-q35-9.2 cpu=host-passthrough"* ]]
  run bash "$S/vm-compat" nope
  [ "$status" -eq 4 ]
}

@test "compat: the tool missing is said; a bad VM name and two arguments are usage errors" {
  compat_shims
  rm "$TEST_DIR/bin/mkfs.ext4"
  PATH="$TEST_DIR/bin:/usr/bin:/bin" run bash "$S/vm-compat"
  [ "$status" -eq 0 ]
  if command -v mkfs.ext4 > /dev/null 2>&1; then skip "mkfs.ext4 is on the system path"; fi
  [[ "$output" == *"COMPAT-TOOL mkfs.ext4 missing"* ]]
}

@test "compat: argument checks" {
  compat_shims
  run bash "$S/vm-compat" 'Bad Name'
  [ "$status" -eq 2 ]
  run bash "$S/vm-compat" a b
  [ "$status" -eq 2 ]
}

# --- vm-state-save -------------------------------------------------------------------

@test "save: logs the volume in, makes the filesystem, mounts, saves, syncs, unmounts, logs out (in that order)" {
  shims_state
  run bash "$S/vm-state-save" t-vm --leg "$LEG"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "VM-STATE-SAVE t-vm 4096" ]
  local seq
  seq=$(grep -oE '^(leg-resolve|mkfs\.ext4|mount /|virsh -c qemu:///system save|umount /|iscsiadm -m node -T [^ ]+ -p [^ ]+ --logout|iscsiadm -m node -T [^ ]+ -p [^ ]+ -o delete)' "$SHIM_LOG" | sed -E 's/^virsh.*/save/; s/^iscsiadm.*--logout/logout/; s/^iscsiadm.*/delete/; s/ \/$//' | tr '\n' ',')
  [ "$seq" = "leg-resolve,mkfs.ext4,mount,save,umount,logout,delete," ] || { echo "$seq"; false; }
  [ "$(cat "$STATE/domstate.t-vm")" = "shut off" ]
  [ ! -e "$STATE/mounted" ]
  grep -q "^mkfs.ext4 .* /dev/fake-state" "$SHIM_LOG"
}

@test "save: a guest that is not running is refused (3) before the volume is touched" {
  shims_state
  echo "shut off" > "$STATE/domstate.t-vm"
  run bash "$S/vm-state-save" t-vm --leg "$LEG"
  [ "$status" -eq 3 ]
  [[ "$output" == *"only a running guest can be saved"* ]]
  [ "$(logged leg-resolve)" -eq 0 ]
  [ "$(logged 'virsh .* save')" -eq 0 ]
}

@test "save: a guest not defined exits 4" {
  shims_state
  rm "$STATE/domstate.t-vm"
  run bash "$S/vm-state-save" t-vm --leg "$LEG"
  [ "$status" -eq 4 ]
}

@test "save: a disk held in memory is refused (3), the guest keeps running" {
  shims_state
  mkdir -p "$HPS_RUN_DIR/memdisk/t-vm"
  echo 512 > "$HPS_RUN_DIR/memdisk/t-vm/MIB"
  run bash "$S/vm-state-save" t-vm --leg "$LEG"
  [ "$status" -eq 3 ]
  [[ "$output" == *"disk held in memory"* ]]
  [ "$(cat "$STATE/domstate.t-vm")" = "running" ]
  [ "$(logged leg-resolve)" -eq 0 ]
}

@test "save: no mkfs.ext4 on the node is refused (3), the guest keeps running" {
  shims_state
  rm "$TEST_DIR/bin/mkfs.ext4"
  if PATH="$TEST_DIR/bin:/usr/bin:/bin" command -v mkfs.ext4 > /dev/null 2>&1; then skip "mkfs.ext4 is on the system path"; fi
  PATH="$TEST_DIR/bin:/usr/bin:/bin" run bash "$S/vm-state-save" t-vm --leg "$LEG"
  [ "$status" -eq 3 ]
  [[ "$output" == *"mkfs.ext4 is not on this node"* ]]
  [ "$(cat "$STATE/domstate.t-vm")" = "running" ]
}

@test "save: too little room is refused (3) with both figures, the volume is unmounted and logged out, the guest keeps running" {
  shims_state
  export FAKE_AVAIL=1000
  run bash "$S/vm-state-save" t-vm --leg "$LEG"
  [ "$status" -eq 3 ]
  [[ "$output" == *"needs 1073741824 bytes, has 1000 bytes"* ]]
  [ "$(cat "$STATE/domstate.t-vm")" = "running" ]
  [ ! -e "$STATE/mounted" ]
  [ "$(logged ' --logout')" -eq 1 ]
}

@test "save: a failed virsh save exits 1 and still unmounts and logs out" {
  shims_state
  export FAKE_SAVE_RC=1
  run bash "$S/vm-state-save" t-vm --leg "$LEG"
  [ "$status" -eq 1 ]
  [ ! -e "$STATE/mounted" ]
  [ "$(logged ' --logout')" -eq 1 ]
}

@test "save: a volume that will not log in exits 1 with nothing mounted; one that will not mount is logged out" {
  shims_state
  FAKE_RESOLVE_RC=1 run bash "$S/vm-state-save" t-vm --leg "$LEG"
  [ "$status" -eq 1 ]
  [ "$(logged mkfs.ext4)" -eq 0 ]
  : > "$SHIM_LOG"
  FAKE_MOUNT_RC=1 run bash "$S/vm-state-save" t-vm --leg "$LEG"
  [ "$status" -eq 1 ]
  [ "$(logged ' --logout')" -eq 1 ]
  [ "$(cat "$STATE/domstate.t-vm")" = "running" ]
}

@test "save: argument checks" {
  shims_state
  run bash "$S/vm-state-save"
  [ "$status" -eq 2 ]
  run bash "$S/vm-state-save" t-vm
  [ "$status" -eq 2 ]
  run bash "$S/vm-state-save" 'Bad' --leg "$LEG"
  [ "$status" -eq 2 ]
  run bash "$S/vm-state-save" t-vm --leg 'zfs:x'
  [ "$status" -eq 3 ]
  run bash "$S/vm-state-save" t-vm --leg 'iscsi:notanip:iqn.2026-11.org.example:x'
  [ "$status" -eq 3 ]
  run bash "$S/vm-state-save" t-vm --leg 'iscsi:10.0.0.1:bad'
  [ "$status" -eq 3 ]
  [ "$(logged leg-resolve)" -eq 0 ]
}

# --- vm-state-restore ----------------------------------------------------------------

saved_state() {
  mkdir -p "$HPS_RUN_DIR/vmstate/t-vm"
  echo "shut off" > "$STATE/domstate.t-vm"
}

@test "restore: mounts, restores, removes the state file, unmounts, logs out, and the guest runs" {
  shims_state
  saved_state
  # the mount shim does nothing, so the state file sits where the script looks
  head -c 4096 /dev/zero > "$HPS_RUN_DIR/vmstate/t-vm/t-vm.save"
  run bash "$S/vm-state-restore" t-vm --leg "$LEG"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "VM-STATE-RESTORE t-vm running" ]
  [ ! -e "$HPS_RUN_DIR/vmstate/t-vm/t-vm.save" ]
  [ "$(cat "$STATE/domstate.t-vm")" = "running" ]
  [ ! -e "$STATE/mounted" ]
  [ "$(logged ' --logout')" -eq 1 ]
}

@test "restore: a guest that is running is refused (3) and nothing is logged in" {
  shims_state
  run bash "$S/vm-state-restore" t-vm --leg "$LEG"
  [ "$status" -eq 3 ]
  [[ "$output" == *"already running"* ]]
  [ "$(logged leg-resolve)" -eq 0 ]
}

@test "restore: a guest not defined exits 4" {
  shims_state
  rm "$STATE/domstate.t-vm"
  run bash "$S/vm-state-restore" t-vm --leg "$LEG"
  [ "$status" -eq 4 ]
}

@test "restore: a volume with no saved state is refused (3) and cleaned up" {
  shims_state
  saved_state
  run bash "$S/vm-state-restore" t-vm --leg "$LEG"
  [ "$status" -eq 3 ]
  [[ "$output" == *"holds no saved state"* ]]
  [ "$(cat "$STATE/domstate.t-vm")" = "shut off" ]
  [ "$(logged ' --logout')" -eq 1 ]
}

@test "restore: a failed virsh restore exits 1, keeps the state file and cleans up" {
  shims_state
  saved_state
  head -c 4096 /dev/zero > "$HPS_RUN_DIR/vmstate/t-vm/t-vm.save"
  export FAKE_RESTORE_RC=1
  run bash "$S/vm-state-restore" t-vm --leg "$LEG"
  [ "$status" -eq 1 ]
  [[ "$output" == *"the state is kept"* ]]
  [ -e "$HPS_RUN_DIR/vmstate/t-vm/t-vm.save" ]
  [ "$(logged ' --logout')" -eq 1 ]
}

@test "restore: an unmount that fails after the restore is a warning, not a failure" {
  shims_state
  saved_state
  head -c 4096 /dev/zero > "$HPS_RUN_DIR/vmstate/t-vm/t-vm.save"
  export FAKE_UMOUNT_RC=1
  run bash "$S/vm-state-restore" t-vm --leg "$LEG"
  [ "$status" -eq 0 ]
  [[ "$output" == *"warning"* ]]
  [ "${lines[-1]}" = "VM-STATE-RESTORE t-vm running" ]
}

@test "restore: argument checks" {
  shims_state
  run bash "$S/vm-state-restore"
  [ "$status" -eq 2 ]
  run bash "$S/vm-state-restore" t-vm
  [ "$status" -eq 2 ]
  run bash "$S/vm-state-restore" 'Bad' --leg "$LEG"
  [ "$status" -eq 2 ]
  run bash "$S/vm-state-restore" t-vm --leg 'zfs:x'
  [ "$status" -eq 3 ]
}

# --- the lab proof of 3 December 2026 (F3): libvirtd writes in the host's mount namespace -------------------------------

@test "save: the volume is mounted, looked at and unmounted in the HOST namespace (systemd-run), never in the executor's" {
  shims_state
  run bash "$S/vm-state-save" t-vm --leg "$LEG"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "VM-STATE-SAVE t-vm 4096" ]
  # every mount, df and umount ran as a transient unit of the init system
  [ "$(sort -u "$STATE/ns.mount")" = host ]
  [ "$(sort -u "$STATE/ns.df")" = host ]
  [ "$(sort -u "$STATE/ns.umount")" = host ]
  grep -q '^systemd-run --quiet --wait --pipe --collect --unit=hps-vmstate-t-vm-' "$SHIM_LOG"
  # the file is on the volume (what libvirtd saw), not on the host's tmpfs
  [ ! -e "$STATE/leaked.save" ]
  [ ! -e "$STATE/mounted_host" ]
}

@test "save: a mount libvirtd cannot see is refused (3) BEFORE virsh save: the guest keeps running, nothing is written, all cleaned up" {
  shims_state
  export FAKE_MOUNT_INVISIBLE=1
  run bash "$S/vm-state-save" t-vm --leg "$LEG"
  [ "$status" -eq 3 ]
  [[ "$output" == *"is not a mount of the host namespace"* ]]
  [ "$(cat "$STATE/domstate.t-vm")" = "running" ]
  [ "$(logged 'virsh .* save')" -eq 0 ]
  [ ! -e "$STATE/leaked.save" ]
  [ ! -e "$STATE/mounted" ]
  [ "$(logged ' --logout')" -eq 1 ]
}

@test "save: a failure after virsh stopped the guest brings it back from the file it wrote, and the last line says so" {
  shims_state
  export FAKE_UMOUNT_RC=1
  run --separate-stderr bash "$S/vm-state-save" t-vm --leg "$LEG"
  [ "$status" -eq 1 ]
  [ "$(cat "$STATE/domstate.t-vm")" = "running" ]
  last=$(tail -n 1 <<< "$stderr")
  [[ "$last" == "VM-STATE-SAVE-FAILED t-vm "* ]]
  [[ "$last" == *"the guest runs again from its saved state"* ]]
}

@test "save: every failure ends with the marked line, after the cleanup trace (never the trace as the last line)" {
  shims_state
  FAKE_MKFS_RC=1 run --separate-stderr bash "$S/vm-state-save" t-vm --leg "$LEG"
  [ "$status" -eq 1 ]
  last=$(tail -n 1 <<< "$stderr")
  [ "$last" = "VM-STATE-SAVE-FAILED t-vm mkfs.ext4 of /dev/fake-state failed; the guest is running" ]
  grep -q -- '-o delete' <<< "$stderr"
  FAKE_SAVE_RC=1 run --separate-stderr bash "$S/vm-state-save" t-vm --leg "$LEG"
  last=$(tail -n 1 <<< "$stderr")
  [[ "$last" == "VM-STATE-SAVE-FAILED t-vm virsh save of t-vm failed; "* ]]
}

@test "save: a paused guest after a failed virsh save is resumed" {
  shims_state
  export FAKE_SAVE_RC=1
  echo paused > "$STATE/domstate.t-vm.after"
  run bash "$S/vm-state-save" t-vm --leg "$LEG"
  [ "$status" -eq 1 ]
  [ "$(cat "$STATE/domstate.t-vm")" = "running" ]
}

@test "save: the mount directory is under the fixed private directory and is never left mounted, on a refusal too" {
  shims_state
  export FAKE_AVAIL=1000
  run bash "$S/vm-state-save" t-vm --leg "$LEG"
  [ "$status" -eq 3 ]
  [ ! -e "$STATE/mounted_host" ]
  grep -qF "mount /dev/fake-state $HPS_RUN_DIR/vmstate/t-vm" "$SHIM_LOG"
}

@test "restore: the volume is mounted, read and unmounted in the HOST namespace, where libvirtd reads the file" {
  shims_state
  run bash "$S/vm-state-save" t-vm --leg "$LEG"
  [ "$status" -eq 0 ]
  echo "shut off" > "$STATE/domstate.t-vm"
  rm -f "$STATE"/ns.*
  mkdir -p "$HPS_RUN_DIR/vmstate/t-vm"
  : > "$HPS_RUN_DIR/vmstate/t-vm/t-vm.save"
  run bash "$S/vm-state-restore" t-vm --leg "$LEG"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "VM-STATE-RESTORE t-vm running" ]
  [ "$(sort -u "$STATE/ns.mount")" = host ]
  [ "$(sort -u "$STATE/ns.umount")" = host ]
  [ ! -e "$STATE/mounted_host" ]
}

@test "restore: a volume that is not a host-namespace mount, and one with no state, are refused (3) with the marked line last" {
  shims_state
  echo "shut off" > "$STATE/domstate.t-vm"
  FAKE_MOUNT_INVISIBLE=1 run --separate-stderr bash "$S/vm-state-restore" t-vm --leg "$LEG"
  [ "$status" -eq 3 ]
  last=$(tail -n 1 <<< "$stderr")
  [[ "$last" == "VM-STATE-RESTORE-FAILED t-vm refused: "*"is not a mount of the host namespace"* ]]
  rm -f "$HPS_RUN_DIR/vmstate/t-vm/t-vm.save"
  run --separate-stderr bash "$S/vm-state-restore" t-vm --leg "$LEG"
  [ "$status" -eq 3 ]
  last=$(tail -n 1 <<< "$stderr")
  [[ "$last" == "VM-STATE-RESTORE-FAILED t-vm refused: the scratch volume "*"holds no saved state"* ]]
  [ ! -e "$STATE/mounted" ]
}

# F12b (lab proof of 4 December, main 141847b): the guest defined on the destination has a uuid of its own, the saved image holds the
# source's, and libvirt refuses a restore onto a persistent domain of that name with another uuid.
image_with_uuid() {
  mkdir -p "$HPS_RUN_DIR/vmstate/t-vm"
  printf 'uuid=%s\n' "$1" > "$HPS_RUN_DIR/vmstate/t-vm/t-vm.save"
}

@test "restore: a destination definition with another uuid than the image is made to carry the image's, then the restore succeeds" {
  shims_state
  echo "shut off" > "$STATE/domstate.t-vm"
  echo "11111111-1111-1111-1111-111111111111" > "$STATE/uuid.t-vm"
  image_with_uuid ddefde2f-cb0f-4b61-92b4-9a88c6cc4855
  run bash "$S/vm-state-restore" t-vm --leg "$LEG"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "VM-STATE-RESTORE t-vm running" ]
  [ "$(cat "$STATE/uuid.t-vm")" = ddefde2f-cb0f-4b61-92b4-9a88c6cc4855 ]
  grep -q "^virsh .*undefine --keep-nvram t-vm" "$SHIM_LOG"
  # the order: the uuid is made the same, then the restore
  [ "$(grep -n 'undefine' "$SHIM_LOG" | head -n 1 | cut -d: -f1)" -lt "$(grep -n ' restore ' "$SHIM_LOG" | head -n 1 | cut -d: -f1)" ]
}

@test "restore: the same uuid (the way back, onto the host that saved it) is restored as it is, nothing undefined" {
  shims_state
  echo "shut off" > "$STATE/domstate.t-vm"
  echo "ddefde2f-cb0f-4b61-92b4-9a88c6cc4855" > "$STATE/uuid.t-vm"
  image_with_uuid ddefde2f-cb0f-4b61-92b4-9a88c6cc4855
  run bash "$S/vm-state-restore" t-vm --leg "$LEG"
  [ "$status" -eq 0 ]
  ! grep -qE "^virsh .*(undefine|define) " "$SHIM_LOG"
}

@test "restore: an image with no readable uuid is restored as it is" {
  shims_state
  echo "shut off" > "$STATE/domstate.t-vm"
  mkdir -p "$HPS_RUN_DIR/vmstate/t-vm"
  head -c 4096 /dev/zero > "$HPS_RUN_DIR/vmstate/t-vm/t-vm.save"
  run bash "$S/vm-state-restore" t-vm --leg "$LEG"
  [ "$status" -eq 0 ]
  ! grep -qE "^virsh .*undefine" "$SHIM_LOG"
}

@test "restore: when the definition with the image's uuid cannot be made, the old one is put back and the marked line says so" {
  shims_state
  echo "shut off" > "$STATE/domstate.t-vm"
  echo "11111111-1111-1111-1111-111111111111" > "$STATE/uuid.t-vm"
  image_with_uuid ddefde2f-cb0f-4b61-92b4-9a88c6cc4855
  FAKE_DEFINE_RC=1 run --separate-stderr bash "$S/vm-state-restore" t-vm --leg "$LEG"
  [ "$status" -eq 1 ]
  [ "$(cat "$STATE/uuid.t-vm")" = 11111111-1111-1111-1111-111111111111 ]
  last=$(tail -n 1 <<< "$stderr")
  [[ "$last" == "VM-STATE-RESTORE-FAILED t-vm cannot define t-vm with the saved image's uuid ddefde2f-"* ]]
  [ -e "$HPS_RUN_DIR/vmstate/t-vm/t-vm.save" ]
}

@test "restore: libvirt's own error is in the marked failure line" {
  shims_state
  echo "shut off" > "$STATE/domstate.t-vm"
  mkdir -p "$HPS_RUN_DIR/vmstate/t-vm"; head -c 4096 /dev/zero > "$HPS_RUN_DIR/vmstate/t-vm/t-vm.save"
  FAKE_RESTORE_RC=1 FAKE_RESTORE_ERR="operation failed: domain 't-vm' already exists with uuid x" run --separate-stderr bash "$S/vm-state-restore" t-vm --leg "$LEG"
  [ "$status" -eq 1 ]
  last=$(tail -n 1 <<< "$stderr")
  [[ "$last" == "VM-STATE-RESTORE-FAILED t-vm virsh restore of t-vm failed (operation failed: domain 't-vm' already exists with uuid x); the state is kept on "* ]]
}
