#!/usr/bin/env bats
#
# bootstrap/scripts/disk-show: the read of the boot disks of a layer host (hps-bootstrap disk-show HOST). Fakes for
# lsblk, mdadm, mount, umount, findmnt, efibootmgr and grub-editenv; a "mounted" partition is a copy of the fixture
# tree $TEST_DIR/fix/<device name> put in the mount point. Every other tool that could change a disk is a recorder that
# the tests assert was never called.

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/bsl3-04.XXXXXX")"
  export TEST_DIR
  S="$ROOT/bootstrap/scripts/disk-show"
  BIN="$TEST_DIR/bin"
  mkdir -p "$BIN" "$TEST_DIR/fix" "$TEST_DIR/mnt"
  export CALLS="$TEST_DIR/calls.log"
  : > "$CALLS"

  # the tools that would change something: recorders, never expected to run
  for t in sgdisk wipefs mkfs.vfat mkfs.ext4 grub-install cryptsetup blockdev efivar; do
    printf '#!/bin/bash\necho "%s $*" >> "$CALLS"\nexit 0\n' "$t" > "$BIN/$t"
    chmod +x "$BIN/$t"
  done

  cat > "$BIN/lsblk" << 'EOF'
#!/bin/bash
echo "lsblk $*" >> "$CALLS"
if [[ "$1" == -P ]]; then cat "$TEST_DIR/lsblk-P"; else cat "$TEST_DIR/lsblk-table"; fi
EOF
  cat > "$BIN/mdadm" << 'EOF'
#!/bin/bash
echo "mdadm $*" >> "$CALLS"
[[ "$1 $2" == "--detail --scan" ]] || { echo "mdadm: only --detail --scan is allowed here" >&2; exit 9; }
echo "ARRAY /dev/md/hps-persist metadata=1.2 name=bsl:hps-persist UUID=aaaa:bbbb"
echo "ARRAY /dev/md/hps-state metadata=1.2 name=bsl:hps-state UUID=cccc:dddd"
EOF
  # mount -o OPTS DEV DIR: copy the fixture of the device into DIR, and note the options
  cat > "$BIN/mount" << 'EOF'
#!/bin/bash
echo "mount $*" >> "$CALLS"
[[ -n "${MOUNT_FAIL:-}" && "$3" == *"$MOUNT_FAIL" ]] && { echo "mount: wrong fs type, bad option, bad superblock" >&2; exit 32; }
cp -a "$TEST_DIR/fix/$(basename "$3")/." "$4/"
EOF
  cat > "$BIN/umount" << 'EOF'
#!/bin/bash
echo "umount $*" >> "$CALLS"
rm -rf "${1:?}"/*
EOF
  cat > "$BIN/findmnt" << 'EOF'
#!/bin/bash
echo "findmnt $*" >> "$CALLS"
dev=$3
[[ -f "$TEST_DIR/already-mounted/$(basename "$dev")" ]] && cat "$TEST_DIR/already-mounted/$(basename "$dev")"
exit 0
EOF
  cat > "$BIN/efibootmgr" << 'EOF'
#!/bin/bash
echo "efibootmgr $*" >> "$CALLS"
[[ "$1" == -v ]] || { echo "efibootmgr: only -v is allowed here" >&2; exit 9; }
echo "BootCurrent: 0002"
echo "BootOrder: 0002,0000"
echo "Boot0002* UEFI PXEv4 (MAC:525400BC034F)	PciRoot(0x0)/Pci(0x1,0x0)"
EOF
  cat > "$BIN/grub-editenv" << 'EOF'
#!/bin/bash
echo "grub-editenv $*" >> "$CALLS"
[[ "$2" == list ]] || { echo "grub-editenv: only list is allowed here" >&2; exit 9; }
echo "saved_entry=slot1"
echo "next_entry="
EOF
  chmod +x "$BIN"/lsblk "$BIN"/mdadm "$BIN"/mount "$BIN"/umount "$BIN"/findmnt "$BIN"/efibootmgr "$BIN"/grub-editenv
  export PATH="$BIN:$PATH"

  # the two disks of a mirrored pair, as lsblk -P and as the table
  : > "$TEST_DIR/lsblk-P"
  for x in a b; do
    cat >> "$TEST_DIR/lsblk-P" << EOF
PATH="/dev/vd$x" TYPE="disk" FSTYPE="" LABEL="" PARTLABEL="" PARTTYPE=""
PATH="/dev/vd${x}1" TYPE="part" FSTYPE="" LABEL="" PARTLABEL="hps-bios" PARTTYPE="21686148-6449-6e6f-744e-656564454649"
PATH="/dev/vd${x}2" TYPE="part" FSTYPE="vfat" LABEL="HPS-ESP" PARTLABEL="hps-esp" PARTTYPE="C12A7328-F81F-11D2-BA4B-00A0C93EC93B"
PATH="/dev/vd${x}3" TYPE="part" FSTYPE="ext4" LABEL="hps-boot" PARTLABEL="hps-boot" PARTTYPE="0fc63daf-8483-4772-8e79-3d69d8477de4"
PATH="/dev/vd${x}4" TYPE="part" FSTYPE="linux_raid_member" LABEL="bsl:hps-persist" PARTLABEL="hps-persist" PARTTYPE="a19d880f-05fc-4d3b-a006-743f0f84911e"
PATH="/dev/vd${x}5" TYPE="part" FSTYPE="linux_raid_member" LABEL="bsl:hps-state" PARTLABEL="hps-state" PARTTYPE="a19d880f-05fc-4d3b-a006-743f0f84911e"
EOF
  done
  # the second disk's labels end in -B
  sed -i '/vdb2/ s/HPS-ESP"/HPS-ESP-B"/; /vdb3/ s/LABEL="hps-boot"/LABEL="hps-boot-b"/' "$TEST_DIR/lsblk-P"
  printf 'NAME SIZE TYPE FSTYPE LABEL PARTLABEL PARTTYPE SERIAL MOUNTPOINTS\nvda 32G disk bsltest-1-d1\nvdb 32G disk bsltest-1-d2\n' > "$TEST_DIR/lsblk-table"

  for v in vda2 vdb2; do
    mkdir -p "$TEST_DIR/fix/$v/EFI/BOOT"
    printf 'loader-bytes' > "$TEST_DIR/fix/$v/EFI/BOOT/BOOTX64.EFI"
    printf 'search --no-floppy --fs-uuid --set=root 1111-2222\nset prefix=($root)/grub\nconfigfile $prefix/grub.cfg\n' > "$TEST_DIR/fix/$v/EFI/BOOT/grub.cfg"
  done
  for v in vda3 vdb3; do
    mkdir -p "$TEST_DIR/fix/$v/slots/1" "$TEST_DIR/fix/$v/grub"
    printf 'abcdef012345\n' > "$TEST_DIR/fix/$v/slots/1/VERSION"
    printf 'GRUB-ENV-BINARY' > "$TEST_DIR/fix/$v/grub/grubenv"
    printf 'menuentry "HPS bootstrap abcdef012345 (slot 1)" --id slot1 {\n  linux /slots/1/vmlinuz boot=live hps.ips=10.100.1.1\n  initrd /slots/1/initrd\n}\nset secret_looking=nothing\n' > "$TEST_DIR/fix/$v/grub/grub.cfg"
  done
  # a state volume and a key file that must never be read
  mkdir -p "$TEST_DIR/fix/md-state"
  printf 'KEY-MATERIAL-MUST-NOT-APPEAR' > "$TEST_DIR/fix/md-state/state.jwe"

  mkdir -p "$TEST_DIR/efi"
  printf 'BOOT_IMAGE=/slots/1/vmlinuz boot=live live-media=/dev/disk/by-label/hps-boot live-media-path=/slots/1 hps.ips=10.100.1.1 hps.mac=52:54:00:bc:03:4f console=ttyS0 quiet splash secret=x\n' > "$TEST_DIR/cmdline"
  printf 'Personalities : [raid1]\nmd126 : active raid1 vdb4[1] vda4[0]\n      1046528 blocks super 1.2 [2/2] [UU]\n' > "$TEST_DIR/mdstat"
  export HPS_DISKSHOW_NO_ROOT_CHECK=1 HPS_DISKSHOW_MNT="$TEST_DIR/mnt/run" HPS_DISKSHOW_EFI_DIR="$TEST_DIR/efi"
  export HPS_DISKSHOW_MDSTAT="$TEST_DIR/mdstat" HPS_DISKSHOW_CMDLINE="$TEST_DIR/cmdline"
}

# never <grep args>: fails the test when the pattern is found (a mid-test "! cmd" does not)
never() {
  if grep -q "$@"; then
    echo "unexpected match: $*" >&2
    return 1
  fi
}

teardown() {
  rm -rf "$TEST_DIR"
}

@test "it prints every section: host, devices, md, each ESP, each boot partition and the firmware entries" {
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"== host =="*"firmware: efi"* ]]
  [[ "$output" == *"== lsblk =="*"bsltest-1-d1"*"bsltest-1-d2"* ]]
  [[ "$output" == *"== md =="*"ARRAY /dev/md/hps-persist"*"ARRAY /dev/md/hps-state"* ]]
  [[ "$output" == *"md126 : active raid1 vdb4[1] vda4[0]"* ]]
  [[ "$output" == *"== esp /dev/vda2 =="* && "$output" == *"== esp /dev/vdb2 =="* ]]
  [[ "$output" == *"== boot /dev/vda3 =="* && "$output" == *"== boot /dev/vdb3 =="* ]]
  [[ "$output" == *"== efibootmgr =="*"Boot0002* UEFI PXEv4"* ]]
}

@test "each ESP: the files under EFI/ with their sizes, and the text of every grub.cfg" {
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"12 BOOT/BOOTX64.EFI"* ]]
  [[ "$output" == *"BOOT/grub.cfg"* ]]
  [[ "$output" == *"-- EFI/BOOT/grub.cfg (first 100 lines)"* ]]
  [[ "$output" == *"search --no-floppy --fs-uuid --set=root 1111-2222"* ]]
  [ "$(grep -c -- '-- EFI/BOOT/grub.cfg' <<< "$output")" -eq 2 ]
}

@test "an ESP with no loader says so: no EFI directory, and no grub.cfg" {
  rm -rf "$TEST_DIR/fix/vda2/EFI"
  mkdir -p "$TEST_DIR/fix/vda2/other"
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no EFI directory on this partition"* ]]
  rm -rf "$TEST_DIR/fix/vdb2/EFI/BOOT/grub.cfg"
  run bash "$S"
  [[ "$output" == *"-- no grub.cfg under EFI/"* ]]
}

@test "each boot partition: the slot versions, the entry variables and the menu and kernel lines" {
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"slot 1: version abcdef012345"* ]]
  [[ "$output" == *"saved_entry=slot1"* ]]
  [[ "$output" == *'menuentry "HPS bootstrap abcdef012345 (slot 1)"'* ]]
  [[ "$output" == *"linux /slots/1/vmlinuz boot=live hps.ips=10.100.1.1"* ]]
  # only those lines of grub.cfg, not the rest of it
  [[ "$output" != *secret_looking* ]]
}

@test "read only: every mount is ro and is unmounted again, the temporary directories are gone, nothing else was called" {
  run bash "$S"
  [ "$status" -eq 0 ]
  [ "$(grep -c '^mount ' "$CALLS")" -eq 4 ]
  while IFS= read -r l; do
    [[ "$l" == "mount -o ro,"* ]]
  done < <(grep '^mount ' "$CALLS")
  grep -q '^mount -o ro,nodev,nosuid,noexec,noload /dev/vda3 ' "$CALLS"
  grep -q '^mount -o ro,nodev,nosuid,noexec /dev/vda2 ' "$CALLS"
  [ "$(grep -c '^umount ' "$CALLS")" -eq 4 ]
  [ ! -e "$TEST_DIR/mnt/run" ]
  # nothing that changes a disk, no array operation but the scan
  never -E '^(sgdisk|wipefs|mkfs|grub-install|cryptsetup|blockdev|efivar) ' "$CALLS"
  never -E '^mdadm (--(create|assemble|stop|grow|manage|build|zero|monitor)|[^-])' "$CALLS"
  # the fixtures were not written to
  [ "$(cat "$TEST_DIR/fix/vda2/EFI/BOOT/BOOTX64.EFI")" == "loader-bytes" ]
}

@test "no secret: the state volume and a key file are never mounted, read or printed, and the kernel line is cut to the layer's parameters" {
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" != *KEY-MATERIAL-MUST-NOT-APPEAR* ]]
  grep '^mount ' "$CALLS" > "$TEST_DIR/mounts-only.log"
  never -E 'md-state|hps-state|state.jwe' "$TEST_DIR/mounts-only.log"
  [[ "$output" == *"kernel parameters: boot=live live-media=/dev/disk/by-label/hps-boot live-media-path=/slots/1 hps.ips=10.100.1.1 hps.mac=52:54:00:bc:03:4f console=ttyS0"* ]]
  [[ "$output" != *"secret=x"* ]]
}

@test "a partition that is mounted already is read where it is, and neither mounted again nor unmounted" {
  mkdir -p "$TEST_DIR/already-mounted" "$TEST_DIR/live-esp"
  cp -a "$TEST_DIR/fix/vda2/." "$TEST_DIR/live-esp/"
  printf '%s\n' "$TEST_DIR/live-esp" > "$TEST_DIR/already-mounted/vda2"
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"== esp /dev/vda2 =="*"12 BOOT/BOOTX64.EFI"* ]]
  never '^mount .* /dev/vda2 ' "$CALLS"
  never '^umount .*live-esp' "$CALLS"
  [ -f "$TEST_DIR/live-esp/EFI/BOOT/BOOTX64.EFI" ]
}

@test "a partition that cannot be mounted is said so in its section and the rest is still read" {
  run env MOUNT_FAIL=vda2 bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"== esp /dev/vda2 =="*"cannot mount /dev/vda2 read-only: mount: wrong fs type"* ]]
  [[ "$output" == *"== esp /dev/vdb2 =="*"12 BOOT/BOOTX64.EFI"* ]]
  [[ "$output" == *"== efibootmgr =="* ]]
}

@test "a host that started under BIOS: firmware bios, efibootmgr is not called" {
  rmdir "$TEST_DIR/efi"
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"firmware: bios"* ]]
  [[ "$output" == *"not started under UEFI: no entries"* ]]
  never '^efibootmgr' "$CALLS"
}

@test "a host with no disk of the layer: no ESP, no boot partition, still exit 0" {
  : > "$TEST_DIR/lsblk-P"
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no EFI system partition found"* ]]
  never '^mount ' "$CALLS"
}

@test "an argument is a usage error (2) and a user that is not root is refused (3); nothing is called" {
  run bash "$S" now
  [ "$status" -eq 2 ]
  [ ! -s "$CALLS" ]
  [ "$(id -u)" -ne 0 ] || skip "run as root"
  run env -u HPS_DISKSHOW_NO_ROOT_CHECK bash "$S"
  [ "$status" -eq 3 ]
  [[ "$output" == *"needs root"* ]]
  [ ! -s "$CALLS" ]
}

@test "it is allowlisted for the boot server, with the bootstrap profile and no input, and is carried by the layer bundle" {
  grep -qx 'disk-show profile=bootstrap' "$ROOT/bootstrap/allowlist"
  grep -q 'actions/disk-show\|actions/\*\|bootstrap/scripts' "$ROOT/lib/functions.d/node-bundle-functions.sh"
  [ -x "$S" ]
}

# a mounted hps-persist with a deployment's files and two kept bundles
persist_fixture() {
  P="$TEST_DIR/persist"
  mkdir -p "$P/hps" "$P/ctrl-exec-agent" "$TEST_DIR/run/b/1111111111111111"
  printf 'IPS_ADDRESS=10.9.9.9\n' > "$P/bootstrap.conf"
  printf 'WRAPPED-KEY-MUST-NOT-APPEAR' > "$P/state.jwe"
  printf 'AGENT-KEY-MUST-NOT-APPEAR' > "$P/ctrl-exec-agent/agent.key"
  printf 'cert' > "$P/ctrl-exec-agent/agent.crt"
  printf '1111111111111111\n' > "$P/hps/current"
  printf '2222222222222222\n' > "$P/hps/previous"
  printf 'aaaa' > "$P/hps/bundle-1111111111111111.tar.gz"
  printf 'bb' > "$P/hps/bundle-2222222222222222.tar.gz"
  ln -s b/1111111111111111 "$TEST_DIR/run/bundle"
  printf '#!/bin/bash\n[[ "${@: -1}" == "$HPS_DISKSHOW_PERSIST" ]]\n' > "$BIN/mountpoint"
  chmod +x "$BIN/mountpoint"
  export HPS_DISKSHOW_PERSIST="$P" HPS_DISKSHOW_RUN_BUNDLE="$TEST_DIR/run/bundle"
}

@test "persist: the kept bundle's current and previous ids, its archives and the live bundle are shown" {
  persist_fixture
  run bash "$S"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"== persist =="*"bootstrap.conf: present, 21 bytes"* ]]
  [[ "$output" == *"network_layout: none"* ]]
  [[ "$output" == *"kept bundle current: 1111111111111111"*"kept bundle previous: 2222222222222222"* ]]
  [[ "$output" == *"bundle-1111111111111111.tar.gz 4 bytes"*"bundle-2222222222222222.tar.gz 2 bytes"* ]]
  [[ "$output" == *"live bundle: 1111111111111111"* ]]
}

@test "persist: names and sizes only; the wrapped key and the agent's key are never printed" {
  persist_fixture
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"state.jwe: present, 27 bytes"* ]]
  [[ "$output" == *"ctrl-exec-agent: agent.crt agent.key"* ]]
  [[ "$output" != *MUST-NOT-APPEAR* ]]
  [[ "$output" != *"IPS_ADDRESS"* ]]
  [[ "$output" != *".prev"* ]]
}

@test "persist: the files state-key keeps of the last change are named with their size when they are there" {
  persist_fixture
  printf 'OLD-WRAPPED-KEY-MUST-NOT-APPEAR' > "$P/state.jwe.prev"
  printf 'IPS_ADDRESS=10.9.9.8\n' > "$P/bootstrap.conf.prev"
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"bootstrap.conf.prev: present, 21 bytes"* ]]
  [[ "$output" == *"state.jwe.prev: present, 31 bytes"* ]]
  [[ "$output" != *MUST-NOT-APPEAR* ]]
  [[ "$output" != *"IPS_ADDRESS"* ]]
}

@test "persist: not mounted, or no kept copy, is said in one line each" {
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"== persist =="*"is not mounted"* ]]
  persist_fixture
  rm -rf "$P/hps" "$P/ctrl-exec-agent"
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"kept bundle: none"* && "$output" == *"ctrl-exec-agent: none"* ]]
}

@test "the script names no address and no site: it is generic" {
  never -nE '\b10\.125\.|192\.168\.(62|125)\.' "$S"
}

@test "slots: which runs, which is the default, which is on trial, and the image of each, per boot partition" {
  printf 'boot=live live-media=/dev/disk/by-label/hps-boot live-media-path=/slots/1 hps.bundle=kept hps.ips=10.100.1.1 console=ttyS0\n' > "$TEST_DIR/cmdline"
  printf '#!/bin/bash\n[[ "$2" == list ]] || exit 9\nprintf "saved_entry=slot1\\nnext_entry=slot2\\ntrial=slot2\\nprevious=\\n"\n' > "$BIN/grub-editenv"
  mkdir -p "$TEST_DIR/fix/vda3/slots/2" "$TEST_DIR/fix/vdb3/slots/2"
  printf '0123456789ab\n' > "$TEST_DIR/fix/vda3/slots/2/VERSION"
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"== slots =="*"running: slot1 (the kernel line's live-media-path)"* ]]
  [[ "$output" == *"/dev/vda3: default slot1; on trial slot2; one-shot entry waiting slot2; previous none"* ]]
  [[ "$output" == *"  slot 1: image abcdef012345 (running, default)"* ]]
  [[ "$output" == *"  slot 2: image 0123456789ab (on trial)"* ]]
  # the second disk has no second slot written: said as none
  [[ "$output" == *"/dev/vdb3: default slot1"*"  slot 2: image none (on trial)"* ]]
}

@test "slots: a RAM boot has no running slot, and a plain default says so" {
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"running: none (this host runs from RAM"* ]]
  [[ "$output" == *"/dev/vda3: default slot1; on trial none; one-shot entry waiting none; previous none"* ]]
  [[ "$output" == *"  slot 1: image abcdef012345 (default)"* ]]
}

# ---- the key server section -----------------------------------------------------------------------------------------------

@test "keyserver: a host that key-server-setup made one says yes and its port; a host without the drop-in says no" {
  printf '#!/bin/bash\ncase $1 in is-enabled) echo disabled; exit 1 ;; is-active) echo inactive; exit 3 ;; esac\n' > "$BIN/systemctl-fake"
  chmod +x "$BIN/systemctl-fake"
  export HPS_DISKSHOW_SYSROOT="$TEST_DIR/sysroot" HPS_DISKSHOW_SYSTEMCTL="$BIN/systemctl-fake"
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"== keyserver =="*"key server: no (key-server-setup has not made this host one"* ]]
  [[ "$output" == *"tangd.socket: disabled, inactive"* ]]
  mkdir -p "$TEST_DIR/sysroot/etc/systemd/system/tangd.socket.d"
  printf '[Socket]\nListenStream=\nListenStream=7500\n' > "$TEST_DIR/sysroot/etc/systemd/system/tangd.socket.d/10-hps.conf"
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"== keyserver =="*"key server: yes, port 7500"* ]]
  [[ "$output" != *"also listens on port"* ]]
  [[ "$output" == *"== efibootmgr =="* ]]
  printf '[Socket]\nListenStream=\nListenStream=7500\nListenStream=80\n' > "$TEST_DIR/sysroot/etc/systemd/system/tangd.socket.d/10-hps.conf"
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"key server: yes, port 7500"* ]]
  [[ "$output" == *"key server: also listens on port 80 (a move in progress: key-server-setup --port 7500 drops it)"* ]]
}

@test "keyserver: the record in bootstrap.conf is reported: recorded with its port, not recorded, and the drop-in with no record" {
  printf '#!/bin/bash\ncase $1 in is-enabled) echo disabled; exit 1 ;; is-active) echo inactive; exit 3 ;; esac\n' > "$BIN/systemctl-fake"
  chmod +x "$BIN/systemctl-fake"
  mkdir -p "$TEST_DIR/persist"
  export HPS_DISKSHOW_PERSIST="$TEST_DIR/persist" HPS_DISKSHOW_SYSROOT="$TEST_DIR/sysroot" HPS_DISKSHOW_SYSTEMCTL="$BIN/systemctl-fake"
  printf 'IPS_ADDRESS=10.0.0.1\n' > "$TEST_DIR/persist/bootstrap.conf"
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"== keyserver =="*"recorded: no"* ]]
  [[ "$output" != *"will not survive"* ]]
  mkdir -p "$TEST_DIR/sysroot/etc/systemd/system/tangd.socket.d"
  printf '[Socket]\nListenStream=\nListenStream=7500\n' > "$TEST_DIR/sysroot/etc/systemd/system/tangd.socket.d/10-hps.conf"
  run bash "$S"
  [[ "$output" == *"recorded: no (it will not survive a restart: run key-server HOST setup)"* ]]
  printf 'IPS_ADDRESS=10.0.0.1\nKEY_SERVER=yes\nKEY_SERVER_PORT=7500\n' > "$TEST_DIR/persist/bootstrap.conf"
  run bash "$S"
  [[ "$output" == *"recorded: yes, port 7500"* ]]
}

@test "cluster-vm: the record, each disk present or not, the unit and the VM; changes nothing and calls no tool that changes a disk" {
  mkdir -p "$TEST_DIR/persist" "$TEST_DIR/byid"
  : > "$TEST_DIR/dev1"
  ln -s "$TEST_DIR/dev1" "$TEST_DIR/byid/ata-DATA1"
  printf '%s\n' 'IPS_ADDRESS=10.100.1.1' 'BOOT_BRIDGE=br-prov' 'CLUSTER_VM_REGISTRY_MAC=525400aabb03' 'CLUSTER_VM_NIC_MAC=52:54:00:aa:bb:03' \
    'CLUSTER_VM_MEMORY_MIB=12288' 'CLUSTER_VM_VCPUS=8' 'CLUSTER_VM_BRIDGE=br-prov' 'CLUSTER_VM_DISKS=ata-DATA1,ata-DATA2' > "$TEST_DIR/persist/bootstrap.conf"
  printf '#!/bin/bash\ncase $1 in is-active) echo active; exit 0 ;; is-enabled) echo disabled; exit 1 ;; esac\n' > "$BIN/systemctl-fake"
  printf '#!/bin/bash\n[[ $1 == domstate ]] && echo running\n' > "$BIN/virsh"
  chmod +x "$BIN/systemctl-fake" "$BIN/virsh"
  export HPS_DISKSHOW_PERSIST="$TEST_DIR/persist" HPS_DISKSHOW_SYSTEMCTL="$BIN/systemctl-fake" HPS_DISK_BY_ID="$TEST_DIR/byid"
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"== cluster-vm =="*"record: yes"*"NIC MAC: 52:54:00:aa:bb:03"*"disk 1: ata-DATA1 present=yes"*"disk 2: ata-DATA2 present=no"*"unit hps-cluster-vm.service: active"*"VM cluster-vm: running"* ]]
  [[ "$output" == *"CLUSTER-VM-STATUS record=yes unit=active vm=running disks=1/2"* ]]
  never -E '^(sgdisk|wipefs|mkfs|grub-install|cryptsetup|blockdev)' "$CALLS"
}

@test "cluster-vm: a host with no record says so in its section, and the sections after it are still printed" {
  mkdir -p "$TEST_DIR/persist"
  printf 'IPS_ADDRESS=10.100.1.1\n' > "$TEST_DIR/persist/bootstrap.conf"
  printf '#!/bin/bash\ncase $1 in is-active) echo inactive; exit 3 ;; is-enabled) echo disabled; exit 1 ;; esac\n' > "$BIN/systemctl-fake"
  chmod +x "$BIN/systemctl-fake"
  export HPS_DISKSHOW_PERSIST="$TEST_DIR/persist" HPS_DISKSHOW_SYSTEMCTL="$BIN/systemctl-fake"
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"== cluster-vm =="*"record: none in bootstrap.conf"*"== keyserver =="*"== efibootmgr =="* ]]
}
