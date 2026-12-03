#!/usr/bin/env bats
#
# hps-onboard boot-mode, seen from boot_manager.sh: the SAME host is served the pinned
# iPXE script before the switch, the starter's after it, and its own roles reach the node
# bundle's package list (cmd=node_packages). The registry is the real one (the verb writes
# it); the boot functions read a plain-file mirror of it (p1_50_helpers).

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-290.XXXXXX")"
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  load p1_50_helpers
  source "$ROOT/lib/functions.d/nixos-boot-functions.sh"
  source "$ROOT/lib/functions.d/node-bundle-functions.sh"
  p1_50_stubs
  ipxe_header() { printf '#!ipxe\n'; }
  ce_pairing_window_open() { :; }
  printf '10.0.0.1' > "$TEST_DIR/cluster/network_dhcp_ip"
  MAC=52:54:00:aa:bb:90
  KEY=525400aabb90

  # the real registry, for the verb
  export HPS_CONFIG_BASE="$TEST_DIR/cfg" HPS_SYSTEM_REGISTRY="$TEST_DIR/cfg/system.db" HPS_RESOURCES="$TEST_DIR/res"
  export HPS_ONBOARD_NETCONF_CMD=""
  mkdir -p "$HPS_CONFIG_BASE/clusters/c1/cluster.db" "$HPS_CONFIG_BASE/clusters/c1/hosts"
  perl -I"$ROOT/lib/perl" -MHPS::Registry -e '
    my $r = HPS::Registry->new; $r->system_set("ACTIVE_CLUSTER", "c1");
    $r->os_set("x86_64:nixos:26.05", "name", "nixos");
    my %h = (TYPE => "SCH,TCH", HOST_PROFILE => "CONVERGED", PROFILE => "CONVERGED", os_id => "x86_64:nixos:26.05",
             system_pin => "pin-a", STATE => "NETWORK_BOOT", HOSTNAME => "sch-001", IP => "10.0.0.50");
    $r->host_set($ARGV[0], $_, $h{$_}) for sort keys %h' "$MAC"

  # a pin, a synced starter and repository
  p1_50_manifest pin-a node-converged
  printf k > "$HPS_RESOURCES/nixos/pin-a/node-converged/bzImage"; printf i > "$HPS_RESOURCES/nixos/pin-a/node-converged/initrd"
  SDIR="$HPS_RESOURCES/starter/nixos/26.05"
  mkdir -p "$SDIR" "$HPS_RESOURCES/packages/nixos/26.05"
  printf 'kernel' > "$SDIR/bzImage"
  printf 'initrd' > "$SDIR/initrd"
  printf '{"schema":"hps-starter/1","release":"26.05.1","cmdline":"init=/nix/store/abc-nixos-system/init initrd=initrd nohibernate root=fstab loglevel=4 lsm=landlock,yama,bpf","files":{"bzImage":{"size":6,"sha256":"%s"},"initrd":{"size":6,"sha256":"%s"}}}\n' \
    "$(printf 'kernel' | sha256sum | cut -d' ' -f1)" "$(printf 'initrd' | sha256sum | cut -d' ' -f1)" > "$SDIR/manifest.json"
  printf 'nar' > "$HPS_RESOURCES/packages/nixos/26.05/x.nar"
  printf '{"schema":"hps-repo/1","release":"26.05.1","files":{"x.nar":{"size":3,"sha256":"%s"}},"roots":{"ctrl-exec-agent":"/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-ctrl-exec-agent-0.14.7","targetcli-fb":"/nix/store/11111111111111111111111111111111-targetcli-fb-3.0.2","mdadm":"/nix/store/22222222222222222222222222222222-mdadm-4.4","e2fsprogs":"/nix/store/afafafafafafafafafafafafafafafaf-e2fsprogs-1.47.2","libvirt":"/nix/store/33333333333333333333333333333333-libvirt-12.2.0","qemu-headless":"/nix/store/44444444444444444444444444444444-qemu-headless-10.2.4","open-iscsi":"/nix/store/55555555555555555555555555555555-open-iscsi-2.1.13","jq":"/nix/store/66666666666666666666666666666666-jq-1.8.2-bin","smartmontools":"/nix/store/77777777777777777777777777777777-smartmontools-7.5","tcpdump":"/nix/store/88888888888888888888888888888888-tcpdump-4.99.6","xxd":"/nix/store/99999999999999999999999999999999-xxd-tinyxxd-1.3.15","apparmor-parser":"/nix/store/abababababababababababababababab-apparmor-parser-4.1.7","apparmor-profiles":"/nix/store/acacacacacacacacacacacacacacacac-apparmor-profiles-4.1.7","nagios-check":"/nix/store/adadadadadadadadadadadadadadadad-nagios-check","hps-nagios-plugins":"/nix/store/aeaeaeaeaeaeaeaeaeaeaeaeaeaeaeae-hps-nagios-plugins"}}\n' \
    "$(printf 'nar' | sha256sum | cut -d' ' -f1)" > "$HPS_RESOURCES/packages/nixos/26.05/manifest.json"
  mirror
}

teardown() {
  rm -rf "$TEST_DIR"
}

onboard() { perl -I"$ROOT/lib/perl" "$ROOT/bin/hps-onboard" "$@"; }

# mirror: the host's keys, as the plain files the boot functions read
mirror() {
  rm -rf "$TEST_DIR/hosts/$KEY"
  mkdir -p "$TEST_DIR/hosts/$KEY"
  onboard show "$MAC" --json | jq -r '.identity | to_entries[] | select(.value|type == "string") | "\(.key)\t\(.value)"' \
    | while IFS=$'\t' read -r k v; do printf '%s' "$v" > "$TEST_DIR/hosts/$KEY/$k"; done
}

@test "before the switch the host is served its pinned image" {
  run ipxe_boot_nixos "$MAC"
  [ "$status" -eq 0 ]
  [[ "$output" == *"kernel http://10.0.0.1/nixos/pin-a/node-converged/bzImage "* ]]
  [[ "$output" == *"hps.pin=pin-a"* && "$output" != *"/starter/"* ]]
}

@test "after boot-mode --starter the same host is served the starter, with its own os, profile and no pin" {
  run onboard boot-mode "$MAC" --starter
  [ "$status" -eq 0 ]
  mirror
  run ipxe_boot_nixos "$MAC"
  [ "$status" -eq 0 ]
  [[ "$output" == *"kernel http://10.0.0.1/starter/nixos/26.05/bzImage "* ]]
  [[ "$output" == *" hps.os=x86_64:nixos:26.05 hps.profile=STARTER "* ]]
  [[ "$output" != *"hps.pin"* && "$output" != *"/nixos/pin-a/"* ]]
  # the roles the host's TYPE names reach the node bundle: both storage and compute packages, once each
  run node_role_packages "$(cat "$TEST_DIR/hosts/$KEY/os_id")" "$(cat "$TEST_DIR/hosts/$KEY/TYPE")" "$ROOT" "$HPS_RESOURCES"
  [ "$status" -eq 0 ]
  [[ "$output" == *"targetcli-fb"* && "$output" == *"libvirt"* && "$output" == *"ctrl-exec-agent"* ]]
  [ "$(printf '%s\n' "$output" | sort | uniq -d | wc -l)" -eq 0 ]
}

@test "and back: --pinned serves the original pinned script again, byte for byte" {
  ipxe_boot_nixos "$MAC" > "$TEST_DIR/before.ipxe"
  run onboard boot-mode "$MAC" --starter
  [ "$status" -eq 0 ]
  run onboard boot-mode "$MAC" --pinned
  [ "$status" -eq 0 ]
  mirror
  ipxe_boot_nixos "$MAC" > "$TEST_DIR/after.ipxe"
  cmp "$TEST_DIR/before.ipxe" "$TEST_DIR/after.ipxe"
}

@test "a refusal leaves the served script as it was" {
  rm -rf "$HPS_RESOURCES/starter"
  run onboard boot-mode "$MAC" --starter
  [ "$status" -eq 3 ]
  [[ "$output" == *"No starter for nixos 26.05"* ]]
  mirror
  run ipxe_boot_nixos "$MAC"
  [[ "$output" == *"/nixos/pin-a/node-converged/bzImage"* ]]
}

@test "boot-mode is part of the one hps-onboard tool the operator API runs (no new allowlist entry)" {
  grep -q 'IPS_ADMIN_SCRIPTS=(hps-onboard ' "$ROOT/lib/functions.d/ips-admin-functions.sh"
  grep -q 'boot-mode' "$ROOT/bin/hps-onboard"
  grep -q 'hps-onboard "\$@"' "$ROOT/ips-admin/hps-onboard"
}

@test "a host with boot_bridge is accepted for nixos (the capability is in lib/starter/nixos.caps) and served hps.bridge" {
  run onboard set-key "$MAC" --host-key boot_bridge=br-prov
  [ "$status" -eq 0 ]
  run onboard boot-mode "$MAC" --starter
  [ "$status" -eq 0 ]
  mirror
  run ipxe_boot_nixos "$MAC"
  [ "$status" -eq 0 ]
  [[ "$output" == *" hps.bridge=br-prov"* && "$output" == *" hps.os=x86_64:nixos:26.05 hps.profile=STARTER "* ]]
  # and it still goes back
  run onboard boot-mode "$MAC" --pinned
  [ "$status" -eq 0 ]
}
