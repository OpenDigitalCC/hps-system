#!/usr/bin/env bats
#
# Power-off order, one actor: sch-001 on 2026-11-27 had libvirt-guests.service
# (nixpkgs, no ordering against hps-shutdown-storage.service) shut its guests
# down in libvirt's domain order while the HPS unit stopped them in its own
# order. Structural (grep) tests: nix is not installed on this host, so these
# prove the source says what it must, not that it evaluates.

bats_require_minimum_version 1.5.0

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  COMPUTE="$ROOT/nix/modules/profiles/compute.nix"
  COMMON="$ROOT/nix/modules/hps-common.nix"
}

@test "the compute profile disables libvirt-guests.service outright" {
  grep -q '^  systemd.services.libvirt-guests.enable = lib.mkForce false;' "$COMPUTE"
}

@test "libvirt-guests is not enabled or wanted anywhere else in the node image" {
  run ! grep -rnE 'systemd\.services\.libvirt-guests[^ ]* *= *(lib\.mkForce )?true|wantedBy.*libvirt-guests' "$ROOT/nix"
}

@test "should libvirt-guests ever be re-enabled it still neither starts nor suspends guests" {
  grep -q '^    onBoot = "ignore";' "$COMPUTE"
  grep -q '^    onShutdown = "shutdown";' "$COMPUTE"
  run ! grep -qE 'onShutdown = "suspend"|onBoot = "start"' "$COMPUTE"
}

@test "the HPS unit is still after libvirtd, so libvirtd is up while it stops guests" {
  grep -q '"libvirtd.service" "systemd-machined.service"' "$COMMON"
}

@test "guest machine scopes still stop after the HPS unit" {
  grep -q 'Before=hps-shutdown-storage.service' "$COMMON"
}

@test "the node bundle does not enable libvirt-guests either" {
  run ! grep -rn 'libvirt-guests' "$ROOT/node-manager/bundle/role"
}
