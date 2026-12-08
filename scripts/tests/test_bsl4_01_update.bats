#!/usr/bin/env bats
#
# Step 13 (the bootstrap layer): the update of a deployed disk host. bootstrap/scripts/bootstrap-update writes a published image into
# the slot that is not running and arms the one-shot menu entry; bootstrap-trial-confirm (run by init) makes a good boot the default;
# bootstrap-update --rollback names the previous slot again. The partitions are directories "mounted" by the shim of bsl2_helpers, the
# published image is a directory read through a file:// URL, the state partition is a file nothing may touch.

load bsl2_helpers

setup() {
  bsl2_setup
  SW="$ROOT/bootstrap/scripts/bootstrap-slot-write"
  U="$ROOT/bootstrap/scripts/bootstrap-update"
  C="$ROOT/bootstrap/scripts/bootstrap-trial-confirm"
  bsl2_part p1 hps-boot 1111-aaaa
  bsl2_part p2 hps-boot-b 2222-bbbb
  P1="$TEST_DIR/dev/p1"
  P2="$TEST_DIR/dev/p2"
  bsl2_image "$TEST_DIR/img" 0123456789ab
  bsl2_image "$TEST_DIR/pub/aaaaaaaaaaaa" aaaaaaaaaaaa
  bsl2_image "$TEST_DIR/pub/bbbbbbbbbbbb" bbbbbbbbbbbb
  # a deployed host: slot 1 is the default and runs, the persist partition holds the conf and the kept bundle, the state partition is a file
  bash "$SW" --image-dir "$TEST_DIR/img" --slot 1 --default --boot-partition "$P1" --boot-partition "$P2" --ips 192.0.2.5 --mac aa:bb:cc:dd:ee:01 > /dev/null
  printf 'STATE_DEVICE=/dev/md/hps-state\nIPS_ADDRESS=192.0.2.5\n' > "$TEST_DIR/persist/bootstrap.conf"
  mkdir -p "$TEST_DIR/persist/hps" "$TEST_DIR/persist/ctrl-exec-agent"
  printf '#!/bin/sh\n' > "$TEST_DIR/persist/hps/bootstrap.sh"
  printf 'abcdef0123456789\n' > "$TEST_DIR/persist/hps/current"
  printf 'bundle\n' > "$TEST_DIR/persist/hps/bundle-abcdef0123456789.tar.gz"
  printf 'wrapped-key\n' > "$TEST_DIR/persist/state.jwe"
  printf 'luks2-header-and-data\n' > "$TEST_DIR/state.img"
  mkdir -p "$TEST_DIR/fs-state"
  cmdline 1
  printf 'MemAvailable:    8000000 kB\n' > "$TEST_DIR/meminfo"
  # df: free bytes of a partition by its name; 10 GiB unless a test says otherwise
  cat > "$TEST_DIR/bin/df" << 'EOF'
#!/bin/bash
d=$(readlink -f "${@: -1}")
f="$TEST_DIR/avail.$(basename "$d")"
echo "Avail"
if [[ -f $f ]]; then cat "$f"; else echo 10737418240; fi
EOF
  cat > "$TEST_DIR/bin/slot-spy" << EOF
#!/bin/bash
echo "\$*" >> "\$TEST_DIR/slotcalls"
exec bash "$SW" "\$@"
EOF
  chmod +x "$TEST_DIR/bin/df" "$TEST_DIR/bin/slot-spy"
  export HPS_UPDATE_CMDLINE="$TEST_DIR/cmdline" HPS_UPDATE_BOOT_PARTS="$P1,$P2" HPS_UPDATE_NO_ROOT_CHECK=1 HPS_UPDATE_ALLOW_FILE_URL=1
  export HPS_UPDATE_WORK="$TEST_DIR/work" HPS_UPDATE_MNT="$TEST_DIR/rmnt" HPS_UPDATE_MEMINFO="$TEST_DIR/meminfo"
  export HPS_UPDATE_SLOT_WRITE="$TEST_DIR/bin/slot-spy"
  : > "$TEST_DIR/calls"
}

teardown() { bsl2_teardown; }

# cmdline N: the kernel line of a disk boot that runs slot N
cmdline() { printf 'BOOT_IMAGE=/slots/%s/vmlinuz boot=live live-media=/dev/disk/by-label/hps-boot live-media-path=/slots/%s hps.ips=192.0.2.5 hps.bundle=kept console=ttyS0,115200n8\n' "$1" "$1" > "$TEST_DIR/cmdline"; }

# snap: every file of the partitions, the persist directory and the state partition, with its sha256
snap() { (cd "$TEST_DIR" && find fs persist state.img -type f -exec sha256sum {} + | sort -k2); }
# snap_slot N: the files of slot N on every partition
snap_slot() { (cd "$TEST_DIR" && find fs -path "*/slots/$1/*" -type f -exec sha256sum {} + | sort -k2); }

upd() { bash "$U" --image-url "file://$TEST_DIR/pub/$1" "${@:2}"; }
env_of() { sed -n "s/^$2=//p" "$TEST_DIR/fs/$1/grub/grubenv"; }

# boot_choice MNT: what grub.cfg's selection block does at one boot (a model of it, as test_bsl2_01_slot_write has it)
boot_choice() {
  local d=$1 next saved
  next=$(sed -n 's/^next_entry=//p' "$d/grub/grubenv")
  saved=$(sed -n 's/^saved_entry=//p' "$d/grub/grubenv")
  if [ -n "$next" ]; then
    grub-editenv "$d/grub/grubenv" set next_entry=
    echo "$next"
  else
    echo "$saved"
  fi
}

# a refusal: exit 3, the line, and nothing written anywhere
refused() { # expected-text args...
  local want=$1 before after
  shift
  before=$(snap)
  run "$@"
  after=$(snap)
  [ "$status" -eq 3 ]
  [[ "$output" == *"refused: "*"$want"* ]]
  [ "$before" == "$after" ]
  [ ! -e "$TEST_DIR/slotcalls" ]
  [ ! -d "$TEST_DIR/fs/p1/slots/2" ]
}

@test "refused: a host that runs from RAM" {
  printf 'boot=live live-media-path=/slots/1 hps.ips=192.0.2.5 hps.mac=aa:bb:cc:dd:ee:01\n' > "$TEST_DIR/cmdline"
  refused "runs from RAM" upd aaaaaaaaaaaa --apply
}

@test "refused: a host with no deployment (no bootstrap.conf)" {
  rm -f "$TEST_DIR/persist/bootstrap.conf"
  refused "holds no deployment" upd aaaaaaaaaaaa --apply
}

@test "refused: the image is the running one, and the same by the running slot 2" {
  refused "image 0123456789ab is the running one" upd 0123456789ab --apply
  bash "$SW" --image-dir "$TEST_DIR/pub/aaaaaaaaaaaa" --slot 2 --oneshot --boot-partition "$P1" --boot-partition "$P2" > /dev/null
  bash "$SW" --confirm 2 --boot-partition "$P1" --boot-partition "$P2" > /dev/null
  cmdline 2
  rm -f "$TEST_DIR/slotcalls"
  run upd aaaaaaaaaaaa --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"image aaaaaaaaaaaa is the running one (slot 2)"* ]]
}

@test "refused: a slot partition too small, named with its free space" {
  printf '1000000\n' > "$TEST_DIR/avail.p2"
  refused "the slot partition $P2 has 0 MiB free" upd aaaaaaaaaaaa --apply
}

@test "refused: a kept bundle that cannot be read, a conf that does not parse, a boot record that cannot be read" {
  mv "$TEST_DIR/persist/hps/current" "$TEST_DIR/current.away"
  refused "the kept layer bundle cannot be read" upd aaaaaaaaaaaa --apply
  mv "$TEST_DIR/current.away" "$TEST_DIR/persist/hps/current"
  rm "$TEST_DIR/persist/hps/bundle-abcdef0123456789.tar.gz"
  refused "has no archive of abcdef0123456789" upd aaaaaaaaaaaa --apply
  printf 'bundle\n' > "$TEST_DIR/persist/hps/bundle-abcdef0123456789.tar.gz"
  printf 'not a line\n' >> "$TEST_DIR/persist/bootstrap.conf"
  refused "bootstrap.conf cannot be read" upd aaaaaaaaaaaa --apply
  printf 'STATE_DEVICE=/dev/md/hps-state\n' > "$TEST_DIR/persist/bootstrap.conf"
  rm "$TEST_DIR/fs/p2/grub/grubenv"
  refused "the boot record of $P2 cannot be read: no grub/grubenv" upd aaaaaaaaaaaa --apply
}

@test "refused: the boot partitions disagree about the default" {
  grub-editenv "$TEST_DIR/fs/p2/grub/grubenv" set saved_entry=slot2
  refused "disagree about the default" upd aaaaaaaaaaaa --apply
}

@test "refused: an image whose checksum does not match, in the dry run too, with nothing written" {
  printf 'kernex\n' > "$TEST_DIR/pub/aaaaaaaaaaaa/vmlinuz"
  refused "vmlinuz has sha256" upd aaaaaaaaaaaa --apply
  refused "vmlinuz has sha256" upd aaaaaaaaaaaa
  [[ "$output" == *"nothing was written"* ]]
}

@test "refused: the running slot is not the default (it runs on trial): the fallback slot is not overwritten" {
  upd aaaaaaaaaaaa --apply
  cmdline 2
  rm -f "$TEST_DIR/slotcalls"
  local before
  before=$(snap)
  run upd bbbbbbbbbbbb --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"the running slot 2 is not the default (slot1 is)"* ]]
  [ "$(snap)" == "$before" ]
  [ ! -e "$TEST_DIR/slotcalls" ]
}

@test "refused: a --rollback with no previous slot recorded, and an --image-url that is not the boot server's" {
  refused "no previous slot is recorded" bash "$U" --rollback --apply
  run bash "$U" --image-url "http://192.0.2.5/other/0123456789ab" --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"--image-url is http://<boot server>/bootstrap/<12 hex digits>"* ]]
  run bash "$U" --image-url "file://$TEST_DIR/pub/aaaaaaaaaaaa" --rollback
  [ "$status" -eq 2 ]
}

@test "a dry run checks, fetches into RAM and writes nothing" {
  local before
  before=$(snap)
  run upd aaaaaaaaaaaa
  [ "$status" -eq 0 ]
  [[ "$output" == *"UPDATE version=aaaaaaaaaaaa slot=2 running=1 default=slot1 mode=write partitions=2 dry-run"* ]]
  [[ "$output" == *"DRY-RUN nothing was changed"* ]]
  [ "$(snap)" == "$before" ]
  [ ! -e "$TEST_DIR/slotcalls" ]
  [ ! -e "$TEST_DIR/work" ]
  run upd aaaaaaaaaaaa --dry-run
  [ "$status" -eq 0 ]
  run upd aaaaaaaaaaaa --dry-run --apply
  [ "$status" -eq 2 ]
}

@test "an update writes the slot that is not running on both partitions and leaves everything else byte for byte" {
  local slot1 persist state
  slot1=$(snap_slot 1)
  persist=$(cd "$TEST_DIR" && find persist -type f -exec sha256sum {} + | sort -k2)
  state=$(sha256sum < "$TEST_DIR/state.img")
  run upd aaaaaaaaaaaa --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"UPDATE version=aaaaaaaaaaaa slot=2 running=1 default=slot1 trial=slot2 mode=write partitions=2"* ]]
  [[ "$output" == *"UPDATE done: restart this host from its disk to try slot 2 once"* ]]
  [ "$(snap_slot 1)" == "$slot1" ]
  [ "$(cd "$TEST_DIR" && find persist -type f -exec sha256sum {} + | sort -k2)" == "$persist" ]
  [ "$(sha256sum < "$TEST_DIR/state.img")" == "$state" ]
  for p in p1 p2; do
    [ "$(cat "$TEST_DIR/fs/$p/slots/2/VERSION")" == aaaaaaaaaaaa ]
    cmp "$TEST_DIR/pub/aaaaaaaaaaaa/rootfs.squashfs" "$TEST_DIR/fs/$p/slots/2/rootfs.squashfs"
    cmp "$TEST_DIR/pub/aaaaaaaaaaaa/initrd" "$TEST_DIR/fs/$p/slots/2/initrd"
    cmp "$TEST_DIR/pub/aaaaaaaaaaaa/vmlinuz" "$TEST_DIR/fs/$p/slots/2/vmlinuz"
    [ "$(env_of $p saved_entry)" == slot1 ]
    [ "$(env_of $p next_entry)" == slot2 ]
    [ "$(env_of $p trial)" == slot2 ]
    [ "$(env_of $p previous)" == slot1 ]
  done
  # the partition is only ever mounted by name: the two boot partitions, nothing else
  run grep '^mount ' "$TEST_DIR/calls"
  [[ "$output" != *state* && "$output" != *persist* ]]
  # the slot-write call was the one-shot write and nothing else
  grep -q -- '--slot 2 --oneshot' "$TEST_DIR/slotcalls"
  [ "$(grep -c . "$TEST_DIR/slotcalls")" -eq 1 ]
  # the read mounts were read only
  [ "$(grep -c . "$TEST_DIR/romounts")" -ge 2 ]
}

@test "trial, fall back and confirm: the new slot starts once, a power cycle without a good boot starts the previous slot" {
  upd aaaaaaaaaaaa --apply > /dev/null
  [ "$(boot_choice "$TEST_DIR/fs/p1")" == slot2 ]
  # it never reached the mark: the next power cycle starts the default, the previous slot, and the trial stays on record
  [ "$(boot_choice "$TEST_DIR/fs/p1")" == slot1 ]
  [ "$(env_of p1 trial)" == slot2 ]
  cmdline 1
  run bash "$C"
  [ "$status" -eq 0 ]
  [[ "$output" == *"TRIAL none: slot 1 is not on trial"* ]]
  [ "$(env_of p1 saved_entry)" == slot1 ]
  [ "$(env_of p1 trial)" == slot2 ]
  # a second try that does reach the mark
  upd aaaaaaaaaaaa --apply > /dev/null
  [ "$(boot_choice "$TEST_DIR/fs/p2")" == slot2 ]
  cmdline 2
  run bash "$C"
  [ "$status" -eq 0 ]
  [[ "$output" == *"TRIAL confirmed slot=2: it is the default now"* ]]
  for p in p1 p2; do
    [ "$(env_of $p saved_entry)" == slot2 ]
    [ "$(env_of $p next_entry)" == "" ]
    [ "$(env_of $p trial)" == "" ]
    [ "$(env_of $p previous)" == slot1 ]
  done
  [ "$(boot_choice "$TEST_DIR/fs/p1")" == slot2 ]
  # confirmed once: a second boot changes nothing
  run bash "$C"
  [[ "$output" == *"TRIAL none"* ]]
}

@test "the confirm is for a boot from the disks only" {
  upd aaaaaaaaaaaa --apply > /dev/null
  printf 'boot=live live-media-path=/slots/2 hps.ips=192.0.2.5\n' > "$TEST_DIR/cmdline"
  run bash "$C"
  [ "$status" -eq 0 ]
  [[ "$output" == *"TRIAL none: this boot is not from the host's own disks"* ]]
  [ "$(env_of p1 saved_entry)" == slot1 ]
  [ "$(env_of p1 trial)" == slot2 ]
}

@test "a rollback names the previous slot as the default again, on both partitions, and does not touch the files" {
  upd aaaaaaaaaaaa --apply > /dev/null
  cmdline 2
  bash "$C" > /dev/null
  local before
  before=$(snap_slot 1; snap_slot 2)
  # the dry run changes nothing
  run bash "$U" --rollback
  [ "$status" -eq 0 ]
  [[ "$output" == *"UPDATE rollback default=slot1 now=slot2 running=2 dry-run"* ]]
  [ "$(env_of p1 saved_entry)" == slot2 ]
  run bash "$U" --rollback --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"UPDATE rollback default=slot1 was=slot2 running=2 partitions=2"* ]]
  for p in p1 p2; do
    [ "$(env_of $p saved_entry)" == slot1 ]
    [ "$(env_of $p trial)" == "" ]
    [ "$(env_of $p next_entry)" == "" ]
    [ "$(env_of $p previous)" == slot2 ]
  done
  [ "$(snap_slot 1; snap_slot 2)" == "$before" ]
  [ "$(boot_choice "$TEST_DIR/fs/p1")" == slot1 ]
  # the host still runs slot 2, which is not the default now: an update is refused until it has been restarted
  run upd bbbbbbbbbbbb --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"the running slot 2 is not the default (slot1 is)"* ]]
}

@test "an update after a confirm writes the other slot, the previous one, and never the running one" {
  upd aaaaaaaaaaaa --apply > /dev/null
  cmdline 2
  bash "$C" > /dev/null
  # slot 2 is the default and runs; an update writes slot 1, the previous one, which is then the trial
  upd bbbbbbbbbbbb --apply > /dev/null
  [ "$(cat "$TEST_DIR/fs/p1/slots/1/VERSION")" == bbbbbbbbbbbb ]
  [ "$(env_of p1 saved_entry)" == slot2 ]
  [ "$(env_of p1 previous)" == slot2 ]
  [ "$(env_of p1 trial)" == slot1 ]
  # the running slot's own files are untouched by it
  [ "$(cat "$TEST_DIR/fs/p1/slots/2/VERSION")" == aaaaaaaaaaaa ]
}

@test "a repeated update with the same image changes nothing: the slot is not written again, the menu is armed as it was" {
  upd aaaaaaaaaaaa --apply > /dev/null
  local before env
  before=$(snap)
  rm -f "$TEST_DIR/slotcalls"
  run upd aaaaaaaaaaaa --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"slot 2 holds aaaaaaaaaaaa on every boot partition and verifies"* ]]
  [[ "$output" == *"mode=arm"* ]]
  [ "$(snap)" == "$before" ]
  grep -q -- '--arm 2' "$TEST_DIR/slotcalls"
  [ "$(grep -c -- '--image-dir' "$TEST_DIR/slotcalls" || true)" -eq 0 ]
  # after a failed trial (the one shot spent) the repeat arms it again and still writes no file
  [ "$(boot_choice "$TEST_DIR/fs/p1")" == slot2 ]
  [ "$(boot_choice "$TEST_DIR/fs/p1")" == slot1 ]
  run upd aaaaaaaaaaaa --apply
  [ "$status" -eq 0 ]
  [ "$(env_of p1 next_entry)" == slot2 ]
  [ "$(env_of p1 previous)" == slot1 ]
  [ "$(boot_choice "$TEST_DIR/fs/p1")" == slot2 ]
}

@test "a repeated update whose slot copy is damaged writes the slot again" {
  upd aaaaaaaaaaaa --apply > /dev/null
  printf 'X' >> "$TEST_DIR/fs/p2/slots/2/rootfs.squashfs"
  rm -f "$TEST_DIR/slotcalls"
  run upd aaaaaaaaaaaa --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"mode=write"* ]]
  cmp "$TEST_DIR/pub/aaaaaaaaaaaa/rootfs.squashfs" "$TEST_DIR/fs/p2/slots/2/rootfs.squashfs"
}

@test "an image that fails its write check leaves the running slot and the default as they were" {
  local slot1
  slot1=$(snap_slot 1)
  run env SHIM_CORRUPT=1 bash "$U" --image-url "file://$TEST_DIR/pub/aaaaaaaaaaaa" --apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"the running slot 1 and the default are untouched"* ]]
  [ "$(snap_slot 1)" == "$slot1" ]
  [ "$(env_of p1 saved_entry)" == slot1 ]
  [ ! -d "$TEST_DIR/fs/p1/slots/2" ]
}

# ---- bootstrap-slot-write: the new modes ------------------------------------------------------------------------------------

@test "slot-write --confirm changes only the partition whose trial is that slot" {
  bash "$SW" --image-dir "$TEST_DIR/pub/aaaaaaaaaaaa" --slot 2 --oneshot --boot-partition "$P1" --boot-partition "$P2" > /dev/null
  grub-editenv "$TEST_DIR/fs/p2/grub/grubenv" set trial=
  run bash "$SW" --confirm 2 --boot-partition "$P1" --boot-partition "$P2"
  [ "$status" -eq 0 ]
  [[ "$output" == *"SLOT mode=confirm slot=2 version=- partitions=2 confirmed=1"* ]]
  [ "$(env_of p1 saved_entry)" == slot2 ]
  [ "$(env_of p2 saved_entry)" == slot1 ]
}

@test "slot-write --default clears trial and previous; --set-default records what it replaced; --arm needs the slot" {
  run bash "$SW" --arm 2 --boot-partition "$P1"
  [ "$status" -eq 1 ]
  [ "$(env_of p1 trial)" == "" ]
  bash "$SW" --image-dir "$TEST_DIR/pub/aaaaaaaaaaaa" --slot 2 --oneshot --boot-partition "$P1" > /dev/null
  [ "$(env_of p1 trial)" == slot2 ]
  bash "$SW" --set-default 2 --boot-partition "$P1" > /dev/null
  [ "$(env_of p1 previous)" == slot1 ]
  [ "$(env_of p1 trial)" == "" ]
  bash "$SW" --image-dir "$TEST_DIR/img" --slot 1 --default --boot-partition "$P1" > /dev/null
  [ "$(env_of p1 previous)" == "" ]
}

@test "slot-write remounts a partition the host holds read-only (the live medium) read-write and puts it back" {
  cat > "$TEST_DIR/bin/findmnt" << 'EOF'
#!/bin/bash
echo "$TEST_DIR/live ro,relatime"
EOF
  chmod +x "$TEST_DIR/bin/findmnt"
  run bash "$SW" --image-dir "$TEST_DIR/pub/aaaaaaaaaaaa" --slot 2 --oneshot --boot-partition "$P1"
  [ "$status" -eq 0 ]
  [ "$(sed -n 1p "$TEST_DIR/remounts")" == "mount -o remount,rw $TEST_DIR/live" ]
  [ "$(sed -n 2p "$TEST_DIR/remounts")" == "mount -o remount,ro $TEST_DIR/live" ]
}
