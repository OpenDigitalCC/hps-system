#!/usr/bin/env bats
#
# Step 13 (the bootstrap layer): resources of the boot server container. bootstrap/scripts/bootstrap-ips-resources fetches the files of a
# MANIFEST from the boot server's HTTP (here a directory read through file:// URLs, as the other fetch tests do) into
# <state volume>/srv/hps-resources: every file checked, a file already right not fetched again, a part file continued, a corrupted file
# fetched again, links made as links, files that left a set removed only with --prune, room checked before the first byte. disk-show reports
# each set complete, partial or absent. No test hashes more than a few bytes.

load bsl2_helpers

setup() {
  bsl2_setup
  R="$ROOT/bootstrap/scripts/bootstrap-ips-resources"
  DS="$ROOT/bootstrap/scripts/disk-show"
  STATE="$TEST_DIR/state"
  PUB="$TEST_DIR/pub"
  RES="$STATE/srv/hps-resources"
  mkdir -p "$STATE/srv" "$PUB/packages/ips-resources"
  REAL_CURL=$(type -P curl)
  cat > "$TEST_DIR/bin/curl" << EOF
#!/bin/bash
echo "\$*" >> "\$TEST_DIR/curl.log"
exec $REAL_CURL "\$@"
EOF
  cat > "$TEST_DIR/bin/df" << 'EOF'
#!/bin/bash
echo "Avail"
if [[ -f $TEST_DIR/avail ]]; then cat "$TEST_DIR/avail"; else echo 1073741824; fi
EOF
  chmod +x "$TEST_DIR/bin/curl" "$TEST_DIR/bin/df"
  printf '%s\n' 'STATE_DEVICE=/dev/md/hps-state' 'IPS_ADDRESS=192.0.2.5' 'HOST_ADDRESS=192.0.2.10/24' 'BOOT_BRIDGE=br-prov' > "$TEST_DIR/persist/bootstrap.conf"
  export HPS_IPSCMD_NO_ROOT_CHECK=1 HPS_IPSCMD_ALLOW_FILE_URL=1 HPS_IPSCMD_STATE_MOUNTED=1 HPS_IPS_DIR="$STATE"
  : > "$TEST_DIR/curl.log"
  # the boot server's tree
  mkdir -p "$PUB/packages/ctrl-exec" "$PUB/starter/nixos/26.05" "$PUB/nixos/p1/audit"
  printf 'dispatcher tarball\n' > "$PUB/packages/ctrl-exec/ctrl-exec-0.14.9.tar.gz"
  printf 'kernel bytes of the starter\n' > "$PUB/starter/nixos/26.05/bzImage"
  printf 'initrd bytes of the starter, a few more of them than the kernel\n' > "$PUB/starter/nixos/26.05/initrd"
  printf '#!/bin/sh\necho tool\n' > "$PUB/starter/nixos/26.05/run"
  chmod +x "$PUB/starter/nixos/26.05/run"
  printf 'p1\n' > "$PUB/nixos/latest"
  printf 'pin bz\n' > "$PUB/nixos/p1/audit/bzImage"
}

teardown() { bsl2_teardown; }

# fline SET PATH [MODE]: the F line of a file of the fixture boot server
fline() {
  local f=$PUB/$2 sum
  sum=$(sha256sum "$f")
  printf 'F\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$(stat -c %s "$f")" "${sum%% *}" "${3:-0644}"
}

# man FILE-OF-LINES: publishes the manifest the lines make (a header per set is added) and sets M_SHA and M_SIZE
man() {
  local f=$TEST_DIR/man.tsv set
  {
    echo "# hps ips-resources manifest 1"
    for set in $(cut -f2 "$1" | sort -u); do echo "# set $set files 1 links 0 dirs 0 bytes 1"; done
    cat "$1"
  } > "$f"
  M_SHA=$(sha256sum "$f" | cut -d' ' -f1)
  M_SIZE=$(stat -c %s "$f")
  cp "$f" "$PUB/packages/ips-resources/manifest-$M_SHA.tsv"
}

# base manifest: core (a tarball and its latest link, a served directory) and starter (three files)
base() { # [core] [starter]: the sets of the manifest, both when none is named (the call asks for the sets the manifest holds)
  local w=${*:-core starter}
  {
    if [[ " $w " == *" core "* ]]; then
      printf 'D\tcore\tdistros\n'
      fline core packages/ctrl-exec/ctrl-exec-0.14.9.tar.gz
      printf 'L\tcore\tpackages/ctrl-exec/ctrl-exec-latest.tar.gz\tctrl-exec-0.14.9.tar.gz\n'
    fi
    if [[ " $w " == *" starter "* ]]; then
      fline starter starter/nixos/26.05/bzImage
      fline starter starter/nixos/26.05/initrd
      fline starter starter/nixos/26.05/run 0755
    fi
  } > "$TEST_DIR/lines"
  man "$TEST_DIR/lines"
}

res() { bash "$R" --base-url "file://$PUB" --manifest-url "file://$PUB/packages/ips-resources/manifest-$M_SHA.tsv" --manifest-sha256 "$M_SHA" --manifest-size "$M_SIZE" "$@"; }
snap() { (cd "$TEST_DIR" && find state -not -type d -exec sha256sum {} + 2> /dev/null | sort -k2; find state -type l -printf '%p -> %l\n' | sort; find state -type d | sort); }
fetches() { grep -c -- "/packages/\|/starter/\|/nixos/\|/images/" "$TEST_DIR/curl.log" || true; }
fetched_files() { grep -v "ips-resources/manifest" "$TEST_DIR/curl.log" | wc -l; }

refused() { # expected-text args...
  local want=$1 before after
  shift
  before=$(snap)
  run "$@"
  after=$(snap)
  [ "$status" -eq 3 ]
  [[ "$output" == *"refused: "*"$want"* ]]
  [ "$before" == "$after" ]
}

@test "a dry run reads and checks, writes nothing, and says what it would fetch" {
  base
  before=$(snap)
  run res --set core --set starter
  [ "$status" -eq 0 ]
  [[ "$output" == *"IPS-RESOURCES sets=core,starter files=4 bytes="*"present=0 fetch=4 "*"links=1 stale=0 dry-run"* ]]
  [[ "$output" == *"DRY-RUN nothing was changed"* ]]
  [ "$before" == "$(snap)" ]
  [ ! -e "$RES" ]
  [ "$(fetched_files)" -eq 0 ]
}

@test "--apply fetches every file, checked, with its mode; a link is a link; the served directory is made; no part file stays" {
  base
  run res --set core --set starter --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"IPS-RESOURCES sets=core,starter files=4 fetched=4 "*"links=1 pruned=0 state=complete"* ]]
  cmp "$RES/packages/ctrl-exec/ctrl-exec-0.14.9.tar.gz" "$PUB/packages/ctrl-exec/ctrl-exec-0.14.9.tar.gz"
  cmp "$RES/starter/nixos/26.05/initrd" "$PUB/starter/nixos/26.05/initrd"
  [ -L "$RES/packages/ctrl-exec/ctrl-exec-latest.tar.gz" ]
  [ "$(readlink "$RES/packages/ctrl-exec/ctrl-exec-latest.tar.gz")" == ctrl-exec-0.14.9.tar.gz ]
  [ "$(cat "$RES/packages/ctrl-exec/ctrl-exec-latest.tar.gz")" == "dispatcher tarball" ]
  [ -d "$RES/distros" ]
  [ -x "$RES/starter/nixos/26.05/run" ]
  [ ! -x "$RES/starter/nixos/26.05/bzImage" ]
  [ -z "$(find "$STATE" -name '*.ips-part' -o -name '*.ips-link' -o -name '*.tmp')" ]
  [ -f "$RES/.ips-resources/core.want" ] && [ -f "$RES/.ips-resources/starter.want" ]
  grep -q "$(printf 'L\tpackages/ctrl-exec/ctrl-exec-latest.tar.gz')" "$RES/.ips-resources/core.want"
}

@test "the ips-image set: the image archive and its .sha256 are planned, fetched and checked, and the delivery record names the set" {
  mkdir -p "$PUB/packages/cnh"
  printf 'container image archive bytes\n' > "$PUB/packages/cnh/hps-container-bbbb2222.tar"
  sum=$(sha256sum "$PUB/packages/cnh/hps-container-bbbb2222.tar")
  printf '%s  hps-container-bbbb2222.tar\n' "${sum%% *}" > "$PUB/packages/cnh/hps-container-bbbb2222.tar.sha256"
  {
    fline ips-image packages/cnh/hps-container-bbbb2222.tar
    fline ips-image packages/cnh/hps-container-bbbb2222.tar.sha256
  } > "$TEST_DIR/lines"
  man "$TEST_DIR/lines"
  run res --set ips-image
  [ "$status" -eq 0 ]
  [[ "$output" == *"IPS-RESOURCES sets=ips-image files=2 "*"present=0 fetch=2 "*"dry-run"* ]]
  run res --set ips-image --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"IPS-RESOURCES sets=ips-image files=2 fetched=2 "*"state=complete"* ]]
  cmp "$RES/packages/cnh/hps-container-bbbb2222.tar" "$PUB/packages/cnh/hps-container-bbbb2222.tar"
  [ "$(sha256sum "$RES/packages/cnh/hps-container-bbbb2222.tar" | cut -d' ' -f1)" == "$(cut -d' ' -f1 "$RES/packages/cnh/hps-container-bbbb2222.tar.sha256")" ]
  grep -q '^sets=ips-image$' "$RES/.ips-resources/complete"
  grep -q "$(printf 'F\tpackages/cnh/hps-container-bbbb2222.tar\t')" "$RES/.ips-resources/ips-image.want"
  # an archive that is not what the manifest says is not kept
  rm -rf "$RES/packages/cnh"
  printf 'tampered image archive bytes!!\n' > "$PUB/packages/cnh/hps-container-bbbb2222.tar"
  run res --set ips-image --apply
  [ "$status" -eq 1 ]
  [ ! -e "$RES/packages/cnh/hps-container-bbbb2222.tar" ]
}

@test "a second run of the same sets fetches nothing, on a dry run and with --apply" {
  base
  run res --set core --set starter --apply
  [ "$status" -eq 0 ]
  : > "$TEST_DIR/curl.log"
  run res --set core --set starter
  [ "$status" -eq 0 ]
  [[ "$output" == *"present=4 fetch=0 fetch_bytes=0 "* ]]
  run res --set core --set starter --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"fetched=0 bytes=0 present=4 "* ]]
  [[ "$output" == *"state=complete"* ]]
  # the only fetch of either call is the manifest
  [ "$(fetched_files)" -eq 0 ]
}

@test "a file corrupted on the host is fetched again; a flip that kept size and mtime is found by --recheck only" {
  base starter
  res --set starter --apply > /dev/null
  printf 'XXXXXX' | dd of="$RES/starter/nixos/26.05/bzImage" bs=1 conv=notrunc 2> /dev/null
  : > "$TEST_DIR/curl.log"
  run res --set starter --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"fetched=1 "* ]]
  cmp "$RES/starter/nixos/26.05/bzImage" "$PUB/starter/nixos/26.05/bzImage"
  [ "$(fetched_files)" -eq 1 ]
  # the same size, the same mtime: the host's record trusts it
  touch -r "$RES/starter/nixos/26.05/bzImage" "$TEST_DIR/stamp"
  printf 'ZZZZ' | dd of="$RES/starter/nixos/26.05/bzImage" bs=1 conv=notrunc 2> /dev/null
  touch -r "$TEST_DIR/stamp" "$RES/starter/nixos/26.05/bzImage"
  run res --set starter --apply
  [[ "$output" == *"fetched=0 "* ]]
  run res --set starter --apply --recheck
  [ "$status" -eq 0 ]
  [[ "$output" == *"fetched=1 "* ]]
  cmp "$RES/starter/nixos/26.05/bzImage" "$PUB/starter/nixos/26.05/bzImage"
}

@test "a wrong size on the host is fetched again, a file there with no record is hashed and kept when right" {
  base starter
  res --set starter --apply > /dev/null
  printf 'short' > "$RES/starter/nixos/26.05/initrd"
  rm -f "$RES/.ips-resources/verified.tsv"
  : > "$TEST_DIR/curl.log"
  run res --set starter --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"present=2"* && "$output" == *"fetched=1 "* ]]
  cmp "$RES/starter/nixos/26.05/initrd" "$PUB/starter/nixos/26.05/initrd"
}

@test "a part file of an earlier run is continued, and checked like any file" {
  base starter
  mkdir -p "$RES/starter/nixos/26.05"
  head -c 10 "$PUB/starter/nixos/26.05/initrd" > "$RES/starter/nixos/26.05/.initrd.ips-part"
  run res --set starter --apply
  [ "$status" -eq 0 ]
  cmp "$RES/starter/nixos/26.05/initrd" "$PUB/starter/nixos/26.05/initrd"
  grep -q -- "-C - " "$TEST_DIR/curl.log"
  [ ! -e "$RES/starter/nixos/26.05/.initrd.ips-part" ]
  # a part file longer than the file is not continued
  rm -f "$RES/starter/nixos/26.05/initrd"
  head -c 500 /dev/zero > "$RES/starter/nixos/26.05/.initrd.ips-part"
  run res --set starter --apply
  [ "$status" -eq 0 ]
  cmp "$RES/starter/nixos/26.05/initrd" "$PUB/starter/nixos/26.05/initrd"
}

@test "a file that is not what the manifest says is not kept: the run fails, the part is removed, a second run after the fix completes" {
  base starter
  cp "$PUB/starter/nixos/26.05/bzImage" "$TEST_DIR/bzImage.good"
  printf 'XXXXXXXXXXXXXXXXXXXXXXXXXXXX\n' > "$PUB/starter/nixos/26.05/bzImage"
  run res --set starter --apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"IPS-RESOURCES"*"state=failed"* ]]
  [[ "$output" == *"has sha256"* || "$output" == *"manifest says"* ]]
  [ ! -e "$RES/starter/nixos/26.05/bzImage" ]
  [ -z "$(find "$STATE" -name '*.ips-part')" ]
  cp "$TEST_DIR/bzImage.good" "$PUB/starter/nixos/26.05/bzImage"
  run res --set starter --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"state=complete"* ]]
}

@test "refused: not enough room, naming the free space and the need, on a dry run too; nothing to fetch needs none" {
  base
  echo 10485760 > "$TEST_DIR/avail"
  refused "the state volume has 10 MiB free and the sets need 64 MiB (core 0 MiB, starter 0 MiB, and a margin of 64 MiB): nothing was fetched" res --set core --set starter
  refused "the state volume has 10 MiB free" res --set core --set starter --apply
  [ ! -e "$RES" ]
  rm -f "$TEST_DIR/avail"
  res --set core --set starter --apply > /dev/null
  echo 10485760 > "$TEST_DIR/avail"
  run res --set core --set starter --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"fetched=0 "* ]]
}

@test "files of a set that left its manifest are listed, kept without --prune, removed with it; a path another set holds stays" {
  base
  res --set core --set starter --apply > /dev/null
  # starter no longer has the run tool and the initrd; the initrd is also in a set 'extra', which is not asked for
  {
    fline starter starter/nixos/26.05/bzImage
  } > "$TEST_DIR/lines2"
  mkdir -p "$RES/.ips-resources"
  printf 'F\tstarter/nixos/26.05/initrd\t1\n' > "$RES/.ips-resources/extra.want"
  man "$TEST_DIR/lines2"
  run res --set starter
  [ "$status" -eq 0 ]
  [[ "$output" == *"stale: starter/nixos/26.05/run (no longer in its set; kept, --prune removes it)"* ]]
  [[ "$output" != *"stale: starter/nixos/26.05/initrd"* ]]
  [[ "$output" == *"stale=1 dry-run"* ]]
  [ -f "$RES/starter/nixos/26.05/run" ]
  run res --set starter --prune
  [[ "$output" == *"prune: starter/nixos/26.05/run"* ]]
  [ -f "$RES/starter/nixos/26.05/run" ]
  run res --set starter --apply
  [ "$status" -eq 0 ]
  [ -f "$RES/starter/nixos/26.05/run" ]
  grep -q "$(printf 'X\tstarter/nixos/26.05/run')" "$RES/.ips-resources/starter.want"
  run res --set starter --prune --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"pruned=1 "* ]]
  [ ! -e "$RES/starter/nixos/26.05/run" ]
  [ -f "$RES/starter/nixos/26.05/initrd" ]
  [ -f "$RES/starter/nixos/26.05/bzImage" ]
  # core was not asked for and is untouched
  [ -L "$RES/packages/ctrl-exec/ctrl-exec-latest.tar.gz" ]
  # a second prune finds nothing
  run res --set starter --prune
  [[ "$output" == *"stale=0 dry-run"* ]]
}

@test "a directory with nothing left in it goes with the last file pruned" {
  base starter
  res --set starter --apply > /dev/null
  fline starter nixos/latest > "$TEST_DIR/lines2"
  man "$TEST_DIR/lines2"
  res --set starter --prune --apply > /dev/null
  [ ! -e "$RES/starter" ]
  [ -f "$RES/nixos/latest" ]
}

@test "refused: a manifest that is not the one the call names, a line that is not valid, a set not asked for, a link that leaves hps-resources" {
  base
  fake=$(printf 'b%.0s' {1..64})
  cp "$PUB/packages/ips-resources/manifest-$M_SHA.tsv" "$PUB/packages/ips-resources/manifest-$fake.tsv"
  refused "the manifest has sha256 $M_SHA and the call says $fake" bash "$R" --base-url "file://$PUB" --manifest-url "file://$PUB/packages/ips-resources/manifest-$fake.tsv" --manifest-sha256 "$fake" --manifest-size "$M_SIZE" --set core --apply
  refused "the manifest is" bash "$R" --base-url "file://$PUB" --manifest-url "file://$PUB/packages/ips-resources/manifest-$M_SHA.tsv" --manifest-sha256 "$M_SHA" --manifest-size 7 --set core
  refused "has a line of set 'starter', which was not asked for" res --set core
  refused "the manifest holds no set 'images'" res --set core --set starter --set images
  printf 'F\tcore\tpackages/x\t5\tnot-a-sha\t0644\n' > "$TEST_DIR/lines2"
  man "$TEST_DIR/lines2"
  refused "a size, sha256 or mode that is not one" res --set core
  printf 'F\tcore\t../x\t5\t%s\t0644\n' "$(printf 'a%.0s' {1..64})" > "$TEST_DIR/lines2"
  man "$TEST_DIR/lines2"
  refused "a path that is not plain names" res --set core
  printf 'L\tcore\tpackages/x/latest\t../../../etc/passwd\n' > "$TEST_DIR/lines2"
  man "$TEST_DIR/lines2"
  refused "a link (packages/x/latest) whose target leaves hps-resources" res --set core
  printf 'L\tcore\tpackages/x/latest\t/etc/passwd\n' > "$TEST_DIR/lines2"
  man "$TEST_DIR/lines2"
  refused "whose target leaves hps-resources or is not plain names" res --set core
  printf 'Q\tcore\tpackages/x\n' > "$TEST_DIR/lines2"
  man "$TEST_DIR/lines2"
  refused "a line of kind 'Q'" res --set core
}

@test "with no srv (a warm host that never served) the resources go to resources.warm and no srv is made" {
  base
  rmdir "$STATE/srv"
  run res --set core --set starter --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"the resources go to $STATE/resources.warm"* ]]
  [ ! -e "$STATE/srv" ]
  cmp "$STATE/resources.warm/starter/nixos/26.05/initrd" "$PUB/starter/nixos/26.05/initrd"
  [ -e "$STATE/resources.warm/.ips-resources/complete" ]
}

@test "refused: a base URL that is not http, a manifest URL that is not the boot server's, the state volume not mounted" {
  base
  refused "--base-url is http://<boot server>" bash "$R" --base-url ftp://x --manifest-url "file://$PUB/packages/ips-resources/manifest-$M_SHA.tsv" --manifest-sha256 "$M_SHA" --manifest-size "$M_SIZE" --set core
  refused "--manifest-url is <base url>/packages/ips-resources/manifest-<its sha256>.tsv" bash "$R" --base-url "file://$PUB" --manifest-url "file://$PUB/other.tsv" --manifest-sha256 "$M_SHA" --manifest-size "$M_SIZE" --set core
  refused "a set name is lower case" res --set Core
  HPS_IPSCMD_STATE_MOUNTED=0 refused "the state volume is not mounted" res --set core
}

@test "usage: the call needs every argument and a set; an unknown option is refused" {
  run bash "$R" --set core
  [ "$status" -eq 2 ]
  run bash "$R" --bogus
  [ "$status" -eq 2 ]
}

@test "the container may run: no unit is asked about, a unit that reports active changes nothing" {
  base core
  printf '#!/bin/bash\necho active\n' > "$TEST_DIR/bin/systemctl"
  chmod +x "$TEST_DIR/bin/systemctl"
  run res --set core --apply
  [ "$status" -eq 0 ]
  ! grep -q systemctl "$R"
}

@test "disk-show reports each set complete, partial or absent, with its size, and hashes nothing" {
  base
  export HPS_DISKSHOW_NO_ROOT_CHECK=1 HPS_DISKSHOW_PERSIST="$TEST_DIR/persist" HPS_DISKSHOW_STATE="$STATE" HPS_DISKSHOW_MNT="$TEST_DIR/dsmnt"
  export HPS_DISKSHOW_CMDLINE="$TEST_DIR/cmdline" HPS_DISKSHOW_EFI_DIR="$TEST_DIR/noefi" HPS_DISKSHOW_MDSTAT="$TEST_DIR/mdstat"
  : > "$TEST_DIR/cmdline"
  : > "$TEST_DIR/mdstat"
  printf '#!/bin/bash\ncase $1 in -q) [[ $2 == "%s" || $2 == "%s" ]] ;; *) exit 1 ;; esac\n' "$TEST_DIR/persist" "$STATE" > "$TEST_DIR/bin/mountpoint"
  printf '#!/bin/bash\nexit 0\n' > "$TEST_DIR/bin/lsblk"
  chmod +x "$TEST_DIR/bin/mountpoint" "$TEST_DIR/bin/lsblk"
  run bash "$DS"
  [[ "$output" == *"resources: none (no srv/hps-resources"* ]]
  res --set core --set starter --apply > /dev/null
  run bash "$DS"
  [ "$status" -eq 0 ]
  [[ "$output" == *"resources core: complete, 1 files, 0 MiB"* ]]
  [[ "$output" == *"resources starter: complete, 3 files, 0 MiB"* ]]
  [[ "$output" == *"resources bootstrap: absent"* ]]
  [[ "$output" == *"resources nixos-pins: absent"* ]]
  [[ "$output" == *"resources images: absent"* ]]
  [[ "$output" == *"resources nix-cache: absent"* ]]
  [[ "$output" == *"resources ips-image: absent"* ]]
  rm -f "$RES/starter/nixos/26.05/initrd"
  run bash "$DS"
  [[ "$output" == *"resources starter: partial, 2 of 3 files, 0 of 0 MiB"* ]]
  rm -f "$RES/starter/nixos/26.05/bzImage" "$RES/starter/nixos/26.05/run"
  run bash "$DS"
  [[ "$output" == *"resources starter: absent (3 files, 0 MiB wanted)"* ]]
  # a file of the right name and the wrong size is not counted
  res --set core --set starter --apply > /dev/null
  printf 'x' > "$RES/starter/nixos/26.05/run"
  run bash "$DS"
  [[ "$output" == *"resources starter: partial, 2 of 3 files"* ]]
}
