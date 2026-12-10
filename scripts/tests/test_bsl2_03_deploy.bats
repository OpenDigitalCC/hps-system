#!/usr/bin/env bats
#
# Step 13 (the bootstrap layer), stage 2: bootstrap/scripts/bootstrap-deploy. Dry run by default; the refusals; the
# order of an applied deployment (layout, fetch and check, bootstrap.conf, slots); a failure at each step.

load bsl2_helpers

setup() {
  bsl2_setup
  D="$ROOT/bootstrap/scripts/bootstrap-deploy"
  bsl2_part p1 hps-boot 1111-aaaa
  bsl2_part p2 hps-boot-b 2222-bbbb
  bsl2_part persist hps-persist 3333-cccc
  bsl2_image "$TEST_DIR/pub/0123456789ab"
  mkdir -p "$TEST_DIR/net/eth0" "$TEST_DIR/work"
  echo aa:bb:cc:dd:ee:01 > "$TEST_DIR/net/eth0/address"
  printf 'MemAvailable:    4000000 kB\n' > "$TEST_DIR/meminfo"
  cat > "$TEST_DIR/layout" << 'EOF'
#!/bin/bash
echo "layout $*" >> "$TEST_DIR/calls"
[[ -n ${SHIM_LAYOUT_RC:-} ]] && exit "$SHIM_LAYOUT_RC"
echo "+ sgdisk fake"
echo "LAYOUT mode=mirror firmware=efi boot_disks=a,b"
echo "LAYOUT boot_partitions=$TEST_DIR/dev/p1,$TEST_DIR/dev/p2"
echo "LAYOUT persist_device=$TEST_DIR/dev/persist persist_label=hps-persist"
echo "LAYOUT state_device=/dev/md/hps-state"
[[ " $* " == *" --dry-run "* ]] && echo "DRY-RUN nothing was changed"
exit 0
EOF
  chmod +x "$TEST_DIR/layout"
  export HPS_DEPLOY_LAYOUT="$TEST_DIR/layout" HPS_DEPLOY_WORK="$TEST_DIR/work/w" HPS_DEPLOY_NO_ROOT_CHECK=1 \
    HPS_DEPLOY_MEMINFO="$TEST_DIR/meminfo" HPS_DEPLOY_NET="$TEST_DIR/net" HPS_DEPLOY_MNT="$TEST_DIR/pmnt" HPS_DEPLOY_ALLOW_FILE_URL=1
  export HPS_DEPLOY_SLOT_WRITE="$ROOT/bootstrap/scripts/bootstrap-slot-write"
  # the layer bundle this host runs (its archive, its bootstrap.sh, the link): what the deployment keeps for the disk boot
  export HPS_DEPLOY_BUNDLE_RUN="$TEST_DIR/brun"
  mkdir -p "$TEST_DIR/brun/b"
  printf 'the bytes of the bundle archive' > "$TEST_DIR/brun/bundle.tar.gz"
  BID="$(sha256sum "$TEST_DIR/brun/bundle.tar.gz" | cut -c1-16)"
  mkdir -p "$TEST_DIR/brun/b/$BID"
  cp "$ROOT/node-manager/bundle/bootstrap.sh" "$TEST_DIR/brun/b/$BID/bootstrap.sh"
  ln -s "b/$BID" "$TEST_DIR/brun/bundle"
  # the certificate this host was paired with, and the map of trusted dispatchers
  export HPS_AGENT_ETC="$TEST_DIR/agent" HPS_AGENT_DISPATCHERS="$TEST_DIR/agentvar/ctrl-exec-dispatchers"
  mkdir -p "$HPS_AGENT_ETC" "$TEST_DIR/agentvar"
  echo CERT > "$HPS_AGENT_ETC/agent.crt"; echo KEY > "$HPS_AGENT_ETC/agent.key"; echo CA > "$HPS_AGENT_ETC/ca.crt"; echo SERIALS > "$HPS_AGENT_DISPATCHERS"
  ARGS=(--image-url "file://$TEST_DIR/pub/0123456789ab" --boot-disk disk-a --boot-disk disk-b --data-disk disk-c
    --ips 192.0.2.5 --host-address 192.0.2.10/24 --host-gateway 192.0.2.1 --boot-nic-mac aa:bb:cc:dd:ee:01 --host-name bsl1)
}

teardown() { bsl2_teardown; }

@test "a dry run checks, plans the layout and fetches only the manifest, and changes nothing" {
  run bash "$D" "${ARGS[@]}"
  [ "$status" -eq 0 ]
  [[ "$output" == *"layout --boot-disk disk-a --boot-disk disk-b --data-disk disk-c --dry-run"* ]]
  [[ "$output" == *"DEPLOY version=0123456789ab boot_disks=2 dry-run"* ]]
  [[ "$output" == *"keep the layer bundle on hps-persist"* ]]
  [[ "$output" == *"DRY-RUN nothing was changed"* ]]
  ! grep -q "^mount" "$TEST_DIR/calls"
  [ ! -e "$TEST_DIR/work/w" ]
}

@test "an applied deployment lays out, writes bootstrap.conf and the network layout, and writes slot 1 on both partitions" {
  echo '{"prov":{"cidr":"192.0.2.0/24","bridge":"br-prov","purpose":"provisioning","uplink":"boot"}}' > "$TEST_DIR/nl.json"
  run bash "$D" "${ARGS[@]}" --network-layout "$TEST_DIR/nl.json" --first-deployment --console ttyS1 --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"DEPLOY version=0123456789ab mode=mirror boot_partitions=2"* ]]
  [[ "$output" == *"DEPLOY done: restart this host from its disk"* ]]
  grep -q "layout --boot-disk disk-a --boot-disk disk-b --data-disk disk-c --first-deployment$" "$TEST_DIR/calls"
  c="$TEST_DIR/fs/persist/bootstrap.conf"
  grep -qx 'STATE_DEVICE=/dev/md/hps-state' "$c"
  grep -qx 'IPS_ADDRESS=192.0.2.5' "$c"
  grep -qx 'HOST_ADDRESS=192.0.2.10/24' "$c"
  grep -qx 'BOOT_NIC_MAC=aa:bb:cc:dd:ee:01' "$c"
  grep -qx 'BOOT_CONSOLE=ttyS1' "$c"
  grep -qx 'KVM_NESTED=yes' "$c"
  cmp "$TEST_DIR/nl.json" "$TEST_DIR/fs/persist/network_layout"
  # the kept copy of the layer bundle: the archive, its bootstrap.sh and its id, written by bootstrap.sh keep
  k="$TEST_DIR/fs/persist/hps"
  # the certificate's trusted-dispatcher map goes with it
  [ "$(cat "$TEST_DIR/fs/persist/ctrl-exec-agent/ctrl-exec-dispatchers")" == SERIALS ]
  [ "$(cat "$k/current")" == "$BID" ]
  cmp "$TEST_DIR/brun/bundle.tar.gz" "$k/bundle-$BID.tar.gz"
  cmp "$ROOT/node-manager/bundle/bootstrap.sh" "$k/bootstrap.sh"
  [ -x "$k/bootstrap.sh" ]
  [ ! -e "$k/previous" ]
  for p in p1 p2; do
    [ "$(cat "$TEST_DIR/fs/$p/slots/1/VERSION")" == 0123456789ab ]
    grep -q 'hps.ips=192.0.2.5' "$TEST_DIR/fs/$p/grub/grub.cfg"
    grep -qx "saved_entry=slot1" "$TEST_DIR/fs/$p/grub/grubenv"
  done
  [ ! -e "$TEST_DIR/work/w" ]
}

@test "the conf written parses with the layer's own reader and names the image archive when given" {
  run bash "$D" "${ARGS[@]}" --ips-image-archive /hps-persist/ips-image.tar --ips-image hps-ips:1 --ips-image-sha256 "$(printf 'a%.0s' {1..64})" --no-nested --apply
  [ "$status" -eq 0 ]
  c="$TEST_DIR/fs/persist/bootstrap.conf"
  grep -qx 'IPS_IMAGE=hps-ips:1' "$c"
  grep -qx 'IPS_IMAGE_ARCHIVE=/hps-persist/ips-image.tar' "$c"
  grep -qx 'KVM_NESTED=no' "$c"
  source "$ROOT/bootstrap/lib/hps-conf.sh"
  conf_load "$c"
  [ "$(conf_get HOST_NAME)" == bsl1 ]
}

@test "bad arguments are refused (3) before anything runs; missing ones are usage (2)" {
  local bad
  run bash "$D" --boot-disk x
  [ "$status" -eq 2 ]
  for bad in '--ips 192.0.2' '--host-address 192.0.2.10/31' '--boot-nic-mac AA:BB:CC:DD:EE:01' '--bridge eth0' '--host-gateway x' \
    '--host-name Bad_Name' '--console ttyS9' '--ips-image-archive /x/y' '--network-layout /nonexistent'; do
    run bash "$D" "${ARGS[@]}" $bad --apply
    [ "$status" -eq 3 ] || { echo "$bad: $status $output"; return 1; }
  done
  [ ! -f "$TEST_DIR/calls" ] || ! grep -q '^layout' "$TEST_DIR/calls"
}

@test "an image URL that is not the boot server's bootstrap/<version> is refused" {
  unset HPS_DEPLOY_ALLOW_FILE_URL
  run bash "$D" "${ARGS[@]}"
  [ "$status" -eq 3 ]
  [[ "$output" == *"--image-url is http://"* ]]
  run bash "$D" "${ARGS[@]/file:\/\/$TEST_DIR\/pub\/0123456789ab/http://192.0.2.5/other/x}"
  [ "$status" -eq 3 ]
}

@test "a MAC that no NIC of this host has is refused" {
  echo aa:bb:cc:dd:ee:99 > "$TEST_DIR/net/eth0/address"
  run bash "$D" "${ARGS[@]}" --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"no NIC of this host has the MAC"* ]]
}

@test "not enough RAM for twice the image is refused" {
  printf 'MemAvailable:    1 kB\n' > "$TEST_DIR/meminfo"
  run bash "$D" "${ARGS[@]}" --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"twice the image is needed"* ]]
}

@test "a work directory on a tmpfs too small for the image: the image goes to a tmpfs of its own, named in the dry run" {
  export HPS_DEPLOY_ROOM_KIB=100 HPS_DEPLOY_FSTYPE=tmpfs
  run bash "$D" "${ARGS[@]}"
  [ "$status" -eq 0 ]
  [[ "$output" == *"mount a tmpfs of "*" MiB on $TEST_DIR/work/w/img for the image"* ]]
  [ ! -e "$TEST_DIR/work/w" ]
  printf '#!/bin/bash\necho "mount $*" >> "%s/mountcalls"\n' "$TEST_DIR" > "$TEST_DIR/mount"
  chmod +x "$TEST_DIR/mount"
  export HPS_DEPLOY_MOUNT="$TEST_DIR/mount"
  run bash "$D" "${ARGS[@]}" --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"DEPLOY done: restart this host from its disk"* ]]
  grep -q "^mount -t tmpfs -o size=[0-9]*k,mode=0700 hps-deploy $TEST_DIR/work/w/img$" "$TEST_DIR/mountcalls"
  [[ "$output" == *"--image-dir $TEST_DIR/work/w/img "* ]]
  [ "$(cat "$TEST_DIR/fs/p1/slots/1/VERSION")" == 0123456789ab ]
  [ ! -e "$TEST_DIR/work/w" ]
}

@test "a work directory too small for the image and on no tmpfs is refused (3) before the layout" {
  export HPS_DEPLOY_ROOM_KIB=100 HPS_DEPLOY_FSTYPE=ext2/ext3
  run bash "$D" "${ARGS[@]}" --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"where no tmpfs of its own is mounted"* ]]
  [ ! -e "$TEST_DIR/calls" ] || run ! grep -q "^layout" "$TEST_DIR/calls"
}

@test "a tmpfs that cannot be mounted fails (1) before the layout" {
  export HPS_DEPLOY_ROOM_KIB=100 HPS_DEPLOY_FSTYPE=tmpfs HPS_DEPLOY_MOUNT=false
  run bash "$D" "${ARGS[@]}" --apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot mount a tmpfs"* ]]
  [ ! -e "$TEST_DIR/calls" ] || run ! grep -q "^layout" "$TEST_DIR/calls"
}

@test "a manifest that is not a bootstrap manifest, or another version than the URL, is refused" {
  echo '{"schema":"other"}' > "$TEST_DIR/pub/0123456789ab/manifest.json"
  run bash "$D" "${ARGS[@]}" --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"is not a bootstrap manifest"* ]]
  bsl2_image "$TEST_DIR/pub/0123456789ab" ffffffffffff
  run bash "$D" "${ARGS[@]}" --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"names another"* ]]
}

@test "a layout refusal stops the deployment: nothing is fetched or written (exit passed on)" {
  SHIM_LAYOUT_RC=3 run bash "$D" "${ARGS[@]}" --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"boot-disk-layout failed (exit 3)"* ]]
  [ ! -e "$TEST_DIR/fs/persist/bootstrap.conf" ]
  [ ! -e "$TEST_DIR/fs/p1/slots" ]
}

@test "a dry run passes the layout's refusal on" {
  SHIM_LAYOUT_RC=3 run bash "$D" "${ARGS[@]}"
  [ "$status" -eq 3 ]
}

@test "a file that does not match the manifest is refused after the layout, nothing is written to a boot partition" {
  printf 'X' >> "$TEST_DIR/pub/0123456789ab/rootfs.squashfs"
  run bash "$D" "${ARGS[@]}" --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"rootfs.squashfs has sha256"* ]]
  [ ! -e "$TEST_DIR/fs/p1/slots" ]
  [ ! -e "$TEST_DIR/fs/persist/bootstrap.conf" ]
}

@test "a file that cannot be fetched fails (1)" {
  rm "$TEST_DIR/pub/0123456789ab/initrd"
  run bash "$D" "${ARGS[@]}" --apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot fetch"*"initrd"* ]]
}

@test "a failure of the slot write is reported with what was done, and passed on" {
  SHIM_MOUNT_FAIL=p2 run bash "$D" "${ARGS[@]}" --apply
  [ "$status" -ne 0 ]
  [[ "$output" == *"bootstrap-slot-write failed"* ]]
  [[ "$output" == *"bootstrap.conf is written"* ]]
}

@test "the network layout read from the standard input is kept on persist; one that is not a JSON object is refused" {
  echo '{"prov":{"cidr":"192.0.2.0/24","bridge":"br-prov"}}' | bash "$D" "${ARGS[@]}" --network-layout - --apply > /dev/null
  [ "$(jq -r .prov.bridge "$TEST_DIR/fs/persist/network_layout")" == br-prov ]
  run bash -c "echo '[1]' | bash '$D' ${ARGS[*]} --network-layout - --apply"
  [ "$status" -eq 3 ]
  [[ "$output" == *"not one JSON object"* ]]
}

@test "--key-server (repeatable) is written as KEY_SERVERS, parses with state-key's own reader, and shows in the dry run" {
  run bash "$D" "${ARGS[@]}" --key-server http://tang-a.local --key-server http://192.0.2.7:7500
  [ "$status" -eq 0 ]
  [[ "$output" == *"KEY_SERVERS of bootstrap.conf: http://tang-a.local http://192.0.2.7:7500"* ]]
  run bash "$D" "${ARGS[@]}"
  [[ "$output" == *"KEY_SERVERS of bootstrap.conf: none"* ]]
  run bash "$D" "${ARGS[@]}" --key-server http://tang-a.local --key-server http://192.0.2.7:7500 --apply
  [ "$status" -eq 0 ]
  c="$TEST_DIR/fs/persist/bootstrap.conf"
  grep -qx 'KEY_SERVERS="http://tang-a.local http://192.0.2.7:7500"' "$c"
  source "$ROOT/bootstrap/lib/hps-conf.sh"
  conf_load "$c"
  [ "$(conf_get KEY_SERVERS)" == "http://tang-a.local http://192.0.2.7:7500" ]
  # no key server given: no KEY_SERVERS line at all
  rm -rf "$TEST_DIR/fs/persist/bootstrap.conf" "$TEST_DIR/work/w"
  run bash "$D" "${ARGS[@]}" --apply
  [ "$status" -eq 0 ]
  run grep -c KEY_SERVERS "$c"
  [ "$output" = 0 ]
}

@test "a --key-server that is not an http Tang URL, names this host, or is given twice is refused (3) before anything runs" {
  local bad
  for bad in https://tang-a.local ftp://x.local tang-a.local 'http://tang a.local' 'http://tang;x.local' http://tang-a.local/x \
    http://tang-a.local:99999x http://localhost http://127.0.0.1 http://192.0.2.10 http://bsl1.local http://BSL1 http://-bad.local; do
    run bash "$D" "${ARGS[@]}" --key-server "$bad"
    [ "$status" -eq 3 ] || { echo "$bad: $status $output"; return 1; }
  done
  run bash "$D" "${ARGS[@]}" --key-server http://tang-a.local --key-server http://tang-a.local
  [ "$status" -eq 3 ]
  [[ "$output" == *"given twice"* ]]
  [ ! -s "$TEST_DIR/calls" ]
}

@test "a host that did not start from the layer bundle is refused (3) in the dry run too: there would be nothing for its disk boot" {
  rm -f "$TEST_DIR/brun/bundle"
  run bash "$D" "${ARGS[@]}"
  [ "$status" -eq 3 ]
  [[ "$output" == *"no live bundle with its archive"* ]]
  ! grep -q '^layout' "$TEST_DIR/calls" 2> /dev/null
}

@test "a bundle archive that is not the live bundle is not kept: the deployment fails after the conf and says so" {
  printf 'another archive' > "$TEST_DIR/brun/bundle.tar.gz"
  run bash "$D" "${ARGS[@]}" --apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot keep the layer bundle"* ]]
  [ ! -e "$TEST_DIR/fs/persist/hps/current" ]
}
