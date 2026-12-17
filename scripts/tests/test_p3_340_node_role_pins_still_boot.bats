#!/usr/bin/env bats
#
# Step 7 stage C: node-converged and node-base left the BUILD (flake, nix/build.sh, the
# profile modules), not the BOOT. A host whose record names HOST_PROFILE CONVERGED or
# DEFAULT, on a pin that was built with those images, still gets its boot script, and
# nothing in the boot path reads a profile module (docs/STARTER.md; the records of the
# nested cluster s1 are of this shape). The Perl side is t/309-node-role-records.t.

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-340.XXXXXX")"
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  load p1_50_helpers
  source "$ROOT/lib/functions.d/nixos-boot-functions.sh"
  p1_50_stubs
  ipxe_header() { printf '#!ipxe\n'; }
  printf '10.0.0.1' > "$TEST_DIR/cluster/network_dhcp_ip"
  OLD=nixos-26.05-20261113-ac588ef-329db15
  NEW=nixos-26.05-20261201-ac588ef-0000001
  local p
  for p in audit node-base node-builder node-cnh node-converged; do p1_50_manifest "$OLD" "$p"; done
  for p in audit node-builder node-cnh; do p1_50_manifest "$NEW" "$p"; done
}

teardown() {
  rm -rf "$TEST_DIR"
}

@test "a host recorded CONVERGED on a pin built with the image gets the node-converged boot script" {
  local mac=52:54:00:b3:7c:0d
  p1_50_host "$mac" HOST_PROFILE CONVERGED
  p1_50_host "$mac" PROFILE CONVERGED
  p1_50_host "$mac" system_pin "$OLD"
  p1_50_host "$mac" HOSTNAME sch-001
  run ipxe_boot_nixos "$mac"
  [ "$status" -eq 0 ]
  [[ "$output" == *"kernel http://10.0.0.1/nixos/$OLD/node-converged/bzImage "* ]]
  [[ "$output" == *"hps.profile=node-converged hps.pin=$OLD"* ]]
  [[ "$output" == *"initrd http://10.0.0.1/nixos/$OLD/node-converged/initrd"* ]]
  [[ "$output" == *$'\nboot || goto bootfailed\n:bootfailed\n'* ]]
}

@test "a host recorded DEFAULT gets the node-base boot script; CONTAINER_HOST and BUILDER theirs" {
  local mac=52:54:00:00:00:02 want
  for want in DEFAULT:node-base CONTAINER_HOST:node-cnh BUILDER:node-builder; do
    p1_50_host "$mac" HOST_PROFILE "${want%%:*}"
    p1_50_host "$mac" system_pin "$OLD"
    run ipxe_boot_nixos "$mac"
    [ "$status" -eq 0 ]
    [[ "$output" == *"kernel http://10.0.0.1/nixos/$OLD/${want#*:}/bzImage "* ]] || { echo "${want%%:*}: $output"; return 1; }
  done
}

@test "nixos_boot_lines takes any profile a pin holds, so an already-built pin boots whatever the build makes now" {
  local mac=52:54:00:b3:7c:0d
  run nixos_boot_lines "$mac" node-converged "$OLD"
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" == "kernel http://10.0.0.1/nixos/$OLD/node-converged/bzImage "* ]]
  run nixos_boot_lines "$mac" node-base "$OLD"
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" == "kernel http://10.0.0.1/nixos/$OLD/node-base/bzImage "* ]]
}

@test "a CONVERGED host on a pin built without the image fails with the manifest named (what the repin and boot-mode refusals prevent)" {
  local mac=52:54:00:b3:7c:0d
  p1_50_host "$mac" HOST_PROFILE CONVERGED
  p1_50_host "$mac" system_pin "$NEW"
  run ipxe_boot_nixos "$mac"
  [[ "$output" == *"FAIL:"* ]]
  grep -q "$TEST_DIR/res/nixos/$NEW/node-converged/boot.json" "$TEST_DIR/hps.log"
}

@test "the kept boot function still names the four host profiles and refuses an unknown one" {
  [ "$(nixos_image_profile CONVERGED)" = node-converged ]
  [ "$(nixos_image_profile DEFAULT)" = node-base ]
  [ "$(nixos_image_profile CONTAINER_HOST)" = node-cnh ]
  [ "$(nixos_image_profile BUILDER)" = node-builder ]
  run nixos_image_profile NODE_ROLE
  [ "$status" -eq 1 ]
}

@test "the build makes audit, node-cnh and node-builder only, and no kept file imports a deleted module" {
  run grep -qE '^ +(node-base|node-converged) = ' "$ROOT/flake.nix"
  [ "$status" -ne 0 ]
  # the images build.sh names when --profiles is missing; the build itself has no default list
  grep -q '^IMAGES="audit node-cnh node-builder"$' "$ROOT/nix/build.sh"
  grep -q '^PROFILES=""$' "$ROOT/nix/build.sh"
  local f
  for f in converged storage compute compute-apparmor; do
    [ ! -e "$ROOT/nix/modules/profiles/$f.nix" ]
  done
  run grep -rnE 'profiles/(converged|storage|compute|compute-apparmor)\.nix|\./(converged|storage|compute|compute-apparmor)\.nix' \
    "$ROOT/flake.nix" "$ROOT/nix" "$ROOT/lib" "$ROOT/bin" "$ROOT/scripts"
  [ "$status" -ne 0 ]
}

@test "the apparmor-profiles check parses the plain files under node-manager/apparmor" {
  grep -q 'node-manager/apparmor' "$ROOT/flake.nix"
  grep -q 'apparmor-profiles =' "$ROOT/flake.nix"
  run grep -q 'node-converged' "$ROOT/flake.nix"
  [ "$status" -ne 0 ]
  local f
  for f in libvirtd virt-aa-helper libvirt-qemu TEMPLATE.qemu; do
    grep -qF "\"$f\"" "$ROOT/flake.nix"
    [ -f "$ROOT/node-manager/apparmor/$f" ]
  done
}

@test "the kept images and the allowlist equality are untouched" {
  [ -f "$ROOT/nix/modules/hps-ctrl-exec.nix" ]
  [ -f "$ROOT/nix/modules/hps-audit.nix" ]
  [ -f "$ROOT/nix/modules/profiles/container-host.nix" ]
  [ -f "$ROOT/nix/modules/profiles/builder.nix" ]
  grep -q './hps-ctrl-exec.nix' "$ROOT/nix/modules/hps-audit.nix"
  [ -x "$ROOT/bin/hps-pins" ] && [ -f "$ROOT/lib/perl/HPS/Pins.pm" ]
}
