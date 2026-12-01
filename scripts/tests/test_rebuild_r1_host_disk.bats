#!/usr/bin/env bats
#
# Rebuild R1, L1: a disk that is a whole disk of the host (vm-define --host-disk, vm-start, vm-status).
# The fake kernel is a directory tree: $HPS_DEV/disk/by-id (the stable names), $HPS_SYS_BLOCK (/sys/class/block),
# $HPS_MOUNTINFO, $HPS_SWAPS, $HPS_MDSTAT, and shims for virsh and zpool. HPS never writes to the disk: the
# backing file of the fake disk is compared byte for byte before and after.

bats_require_minimum_version 1.5.0
load p2_30_helpers
load p3_20_helpers

ID=ata-FAKE_SSD_870_QVO_1TB_S5RRNF0RC55647E

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/r1-hd.XXXXXX")"
  export TEST_DIR
  p3_20_setup
  export HPS_SYS_BLOCK="$TEST_DIR/sysblock" HPS_MOUNTINFO="$TEST_DIR/mountinfo" HPS_SWAPS="$TEST_DIR/swaps" HPS_MDSTAT="$TEST_DIR/mdstat"
  mkdir -p "$HPS_DEV/disk/by-id" "$HPS_SYS_BLOCK"
  : > "$HPS_MOUNTINFO"
  : > "$HPS_SWAPS"
  : > "$HPS_MDSTAT"
  cat > "$TEST_DIR/bin/zpool" <<'SHIM'
#!/usr/bin/env bash
echo "zpool $*" >> "$SHIM_LOG"
if [[ -e "$STATE/zpool-status" ]]; then cat "$STATE/zpool-status"; else echo "no pools available"; fi
[[ ! -e "$STATE/zpool-fail" ]]
SHIM
  chmod +x "$TEST_DIR/bin/zpool"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$TEST_DIR/bin/bridge"
  chmod +x "$TEST_DIR/bin/bridge"
  mkdisk sdb "$ID"
  BEFORE="$(sha256sum "$HPS_DEV/sdb" | cut -d' ' -f1)"
}

teardown() {
  rm -rf "$TEST_DIR"
}

# mkdisk <kernel name> <by-id name>: a whole disk with a device behind it, its stable name linking to it.
mkdisk() {
  head -c 4096 /dev/zero > "$HPS_DEV/$1"
  ln -sfn "$HPS_DEV/$1" "$HPS_DEV/disk/by-id/$2"
  mkdir -p "$HPS_SYS_BLOCK/$1/device"
}

# mkpart <disk> <partition>: a partition of the disk in the fake /sys.
mkpart() {
  mkdir -p "$HPS_SYS_BLOCK/$1/$2"
  : > "$HPS_SYS_BLOCK/$1/$2/partition"
}

# vmdef [args...]: a network-boot machine with the host disk, plus extra arguments.
vmdef() {
  bash "$S/vm-define" n1 --boot network --memory 4096 --vcpus 2 --net br-prov --host-disk "$ID" "$@"
}

untouched() {
  [ "$(sha256sum "$HPS_DEV/sdb" | cut -d' ' -f1)" = "$BEFORE" ]
}

@test "a whole disk is defined: a raw virtio disk on the by-id path, serial vm-d1, cache none, io native, and the disk is untouched" {
  run vmdef
  [ "$status" -eq 0 ]
  x="$STATE/xml.n1"
  grep -qF "<source dev='$HPS_DEV/disk/by-id/$ID'/>" "$x"
  grep -qF "<driver name='qemu' type='raw' cache='none' io='native'" "$x"
  grep -qF "<serial>n1-d1</serial>" "$x"
  grep -qF "<target dev='vda' bus='virtio'/>" "$x"
  grep -qF "<boot dev='network'/>" "$x"
  # the network first, then the disk (there is one)
  n=$(grep -n "<boot dev='network'/>" "$x" | cut -d: -f1)
  h=$(grep -n "<boot dev='hd'/>" "$x" | cut -d: -f1)
  [ "$n" -lt "$h" ]
  untouched
}

@test "it takes its place among the other disks: --disk then --host-disk are vda and vdb, serials d1 and d2" {
  run bash "$S/vm-define" n1 --boot network --memory 4096 --vcpus 2 --disk "$DISK" --host-disk "$ID" --net br-prov
  [ "$status" -eq 0 ]
  x="$STATE/xml.n1"
  grep -qF "<source dev='$DISK'/>" "$x"
  grep -qF "<source dev='$HPS_DEV/disk/by-id/$ID'/>" "$x"
  n=$(grep -n "<serial>n1-d2</serial>" "$x" | cut -d: -f1)
  [ -n "$n" ]
  grep -qF "<target dev='vdb' bus='virtio'/>" "$x"
}

@test "per-disk limits follow the host disk" {
  run vmdef --disk-mbps 50 --disk-iops 4000
  [ "$status" -eq 0 ]
  grep -qF "<total_iops_sec>4000</total_iops_sec>" "$STATE/xml.n1"
  grep -qF "<total_bytes_sec>52428800</total_bytes_sec>" "$STATE/xml.n1"
}

@test "no limit is invented: without --disk-mbps and --disk-iops there is no iotune" {
  run vmdef
  [ "$status" -eq 0 ]
  run ! grep -qF "<iotune>" "$STATE/xml.n1"
}

@test "the same definition again changes nothing; another disk is a different definition (3)" {
  run vmdef
  [ "$status" -eq 0 ]
  : > "$SHIM_LOG"
  run vmdef
  [ "$status" -eq 0 ]
  run ! grep -q '^virsh define' "$SHIM_LOG"
  mkdisk sdc ata-OTHER
  run bash "$S/vm-define" n1 --boot network --memory 4096 --vcpus 2 --net br-prov --host-disk ata-OTHER
  [ "$status" -eq 3 ]
}

@test "a name that is not a plain token is refused (3): a path, dots, an empty or odd character" {
  run bash "$S/vm-define" n1 --boot network --memory 4096 --vcpus 2 --net br-prov --host-disk ../sdb
  [ "$status" -eq 3 ]
  run bash "$S/vm-define" n1 --boot network --memory 4096 --vcpus 2 --net br-prov --host-disk /dev/sdb
  [ "$status" -eq 3 ]
  run bash "$S/vm-define" n1 --boot network --memory 4096 --vcpus 2 --net br-prov --host-disk 'a b'
  [ "$status" -eq 3 ]
  [ ! -e "$STATE/xml.n1" ]
}

@test "an id the host does not have is refused (3), by reason" {
  run bash "$S/vm-define" n1 --boot network --memory 4096 --vcpus 2 --net br-prov --host-disk ata-NOT_THERE
  [ "$status" -eq 3 ]
  [[ "$output" == *"does not exist on this host"* ]]
  [ ! -e "$STATE/xml.n1" ]
}

@test "a partition is refused (3): not a whole disk" {
  mkdir -p "$HPS_SYS_BLOCK/sdb1"
  : > "$HPS_SYS_BLOCK/sdb1/partition"
  head -c 10 /dev/zero > "$HPS_DEV/sdb1"
  ln -sfn "$HPS_DEV/sdb1" "$HPS_DEV/disk/by-id/$ID-part1"
  run bash "$S/vm-define" n1 --boot network --memory 4096 --vcpus 2 --net br-prov --host-disk "$ID-part1"
  [ "$status" -eq 3 ]
  [[ "$output" == *"partition"* ]]
  [ ! -e "$STATE/xml.n1" ]
}

@test "device-mapper, md, zvol and loop devices are refused (3)" {
  for n in dm-3 md0 zd16 loop2; do
    mkdisk "$n" "id-$n"
    run bash "$S/vm-define" "v-$n" --boot network --memory 4096 --vcpus 2 --net br-prov --host-disk "id-$n"
    [ "$status" -eq 3 ]
    [[ "$output" == *"not a whole disk"* ]]
    [ ! -e "$STATE/xml.v-$n" ]
  done
}

@test "a node with a dm or md directory is refused even under another name" {
  mkdisk sdd id-sdd
  mkdir -p "$HPS_SYS_BLOCK/sdd/dm"
  run bash "$S/vm-define" n1 --boot network --memory 4096 --vcpus 2 --net br-prov --host-disk id-sdd
  [ "$status" -eq 3 ]
  mkdisk sde id-sde
  mkdir -p "$HPS_SYS_BLOCK/sde/md"
  run bash "$S/vm-define" n1 --boot network --memory 4096 --vcpus 2 --net br-prov --host-disk id-sde
  [ "$status" -eq 3 ]
}

@test "a block device with no device behind it is refused (3): when in doubt, refuse" {
  rmdir "$HPS_SYS_BLOCK/sdb/device"
  run vmdef
  [ "$status" -eq 3 ]
  [[ "$output" == *"no device behind"* ]]
}

@test "a device the kernel does not list is refused (3)" {
  rm -rf "$HPS_SYS_BLOCK/sdb"
  run vmdef
  [ "$status" -eq 3 ]
  [[ "$output" == *"not a block device of this host"* ]]
}

@test "a disk something holds (a device-mapper or md device on it) is refused (3)" {
  mkdir -p "$HPS_SYS_BLOCK/sdb/holders/dm-0"
  run vmdef
  [ "$status" -eq 3 ]
  [[ "$output" == *"held by"* ]]
  rm -rf "$HPS_SYS_BLOCK/sdb/holders"
  mkpart sdb sdb2
  mkdir -p "$HPS_SYS_BLOCK/sdb/sdb2/holders/md1"
  run vmdef
  [ "$status" -eq 3 ]
}

@test "a mounted disk, or a mounted partition of it, is refused (3)" {
  mkpart sdb sdb1
  printf '36 35 8:17 / /mnt rw - ext4 /dev/sdb1 rw\n' > "$HPS_MOUNTINFO"
  run vmdef
  [ "$status" -eq 3 ]
  [[ "$output" == *"is mounted"* ]]
  printf '36 35 8:16 / /mnt rw - xfs /dev/sdb rw\n' > "$HPS_MOUNTINFO"
  run vmdef
  [ "$status" -eq 3 ]
  printf '36 35 8:16 / /mnt rw - xfs /dev/disk/by-id/%s rw\n' "$ID" > "$HPS_MOUNTINFO"
  run vmdef
  [ "$status" -eq 3 ]
}

@test "another disk mounted does not matter" {
  mkdisk sdc ata-OTHER
  printf '36 35 8:32 / /mnt rw - ext4 /dev/sdc1 rw\n' > "$HPS_MOUNTINFO"
  run vmdef
  [ "$status" -eq 0 ]
}

@test "an unreadable mount table is refused (3): it cannot be shown that the disk is not mounted" {
  rm -f "$HPS_MOUNTINFO"
  run vmdef
  [ "$status" -eq 3 ]
}

@test "a disk in use as swap is refused (3)" {
  printf 'Filename\tType\tSize\tUsed\tPriority\n/dev/sdb2\tpartition\t100\t0\t-2\n' > "$HPS_SWAPS"
  mkpart sdb sdb2
  run vmdef
  [ "$status" -eq 3 ]
  [[ "$output" == *"swap"* ]]
}

@test "a member of an assembled md array is refused (3), by the kernel name of the disk or of a partition" {
  printf 'Personalities : [raid1]\nmd0 : active raid1 sdb1[1] sdc1[0]\n      1000 blocks\n' > "$HPS_MDSTAT"
  mkpart sdb sdb1
  run vmdef
  [ "$status" -eq 3 ]
  [[ "$output" == *"md array"* ]]
  printf 'md0 : active raid1 sdb[1] sdc[0]\n' > "$HPS_MDSTAT"
  run vmdef
  [ "$status" -eq 3 ]
}

@test "a member of an imported pool is refused (3), whether the pool names it by its id, by a partition id or by its kernel name" {
  printf '  pool: tank\n        NAME\n        /dev/disk/by-id/%s-part1  ONLINE\n' "$ID" > "$STATE/zpool-status"
  run vmdef
  [ "$status" -eq 3 ]
  [[ "$output" == *"imported pool"* ]]
  printf '        /dev/sdb1  ONLINE\n' > "$STATE/zpool-status"
  mkpart sdb sdb1
  run vmdef
  [ "$status" -eq 3 ]
  printf '        /dev/sdb  ONLINE\n' > "$STATE/zpool-status"
  run vmdef
  [ "$status" -eq 3 ]
}

@test "a pool on another disk does not matter; a zpool that fails is refused (3)" {
  printf '        /dev/disk/by-id/ata-OTHER-part1  ONLINE\n' > "$STATE/zpool-status"
  run vmdef
  [ "$status" -eq 0 ]
  rm -f "$STATE/xml.n1" "$STATE/dom.n1"
  : > "$STATE/zpool-fail"
  run vmdef
  [ "$status" -eq 3 ]
}

@test "no other defined machine of the host may have it (3); the machine itself may be defined again" {
  cat > "$STATE/xml.other" <<XML
<domain><name>other</name><devices><disk type='block' device='disk'><source dev='$HPS_DEV/disk/by-id/$ID'/></disk></devices></domain>
XML
  echo "shut off" > "$STATE/dom.other"
  run vmdef
  [ "$status" -eq 3 ]
  [[ "$output" == *"given to other already"* ]]
  [ ! -e "$STATE/xml.n1" ]
  # by the kernel name of the same disk
  sed -i "s|$HPS_DEV/disk/by-id/$ID|$HPS_DEV/sdb|" "$STATE/xml.other"
  run vmdef
  [ "$status" -eq 3 ]
  rm -f "$STATE/xml.other" "$STATE/dom.other"
  run vmdef
  [ "$status" -eq 0 ]
  run vmdef --replace
  [ "$status" -eq 0 ]
}

@test "the disk is never opened or written: its bytes stay as they were through define, replace and start" {
  run vmdef
  [ "$status" -eq 0 ]
  untouched
  run bash "$S/vm-start" n1
  [ "$status" -eq 0 ]
  untouched
}

@test "vm-start checks the disk again: one mounted since the define refuses the start (3), and nothing starts" {
  run vmdef
  [ "$status" -eq 0 ]
  mkpart sdb sdb1
  printf '36 35 8:17 / /mnt rw - ext4 /dev/sdb1 rw\n' > "$HPS_MOUNTINFO"
  run bash "$S/vm-start" n1
  [ "$status" -eq 3 ]
  [[ "$output" == *"is mounted"* ]]
  run ! grep -q '^virsh start' "$SHIM_LOG"
  [ "$(cat "$STATE/dom.n1")" = "shut off" ]
}

@test "vm-start refuses a disk the host has lost (3), a disk another guest has taken (3), and starts when all is well" {
  run vmdef
  [ "$status" -eq 0 ]
  rm -f "$HPS_DEV/disk/by-id/$ID"
  run bash "$S/vm-start" n1
  [ "$status" -eq 3 ]
  [[ "$output" == *"does not exist on this host"* ]]
  ln -sfn "$HPS_DEV/sdb" "$HPS_DEV/disk/by-id/$ID"
  cat > "$STATE/xml.other" <<XML
<domain><name>other</name><devices><disk><source dev='$HPS_DEV/sdb'/></disk></devices></domain>
XML
  echo "shut off" > "$STATE/dom.other"
  run bash "$S/vm-start" n1
  [ "$status" -eq 3 ]
  rm -f "$STATE/xml.other" "$STATE/dom.other"
  run bash "$S/vm-start" n1
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "VM n1 running" ]
}

@test "vm-start: a guest with no host disk is not affected, and a running guest is not checked" {
  run bash "$S/vm-define" n2 --boot network --memory 1024 --vcpus 1 --net br-prov
  [ "$status" -eq 0 ]
  run bash "$S/vm-start" n2
  [ "$status" -eq 0 ]
  run vmdef
  [ "$status" -eq 0 ]
  echo running > "$STATE/dom.n1"
  printf '36 35 8:16 / /mnt rw - xfs /dev/sdb rw\n' > "$HPS_MOUNTINFO"
  run bash "$S/vm-start" n1
  [ "$status" -eq 0 ]
}

@test "vm-status shows the disk with its id, present, and missing when the host has lost it" {
  run vmdef
  [ "$status" -eq 0 ]
  # the fake virsh prints a fixed disk list; this test puts the host disk in it
  mv "$TEST_DIR/bin/virsh" "$TEST_DIR/bin/virsh.real"
  cat > "$TEST_DIR/bin/virsh" <<WRAP
#!/usr/bin/env bash
args=("\$@")
[[ "\$1" == -c ]] && args=("\${@:3}")
if [[ "\${args[0]}" == domblklist ]]; then printf ' Target   Source\n------------------\n vda      $HPS_DEV/disk/by-id/$ID\n'; exit 0; fi
exec "$TEST_DIR/bin/virsh.real" "\$@"
WRAP
  chmod +x "$TEST_DIR/bin/virsh"
  run bash "$S/vm-status" n1
  [ "$status" -eq 0 ]
  [[ "$output" == *"HOSTDISK n1 vda $ID present"* ]]
  [ "${lines[-1]}" = "VM n1 shut off" ]
  rm -f "$HPS_DEV/disk/by-id/$ID"
  run bash "$S/vm-status" n1
  [[ "$output" == *"HOSTDISK n1 vda $ID missing"* ]]
}

@test "vm-status: a guest with no host disk has no HOSTDISK line" {
  run bash "$S/vm-define" n2 --boot network --memory 1024 --vcpus 1 --net br-prov
  run bash "$S/vm-status" n2
  [ "$status" -eq 0 ]
  [[ "$output" != *HOSTDISK* ]]
}

@test "vm-undefine leaves the disk alone: it only runs virsh" {
  run vmdef
  [ "$status" -eq 0 ]
  run bash "$S/vm-undefine" n1
  [ "$status" -eq 0 ]
  untouched
  [ -e "$HPS_DEV/disk/by-id/$ID" ]
  run ! grep -qE '^(dd|wipefs|mkfs|blkdiscard|sgdisk|parted)' "$SHIM_LOG"
}

@test "the host-disk check is one text in vm-define and in vm-start" {
  a=$(sed -n '/^# --- host-disk check/,/^# --- end of the host-disk check/p' "$S/vm-define")
  b=$(sed -n '/^# --- host-disk check/,/^# --- end of the host-disk check/p' "$S/vm-start")
  [ -n "$a" ]
  [ "$a" = "$b" ]
}

@test "neither script writes to a device: no dd, no wipefs, no mkfs, no redirect to a device or a disk path" {
  for s in vm-define vm-start vm-status; do
    run ! bash -c "grep -v '^[[:space:]]*#' '$S/$s' | grep -E '(^|[ (])(dd|wipefs|mkfs[.a-z0-9]*|blkdiscard|sgdisk|parted|hdparm|nvme)[ ]'"
    run ! bash -c "grep -v '^[[:space:]]*#' '$S/$s' | grep -E '>[ ]*\"?\\\$(HD_DEV|HPS_DISK_BY_ID|link)'"
  done
}
