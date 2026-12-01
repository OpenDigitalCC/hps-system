#!/usr/bin/env bats
#
# Rebuild L9: vm-define --mem-disk (a disk held in the memory of the host; docs/WORKLOADS.md "A disk held in memory").
# The domain XML (a file disk on a tmpfs path, writeback cache, io threads, discard unmap, the serial by position, the
# <hps:memdisk/> record), the hard limit that counts the disks, and every refusal in both directions.

bats_require_minimum_version 1.5.0
load p2_30_helpers
load p3_20_helpers

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/memdisk-define.XXXXXX")"
  export TEST_DIR
  p3_20_setup
  export HPS_RUN_DIR="$TEST_DIR/run"
}

teardown() {
  rm -rf "$TEST_DIR"
}

# md_define <args...>: vm1 with 4096 MiB, a root disk, the given extra arguments.
md_define() {
  bash "$S/vm-define" vm1 --memory 4096 --vcpus 2 --disk "$DISK" "$@" --net br-work --image "$IMG"
}

@test "vm-define --mem-disk: a file disk on a tmpfs path, writeback cache, io threads, discard unmap; serial by position" {
  run md_define --mem-disk 8192
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "VM vm1 defined" ]
  xml=$(cat "$STATE/xml.vm1")
  [[ "$xml" == *"<disk type='file' device='disk'>"* ]]
  [[ "$xml" == *"<driver name='qemu' type='raw' cache='writeback' io='threads' discard='unmap' error_policy='stop' rerror_policy='stop'/>"* ]]
  [[ "$xml" == *"<source file='$HPS_RUN_DIR/memdisk/vm1/d2/disk.img'/>"* ]]
  [[ "$xml" == *"<target dev='vdb' bus='virtio'/>"* ]]
  [[ "$xml" == *"<serial>vm1-d2</serial>"* ]]
  # the first disk is what it was: a block device, cache none, io native
  [[ "$xml" == *"<driver name='qemu' type='raw' cache='none' io='native' error_policy='stop' rerror_policy='stop'/>"* ]]
  [[ "$xml" == *"<serial>vm1-d1</serial>"* ]]
}

@test "vm-define --mem-disk: the domain records each disk (index of its position, MiB) for vm-start and vm-status" {
  run md_define --mem-disk 8192
  [ "$status" -eq 0 ]
  grep -q "<hps:memdisk index='1' mib='8192'/>" "$STATE/xml.vm1"
}

@test "vm-define --mem-disk: the position decides the target and the serial (disk 1 a volume, disk 3 the memory disk)" {
  head -c 4096 /dev/zero > "$HPS_DEV/md/vm1-disk1"
  run bash "$S/vm-define" vm1 --memory 4096 --vcpus 2 --disk "$DISK" --disk "$HPS_DEV/md/vm1-disk1" --mem-disk 512 --net br-work --image "$IMG"
  [ "$status" -eq 0 ]
  xml=$(cat "$STATE/xml.vm1")
  [[ "$xml" == *"<source file='$HPS_RUN_DIR/memdisk/vm1/d3/disk.img'/>"* ]]
  [[ "$xml" == *"<target dev='vdc' bus='virtio'/>"* ]]
  [[ "$xml" == *"<serial>vm1-d3</serial>"* ]]
  grep -q "<hps:memdisk index='2' mib='512'/>" "$STATE/xml.vm1"
}

@test "vm-define --mem-disk: a per-disk limit after it applies to it" {
  run md_define --mem-disk 512 --disk-iops 3000 --disk-mbps 40
  [ "$status" -eq 0 ]
  grep -q '<total_iops_sec>3000</total_iops_sec>' "$STATE/xml.vm1"
  grep -q "<total_bytes_sec>$((40 * 1048576))</total_bytes_sec>" "$STATE/xml.vm1"
}

@test "vm-define --mem-disk: the default hard limit counts the memory disks (memory + 256 + memory/16 + disks)" {
  run md_define --mem-disk 8192
  [ "$status" -eq 0 ]
  grep -q "<hard_limit unit='MiB'>$((4096 + 256 + 4096 / 16 + 8192))</hard_limit>" "$STATE/xml.vm1"
}

@test "vm-define: with no memory disk the hard limit is what it was" {
  run md_define
  [ "$status" -eq 0 ]
  grep -q "<hard_limit unit='MiB'>$((4096 + 256 + 4096 / 16))</hard_limit>" "$STATE/xml.vm1"
  run ! grep -q 'hps:memdisk' "$STATE/xml.vm1"
}

@test "vm-define --mem-disk: an explicit hard limit below memory + disks + 128 is refused, exactly at it accepted" {
  run md_define --mem-disk 8192 --mem-hard-limit $((4096 + 8192 + 127))
  [ "$status" -eq 3 ]
  [[ "$output" == *"--mem-hard-limit $((4096 + 8192 + 127)) is below --memory 4096 + the memory disks 8192 + 128 MiB"* ]]
  run md_define --mem-disk 8192 --mem-hard-limit $((4096 + 8192 + 128))
  [ "$status" -eq 0 ]
  grep -q "<hard_limit unit='MiB'>$((4096 + 8192 + 128))</hard_limit>" "$STATE/xml.vm1"
}

@test "vm-define: an explicit hard limit with no memory disk keeps its old rule" {
  run md_define --mem-hard-limit $((4096 + 127))
  [ "$status" -eq 3 ]
  [[ "$output" == *"is below --memory 4096 + 128 MiB (QEMU needs room of its own)"* ]]
}

@test "vm-define --mem-disk: 64 and 65536 MiB are accepted, 63 and 65537 refused (3) with the figure" {
  run md_define --mem-disk 64
  [ "$status" -eq 0 ]
  run md_define --mem-disk 65536 --replace
  [ "$status" -eq 0 ]
  run md_define --mem-disk 63 --replace
  [ "$status" -eq 3 ]
  [[ "$output" == *"--mem-disk 63 is below 64 MiB"* ]]
  run md_define --mem-disk 65537 --replace
  [ "$status" -eq 3 ]
  [[ "$output" == *"--mem-disk 65537 is above 65536 MiB"* ]]
}

@test "vm-define --mem-disk: a value that is not a whole number of MiB is refused (3)" {
  for v in 8G 0 08 -5 1.5 ""; do
    run md_define --mem-disk "$v"
    [ "$status" -eq 3 ]
    [[ "$output" == *"--mem-disk '$v' is not a number of MiB"* ]]
  done
}

@test "vm-define --mem-disk: as disk 1 of a guest that boots from its disk it is refused, with the reason" {
  run bash "$S/vm-define" vm1 --memory 4096 --vcpus 2 --mem-disk 1024 --disk "$DISK" --net br-work --image "$IMG"
  [ "$status" -eq 3 ]
  [[ "$output" == *"--mem-disk cannot be disk 1 of a guest that boots from its disk"* ]]
  [[ "$output" == *"gone at the first stop"* ]]
  run ! grep -q '^virsh define' "$SHIM_LOG"
}

@test "vm-define --mem-disk: a guest that boots from the network may have memory disks only, and no image" {
  run bash "$S/vm-define" vm1 --boot network --memory 4096 --vcpus 2 --mem-disk 2048 --mem-disk 1024 --net br-work
  [ "$status" -eq 0 ]
  [[ "${lines[-1]}" == "VM vm1 defined mac="* ]]
  xml=$(cat "$STATE/xml.vm1")
  [[ "$xml" == *"<source file='$HPS_RUN_DIR/memdisk/vm1/d1/disk.img'/>"* ]]
  [[ "$xml" == *"<source file='$HPS_RUN_DIR/memdisk/vm1/d2/disk.img'/>"* ]]
  [[ "$xml" == *"<target dev='vda' bus='virtio'/>"* ]]
  [[ "$xml" == *"<target dev='vdb' bus='virtio'/>"* ]]
  grep -q "<hps:memdisk index='0' mib='2048'/>" "$STATE/xml.vm1"
  grep -q "<hps:memdisk index='1' mib='1024'/>" "$STATE/xml.vm1"
  run ! grep -q '<hps:image>' "$STATE/xml.vm1"
}

@test "vm-define --mem-disk: no file is looked for at define (the store is made by vm-start), and nothing is made" {
  run md_define --mem-disk 512
  [ "$status" -eq 0 ]
  [ ! -e "$HPS_RUN_DIR" ]
}

@test "vm-define --mem-disk: defined again with the same arguments is already defined; with another size it is refused" {
  run md_define --mem-disk 512
  [ "$status" -eq 0 ]
  run md_define --mem-disk 512
  [ "$status" -eq 0 ]
  [[ "$output" == *"already defined with this definition"* ]]
  run md_define --mem-disk 1024
  [ "$status" -eq 3 ]
  [[ "$output" == *"is defined differently"* ]]
}

@test "vm-define --mem-disk: more disks than eight are refused as before" {
  run md_define --mem-disk 64 --mem-disk 64 --mem-disk 64 --mem-disk 64 --mem-disk 64 --mem-disk 64 --mem-disk 64 --mem-disk 64
  [ "$status" -eq 3 ]
  [[ "$output" == *"9 --disk given; at most 8 per guest"* ]]
}
