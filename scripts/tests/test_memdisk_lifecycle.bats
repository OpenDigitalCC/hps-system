#!/usr/bin/env bats
#
# Rebuild L9: a disk held in the memory of the host across vm-start, vm-stop, vm-undefine, vm-status, host-resources and
# vm-save (docs/WORKLOADS.md "A disk held in memory"). A fake /run ($HPS_RUN_DIR), a fake /proc/meminfo, /proc/swaps and
# mountinfo (which says what holds the run directory), and a df shim. What is checked: the store is one sparse file of
# the disk's size on the tmpfs of the run directory and nothing is mounted (the node scripts run in a mount namespace of
# their own, so a mount would not reach libvirtd), the checks that refuse before anything is made (swap, memory, not a
# tmpfs, too little free), the memory budget counting the disks, a leftover recognised and replaced, and that nothing but
# the size marker is left once the guest runs, and nothing at all after a stop, a failed start, a start that never reached
# running, an undefine, or a guest that stopped on its own.

bats_require_minimum_version 1.5.0
load p2_30_helpers
load p3_20_helpers

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/md-life.XXXXXX")"
  export TEST_DIR
  p3_20_setup
  export HPS_RUN_DIR="$TEST_DIR/run"
  export HPS_MOUNTINFO="$TEST_DIR/mountinfo"
  export HPS_SWAPS="$TEST_DIR/swaps"
  export HPS_MEMINFO="$TEST_DIR/meminfo"
  RUN="$HPS_RUN_DIR/memdisk"
  printf '100 1 0:50 / / rw - tmpfs tmpfs rw\n' > "$HPS_MOUNTINFO"
  printf 'Filename\t\t\t\tType\t\tSize\t\tUsed\t\tPriority\n' > "$HPS_SWAPS"
  printf 'MemTotal:       32768000 kB\nMemAvailable:   %s kB\n' "$((20000 * 1024))" > "$HPS_MEMINFO"
  mkdir -p "$HPS_RUN_DIR"
  printf 'roles=TCH\nhost_mem_mib=2048\nguest_mem_max_mib=30000\n' > "$HPS_RUN_DIR/host-reserve"
  # mount and umount are logged and fail the test's idea of the node (a script that calls them is wrong); truncate is the
  # real one (the files are sparse); df answers the free MiB of $STATE/df-free when that file exists (set to plenty here)
  cat > "$TEST_DIR/bin/mount" <<'SHIM'
#!/usr/bin/env bash
echo "mount $*" >> "$SHIM_LOG"
exit 32
SHIM
  cat > "$TEST_DIR/bin/umount" <<'SHIM'
#!/usr/bin/env bash
echo "umount $*" >> "$SHIM_LOG"
exit 32
SHIM
  cat > "$TEST_DIR/bin/df" <<'SHIM'
#!/usr/bin/env bash
if [[ -e "$STATE/df-free" ]]; then
  printf 'Filesystem 1048576-blocks Used Available Capacity Mounted on\ntmpfs 99999 0 %s 0%% /\n' "$(cat "$STATE/df-free")"
  exit 0
fi
exec /usr/bin/df "$@"
SHIM
  echo 1000000 > "$STATE/df-free"
  # a hook the fake virsh runs at start: what the store looks like the moment the guest starts
  sed -i 's|^  start)$|  start)\n    [[ -e "$STATE/start-hook" ]] \&\& bash "$STATE/start-hook"|' "$TEST_DIR/bin/virsh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$TEST_DIR/bin/bridge"
  chmod +x "$TEST_DIR/bin/mount" "$TEST_DIR/bin/umount" "$TEST_DIR/bin/df" "$TEST_DIR/bin/bridge"
  # the domblklist the status test needs: a file $STATE/blk.<vm> when there is one
  sed -i 's|^  domblklist) printf.*$|  domblklist) if [[ -e "$STATE/blk.$vm" ]]; then cat "$STATE/blk.$vm"; else printf " Target   Source\\n------------------\\n vda      /dev/md/%s-disk0\\n" "$vm"; fi ;;|' "$TEST_DIR/bin/virsh"
}

teardown() {
  rm -rf "$TEST_DIR"
}

# md_defined <vm> <memory MiB> <disk MiB...>: the guest defined by the real vm-define with those memory disks (after a root disk).
md_defined() {
  local vm=$1 mem=$2 args=() m
  shift 2
  for m in "$@"; do args+=(--mem-disk "$m"); done
  bash "$S/vm-define" "$vm" --memory "$mem" --vcpus 2 --disk "$DISK" "${args[@]}" --net br-work --image "$IMG" > /dev/null 2>&1
}

calls() { awk '{print $1}' "$SHIM_LOG" | grep -c "^$1\$" || true; }

# --- the store ---

@test "vm-start: makes one sparse file of exactly the disk's size per disk, mounts nothing, and unlinks them once the guest runs" {
  md_defined vm1 1024 100 64
  cat > "$STATE/start-hook" <<HOOK
{
  stat -c '%s %a' "$RUN/vm1/d2/disk.img"
  stat -c '%s %a' "$RUN/vm1/d3/disk.img"
  stat -c '%a' "$RUN" "$RUN/vm1" "$RUN/vm1/d2" "$RUN/vm1/d3"
} > "$STATE/at-start"
HOOK
  run bash "$S/vm-start" vm1
  [ "$status" -eq 0 ]
  # at the moment the guest starts: the files are there, of the size, 0660, in 0711 directories
  [ "$(sed -n 1p "$STATE/at-start")" = "$((100 * 1048576)) 660" ]
  [ "$(sed -n 2p "$STATE/at-start")" = "$((64 * 1048576)) 660" ]
  [ "$(sed -n '3,6p' "$STATE/at-start" | sort -u)" = 711 ]
  # once the guest runs: files and directories gone, the marker stays
  [ ! -e "$RUN/vm1/d2" ]
  [ ! -e "$RUN/vm1/d3" ]
  [ "$(cat "$RUN/vm1/MIB")" -eq 164 ]
  run ! grep -qE '^(mount|umount) ' "$SHIM_LOG"
}

@test "vm-start: the file is sparse and all zeros when the guest starts" {
  md_defined vm1 1024 100
  cat > "$STATE/start-hook" <<HOOK
stat -c '%b' "$RUN/vm1/d2/disk.img" > "$STATE/blocks"
cmp -n 4096 "$RUN/vm1/d2/disk.img" /dev/zero && echo zero > "$STATE/zero"
HOOK
  run bash "$S/vm-start" vm1
  [ "$status" -eq 0 ]
  [ "$(cat "$STATE/blocks")" -eq 0 ]
  [ -e "$STATE/zero" ]
}

@test "vm-start: a filesystem that is not a tmpfs refuses (3), saying why, and changes nothing" {
  md_defined vm1 1024 100
  printf '100 1 0:50 / / rw - ext4 /dev/sda1 rw\n' > "$HPS_MOUNTINFO"
  run bash "$S/vm-start" vm1
  [ "$status" -eq 3 ]
  [[ "$output" == *"is on a filesystem of type 'ext4', not a tmpfs"* ]]
  [ ! -e "$RUN" ]
  run ! grep -q '^virsh start' "$SHIM_LOG"
}

@test "vm-start: the longest mount point decides: a tmpfs on the run directory under an ext4 root starts" {
  md_defined vm1 1024 100
  printf '100 1 0:50 / / rw - ext4 /dev/sda1 rw\n101 100 0:51 / %s rw - tmpfs tmpfs rw\n' "$HPS_RUN_DIR" > "$HPS_MOUNTINFO"
  run bash "$S/vm-start" vm1
  [ "$status" -eq 0 ]
}

@test "vm-start: too little free on the tmpfs refuses (3) with both figures; exactly enough starts" {
  md_defined vm1 1024 100 64
  echo 163 > "$STATE/df-free"
  run bash "$S/vm-start" vm1
  [ "$status" -eq 3 ]
  [[ "$output" == *"has 163 MiB free; the memory disks of vm1 need 164 MiB"* ]]
  [ ! -e "$RUN" ]
  run ! grep -q '^virsh start' "$SHIM_LOG"
  echo 164 > "$STATE/df-free"
  run bash "$S/vm-start" vm1
  [ "$status" -eq 0 ]
}

@test "vm-start: an existing leftover file is replaced by a new empty one before the guest starts" {
  md_defined vm1 1024 100
  mkdir -p "$RUN/vm1/d2"
  echo stale > "$RUN/vm1/d2/disk.img"
  cat > "$STATE/start-hook" <<HOOK
cmp -n 5 "$RUN/vm1/d2/disk.img" /dev/zero && echo zero > "$STATE/zero"
stat -c '%s' "$RUN/vm1/d2/disk.img" > "$STATE/size"
HOOK
  run bash "$S/vm-start" vm1
  [ "$status" -eq 0 ]
  [ -e "$STATE/zero" ]
  [ "$(cat "$STATE/size")" -eq $((100 * 1048576)) ]
}

@test "the node scripts never mount or umount (a mount made there is not seen by libvirtd)" {
  local f
  for f in vm-start vm-stop vm-undefine; do
    grep -vE '^[[:space:]]*#' "$S/$f" > "$TEST_DIR/nocomment.$f"
    run ! grep -wE 'mount|umount|mountpoint' "$TEST_DIR/nocomment.$f"
  done
  run ! grep -n 'md_mounted' "$S/vm-start" "$S/vm-stop" "$S/vm-undefine" "$S/vm-status"
}

@test "vm-start: prints one line for each disk, that it is empty and transient, then VM running last" {
  md_defined vm1 1024 100 64
  run bash "$S/vm-start" vm1
  [ "$status" -eq 0 ]
  [[ "$output" == *"VM vm1 memory disk vdb: 100 MiB, empty and transient (gone when the machine stops)"* ]]
  [[ "$output" == *"VM vm1 memory disk vdc: 64 MiB, empty and transient (gone when the machine stops)"* ]]
  [ "${lines[-1]}" = "VM vm1 running" ]
  [ "$(grep -c 'empty and transient' <<< "$output")" -eq 2 ]
}

@test "vm-start: the store is made before the guest starts, in that order" {
  md_defined vm1 1024 100
  # truncate is the real one and leaves no line: the hook shows the file was there at the start
  cat > "$STATE/start-hook" <<HOOK
[ -e "$RUN/vm1/d2/disk.img" ] && echo there > "$STATE/there"
HOOK
  run bash "$S/vm-start" vm1
  [ "$status" -eq 0 ]
  [ -e "$STATE/there" ]
  [ ! -e "$RUN/vm1/d2/disk.img" ]
}

@test "vm-start: a guest with no memory disk makes nothing and calls neither mount nor umount" {
  md_defined vm1 1024
  run bash "$S/vm-start" vm1
  [ "$status" -eq 0 ]
  [ ! -e "$RUN" ]
  run ! grep -qE '^(mount|umount) ' "$SHIM_LOG"
  [[ "$output" != *"empty and transient"* ]]
}

@test "vm-start: the definition libvirt prints back with double quotes is read as well" {
  md_defined vm1 1024 100
  sed -i "s|<hps:memdisk index='1' mib='100'/>|<hps:memdisk index=\"1\" mib=\"100\"></hps:memdisk>|" "$STATE/xml.vm1"
  run bash "$S/vm-start" vm1
  [ "$status" -eq 0 ]
  [ "$(cat "$RUN/vm1/MIB")" -eq 100 ]
}

# --- the checks that refuse, changing nothing ---

@test "vm-start: a host with swap refuses (3) before anything is made, saying why" {
  md_defined vm1 1024 100
  printf '/dev/zram0 partition 1048572 0 100\n' >> "$HPS_SWAPS"
  run bash "$S/vm-start" vm1
  [ "$status" -eq 3 ]
  [[ "$output" == *"this host has swap"* ]]
  [[ "$output" == *"nothing of such a disk may reach a disk of the host"* ]]
  [ ! -e "$RUN" ]
  run ! grep -qE '^(mount|umount) |^virsh start' "$SHIM_LOG"
}

@test "vm-start: a guest with no memory disk starts on a host that has swap" {
  md_defined vm1 1024
  printf '/dev/zram0 partition 1048572 0 100\n' >> "$HPS_SWAPS"
  run bash "$S/vm-start" vm1
  [ "$status" -eq 0 ]
}

@test "vm-start: the memory available must cover the disks plus the host's reserve: exactly enough starts, one MiB less refuses" {
  md_defined vm1 1024 100
  printf 'MemAvailable:   %s kB\n' "$(((100 + 2048) * 1024 - 1024))" > "$HPS_MEMINFO"
  run bash "$S/vm-start" vm1
  [ "$status" -eq 3 ]
  [[ "$output" == *"the host has 2147 MiB of memory available; the memory disks of vm1 (100 MiB) and the host's own reserve (2048 MiB) need 2148 MiB"* ]]
  [ ! -e "$RUN" ]
  run ! grep -qE '^(mount|umount) |^virsh start' "$SHIM_LOG"
  printf 'MemAvailable:   %s kB\n' "$(((100 + 2048) * 1024))" > "$HPS_MEMINFO"
  run bash "$S/vm-start" vm1
  [ "$status" -eq 0 ]
}

@test "vm-start: a host whose reserve is not known refuses (3): no way to say it has room" {
  md_defined vm1 1024 100
  rm "$HPS_RUN_DIR/host-reserve"
  run bash "$S/vm-start" vm1
  [ "$status" -eq 3 ]
  [[ "$output" == *"the host's memory reserve is not known"* ]]
  [ ! -e "$RUN" ]
}

@test "vm-start: memory that cannot be read refuses (3)" {
  md_defined vm1 1024 100
  rm "$HPS_MEMINFO"
  run bash "$S/vm-start" vm1
  [ "$status" -eq 3 ]
  [[ "$output" == *"the host's available memory cannot be read"* ]]
}

@test "vm-start: the guest memory budget counts the disks: 4096 MiB of memory and an 8192 MiB disk need 12288, one under refuses" {
  md_defined vm1 4096 8192
  mkdir -p "$HPS_CGROUP_ROOT/machine.slice"
  printf '%s\n' "$((12287 * 1048576))" > "$HPS_CGROUP_ROOT/machine.slice/memory.max"
  run bash "$S/vm-start" vm1
  [ "$status" -eq 3 ]
  [[ "$output" == *"starting vm1 (12288 MiB) would put the running guests at 12288 MiB, over the guest memory budget of 12287 MiB"* ]]
  [ ! -e "$RUN" ]
  run ! grep -qE '^(mount|umount) |^virsh start' "$SHIM_LOG"
  printf '%s\n' "$((12288 * 1048576))" > "$HPS_CGROUP_ROOT/machine.slice/memory.max"
  run bash "$S/vm-start" vm1
  [ "$status" -eq 0 ]
  [ "$(cat "$RUN/vm1/MIB")" -eq 8192 ]
}

@test "vm-start: a running guest's memory disks count in the budget of the next (the marker its start wrote)" {
  md_defined vm1 1024 100
  md_defined vm2 1024
  mkdir -p "$HPS_CGROUP_ROOT/machine.slice"
  printf '%s\n' "$(((1024 + 100 + 1024) * 1048576))" > "$HPS_CGROUP_ROOT/machine.slice/memory.max"
  run bash "$S/vm-start" vm1
  [ "$status" -eq 0 ]
  printf '%s\n' "$(((1024 + 100 + 1024 - 1) * 1048576))" > "$HPS_CGROUP_ROOT/machine.slice/memory.max"
  run bash "$S/vm-start" vm2
  [ "$status" -eq 3 ]
  [[ "$output" == *"would put the running guests at 2148 MiB, over the guest memory budget of 2147 MiB"* ]]
  printf '%s\n' "$(((1024 + 100 + 1024) * 1048576))" > "$HPS_CGROUP_ROOT/machine.slice/memory.max"
  run bash "$S/vm-start" vm2
  [ "$status" -eq 0 ]
}

# --- nothing left behind ---

@test "vm-start: a file that cannot be made is said, exit 1, nothing left, no start" {
  md_defined vm1 1024 100
  printf '#!/usr/bin/env bash\nexit 1\n' > "$TEST_DIR/bin/truncate"
  chmod +x "$TEST_DIR/bin/truncate"
  run bash "$S/vm-start" vm1
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot make the file of $RUN/vm1/d2"* ]]
  [ ! -e "$RUN/vm1" ]
  run ! grep -q '^virsh start' "$SHIM_LOG"
}

@test "vm-start: a start that never reaches running removes what it made, files and directories both" {
  md_defined vm1 1024 100 64
  touch "$STATE/never-running"
  HPS_VM_WAIT=1 run bash "$S/vm-start" vm1
  [ "$status" -eq 1 ]
  [ ! -e "$RUN/vm1" ]
  grep -q '^virsh start' "$SHIM_LOG"
}

@test "vm-start: a guest that is not defined makes nothing" {
  run bash "$S/vm-start" vm1
  [ "$status" -eq 4 ]
  [ ! -e "$RUN" ]
}

@test "vm-start: a leftover store of this guest (a crash of the machine) is recognised, removed first, and a fresh one made" {
  md_defined vm1 1024 100
  mkdir -p "$RUN/vm1/d2"
  echo stale > "$RUN/vm1/d2/disk.img"
  echo 999 > "$RUN/vm1/MIB"
  run bash "$S/vm-start" vm1
  [ "$status" -eq 0 ]
  [[ "$output" == *"removing a memory disk store left from an earlier run of vm1"* ]]
  [ ! -e "$RUN/vm1/d2" ]
  [ "$(cat "$RUN/vm1/MIB")" -eq 100 ]
}

@test "vm-start: a leftover that is only directories and a marker is removed and the start goes on" {
  md_defined vm1 1024 100
  mkdir -p "$RUN/vm1/d2"
  echo 100 > "$RUN/vm1/MIB"
  run bash "$S/vm-start" vm1
  [ "$status" -eq 0 ]
  [[ "$output" == *"removing a memory disk store left from an earlier run of vm1"* ]]
}

@test "vm-start: a leftover that cannot be removed refuses (3) and starts nothing" {
  md_defined vm1 1024 100
  mkdir -p "$RUN/vm1/d2"
  echo odd > "$RUN/vm1/d2/other"
  run bash "$S/vm-start" vm1
  [ "$status" -eq 3 ]
  [[ "$output" == *"a store left from an earlier run of vm1 cannot be removed completely"* ]]
  run ! grep -q '^virsh start' "$SHIM_LOG"
}

@test "vm-start: the stores of other guests that are shut off or no longer defined are swept; a running guest's is never touched" {
  md_defined vm1 1024 100
  md_defined vm7 1024 100
  md_defined vm8 1024 100
  p3_20_fake_dom vm8 running
  mkdir -p "$RUN/vm7/d2" "$RUN/vm8/d2" "$RUN/vm9/d2"
  echo 100 > "$RUN/vm7/MIB"
  echo 100 > "$RUN/vm8/MIB"
  echo 100 > "$RUN/vm9/MIB"
  run bash "$S/vm-start" vm1
  [ "$status" -eq 0 ]
  [ ! -e "$RUN/vm7" ]
  [ ! -e "$RUN/vm9" ]
  [ -d "$RUN/vm8/d2" ]
  [ "$(cat "$RUN/vm8/MIB")" -eq 100 ]
  [ -e "$RUN/vm1/MIB" ]
  [[ "$output" == *"removing the memory disk store left by vm7 (shut off)"* ]]
  [[ "$output" == *"removing the memory disk store left by vm9 (undefined)"* ]]
}

@test "vm-stop: removes the size marker; nothing is left" {
  md_defined vm1 1024 100
  bash "$S/vm-start" vm1 > /dev/null 2>&1
  [ -e "$RUN/vm1/MIB" ]
  run bash "$S/vm-stop" vm1
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "VM vm1 shut off" ]
  [ ! -e "$RUN/vm1" ]
}

@test "vm-stop: a guest that stopped on its own and left its marker: vm-stop removes it (already shut off)" {
  md_defined vm1 1024 100
  bash "$S/vm-start" vm1 > /dev/null 2>&1
  echo "shut off" > "$STATE/dom.vm1"
  [ -e "$RUN/vm1/MIB" ]
  run bash "$S/vm-stop" vm1
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "VM vm1 shut off" ]
  [ ! -e "$RUN/vm1" ]
}

@test "vm-stop: a leftover file and directory are removed too, and nothing is mounted or unmounted" {
  md_defined vm1 1024 100
  echo "shut off" > "$STATE/dom.vm1"
  mkdir -p "$RUN/vm1/d2"
  echo stale > "$RUN/vm1/d2/disk.img"
  run bash "$S/vm-stop" vm1
  [ "$status" -eq 0 ]
  [ ! -e "$RUN/vm1" ]
  run ! grep -qE '^(mount|umount) ' "$SHIM_LOG"
}

@test "vm-stop: --force after a stubborn guest removes the store too" {
  md_defined vm1 1024 100
  bash "$S/vm-start" vm1 > /dev/null 2>&1
  touch "$STATE/stubborn"
  run bash "$S/vm-stop" vm1 --timeout 1 --force
  [ "$status" -eq 0 ]
  [ ! -e "$RUN/vm1" ]
}

@test "vm-stop: a guest that did not shut off keeps its store (it still runs)" {
  md_defined vm1 1024 100
  bash "$S/vm-start" vm1 > /dev/null 2>&1
  touch "$STATE/stubborn"
  run bash "$S/vm-stop" vm1 --timeout 1
  [ "$status" -eq 1 ]
  [ -e "$RUN/vm1/MIB" ]
}

@test "vm-stop: a store that cannot be removed is said, with exit 1, and the line VM shut off is not printed" {
  md_defined vm1 1024 100
  echo "shut off" > "$STATE/dom.vm1"
  mkdir -p "$RUN/vm1/d2"
  echo odd > "$RUN/vm1/d2/other"
  run bash "$S/vm-stop" vm1
  [ "$status" -eq 1 ]
  [[ "$output" == *"its memory disk store could not be removed completely"* ]]
  [[ "$output" != *"VM vm1 shut off"* ]]
}

@test "vm-stop: a guest with no store behaves as it did (calls and last line)" {
  md_defined vm1 1024
  p3_20_fake_dom vm1 running
  : > "$SHIM_LOG"
  run bash "$S/vm-stop" vm1
  [ "$status" -eq 0 ]
  [ "$(p3_20_virsh_cmds | paste -sd' ' -)" = "domstate shutdown domstate" ]
  [ ! -e "$RUN" ]
}

@test "vm-undefine: removes the store of a shut off guest" {
  md_defined vm1 1024 100
  bash "$S/vm-start" vm1 > /dev/null 2>&1
  echo "shut off" > "$STATE/dom.vm1"
  run bash "$S/vm-undefine" vm1
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "VM vm1 undefined" ]
  [ ! -e "$RUN/vm1" ]
}

@test "vm-undefine: a guest that is not defined any more has its leftover store removed" {
  mkdir -p "$RUN/vm1/d2"
  echo 100 > "$RUN/vm1/MIB"
  run bash "$S/vm-undefine" vm1
  [ "$status" -eq 0 ]
  [ ! -e "$RUN/vm1" ]
}

@test "vm-undefine: a running guest is refused and keeps its store" {
  md_defined vm1 1024 100
  bash "$S/vm-start" vm1 > /dev/null 2>&1
  run bash "$S/vm-undefine" vm1
  [ "$status" -eq 3 ]
  [ -e "$RUN/vm1/MIB" ]
}

@test "vm-undefine: a store that cannot be removed is exit 1" {
  md_defined vm1 1024 100
  echo "shut off" > "$STATE/dom.vm1"
  mkdir -p "$RUN/vm1/d2"
  echo odd > "$RUN/vm1/d2/other"
  run bash "$S/vm-undefine" vm1
  [ "$status" -eq 1 ]
  [[ "$output" == *"the memory disk store of vm1 could not be removed completely"* ]]
}

@test "the store code of vm-start, vm-stop and vm-undefine is the same text" {
  for f in vm-start vm-stop vm-undefine; do
    sed -n '/^# --- memory disk store/,/^# --- end of the memory disk store/p' "$S/$f" > "$TEST_DIR/block.$f"
    [ -s "$TEST_DIR/block.$f" ]
  done
  cmp "$TEST_DIR/block.vm-start" "$TEST_DIR/block.vm-stop"
  cmp "$TEST_DIR/block.vm-start" "$TEST_DIR/block.vm-undefine"
}

# --- vm-status ---

@test "vm-status: a MEMDISK line per memory disk: target, MiB, and whether its store is there now" {
  md_defined vm1 1024 100 64
  printf ' Target   Source\n------------------\n vda      /dev/md/vm1-disk0\n vdb      %s/vm1/d2/disk.img\n vdc      %s/vm1/d3/disk.img\n' "$RUN" "$RUN" > "$STATE/blk.vm1"
  bash "$S/vm-start" vm1 > /dev/null 2>&1
  run bash "$S/vm-status" vm1
  [ "$status" -eq 0 ]
  [[ "$output" == *"MEMDISK vm1 vdb 100 present"* ]]
  [[ "$output" == *"MEMDISK vm1 vdc 64 present"* ]]
  [ "${lines[-1]}" = "VM vm1 running" ]
  # shut off, marker gone: absent
  bash "$S/vm-stop" vm1 > /dev/null 2>&1
  run bash "$S/vm-status" vm1
  [[ "$output" == *"MEMDISK vm1 vdb 100 absent"* ]]
  [[ "$output" == *"MEMDISK vm1 vdc 64 absent"* ]]
  [ "${lines[-1]}" = "VM vm1 shut off" ]
}

@test "vm-status: a shut off guest says absent even with a marker left; a running one with the marker says present, without it absent" {
  md_defined vm1 1024 100
  printf ' Target   Source\n------------------\n vda      /dev/md/vm1-disk0\n vdb      %s/vm1/d2/disk.img\n' "$RUN" > "$STATE/blk.vm1"
  mkdir -p "$RUN/vm1"
  echo 100 > "$RUN/vm1/MIB"
  run bash "$S/vm-status" vm1
  [[ "$output" == *"MEMDISK vm1 vdb 100 absent"* ]]
  p3_20_fake_dom vm1 running
  run bash "$S/vm-status" vm1
  [[ "$output" == *"MEMDISK vm1 vdb 100 present"* ]]
  rm "$RUN/vm1/MIB"
  run bash "$S/vm-status" vm1
  [[ "$output" == *"MEMDISK vm1 vdb 100 absent"* ]]
}

@test "vm-status: a guest with no memory disk gets no MEMDISK line and no extra call" {
  md_defined vm1 1024
  run bash "$S/vm-status" vm1
  [ "$status" -eq 0 ]
  [[ "$output" != *"MEMDISK"* ]]
}

# --- host-resources and vm-save ---

@test "host-resources: the memory the guests hold counts a running guest's memory disks" {
  md_defined vm1 1024 100
  md_defined vm2 2048
  bash "$S/vm-start" vm1 > /dev/null 2>&1
  bash "$S/vm-start" vm2 > /dev/null 2>&1
  run bash "$S/host-resources"
  [ "$status" -eq 0 ]
  [[ "$output" == *"GUESTS running=2 memory_mib=$((1024 + 100 + 2048))"* ]]
}

@test "vm-save: a guest with a memory disk is refused (3), saying a saved state does not hold it" {
  md_defined vm1 1024 100
  bash "$S/vm-start" vm1 > /dev/null 2>&1
  export HPS_STATE_ROOT="$TEST_DIR/state"
  mkdir -p "$HPS_STATE_ROOT"
  run bash "$S/vm-save" vm1 --state /lab/enc/state/vm1.save
  [ "$status" -eq 3 ]
  [[ "$output" == *"has a disk held in memory, which a saved state does not hold"* ]]
  run ! grep -q '^virsh save' "$SHIM_LOG"
}
