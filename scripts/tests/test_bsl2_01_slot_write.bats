#!/usr/bin/env bats
#
# Step 13 (the bootstrap layer), stage 2: bootstrap/scripts/bootstrap-slot-write. A slot on every boot partition,
# checked before and after the write, grub.cfg with the saved entry, a one-shot entry that falls back, the console.

load bsl2_helpers

setup() {
  bsl2_setup
  S="$ROOT/bootstrap/scripts/bootstrap-slot-write"
  bsl2_part p1 hps-boot 1111-aaaa
  bsl2_part p2 hps-boot-b 2222-bbbb
  bsl2_image "$TEST_DIR/img" 0123456789ab
  P1="$TEST_DIR/dev/p1"
  P2="$TEST_DIR/dev/p2"
}

teardown() { bsl2_teardown; }

@test "a first deployment writes slot 1 on both partitions and makes it the default" {
  run bash "$S" --image-dir "$TEST_DIR/img" --slot 1 --default --boot-partition "$P1" --boot-partition "$P2" --ips 192.0.2.5 --mac aa:bb:cc:dd:ee:01
  [ "$status" -eq 0 ]
  [[ "$output" == *"SLOT mode=write slot=1 version=0123456789ab partitions=2"* ]]
  for p in p1 p2; do
    [ "$(cat "$TEST_DIR/fs/$p/slots/1/VERSION")" == 0123456789ab ]
    cmp "$TEST_DIR/img/rootfs.squashfs" "$TEST_DIR/fs/$p/slots/1/rootfs.squashfs"
    cmp "$TEST_DIR/img/vmlinuz" "$TEST_DIR/fs/$p/slots/1/vmlinuz"
    grep -qx 'saved_entry=slot1' "$TEST_DIR/fs/$p/grub/grubenv"
    [ ! -d "$TEST_DIR/fs/$p/slots/1.new" ]
  done
}

@test "each disk's grub.cfg names its own partition: its UUID and its label" {
  run bash "$S" --image-dir "$TEST_DIR/img" --slot 1 --default --boot-partition "$P1" --boot-partition "$P2" --ips 192.0.2.5 --mac aa:bb:cc:dd:ee:01
  [ "$status" -eq 0 ]
  grep -q -- '--fs-uuid --set=root 1111-aaaa' "$TEST_DIR/fs/p1/grub/grub.cfg"
  grep -q 'live-media=/dev/disk/by-label/hps-boot ' "$TEST_DIR/fs/p1/grub/grub.cfg"
  grep -q -- '--fs-uuid --set=root 2222-bbbb' "$TEST_DIR/fs/p2/grub/grub.cfg"
  grep -q 'live-media=/dev/disk/by-label/hps-boot-b ' "$TEST_DIR/fs/p2/grub/grub.cfg"
  ! grep -q 2222-bbbb "$TEST_DIR/fs/p1/grub/grub.cfg"
  grep -q 'live-media-path=/slots/1 ' "$TEST_DIR/fs/p1/grub/grub.cfg"
  grep -q 'hps.ips=192.0.2.5 hps.bridge=br-prov' "$TEST_DIR/fs/p1/grub/grub.cfg"
  grep -q 'hps.mac=aa:bb:cc:dd:ee:01' "$TEST_DIR/fs/p1/grub/grub.cfg"
}

@test "the console is the one asked for; none given, ttyS0 and the screen as the RAM boot has them" {
  run bash "$S" --image-dir "$TEST_DIR/img" --slot 1 --default --boot-partition "$P1" --console ttyS1
  [ "$status" -eq 0 ]
  grep -q 'console=tty0 console=ttyS1,115200n8' "$TEST_DIR/fs/p1/grub/grub.cfg"
  grep -q '^serial --unit=1 --speed=115200' "$TEST_DIR/fs/p1/grub/grub.cfg"
  run bash "$S" --image-dir "$TEST_DIR/img" --slot 1 --default --boot-partition "$P1" --console ttyS3
  grep -q 'console=ttyS3,115200n8' "$TEST_DIR/fs/p1/grub/grub.cfg"
  grep -q '^serial --unit=3' "$TEST_DIR/fs/p1/grub/grub.cfg"
  run bash "$S" --image-dir "$TEST_DIR/img" --slot 1 --default --boot-partition "$P1"
  # none given: ttyS0 and the screen, the words the RAM boot of the same image has (a line with no console= is silent on serial)
  grep -q 'console=tty0 console=ttyS0,115200n8' "$TEST_DIR/fs/p1/grub/grub.cfg"
  grep -q '^serial --unit=0' "$TEST_DIR/fs/p1/grub/grub.cfg"
  run bash "$S" --image-dir "$TEST_DIR/img" --slot 1 --default --boot-partition "$P1" --console ttyS4
  [ "$status" -eq 3 ]
  [[ "$output" == *"ttyS0 to ttyS3"* ]]
}

@test "the console, address and MAC come from bootstrap.conf when not given" {
  printf 'BOOT_CONSOLE=ttyS1\nIPS_ADDRESS=192.0.2.9\nBOOT_NIC_MAC=aa:bb:cc:dd:ee:09\nBOOT_BRIDGE=br-lab\n' > "$HPS_PERSIST/bootstrap.conf"
  run bash "$S" --image-dir "$TEST_DIR/img" --slot 1 --default --boot-partition "$P1"
  [ "$status" -eq 0 ]
  grep -q 'hps.mac=aa:bb:cc:dd:ee:09 hps.ips=192.0.2.9 hps.bridge=br-lab hps.bundle=kept systemd.run=/hps-persist/hps/bootstrap.sh systemd.run_success_action=none systemd.run_failure_action=none systemd.wants=kernel-command-line.service console=tty0 console=ttyS1,115200n8' "$TEST_DIR/fs/p1/grub/grub.cfg"
}

@test "an image file that differs from its manifest refuses the write before anything is written" {
  printf 'X' >> "$TEST_DIR/img/rootfs.squashfs"
  run bash "$S" --image-dir "$TEST_DIR/img" --slot 1 --default --boot-partition "$P1" --boot-partition "$P2"
  [ "$status" -eq 3 ]
  [[ "$output" == *"does not match its manifest: nothing was written"* ]]
  [ ! -e "$TEST_DIR/calls" ]
  [ ! -d "$TEST_DIR/fs/p1" ]
}

@test "a file of the right size and the wrong bytes is caught by the sha256" {
  printf 'kernex\n' > "$TEST_DIR/img/vmlinuz"
  run bash "$S" --image-dir "$TEST_DIR/img" --slot 1 --default --boot-partition "$P1"
  [ "$status" -eq 3 ]
  [[ "$output" == *"has sha256"* ]]
}

@test "a write that reads back wrong stops the run: the slot is not put in place and the partitions done are named" {
  run env SHIM_CORRUPT=1 bash "$S" --image-dir "$TEST_DIR/img" --slot 1 --default --boot-partition "$P1" --boot-partition "$P2"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAILED on $P1: the written files do not match the manifest; partitions done before it: none"* ]]
  [ ! -d "$TEST_DIR/fs/p1/slots/1" ]
  [ ! -d "$TEST_DIR/fs/p2" ]
  [ ! -f "$TEST_DIR/fs/p1/grub/grubenv" ]
}

@test "a failure on the second partition names the first as done" {
  run env SHIM_MOUNT_FAIL=p2 bash "$S" --image-dir "$TEST_DIR/img" --slot 1 --default --boot-partition "$P1" --boot-partition "$P2"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAILED on $P2: mount; partitions done before it: $P1"* ]]
}

@test "a partition that is not a boot partition is refused: no label, a data label, a plain file, a name twice" {
  : > "$TEST_DIR/dev/p3"
  run bash "$S" --image-dir "$TEST_DIR/img" --slot 1 --default --boot-partition "$TEST_DIR/dev/p3"
  [ "$status" -eq 3 ]
  [[ "$output" == *"not hps-boot or hps-boot-b"* ]]
  bsl2_part p4 hps-persist 4444
  run bash "$S" --image-dir "$TEST_DIR/img" --slot 1 --default --boot-partition "$P1" --boot-partition "$TEST_DIR/dev/p4"
  [ "$status" -eq 3 ]
  [[ "$output" == *"carries the label 'hps-persist'"* ]]
  run env -u HPS_SLOT_ALLOW_FILES bash "$S" --image-dir "$TEST_DIR/img" --slot 1 --default --boot-partition "$P1"
  [ "$status" -eq 3 ]
  [[ "$output" == *"is not a block device"* ]]
  run bash "$S" --image-dir "$TEST_DIR/img" --slot 1 --default --boot-partition "$P1" --boot-partition "$P1"
  [ "$status" -eq 3 ]
  [[ "$output" == *"named twice"* ]]
  [ ! -e "$TEST_DIR/calls" ]
}

@test "a partition with no filesystem UUID is refused (grub finds it by it)" {
  : > "$TEST_DIR/dev/p5"
  printf 'hps-boot\n' > "$TEST_DIR/labels/p5.LABEL"
  run bash "$S" --image-dir "$TEST_DIR/img" --slot 1 --default --boot-partition "$TEST_DIR/dev/p5"
  [ "$status" -eq 3 ]
  [[ "$output" == *"no filesystem UUID"* ]]
}

@test "--default and --oneshot together, neither, and bad slots are refused" {
  run bash "$S" --image-dir "$TEST_DIR/img" --slot 1 --default --oneshot --boot-partition "$P1"
  [ "$status" -eq 3 ]
  run bash "$S" --image-dir "$TEST_DIR/img" --slot 1 --boot-partition "$P1"
  [ "$status" -eq 3 ]
  run bash "$S" --image-dir "$TEST_DIR/img" --slot 3 --default --boot-partition "$P1"
  [ "$status" -eq 3 ]
  run bash "$S" --default
  [ "$status" -eq 2 ]
}

@test "a dry run changes nothing and mounts nothing" {
  run bash "$S" --image-dir "$TEST_DIR/img" --slot 1 --default --boot-partition "$P1" --boot-partition "$P2" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"write slots/1 of version 0123456789ab"* ]]
  [[ "$output" == *"DRY-RUN nothing was changed"* ]]
  [ ! -e "$TEST_DIR/calls" ]
}

@test "non-root is refused for a real run" {
  run env -u HPS_SLOT_NO_ROOT_CHECK bash "$S" --image-dir "$TEST_DIR/img" --slot 1 --default --boot-partition "$P1"
  [ "$(id -u)" -eq 0 ] || { [ "$status" -eq 3 ] && [[ "$output" == *"run as root"* ]]; }
}

@test "a missing tool is exit 4 and named" {
  mkdir -p "$TEST_DIR/nogrub"
  for f in /usr/bin/*; do [ "${f##*/}" = grub-editenv ] || ln -sf "$f" "$TEST_DIR/nogrub/${f##*/}"; done
  rm -f "$TEST_DIR/bin/grub-editenv"
  run env PATH="$TEST_DIR/bin:$TEST_DIR/nogrub" bash "$S" --image-dir "$TEST_DIR/img" --slot 1 --default --boot-partition "$TEST_DIR/dev/p1"
  [ "$status" -eq 4 ]
  [[ "$output" == *"missing tools: grub-editenv"* ]]
}

# ---- the update mechanism: slot 2 one shot, then commit, and the fall back -----------------------------------------

# boot_choice MNT: what grub.cfg's selection block does at one boot (its lines are the whole of it: load_env, one
# if on next_entry with set and save_env, else the saved entry), run against the grubenv of the partition.
boot_choice() {
  local d=$1 cfg env next saved
  cfg="$d/grub/grub.cfg"
  env="$d/grub/grubenv"
  sed -n '/^# --- selection$/,/^# --- end selection$/p' "$cfg" > "$TEST_DIR/block"
  [ "$(cat "$TEST_DIR/block")" == "$(printf '%s\n' '# --- selection' 'load_env' 'if [ "${next_entry}" ]; then' '  set default="${next_entry}"' '  set next_entry=' '  save_env next_entry' 'else' '  set default="${saved_entry}"' 'fi' 'set fallback="${saved_entry}"' '# --- end selection')" ]
  next=$(sed -n 's/^next_entry=//p' "$env")
  saved=$(sed -n 's/^saved_entry=//p' "$env")
  if [ -n "$next" ]; then
    grub-editenv "$env" set next_entry=
    echo "$next"
  else
    echo "$saved"
  fi
}

@test "a one-shot slot boots once; with no commit the next power cycle returns to the previous slot" {
  bash "$S" --image-dir "$TEST_DIR/img" --slot 1 --default --boot-partition "$P1" --boot-partition "$P2"
  bsl2_image "$TEST_DIR/img2" aaaaaaaaaaaa
  run bash "$S" --image-dir "$TEST_DIR/img2" --slot 2 --oneshot --boot-partition "$P1" --boot-partition "$P2"
  [ "$status" -eq 0 ]
  grep -qx 'saved_entry=slot1' "$TEST_DIR/fs/p1/grub/grubenv"
  grep -qx 'next_entry=slot2' "$TEST_DIR/fs/p2/grub/grubenv"
  # both slots are on both partitions and both are menu entries
  [ "$(cat "$TEST_DIR/fs/p2/slots/1/VERSION")" == 0123456789ab ]
  [ "$(cat "$TEST_DIR/fs/p2/slots/2/VERSION")" == aaaaaaaaaaaa ]
  [ "$(grep -c '^menuentry' "$TEST_DIR/fs/p1/grub/grub.cfg")" -eq 2 ]
  # the disks boot: first boot takes slot 2, the one shot is spent, the next power cycle takes slot 1
  [ "$(boot_choice "$TEST_DIR/fs/p1")" == slot2 ]
  [ "$(boot_choice "$TEST_DIR/fs/p1")" == slot1 ]
  [ "$(boot_choice "$TEST_DIR/fs/p1")" == slot1 ]
  # the second disk alone does the same
  [ "$(boot_choice "$TEST_DIR/fs/p2")" == slot2 ]
  [ "$(boot_choice "$TEST_DIR/fs/p2")" == slot1 ]
}

@test "--set-default makes the new slot the default on every partition, and keeps next_entry empty" {
  bash "$S" --image-dir "$TEST_DIR/img" --slot 1 --default --boot-partition "$P1" --boot-partition "$P2"
  bsl2_image "$TEST_DIR/img2" aaaaaaaaaaaa
  bash "$S" --image-dir "$TEST_DIR/img2" --slot 2 --oneshot --boot-partition "$P1" --boot-partition "$P2"
  run bash "$S" --set-default 2 --boot-partition "$P1" --boot-partition "$P2"
  [ "$status" -eq 0 ]
  [ "$(boot_choice "$TEST_DIR/fs/p1")" == slot2 ]
  [ "$(boot_choice "$TEST_DIR/fs/p1")" == slot2 ]
  [ "$(boot_choice "$TEST_DIR/fs/p2")" == slot2 ]
}

@test "--set-default of a slot that is not on a partition is refused and changes nothing" {
  bash "$S" --image-dir "$TEST_DIR/img" --slot 1 --default --boot-partition "$P1"
  run bash "$S" --set-default 2 --boot-partition "$P1"
  [ "$status" -eq 1 ]
  grep -qx 'saved_entry=slot1' "$TEST_DIR/fs/p1/grub/grubenv"
}

@test "a rewrite of a slot keeps the other slot, and leaves no .new or .old behind" {
  bash "$S" --image-dir "$TEST_DIR/img" --slot 1 --default --boot-partition "$P1"
  bsl2_image "$TEST_DIR/img2" aaaaaaaaaaaa
  bash "$S" --image-dir "$TEST_DIR/img2" --slot 2 --oneshot --boot-partition "$P1"
  bsl2_image "$TEST_DIR/img3" bbbbbbbbbbbb
  bash "$S" --image-dir "$TEST_DIR/img3" --slot 2 --oneshot --boot-partition "$P1"
  [ "$(cat "$TEST_DIR/fs/p1/slots/1/VERSION")" == 0123456789ab ]
  [ "$(cat "$TEST_DIR/fs/p1/slots/2/VERSION")" == bbbbbbbbbbbb ]
  [ "$(ls "$TEST_DIR/fs/p1/slots" | tr '\n' ' ')" == "1 2 " ]
}

@test "--grub-only rewrites grub.cfg for the console and address, with no copy" {
  bash "$S" --image-dir "$TEST_DIR/img" --slot 1 --default --boot-partition "$P1"
  run bash "$S" --grub-only --boot-partition "$P1" --console ttyS1 --ips 192.0.2.77
  [ "$status" -eq 0 ]
  grep -q 'hps.ips=192.0.2.77' "$TEST_DIR/fs/p1/grub/grub.cfg"
  grep -q 'console=ttyS1' "$TEST_DIR/fs/p1/grub/grub.cfg"
  grep -qx 'saved_entry=slot1' "$TEST_DIR/fs/p1/grub/grubenv"
}
