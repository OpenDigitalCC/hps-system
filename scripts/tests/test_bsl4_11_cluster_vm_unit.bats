#!/usr/bin/env bats
#
# Step 13 (the bootstrap layer): the unit that defines and starts the cluster VM. bootstrap/scripts/cluster-vm-ensure runs the EXISTING node
# scripts vm-define, vm-start and vm-stop (shims here, which record their arguments), with the whole disks by stable id in the order of
# the record, the NIC on the boot bridge with the fixed MAC and network boot first. cluster-vm-status is the read-only report. The
# unit orders itself after the boot server's unit and does not require it; the layer's bundle carries the scripts and the unit; the
# shared node scripts are as they were (the firmware paths and the nested option need no change to them).

load bsl2_helpers

setup() {
  bsl2_setup
  E="$ROOT/bootstrap/scripts/cluster-vm-ensure"
  S="$ROOT/bootstrap/scripts/cluster-vm-status"
  mkdir -p "$TEST_DIR/byid" "$TEST_DIR/sysnet/br-prov"
  : > "$TEST_DIR/dev/d1"
  : > "$TEST_DIR/dev/d2"
  ln -s "$TEST_DIR/dev/d1" "$TEST_DIR/byid/ata-DATA1"
  ln -s "$TEST_DIR/dev/d2" "$TEST_DIR/byid/ata-DATA2"
  printf '%s\n' 'IPS_ADDRESS=192.0.2.5' 'BOOT_BRIDGE=br-prov' 'CLUSTER_VM_REGISTRY_MAC=525400aabb03' 'CLUSTER_VM_NIC_MAC=52:54:00:aa:bb:03' \
    'CLUSTER_VM_MEMORY_MIB=12288' 'CLUSTER_VM_VCPUS=8' 'CLUSTER_VM_BRIDGE=br-prov' 'CLUSTER_VM_DISKS=ata-DATA2,ata-DATA1' > "$TEST_DIR/persist/bootstrap.conf"
  for s in vm-define vm-start vm-stop vm-status virsh systemctl; do
    cat > "$TEST_DIR/bin/$s" << 'EOF'
#!/bin/bash
n=$(basename "$0")
printf '%s' "$n" >> "$TEST_DIR/calls"
for a in "$@"; do printf ' %s' "$a" >> "$TEST_DIR/calls"; done
printf '\n' >> "$TEST_DIR/calls"
rcf="$TEST_DIR/rc.$n"
if [[ -f $rcf ]]; then
  # the exit code, then (optionally) a line to say
  read -r rc < "$rcf"
  [[ -f $TEST_DIR/say.$n ]] && cat "$TEST_DIR/say.$n" >&2
  [[ $n == vm-status ]] && { cat "$TEST_DIR/status.out"; }
  exit "$rc"
fi
[[ $n == vm-status ]] && { [[ -f $TEST_DIR/status.out ]] && cat "$TEST_DIR/status.out"; exit 0; }
[[ $n == virsh && $1 == domstate && -f $TEST_DIR/vm.state ]] && cat "$TEST_DIR/vm.state"
[[ $n == systemctl && $1 == is-active ]] && { [[ -f $TEST_DIR/unit.state ]] && cat "$TEST_DIR/unit.state" || echo inactive; }
exit 0
EOF
    chmod +x "$TEST_DIR/bin/$s"
  done
  : > "$TEST_DIR/calls"
  export HPS_DISK_BY_ID="$TEST_DIR/byid" HPS_SYS_NET="$TEST_DIR/sysnet" HPS_CLUSTER_VM_WAIT=0 HPS_CLUSTER_VM_STEP=1
  export HPS_CVM_SYSTEMCTL="$TEST_DIR/bin/systemctl" HPS_CVM_VIRSH="$TEST_DIR/bin/virsh"
}

teardown() { bsl2_teardown; }

@test "start: vm-define with the record's figures, the NIC on the bridge with the fixed MAC, network boot, and the disks in the recorded order; then vm-start" {
  run bash "$E" start
  [ "$status" -eq 0 ]
  grep -v '^vm-status' "$TEST_DIR/calls" > "$TEST_DIR/calls.cmd"
  [ "$(sed -n 1p "$TEST_DIR/calls.cmd")" == "vm-define cluster-vm --boot network --memory 12288 --vcpus 8 --net br-prov --mac 52:54:00:aa:bb:03 --host-disk ata-DATA2 --host-disk ata-DATA1" ]
  [ "$(sed -n 2p "$TEST_DIR/calls.cmd")" == "vm-start cluster-vm" ]
  [ "$(wc -l < "$TEST_DIR/calls.cmd")" -eq 2 ]
}

@test "start: the disks are handed over as they are: no --disk path, no image, no seed, no write of any kind" {
  run bash "$E" start
  [ "$status" -eq 0 ]
  never -q -- ' --disk \| --image\|vm-image-write\|vm-seed-write\|wipefs\|mkfs\|zpool\|zfs' "$TEST_DIR/calls"
}

@test "start: a record with a bridge of its own is used" {
  sed -i 's/^CLUSTER_VM_BRIDGE=.*/CLUSTER_VM_BRIDGE=br-lab/' "$TEST_DIR/persist/bootstrap.conf"
  mkdir "$TEST_DIR/sysnet/br-lab"
  run bash "$E" start
  [ "$status" -eq 0 ]
  grep -q '^vm-define cluster-vm .* --net br-lab --mac 52:54:00:aa:bb:03 ' "$TEST_DIR/calls"
}

@test "start: no record in bootstrap.conf is a success that starts nothing, and says so" {
  grep -v '^CLUSTER_VM_' "$TEST_DIR/persist/bootstrap.conf" > "$TEST_DIR/c" && cp "$TEST_DIR/c" "$TEST_DIR/persist/bootstrap.conf"
  run bash "$E" start
  [ "$status" -eq 0 ]
  [[ "$output" == *"holds no cluster VM record"* ]]
  [ ! -s "$TEST_DIR/calls" ]
}

@test "start: a disk that is not there, or the bridge, keeps the VM down after the bound, and the line names it; nothing is defined" {
  rm "$TEST_DIR/byid/ata-DATA1"
  run bash "$E" start
  [ "$status" -eq 1 ]
  [[ "$output" == *"stays down"*"disk ata-DATA1"* ]]
  never -q '^vm-define\|^vm-start' "$TEST_DIR/calls"
  ln -s "$TEST_DIR/dev/d1" "$TEST_DIR/byid/ata-DATA1"
  rmdir "$TEST_DIR/sysnet/br-prov"
  run bash "$E" start
  [ "$status" -eq 1 ]
  [[ "$output" == *"bridge br-prov"* ]]
}

@test "start: a VM that runs already is left as it is (no define, no start)" {
  echo "VM cluster-vm running" > "$TEST_DIR/status.out"
  run bash "$E" start
  [ "$status" -eq 0 ]
  [[ "$output" == *"runs already"* ]]
  never -q '^vm-define\|^vm-start' "$TEST_DIR/calls"
}

@test "start: a definition that differs from the VM already defined is made again with --replace; any other refusal fails the unit" {
  printf '3\n' > "$TEST_DIR/rc.vm-define"
  echo "[vm-define] refused: cluster-vm is defined differently (spec abc, wanted def); use --replace to redefine" > "$TEST_DIR/say.vm-define"
  run bash "$E" start
  # the shim answers 3 each time: the second call (--replace) fails too
  [ "$status" -eq 1 ]
  [ "$(grep -c '^vm-define' "$TEST_DIR/calls")" -eq 2 ]
  grep -q '^vm-define cluster-vm .* --host-disk ata-DATA1 --replace$' "$TEST_DIR/calls"
  never -q '^vm-start' "$TEST_DIR/calls"
  : > "$TEST_DIR/calls"
  echo "[vm-define] refused: disk ata-DATA1 is mounted" > "$TEST_DIR/say.vm-define"
  run bash "$E" start
  [ "$status" -eq 1 ]
  [ "$(grep -c '^vm-define' "$TEST_DIR/calls")" -eq 1 ]
}

@test "start: a failed vm-start fails the unit" {
  printf '1\n' > "$TEST_DIR/rc.vm-start"
  run bash "$E" start
  [ "$status" -eq 1 ]
  [[ "$output" == *"vm-start failed"* ]]
}

@test "start: a record that is not a record is refused (3) before any call" {
  sed -i 's/^CLUSTER_VM_NIC_MAC=.*/CLUSTER_VM_NIC_MAC=nonsense/' "$TEST_DIR/persist/bootstrap.conf"
  run bash "$E" start
  [ "$status" -eq 3 ]
  [ ! -s "$TEST_DIR/calls" ]
}

@test "stop: vm-stop with a bound of 180 seconds and --force (an ordered shutdown first); not defined is a success; a failure is not" {
  run bash "$E" stop
  [ "$status" -eq 0 ]
  [ "$(grep -v '^vm-status' "$TEST_DIR/calls")" == "vm-stop cluster-vm --timeout 180 --force" ]
  printf '4\n' > "$TEST_DIR/rc.vm-stop"
  run bash "$E" stop
  [ "$status" -eq 0 ]
  printf '1\n' > "$TEST_DIR/rc.vm-stop"
  run bash "$E" stop
  [ "$status" -eq 1 ]
}

@test "usage: a word other than start or stop" {
  run bash "$E" restart
  [ "$status" -eq 2 ]
  run bash "$E"
  [ "$status" -eq 2 ]
}

@test "the unit: after the boot server's unit and the bridges and libvirt, never requiring the boot server, bounded stop above the VM's" {
  U="$ROOT/bootstrap/units/hps-cluster-vm.service"
  grep -qx 'After=hps-ips.service' "$U"
  never -E '^(Requires|Wants|BindsTo|PartOf|Requisite)=.*hps-ips' "$U"
  grep -E '^After=.*hps-bridges.service' "$U"
  grep -E '^After=.*libvirtd.service' "$U"
  grep -qx 'Type=oneshot' "$U"
  grep -qx 'RemainAfterExit=yes' "$U"
  grep -qx 'ExecStart=/usr/local/sbin/cluster-vm-ensure start' "$U"
  grep -qx 'ExecStop=/usr/local/sbin/cluster-vm-ensure stop' "$U"
  grep -qx 'EnvironmentFile=-/etc/default/hps-bootstrap' "$U"
  grep -qx 'ConditionPathExists=/hps-persist/bootstrap.conf' "$U"
  stop=$(sed -n 's/^TimeoutStopSec=//p' "$U")
  [ "$stop" -gt 180 ]
  # the stop bound of the script is the one the unit's comment names, and the unit does not shorten the host's shutdown below it
  grep -q 'STOP_TIMEOUT=${HPS_CLUSTER_VM_STOP_TIMEOUT:-180}' "$E"
}

@test "status: the record, each disk present or not, the unit and the VM; no write, no start" {
  echo active > "$TEST_DIR/unit.state"
  echo running > "$TEST_DIR/vm.state"
  rm "$TEST_DIR/byid/ata-DATA1"
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"record: yes"* ]]
  [[ "$output" == *"NIC MAC: 52:54:00:aa:bb:03"* ]]
  [[ "$output" == *"memory: 12288 MiB"* ]]
  [[ "$output" == *"disk 1: ata-DATA2 present=yes"* ]]
  [[ "$output" == *"disk 2: ata-DATA1 present=no"* ]]
  [[ "$output" == *"unit hps-cluster-vm.service: active"* ]]
  [[ "$output" == *"VM cluster-vm: running"* ]]
  [[ "$output" == *"CLUSTER-VM-STATUS record=yes unit=active vm=running disks=1/2"* ]]
  never -qE '^(vm-define|vm-start|vm-stop)|start|stop|define' "$TEST_DIR/calls"
}

@test "status: no record, a VM not defined; a host with no deployment is refused; an argument is a usage error" {
  grep -v '^CLUSTER_VM_' "$TEST_DIR/persist/bootstrap.conf" > "$TEST_DIR/c" && cp "$TEST_DIR/c" "$TEST_DIR/persist/bootstrap.conf"
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"record: none in bootstrap.conf"* ]]
  [[ "$output" == *"CLUSTER-VM-STATUS record=no unit=inactive vm=not_defined disks=0/0"* ]]
  run bash "$S" now
  [ "$status" -eq 2 ]
  rm "$TEST_DIR/persist/bootstrap.conf"
  run bash "$S"
  [ "$status" -eq 3 ]
}

@test "the layer's bundle carries the scripts, the unit and the node scripts the unit calls, and the allowlist names the two a boot server may ask" {
  source "$ROOT/lib/functions.d/node-bundle-functions.sh"
  hps_log() { :; }
  node_bundle_tar "$ROOT" layer > "$TEST_DIR/b.tgz"
  mkdir "$TEST_DIR/x"
  tar -xzf "$TEST_DIR/b.tgz" -C "$TEST_DIR/x"
  for f in bootstrap-cluster-vm cluster-vm-ensure cluster-vm-status vm-define vm-start vm-stop vm-status net-bridge-ensure; do
    [ -x "$TEST_DIR/x/actions/$f" ]
  done
  [ -f "$TEST_DIR/x/units/hps-cluster-vm.service" ]
  grep -qx 'bootstrap-cluster-vm profile=bootstrap' "$TEST_DIR/x/allowlist"
  grep -qx 'cluster-vm-status profile=bootstrap' "$TEST_DIR/x/allowlist"
  # cluster-vm-ensure is run by the unit only: the boot server cannot ask for it
  never -q '^cluster-vm-ensure' "$TEST_DIR/x/allowlist"
  # the unit's scripts find the reader of bootstrap.conf in the bundle
  [ -f "$TEST_DIR/x/lib/hps-conf.sh" ]
}

@test "the shared node scripts are as the NixOS node uses them: the options the unit passes are theirs, the firmware paths and the nested option are the layer's" {
  # vm-define takes these options as they are
  for o in --boot --memory --vcpus --net --mac --host-disk --replace; do grep -q -- "$o" "$ROOT/node-manager/nixos-26/scripts/vm-define"; done
  grep -q -- '--timeout' "$ROOT/node-manager/nixos-26/scripts/vm-stop"
  grep -q -- '--force' "$ROOT/node-manager/nixos-26/scripts/vm-stop"
  # the firmware paths come from the environment the unit reads (vm-define: HPS_OVMF_CODE, HPS_OVMF_VARS), the Debian ones
  grep -q ': "${HPS_OVMF_CODE:=/run/libvirt/nix-ovmf/edk2-x86_64-code.fd}"' "$ROOT/node-manager/nixos-26/scripts/vm-define"
  grep -qx 'HPS_OVMF_CODE=/usr/share/OVMF/OVMF_CODE_4M.fd' "$ROOT/bootstrap/defaults"
  grep -qx 'HPS_OVMF_VARS=/usr/share/OVMF/OVMF_VARS_4M.fd' "$ROOT/bootstrap/defaults"
  # the KVM option is layer-init's, set in a modprobe file from KVM_NESTED (default yes)
  grep -q 'nested=' "$ROOT/bootstrap/scripts/layer-init"
  # and the shared scripts are those of the main branch: the worktree changes none of them
  git -C "$ROOT" rev-parse --verify -q main > /dev/null || skip "no main branch to compare with"
  # (host-reserve-apply is changed on purpose: a run the boot server did not answer keeps a good record and asks for a retry)
  run git -C "$ROOT" diff --stat main -- node-manager/nixos-26/scripts ':(exclude)node-manager/nixos-26/scripts/host-reserve-apply' lib/functions.d/nixos-boot-functions.sh
  [ -z "$output" ]
}
