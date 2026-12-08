# Shared helpers of the stage 2 tests of the bootstrap layer (scripts/tests/test_bsl2_*.bats): fake boot partitions
# (a directory each, "mounted" by a shim that links the mount point to it), a published image dir, and a grub-editenv.

bsl2_root() { cd "$BATS_TEST_DIRNAME/../.." && pwd; }

bsl2_setup() {
  ROOT="$(bsl2_root)"
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/bsl2.XXXXXX")"
  export TEST_DIR
  mkdir -p "$TEST_DIR/bin" "$TEST_DIR/fs" "$TEST_DIR/dev" "$TEST_DIR/labels" "$TEST_DIR/mnt" "$TEST_DIR/persist"
  export HPS_SLOT_MNT="$TEST_DIR/mnt" HPS_SLOT_ALLOW_FILES=1 HPS_SLOT_NO_ROOT_CHECK=1 HPS_PERSIST="$TEST_DIR/persist"
  export PATH="$TEST_DIR/bin:$PATH"
  cat > "$TEST_DIR/bin/mount" << 'EOF'
#!/bin/bash
# mount DEV MNT: the mount point becomes a link to the directory that stands for the partition
opts=""
if [[ $1 == -o ]]; then opts=$2; shift 2; fi
if [[ $opts == *remount* ]]; then echo "mount -o $opts $*" >> "$TEST_DIR/remounts"; exit 0; fi
dev=$1 mnt=$2
echo "mount $dev $mnt" >> "$TEST_DIR/calls"
[[ $opts == ro,* ]] && echo "$dev" >> "$TEST_DIR/romounts"
[[ -n ${SHIM_MOUNT_FAIL:-} && $dev == *"$SHIM_MOUNT_FAIL"* ]] && exit 32
d="$TEST_DIR/fs/$(basename "$dev")"
mkdir -p "$d"
rmdir "$mnt" 2> /dev/null || rm -f "$mnt"
ln -s "$d" "$mnt"
EOF
  cat > "$TEST_DIR/bin/umount" << 'EOF'
#!/bin/bash
mnt=$1
echo "umount $mnt" >> "$TEST_DIR/calls"
d=$(readlink "$mnt")
if [[ -n ${SHIM_CORRUPT:-} && -n $d && -d $d/slots ]]; then
  for f in "$d"/slots/*.new/rootfs.squashfs; do [[ -f $f ]] && printf 'X' >> "$f"; done
fi
rm -f "$mnt"
mkdir -p "$mnt"
EOF
  cat > "$TEST_DIR/bin/blkid" << 'EOF'
#!/bin/bash
# blkid -s LABEL|UUID -o value -- DEV
what=$2 dev=${@: -1}
f="$TEST_DIR/labels/$(basename "$dev").$what"
[[ -f $f ]] && { cat "$f"; exit 0; }
exit 2
EOF
  cat > "$TEST_DIR/bin/grub-editenv" << 'EOF'
#!/bin/bash
# a model of grub-editenv: FILE create | FILE set k=v... | FILE list
f=$1 verb=$2
shift 2
case $verb in
  create) : > "$f" ;;
  set) for kv in "$@"; do k=${kv%%=*}; v=${kv#*=}; { grep -v "^$k=" "$f" 2> /dev/null || true; } > "$f.t"; printf '%s=%s\n' "$k" "$v" >> "$f.t"; mv "$f.t" "$f"; done ;;
  list) cat "$f" ;;
esac
EOF
  # ss (bootstrap-ips-prepare looks for a listener on port 80): the machine that runs the test is not the host under test, so
  # nothing listens unless a test replaces this shim
  printf '#!/bin/bash\nexit 0\n' > "$TEST_DIR/bin/ss"
  chmod +x "$TEST_DIR"/bin/*
}

bsl2_teardown() { rm -rf "$TEST_DIR"; }

# never <grep args>: fails the test when the pattern is found (a mid-test "! cmd" does not fail it)
never() {
  if grep "$@"; then
    echo "unexpected match: $*" >&2
    return 1
  fi
}

# bsl2_part NAME LABEL UUID: a fake partition "device" (a file) with its label and uuid
bsl2_part() {
  : > "$TEST_DIR/dev/$1"
  printf '%s\n' "$2" > "$TEST_DIR/labels/$1.LABEL"
  printf '%s\n' "$3" > "$TEST_DIR/labels/$1.UUID"
}

# bsl2_image DIR: a published image dir with its manifest
bsl2_image() {
  local d=$1 f
  mkdir -p "$d"
  printf 'kernel\n' > "$d/vmlinuz"
  printf 'initrd-bytes\n' > "$d/initrd"
  head -c 3000 /dev/zero | tr '\0' 's' > "$d/rootfs.squashfs"
  jq -n --arg v "${2:-0123456789ab}" \
    --arg s1 "$(sha256sum < "$d/vmlinuz" | cut -d' ' -f1)" --arg s2 "$(sha256sum < "$d/initrd" | cut -d' ' -f1)" --arg s3 "$(sha256sum < "$d/rootfs.squashfs" | cut -d' ' -f1)" \
    '{schema:"hps-bootstrap/1", version:$v, files:{vmlinuz:{size:7,sha256:$s1}, initrd:{size:13,sha256:$s2}, "rootfs.squashfs":{size:3000,sha256:$s3}}}' > "$d/manifest.json"
}
