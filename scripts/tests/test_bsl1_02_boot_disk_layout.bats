#!/usr/bin/env bats
#
# Step 13 (the bootstrap layer), stage 1: bootstrap/scripts/boot-disk-layout. The disk layout of "The boot disk"
# for a host with one boot disk and for a mirrored pair, the checks that refuse a disk, and the plan a dry run
# prints. The tools that need root or a block device (sgdisk, wipefs, lsblk, mkfs.*, mdadm, grub-install, mount)
# are shims that record their arguments; the "disks" are directories of facts under $TEST_DIR/disks/<name>.

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/bsl1-02.XXXXXX")"
  export TEST_DIR
  L="$ROOT/bootstrap/scripts/boot-disk-layout"
  BIN="$TEST_DIR/bin"
  mkdir -p "$BIN" "$TEST_DIR/dev/disk/by-id" "$TEST_DIR/disks" "$TEST_DIR/devs"
  export SHIM_LOG="$TEST_DIR/shim.log"
  export SHIM_DISKS="$TEST_DIR/disks"
  : > "$SHIM_LOG"
  # the recording shim: every tool but lsblk
  cat > "$BIN/shim" << 'EOF'
#!/bin/bash
n=$(basename "$0")
printf '%s' "$n" >> "$SHIM_LOG"
for a in "$@"; do printf ' %s' "$a" >> "$SHIM_LOG"; done
printf '\n' >> "$SHIM_LOG"
[[ "${SHIM_FAIL_ON:-}" == "$n" ]] && exit 5
exit 0
EOF
  chmod +x "$BIN/shim"
  for t in sgdisk wipefs udevadm mkfs.vfat mkfs.ext4 mount umount mdadm; do
    ln -s shim "$BIN/$t"
  done
  # grub-install leaves the removable loader on the ESP it is given, as the real one does
  cat > "$BIN/grub-install" << 'EOF2'
#!/bin/bash
printf 'grub-install' >> "$SHIM_LOG"
for a in "$@"; do printf ' %s' "$a" >> "$SHIM_LOG"; done
printf '\n' >> "$SHIM_LOG"
[[ "${SHIM_FAIL_ON:-}" == grub-install ]] && exit 5
for a in "$@"; do
  case "$a" in
    --efi-directory=*)
      mkdir -p "${a#--efi-directory=}/EFI/BOOT"
      [[ -n "${SHIM_NO_LOADER:-}" ]] || printf 'loader' > "${a#--efi-directory=}/EFI/BOOT/BOOTX64.EFI"
      ;;
  esac
done
exit 0
EOF2
  chmod +x "$BIN/grub-install"
  # blockdev: refuses (busy) as many times as $TEST_DIR/busy says, then answers
  cat > "$BIN/blockdev" << 'EOF2'
#!/bin/bash
printf 'blockdev' >> "$SHIM_LOG"
for a in "$@"; do printf ' %s' "$a" >> "$SHIM_LOG"; done
printf '\n' >> "$SHIM_LOG"
n=$(cat "$TEST_DIR/busy" 2> /dev/null || echo 0)
if ((n > 0)); then
  echo $((n - 1)) > "$TEST_DIR/busy"
  echo "blockdev: ioctl error on BLKRRPART: Device or resource busy" >&2
  exit 1
fi
exit 0
EOF2
  chmod +x "$BIN/blockdev"
  export HPS_LAYOUT_REREAD_PAUSE=0
  printf '#!/bin/bash\nexit 1\n' > "$BIN/mountpoint"     # nothing is left mounted: the cleanup at the end finds nothing to unmount
  chmod +x "$BIN/mountpoint"
  # lsblk: answers from $SHIM_DISKS/<device basename>/{type,size,ro,mounts,fstypes,pttype,children}
  cat > "$BIN/lsblk" << 'EOF'
#!/bin/bash
cols=""
dev=""
while (($#)); do
  case "$1" in
    -o | -dnbo) cols=$2; shift 2 ;;
    -nr | -dnr | --) shift ;;
    *) dev=$1; shift ;;
  esac
done
d="$SHIM_DISKS/$(basename "$dev")"
f() { cat "$d/$1" 2> /dev/null || printf '%s' "$2"; }
case "$cols" in
  TYPE,SIZE,RO) echo "$(f type disk) $(f size 300000000000) $(f ro 0)" ;;
  MOUNTPOINTS) f mounts "" ;;
  FSTYPE) f fstypes "" ;;
  PTTYPE) f pttype "" ;;
  PATH,TYPE) echo "$dev disk"; [[ -f "$d/children" ]] && cat "$d/children" ;;
esac
exit 0
EOF
  chmod +x "$BIN/lsblk"
  export PATH="$BIN:$PATH"
  export HPS_DEV_ROOT="$TEST_DIR" HPS_LAYOUT_ALLOW_FILES=1 HPS_LAYOUT_NO_ROOT_CHECK=1 HPS_LAYOUT_MNT="$TEST_DIR/mnt"
  export HPS_LAYOUT_FIRMWARE_DIR="$TEST_DIR/no-efi"
  disk sda ata-HPS_SAS_A_0001 300000000000
  disk sdb ata-HPS_SAS_B_0002 300000000000
  disk sdc wwn-0x5000c500data0001 4000000000000
}

teardown() {
  rm -rf "$TEST_DIR"
}

# disk <dev name> <by-id name> <size bytes>
disk() {
  : > "$TEST_DIR/devs/$1"
  ln -s "$TEST_DIR/devs/$1" "$TEST_DIR/dev/disk/by-id/$2"
  mkdir -p "$TEST_DIR/disks/$1"
  printf '%s' "$3" > "$TEST_DIR/disks/$1/size"
}

@test "one boot disk, dry run: the whole plan is printed, nothing is run, nothing is changed" {
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --firmware efi --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"DRY-RUN nothing was changed"* ]]
  [[ "$output" == *"+ sgdisk --zap-all /dev/disk/by-id/ata-HPS_SAS_A_0001"* ]]
  [[ "$output" == *"-c 1:hps-bios"* && "$output" == *"-c 2:hps-esp"* && "$output" == *"-c 3:hps-boot"* && "$output" == *"-c 4:hps-persist"* && "$output" == *"-c 5:hps-state"* ]]
  [[ "$output" == *"-t 1:ef02"* && "$output" == *"-t 2:ef00"* ]]
  [[ "$output" == *"+ mkfs.vfat -F 32 -n HPS-ESP /dev/disk/by-id/ata-HPS_SAS_A_0001-part2"* ]]
  [[ "$output" == *"+ mkfs.ext4 -F -q -L hps-boot /dev/disk/by-id/ata-HPS_SAS_A_0001-part3"* ]]
  [[ "$output" == *"+ mkfs.ext4 -F -q -L hps-persist /dev/disk/by-id/ata-HPS_SAS_A_0001-part4"* ]]
  [[ "$output" == *"--target=x86_64-efi"*"--removable"* ]]
  [[ "$output" == *"LAYOUT mode=single firmware=efi boot_disks=ata-HPS_SAS_A_0001"* ]]
  [[ "$output" == *"LAYOUT state_device=/dev/disk/by-id/ata-HPS_SAS_A_0001-part5"* ]]
  [[ "$output" == *"LAYOUT persist_device=/dev/disk/by-id/ata-HPS_SAS_A_0001-part4 persist_label=hps-persist"* ]]
  [[ "$output" != *mdadm* ]]
  # the only tools that ran are the read-only ones (lsblk is not recorded)
  [ ! -s "$SHIM_LOG" ]
}

@test "one boot disk: the state part is the rest, in MiB, after the fixed parts" {
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --dry-run
  [ "$status" -eq 0 ]
  # 300000000000 / 1048576 = 286102 MiB; less 1 + 512 + 8192 + 1024 + 2 = 9731
  [[ "$output" == *"-n 5:0:+276371M"* ]]
  [[ "$output" == *"-n 3:0:+8192M"* && "$output" == *"-n 2:0:+512M"* && "$output" == *"-n 4:0:+1024M"* ]]
  [[ "$output" == *"-t 5:8300"* ]]
}

@test "the sizes are options" {
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --dry-run --esp-size 256M --boot-size 4G --persist-size 512M
  [ "$status" -eq 0 ]
  [[ "$output" == *"-n 2:0:+256M"* && "$output" == *"-n 3:0:+4096M"* && "$output" == *"-n 4:0:+512M"* ]]
}

@test "the pair, dry run: identical tables, RAID1 for persist and state, the loader on both disks" {
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --boot-disk ata-HPS_SAS_B_0002 --firmware efi --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"LAYOUT mode=mirror firmware=efi boot_disks=ata-HPS_SAS_A_0001,ata-HPS_SAS_B_0002"* ]]
  # each disk gets its own table, its own ESP and its own boot filesystem
  [[ "$output" == *"+ sgdisk --zap-all /dev/disk/by-id/ata-HPS_SAS_A_0001"* && "$output" == *"+ sgdisk --zap-all /dev/disk/by-id/ata-HPS_SAS_B_0002"* ]]
  [[ "$output" == *"mkfs.vfat -F 32 -n HPS-ESP /dev/disk/by-id/ata-HPS_SAS_A_0001-part2"* ]]
  [[ "$output" == *"mkfs.vfat -F 32 -n HPS-ESP-B /dev/disk/by-id/ata-HPS_SAS_B_0002-part2"* ]]
  [[ "$output" == *"mkfs.ext4 -F -q -L hps-boot /dev/disk/by-id/ata-HPS_SAS_A_0001-part3"* ]]
  [[ "$output" == *"mkfs.ext4 -F -q -L hps-boot-b /dev/disk/by-id/ata-HPS_SAS_B_0002-part3"* ]]
  # persist and state are mirrored across the two disks
  [[ "$output" == *"+ mdadm --create /dev/md/hps-persist --run --level=1 --raid-devices=2 --metadata=1.2 --name=hps-persist --bitmap=internal /dev/disk/by-id/ata-HPS_SAS_A_0001-part4 /dev/disk/by-id/ata-HPS_SAS_B_0002-part4"* ]]
  [[ "$output" == *"+ mdadm --create /dev/md/hps-state --run --level=1 --raid-devices=2 --metadata=1.2 --name=hps-state --bitmap=internal /dev/disk/by-id/ata-HPS_SAS_A_0001-part5 /dev/disk/by-id/ata-HPS_SAS_B_0002-part5"* ]]
  [[ "$output" == *"+ mkfs.ext4 -F -q -L hps-persist /dev/md/hps-persist"* ]]
  [[ "$output" == *"-t 4:fd00"* && "$output" == *"-t 5:fd00"* ]]
  [[ "$output" == *"LAYOUT state_device=/dev/md/hps-state"* ]]
  [[ "$output" == *"LAYOUT boot_partitions=/dev/disk/by-id/ata-HPS_SAS_A_0001-part3,/dev/disk/by-id/ata-HPS_SAS_B_0002-part3"* ]]
  [[ "$output" == *"LAYOUT esp_partitions=/dev/disk/by-id/ata-HPS_SAS_A_0001-part2,/dev/disk/by-id/ata-HPS_SAS_B_0002-part2"* ]]
  [ ! -s "$SHIM_LOG" ]
}

@test "the pair is bootable with either disk absent: each disk has its own loader, ESP and boot filesystem" {
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --boot-disk ata-HPS_SAS_B_0002 --firmware efi --dry-run
  [ "$status" -eq 0 ]
  # disk A: its boot part to mount 1, its ESP to mount 1, grub-install from those onto disk A
  [[ "$output" == *"+ mount /dev/disk/by-id/ata-HPS_SAS_A_0001-part3 $TEST_DIR/mnt/1/boot"* ]]
  [[ "$output" == *"+ mount /dev/disk/by-id/ata-HPS_SAS_A_0001-part2 $TEST_DIR/mnt/1/esp"* ]]
  [[ "$output" == *"+ grub-install --target=x86_64-efi --efi-directory=$TEST_DIR/mnt/1/esp --boot-directory=$TEST_DIR/mnt/1/boot --removable --no-nvram /dev/disk/by-id/ata-HPS_SAS_A_0001"* ]]
  # disk B likewise, from its own parts, so the loader on B never reads A
  [[ "$output" == *"+ mount /dev/disk/by-id/ata-HPS_SAS_B_0002-part3 $TEST_DIR/mnt/2/boot"* ]]
  [[ "$output" == *"+ mount /dev/disk/by-id/ata-HPS_SAS_B_0002-part2 $TEST_DIR/mnt/2/esp"* ]]
  [[ "$output" == *"+ grub-install --target=x86_64-efi --efi-directory=$TEST_DIR/mnt/2/esp --boot-directory=$TEST_DIR/mnt/2/boot --removable --no-nvram /dev/disk/by-id/ata-HPS_SAS_B_0002"* ]]
  # --removable: the firmware finds the loader by the fallback path on whichever ESP is present; no NVRAM entry is needed
  [ "$(grep -c '^+ grub-install' <<< "$output")" -eq 2 ]
}

@test "BIOS firmware: grub for the PC target is installed on each whole disk, no ESP is mounted" {
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --boot-disk ata-HPS_SAS_B_0002 --firmware bios --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"+ grub-install --target=i386-pc --boot-directory=$TEST_DIR/mnt/1/boot /dev/disk/by-id/ata-HPS_SAS_A_0001"* ]]
  [[ "$output" == *"+ grub-install --target=i386-pc --boot-directory=$TEST_DIR/mnt/2/boot /dev/disk/by-id/ata-HPS_SAS_B_0002"* ]]
  [[ "$output" != *"x86_64-efi"* && "$output" != *"/esp "*"mount"* ]]
  # both partitions of both firmware kinds are made either way
  [[ "$output" == *"-c 1:hps-bios"* && "$output" == *"-c 2:hps-esp"* ]]
}

@test "firmware auto: EFI when /sys/firmware/efi is there, else BIOS" {
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --dry-run
  [[ "$output" == *"firmware=bios"* ]]
  mkdir "$TEST_DIR/no-efi"
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --dry-run
  [[ "$output" == *"firmware=efi"* ]]
}

@test "the pair's tables are the same size: the smaller disk decides" {
  rm "$TEST_DIR/dev/disk/by-id/ata-HPS_SAS_B_0002"
  disk sdb ata-HPS_SAS_B_0002 200000000000
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --boot-disk ata-HPS_SAS_B_0002 --dry-run
  [ "$status" -eq 0 ]
  # 200000000000 / 1048576 = 190734 MiB less 9731 = 181003
  [ "$(grep -c -- '-n 5:0:+181003M' <<< "$output")" -eq 2 ]
}

@test "the smaller disk decides whichever is named first" {
  rm "$TEST_DIR/dev/disk/by-id/ata-HPS_SAS_B_0002"
  disk sdb ata-HPS_SAS_B_0002 200000000000
  run bash "$L" --boot-disk ata-HPS_SAS_B_0002 --boot-disk ata-HPS_SAS_A_0001 --dry-run
  [ "$status" -eq 0 ]
  [ "$(grep -c -- '-n 5:0:+181003M' <<< "$output")" -eq 2 ]
}

@test "a data disk is never touched: it is in no command of the plan" {
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --boot-disk ata-HPS_SAS_B_0002 --data-disk wwn-0x5000c500data0001 --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" != *wwn-0x5000c500data0001* ]]
  [[ "$output" != *sdc* ]]
  # every device path in a command is a boot disk, a part of one, or one of the two RAID devices
  while IFS= read -r line; do
    for w in $line; do
      case "$w" in
        /dev/disk/by-id/ata-HPS_SAS_A_0001 | /dev/disk/by-id/ata-HPS_SAS_A_0001-part[1-5] | /dev/disk/by-id/ata-HPS_SAS_B_0002 | /dev/disk/by-id/ata-HPS_SAS_B_0002-part[1-5] | /dev/md/hps-persist | /dev/md/hps-state) ;;
        /dev/*) echo "unexpected device in the plan: $w" >&2; false ;;
      esac
    done
  done < <(grep '^+ ' <<< "$output")
}

@test "a boot disk that is also a data disk is refused, by name and by device" {
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --data-disk ata-HPS_SAS_A_0001 --dry-run
  [ "$status" -eq 3 ]
  [[ "$output" == *"also named as a data disk"* ]]
  ln -s "$TEST_DIR/devs/sda" "$TEST_DIR/dev/disk/by-id/wwn-0xalias-of-a"
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --data-disk wwn-0xalias-of-a --dry-run
  [ "$status" -eq 3 ]
  [[ "$output" == *"also named as a data disk"* ]]
}

@test "names that are not a whole disk of /dev/disk/by-id are refused" {
  run bash "$L" --boot-disk sda --dry-run
  [ "$status" -eq 3 ]
  [[ "$output" == *"is not a disk of this host"* ]]
  run bash "$L" --boot-disk /dev/sda --dry-run
  [ "$status" -eq 3 ]
  [[ "$output" == *"not a stable disk id"* ]]
  run bash "$L" --boot-disk ../../../etc/passwd --dry-run
  [ "$status" -eq 3 ]
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001-part3 --dry-run
  [ "$status" -eq 3 ]
  [[ "$output" == *"is a partition, not a whole disk"* ]]
  run bash "$L" --boot-disk ata-NO_SUCH_DISK --dry-run
  [ "$status" -eq 3 ]
  [[ "$output" == *"is not a disk of this host"* ]]
  [ ! -s "$SHIM_LOG" ]
}

@test "the full path of a by-id name is taken for the name" {
  run bash "$L" --boot-disk /dev/disk/by-id/ata-HPS_SAS_A_0001 --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"boot_disks=ata-HPS_SAS_A_0001"* ]]
}

@test "one disk named twice, or two names for one device, is refused" {
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --boot-disk ata-HPS_SAS_A_0001 --dry-run
  [ "$status" -eq 3 ]
  [[ "$output" == *"are one disk"* ]]
  ln -s "$TEST_DIR/devs/sda" "$TEST_DIR/dev/disk/by-id/wwn-0xalias-of-a"
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --boot-disk wwn-0xalias-of-a --dry-run
  [ "$status" -eq 3 ]
  [[ "$output" == *"are one disk"* ]]
}

@test "no boot disk, or three, is a usage error" {
  run bash "$L" --dry-run
  [ "$status" -eq 2 ]
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --boot-disk ata-HPS_SAS_B_0002 --boot-disk wwn-0x5000c500data0001 --dry-run
  [ "$status" -eq 2 ]
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --firmware sparc --dry-run
  [ "$status" -eq 2 ]
}

@test "a disk with a partition table it did not write is refused without --first-deployment, and wiped with it" {
  printf 'gpt' > "$TEST_DIR/disks/sda/pttype"
  printf '/dev/sda1 part\n/dev/sda2 part\n' > "$TEST_DIR/disks/sda/children"
  printf 'ext4\nvfat\n' > "$TEST_DIR/disks/sda/fstypes"
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --dry-run
  [ "$status" -eq 3 ]
  [[ "$output" == *"that this script did not write"* && "$output" == *"--first-deployment"* ]]
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --dry-run --first-deployment
  [ "$status" -eq 0 ]
  # every signature of the parts, then of the disk, then the table
  [[ "$output" == *"+ wipefs --all --force /dev/sda1"* && "$output" == *"+ wipefs --all --force /dev/sda2"* ]]
  [[ "$output" == *"+ wipefs --all --force /dev/disk/by-id/ata-HPS_SAS_A_0001"* ]]
  first=$(grep -n '^+ wipefs --all --force /dev/sda1' <<< "$output" | cut -d: -f1)
  zap=$(grep -n '^+ sgdisk --zap-all' <<< "$output" | cut -d: -f1)
  [ "$first" -lt "$zap" ]
}

@test "a blank disk needs no flag; the second disk of a pair is checked too" {
  printf 'dos' > "$TEST_DIR/disks/sdb/pttype"
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --boot-disk ata-HPS_SAS_B_0002 --dry-run
  [ "$status" -eq 3 ]
  [[ "$output" == *"ata-HPS_SAS_B_0002 holds a dos partition table"* ]]
}

@test "a pool label is refused, and --first-deployment does not override it" {
  printf 'zfs_member\n' > "$TEST_DIR/disks/sda/fstypes"
  printf 'gpt' > "$TEST_DIR/disks/sda/pttype"
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --dry-run
  [ "$status" -eq 3 ]
  [[ "$output" == *"pool label (zfs_member)"* ]]
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --dry-run --first-deployment
  [ "$status" -eq 3 ]
  [[ "$output" == *"does not override"* ]]
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --dry-run --first-deployment --data-disk wwn-0x5000c500data0001
  [ "$status" -eq 3 ]
}

@test "a disk that is mounted or in swap is refused, with or without the flag" {
  printf '/\n' > "$TEST_DIR/disks/sda/mounts"
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --dry-run --first-deployment
  [ "$status" -eq 3 ]
  [[ "$output" == *"is in use (mounted or swap"* ]]
  printf '[SWAP]\n' > "$TEST_DIR/disks/sda/mounts"
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --dry-run --first-deployment
  [ "$status" -eq 3 ]
}

# a host deployed before and RAM-booted again: both disks hold the layout, the arrays are assembled, hps-persist is mounted
deployed_pair() {
  local d
  for d in sda sdb; do
    printf 'gpt' > "$TEST_DIR/disks/$d/pttype"
    printf 'vfat\next4\nlinux_raid_member\n' > "$TEST_DIR/disks/$d/fstypes"
    printf '/dev/%s1 part\n/dev/%s4 part\n/dev/md127 raid1\n/dev/%s5 part\n/dev/md126 raid1\n' "$d" "$d" "$d" > "$TEST_DIR/disks/$d/children"
    printf '/hps-persist\n' > "$TEST_DIR/disks/$d/mounts"
  done
}

@test "a deployed host is laid out again with --first-deployment: hps-persist is unmounted, each array wiped and stopped once, then the parts" {
  deployed_pair
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --boot-disk ata-HPS_SAS_B_0002 --dry-run --first-deployment
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(grep -c '^+ umount /hps-persist$' <<< "$output")" -eq 1 ]
  [ "$(grep -c '^+ md_stop /dev/md127$' <<< "$output")" -eq 1 ]
  [ "$(grep -c '^+ md_stop /dev/md126$' <<< "$output")" -eq 1 ]
  [ "$(grep -c '^+ wipefs --all --force /dev/md127$' <<< "$output")" -eq 1 ]
  ln() { grep -n -- "$1" <<< "$output" | head -n 1 | cut -d: -f1; }
  [ "$(ln '^+ umount /hps-persist$')" -lt "$(ln '^+ wipefs --all --force /dev/md127$')" ]
  [ "$(ln '^+ wipefs --all --force /dev/md127$')" -lt "$(ln '^+ md_stop /dev/md127$')" ]
  [ "$(ln '^+ md_stop /dev/md126$')" -lt "$(ln '^+ wipefs --all --force /dev/sda1$')" ]
  [ "$(ln '^+ md_stop /dev/md126$')" -lt "$(ln '^+ sgdisk --zap-all')" ]
}

# mdadm that refuses --stop (the array is held open) as many times as $TEST_DIR/mdbusy says
busy_mdadm() {
  rm -f "$BIN/mdadm"
  cat > "$BIN/mdadm" << 'EOF'
#!/bin/bash
printf 'mdadm' >> "$SHIM_LOG"
for a in "$@"; do printf ' %s' "$a" >> "$SHIM_LOG"; done
printf '\n' >> "$SHIM_LOG"
if [[ "$1" == --stop ]]; then
  n=$(cat "$TEST_DIR/mdbusy" 2> /dev/null || echo 0)
  if ((n > 0)); then
    echo $((n - 1)) > "$TEST_DIR/mdbusy"
    echo "mdadm: Cannot get exclusive access to $2:Perhaps a running process, mounted filesystem or active volume group?" >&2
    exit 1
  fi
fi
exit 0
EOF
  chmod +x "$BIN/mdadm"
}

@test "an array held open just after its wipe is stopped at a later try, each try after a settle" {
  deployed_pair
  busy_mdadm
  printf '2' > "$TEST_DIR/mdbusy"
  run env HPS_LAYOUT_MDSTOP_PAUSE=0 bash "$L" --boot-disk ata-HPS_SAS_A_0001 --boot-disk ata-HPS_SAS_B_0002 --firmware efi --first-deployment
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  # two refusals and a third try for the first array, one try for the second
  [ "$(grep -c '^mdadm --stop /dev/md127$' "$SHIM_LOG")" -eq 3 ]
  [ "$(grep -c '^mdadm --stop /dev/md126$' "$SHIM_LOG")" -eq 1 ]
  [[ "$output" == *"could not be stopped (attempt 2 of 10)"* ]]
  [ "$(sed -n '1,/^mdadm --stop/p' "$SHIM_LOG" | grep -c '^udevadm settle')" -ge 1 ]
  grep -q '^umount /hps-persist$' "$SHIM_LOG"
}

@test "an array that is never let go fails the step after a bounded number of tries, and nothing is wiped after it" {
  deployed_pair
  busy_mdadm
  printf '1000' > "$TEST_DIR/mdbusy"
  run env HPS_LAYOUT_MDSTOP_PAUSE=0 HPS_LAYOUT_MDSTOP_TRIES=3 bash "$L" --boot-disk ata-HPS_SAS_A_0001 --boot-disk ata-HPS_SAS_B_0002 --firmware efi --first-deployment
  [ "$status" -eq 1 ]
  [ "$(grep -c '^mdadm --stop' "$SHIM_LOG")" -eq 3 ]
  [[ "$output" == *"still cannot be stopped after 3 attempts"* && "$output" == *"failed: step "*"md_stop"* ]]
  ! grep -q '^sgdisk' "$SHIM_LOG"
}

@test "a deployed host without --first-deployment is refused, and the refusal names the flag" {
  deployed_pair
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --boot-disk ata-HPS_SAS_B_0002 --dry-run
  [ "$status" -eq 3 ]
  [[ "$output" == *"hps-persist of an earlier deployment"* && "$output" == *"--first-deployment releases it"* ]]
  [[ "$output" != *"+ umount"* ]]
}

@test "hps-persist beside another mount is still refused, with the flag" {
  deployed_pair
  printf '/hps-persist\n/mnt/data\n' > "$TEST_DIR/disks/sda/mounts"
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --boot-disk ata-HPS_SAS_B_0002 --dry-run --first-deployment
  [ "$status" -eq 3 ]
  [[ "$output" == *"is in use (mounted or swap"* ]]
}

@test "a read-only disk, something that is not a whole disk, and a disk too small are refused" {
  printf '1' > "$TEST_DIR/disks/sda/ro"
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --dry-run
  [ "$status" -eq 3 ]
  [[ "$output" == *"is read-only"* ]]
  rm "$TEST_DIR/disks/sda/ro"
  printf 'loop' > "$TEST_DIR/disks/sda/type"
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --dry-run
  [ "$status" -eq 3 ]
  [[ "$output" == *"is a 'loop', not a whole disk"* ]]
  rm "$TEST_DIR/disks/sda/type"
  printf '20000000000' > "$TEST_DIR/disks/sda/size"
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --dry-run
  [ "$status" -eq 3 ]
  [[ "$output" == *"less than the 16384 MiB it needs"* ]]
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --dry-run --min-state 4G
  [ "$status" -eq 0 ]
}

@test "one refused disk of two refuses the whole plan: nothing is printed as a plan" {
  printf 'gpt' > "$TEST_DIR/disks/sdb/pttype"
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --boot-disk ata-HPS_SAS_B_0002 --dry-run
  [ "$status" -eq 3 ]
  [[ "$output" != *"+ sgdisk"* ]]
}

@test "a missing tool is exit 4 and named, in a dry run too" {
  rm "$BIN/sgdisk"
  run env PATH="$BIN:/usr/bin:/bin" bash "$L" --boot-disk ata-HPS_SAS_A_0001 --dry-run
  [ "$status" -eq 4 ]
  [[ "$output" == *"missing tools: sgdisk"* ]]
  ln -s shim "$BIN/sgdisk"
  rm "$BIN/mdadm"
  run env PATH="$BIN:/usr/bin:/bin" bash "$L" --boot-disk ata-HPS_SAS_A_0001 --dry-run
  [ "$status" -eq 0 ]
  run env PATH="$BIN:/usr/bin:/bin" bash "$L" --boot-disk ata-HPS_SAS_A_0001 --boot-disk ata-HPS_SAS_B_0002 --dry-run
  [ "$status" -eq 4 ]
  [[ "$output" == *"missing tools: mdadm"* ]]
}

@test "a real run (shims) runs the plan in order and prints the same plan the dry run printed" {
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --boot-disk ata-HPS_SAS_B_0002 --firmware efi --dry-run
  plan=$(grep '^+ ' <<< "$output" | sed 's/^+ //')
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --boot-disk ata-HPS_SAS_B_0002 --firmware efi
  [ "$status" -eq 0 ]
  [[ "$output" != *DRY-RUN* ]]
  [ "$(grep '^+ ' <<< "$output" | sed 's/^+ //')" == "$plan" ]
  # the shims recorded the commands in the plan's order (the plan words are quoted, the log's are not: compare names)
  [ "$(awk '{print $1}' "$SHIM_LOG" | tr '\n' ' ')" == "$(awk '$1 != "mkdir" && $1 != "check_esp_loader" {if ($1 == "rereadpt") print "udevadm blockdev"; else print $1}' <<< "$plan" | tr '\n' ' ')" ]
  # sgdisk runs before any mkfs of the same disk, mdadm after the tables, grub-install last
  [ "$(awk '{print $1}' "$SHIM_LOG" | grep -n '^sgdisk' | head -n 1 | cut -d: -f1)" -lt "$(awk '{print $1}' "$SHIM_LOG" | grep -n '^mkfs' | head -n 1 | cut -d: -f1)" ]
  [ "$(awk '{print $1}' "$SHIM_LOG" | grep -n '^mdadm' | head -n 1 | cut -d: -f1)" -gt "$(awk '{print $1}' "$SHIM_LOG" | grep -n '^sgdisk' | tail -n 1 | cut -d: -f1)" ]
  [ "$(awk '{print $1}' "$SHIM_LOG" | grep -n '^grub-install' | head -n 1 | cut -d: -f1)" -gt "$(awk '{print $1}' "$SHIM_LOG" | grep -n '^mdadm' | tail -n 1 | cut -d: -f1)" ]
}

@test "the partition table re-read waits for udev and is retried while the kernel says busy" {
  printf '3' > "$TEST_DIR/busy"
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --firmware efi
  [ "$status" -eq 0 ]
  # three refusals and a fourth try that passes: four blockdev calls for the one disk, each after a settle
  [ "$(grep -c '^blockdev --rereadpt' "$SHIM_LOG")" -eq 4 ]
  [[ "$output" == *"attempt 3 of 10"* ]]
  [ "$(awk '{print $1}' "$SHIM_LOG" | sed -n '1,/^blockdev/p' | grep -c '^udevadm')" -ge 1 ]
}

@test "the partition table re-read is bounded: a kernel that never lets go fails the step, says why, and runs nothing after" {
  printf '1000' > "$TEST_DIR/busy"
  run env HPS_LAYOUT_REREAD_TRIES=4 bash "$L" --boot-disk ata-HPS_SAS_A_0001 --firmware efi
  [ "$status" -eq 1 ]
  [ "$(grep -c '^blockdev --rereadpt' "$SHIM_LOG")" -eq 4 ]
  [[ "$output" == *"still refuses to re-read the partition table"*"after 4 attempts"* ]]
  [[ "$output" == *"failed: step "*"rereadpt"* ]]
  ! grep -q '^mkfs' "$SHIM_LOG"
}

@test "the plan shows the re-read as one step, ahead of the filesystems" {
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --firmware efi --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"+ rereadpt /dev/disk/by-id/ata-HPS_SAS_A_0001"* ]]
  r=$(grep -n '^+ rereadpt' <<< "$output" | cut -d: -f1)
  m=$(grep -n '^+ mkfs.vfat' <<< "$output" | cut -d: -f1)
  [ "$r" -lt "$m" ]
}

@test "the loader is checked on each ESP before it is unmounted: BOOTX64.EFI is there, or the run fails" {
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --boot-disk ata-HPS_SAS_B_0002 --firmware efi --dry-run
  [ "$(grep -c '^+ check_esp_loader' <<< "$output")" -eq 2 ]
  g=$(grep -n '^+ grub-install' <<< "$output" | head -n 1 | cut -d: -f1)
  c=$(grep -n '^+ check_esp_loader' <<< "$output" | head -n 1 | cut -d: -f1)
  u=$(grep -n '^+ umount .*/esp' <<< "$output" | head -n 1 | cut -d: -f1)
  [ "$g" -lt "$c" ]
  [ "$c" -lt "$u" ]
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --boot-disk ata-HPS_SAS_B_0002 --firmware efi
  [ "$status" -eq 0 ]
  [[ "$output" == *"loader present: EFI/BOOT/BOOTX64.EFI"* ]]
  rm -rf "$TEST_DIR/mnt"
  run env SHIM_NO_LOADER=1 bash "$L" --boot-disk ata-HPS_SAS_A_0001 --firmware efi
  [ "$status" -eq 1 ]
  [[ "$output" == *"BOOTX64.EFI is not there"* ]]
  [[ "$output" == *"failed: step "*"check_esp_loader"* ]]
}

@test "BIOS firmware: no loader file is looked for on an ESP" {
  run bash "$L" --boot-disk ata-HPS_SAS_A_0001 --firmware bios --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" != *check_esp_loader* ]]
}

@test "a command that fails stops the run, says which step and which disks, and runs nothing after" {
  run env SHIM_FAIL_ON=mkfs.ext4 bash "$L" --boot-disk ata-HPS_SAS_A_0001
  [ "$status" -eq 1 ]
  [[ "$output" == *"failed: step "*"mkfs.ext4"* ]]
  [[ "$output" == *"ata-HPS_SAS_A_0001"* ]]
  ! grep -q '^grub-install' "$SHIM_LOG"
}

@test "a real run is refused for a user that is not root" {
  [ "$(id -u)" -ne 0 ] || skip "run as root"
  run env -u HPS_LAYOUT_NO_ROOT_CHECK bash "$L" --boot-disk ata-HPS_SAS_A_0001
  [ "$status" -eq 3 ]
  [[ "$output" == *"runs as root (use --dry-run to see the plan)"* ]]
  [ ! -s "$SHIM_LOG" ]
  run env -u HPS_LAYOUT_NO_ROOT_CHECK bash "$L" --boot-disk ata-HPS_SAS_A_0001 --dry-run
  [ "$status" -eq 0 ]
}

@test "the script names no address and no site: it is generic" {
  ! grep -nE '\b10\.125\.|192\.168\.(62|125)\.' "$L"
}
