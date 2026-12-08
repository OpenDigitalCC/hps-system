#!/usr/bin/env bats
#
# Step 13 (the bootstrap layer): the `virtualisation:` line of cluster-vm-status and of the cluster-vm section of disk-show
# (cluster_vm_report of hps-conf.sh). It says whether the cluster VM runs with hardware virtualisation: the type of the libvirt domain
# (`virsh dumpxml`), whether /dev/kvm exists, and the nested setting read back from /sys/module/kvm_*/parameters/nested. virsh is a shim;
# /dev/kvm and /sys/module are fixtures.

load bsl2_helpers

setup() {
  bsl2_setup
  S="$ROOT/bootstrap/scripts/cluster-vm-status"
  printf '%s\n' 'BOOT_BRIDGE=br-prov' > "$TEST_DIR/persist/bootstrap.conf"
  mkdir -p "$TEST_DIR/sysmod/kvm_intel/parameters" "$TEST_DIR/sysmod/kvm/parameters"
  echo Y > "$TEST_DIR/sysmod/kvm_intel/parameters/nested"
  : > "$TEST_DIR/devkvm"
  echo "shut off" > "$TEST_DIR/vm.state"
  printf "<domain type='kvm'>\n  <name>cluster-vm</name>\n</domain>\n" > "$TEST_DIR/vm.xml"
  cat > "$TEST_DIR/bin/virsh" << 'EOF'
#!/bin/bash
echo "virsh $*" >> "$TEST_DIR/calls"
case $1 in
  domstate) [[ -f $TEST_DIR/vm.state ]] && { cat "$TEST_DIR/vm.state"; exit 0; } ;;
  dumpxml) [[ -f $TEST_DIR/vm.xml ]] && { cat "$TEST_DIR/vm.xml"; exit 0; } ;;
esac
exit 1
EOF
  printf '#!/bin/bash\necho inactive\nexit 3\n' > "$TEST_DIR/bin/systemctl"
  chmod +x "$TEST_DIR"/bin/virsh "$TEST_DIR"/bin/systemctl
  export HPS_CVM_VIRSH="$TEST_DIR/bin/virsh" HPS_CVM_SYSTEMCTL="$TEST_DIR/bin/systemctl" HPS_CVM_DEV_KVM="$TEST_DIR/devkvm" HPS_CVM_SYS_MODULE="$TEST_DIR/sysmod"
  : > "$TEST_DIR/calls"
}

teardown() { bsl2_teardown; }

line() { bash "$S" | grep '^virtualisation:'; }

@test "domain type kvm and /dev/kvm: kvm, with the nested setting of the module" {
  run line
  [ "$status" -eq 0 ]
  [ "$output" = "virtualisation: kvm (nested Y on this host)" ]
  rm -f "$TEST_DIR/sysmod/kvm_intel/parameters/nested"
  mkdir -p "$TEST_DIR/sysmod/kvm_amd/parameters"
  echo 0 > "$TEST_DIR/sysmod/kvm_amd/parameters/nested"
  run line
  [ "$output" = "virtualisation: kvm (nested N on this host)" ]
  rm -rf "$TEST_DIR/sysmod/kvm_amd"
  run line
  [ "$output" = "virtualisation: kvm (nested unknown on this host)" ]
}

@test "domain type qemu: emulated, whether /dev/kvm exists or not" {
  printf "<domain type='qemu'>\n</domain>\n" > "$TEST_DIR/vm.xml"
  rm -f "$TEST_DIR/devkvm"
  run line
  [ "$output" = "virtualisation: emulated (no /dev/kvm)" ]
  : > "$TEST_DIR/devkvm"
  run line
  [ "$output" = "virtualisation: emulated (domain type qemu; /dev/kvm exists)" ]
}

@test "domain type kvm and no /dev/kvm: said as it is, the VM cannot start (vm-define writes kvm and does not look for /dev/kvm)" {
  rm -f "$TEST_DIR/devkvm"
  run line
  [ "$output" = "virtualisation: kvm asked for, no /dev/kvm (the VM cannot start)" ]
}

@test "a VM that is not defined, or no virsh: not known, with what the layer has" {
  rm -f "$TEST_DIR/vm.state" "$TEST_DIR/vm.xml"
  run line
  [ "$output" = "virtualisation: not known (the VM is not defined, or virsh is not there; /dev/kvm exists, nested Y on this host)" ]
  HPS_CVM_VIRSH="$TEST_DIR/bin/none" run line
  [[ "$output" == "virtualisation: not known"* ]]
}

@test "the line is in the cluster-vm section of disk-show too, and the report asks virsh only for what it reads" {
  # disk-show prints the report of cluster_vm_report in its cluster-vm section, so the line is the same one
  grep -qF 'cluster_vm_section() {' "$ROOT/bootstrap/scripts/disk-show"
  grep -q 'cluster_vm_report' "$ROOT/bootstrap/scripts/disk-show"
  grep -qF 'cluster_vm_virtualisation "$vs" "$vm"' "$ROOT/bootstrap/lib/hps-conf.sh"
  run bash "$S"
  [ "$status" -eq 0 ]
  # the last line is the one the boot server parses, unchanged
  [[ "${lines[${#lines[@]}-1]}" == CLUSTER-VM-STATUS\ record=* ]]
  if grep -E '^virsh (define|start|destroy|undefine|shutdown)' "$TEST_DIR/calls"; then return 1; fi
}
