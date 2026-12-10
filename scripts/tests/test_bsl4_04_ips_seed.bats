#!/usr/bin/env bats
#
# Step 13 (the bootstrap layer): the container's directories on the state volume. bootstrap/scripts/bootstrap-ips-seed makes srv
# (hps-config, ctrl-exec) from replica/current and hps-system from the published tarball; hps-ips-launch accepts the result; disk-show
# reports it. The replica is a FIXTURE (a few files), never a real one: the real one holds the dispatcher's key material.

load bsl2_helpers

setup() {
  bsl2_setup
  S="$ROOT/bootstrap/scripts/bootstrap-ips-seed"
  LAUNCH="$ROOT/node-manager/nixos-26/boot/hps-ips-launch.sh"
  DS="$ROOT/bootstrap/scripts/disk-show"
  STATE="$TEST_DIR/state"
  PUB="$TEST_DIR/pub/packages/cnh"
  mkdir -p "$STATE/replica/gen-40/hps-config/clusters/c1" "$STATE/replica/gen-40/ctrl-exec/conf" "$STATE/replica/gen-40/ctrl-exec/state" "$PUB" "$TEST_DIR/tree/scripts"
  printf '40\n' > "$STATE/replica/gen-40/hps-config/GENERATION"
  printf 'fixture\n' > "$STATE/replica/gen-40/hps-config/clusters/c1/note"
  printf 'conf fixture\n' > "$STATE/replica/gen-40/ctrl-exec/conf/dispatcher.conf"
  printf 'MANIFEST fixture\n' > "$STATE/replica/gen-40/MANIFEST"
  ln -s gen-40 "$STATE/replica/current"
  printf '#!/bin/sh\n' > "$TEST_DIR/tree/scripts/run-hps.sh"
  chmod +x "$TEST_DIR/tree/scripts/run-hps.sh"
  printf 'lib\n' > "$TEST_DIR/tree/README"
  tar -czf "$PUB/hps-system-0123456789abcdef.tar.gz" -C "$TEST_DIR/tree" .
  SHA=$(sha256sum "$PUB/hps-system-0123456789abcdef.tar.gz" | cut -d' ' -f1)
  SIZE=$(stat -c %s "$PUB/hps-system-0123456789abcdef.tar.gz")
  URL="file://$PUB/hps-system-0123456789abcdef.tar.gz"
  printf '%s\n' 'STATE_DEVICE=/dev/md/hps-state' 'IPS_ADDRESS=192.0.2.5' 'HOST_ADDRESS=192.0.2.10/24' 'BOOT_BRIDGE=br-prov' \
    'IPS_IMAGE=hps-ips:1' 'IPS_IMAGE_ARCHIVE=/hps-persist/ips-image/x.tar' > "$TEST_DIR/persist/bootstrap.conf"
  cat > "$TEST_DIR/bin/systemctl" << 'EOF'
#!/bin/bash
[[ $1 == is-active && -e $TEST_DIR/running ]]
EOF
  cat > "$TEST_DIR/bin/hps-state" << 'EOF'
#!/bin/bash
echo "hps-state $*" >> "$TEST_DIR/calls"
[[ -n ${SHIM_VERIFY_RC:-} ]] && { echo "hps-state: does not verify: a file differs" >&2; exit "$SHIM_VERIFY_RC"; }
echo "ok: whole"
EOF
  cat > "$TEST_DIR/bin/df" << 'EOF'
#!/bin/bash
echo "Avail"
if [[ -f $TEST_DIR/avail ]]; then cat "$TEST_DIR/avail"; else echo 1073741824; fi
EOF
  chmod +x "$TEST_DIR/bin/systemctl" "$TEST_DIR/bin/hps-state" "$TEST_DIR/bin/df"
  export HPS_IPSCMD_NO_ROOT_CHECK=1 HPS_IPSCMD_ALLOW_FILE_URL=1 HPS_IPSCMD_SYSTEMCTL="$TEST_DIR/bin/systemctl"
  export HPS_IPSCMD_STATE="$TEST_DIR/bin/hps-state" HPS_IPSCMD_STATE_MOUNTED=1 HPS_IPS_DIR="$STATE"
  : > "$TEST_DIR/calls"
}

teardown() { bsl2_teardown; }

snap() { (cd "$TEST_DIR" && find state persist -not -type d -exec sha256sum {} + 2> /dev/null | sort -k2; find state -type l -printf '%p -> %l\n' | sort); }
seed() { bash "$S" --from-replica --ips-generation "${GEN:-40}" "$@"; }
seedsys() { seed --system-url "$URL" --system-sha256 "$SHA" --system-size "$SIZE" "$@"; }

refused() { # expected-text args...
  local want=$1 before after
  shift
  before=$(snap)
  run "$@"
  after=$(snap)
  [ "$status" -eq 3 ]
  [[ "$output" == *"refused: "*"$want"* ]]
  [ "$before" == "$after" ]
  [ ! -e "$STATE/srv.new" ] && [ ! -e "$STATE/hps-system.new" ] && [ ! -e "$STATE/.ips-seed" ]
}

@test "a dry run reads, checks and writes nothing" {
  before=$(snap)
  run seedsys
  [ "$status" -eq 0 ]
  [[ "$output" == *"IPS-SEED replica=40 boot-server=40 behind=0 srv=new system=${SHA:0:16} dry-run"* ]]
  [[ "$output" == *"DRY-RUN nothing was changed"* ]]
  [ "$before" == "$(snap)" ]
  [ ! -e "$STATE/srv" ]
  grep -q "hps-state verify --root $STATE replica/current" "$TEST_DIR/calls"
}

@test "--apply makes srv and hps-system, the layout hps-ips-launch accepts, and records the generation" {
  # the launcher refuses before the seed
  mkdir -p "$TEST_DIR/root/var/lib/hps-ips" "$TEST_DIR/pbin"
  printf 'IMAGE=hps-ips:1\nIFACE=br-prov\nADDRESS=192.0.2.5/24\n' > "$TEST_DIR/root/var/lib/hps-ips/ips.env"
  printf '#!/bin/bash\necho "ip $*" >> "$TEST_DIR/calls"\n' > "$TEST_DIR/bin/ip"
  printf '#!/bin/bash\nexit 1\n' > "$TEST_DIR/bin/iptables"
  printf '#!/bin/bash\necho "podman $*" >> "$TEST_DIR/calls"\n' > "$TEST_DIR/bin/podman"
  chmod +x "$TEST_DIR/bin/ip" "$TEST_DIR/bin/iptables" "$TEST_DIR/bin/podman"
  HPS_CNH_ROOT="$TEST_DIR/root" run bash "$LAUNCH" start
  [ "$status" -eq 3 ]
  [[ "$output" == *"no $TEST_DIR/root/var/lib/hps-ips/srv"* ]]
  run seedsys --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"IPS-SEED done"* ]]
  [ "$(cat "$STATE/srv/hps-config/GENERATION")" == 40 ]
  [ "$(cat "$STATE/srv/hps-config/clusters/c1/note")" == fixture ]
  [ "$(cat "$STATE/srv/ctrl-exec/conf/dispatcher.conf")" == "conf fixture" ]
  [ -d "$STATE/srv/ctrl-exec/state" ]
  [ ! -e "$STATE/srv/MANIFEST" ]
  [ -x "$STATE/hps-system/scripts/run-hps.sh" ]
  [ "$(cat "$STATE/hps-system/.hps-cnh-tarball-sha256")" == "$SHA" ]
  [ "$(sed -n 's/^generation=//p' "$STATE/ips-seed.meta")" == 40 ]
  [ "$(sed -n 's/^hps_system_sha256=//p' "$STATE/ips-seed.meta")" == "$SHA" ]
  [ ! -e "$STATE/srv.new" ] && [ ! -e "$STATE/hps-system.new" ] && [ ! -e "$STATE/.ips-seed" ]
  # the replica itself is untouched
  [ "$(cat "$STATE/replica/gen-40/hps-config/GENERATION")" == 40 ]
  # the launcher now accepts it: the two directories are the container's /srv and /srv/hps-system
  rm -rf "$TEST_DIR/root/var/lib/hps-ips"
  mkdir -p "$TEST_DIR/root/var/lib"
  ln -s "$STATE" "$TEST_DIR/root/var/lib/hps-ips"
  printf 'IMAGE=hps-ips:1\nIFACE=br-prov\nADDRESS=192.0.2.5/24\n' > "$STATE/ips.env"
  HPS_CNH_ROOT="$TEST_DIR/root" run bash "$LAUNCH" start
  [ "$status" -eq 0 ]
  grep -q "podman run --name hps-ips .*--volume $TEST_DIR/root/var/lib/hps-ips/srv:/srv --volume $TEST_DIR/root/var/lib/hps-ips/hps-system:/srv/hps-system" "$TEST_DIR/calls"
}

@test "a second seed keeps the previous srv and hps-system as .prev, one generation" {
  seedsys --apply > /dev/null
  printf 'local change\n' > "$STATE/srv/hps-config/clusters/c1/note"
  mkdir -p "$STATE/replica/gen-41/hps-config/clusters/c1" "$STATE/replica/gen-41/ctrl-exec"
  printf '41\n' > "$STATE/replica/gen-41/hps-config/GENERATION"
  ln -sfn gen-41 "$STATE/replica/current"
  GEN=41 run seedsys --apply
  [ "$status" -eq 0 ]
  [ "$(cat "$STATE/srv/hps-config/GENERATION")" == 41 ]
  [ "$(cat "$STATE/srv.prev/hps-config/GENERATION")" == 40 ]
  [ "$(cat "$STATE/srv.prev/hps-config/clusters/c1/note")" == "local change" ]
  [ -x "$STATE/hps-system.prev/scripts/run-hps.sh" ]
  [ "$(sed -n 's/^generation=//p' "$STATE/ips-seed.meta")" == 41 ]
  # a third one drops the oldest
  mkdir -p "$STATE/replica/gen-42/hps-config" "$STATE/replica/gen-42/ctrl-exec"
  printf '42\n' > "$STATE/replica/gen-42/hps-config/GENERATION"
  ln -sfn gen-42 "$STATE/replica/current"
  GEN=42 run seed --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"hps-system is not seeded"* ]]
  [ "$(cat "$STATE/srv.prev/hps-config/GENERATION")" == 41 ]
  [ -x "$STATE/hps-system/scripts/run-hps.sh" ]
  [ "$(sed -n 's/^hps_system_sha256=//p' "$STATE/ips-seed.meta")" == "$SHA" ]
}

@test "without a tarball only srv is seeded, and the line says hps-system is not" {
  run seed --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"hps-system is not seeded: no tarball with a sha256 was given"* ]]
  [[ "$output" == *"system=kept"* ]]
  [ -d "$STATE/srv/hps-config" ]
  [ ! -e "$STATE/hps-system" ]
}

@test "refused: the container is running" {
  touch "$TEST_DIR/running"
  refused "hps-ips.service is running" seedsys --apply
}

@test "refused: no replica, and a replica that does not verify" {
  rm -f "$STATE/replica/current"
  refused "no replica on this host" seedsys --apply
  ln -s gen-40 "$STATE/replica/current"
  SHIM_VERIFY_RC=1 refused "does not verify against its MANIFEST" seedsys --apply
}

@test "refused: a stale replica, with both generations and the gap named; --max-behind moves the line" {
  GEN=46 refused "the replica is generation 40 and the boot server is at 46: 6 generations behind, more than --max-behind 5" seedsys --apply
  GEN=45 run seedsys
  [ "$status" -eq 0 ]
  [[ "$output" == *"behind=5"* ]]
  GEN=41 refused "1 generations behind, more than --max-behind 0" seedsys --max-behind 0 --apply
  GEN=40 run seedsys --max-behind 0
  [ "$status" -eq 0 ]
}

@test "refused: the state volume is not mounted, too little room, a tarball that does not match, a path out of the tree, no run-hps.sh" {
  HPS_IPSCMD_STATE_MOUNTED=0 refused "the state volume is not mounted" seedsys --apply
  echo 20000000 > "$TEST_DIR/avail"
  refused "the state volume has 19 MiB free and the seed needs" seedsys --apply
  rm -f "$TEST_DIR/avail"
  refused "the tarball has sha256" bash "$S" --from-replica --ips-generation 40 --system-url "$URL" --system-sha256 "$(printf 'b%.0s' {1..64})" --system-size "$SIZE" --apply
  refused "--system-url is http://<boot server>/packages/cnh/hps-system-<16 hex>.tar.gz" \
    bash "$S" --from-replica --ips-generation 40 --system-url "http://192.0.2.5/x.tar.gz" --system-sha256 "$SHA" --system-size "$SIZE" --apply
  # a tarball that climbs out of the tree
  mkdir -p "$TEST_DIR/evil/a"
  printf 'x\n' > "$TEST_DIR/evil/f"
  tar -czf "$PUB/hps-system-aaaaaaaaaaaaaaaa.tar.gz" -C "$TEST_DIR/evil/a" --transform 's|^|../|' ../f 2> /dev/null || true
  esha=$(sha256sum "$PUB/hps-system-aaaaaaaaaaaaaaaa.tar.gz" | cut -d' ' -f1)
  refused "holds a path that is absolute or climbs out of the tree" \
    bash "$S" --from-replica --ips-generation 40 --system-url "file://$PUB/hps-system-aaaaaaaaaaaaaaaa.tar.gz" --system-sha256 "$esha" --system-size 100 --apply
  # a tree with no entrypoint
  printf 'x\n' > "$TEST_DIR/evil/g"
  tar -czf "$PUB/hps-system-bbbbbbbbbbbbbbbb.tar.gz" -C "$TEST_DIR/evil" g
  bsha=$(sha256sum "$PUB/hps-system-bbbbbbbbbbbbbbbb.tar.gz" | cut -d' ' -f1)
  refused "holds no executable scripts/run-hps.sh" \
    bash "$S" --from-replica --ips-generation 40 --system-url "file://$PUB/hps-system-bbbbbbbbbbbbbbbb.tar.gz" --system-sha256 "$bsha" --system-size 100 --apply
}

@test "a refusal after a good seed leaves the seeded srv and hps-system as they were" {
  seedsys --apply > /dev/null
  before=$(snap)
  touch "$TEST_DIR/running"
  run seedsys --apply
  [ "$status" -eq 3 ]
  [ "$before" == "$(snap)" ]
  [ ! -e "$STATE/srv.prev" ]
}

@test "a second seed keeps srv/hps-resources: moved into the new srv, never copied; srv.prev has none" {
  seedsys --apply > /dev/null
  mkdir -p "$STATE/srv/hps-resources/packages/ctrl-exec"
  printf 'tarball\n' > "$STATE/srv/hps-resources/packages/ctrl-exec/ctrl-exec-0.14.9.tar.gz"
  ln -s ctrl-exec-0.14.9.tar.gz "$STATE/srv/hps-resources/packages/ctrl-exec/ctrl-exec-latest.tar.gz"
  mkdir -p "$STATE/srv/hps-resources/.ips-resources"
  printf 'F\tpackages/ctrl-exec/ctrl-exec-0.14.9.tar.gz\t8\n' > "$STATE/srv/hps-resources/.ips-resources/core.want"
  ino=$(stat -c %i "$STATE/srv/hps-resources/packages/ctrl-exec/ctrl-exec-0.14.9.tar.gz")
  mkdir -p "$STATE/replica/gen-41/hps-config/clusters/c1" "$STATE/replica/gen-41/ctrl-exec"
  printf '41\n' > "$STATE/replica/gen-41/hps-config/GENERATION"
  ln -sfn gen-41 "$STATE/replica/current"
  GEN=41 run seedsys
  [ "$status" -eq 0 ]
  [[ "$output" == *"srv/hps-resources there is moved into the new srv (renamed, never copied): srv.prev then has none"* ]]
  [ -d "$STATE/srv/hps-resources" ] && [ "$(stat -c %i "$STATE/srv/hps-resources/packages/ctrl-exec/ctrl-exec-0.14.9.tar.gz")" == "$ino" ]
  GEN=41 run seedsys --apply
  [ "$status" -eq 0 ]
  [ "$(cat "$STATE/srv/hps-config/GENERATION")" == 41 ]
  [ "$(cat "$STATE/srv/hps-resources/packages/ctrl-exec/ctrl-exec-0.14.9.tar.gz")" == tarball ]
  [ "$(stat -c %i "$STATE/srv/hps-resources/packages/ctrl-exec/ctrl-exec-0.14.9.tar.gz")" == "$ino" ]
  [ "$(readlink "$STATE/srv/hps-resources/packages/ctrl-exec/ctrl-exec-latest.tar.gz")" == ctrl-exec-0.14.9.tar.gz ]
  [ -f "$STATE/srv/hps-resources/.ips-resources/core.want" ]
  [ ! -e "$STATE/srv.prev/hps-resources" ]
  [ "$(cat "$STATE/srv.prev/hps-config/GENERATION")" == 40 ]
  [ "$(find "$STATE" -name 'ctrl-exec-0.14.9.tar.gz' | wc -l)" -eq 1 ]
  # a srv with no resources is replaced as before
  rm -rf "$STATE/srv/hps-resources"
  GEN=41 run seedsys --apply
  [ "$status" -eq 0 ]
  [ ! -e "$STATE/srv/hps-resources" ] && [ ! -e "$STATE/srv.prev/hps-resources" ]
}

# --takeover (docs/adr/0013-the-boot-server-floats.md): as --from-replica with no generation floor; every other refusal stays
@test "--takeover: a dry run needs no --ips-generation and no --max-behind, and says no generation was asked" {
  before=$(snap)
  run bash "$S" --takeover
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"a takeover: the active boot server is not asked, no generation floor"* ]]
  [[ "$output" == *"IPS-SEED replica=40 boot-server=- behind=- srv=new system=kept dry-run"* ]]
  [ "$before" == "$(snap)" ]
  grep -q "hps-state verify --root $STATE replica/current" "$TEST_DIR/calls"
}

@test "--takeover --apply makes srv from a replica far behind any generation, and records it" {
  mkdir -p "$STATE/replica/gen-3/hps-config" "$STATE/replica/gen-3/ctrl-exec"
  printf '3\n' > "$STATE/replica/gen-3/hps-config/GENERATION"
  ln -sfn gen-3 "$STATE/replica/current"
  run bash "$S" --from-replica --ips-generation 900 --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"more than --max-behind"* ]]
  [ ! -e "$STATE/srv" ]
  run bash "$S" --takeover --apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"IPS-SEED replica=3 boot-server=- behind=- srv=new system=kept"* ]]
  [ "$(cat "$STATE/srv/hps-config/GENERATION")" == 3 ]
  [ -d "$STATE/srv/ctrl-exec" ]
  [ "$(sed -n 's/^generation=//p' "$STATE/ips-seed.meta")" == 3 ]
}

@test "--takeover keeps every other refusal: a running unit, no replica, a replica that does not verify, no room" {
  touch "$TEST_DIR/running"
  refused "hps-ips.service is running" bash "$S" --takeover --apply
  rm -f "$TEST_DIR/running"
  SHIM_VERIFY_RC=1 refused "does not verify" bash "$S" --takeover --apply
  echo 1000 > "$TEST_DIR/avail"
  refused "the state volume has" bash "$S" --takeover --apply
  rm -f "$TEST_DIR/avail"
  rm -f "$STATE/replica/current"
  refused "no replica on this host" bash "$S" --takeover --apply
}

@test "--takeover goes with no --ips-generation, no --max-behind, no --new-cluster and no --code" {
  run bash "$S" --takeover --ips-generation 40
  [ "$status" -eq 2 ]
  run bash "$S" --takeover --max-behind 3
  [ "$status" -eq 2 ]
  run bash "$S" --takeover --new-cluster x
  [ "$status" -eq 2 ]
  run bash "$S" --takeover --code --system-url "$URL" --system-sha256 "$SHA" --system-size "$SIZE"
  [ "$status" -eq 2 ]
}

@test "usage: --from-replica and --ips-generation are needed" {
  run bash "$S" --ips-generation 40
  [ "$status" -eq 2 ]
  run bash "$S" --from-replica
  [ "$status" -eq 2 ]
}

@test "disk-show reports the ips section: image keys, archive, bridge, address, directories and the generation seeded from" {
  export HPS_DISKSHOW_NO_ROOT_CHECK=1 HPS_DISKSHOW_PERSIST="$TEST_DIR/persist" HPS_DISKSHOW_STATE="$STATE" HPS_DISKSHOW_MNT="$TEST_DIR/dsmnt"
  export HPS_DISKSHOW_CMDLINE="$TEST_DIR/cmdline" HPS_DISKSHOW_EFI_DIR="$TEST_DIR/noefi" HPS_DISKSHOW_MDSTAT="$TEST_DIR/mdstat"
  : > "$TEST_DIR/cmdline"
  : > "$TEST_DIR/mdstat"
  printf '#!/bin/bash\ncase $1 in -q) [[ $2 == "%s" || $2 == "%s" ]] ;; *) exit 1 ;; esac\n' "$TEST_DIR/persist" "$STATE" > "$TEST_DIR/bin/mountpoint"
  printf '#!/bin/bash\nexit 0\n' > "$TEST_DIR/bin/lsblk"
  chmod +x "$TEST_DIR/bin/mountpoint" "$TEST_DIR/bin/lsblk"
  mkdir -p "$TEST_DIR/persist/ips-image"
  printf 'archive\n' > "$TEST_DIR/persist/ips-image/hps-container-abc123.tar"
  printf '%s\n' 'IPS_ADDRESS=192.0.2.5' 'HOST_ADDRESS=192.0.2.10/24' 'BOOT_BRIDGE=br-prov' 'IPS_BRIDGE=br-ips' 'IPS_CONTAINER_ADDRESS=10.9.0.5/24' 'IPS_IMAGE_SHA256=abc' 'IPS_IMAGE=hps-ips:1' 'IPS_IMAGE_ARCHIVE=/hps-persist/ips-image/hps-container-abc123.tar' \
    > "$TEST_DIR/persist/bootstrap.conf"
  run bash "$DS"
  [ "$status" -eq 0 ]
  [[ "$output" == *"== ips =="* ]]
  [[ "$output" == *"IPS_IMAGE: hps-ips:1"* ]]
  [[ "$output" == *"IPS_IMAGE_ARCHIVE: /hps-persist/ips-image/hps-container-abc123.tar"* ]]
  [[ "$output" == *"IPS_IMAGE_SHA256: abc"* ]]
  [[ "$output" == *"archive: on hps-persist, 8 bytes"* ]]
  [[ "$output" == *"IPS_BRIDGE: br-ips"* ]]
  [[ "$output" == *"IPS_CONTAINER_ADDRESS: 10.9.0.5/24"* ]]
  [[ "$output" == *"srv: none"* ]]
  [[ "$output" == *"seed: no record"* ]]
  seedsys --apply > /dev/null
  run bash "$DS"
  [[ "$output" == *"state volume: mounted at $STATE"* ]]
  [[ "$output" == *"srv: present"* ]]
  [[ "$output" == *"hps-system: present"* ]]
  [[ "$output" == *"seed generation: 40"* ]]
  [[ "$output" == *"seed boot_server_generation: 40"* ]]
  rm -f "$TEST_DIR/persist/ips-image/hps-container-abc123.tar"
  run bash "$DS"
  [[ "$output" == *"archive: NOT on hps-persist"* ]]
  # the section reads no key: nothing of the state volume but names and the seed record is in the output
  [[ "$output" != *"conf fixture"* ]]
}

@test "disk-show on a bootstrap.conf with no ips keys says the defaults" {
  export HPS_DISKSHOW_NO_ROOT_CHECK=1 HPS_DISKSHOW_PERSIST="$TEST_DIR/persist" HPS_DISKSHOW_STATE="$STATE" HPS_DISKSHOW_MNT="$TEST_DIR/dsmnt"
  export HPS_DISKSHOW_CMDLINE="$TEST_DIR/cmdline" HPS_DISKSHOW_EFI_DIR="$TEST_DIR/noefi" HPS_DISKSHOW_MDSTAT="$TEST_DIR/mdstat"
  : > "$TEST_DIR/cmdline"
  : > "$TEST_DIR/mdstat"
  printf '#!/bin/bash\nexit 1\n' > "$TEST_DIR/bin/mountpoint"
  printf '#!/bin/bash\nexit 0\n' > "$TEST_DIR/bin/lsblk"
  chmod +x "$TEST_DIR/bin/mountpoint" "$TEST_DIR/bin/lsblk"
  printf '%s\n' 'IPS_ADDRESS=192.0.2.5' 'HOST_ADDRESS=192.0.2.10/24' 'BOOT_BRIDGE=br-prov' > "$TEST_DIR/persist/bootstrap.conf"
  run bash "$DS"
  [ "$status" -eq 0 ]
  [[ "$output" == *"IPS_IMAGE: none"* ]]
  [[ "$output" == *"archive: none named"* ]]
  [[ "$output" == *"IPS_BRIDGE: br-prov (the boot bridge, the default)"* ]]
  [[ "$output" == *"IPS_CONTAINER_ADDRESS: none (the address of the boot server the layer holds, with the prefix of HOST_ADDRESS, the default)"* ]]
  [[ "$output" == *"state volume: not mounted at $STATE"* ]]
}

@test "a seed leaves the container store (containers/) as it was, new srv or replaced" {
  mkdir -p "$STATE/containers/storage/overlay-images"
  printf 'blob\n' > "$STATE/containers/storage/blob"
  printf '[]\n' > "$STATE/containers/storage/overlay-images/images.json"
  before=$(cd "$STATE" && find containers -exec stat -c '%n %s %Y %F' {} + | sort; sha256sum containers/storage/blob)
  seedsys --apply > /dev/null
  seedsys --apply > /dev/null
  [ "$before" == "$(cd "$STATE" && find containers -exec stat -c '%n %s %Y %F' {} + | sort; sha256sum containers/storage/blob)" ]
  [ ! -e "$STATE/containers.prev" ] && [ ! -e "$STATE/containers.new" ]
}

@test "disk-show reports the container store: present, its size, and whether the image is in it; no podman is run" {
  export HPS_DISKSHOW_NO_ROOT_CHECK=1 HPS_DISKSHOW_PERSIST="$TEST_DIR/persist" HPS_DISKSHOW_STATE="$STATE" HPS_DISKSHOW_MNT="$TEST_DIR/dsmnt"
  export HPS_DISKSHOW_CMDLINE="$TEST_DIR/cmdline" HPS_DISKSHOW_EFI_DIR="$TEST_DIR/noefi" HPS_DISKSHOW_MDSTAT="$TEST_DIR/mdstat"
  : > "$TEST_DIR/cmdline"
  : > "$TEST_DIR/mdstat"
  printf '#!/bin/bash\ncase $1 in -q) [[ $2 == "%s" || $2 == "%s" ]] ;; *) exit 1 ;; esac\n' "$TEST_DIR/persist" "$STATE" > "$TEST_DIR/bin/mountpoint"
  printf '#!/bin/bash\nexit 0\n' > "$TEST_DIR/bin/lsblk"
  printf '#!/bin/bash\necho "podman $*" >> "$TEST_DIR/calls"\n' > "$TEST_DIR/bin/podman"
  chmod +x "$TEST_DIR/bin/mountpoint" "$TEST_DIR/bin/lsblk" "$TEST_DIR/bin/podman"
  run bash "$DS"
  [ "$status" -eq 0 ]
  [[ "$output" == *"container store: none"* ]]
  mkdir -p "$STATE/containers/storage/overlay-images"
  head -c 3145728 /dev/zero > "$STATE/containers/storage/layer"
  printf '[{"id":"abc","names":["localhost/other:2"]}]\n' > "$STATE/containers/storage/overlay-images/images.json"
  run bash "$DS"
  [[ "$output" == *"container store: present at $STATE/containers/storage, 3 MiB"* ]]
  [[ "$output" == *"image in the store: no"* ]]
  printf '[{"id":"abc","names":["localhost/hps-ips:1"]}]\n' > "$STATE/containers/storage/overlay-images/images.json"
  run bash "$DS"
  [[ "$output" == *"image in the store: yes"* ]]
  [[ "$output" != *"abc"* ]]
  [ ! -s "$TEST_DIR/calls" ] || ! grep -q '^podman' "$TEST_DIR/calls"
}

# ---- --code: hps-system alone, with the code the calling boot server runs

# a second tarball: the same tree with one more file, the code of a boot server that has moved on
newcode() {
  mkdir -p "$TEST_DIR/tree2/scripts"
  cp -p "$TEST_DIR/tree/scripts/run-hps.sh" "$TEST_DIR/tree2/scripts/run-hps.sh"
  printf 'lib\n' > "$TEST_DIR/tree2/README"
  printf 'a fix of today\n' > "$TEST_DIR/tree2/FIX"
  tar -czf "$PUB/hps-system-fedcba9876543210.tar.gz" -C "$TEST_DIR/tree2" .
  SHA2=$(sha256sum "$PUB/hps-system-fedcba9876543210.tar.gz" | cut -d' ' -f1)
  SIZE2=$(stat -c %s "$PUB/hps-system-fedcba9876543210.tar.gz")
  URL2="file://$PUB/hps-system-fedcba9876543210.tar.gz"
}
codeonly() { bash "$S" --code --system-url "$URL2" --system-sha256 "$SHA2" --system-size "$SIZE2" "$@"; }

@test "a seed with a tarball records the code id and time beside the seed's own" {
  seedsys --apply > /dev/null
  [ "$(sed -n 's/^code_sha256=//p' "$STATE/ips-seed.meta")" == "$SHA" ]
  [[ "$(sed -n 's/^code_at=//p' "$STATE/ips-seed.meta")" =~ ^20[0-9]{2}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$ ]]
  [ "$(sed -n 's/^hps_system_sha256=//p' "$STATE/ips-seed.meta")" == "$SHA" ]
  [ "$(sed -n 's/^generation=//p' "$STATE/ips-seed.meta")" == 40 ]
}

@test "--code: a dry run writes nothing and names the code id" {
  seedsys --apply > /dev/null
  newcode
  before=$(snap)
  run codeonly
  [ "$status" -eq 0 ]
  [[ "$output" == *"IPS-SEED code=${SHA2:0:16} hps-system=replaced dry-run"* ]]
  [[ "$output" == *"DRY-RUN nothing was changed"* ]]
  [ "$before" == "$(snap)" ]
}

@test "--code --apply replaces hps-system and nothing else; hps-system.prev is kept; the meta keeps the seed's lines" {
  seedsys --apply > /dev/null
  mkdir -p "$STATE/srv/hps-resources/packages"
  printf 'big\n' > "$STATE/srv/hps-resources/packages/f"
  mkdir -p "$STATE/containers/storage"
  printf 's\n' > "$STATE/containers/storage/x"
  srv_before=$(cd "$STATE" && find srv containers replica -not -type d -exec sha256sum {} + | sort -k2)
  seeded=$(sed -n 's/^seeded=//p' "$STATE/ips-seed.meta")
  newcode
  run codeonly --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"IPS-SEED done"* ]]
  [ "$(cat "$STATE/hps-system/FIX")" == "a fix of today" ]
  [ "$(cat "$STATE/hps-system/.hps-cnh-tarball-sha256")" == "$SHA2" ]
  [ -x "$STATE/hps-system/scripts/run-hps.sh" ]
  [ -x "$STATE/hps-system.prev/scripts/run-hps.sh" ]
  [ ! -e "$STATE/hps-system.prev/FIX" ]
  [ "$srv_before" == "$(cd "$STATE" && find srv containers replica -not -type d -exec sha256sum {} + | sort -k2)" ]
  [ ! -e "$STATE/srv.prev" ]
  [ "$(sed -n 's/^code_sha256=//p' "$STATE/ips-seed.meta")" == "$SHA2" ]
  [ "$(sed -n 's/^hps_system_sha256=//p' "$STATE/ips-seed.meta")" == "$SHA2" ]
  [ "$(sed -n 's/^generation=//p' "$STATE/ips-seed.meta")" == 40 ]
  [ "$(sed -n 's/^seeded=//p' "$STATE/ips-seed.meta")" == "$seeded" ]
  [ "$(grep -c '^code_at=' "$STATE/ips-seed.meta")" -eq 1 ]
  [ ! -e "$STATE/hps-system.new" ] && [ ! -e "$STATE/.ips-seed" ]
}

@test "--code works on a host with no srv (a warm host that never served) and makes none" {
  newcode
  run codeonly --apply
  [ "$status" -eq 0 ]
  [ -x "$STATE/hps-system/scripts/run-hps.sh" ]
  [ ! -e "$STATE/srv" ]
  [ -n "$(sed -n 's/^code_sha256=//p' "$STATE/ips-seed.meta")" ]
  rm -rf "$STATE/hps-system" "$STATE/hps-system.prev" "$STATE/ips-seed.meta"
}

@test "--code refusals write nothing: running container, a wrong sha256, no room" {
  newcode
  seedsys --apply > /dev/null
  touch "$TEST_DIR/running"
  refused "hps-ips.service is running" codeonly --apply
  rm -f "$TEST_DIR/running"
  refused "has sha256" bash "$S" --code --system-url "$URL2" --system-sha256 "$SHA" --system-size "$SIZE2" --apply
  echo 1000000 > "$TEST_DIR/avail"
  refused "the state volume has" codeonly --apply
}

@test "--code goes with no other form and needs its tarball (usage, exit 2)" {
  newcode
  run bash "$S" --code --from-replica --ips-generation 40 --system-url "$URL2" --system-sha256 "$SHA2" --system-size "$SIZE2"
  [ "$status" -eq 2 ]
  run bash "$S" --code
  [ "$status" -eq 2 ]
  run bash "$S" --code --new-cluster x1 --system-url "$URL2" --system-sha256 "$SHA2" --system-size "$SIZE2"
  [ "$status" -eq 2 ]
}

@test "disk-show prints the code id and time from the seed record, and the seed's tarball for a record from before --code" {
  export HPS_DISKSHOW_NO_ROOT_CHECK=1 HPS_DISKSHOW_PERSIST="$TEST_DIR/persist" HPS_DISKSHOW_STATE="$STATE" HPS_DISKSHOW_MNT="$TEST_DIR/dsmnt"
  export HPS_DISKSHOW_CMDLINE="$TEST_DIR/cmdline" HPS_DISKSHOW_EFI_DIR="$TEST_DIR/noefi" HPS_DISKSHOW_MDSTAT="$TEST_DIR/mdstat"
  : > "$TEST_DIR/cmdline"
  : > "$TEST_DIR/mdstat"
  printf '#!/bin/bash\ncase $1 in -q) [[ $2 == "%s" || $2 == "%s" ]] ;; *) exit 1 ;; esac\n' "$TEST_DIR/persist" "$STATE" > "$TEST_DIR/bin/mountpoint"
  printf '#!/bin/bash\nexit 0\n' > "$TEST_DIR/bin/lsblk"
  chmod +x "$TEST_DIR/bin/mountpoint" "$TEST_DIR/bin/lsblk"
  seedsys --apply > /dev/null
  run bash "$DS"
  [[ "$output" == *"code: ${SHA:0:16} since 20"* ]]
  newcode
  codeonly --apply > /dev/null
  run bash "$DS"
  [[ "$output" == *"code: ${SHA2:0:16} since 20"* ]]
  printf 'generation=40\nhps_system_sha256=%s\nseeded=2026-12-04T10:00:00Z\n' "$SHA" > "$STATE/ips-seed.meta"
  run bash "$DS"
  [[ "$output" == *"code: ${SHA:0:16} since 2026-12-04T10:00:00Z"* ]]
  rm -f "$STATE/ips-seed.meta"
  run bash "$DS"
  [[ "$output" == *"code: not known"* ]]
}

@test "a replica that is not frozen: the seed says so, and records replica_frozen=no" {
  run seedsys
  [ "$status" -eq 0 ]
  [[ "$output" == *"IPS-SEED replica-frozen=no"* ]]
  [[ "$output" != *"the replica is frozen"* ]]
  run seedsys --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"IPS-SEED replica-frozen=no"* ]]
  grep -q '^replica_frozen=no$' "$STATE/ips-seed.meta"
  [ ! -e "$STATE/srv/hps-config/FREEZE" ]
}

@test "a replica of a frozen boot server: the seed says so, copies FREEZE as it is, and the container starts frozen (thaw is its own step)" {
  printf 'since=1800000000\nby=tester\nreason=cutover\n' > "$STATE/replica/gen-40/hps-config/FREEZE"
  before=$(snap)
  run seedsys
  [ "$status" -eq 0 ]
  [[ "$output" == *"the replica is frozen (hps-config/FREEZE): the container starts frozen"*"until hps-state thaw is run on it"* ]]
  [[ "$output" == *"IPS-SEED replica-frozen=yes"* ]]
  [ "$before" == "$(snap)" ]
  run seedsys --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"IPS-SEED replica-frozen=yes"* ]]
  grep -q '^replica_frozen=yes$' "$STATE/ips-seed.meta"
  [ "$(cat "$STATE/srv/hps-config/FREEZE")" == "$(printf 'since=1800000000\nby=tester\nreason=cutover')" ]
}
