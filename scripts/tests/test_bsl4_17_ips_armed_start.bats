#!/usr/bin/env bats
bats_require_minimum_version 1.5.0
#
# The armed start of the boot server on a disk host (docs/BOOTSTRAP.md, "The single-host cutover", "The armed start"):
# nothing new starts the unit after the old boot server stops. A host whose bootstrap.conf names IPS_IMAGE has
# hps-ips.service started by init at its boot or refresh; the unit's ExecStartPre (bootstrap-ips-prepare) refuses while
# another DHCP server answers (exit 3, a failure), Restart=on-failure with RestartSec=15 and no start limit runs it
# again, and the first run after the old boot server has stopped answering goes through to ExecStart. This file shows
# each link of that from the code, and the service-address case: the probe is made before the address is put on the
# bridge, and the old boot server answers the probe from the very address the container would take.

load bsl2_helpers

setup() {
  bsl2_setup
  P="$ROOT/bootstrap/scripts/bootstrap-ips-prepare"
  UNIT="$ROOT/bootstrap/units/hps-ips.service"
  export HPS_IPS_DIR="$TEST_DIR/ipsdir" HPS_GUARD="$TEST_DIR/bin/guard" HPS_IPSCMD_STATE_MOUNTED=1 HPS_IPS_STORAGE_CONF="$TEST_DIR/ips-storage.conf" HPS_IPS_RUNROOT="$TEST_DIR/ips-run"
  printf 'image-archive-bytes\n' > "$TEST_DIR/persist/ips-image.tar"
  SHA=$(sha256sum "$TEST_DIR/persist/ips-image.tar" | cut -d' ' -f1)
  # the cutover form: the container takes the old boot server's address (192.0.2.5) on the boot bridge
  printf '%s\n' 'IPS_ADDRESS=192.0.2.5' 'HOST_ADDRESS=192.0.2.10/24' 'BOOT_BRIDGE=br-prov' 'IPS_CONTAINER_ADDRESS=192.0.2.5/24' 'IPS_IMAGE=hps-ips:1' \
    'IPS_IMAGE_ARCHIVE=/hps-persist/ips-image.tar' "IPS_IMAGE_SHA256=$SHA" > "$TEST_DIR/persist/bootstrap.conf"
  # the guard answers 1 (a foreign server answers) while the file "old-answers" exists, else 0
  cat > "$TEST_DIR/bin/guard" << 'EOF'
#!/bin/bash
echo "guard $*" >> "$TEST_DIR/calls"
if [[ -e $TEST_DIR/old-answers ]]; then echo "foreign DHCP server 192.0.2.5"; exit 1; fi
echo "no foreign DHCP server"
exit 0
EOF
  cat > "$TEST_DIR/bin/podman" << 'EOF'
#!/bin/bash
echo "podman $*" >> "$TEST_DIR/calls"
case $1 in
  image) [[ -f "$TEST_DIR/loaded" ]]; exit $? ;;
  load) touch "$TEST_DIR/loaded" ;;
esac
EOF
  chmod +x "$TEST_DIR/bin/guard" "$TEST_DIR/bin/podman"
  : > "$TEST_DIR/calls"
}

teardown() { bsl2_teardown; }

@test "the unit retries a refused start for ever: Restart=on-failure, 15 s, no start limit, the guard before the container" {
  grep -q '^Restart=on-failure$' "$UNIT"
  grep -q '^RestartSec=15$' "$UNIT"
  grep -q '^StartLimitIntervalSec=0$' "$UNIT"
  # no exit status is exempted from the restart, and none counts as a success
  run ! grep -qE '^(RestartPreventExitStatus|SuccessExitStatus|RestartForceExitStatus)=' "$UNIT"
  # the prepare step (the guard) is run before the start, in that order, and the launch is the start
  pre=$(grep -n '^ExecStartPre=/usr/local/sbin/bootstrap-ips-prepare$' "$UNIT" | cut -d: -f1)
  start=$(grep -n '^ExecStart=/usr/local/sbin/hps-ips-launch start$' "$UNIT" | cut -d: -f1)
  [ -n "$pre" ] && [ -n "$start" ] && [ "$pre" -lt "$start" ]
  # Type=simple: a failed ExecStartPre fails the unit, which Restart=on-failure then starts again
  grep -q '^Type=simple$' "$UNIT"
}

@test "init starts the unit at a boot or a refresh wherever bootstrap.conf names an image, and so arms it" {
  # step_services: the unit is in the transaction only under conf_has_image
  awk '/^step_services\(\)/,/^}/' "$ROOT/bootstrap/init" > "$TEST_DIR/step_services"
  grep -q 'if conf_has_image; then' "$TEST_DIR/step_services"
  # with IPS_FLOAT off or unset the unit is in the list as ever; with IPS_FLOAT=on the float daemon starts it (test_bsl4_20)
  grep -A12 'if conf_has_image; then' "$TEST_DIR/step_services" | grep -q 'units+=(hps-ips.service)'
  grep -q 'run systemctl start --no-block "${units\[@\]}"' "$TEST_DIR/step_services"
}

@test "while the old boot server answers, the start is refused (3), writes nothing and runs no podman; the same call goes through the moment it stops" {
  touch "$TEST_DIR/old-answers"
  run bash "$P"
  [ "$status" -eq 3 ]
  [[ "$output" == *"refused: another DHCP server answers on br-prov (another boot server is running)"* ]]
  [ ! -e "$HPS_IPS_DIR/ips.env" ]
  run ! grep -q '^podman' "$TEST_DIR/calls"
  # a second try (what Restart=on-failure does 15 s later) is refused the same way
  run bash "$P"
  [ "$status" -eq 3 ]
  [ ! -e "$HPS_IPS_DIR/ips.env" ]
  # the old boot server is stopped: the next try, with nothing done to the host, goes through
  rm -f "$TEST_DIR/old-answers"
  run bash "$P"
  [ "$status" -eq 0 ]
  [ "$(cat "$HPS_IPS_DIR/ips.env")" == "$(printf '%s\n' '# written by bootstrap-ips-prepare from bootstrap.conf at every start' 'IMAGE=hps-ips:1' 'IFACE=br-prov' 'ADDRESS=192.0.2.5/24')" ]
}

@test "the service address: the probe names the layer's own address, so an answer from the service address is a foreign server" {
  touch "$TEST_DIR/old-answers"
  run bash "$P"
  [ "$status" -eq 3 ]
  # the guard was called with the layer's own address (HOST_ADDRESS), not the container's (192.0.2.5)
  grep -q 'guard probe --iface br-prov --own-ip 192.0.2.10$' "$TEST_DIR/calls"
  run ! grep -q -- '--own-ip 192.0.2.5' "$TEST_DIR/calls"
  # and the guard's verdict on an offer from 192.0.2.5 with that own address is foreign
  run perl -I"$ROOT/lib/perl" -MHPS::DhcpGuard -e '
    my $s = HPS::DhcpGuard::summarise([ { server => "192.0.2.5", yiaddr => "192.0.2.77", from => "192.0.2.5" } ], "192.0.2.10", []);
    print scalar(@{ $s->{foreign} }), " ", $s->{foreign}[0]{server}, "\n"'
  [ "$output" == "1 192.0.2.5" ]
  # the offer of the layer's own address is never foreign
  run perl -I"$ROOT/lib/perl" -MHPS::DhcpGuard -e '
    my $s = HPS::DhcpGuard::summarise([ { server => "192.0.2.10", yiaddr => "192.0.2.77", from => "192.0.2.10" } ], "192.0.2.10", []);
    print scalar(@{ $s->{foreign} }), "\n"'
  [ "$output" == "0" ]
}

@test "the address is put on the bridge only by the start (ExecStart), which the refused prepare never reaches" {
  # bootstrap-ips-prepare puts no address anywhere: it writes ips.env and nothing else
  run ! grep -qE '(^|[^a-z-])ip (addr|address|link)' "$P"
  # hps-ips-launch start is where `ip addr replace` is run
  grep -q 'run ip addr replace "\$ADDRESS" dev "\$IFACE"' "$ROOT/node-manager/nixos-26/boot/hps-ips-launch.sh"
  touch "$TEST_DIR/old-answers"
  run bash "$P"
  [ "$status" -eq 3 ]
  [ ! -e "$HPS_IPS_DIR/ips.env" ]
}
