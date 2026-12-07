#!/usr/bin/env bats
# The hand-back to the firmware for a boot from disk (ipxe_boot_from_disk).
# Under UEFI a boot entry that returns success ends the boot and the firmware shows its menu; iPXE must
# leave with a failure status there, so that the firmware tries the next entry (the disk).

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  # shellcheck disable=SC1091
  source "$ROOT/lib/functions.d/ipxe-menu-functions.sh"
  ipxe_header() { echo '#!ipxe'; }
}

@test "disk hand-back: under UEFI iPXE leaves with a failure status, on BIOS with a plain exit" {
  run ipxe_boot_from_disk
  [ "$status" -eq 0 ]
  # the UEFI line comes first and names the platform variable of iPXE itself, not a shell value
  [[ "$output" == *'iseq ${platform} efi && exit 1 ||'* ]]
  # the last line is the plain exit a BIOS firmware continues from
  [ "${lines[-1]}" = "exit" ]
}

@test "disk hand-back: the script is an iPXE script and carries no shell-expanded platform" {
  run ipxe_boot_from_disk
  [ "${lines[0]}" = '#!ipxe' ]
  [[ "$output" != *'iseq  efi'* ]]
}
