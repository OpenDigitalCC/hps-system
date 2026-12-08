#!/usr/bin/env bats
#
# Step 13 (the bootstrap layer): the record of the cluster VM in bootstrap.conf. bootstrap/scripts/bootstrap-cluster-vm writes
# CLUSTER_VM_* (the old file kept as .prev) and refuses, before any write: a disk of the layer itself (read from the facts disk-show
# reports: labels hps-boot, hps-persist, hps-esp, hps-state, the recovery label, STATE_DEVICE, the mount of hps-persist), a disk that is
# not there or not a whole disk, a MAC that is not unicast or is the boot NIC's, memory above the host's, a change of a VM that runs.
# lsblk, systemctl, virsh and findmnt are shims over a fake /dev/disk/by-id; the host has 16384 MiB and 8 CPUs.

load bsl2_helpers

setup() {
  bsl2_setup
  N="$ROOT/bootstrap/scripts/bootstrap-cluster-vm"
  D="$TEST_DIR/dev"
  mkdir -p "$TEST_DIR/byid" "$TEST_DIR/lsblk.s" "$TEST_DIR/lsblk.t"
  for dev in sda sda4 sda5 sdb sdc sdd sdd1 sde; do : > "$D/$dev"; done
  for pair in ata-BOOT:sda ata-BOOT-part4:sda4 ata-DATA1:sdb ata-DATA2:sdc ata-USB:sdd ata-MIRROR:sde; do
    ln -s "$D/${pair#*:}" "$TEST_DIR/byid/${pair%%:*}"
  done
  # the facts: the partitions with the layer's labels, what each is under, and the type of each device
  cat > "$TEST_DIR/lsblk.P" << EOF
PATH="$D/sda4" TYPE="part" LABEL="hps-persist" PARTLABEL="hps-persist"
PATH="$D/sda5" TYPE="part" LABEL="" PARTLABEL="hps-state"
PATH="$D/sdd1" TYPE="part" LABEL="HPS-RECOVERY" PARTLABEL=""
PATH="$D/sdb" TYPE="disk" LABEL="" PARTLABEL=""
EOF
  printf '%s part\n%s disk\n' "$D/sda4" "$D/sda" > "$TEST_DIR/lsblk.s/sda4"
  printf '%s part\n%s disk\n' "$D/sda5" "$D/sda" > "$TEST_DIR/lsblk.s/sda5"
  printf '%s part\n%s disk\n' "$D/sdd1" "$D/sdd" > "$TEST_DIR/lsblk.s/sdd1"
  for dev in sda sdb sdc sdd sde; do printf 'disk\n' > "$TEST_DIR/lsblk.t/$dev"; done
  printf 'part\n' > "$TEST_DIR/lsblk.t/sda4"
  cat > "$TEST_DIR/bin/lsblk" << 'EOF'
#!/bin/bash
case "$*" in
  "-P -o PATH,TYPE,LABEL,PARTLABEL") cat "$TEST_DIR/lsblk.P" ;;
  "-s -n -l -o PATH,TYPE -- "*) f="$TEST_DIR/lsblk.s/$(basename "${@: -1}")"; [[ -f $f ]] && cat "$f" ;;
  "-n -d -o TYPE -- "*) f="$TEST_DIR/lsblk.t/$(basename "${@: -1}")"; [[ -f $f ]] && cat "$f" ;;
  *) echo "lsblk shim: $*" >&2; exit 1 ;;
esac
exit 0
EOF
  cat > "$TEST_DIR/bin/systemctl" << 'EOF'
#!/bin/bash
echo "systemctl $*" >> "$TEST_DIR/calls"
case $1 in
  is-active) if [[ -f $TEST_DIR/unit.state ]]; then cat "$TEST_DIR/unit.state"; [[ $(cat "$TEST_DIR/unit.state") == active ]]; else echo inactive; exit 3; fi ;;
  stop) rm -f "$TEST_DIR/unit.state" ;;
  start) [[ -z ${SHIM_START_FAIL:-} ]] || exit 1 ;;
esac
exit 0
EOF
  cat > "$TEST_DIR/bin/virsh" << 'EOF'
#!/bin/bash
echo "virsh $*" >> "$TEST_DIR/calls"
if [[ $1 == domstate && -f $TEST_DIR/vm.state ]]; then cat "$TEST_DIR/vm.state"; exit 0; fi
exit 1
EOF
  chmod +x "$TEST_DIR"/bin/*
  printf 'MemTotal:       16777216 kB\nMemFree: 1 kB\n' > "$TEST_DIR/meminfo"
  printf '%s\n' '# written by bootstrap-deploy' 'STATE_DEVICE=/dev/md/hps-state' 'IPS_ADDRESS=192.0.2.5' 'HOST_ADDRESS=192.0.2.10/24' \
    'BOOT_NIC_MAC=aa:bb:cc:dd:ee:01' 'BOOT_BRIDGE=br-prov' 'RECOVERY_LABEL=HPS-RECOVERY' > "$TEST_DIR/persist/bootstrap.conf"
  : > "$TEST_DIR/calls"
  export HPS_CVM_NO_ROOT_CHECK=1 HPS_CVM_SYSTEMCTL="$TEST_DIR/bin/systemctl" HPS_CVM_VIRSH="$TEST_DIR/bin/virsh"
  export HPS_CVM_MEMINFO="$TEST_DIR/meminfo" HPS_CVM_NCPU=8 HPS_DISK_BY_ID="$TEST_DIR/byid"
  cp -p "$TEST_DIR/persist/bootstrap.conf" "$TEST_DIR/conf.orig"
  MAC=52:54:00:aa:bb:03
}

teardown() { bsl2_teardown; }

snap() { (cd "$TEST_DIR" && find persist -type f -exec sha256sum {} + | sort -k2); }

# a refusal: exit 3, the line, and nothing written
refused() { # expected-text args...
  local want=$1 before after
  shift
  before=$(snap)
  run "$@"
  after=$(snap)
  [ "$status" -eq 3 ]
  [[ "$output" == *"refused: "*"$want"* ]]
  [ "$before" == "$after" ]
  [ ! -e "$TEST_DIR/persist/bootstrap.conf.prev" ]
  never -q '^systemctl start' "$TEST_DIR/calls"
}

@test "a dry run works the figures out from the host and writes nothing" {
  before=$(snap)
  run bash "$N" --mac "$MAC" --disk ata-DATA1 --disk ata-DATA2
  [ "$status" -eq 0 ]
  [[ "$output" == *"CLUSTER-VM mac=$MAC memory=8192 vcpus=8 bridge=br-prov disks=ata-DATA1,ata-DATA2 new dry-run"* ]]
  [[ "$output" == *"DRY-RUN nothing was changed"* ]]
  [ "$before" == "$(snap)" ]
  never -q '^systemctl start' "$TEST_DIR/calls"
}

@test "memory is the host's RAM less the reserve; --memory, --vcpus and --bridge are taken as given" {
  run bash "$N" --mac "$MAC" --disk ata-DATA1 --reserve 6144
  [[ "$output" == *"memory=10240 vcpus=8"* ]]
  run bash "$N" --mac "$MAC" --disk ata-DATA1 --reserve 0
  [[ "$output" == *"memory=16384 "* ]]
  run bash "$N" --mac "$MAC" --disk ata-DATA1 --memory 9000 --vcpus 4 --bridge br-lab
  [[ "$output" == *"memory=9000 vcpus=4 bridge=br-lab "* ]]
}

@test "--apply writes the six keys, keeps every other line, keeps the old file as .prev, and starts the unit without waiting" {
  run bash "$N" --mac "$MAC" --disk ata-DATA2 --disk ata-DATA1 --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"CLUSTER-VM done"* ]]
  c="$TEST_DIR/persist/bootstrap.conf"
  grep -qx 'CLUSTER_VM_REGISTRY_MAC=525400aabb03' "$c"
  grep -qx "CLUSTER_VM_NIC_MAC=$MAC" "$c"
  grep -qx 'CLUSTER_VM_MEMORY_MIB=8192' "$c"
  grep -qx 'CLUSTER_VM_VCPUS=8' "$c"
  grep -qx 'CLUSTER_VM_BRIDGE=br-prov' "$c"
  grep -qx 'CLUSTER_VM_DISKS=ata-DATA2,ata-DATA1' "$c"
  [ "$(grep -v '^CLUSTER_VM_' "$c")" == "$(cat "$TEST_DIR/conf.orig")" ]
  cmp "$c.prev" "$TEST_DIR/conf.orig"
  [ -z "$(find "$TEST_DIR/persist" -name '*.new*')" ]
  grep -qx 'systemctl start --no-block hps-cluster-vm.service' "$TEST_DIR/calls"
}

@test "the same record again is unchanged, writes nothing, and is accepted while the VM runs; a change of a running VM is refused" {
  bash "$N" --mac "$MAC" --disk ata-DATA1 --apply > /dev/null
  echo active > "$TEST_DIR/unit.state"
  echo running > "$TEST_DIR/vm.state"
  before=$(snap)
  : > "$TEST_DIR/calls"
  run bash "$N" --mac "$MAC" --disk ata-DATA1 --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"unchanged"* ]]
  [ "$before" == "$(snap)" ]
  never -q '^systemctl start' "$TEST_DIR/calls"
  rm -f "$TEST_DIR/persist/bootstrap.conf.prev"
  refused "the cluster VM is running" bash "$N" --mac "$MAC" --disk ata-DATA1 --disk ata-DATA2 --apply
  # the unit stopped but the VM not shut off: still running
  rm -f "$TEST_DIR/unit.state"
  refused "the cluster VM is running" bash "$N" --mac "$MAC" --disk ata-DATA1 --memory 8000 --apply
  # shut off: a change is taken
  echo "shut off" > "$TEST_DIR/vm.state"
  run bash "$N" --mac "$MAC" --disk ata-DATA1 --memory 8000 --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"changed"* ]]
  grep -qx 'CLUSTER_VM_MEMORY_MIB=8000' "$TEST_DIR/persist/bootstrap.conf"
}

@test "refused: a disk that is not on the host" {
  refused "disk ata-NOPE does not exist on this host" bash "$N" --mac "$MAC" --disk ata-DATA1 --disk ata-NOPE --apply
}

@test "refused: a disk of the layer itself, found by the labels disk-show reads, by STATE_DEVICE and by the mount of hps-persist" {
  refused "disk ata-BOOT ($TEST_DIR/dev/sda) is a disk of the layer itself" bash "$N" --mac "$MAC" --disk ata-BOOT --apply
  refused "disk ata-BOOT ($TEST_DIR/dev/sda) is a disk of the layer itself" bash "$N" --mac "$MAC" --disk ata-DATA1 --disk ata-BOOT --apply
  # the recovery device by its label
  refused "disk ata-USB ($TEST_DIR/dev/sdd) is a disk of the layer itself" bash "$N" --mac "$MAC" --disk ata-USB --apply
  # a disk the layer holds only through STATE_DEVICE (the second disk of a pair)
  : > "$D/md-state"
  printf '%s part\n%s disk\n' "$D/md-state" "$D/sde" > "$TEST_DIR/lsblk.s/md-state"
  sed -i "s#^STATE_DEVICE=.*#STATE_DEVICE=$D/md-state#" "$TEST_DIR/persist/bootstrap.conf"
  refused "disk ata-MIRROR ($TEST_DIR/dev/sde) is a disk of the layer itself" bash "$N" --mac "$MAC" --disk ata-MIRROR --apply
  # a disk under what hps-persist is mounted from
  : > "$D/sdf"
  ln -s "$D/sdf" "$TEST_DIR/byid/ata-LATE"
  printf 'disk\n' > "$TEST_DIR/lsblk.t/sdf"
  printf '%s part\n%s disk\n' "$D/sda4" "$D/sdf" > "$TEST_DIR/lsblk.s/sda4"
  printf '#!/bin/bash\necho %s\n' "$D/sda4" > "$TEST_DIR/bin/findmnt"
  chmod +x "$TEST_DIR/bin/findmnt"
  sed -i "s#^STATE_DEVICE=.*#STATE_DEVICE=/dev/md/hps-state#" "$TEST_DIR/persist/bootstrap.conf"
  refused "disk ata-LATE ($TEST_DIR/dev/sdf) is a disk of the layer itself" bash "$N" --mac "$MAC" --disk ata-LATE --apply
}

@test "refused: a partition, and a layer whose own disks cannot be told" {
  refused "disk ata-BOOT-part4 is not a whole disk (it is 'part')" bash "$N" --mac "$MAC" --disk ata-BOOT-part4 --apply
  : > "$TEST_DIR/lsblk.P"
  sed -i '/^STATE_DEVICE=/d' "$TEST_DIR/persist/bootstrap.conf"
  refused "the layer's own boot and state disks cannot be told" bash "$N" --mac "$MAC" --disk ata-DATA1 --apply
}

@test "refused: memory above the host's, too little left, vcpus above the host's" {
  refused "--memory 20000 MiB is above the host's RAM (16384 MiB)" bash "$N" --mac "$MAC" --disk ata-DATA1 --memory 20000 --apply
  refused "the VM would get 384 MiB" bash "$N" --mac "$MAC" --disk ata-DATA1 --reserve 16000 --apply
  refused "--memory 512 MiB is under 1024 MiB" bash "$N" --mac "$MAC" --disk ata-DATA1 --memory 512 --apply
  refused "--vcpus 9 is above the host's CPUs (8)" bash "$N" --mac "$MAC" --disk ata-DATA1 --vcpus 9 --apply
}

@test "refused: a MAC that is not lower-case unicast, the boot NIC's MAC, a bridge that is not br-NAME, a disk twice, nine disks, no deployment" {
  refused "is a lower-case MAC" bash "$N" --mac 52:54:00:AA:BB:03 --disk ata-DATA1 --apply
  refused "is a group (multicast) address" bash "$N" --mac 53:54:00:aa:bb:03 --disk ata-DATA1 --apply
  refused "is the MAC of this host's own boot NIC" bash "$N" --mac aa:bb:cc:dd:ee:01 --disk ata-DATA1 --apply
  refused "--bridge is br-NAME" bash "$N" --mac "$MAC" --disk ata-DATA1 --bridge eth0 --apply
  refused "--disk ata-DATA1 is given twice" bash "$N" --mac "$MAC" --disk ata-DATA1 --disk ata-DATA1 --apply
  refused "is a name under /dev/disk/by-id" bash "$N" --mac "$MAC" --disk /dev/sdb --apply
  refused "at most 8 disks" bash "$N" --mac "$MAC" --disk a --disk b --disk c --disk d --disk e --disk f --disk g --disk h --disk i --apply
  rm -f "$TEST_DIR/persist/bootstrap.conf"
  run bash "$N" --mac "$MAC" --disk ata-DATA1 --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"this host holds no deployment"* ]]
}

@test "usage: --memory with --reserve, --remove with anything, no disk, an unknown option" {
  run bash "$N" --mac "$MAC" --disk ata-DATA1 --memory 9000 --reserve 4096
  [ "$status" -eq 2 ]
  run bash "$N" --remove --mac "$MAC"
  [ "$status" -eq 2 ]
  run bash "$N" --mac "$MAC"
  [ "$status" -eq 2 ]
  run bash "$N" --frobnicate
  [ "$status" -eq 2 ]
}

@test "--remove stops the unit when it runs, removes the six keys, touches nothing else, and a second --remove has nothing to do" {
  bash "$N" --mac "$MAC" --disk ata-DATA1 --apply > /dev/null
  echo active > "$TEST_DIR/unit.state"
  before=$(snap)
  : > "$TEST_DIR/calls"
  run bash "$N" --remove
  [ "$status" -eq 0 ]
  [[ "$output" == *"dry-run"* ]]
  [ "$before" == "$(snap)" ]
  never -q '^systemctl stop' "$TEST_DIR/calls"
  run bash "$N" --remove --apply
  [ "$status" -eq 0 ]
  grep -qx 'systemctl stop hps-cluster-vm.service' "$TEST_DIR/calls"
  never -q CLUSTER_VM "$TEST_DIR/persist/bootstrap.conf"
  [ "$(cat "$TEST_DIR/persist/bootstrap.conf")" == "$(cat "$TEST_DIR/conf.orig")" ]
  # no disk or libvirt call: nothing but the unit
  never -q 'virsh define\|virsh undefine\|wipefs\|dd ' "$TEST_DIR/calls"
  run bash "$N" --remove --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"nothing to remove"* ]]
}

@test "--remove: a unit that does not stop leaves bootstrap.conf as it was" {
  bash "$N" --mac "$MAC" --disk ata-DATA1 --apply > /dev/null
  echo active > "$TEST_DIR/unit.state"
  printf '#!/bin/bash\necho "systemctl $*" >> "$TEST_DIR/calls"\n[[ $1 == is-active ]] && { echo active; exit 0; }\n[[ $1 == stop ]] && exit 1\nexit 0\n' > "$TEST_DIR/bin/systemctl"
  before=$(snap)
  run bash "$N" --remove --apply
  [ "$status" -eq 1 ]
  [ "$before" == "$(snap)" ]
}

@test "refused: memory above the budget of the host's guests (guest_mem_max_mib of host-reserve, which vm-start would refuse); the default reserve is the base's 8192" {
  mkdir -p "$TEST_DIR/run"
  printf 'roles=BASE host_mem_mib=8192 guest_mem_max_mib=8192\n' > "$TEST_DIR/run/host-reserve"
  export HPS_CVM_RUN_DIR="$TEST_DIR/run"
  refused "above the memory budget of this host's guests (8192 MiB" bash "$N" --mac "$MAC" --disk ata-DATA1 --memory 9000 --apply
  refused "above the memory budget of this host's guests (8192 MiB" bash "$N" --mac "$MAC" --disk ata-DATA1 --reserve 4096 --apply
  run bash "$N" --mac "$MAC" --disk ata-DATA1
  [ "$status" -eq 0 ]
  [[ "$output" == *"memory=8192 "* ]]
}
