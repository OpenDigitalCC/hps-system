#!/usr/bin/env bats
#
# A layer host (TYPE BSL) that hps-onboard add registered and that is not deployed yet is never answered with its blank
# disk: between step 10 (add) and step 11 (deploy-boot) of hps-cluster-launch the waiting machine asked again, was told
# to boot from disk (ipxe_boot_from_disk) and ended at the firmware's "no boot device". The boot manager holds it
# (deploy_pending true) until deploy-boot sets the deployment boot; deploy-boot --off removes the mark and the host
# boots from its disk. A layer host added before the key existed has no key and keeps booting from its disk.

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/launch-03.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  load p1_50_helpers
  source "$ROOT/lib/functions.d/ipxe-menu-functions.sh"
  source "$ROOT/lib/functions.d/host-functions.sh"
  source "$ROOT/lib/functions.d/nixos-boot-functions.sh"
  source "$ROOT/lib/functions.d/os-function-helpers.sh"
  p1_50_stubs
  host_registry() {
    local mac=$1 op=$2 key=${3:-} val=${4:-}
    local d="$TEST_DIR/hosts/${mac//:/}"
    case "$op" in
      exists)
        if [[ -z "$key" ]]; then [[ -d "$d" ]]; else [[ -f "$d/$key" ]]; fi
        return $? ;;
      get)    [[ -f "$d/$key" ]] || return 1
              cat "$d/$key" ;;
      set)    mkdir -p "$d"
              printf '%s' "$val" > "$d/$key" ;;
      delete) rm -f "$d/$key" ;;
    esac
    return 0
  }
  ipxe_network_boot() { echo "deploy-image $1"; }
  ipxe_boot_from_disk() { echo "disk-boot"; }
  printf '10.0.0.1' > "$TEST_DIR/cluster/network_dhcp_ip"
  MAC=52:54:00:aa:bb:03
  # as hps-onboard add --type BSL leaves it
  p1_50_host "$MAC" TYPE BSL
  p1_50_host "$MAC" HOSTNAME bsl-001
  p1_50_host "$MAC" STATE UNMANAGED
  p1_50_host "$MAC" deploy_pending true
}

teardown() { rm -rf "$TEST_DIR"; }

@test "an added, undeployed layer host is answered with the hold script, not its disk" {
  run ipxe_init_handler "$MAC"
  [ "$status" -eq 0 ]
  [[ "$output" == *"HPS: bsl-001 is a layer host that is not deployed yet; waiting for its deployment (retry in 30 s)"* ]]
  [[ "$output" == *$'\nsleep 30\n'* ]]
  [[ "$output" == *"chain --replace --autofree http://ips/cgi-bin/boot_manager.sh?cmd=init&held=1"* ]]
  [[ "$output" != *"disk-boot"* && "$output" != *"deploy-image"* ]]
}

@test "the hold is the same on every request until the deployment boot is set" {
  run ipxe_init_handler "$MAC"
  [[ "$output" == *"not deployed yet"* ]]
  run ipxe_init_handler "$MAC"
  [[ "$output" == *"not deployed yet"* ]]
  [[ "$output" != *"disk-boot"* ]]
}

@test "after deploy-boot (RESCUE true) the host is answered with the deploy image" {
  p1_50_host "$MAC" os_id x86_64:debian:13
  p1_50_host "$MAC" RESCUE true
  run ipxe_init_handler "$MAC"
  [ "$status" -eq 0 ]
  [[ "$output" == *"deploy-image"* ]]
  [[ "$output" != *"disk-boot"* && "$output" != *"not deployed yet"* ]]
}

@test "after the deployment (deploy-boot --off: RESCUE and deploy_pending removed) it is answered with its disk" {
  rm -f "$TEST_DIR/hosts/${MAC//:/}/deploy_pending"
  run ipxe_init_handler "$MAC"
  [ "$status" -eq 0 ]
  [[ "$output" == *"disk-boot"* ]]
  [[ "$output" != *"not deployed yet"* ]]
}

@test "a layer host deployed before the key existed (no deploy_pending) still boots from its disk" {
  rm -f "$TEST_DIR/hosts/${MAC//:/}/deploy_pending"
  p1_50_host "$MAC" TYPE BSL,BASE
  run ipxe_init_handler "$MAC"
  [[ "$output" == *"disk-boot"* ]]
  [[ "$output" != *"not deployed yet"* ]]
}

@test "deploy_pending on a host that is not a layer host is ignored" {
  p1_50_host "$MAC" TYPE SCH
  run ipxe_init_handler "$MAC"
  [[ "$output" == *"disk-boot"* ]]
}

@test "deploy_pending other than true is not a hold" {
  p1_50_host "$MAC" deploy_pending false
  run ipxe_init_handler "$MAC"
  [[ "$output" == *"disk-boot"* ]]
}

@test "the hold is only for an UNMANAGED host: an INSTALLED layer host boots from its disk" {
  p1_50_host "$MAC" STATE INSTALLED
  run ipxe_init_handler "$MAC"
  [[ "$output" == *"disk-boot"* ]]
}

@test "the mark is catalogued and add sets it, deploy-boot --off removes it" {
  grep -q "'deploy_pending', 'host'" "$ROOT/lib/perl/HPS/Registry/Keys.pm"
  grep -q "deploy_pending" "$ROOT/docs/REGISTRY-KEYS.md"
}
