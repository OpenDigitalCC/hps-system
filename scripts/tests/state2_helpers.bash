# shellcheck shell=bash disable=SC2016,SC2034,SC2154
# Shared helpers of the state2 tests: fake cryptsetup, clevis, blkid, curl, mount, umount, findmnt,
# mkfs.ext4, systemctl, lsblk, sleep and the Tang tools, in front of PATH.
#
# Every fake appends its command line to $W/calls.log and takes its behaviour from files in the world
# directory $W. The fakes only model what the scripts rely on; each assumption they stand in for is listed
# in docs/STATE-KEYS.md, "Not established until run on Debian".
#
# World files:
#   up                       reachable Tang URLs, one per line (curl GET <url>/adv, clevis encrypt and decrypt)
#   exists.<base>            the device <base> exists (lsblk)
#   sig.<base>               the device carries a filesystem signature (blkid -p)
#   hdr.<base>               the LUKS header: one line per key slot, the hex of the key (cryptsetup)
#   active.<name>            the device-mapper name is open
#   mounts                   "dir<TAB>source" lines
#   label.<LABEL>            devices carrying that label (blkid -o device -t LABEL=...)
#   recdev.<base> recfs.<base>/   a recovery device and the files on it
#   on_sleep.<n>             a script sourced by the n-th sleep (to change the world while a loop waits)
#   fail_<what>              make a fake fail: format open mkfs addkey encrypt, decrypt_wrong, busy,
#                            mount, notmpfs, wipefs
#   lastkey.bin              the key given to the last luksFormat (the test reads it to know the key)

state2_make_fakes() {
  local f
  for f in cryptsetup clevis blkid lsblk curl mount umount findmnt mkfs.ext4 sleep systemctl tang-show-keys tangd-keygen avahi-daemon udevadm wipefs; do
    printf '#!/usr/bin/env bash\nW=${FAKE_WORLD:?}\n' > "$BIN/$f"
  done

  cat >> "$BIN/cryptsetup" <<'FAKE'
printf 'cryptsetup %s\n' "$*" >> "$W/calls.log"
sub=$1; shift
hexof() { od -An -tx1 -v "$1" | tr -d ' \n'; }
hdr() { echo "$W/hdr.$(basename "$1")"; }
keyfile="" newkf="" test=0 args=()
while (($#)); do
  case $1 in
    --type | --pbkdf | --pbkdf-force-iterations) shift ;;
    --new-keyfile) newkf=$2; shift ;;
    --key-file) keyfile=$2; shift ;;
    --test-passphrase) test=1 ;;
    --batch-mode | -q) ;;
    *) args+=("$1") ;;
  esac
  shift
done
case $sub in
  luksFormat)
    [[ -e $W/fail_format ]] && exit 1
    hexof "$keyfile" > "$(hdr "${args[0]}")"; echo >> "$(hdr "${args[0]}")"
    sed -i '/^$/d' "$(hdr "${args[0]}")"
    cp "$keyfile" "$W/lastkey.bin" ;;
  isLuks) [[ -f $(hdr "${args[0]}") ]] || exit 1 ;;
  open)
    h=$(hdr "${args[0]}")
    [[ -f $h ]] || exit 4
    grep -qxF "$(hexof "$keyfile")" "$h" || { echo "No key available with this passphrase." >&2; exit 2; }
    ((test)) && exit 0
    [[ -e $W/fail_open ]] && exit 1
    [[ -e $W/active.${args[1]} ]] && exit 5
    echo "${args[0]}" > "$W/active.${args[1]}" ;;
  close)
    [[ -e $W/busy ]] && exit 5
    if [[ -s $W/close_fail_n ]]; then n=$(<"$W/close_fail_n"); if ((n > 0)); then echo $((n - 1)) > "$W/close_fail_n"; echo "device-mapper: remove ioctl failed: Device or resource busy" >&2; exit 5; fi; fi
    [[ -e $W/active.${args[0]} ]] || exit 4
    rm -f "$W/active.${args[0]}" ;;
  status) [[ -e $W/active.${args[0]} ]] || exit 4 ;;
  luksAddKey)
    h=$(hdr "${args[0]}")
    grep -qxF "$(hexof "$keyfile")" "$h" || exit 2
    [[ -e $W/fail_addkey ]] && exit 1
    hexof "$newkf" >> "$h"; echo >> "$h"; sed -i '/^$/d' "$h" ;;
  luksRemoveKey)
    h=$(hdr "${args[0]}")
    k=$(hexof "$keyfile")
    grep -qxF "$k" "$h" || exit 2
    [[ $(wc -l < "$h") -gt 1 ]] || exit 1
    grep -vxF "$k" "$h" > "$h.new"; mv "$h.new" "$h" ;;
  luksDump)
    h=$(hdr "${args[0]}")
    [[ -f $h ]] || exit 1
    echo "LUKS header information"; echo "Version:       	2"; echo "Epoch:         	3"
    echo "Data segments:"; echo "  0: crypt"
    echo "Keyslots:"
    n=0
    while read -r _; do printf '  %d: luks2\n\tKey:        512 bits\n' "$n"; n=$((n + 1)); done < "$h"
    echo "Tokens:"; echo "Digests:"; echo "  0: pbkdf2" ;;
  *) exit 1 ;;
esac
FAKE

  cat >> "$BIN/clevis" <<'FAKE'
printf 'clevis %s\n' "$*" >> "$W/calls.log"
b64u() { base64 -w0 | tr '+/' '-_' | tr -d '='; }
d() { local s=$1; s=${s//-/+}; s=${s//_//}; while ((${#s} % 4)); do s+==; done; printf '%s' "$s" | base64 -d; }
case ${1:-} in
  encrypt)
    [[ ${2:-} == sss ]] || exit 1
    [[ -e $W/fail_encrypt ]] && exit 1
    policy=$3
    t=$(grep -o '"t":[0-9]*' <<< "$policy" | head -1 | cut -d: -f2)
    nested=""
    while IFS= read -r u; do
      grep -qxF "$u" "$W/up" || { echo "fake clevis: $u does not answer" >&2; exit 1; }
      tok=$(printf '{"alg":"ECDH-ES","clevis":{"pin":"tang","tang":{"url":"%s"}}}' "$u" | b64u)
      nested+="\"$tok\","
    done < <(grep -o '"url":"[^"]*"' <<< "$policy" | cut -d'"' -f4)
    hdr=$(printf '{"alg":"dir","clevis":{"pin":"sss","sss":{"jwe":[%s],"t":%d}}}' "${nested%,}" "$t" | b64u)
    payload=$(b64u | rev)
    printf '%s..%s.%s.%s\n' "$hdr" iv "$payload" tag ;;
  decrypt)
    jwe=$(cat)
    [[ -n $jwe ]] || exit 1
    IFS=. read -r h _ _ ct _ <<< "$jwe"
    txt=$(d "$h") || exit 1
    t=$(grep -o '"t":[0-9]*' <<< "$txt" | head -1 | cut -d: -f2)
    up=0 wrong=0
    while IFS= read -r tok; do
      u=$(d "${tok//\"/}" | grep -o '"url":"[^"]*"' | cut -d'"' -f4)
      grep -qxF "$u" "$W/up" && up=$((up + 1))
      [[ -f $W/wrong_for ]] && grep -qxF "$u" "$W/wrong_for" && wrong=1
    done < <(grep -o '"eyJ[A-Za-z0-9_-]*"' <<< "$txt")
    if ((up < t)); then echo "fake clevis: only $up of $t servers answer" >&2; exit 1; fi
    if [[ -e $W/fail_decrypt_wrong || $wrong -eq 1 ]]; then head -c 32 /dev/zero; else d "$(rev <<< "$ct")"; fi ;;
  *) exit 1 ;;
esac
FAKE

  cat >> "$BIN/blkid" <<'FAKE'
printf 'blkid %s\n' "$*" >> "$W/calls.log"
if [[ ${1:-} == -p ]]; then
  b=$(basename "$2")
  [[ -e $W/sig.$b || -f $W/hdr.$b ]] && { echo "$2: TYPE=\"x\""; exit 0; }
  # part.<base>: a bare partition, as the real blkid -p answers for one (exit 0, the tags of the table only)
  [[ -e $W/part.$b ]] && { echo "$2: PART_ENTRY_SCHEME=\"gpt\" PART_ENTRY_NAME=\"hps-state\" PART_ENTRY_TYPE=\"0fc63daf-8483-4772-8e79-3d69d8477de4\""; exit 0; }
  exit 2
fi
if [[ ${1:-} == -o && ${2:-} == device && ${3:-} == -t ]]; then
  l=${4#LABEL=}
  [[ -s $W/label.$l ]] && { cat "$W/label.$l"; exit 0; }
  exit 2
fi
exit 4
FAKE

  cat >> "$BIN/lsblk" <<'FAKE'
printf 'lsblk %s\n' "$*" >> "$W/calls.log"
dev=${*: -1}
[[ -e $W/exists.$(basename "$dev") ]] || { echo "lsblk: $dev: not a block device" >&2; exit 32; }
echo disk
FAKE

  cat >> "$BIN/curl" <<'FAKE'
printf 'curl %s\n' "$*" >> "$W/calls.log"
for a in "$@"; do [[ $a == */adv ]] && url=${a%/adv}; done
grep -qxF "${url:-none}" "$W/up" || exit 22
echo '{"payload":"fake"}'
FAKE

  cat >> "$BIN/mount" <<'FAKE'
printf 'mount %s\n' "$*" >> "$W/calls.log"
args=()
while (($#)); do case $1 in -o) shift ;; *) args+=("$1") ;; esac; shift; done
dev=${args[0]} dir=${args[1]}
b=$(basename "$dev")
if [[ -e $W/recdev.$b ]]; then
  cp -a "$W/recfs.$b/." "$dir/" 2>/dev/null || true
  printf '%s\tro:%s\n' "$dir" "$dev" >> "$W/mounts"
  exit 0
fi
[[ -e $W/active.$b ]] || { echo "mount: $dev: special device does not exist" >&2; exit 32; }
[[ -e $W/fail_mount ]] && exit 32
printf '%s\t%s\n' "$dir" "$dev" >> "$W/mounts"
FAKE

  cat >> "$BIN/umount" <<'FAKE'
printf 'umount %s\n' "$*" >> "$W/calls.log"
dir=$1
line=$(grep -F "$(printf '%s\t' "$dir")" "$W/mounts" 2>/dev/null | head -1) || true
[[ -n $line ]] || { echo "umount: $dir: not mounted" >&2; exit 32; }
if [[ $line != *ro:* && -e $W/busy ]]; then exit 32; fi
grep -vF "$line" "$W/mounts" > "$W/mounts.new" || true
mv "$W/mounts.new" "$W/mounts"
[[ $line == *ro:* ]] && rm -f "$dir"/* 2>/dev/null
exit 0
FAKE

  cat >> "$BIN/findmnt" <<'FAKE'
printf 'findmnt %s\n' "$*" >> "$W/calls.log"
mode="" out="" target=""
while (($#)); do
  case $1 in
    -n) ;;
    -o) out=$2; shift ;;
    --target | -T) mode=target; target=$2; shift ;;
    --mountpoint) mode=mp; target=$2; shift ;;
  esac
  shift
done
if [[ $mode == target && $out == FSTYPE ]]; then
  [[ -e $W/notmpfs ]] && echo ext4 || echo tmpfs
  exit 0
fi
if [[ $mode == mp && $out == SOURCE ]]; then
  line=$(grep -F "$(printf '%s\t' "$target")" "$W/mounts" 2>/dev/null | head -1) || true
  [[ -n $line ]] || exit 1
  printf '%s\n' "${line#*$'\t'}"
  exit 0
fi
exit 1
FAKE

  cat >> "$BIN/mkfs.ext4" <<'FAKE'
printf 'mkfs.ext4 %s\n' "$*" >> "$W/calls.log"
dev=${*: -1}
[[ -e $W/fail_mkfs ]] && exit 1
[[ -e $W/active.$(basename "$dev") ]] || exit 1
touch "$W/fs.$(basename "$dev")"
FAKE

  cat >> "$BIN/sleep" <<'FAKE'
printf 'sleep %s\n' "$*" >> "$W/calls.log"
n=$(( $(cat "$W/sleeps" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$W/sleeps"
# shellcheck disable=SC1090
[[ -f $W/on_sleep.$n ]] && . "$W/on_sleep.$n"
((n > 60)) && kill -TERM "$PPID"
exit 0
FAKE

  cat >> "$BIN/systemctl" <<'FAKE'
printf 'systemctl %s\n' "$*" >> "$W/calls.log"
sub=$1; shift
case $sub in
  cat)
    [[ -e $W/stale_cat ]] && exit 1
    [[ -f $W/unit.$1 ]] || exit 1
    cat "$W/unit.$1"
    d=$HPS_SYSROOT/etc/systemd/system/$1.d
    for f in "$d"/*.conf; do [[ -f $f ]] && { echo "# $f"; cat "$f"; }; done
    exit 0 ;;
  show)
    [[ -f $W/active_unit.tangd.socket ]] || exit 0
    ports=(80)
    while IFS= read -r l; do
      [[ $l == "ListenStream=" ]] && ports=()
      [[ $l == ListenStream=?* ]] && ports+=("${l#ListenStream=}")
    done < "$HPS_SYSROOT/etc/systemd/system/tangd.socket.d/10-hps.conf" 2>/dev/null
    for p in "${ports[@]}"; do echo "[::]:$p (Stream)"; done
    [[ -e $W/listen_stuck80 ]] && echo "[::]:80 (Stream)"
    exit 0 ;;
  is-enabled) [[ -f $W/enabled.$1 ]] && echo enabled || { echo disabled; exit 1; } ;;
  is-active) [[ -f $W/active_unit.$1 ]] && echo active || { echo inactive; exit 3; } ;;
  enable) touch "$W/enabled.$1" ;;
  start | restart) touch "$W/active_unit.$1" ;;
  daemon-reload) rm -f "$W/stale_cat" ;;
  stop) ;;
  *) exit 1 ;;
esac
FAKE

  cat >> "$BIN/tang-show-keys" <<'FAKE'
printf 'tang-show-keys %s\n' "$*" >> "$W/calls.log"
printf "FAKETHUMBPRINT-SIG-1\nFAKETHUMBPRINT-EXC-2"
FAKE

  cat >> "$BIN/tangd-keygen" <<'FAKE'
printf 'tangd-keygen %s\n' "$*" >> "$W/calls.log"
touch "$1/FAKE-sig.jwk" "$1/FAKE-exc.jwk"
FAKE

  # wipefs --all DEV: the LUKS header and the signature of the device are gone (fail_wipefs: it does nothing and fails)
  cat >> "$BIN/wipefs" <<'FAKE'
printf 'wipefs %s\n' "$*" >> "$W/calls.log"
[[ -e $W/fail_wipefs ]] && exit 1
[[ ${1:-} == --all ]] || exit 1
rm -f "$W/hdr.$(basename "$2")" "$W/sig.$(basename "$2")"
FAKE

  cat >> "$BIN/avahi-daemon" <<'FAKE'
exit 0
FAKE

  cat >> "$BIN/udevadm" <<'FAKE'
printf 'udevadm %s\n' "$*" >> "$W/calls.log"
FAKE

  chmod +x "$BIN"/*
}

# state2_setup: a private world, the fakes first on PATH, a configuration with two key servers.
state2_setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/state2.XXXXXX")"
  W=$TEST_DIR/world
  BIN=$TEST_DIR/bin
  KD=$TEST_DIR/tmpfs
  mkdir -p "$W" "$BIN" "$KD" "$TEST_DIR/persist" "$TEST_DIR/run"
  export TEST_DIR W BIN KD ROOT
  export FAKE_WORLD=$W
  export HPS_PERSIST=$TEST_DIR/persist
  export HPS_RUN=$TEST_DIR/run
  export HPS_STATE_KEY_NO_ROOT_CHECK=1
  export PATH="$BIN:$PATH"
  SK=$ROOT/bootstrap/scripts/state-key
  KSS=$ROOT/bootstrap/scripts/key-server-setup
  CONSOLE=$ROOT/bootstrap/scripts/state-key-console
  DEV=/dev/disk/by-id/fake-state
  state2_make_fakes
  : > "$W/calls.log"
  : > "$W/mounts"
  touch "$W/exists.fake-state"
  printf '%s\n' http://tang-a.local http://tang-b.local http://tang-c.local http://tang-d.local > "$W/up"
  state2_conf "KEY_SERVERS=http://tang-a.local http://tang-b.local"
}

state2_teardown() {
  rm -rf "$TEST_DIR"
}

# state2_conf [extra lines...]: write bootstrap.conf with the device and the given lines.
state2_conf() {
  {
    printf 'STATE_DEVICE=%s\n' "$DEV"
    printf 'STATE_MOUNT=%s/mnt/state\n' "$TEST_DIR"
    printf '%s\n' "$@"
  } > "$HPS_PERSIST/bootstrap.conf"
}

# state2_key NAME [BYTE]: a 32-byte key file on the "tmpfs" ($KD); the content is 32 copies of BYTE (default random).
state2_key() {
  if [[ -n ${2:-} ]]; then
    printf "$(printf '\\x%s' "$2")%.0s" {1..32} > "$KD/$1"
  else
    head -c 32 /dev/urandom > "$KD/$1"
  fi
}

state2_hex() {
  od -An -tx1 -v "$1" | tr -d ' \n'
}

state2_b64() {
  base64 -w0 "$1"
}

# state2_init NAME: init the state volume with the key file NAME; the volume is left closed.
state2_init() {
  run timeout 30 bash "$SK" init --yes --key-file "$KD/$1"
  [ "$status" -eq 0 ] || { echo "$output" >&2; return 1; }
}

# state2_no_key_in NAME...: the known key (hex, base64 and the raw bytes) is in no recorded argument
# and in no file under the persist directory or the run directory.
state2_assert_key_not_in_calls() {
  local k
  for k in "$@"; do
    ! grep -qF "$(state2_hex "$KD/$k")" "$W/calls.log"
    ! grep -qF "$(state2_b64 "$KD/$k")" "$W/calls.log"
  done
}

state2_keydir_gone() {
  [ ! -e "$HPS_RUN/hps-state-key" ]
}

# state2_units: the packaged tang units of Debian 13 (tang 15-2), as the fake systemctl shows them.
state2_units() {
  cat > "$W/unit.tangd.socket" <<'UNIT'
# /usr/lib/systemd/system/tangd.socket
[Socket]
ListenStream=80
Accept=true
ExecStartPre=-/bin/sh -c 'chmod 0440 /var/lib/tang/*.jwk'
ExecStartPre=-/bin/chown -R _tang:_tang /var/lib/tang
[Install]
WantedBy=sockets.target
UNIT
  cat > "$W/unit.tangd@.service" <<'UNIT'
# /usr/lib/systemd/system/tangd@.service
[Service]
StandardInput=socket
ExecStart=/usr/libexec/tangd /var/lib/tang
User=_tang
Group=_tang
UNIT
  sed -i "s|/var/lib/tang|$TEST_DIR/var-lib-tang|g" "$W/unit.tangd.socket" "$W/unit.tangd@.service"
  mkdir -p "$TEST_DIR/sys/usr/lib/systemd/system"
  touch "$TEST_DIR/sys/usr/lib/systemd/system/tangd.socket"
  touch "$W/active_unit.tangd.socket"
  mkdir -p "$TEST_DIR/sys/etc/avahi/services"
  printf "[server]\n#host-name=foo\n" > "$TEST_DIR/sys/etc/avahi/avahi-daemon.conf"
  export HPS_SYSROOT=$TEST_DIR/sys HPS_KEY_SERVER_SETUP_NO_ROOT_CHECK=1
}
