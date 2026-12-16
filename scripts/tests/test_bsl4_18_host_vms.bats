#!/usr/bin/env bats
#
# Step 13 (the bootstrap layer): the host VMs of a disk host that has no cluster VM. bootstrap/scripts/bootstrap-host-vm writes one record
# file per VM under <persist>/host-vms and the ordering drop-ins of the instances of hps-host-vm@.service, and refuses before any write: a
# host that has a cluster VM, a disk two VMs name, a disk of the layer itself, memory or vcpus of all the VMs together above the host's,
# a change of a VM that runs. host-vm-ensure defines and starts one VM (vm-define, vm-start shims), host-vm-status reports.
# lsblk, systemctl, virsh and the node scripts are shims over a fake /dev/disk/by-id; the host has 16384 MiB and 8 CPUs.

load bsl2_helpers

setup() {
  bsl2_setup
  N="$ROOT/bootstrap/scripts/bootstrap-host-vm"
  E="$ROOT/bootstrap/scripts/host-vm-ensure"
  S="$ROOT/bootstrap/scripts/host-vm-status"
  C="$ROOT/bootstrap/scripts/bootstrap-cluster-vm"
  D="$TEST_DIR/dev"
  UD="$TEST_DIR/units"
  H="$TEST_DIR/persist/host-vms"
  mkdir -p "$TEST_DIR/byid" "$TEST_DIR/lsblk.s" "$TEST_DIR/lsblk.t" "$TEST_DIR/sysnet/br-prov" "$TEST_DIR/sysnet/br-lab" "$TEST_DIR/state" "$UD"
  for dev in sda sda4 sda5 sdb sdc sdd sdd1 sde sdf; do : > "$D/$dev"; done
  for pair in ata-BOOT:sda ata-BOOT-part4:sda4 ata-DATA1:sdb ata-DATA2:sdc ata-USB:sdd ata-MIRROR:sde ata-DATA3:sdf; do
    ln -s "$D/${pair#*:}" "$TEST_DIR/byid/${pair%%:*}"
  done
  cat > "$TEST_DIR/lsblk.P" << EOF
PATH="$D/sda4" TYPE="part" LABEL="hps-persist" PARTLABEL="hps-persist"
PATH="$D/sda5" TYPE="part" LABEL="" PARTLABEL="hps-state"
PATH="$D/sdd1" TYPE="part" LABEL="HPS-RECOVERY" PARTLABEL=""
EOF
  printf '%s part\n%s disk\n' "$D/sda4" "$D/sda" > "$TEST_DIR/lsblk.s/sda4"
  printf '%s part\n%s disk\n' "$D/sda5" "$D/sda" > "$TEST_DIR/lsblk.s/sda5"
  printf '%s part\n%s disk\n' "$D/sdd1" "$D/sdd" > "$TEST_DIR/lsblk.s/sdd1"
  for dev in sda sdb sdc sdd sde sdf; do printf 'disk\n' > "$TEST_DIR/lsblk.t/$dev"; done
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
  # systemctl: is-active reads state/<unit> (a unit that is there is active); start and stop make or remove it
  cat > "$TEST_DIR/bin/systemctl" << 'EOF'
#!/bin/bash
echo "systemctl $*" >> "$TEST_DIR/calls"
verb=""
for a in "$@"; do case "$a" in -*) ;; *) verb=$a; break ;; esac; done
case $verb in
  is-active)
    u="${@: -1}"; quiet=0
    for a in "$@"; do [[ $a == --quiet ]] && quiet=1; done
    if [[ -f $TEST_DIR/state/$u ]]; then
      s=$(cat "$TEST_DIR/state/$u")
      ((quiet)) || echo "$s"
      [[ $s == active ]] && exit 0
      exit 3
    fi
    ((quiet)) || echo inactive
    exit 3
    ;;
  show) echo "ActiveState=activating"; echo "SubState=auto-restart"; echo "Result=exit-code"; echo "ExecMainStatus=1"; exit 0    ;;
  start) for a in "$@"; do case "$a" in *.service) [[ -n ${SHIM_START_FAIL:-} ]] || echo active > "$TEST_DIR/state/$a" ;; esac; done ;;
  stop) for a in "$@"; do case "$a" in *.service) rm -f "$TEST_DIR/state/$a" ;; esac; done ;;
esac
exit 0
EOF
  cat > "$TEST_DIR/bin/virsh" << 'EOF'
#!/bin/bash
echo "virsh $*" >> "$TEST_DIR/calls"
[[ $1 == -c ]] && shift 2
if [[ $1 == domstate ]]; then
  name="${@: -1}"; withreason=0
  for a in "$@"; do [[ $a == --reason ]] && withreason=1; done
  q="$TEST_DIR/vm.seq.$name"
  if [[ -f $q && -s $q ]]; then
    # after a resume: one state a look, the last one stays ("state|reason")
    line=$(head -n 1 "$q")
    if (($(wc -l < "$q") > 1)); then tail -n +2 "$q" > "$q.t"; mv "$q.t" "$q"; fi
  elif [[ -f $TEST_DIR/vm.state.$name ]]; then
    line=$(cat "$TEST_DIR/vm.state.$name")
    [[ -f $TEST_DIR/vm.reason.$name ]] && line="$line|$(cat "$TEST_DIR/vm.reason.$name")"
  else
    exit 1
  fi
  if ((withreason)) && [[ $line == *"|"* ]]; then echo "${line%%|*} (${line#*|})"; else echo "${line%%|*}"; fi
  exit 0
fi
if [[ $1 == resume ]]; then
  [[ -f $TEST_DIR/vm.resume.fail ]] && exit 1
  if [[ -f $TEST_DIR/vm.after.$2 ]]; then cp "$TEST_DIR/vm.after.$2" "$TEST_DIR/vm.seq.$2"; else echo running > "$TEST_DIR/vm.state.$2"; rm -f "$TEST_DIR/vm.reason.$2"; fi
  exit 0
fi
if [[ $1 == dumpxml && -f $TEST_DIR/vm.xml.$2 ]]; then cat "$TEST_DIR/vm.xml.$2"; exit 0; fi
exit 1
EOF
  for s in vm-define vm-start vm-stop vm-status vm-undefine; do
    cat > "$TEST_DIR/bin/$s" << 'EOF'
#!/bin/bash
n=$(basename "$0")
printf '%s' "$n" >> "$TEST_DIR/calls"
for a in "$@"; do printf ' %s' "$a" >> "$TEST_DIR/calls"; done
printf '\n' >> "$TEST_DIR/calls"
rcf="$TEST_DIR/rc.$n"
if [[ -f $rcf ]]; then
  read -r rc < "$rcf"
  [[ -f $TEST_DIR/say.$n ]] && cat "$TEST_DIR/say.$n" >&2
  exit "$rc"
fi
[[ $n == vm-status && -f $TEST_DIR/status.out ]] && cat "$TEST_DIR/status.out"
exit 0
EOF
  done
  # curl: the probe of the boot server. It answers 0 unless $TEST_DIR/curl.fail holds a count of failures left (exit 7 each), or
  # $TEST_DIR/curl.rc holds the status to give (22: an HTTP refusal, still an answer); every call is in $TEST_DIR/curl.log
  cat > "$TEST_DIR/bin/curl" << 'EOF'
#!/bin/bash
echo "curl $*" >> "$TEST_DIR/curl.log"
if [[ -s $TEST_DIR/curl.fail ]]; then
  read -r left < "$TEST_DIR/curl.fail"
  if ((left > 0)); then echo $((left - 1)) > "$TEST_DIR/curl.fail"; exit 7; fi
fi
if [[ -f $TEST_DIR/curl.rc ]]; then read -r rc < "$TEST_DIR/curl.rc"; exit "$rc"; fi
exit 0
EOF
  chmod +x "$TEST_DIR"/bin/*
  printf 'MemTotal:       16777216 kB\nMemFree: 1 kB\n' > "$TEST_DIR/meminfo"
  echo "BOOT_IMAGE=vmlinuz root=/dev/sda2" > "$TEST_DIR/cmdline"
  export HPS_CMDLINE="$TEST_DIR/cmdline" HPS_HVM_IPS_WAIT=2 HPS_HVM_IPS_STEP=1
  printf '%s\n' '# written by bootstrap-deploy' 'STATE_DEVICE=/dev/md/hps-state' 'IPS_ADDRESS=192.0.2.5' 'HOST_ADDRESS=192.0.2.10/24' \
    'BOOT_NIC_MAC=aa:bb:cc:dd:ee:01' 'BOOT_BRIDGE=br-prov' 'RECOVERY_LABEL=HPS-RECOVERY' > "$TEST_DIR/persist/bootstrap.conf"
  : > "$TEST_DIR/calls"
  export HPS_CVM_NO_ROOT_CHECK=1 HPS_CVM_SYSTEMCTL="$TEST_DIR/bin/systemctl" HPS_CVM_VIRSH="$TEST_DIR/bin/virsh"
  export HPS_CVM_MEMINFO="$TEST_DIR/meminfo" HPS_CVM_NCPU=8 HPS_DISK_BY_ID="$TEST_DIR/byid" HPS_HVM_UNIT_DIR="$UD" HPS_CVM_RUN_DIR="$TEST_DIR/run"
  cat > "$TEST_DIR/bin/journalctl" << 'JEOF'
#!/bin/bash
echo "journalctl $*" >> "$TEST_DIR/calls"
for i in $(seq 1 20); do echo "line $i of the journal"; done
JEOF
  chmod +x "$TEST_DIR/bin/journalctl"
  export HPS_CVM_JOURNALCTL="$TEST_DIR/bin/journalctl" HPS_HVM_ORDER_WAIT=2
  export HPS_SYS_NET="$TEST_DIR/sysnet" HPS_CLUSTER_VM_WAIT=0 HPS_CLUSTER_VM_STEP=1
}

teardown() { bsl2_teardown; }

snap() { (cd "$TEST_DIR" && find persist units -type f -exec sha256sum {} + | sort -k2); }

# a refusal: exit 3, the line, and nothing written, no unit started
refused() { # expected-text args...
  local want=$1 before after
  shift
  before=$(snap)
  : > "$TEST_DIR/calls"
  run "$@"
  after=$(snap)
  [ "$status" -eq 3 ]
  [[ "$output" == *"refused: "*"$want"* ]] || { echo "$output"; return 1; }
  [ "$before" == "$after" ]
  never -q '^systemctl start' "$TEST_DIR/calls"
}

# add NAME MAC ORDER MEM CPUS [options...]: --set --apply
add() {
  local n=$1 m=$2 o=$3 mem=$4 c=$5
  shift 5
  bash "$N" --set "$n" --mac "$m" --order "$o" --memory "$mem" --vcpus "$c" "$@" --apply
}

@test "a dry run says new and writes nothing; --apply writes the record, the order and starts the instance without waiting" {
  before=$(snap)
  run bash "$N" --set storage1 --mac 52:54:00:aa:bb:11 --order 10 --memory 4096 --vcpus 2 --disk ata-DATA1 --disk ata-DATA2
  [ "$status" -eq 0 ]
  [[ "$output" == *"HOST-VM name=storage1 order=10 mac=52:54:00:aa:bb:11 memory=4096 vcpus=2 bridges=br-prov disks=ata-DATA1,ata-DATA2 new dry-run"* ]]
  [[ "$output" == *"DRY-RUN nothing was changed"* ]]
  [ "$before" == "$(snap)" ]
  never -q '^systemctl' "$TEST_DIR/calls"
  run add storage1 52:54:00:aa:bb:11 10 4096 2 --disk ata-DATA1 --disk ata-DATA2
  [ "$status" -eq 0 ]
  [[ "$output" == *"HOST-VM done"* ]]
  f="$H/storage1.conf"
  grep -qx 'HOST_VM_NAME=storage1' "$f"
  grep -qx 'HOST_VM_ORDER=10' "$f"
  grep -qx 'HOST_VM_REGISTRY_MAC=525400aabb11' "$f"
  grep -qx 'HOST_VM_NIC_MAC=52:54:00:aa:bb:11' "$f"
  grep -qx 'HOST_VM_MEMORY_MIB=4096' "$f"
  grep -qx 'HOST_VM_VCPUS=2' "$f"
  grep -qx 'HOST_VM_BRIDGES=br-prov' "$f"
  grep -qx 'HOST_VM_DISKS=ata-DATA1,ata-DATA2' "$f"
  grep -qx 'systemctl start --no-block hps-host-vm@storage1.service' "$TEST_DIR/calls"
  # bootstrap.conf is not touched
  never -q 'HOST_VM\|CLUSTER_VM' "$TEST_DIR/persist/bootstrap.conf"
}

@test "a VM with no disk is a record with no HOST_VM_DISKS line (a compute host that boots into RAM), and two bridges are kept in NIC order" {
  run add compute1 52:54:00:aa:bb:21 20 4096 2 --bridge br-prov --bridge br-lab
  [ "$status" -eq 0 ]
  [[ "$output" == *"bridges=br-prov,br-lab disks=none new"* ]]
  grep -qx 'HOST_VM_BRIDGES=br-prov,br-lab' "$H/compute1.conf"
  never -q 'HOST_VM_DISKS' "$H/compute1.conf"
}

@test "the order: each instance is after every instance of a lower order and after nothing else; a removed VM leaves no drop-in and no After=" {
  add storage1 52:54:00:aa:bb:11 10 1024 1 --disk ata-DATA1
  add storage2 52:54:00:aa:bb:12 10 1024 1 --disk ata-DATA2
  add compute1 52:54:00:aa:bb:21 20 1024 1
  add compute2 52:54:00:aa:bb:22 20 1024 1
  add compute3 52:54:00:aa:bb:23 30 1024 1
  [ ! -e "$UD/hps-host-vm@storage1.service.d" ]
  [ ! -e "$UD/hps-host-vm@storage2.service.d" ]
  for c in compute1 compute2; do
    [ "$(sed -n 's/^After=//p' "$UD/hps-host-vm@$c.service.d/10-order.conf")" == "hps-host-vm@storage1.service hps-host-vm@storage2.service" ]
  done
  [ "$(sed -n 's/^After=//p' "$UD/hps-host-vm@compute3.service.d/10-order.conf")" == "hps-host-vm@storage1.service hps-host-vm@storage2.service hps-host-vm@compute1.service hps-host-vm@compute2.service" ]
  never -q 'Requires\|Wants\|BindsTo' "$UD/hps-host-vm@compute1.service.d/10-order.conf"
  grep -q 'systemctl daemon-reload' "$TEST_DIR/calls"
  run bash "$N" --remove storage2 --apply
  [ "$status" -eq 0 ]
  [ ! -e "$H/storage2.conf" ]
  [ -f "$H/storage2.conf.prev" ]
  [ "$(sed -n 's/^After=//p' "$UD/hps-host-vm@compute1.service.d/10-order.conf")" == "hps-host-vm@storage1.service" ]
  run bash "$N" --remove compute3 --apply
  [ ! -e "$UD/hps-host-vm@compute3.service.d" ]
}

@test "the names the unit starts, in the order they start" {
  add compute1 52:54:00:aa:bb:21 20 2048 1
  add storage1 52:54:00:aa:bb:11 10 2048 1 --disk ata-DATA1
  add storage0 52:54:00:aa:bb:10 05 2048 1 --disk ata-DATA2
  source "$ROOT/bootstrap/lib/hps-conf.sh"
  export HPS_PERSIST="$TEST_DIR/persist"
  [ "$(hvm_names | tr '\n' ' ')" == "storage0 storage1 compute1 " ]
}

@test "a record again is unchanged and starts nothing while the unit runs; a changed record of a stopped VM is changed and starts it" {
  add storage1 52:54:00:aa:bb:11 10 4096 2 --disk ata-DATA1
  : > "$TEST_DIR/calls"
  run add storage1 52:54:00:aa:bb:11 10 4096 2 --disk ata-DATA1
  [[ "$output" == *"unchanged"* ]]
  never -q '^systemctl start' "$TEST_DIR/calls"
  rm "$TEST_DIR/state/hps-host-vm@storage1.service"
  run add storage1 52:54:00:aa:bb:11 10 6144 2 --disk ata-DATA1
  [ "$status" -eq 0 ]
  [[ "$output" == *"memory=6144"*"changed"* ]]
  grep -qx 'HOST_VM_MEMORY_MIB=6144' "$H/storage1.conf"
  [ -f "$H/storage1.conf.prev" ]
}

@test "refused: a change of a VM that runs (the unit is active, or virsh says it is not shut off)" {
  add storage1 52:54:00:aa:bb:11 10 4096 2 --disk ata-DATA1
  refused "is running" bash "$N" --set storage1 --mac 52:54:00:aa:bb:11 --order 10 --memory 6144 --vcpus 2 --disk ata-DATA1 --apply
  rm "$TEST_DIR/state/hps-host-vm@storage1.service"
  echo running > "$TEST_DIR/vm.state.storage1"
  refused "is running" bash "$N" --set storage1 --mac 52:54:00:aa:bb:11 --order 10 --memory 6144 --vcpus 2 --disk ata-DATA1 --apply
  echo "shut off" > "$TEST_DIR/vm.state.storage1"
  run bash "$N" --set storage1 --mac 52:54:00:aa:bb:11 --order 10 --memory 6144 --vcpus 2 --disk ata-DATA1 --apply
  [ "$status" -eq 0 ]
}

@test "refused: two VMs naming the same whole disk, whichever way round, and the same disk twice in one VM" {
  add storage1 52:54:00:aa:bb:11 10 2048 1 --disk ata-DATA1 --disk ata-DATA2
  refused "disk ata-DATA2 is named by the host VM storage1" bash "$N" --set storage2 --mac 52:54:00:aa:bb:12 --order 10 --memory 2048 --vcpus 1 --disk ata-DATA3 --disk ata-DATA2 --apply
  refused "is given twice" bash "$N" --set storage2 --mac 52:54:00:aa:bb:12 --order 10 --memory 2048 --vcpus 1 --disk ata-DATA3 --disk ata-DATA3 --apply
  # the VM's own disks are not "another VM's": a change keeps them
  rm "$TEST_DIR/state/hps-host-vm@storage1.service"
  run bash "$N" --set storage1 --mac 52:54:00:aa:bb:11 --order 10 --memory 2048 --vcpus 1 --disk ata-DATA1 --disk ata-DATA2 --disk ata-DATA3
  [ "$status" -eq 0 ]
}

@test "refused: a disk that is the layer's boot disk, state volume, persist or recovery disk, a partition, and a disk that is not there" {
  refused "disk of the layer itself" bash "$N" --set storage1 --mac 52:54:00:aa:bb:11 --order 10 --memory 2048 --vcpus 1 --disk ata-BOOT --apply
  refused "disk of the layer itself" bash "$N" --set storage1 --mac 52:54:00:aa:bb:11 --order 10 --memory 2048 --vcpus 1 --disk ata-USB --apply
  refused "is not a whole disk" bash "$N" --set storage1 --mac 52:54:00:aa:bb:11 --order 10 --memory 2048 --vcpus 1 --disk ata-BOOT-part4 --apply
  refused "does not exist on this host" bash "$N" --set storage1 --mac 52:54:00:aa:bb:11 --order 10 --memory 2048 --vcpus 1 --disk ata-NONE --apply
  refused "is a name under /dev/disk/by-id" bash "$N" --set storage1 --mac 52:54:00:aa:bb:11 --order 10 --memory 2048 --vcpus 1 --disk /dev/sdb --apply
}

@test "refused: the layer's own disks that cannot be told, when a VM names a disk" {
  : > "$TEST_DIR/lsblk.P"
  sed -i '/^STATE_DEVICE/d' "$TEST_DIR/persist/bootstrap.conf"
  refused "cannot be told" bash "$N" --set storage1 --mac 52:54:00:aa:bb:11 --order 10 --memory 2048 --vcpus 1 --disk ata-DATA1 --apply
  # a VM with no disk hands over none, so it needs no such reading
  run add compute1 52:54:00:aa:bb:21 20 2048 1
  [ "$status" -eq 0 ]
}

@test "refused: memory of all the VMs together above the host's RAM less the reserve; the reserve is given or 8192; each VM at least 1024 and at most the host's" {
  add storage1 52:54:00:aa:bb:11 10 6144 2 --disk ata-DATA1
  add compute1 52:54:00:aa:bb:21 20 2048 2
  # 16384 less 8192 is 8192: 6144 + 2048 is the whole of it
  refused "would hold 9216 MiB together" bash "$N" --set compute2 --mac 52:54:00:aa:bb:22 --order 20 --memory 1024 --vcpus 1 --apply
  refused "is under 1024 MiB" bash "$N" --set compute2 --mac 52:54:00:aa:bb:22 --order 20 --memory 512 --vcpus 1 --apply
  refused "above the host's RAM (16384 MiB)" bash "$N" --set compute2 --mac 52:54:00:aa:bb:22 --order 20 --memory 20000 --vcpus 1 --apply
  # a smaller reserve leaves more
  run bash "$N" --set compute2 --mac 52:54:00:aa:bb:22 --order 20 --memory 1024 --vcpus 1 --reserve 4096 --apply
  [ "$status" -eq 0 ]
  # a change counts the VM once, not twice
  rm "$TEST_DIR/state/hps-host-vm@compute1.service"
  run bash "$N" --set compute1 --mac 52:54:00:aa:bb:21 --order 20 --memory 3072 --vcpus 2 --reserve 4096 --apply
  [ "$status" -eq 0 ]
}

@test "refused: the guests' memory budget of the host (guest_mem_max_mib), for the VMs together" {
  mkdir -p "$TEST_DIR/run"
  echo 'host_reserve_mem_mib=8192 guest_mem_max_mib=6000' > "$TEST_DIR/run/host-reserve"
  add storage1 52:54:00:aa:bb:11 10 4096 2 --disk ata-DATA1
  refused "above the memory budget of this host's guests (6000 MiB" bash "$N" --set compute1 --mac 52:54:00:aa:bb:21 --order 20 --memory 2048 --vcpus 1 --apply
  run bash "$N" --set compute1 --mac 52:54:00:aa:bb:21 --order 20 --memory 1904 --vcpus 1 --apply
  [ "$status" -eq 0 ]
}

@test "refused: vcpus of all the VMs together above the host's CPUs; one VM above them" {
  add storage1 52:54:00:aa:bb:11 10 2048 5 --disk ata-DATA1
  refused "would hold 9 vcpus together" bash "$N" --set compute1 --mac 52:54:00:aa:bb:21 --order 20 --memory 2048 --vcpus 4 --apply
  refused "above the host's CPUs (8)" bash "$N" --set compute1 --mac 52:54:00:aa:bb:21 --order 20 --memory 2048 --vcpus 9 --apply
  run add compute1 52:54:00:aa:bb:21 20 2048 3
  [ "$status" -eq 0 ]
}

@test "refused: a MAC that is multicast, all zero, the boot NIC's or another VM's; a name, a number, a bridge that is not one" {
  add storage1 52:54:00:aa:bb:11 10 2048 1 --disk ata-DATA1
  refused "multicast" bash "$N" --set c1 --mac 53:54:00:aa:bb:21 --order 20 --memory 2048 --vcpus 1 --apply
  refused "all-zero" bash "$N" --set c1 --mac 00:00:00:00:00:00 --order 20 --memory 2048 --vcpus 1 --apply
  refused "boot NIC" bash "$N" --set c1 --mac aa:bb:cc:dd:ee:01 --order 20 --memory 2048 --vcpus 1 --apply
  refused "MAC of the host VM storage1" bash "$N" --set c1 --mac 52:54:00:aa:bb:11 --order 20 --memory 2048 --vcpus 1 --apply
  refused "lower-case MAC" bash "$N" --set c1 --mac 52:54:00:AA:BB:21 --order 20 --memory 2048 --vcpus 1 --apply
  refused "1 to 17 characters" bash "$N" --set Compute_1 --mac 52:54:00:aa:bb:21 --order 20 --memory 2048 --vcpus 1 --apply
  refused "1 to 17 characters" bash "$N" --set abcdefghijklmnopqr --mac 52:54:00:aa:bb:21 --order 20 --memory 2048 --vcpus 1 --apply
  refused "--order is a whole number from 0 to 99" bash "$N" --set c1 --mac 52:54:00:aa:bb:21 --order 100 --memory 2048 --vcpus 1 --apply
  refused "--bridge is br-NAME" bash "$N" --set c1 --mac 52:54:00:aa:bb:21 --order 20 --memory 2048 --vcpus 1 --bridge eth0 --apply
  refused "--bridge br-lab is given twice" bash "$N" --set c1 --mac 52:54:00:aa:bb:21 --order 20 --memory 2048 --vcpus 1 --bridge br-lab --bridge br-lab --apply
  refused "at most 4 bridges" bash "$N" --set c1 --mac 52:54:00:aa:bb:21 --order 20 --memory 2048 --vcpus 1 --bridge br-a --bridge br-b --bridge br-c --bridge br-d --bridge br-e --apply
  refused "at most 8 disks" bash "$N" --set c1 --mac 52:54:00:aa:bb:21 --order 20 --memory 2048 --vcpus 1 --disk a1 --disk a2 --disk a3 --disk a4 --disk a5 --disk a6 --disk a7 --disk a8 --disk a9 --apply
  refused "--memory is a whole number" bash "$N" --set c1 --mac 52:54:00:aa:bb:21 --order 20 --memory 2G --vcpus 1 --apply
}

@test "refused both ways: a host that has a cluster VM takes no host VM, and a host that has host VMs takes no cluster VM" {
  printf 'CLUSTER_VM_NIC_MAC=52:54:00:aa:bb:03\nCLUSTER_VM_DISKS=ata-DATA1\n' >> "$TEST_DIR/persist/bootstrap.conf"
  refused "has a cluster VM" bash "$N" --set storage1 --mac 52:54:00:aa:bb:11 --order 10 --memory 2048 --vcpus 1 --apply
  sed -i '/^CLUSTER_VM_/d' "$TEST_DIR/persist/bootstrap.conf"
  add storage1 52:54:00:aa:bb:11 10 2048 1 --disk ata-DATA1
  before=$(snap)
  run bash "$C" --mac 52:54:00:aa:bb:03 --disk ata-DATA2 --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"refused: this host runs host VMs (storage1): a host has either a cluster VM or host VMs, never both"* ]]
  [ "$before" == "$(snap)" ]
  # with the host VMs removed the cluster VM is accepted, as it was
  run bash "$N" --remove storage1 --apply
  run bash "$C" --mac 52:54:00:aa:bb:03 --disk ata-DATA2
  [ "$status" -eq 0 ]
  [[ "$output" == *"CLUSTER-VM mac=52:54:00:aa:bb:03"* ]]
}

@test "remove: a record that is not there is a success; a running instance is stopped first; the record is kept as .prev; no disk is touched" {
  run bash "$N" --remove ghost --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"no record of ghost"* ]]
  add storage1 52:54:00:aa:bb:11 10 2048 1 --disk ata-DATA1
  before=$(snap)
  run bash "$N" --remove storage1
  [ "$status" -eq 0 ]
  [[ "$output" == *"stop hps-host-vm@storage1.service"* ]]
  [[ "$output" == *"DRY-RUN nothing was changed"* ]]
  [ "$before" == "$(snap)" ]
  : > "$TEST_DIR/calls"
  run bash "$N" --remove storage1 --apply
  [ "$status" -eq 0 ]
  [ "$(grep -n 'systemctl stop hps-host-vm@storage1.service' "$TEST_DIR/calls" | head -n 1 | cut -d: -f1)" -ge 1 ]
  [ ! -f "$H/storage1.conf" ]
  [ -f "$H/storage1.conf.prev" ]
  never -qE 'wipefs|mkfs|zpool|vm-undefine' "$TEST_DIR/calls"
}

@test "start and stop: a dry run says what it would do; --apply starts without waiting or stops; a stopped or running VM is said" {
  add compute1 52:54:00:aa:bb:21 20 2048 1
  run bash "$N" --start compute1
  [[ "$output" == *"runs already"* ]]
  rm "$TEST_DIR/state/hps-host-vm@compute1.service"
  : > "$TEST_DIR/calls"
  run bash "$N" --start compute1
  [ "$status" -eq 0 ]
  [[ "$output" == *"DRY-RUN nothing was changed"* ]]
  never -q '^systemctl start' "$TEST_DIR/calls"
  run bash "$N" --start compute1 --apply
  [ "$status" -eq 0 ]
  grep -qx 'systemctl start --no-block hps-host-vm@compute1.service' "$TEST_DIR/calls"
  run bash "$N" --stop compute1
  [[ "$output" == *"DRY-RUN"* ]]
  [ -f "$TEST_DIR/state/hps-host-vm@compute1.service" ]
  run bash "$N" --stop compute1 --apply
  [ "$status" -eq 0 ]
  [ ! -f "$TEST_DIR/state/hps-host-vm@compute1.service" ]
  run bash "$N" --stop compute1 --apply
  [[ "$output" == *"is not running"* ]]
  refused "no record of the host VM nothere" bash "$N" --start nothere --apply
}

@test "usage: no action, two actions, an option the action does not take" {
  run bash "$N" --apply
  [ "$status" -eq 2 ]
  run bash "$N" --set a --remove b
  [ "$status" -eq 2 ]
  run bash "$N" --remove storage1 --memory 2048
  [ "$status" -eq 2 ]
  run bash "$N" --set storage1 --mac 52:54:00:aa:bb:11
  [ "$status" -eq 2 ]
}

@test "a host with no deployment is refused" {
  rm "$TEST_DIR/persist/bootstrap.conf"
  run bash "$N" --set storage1 --mac 52:54:00:aa:bb:11 --order 10 --memory 2048 --vcpus 1
  [ "$status" -eq 3 ]
  [[ "$output" == *"no bootstrap.conf"* ]]
}

# ---- host-vm-ensure -----------------------------------------------------------------------------------------------------------

record() { # NAME NIC ORDER MEM CPUS BRIDGES DISKS
  mkdir -p "$H"
  { printf 'HOST_VM_NAME=%s\nHOST_VM_ORDER=%s\nHOST_VM_REGISTRY_MAC=%s\nHOST_VM_NIC_MAC=%s\nHOST_VM_MEMORY_MIB=%s\nHOST_VM_VCPUS=%s\nHOST_VM_BRIDGES=%s\n' \
    "$1" "$3" "${2//:/}" "$2" "$4" "$5" "$6"; [[ -z ${7:-} ]] || printf 'HOST_VM_DISKS=%s\n' "$7"; } > "$H/$1.conf"
}

@test "ensure start: vm-define with the record's figures, the first NIC with the fixed MAC and the others plain, network boot, the disks in order; then vm-start" {
  record storage1 52:54:00:aa:bb:11 10 4096 2 br-prov,br-lab ata-DATA2,ata-DATA1
  run bash "$E" start storage1
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -v '^vm-status' "$TEST_DIR/calls" > "$TEST_DIR/calls.cmd"
  [ "$(sed -n 1p "$TEST_DIR/calls.cmd")" == "vm-define storage1 --boot network --memory 4096 --vcpus 2 --net br-prov --mac 52:54:00:aa:bb:11 --net br-lab --host-disk ata-DATA2 --host-disk ata-DATA1" ]
  [ "$(sed -n 2p "$TEST_DIR/calls.cmd")" == "vm-start storage1" ]
  [ "$(wc -l < "$TEST_DIR/calls.cmd")" -eq 2 ]
  never -q -- ' --disk \| --image\|vm-image-write\|vm-seed-write\|wipefs\|mkfs\|zpool\|zfs' "$TEST_DIR/calls"
}

@test "ensure start: a VM with no disk is defined with no --host-disk and starts (it boots into RAM)" {
  record compute1 52:54:00:aa:bb:21 20 2048 2 br-prov
  run bash "$E" start compute1
  [ "$status" -eq 0 ]
  grep -qx 'vm-define compute1 --boot network --memory 2048 --vcpus 2 --net br-prov --mac 52:54:00:aa:bb:21' "$TEST_DIR/calls"
  grep -qx 'vm-start compute1' "$TEST_DIR/calls"
}

@test "ensure start: no record is a success that starts nothing; a record on a host that has a cluster VM is refused (3); a bad record is refused (3)" {
  run bash "$E" start nothere
  [ "$status" -eq 0 ]
  [[ "$output" == *"no record of the host VM nothere"* ]]
  [ ! -s "$TEST_DIR/calls" ]
  record compute1 52:54:00:aa:bb:21 20 2048 2 br-prov
  printf 'CLUSTER_VM_NIC_MAC=52:54:00:aa:bb:03\n' >> "$TEST_DIR/persist/bootstrap.conf"
  run bash "$E" start compute1
  [ "$status" -eq 3 ]
  [[ "$output" == *"has a cluster VM"* ]]
  [ ! -s "$TEST_DIR/calls" ]
  sed -i '/^CLUSTER_VM_/d' "$TEST_DIR/persist/bootstrap.conf"
  sed -i 's/^HOST_VM_NIC_MAC=.*/HOST_VM_NIC_MAC=nonsense/' "$H/compute1.conf"
  run bash "$E" start compute1
  [ "$status" -eq 3 ]
  [ ! -s "$TEST_DIR/calls" ]
}

@test "ensure start: a disk or a bridge that is not there keeps the VM down after the bound, the line names it, nothing is defined; a VM that runs is left" {
  record storage1 52:54:00:aa:bb:11 10 4096 2 br-prov,br-gone ata-DATA1
  run bash "$E" start storage1
  [ "$status" -eq 1 ]
  [[ "$output" == *"stays down"*"bridge br-gone"* ]]
  never -q '^vm-define\|^vm-start' "$TEST_DIR/calls"
  record storage1 52:54:00:aa:bb:11 10 4096 2 br-prov ata-DATA1,ata-NONE
  run bash "$E" start storage1
  [ "$status" -eq 1 ]
  [[ "$output" == *"disk ata-NONE"* ]]
  echo "VM storage1 running" > "$TEST_DIR/status.out"
  run bash "$E" start storage1
  [ "$status" -eq 0 ]
  [[ "$output" == *"runs already"* ]]
  never -q '^vm-define\|^vm-start' "$TEST_DIR/calls"
}

@test "ensure start: a definition that differs is made again with --replace; a failed vm-start fails the unit" {
  record compute1 52:54:00:aa:bb:21 20 2048 2 br-prov
  printf '3\n' > "$TEST_DIR/rc.vm-define"
  echo "[vm-define] refused: compute1 is defined differently (spec abc, wanted def); use --replace to redefine" > "$TEST_DIR/say.vm-define"
  run bash "$E" start compute1
  [ "$status" -eq 1 ]
  [ "$(grep -c '^vm-define' "$TEST_DIR/calls")" -eq 2 ]
  grep -q '^vm-define compute1 .* --replace$' "$TEST_DIR/calls"
  rm "$TEST_DIR/rc.vm-define"
  printf '1\n' > "$TEST_DIR/rc.vm-start"
  run bash "$E" start compute1
  [ "$status" -eq 1 ]
  [[ "$output" == *"vm-start failed"* ]]
}

@test "ensure stop: vm-stop NAME with a bound of 180 seconds and --force; not defined is a success; a failure is not; usage" {
  run bash "$E" stop compute1
  [ "$status" -eq 0 ]
  [ "$(grep -v '^vm-status' "$TEST_DIR/calls")" == "vm-stop compute1 --timeout 180 --force" ]
  printf '4\n' > "$TEST_DIR/rc.vm-stop"
  run bash "$E" stop compute1
  [ "$status" -eq 0 ]
  printf '1\n' > "$TEST_DIR/rc.vm-stop"
  run bash "$E" stop compute1
  [ "$status" -eq 1 ]
  run bash "$E" restart compute1
  [ "$status" -eq 2 ]
  run bash "$E" start
  [ "$status" -eq 2 ]
  run bash "$E" start Bad_Name
  [ "$status" -eq 2 ]
}

# ---- host-vm-status -----------------------------------------------------------------------------------------------------------

@test "status: each record in the order they start, its disks, unit and VM state, and the virtualisation of each VM; no write, no start" {
  record compute1 52:54:00:aa:bb:21 20 2048 2 br-prov
  record storage1 52:54:00:aa:bb:11 10 4096 2 br-prov ata-DATA1,ata-NONE
  echo active > "$TEST_DIR/state/hps-host-vm@storage1.service"
  echo running > "$TEST_DIR/vm.state.storage1"
  printf "<domain type='kvm'>\n" > "$TEST_DIR/vm.xml.storage1"
  : > "$TEST_DIR/dev/kvm"
  export HPS_CVM_DEV_KVM="$TEST_DIR/dev/kvm" HPS_CVM_SYS_MODULE="$TEST_DIR/nomodule"
  run bash "$S"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"vm storage1: record yes"* ]]
  [[ "$output" == *"disk 1: ata-DATA1 present=yes"* ]]
  [[ "$output" == *"disk 2: ata-NONE present=no"* ]]
  [[ "$output" == *"disks: none (the VM boots from the network into RAM)"* ]]
  [[ "$output" == *"unit hps-host-vm@storage1.service: active"* ]]
  [[ "$output" == *"VM storage1: running"* ]]
  [[ "$output" == *"virtualisation: kvm (nested unknown on this host)"* ]]
  [[ "$output" == *"HOST-VM name=storage1 order=10 unit=active vm=running disks=1/2"* ]]
  [[ "$output" == *"HOST-VM name=compute1 order=20 unit=inactive vm=not_defined disks=0/0"* ]]
  [[ "$output" == *"HOST-VM-STATUS vms=2 active=1 running=1"* ]]
  [ "$(grep -n 'HOST-VM name=' <<< "$output" | head -n 1 | cut -d: -f2 | cut -d' ' -f2)" == "name=storage1" ]
  never -qE '^(vm-define|vm-start|vm-stop)|systemctl (start|stop)' "$TEST_DIR/calls"
}

@test "status: no record; an argument is a usage error; a host with no deployment is refused" {
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"HOST-VM-STATUS vms=0 active=0 running=0"* ]]
  run bash "$S" now
  [ "$status" -eq 2 ]
  rm "$TEST_DIR/persist/bootstrap.conf"
  run bash "$S"
  [ "$status" -eq 3 ]
}

@test "status: a paused VM says why, ends its line with reason=, and shows the last 15 lines of its QEMU log; a running VM shows none of it" {
  record storage1 52:54:00:aa:bb:11 10 4096 2 br-prov ata-DATA1
  record compute1 52:54:00:aa:bb:21 20 2048 2 br-prov
  mkdir -p "$TEST_DIR/qemu"
  for i in $(seq 1 20); do echo "qemu line $i"; done > "$TEST_DIR/qemu/storage1.log"
  for i in $(seq 1 20); do echo "qemu line $i"; done > "$TEST_DIR/qemu/compute1.log"
  export HPS_HVM_QEMU_LOG_DIR="$TEST_DIR/qemu"
  echo paused > "$TEST_DIR/vm.state.storage1"
  echo "I/O error" > "$TEST_DIR/vm.reason.storage1"
  echo running > "$TEST_DIR/vm.state.compute1"
  run bash "$S"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"VM storage1: paused (ioerror)"* ]]
  [[ "$output" == *"HOST-VM name=storage1 order=10 unit=inactive vm=paused disks=1/1 reason=ioerror"* ]]
  [[ "$output" == *"qemu log of storage1 (last 15 lines):"* ]]
  [[ "$output" == *"qemu line 20"* ]]
  [[ "$output" == *"qemu line 6"* ]]
  [[ "$output" != *"qemu line 5"$'\n'* ]]
  # the running VM: the line as it was, no reason, no log
  [[ "$output" == *"VM compute1: running"* ]]
  [[ "$output" == *"HOST-VM name=compute1 order=20 unit=inactive vm=running disks=0/0"$'\n'* ]]
  [[ "$output" != *"HOST-VM name=compute1"*"reason="* ]]
  [[ "$output" != *"qemu log of compute1"* ]]
  grep -qx 'virsh -c qemu:///system domstate --reason storage1' "$TEST_DIR/calls"
  never -q 'domstate --reason compute1' "$TEST_DIR/calls"
  [[ "$output" == *"HOST-VM-STATUS vms=2 active=0 running=1"* ]]
}

@test "status: the reason is unknown when virsh does not say; a missing or unreadable QEMU log is one line and the listing goes on; a shut off VM shows the log only while its unit is active" {
  record storage1 52:54:00:aa:bb:11 10 4096 2 br-prov ata-DATA1
  export HPS_HVM_QEMU_LOG_DIR="$TEST_DIR/qemu"
  echo paused > "$TEST_DIR/vm.state.storage1"
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"VM storage1: paused (unknown)"* ]]
  [[ "$output" == *"vm=paused disks=1/1 reason=unknown"* ]]
  [[ "$output" == *"qemu log of storage1: not read ("*"/qemu/storage1.log is missing or not readable)"* ]]
  [[ "$output" == *"HOST-VM-STATUS vms=1"* ]]
  # shut off, the unit not active: no log; the unit active: the log
  mkdir -p "$TEST_DIR/qemu"
  echo "qemu died" > "$TEST_DIR/qemu/storage1.log"
  echo "shut off" > "$TEST_DIR/vm.state.storage1"
  echo crashed > "$TEST_DIR/vm.reason.storage1"
  run bash "$S"
  [[ "$output" == *"VM storage1: shut off (crashed)"* ]]
  [[ "$output" != *"qemu log of storage1"* ]]
  [[ "$output" != *"reason="* ]]
  echo active > "$TEST_DIR/state/hps-host-vm@storage1.service"
  run bash "$S"
  [[ "$output" == *"qemu log of storage1 (last 15 lines):"* ]]
  [[ "$output" == *"qemu died"* ]]
  [[ "$output" != *"HOST-VM name=storage1"*"reason="* ]]
}

# ---- resume ---------------------------------------------------------------------------------------------------------------------

# paused NAME [REASON]: the VM is paused (the reason as libvirt words it)
paused() {
  rm -f "$TEST_DIR/vm.reason.$1" "$TEST_DIR/vm.seq.$1"
  echo paused > "$TEST_DIR/vm.state.$1"
  [[ -z ${2:-} ]] || echo "$2" > "$TEST_DIR/vm.reason.$1"
}

@test "resume: a dry run says what it would do and resumes nothing; --apply resumes a VM paused by an I/O error and says it runs" {
  export HPS_VM_SETTLE=0 HPS_VM_STEP=0
  record storage1 52:54:00:aa:bb:11 10 4096 2 br-prov ata-DATA1,ata-DATA2
  paused storage1 "I/O error"
  : > "$TEST_DIR/calls"
  run bash "$N" --resume storage1
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"HOST-VM resume name=storage1 dry-run"* ]]
  [[ "$output" == *"DRY-RUN nothing was changed"* ]]
  never -q 'resume storage1' "$TEST_DIR/calls"
  run bash "$N" --resume storage1 --apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"HOST-VM resume name=storage1"* ]]
  [[ "$output" == *"HOST-VM done: storage1 is running again"* ]]
  grep -qx 'virsh -c qemu:///system resume storage1' "$TEST_DIR/calls"
  # a VM that is running again is not paused: refused
  refused "not-paused" bash "$N" --resume storage1 --apply
}

@test "resume: a settle is waited for, and the VM must still run after it" {
  export HPS_VM_SETTLE=0 HPS_VM_STEP=0
  record storage1 52:54:00:aa:bb:11 10 4096 2 br-prov ata-DATA1
  paused storage1 "I/O error"
  printf 'running\nrunning\n' > "$TEST_DIR/vm.after.storage1"
  run bash "$N" --resume storage1 --apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"HOST-VM done: storage1 is running again"* ]]
}

@test "resume: refused (3, REFUSED not-paused) for a VM that is running or shut off, and nothing is resumed" {
  record storage1 52:54:00:aa:bb:11 10 4096 2 br-prov ata-DATA1
  echo running > "$TEST_DIR/vm.state.storage1"
  run bash "$N" --resume storage1 --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"REFUSED not-paused storage1 is running, not paused"* ]]
  echo "shut off" > "$TEST_DIR/vm.state.storage1"
  run bash "$N" --resume storage1 --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"REFUSED not-paused storage1 is shut off, not paused"* ]]
  never -q 'resume storage1' "$TEST_DIR/calls"
}

@test "resume: refused (3) with no record of the VM" {
  paused ghost "I/O error"
  refused "no record of the host VM ghost" bash "$N" --resume ghost --apply
  never -q 'resume ghost' "$TEST_DIR/calls"
}

@test "resume: refused (3, REFUSED operator-paused) when the pause was not an I/O error, unless --any-reason; the disks are not checked then" {
  export HPS_VM_SETTLE=0 HPS_VM_STEP=0
  record storage1 52:54:00:aa:bb:11 10 4096 2 br-prov ata-NONE
  paused storage1 "user"
  run bash "$N" --resume storage1 --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"REFUSED operator-paused storage1 is paused (user), not by an I/O error: it is resumed only with --any-reason"* ]]
  never -q 'resume storage1' "$TEST_DIR/calls"
  run bash "$N" --resume storage1 --any-reason --apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"HOST-VM done: storage1 is running again"* ]]
  grep -qx 'virsh -c qemu:///system resume storage1' "$TEST_DIR/calls"
  # an unreadable reason is not an I/O error either
  paused storage1
  run bash "$N" --resume storage1 --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"REFUSED operator-paused storage1 is paused (unknown)"* ]]
}

@test "resume: an I/O-error pause is refused (3, REFUSED disk) while a disk of the record is not there or is not a whole disk; --any-reason does not skip that check" {
  record storage1 52:54:00:aa:bb:11 10 4096 2 br-prov ata-DATA1,ata-NONE
  paused storage1 "I/O error"
  run bash "$N" --resume storage1 --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"REFUSED disk disk ata-NONE of storage1 is not there (no "*"/byid/ata-NONE)"* ]]
  run bash "$N" --resume storage1 --any-reason --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"REFUSED disk disk ata-NONE"* ]]
  # a disk that is a partition
  record storage1 52:54:00:aa:bb:11 10 4096 2 br-prov ata-DATA1,ata-BOOT-part4
  run bash "$N" --resume storage1 --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"REFUSED disk disk ata-BOOT-part4 of storage1 is not a block device (it is 'part')"* ]]
  never -q 'resume storage1' "$TEST_DIR/calls"
}

@test "resume: a VM that pauses again is exit 1, with no retry, and the line points at stop and start" {
  export HPS_VM_SETTLE=0 HPS_VM_STEP=0
  record storage1 52:54:00:aa:bb:11 10 4096 2 br-prov ata-DATA1
  paused storage1 "I/O error"
  # paused at once
  printf 'paused|I/O error\n' > "$TEST_DIR/vm.after.storage1"
  run bash "$N" --resume storage1 --apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"storage1 paused again (ioerror)"* ]]
  [[ "$output" == *"host-vm-stop HOST storage1 --apply, then host-vm-start"* ]]
  [[ "$output" != *"HOST-VM done"* ]]
  # running, then paused after the settle
  paused storage1 "I/O error"
  printf 'running\npaused|I/O error\n' > "$TEST_DIR/vm.after.storage1"
  : > "$TEST_DIR/calls"
  run bash "$N" --resume storage1 --apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"storage1 is paused (ioerror) 0s after the resume"* ]]
  [ "$(grep -c 'resume storage1' "$TEST_DIR/calls")" -eq 1 ]
}

@test "resume: a state that cannot be read is exit 1 and never a resume; a failed virsh resume is exit 1" {
  record storage1 52:54:00:aa:bb:11 10 4096 2 br-prov ata-DATA1
  : > "$TEST_DIR/calls"
  run bash "$N" --resume storage1 --apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot read the state of storage1: nothing resumed"* ]]
  never -q 'resume storage1' "$TEST_DIR/calls"
  paused storage1 "I/O error"
  : > "$TEST_DIR/vm.resume.fail"
  run bash "$N" --resume storage1 --apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"virsh resume storage1 failed"* ]]
}

@test "resume: --any-reason belongs to --resume, and --resume takes no other option; a name that is not one is refused" {
  run bash "$N" --start storage1 --any-reason
  [ "$status" -eq 2 ]
  run bash "$N" --resume storage1 --memory 2048
  [ "$status" -eq 2 ]
  run bash "$N" --resume
  [ "$status" -eq 2 ]
  run bash "$N" --resume Bad_Name
  [ "$status" -eq 3 ]
}

# ---- the unit and the bundle --------------------------------------------------------------------------------------------------

@test "the unit: a template after the boot server's unit, the bridges and libvirt, requiring none of the first, a bounded stop above the VM's, and no order between instances in the file" {
  U="$ROOT/bootstrap/units/hps-host-vm@.service"
  grep -qx 'After=hps-ips.service' "$U"
  never -E '^(Requires|Wants|BindsTo|PartOf|Requisite)=.*hps-ips' "$U"
  never -E '^(Requires|BindsTo|PartOf|Requisite)=.*hps-host-vm' "$U"
  grep -E '^After=.*hps-bridges.service' "$U"
  grep -E '^After=.*libvirtd.service' "$U"
  grep -qx 'Type=oneshot' "$U"
  grep -qx 'RemainAfterExit=yes' "$U"
  grep -qx 'ExecStart=/usr/local/sbin/host-vm-ensure start %i' "$U"
  grep -qx 'ExecStop=/usr/local/sbin/host-vm-ensure stop %i' "$U"
  grep -qx 'EnvironmentFile=-/etc/default/hps-bootstrap' "$U"
  grep -qx 'ConditionPathExists=/hps-persist/host-vms/%i.conf' "$U"
  grep -qx 'RestartPreventExitStatus=3' "$U"
  stop=$(sed -n 's/^TimeoutStopSec=//p' "$U")
  [ "$stop" -gt 180 ]
  grep -q 'STOP_TIMEOUT=${HPS_CLUSTER_VM_STOP_TIMEOUT:-180}' "$E"
  # the cluster VM's unit is as it was
  grep -qx 'ExecStart=/usr/local/sbin/cluster-vm-ensure start' "$ROOT/bootstrap/units/hps-cluster-vm.service"
}

@test "the layer's bundle carries the scripts and the template unit, and the allowlist names the two a boot server may ask and not the unit's" {
  source "$ROOT/lib/functions.d/node-bundle-functions.sh"
  hps_log() { :; }
  node_bundle_tar "$ROOT" layer > "$TEST_DIR/b.tgz"
  mkdir "$TEST_DIR/x"
  tar -xzf "$TEST_DIR/b.tgz" -C "$TEST_DIR/x"
  for f in bootstrap-host-vm host-vm-ensure host-vm-status vm-define vm-start vm-stop vm-status net-bridge-ensure; do
    [ -x "$TEST_DIR/x/actions/$f" ]
  done
  [ -f "$TEST_DIR/x/units/hps-host-vm@.service" ]
  grep -qx 'bootstrap-host-vm profile=bootstrap' "$TEST_DIR/x/allowlist"
  grep -qx 'host-vm-status profile=bootstrap' "$TEST_DIR/x/allowlist"
  never -q '^host-vm-ensure' "$TEST_DIR/x/allowlist"
  [ -f "$TEST_DIR/x/lib/hps-conf.sh" ]
}

@test "the cluster VM's own scripts and the shared node scripts are as they were" {
  git -C "$ROOT" rev-parse --verify -q main > /dev/null || skip "no main branch to compare with"
  # net-bridge-ensure is changed on purpose: its cold-start fallback builds the bridges the layer's records name (docs/BOOTSTRAP.md, "The bridges at a cold start")
  # host-reserve-apply is changed on purpose too: a run the boot server did not answer keeps a good record and asks for a retry (docs/BOOTSTRAP.md, hps-reserve-refresh)
  run git -C "$ROOT" diff --stat main -- node-manager/nixos-26/scripts ':(exclude)node-manager/nixos-26/scripts/net-bridge-ensure' ':(exclude)node-manager/nixos-26/scripts/host-reserve-apply' bootstrap/scripts/cluster-vm-ensure bootstrap/scripts/cluster-vm-status bootstrap/units/hps-cluster-vm.service
  [ -z "$output" ]
}

# ---- the faults of the first run on a real layer host --------------------------------------------------------------------------

@test "ensure start: the former cluster VM, defined and shut off, is undefined before a record's disk is handed over; a running one, or a VM with no disk, is left" {
  record storage1 52:54:00:aa:bb:11 10 4096 2 br-prov ata-DATA1
  echo "VM cluster-vm shut off" > "$TEST_DIR/status.out"
  run bash "$E" start storage1
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -v '^vm-status' "$TEST_DIR/calls" > "$TEST_DIR/calls.cmd"
  [ "$(sed -n 1p "$TEST_DIR/calls.cmd")" == "vm-undefine cluster-vm" ]
  [[ "$(sed -n 2p "$TEST_DIR/calls.cmd")" == "vm-define storage1 "* ]]
  : > "$TEST_DIR/calls"
  echo "VM cluster-vm running" > "$TEST_DIR/status.out"
  run bash "$E" start storage1
  never -q '^vm-undefine' "$TEST_DIR/calls"
  : > "$TEST_DIR/calls"
  echo "VM cluster-vm shut off" > "$TEST_DIR/status.out"
  record compute1 52:54:00:aa:bb:21 20 2048 2 br-prov
  run bash "$E" start compute1
  [ "$status" -eq 0 ]
  never -q '^vm-undefine' "$TEST_DIR/calls"
  # a failed undefine fails the unit with its reason
  : > "$TEST_DIR/calls"
  printf '3\n' > "$TEST_DIR/rc.vm-undefine"
  run bash "$E" start storage1
  [ "$status" -eq 1 ]
  [[ "$output" == *"vm-undefine cluster-vm failed"* ]]
  never -q '^vm-define' "$TEST_DIR/calls"
}

@test "ensure start: a VM waits, bounded, while a VM of a lower order is starting or waiting to be tried again, and goes on after the bound; a lower order that is active, failed or inactive holds nothing back" {
  record storage1 52:54:00:aa:bb:11 10 4096 2 br-prov
  record compute1 52:54:00:aa:bb:21 20 2048 2 br-prov
  echo activating > "$TEST_DIR/state/hps-host-vm@storage1.service"
  run bash "$E" start compute1
  [ "$status" -eq 0 ]
  [[ "$output" == *"waiting for storage1 (a lower order) to finish starting"* ]]
  [[ "$output" == *"storage1 (a lower order) still starting after 2s: compute1 goes on"* ]]
  grep -qx 'vm-start compute1' "$TEST_DIR/calls"
  for s in active failed inactive; do
    : > "$TEST_DIR/calls"
    echo "$s" > "$TEST_DIR/state/hps-host-vm@storage1.service"
    run bash "$E" start compute1
    [ "$status" -eq 0 ]
    [[ "$output" != *"waiting for"* ]]
  done
  # a VM of a higher order is not waited for
  echo activating > "$TEST_DIR/state/hps-host-vm@compute1.service"
  run bash "$E" start storage1
  [[ "$output" != *"waiting for"* ]]
}

@test "the unit: a start that fails again and again ends failed (a start limit), and the start is bounded" {
  U="$ROOT/bootstrap/units/hps-host-vm@.service"
  never -q '^StartLimitIntervalSec=0' "$U"
  grep -qx 'StartLimitIntervalSec=1200' "$U"
  grep -qx 'StartLimitBurst=4' "$U"
  grep -qx 'TimeoutStartSec=1000' "$U"
  # the longest honest start fits the bound: the order wait, the wait for disks and bridges, and the wait for the boot server
  ow=$(sed -n 's/^ORDER_WAIT=${HPS_HVM_ORDER_WAIT:-\([0-9]*\)}/\1/p' "$E")
  dw=$(sed -n 's/^WAIT=${HPS_CLUSTER_VM_WAIT:-\([0-9]*\)}/\1/p' "$E")
  iw=$(sed -n 's/^IPS_WAIT=${HPS_HVM_IPS_WAIT:-\([0-9]*\)}/\1/p' "$E")
  [ "$iw" -eq 600 ]
  [ $((ow + dw + iw)) -lt 1000 ]
}

# Cold start of two layer hosts (pm1, 2026-12-16): the host VMs were started before the boot server answered (about 40 s after the boot);
# their firmware tried PXE and HTTP boot, found nothing and stayed in the EFI shell for ever.
@test "ensure start: the VM network-boots, so the start waits for the boot server's answer on its boot channel, then defines and starts it" {
  record storage1 52:54:00:aa:bb:11 10 4096 2 br-prov ata-DATA1
  run bash "$E" start storage1
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" != *"waiting for the boot server"* ]]
  [ "$(wc -l < "$TEST_DIR/curl.log")" -eq 1 ]
  grep -q 'http://192.0.2.5/cgi-bin/boot_manager.sh?cmd=cluster_variable&name=network_dns_domain' "$TEST_DIR/curl.log"
  grep -qx 'vm-start storage1' "$TEST_DIR/calls"
  # a boot server that answers late: the start waits, says so, and goes on at the first answer
  echo 2 > "$TEST_DIR/curl.fail"
  : > "$TEST_DIR/calls"
  : > "$TEST_DIR/curl.log"
  HPS_HVM_IPS_WAIT=30 run bash "$E" start storage1
  [ "$status" -eq 0 ]
  [[ "$output" == *"storage1 network-boots: waiting for the boot server 192.0.2.5 to answer (at most 30s)"* ]]
  [[ "$output" == *"the boot server 192.0.2.5 answers after 2s"* ]]
  [ "$(wc -l < "$TEST_DIR/curl.log")" -eq 3 ]
  # nothing is defined or started before the answer
  [ "$(grep -n '^vm-define' "$TEST_DIR/calls" | cut -d: -f1)" -ge 1 ]
}

@test "ensure start: a boot server that never answers: the VM starts after the bound, the line says it; an HTTP refusal (curl 22) is an answer" {
  record storage1 52:54:00:aa:bb:11 10 4096 2 br-prov
  echo 99 > "$TEST_DIR/curl.fail"
  run bash "$E" start storage1
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"the boot server 192.0.2.5 did not answer in 2s: storage1 is started anyway"* ]]
  grep -qx 'vm-start storage1' "$TEST_DIR/calls"
  : > "$TEST_DIR/calls"
  : > "$TEST_DIR/curl.fail"
  echo 22 > "$TEST_DIR/curl.rc"
  run bash "$E" start storage1
  [ "$status" -eq 0 ]
  [[ "$output" != *"did not answer"* && "$output" != *"waiting for the boot server"* ]]
  grep -qx 'vm-start storage1' "$TEST_DIR/calls"
}

@test "ensure start: the boot server is IPS_ADDRESS of bootstrap.conf, else hps.ips= of the kernel line; with neither there is no wait and no probe; a VM that runs is not probed for" {
  record storage1 52:54:00:aa:bb:11 10 4096 2 br-prov
  sed -i '/^IPS_ADDRESS=/d' "$TEST_DIR/persist/bootstrap.conf"
  echo "BOOT_IMAGE=vmlinuz hps.ips=198.51.100.7 hps.mac=aa:bb" > "$TEST_DIR/cmdline"
  run bash "$E" start storage1
  [ "$status" -eq 0 ]
  grep -q 'http://198.51.100.7/cgi-bin/boot_manager.sh' "$TEST_DIR/curl.log"
  : > "$TEST_DIR/curl.log"
  echo "BOOT_IMAGE=vmlinuz" > "$TEST_DIR/cmdline"
  run bash "$E" start storage1
  [ "$status" -eq 0 ]
  [[ "$output" == *"no boot server address (IPS_ADDRESS of bootstrap.conf, hps.ips=): storage1 is started without waiting for one"* ]]
  [ ! -s "$TEST_DIR/curl.log" ]
  grep -qx 'vm-start storage1' "$TEST_DIR/calls"
  printf 'IPS_ADDRESS=192.0.2.5\n' >> "$TEST_DIR/persist/bootstrap.conf"
  echo "VM storage1 running" > "$TEST_DIR/status.out"
  run bash "$E" start storage1
  [ "$status" -eq 0 ]
  [ ! -s "$TEST_DIR/curl.log" ]
}

@test "ensure start: the wait comes after the disks and bridges and before vm-define; stop does not probe" {
  record storage1 52:54:00:aa:bb:11 10 4096 2 br-prov,br-gone
  echo 99 > "$TEST_DIR/curl.fail"
  run bash "$E" start storage1
  [ "$status" -eq 1 ]
  [ ! -s "$TEST_DIR/curl.log" ]
  run bash "$E" stop storage1
  [ "$status" -eq 0 ]
  [ ! -s "$TEST_DIR/curl.log" ]
  [ "$(grep -n 'ips_boot_wait$' "$E" | tail -n 1 | cut -d: -f1)" -lt "$(grep -n '^rc=0' "$E" | head -n 1 | cut -d: -f1)" ]
  [ "$(grep -n 'ips_boot_wait$' "$E" | tail -n 1 | cut -d: -f1)" -gt "$(grep -n 'the host VM $name stays down' "$E" | head -n 1 | cut -d: -f1)" ]
}

@test "status: each VM says the result of its unit and the last 15 lines of its journal, bounded; the cluster VM's report says the same" {
  record storage1 52:54:00:aa:bb:11 10 4096 2 br-prov ata-DATA1
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"unit result: ActiveState=activating SubState=auto-restart Result=exit-code ExecMainStatus=1"* ]]
  [[ "$output" == *"journal of hps-host-vm@storage1.service (last 15 lines):"* ]]
  [[ "$output" == *"line 15 of the journal"* ]]
  [[ "$output" != *"line 16 of the journal"* ]]
  grep -qx 'journalctl -u hps-host-vm@storage1.service -n 15 --no-pager' "$TEST_DIR/calls"
  [ "$(tail -n 1 <<< "$output")" == "HOST-VM-STATUS vms=1 active=0 running=0" ]
  never -qE '^systemctl (start|stop|restart|reset-failed)' "$TEST_DIR/calls"
  # no journalctl: said, and the rest is read
  HPS_CVM_JOURNALCTL=/nonexistent/journalctl run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"not read (no journalctl)"* ]]
  # the cluster VM's report
  printf 'CLUSTER_VM_NIC_MAC=52:54:00:aa:bb:03\nCLUSTER_VM_DISKS=ata-DATA1\n' >> "$TEST_DIR/persist/bootstrap.conf"
  run bash "$ROOT/bootstrap/scripts/cluster-vm-status"
  [ "$status" -eq 0 ]
  [[ "$output" == *"journal of hps-cluster-vm.service (last 15 lines):"* ]]
  [[ "$output" == *"unit result: ActiveState=activating"* ]]
  [ "$(tail -n 1 <<< "$output" | cut -d' ' -f1)" == "CLUSTER-VM-STATUS" ]
}

@test "smbios: the three options go into the record (a space as %20), a record again is unchanged, a change of them is a change, none takes them away" {
  run add storage1 52:54:00:aa:bb:11 10 4096 2 --smbios-vendor HPE --smbios-product "ProLiant DL360 Gen9" --smbios-serial CZ1234ABCD
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"smbios=\"HPE / ProLiant DL360 Gen9 / CZ1234ABCD\""* ]]
  [[ "$output" == *" new"* ]]
  f="$H/storage1.conf"
  grep -qx 'HOST_VM_SMBIOS_VENDOR=HPE' "$f"
  grep -qx 'HOST_VM_SMBIOS_PRODUCT=ProLiant%20DL360%20Gen9' "$f"
  grep -qx 'HOST_VM_SMBIOS_SERIAL=CZ1234ABCD' "$f"
  run add storage1 52:54:00:aa:bb:11 10 4096 2 --smbios-vendor HPE --smbios-product "ProLiant DL360 Gen9" --smbios-serial CZ1234ABCD
  [ "$status" -eq 0 ]
  [[ "$output" == *"unchanged"* ]]
  rm -f "$TEST_DIR/state/hps-host-vm@storage1.service"
  run add storage1 52:54:00:aa:bb:11 10 4096 2 --smbios-vendor HPE --smbios-product "ProLiant DL360 Gen9"
  [ "$status" -eq 0 ]
  [[ "$output" == *"changed"* ]]
  never -q 'HOST_VM_SMBIOS_SERIAL' "$f"
  rm -f "$TEST_DIR/state/hps-host-vm@storage1.service"
  run add storage1 52:54:00:aa:bb:11 10 4096 2
  [ "$status" -eq 0 ]
  never -q 'SMBIOS' "$f"
}

@test "smbios: refused (3) a value the rule does not allow, a vendor without a product; the status shows them" {
  run add storage1 52:54:00:aa:bb:11 10 4096 2 --smbios-vendor 'a;b' --smbios-product x
  [ "$status" -eq 3 ]
  [[ "$output" == *"1 to 63 characters"* ]]
  run add storage1 52:54:00:aa:bb:11 10 4096 2 --smbios-vendor HPE
  [ "$status" -eq 3 ]
  [[ "$output" == *"given together"* ]]
  run add storage1 52:54:00:aa:bb:11 10 4096 2 --smbios-vendor HPE --smbios-product "$(printf 'p%.0s' $(seq 64))"
  [ "$status" -eq 3 ]
  [ ! -f "$H/storage1.conf" ]
  run add storage1 52:54:00:aa:bb:11 10 4096 2 --smbios-vendor HPE --smbios-product "ProLiant DL360"
  [ "$status" -eq 0 ]
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"smbios: vendor HPE, product ProLiant DL360"* ]]
}

@test "ensure start: the smbios of the record goes to vm-define as --smbios, spaces restored; a record with none passes none" {
  record storage1 52:54:00:aa:bb:11 10 4096 2 br-prov ata-DATA1
  printf 'HOST_VM_SMBIOS_VENDOR=HPE\nHOST_VM_SMBIOS_PRODUCT=ProLiant%%20DL360%%20Gen9\nHOST_VM_SMBIOS_SERIAL=CZ1234\n' >> "$H/storage1.conf"
  run bash "$E" start storage1
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'vm-define storage1 --boot network --memory 4096 --vcpus 2 --net br-prov --mac 52:54:00:aa:bb:11 --host-disk ata-DATA1 --smbios vendor=HPE,product=ProLiant DL360 Gen9,serial=CZ1234' "$TEST_DIR/calls"
}
