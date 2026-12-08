#!/usr/bin/env bats
#
# Step 13 (the bootstrap layer): the container image archive of a disk host. bootstrap/scripts/bootstrap-ips-image fetches
# hps-container-<id>.tar from the boot server, checks it against the published sha256, refuses without room on hps-persist, writes it
# there and names it in bootstrap.conf; bootstrap-ips-prepare then loads it. The boot server's packages/cnh is a directory read through
# a file:// URL.

load bsl2_helpers

setup() {
  bsl2_setup
  I="$ROOT/bootstrap/scripts/bootstrap-ips-image"
  P="$ROOT/bootstrap/scripts/bootstrap-ips-prepare"
  PUB="$TEST_DIR/pub/packages/cnh"
  mkdir -p "$PUB" "$TEST_DIR/work"
  printf '[{"Config":"c.json","RepoTags":["localhost/hps-container:abc123"],"Layers":[]}]' > "$TEST_DIR/work/manifest.json"
  head -c 5000 /dev/zero | tr '\0' 'q' > "$TEST_DIR/work/layer"
  tar -cf "$PUB/hps-container-abc123.tar" -C "$TEST_DIR/work" manifest.json layer
  SHA=$(sha256sum "$PUB/hps-container-abc123.tar" | cut -d' ' -f1)
  SIZE=$(stat -c %s "$PUB/hps-container-abc123.tar")
  URL="file://$PUB/hps-container-abc123.tar"
  IMG=localhost/hps-container:abc123
  printf '%s\n' 'STATE_DEVICE=/dev/md/hps-state' 'IPS_ADDRESS=192.0.2.5' 'HOST_ADDRESS=192.0.2.10/24' 'BOOT_BRIDGE=br-prov' > "$TEST_DIR/persist/bootstrap.conf"
  cat > "$TEST_DIR/bin/df" << 'EOF'
#!/bin/bash
echo "Avail"
if [[ -f $TEST_DIR/avail ]]; then cat "$TEST_DIR/avail"; else echo 1073741824; fi
EOF
  chmod +x "$TEST_DIR/bin/df"
  export HPS_IPSCMD_NO_ROOT_CHECK=1 HPS_IPSCMD_ALLOW_FILE_URL=1
  cp -p "$TEST_DIR/persist/bootstrap.conf" "$TEST_DIR/conf.orig"
}

teardown() { bsl2_teardown; }

snap() { (cd "$TEST_DIR" && find persist -type f -exec sha256sum {} + | sort -k2); }
img() { bash "$I" --archive-url "$URL" --sha256 "$SHA" --size "$SIZE" --image "$IMG" "$@"; }

refused() { # expected-text args...
  local want=$1 before after
  shift
  before=$(snap)
  run "$@"
  after=$(snap)
  [ "$status" -eq 3 ]
  [[ "$output" == *"refused: "*"$want"* ]]
  [ "$before" == "$after" ]
  [ ! -e "$TEST_DIR/persist/ips-image" ] || [ -z "$(ls -A "$TEST_DIR/persist/ips-image")" ]
}

@test "a dry run writes nothing and says what it would do" {
  before=$(snap)
  run img
  [ "$status" -eq 0 ]
  [[ "$output" == *"IPS-IMAGE image=$IMG archive=/hps-persist/ips-image/hps-container-abc123.tar sha256=$SHA"*"mode=fetch dry-run"* ]]
  [[ "$output" == *"DRY-RUN nothing was changed"* ]]
  [ "$before" == "$(snap)" ]
  [ ! -e "$TEST_DIR/persist/ips-image" ]
}

@test "a dry run closes with the line of its mode: fetched with --apply, or nothing fetched when the archive is there" {
  run img
  [ "$status" -eq 0 ]
  [[ "$output" == *"DRY-RUN nothing was changed (the archive is fetched and checked with --apply)"* ]]
  run img --apply
  [ "$status" -eq 0 ]
  run img
  [ "$status" -eq 0 ]
  [[ "$output" == *"mode=present dry-run"* ]]
  [[ "$output" == *"nothing is fetched"* ]]
  [[ "$output" == *"DRY-RUN nothing was changed (the archive on hps-persist has the published sha256 and is not fetched; bootstrap.conf is written with --apply)"* ]]
  [[ "$output" != *"is fetched and checked with --apply"* ]]
}

@test "--apply writes the archive to hps-persist, checked, and names the three keys; the old conf is kept as .prev" {
  run img --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"IPS-IMAGE done"* ]]
  cmp "$TEST_DIR/persist/ips-image/hps-container-abc123.tar" "$PUB/hps-container-abc123.tar"
  [ -z "$(find "$TEST_DIR/persist" -name '*.part' -o -name '*.new*')" ]
  grep -qx "IPS_IMAGE=$IMG" "$TEST_DIR/persist/bootstrap.conf"
  grep -qx 'IPS_IMAGE_ARCHIVE=/hps-persist/ips-image/hps-container-abc123.tar' "$TEST_DIR/persist/bootstrap.conf"
  grep -qx "IPS_IMAGE_SHA256=$SHA" "$TEST_DIR/persist/bootstrap.conf"
  [ "$(grep -vE '^IPS_IMAGE' "$TEST_DIR/persist/bootstrap.conf")" == "$(cat "$TEST_DIR/conf.orig")" ]
  cmp "$TEST_DIR/persist/bootstrap.conf.prev" "$TEST_DIR/conf.orig"
}

@test "refused: a checksum that is not the published one: nothing kept, bootstrap.conf untouched" {
  refused "has sha256 $SHA, the boot server publishes $(printf 'a%.0s' {1..64})" \
    bash "$I" --archive-url "$URL" --sha256 "$(printf 'a%.0s' {1..64})" --size "$SIZE" --image "$IMG" --apply
  [ -z "$(find "$TEST_DIR/persist" -name 'hps-container*')" ]
}

@test "refused: an archive that does not match its checksum because it changed on the boot server" {
  printf 'tampered' >> "$PUB/hps-container-abc123.tar"
  refused "has sha256" img --apply
}

@test "refused: not enough room on hps-persist, naming the free space, on a dry run too" {
  echo 10485760 > "$TEST_DIR/avail"
  refused "hps-persist has 10 MiB free and the archive needs 16 MiB" img
  echo 5000000 > "$TEST_DIR/avail"
  refused "hps-persist has 4 MiB free and the archive needs 16 MiB" img --apply
}

@test "refused: an archive that holds another image than the one named: nothing kept" {
  refused "holds the image(s) localhost/hps-container:abc123 and not hps-ips:9" \
    bash "$I" --archive-url "$URL" --sha256 "$SHA" --size "$SIZE" --image hps-ips:9 --apply
  [ -z "$(find "$TEST_DIR/persist" -name 'hps-container*')" ]
}

@test "refused: a URL, a checksum, a size or an image that is not one, and no bootstrap.conf" {
  refused "--archive-url is http://<boot server>/packages/cnh/hps-container-<hex>.tar" \
    bash "$I" --archive-url "http://192.0.2.5/packages/cnh/other.tar" --sha256 "$SHA" --size "$SIZE" --image "$IMG" --apply
  refused "--archive-url is http://<boot server>/packages/cnh/hps-container-<hex>.tar" \
    bash "$I" --archive-url "http://192.0.2.5/packages/cnh/../hps-container-ab.tar" --sha256 "$SHA" --size "$SIZE" --image "$IMG" --apply
  refused "--sha256 is 64 hex digits" bash "$I" --archive-url "$URL" --sha256 abc --size "$SIZE" --image "$IMG" --apply
  refused "--size is the archive's size" bash "$I" --archive-url "$URL" --sha256 "$SHA" --size 0 --image "$IMG" --apply
  refused "--image is an image reference" bash "$I" --archive-url "$URL" --sha256 "$SHA" --size "$SIZE" --image "Bad Name" --apply
  rm -f "$TEST_DIR/persist/bootstrap.conf"
  run img --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"holds no deployment"* ]]
}

@test "an archive already on hps-persist with the published sha256 is not fetched again" {
  img --apply > /dev/null
  rm -f "$PUB/hps-container-abc123.tar"
  run img --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"nothing is fetched"* ]]
  [[ "$output" == *"mode=present"* ]]
  grep -qx "IPS_IMAGE=$IMG" "$TEST_DIR/persist/bootstrap.conf"
}

@test "a new archive replaces the one bootstrap.conf named before" {
  img --apply > /dev/null
  printf 'next archive\n' > "$PUB/hps-container-def456.tar"
  sha2=$(sha256sum "$PUB/hps-container-def456.tar" | cut -d' ' -f1)
  run bash "$I" --archive-url "file://$PUB/hps-container-def456.tar" --sha256 "$sha2" --size 13 --image hps-ips:2 --apply
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_DIR/persist/ips-image/hps-container-abc123.tar" ]
  [ -f "$TEST_DIR/persist/ips-image/hps-container-def456.tar" ]
  grep -qx 'IPS_IMAGE_ARCHIVE=/hps-persist/ips-image/hps-container-def456.tar' "$TEST_DIR/persist/bootstrap.conf"
  grep -qx 'IPS_IMAGE=hps-ips:2' "$TEST_DIR/persist/bootstrap.conf"
}

@test "bootstrap-ips-prepare loads the archive the script wrote, by the path in bootstrap.conf" {
  cat > "$TEST_DIR/bin/guard" << 'EOF'
#!/bin/bash
echo "no foreign DHCP server"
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
  img --apply > /dev/null
  HPS_IPS_DIR="$TEST_DIR/ipsdir" HPS_GUARD="$TEST_DIR/bin/guard" HPS_IPSCMD_STATE_MOUNTED=1 HPS_IPS_STORAGE_CONF="$TEST_DIR/ips-storage.conf" HPS_IPS_RUNROOT="$TEST_DIR/ips-run" run bash "$P"
  [ "$status" -eq 0 ]
  grep -q "podman load -i $TEST_DIR/persist/ips-image/hps-container-abc123.tar" "$TEST_DIR/calls"
  grep -qx "IMAGE=$IMG" "$TEST_DIR/ipsdir/ips.env"
}
