#!/usr/bin/env bats
#
# IPS-50 follow-up: router-image/inside-build.sh builds in the container's own temporary space and copies out only the
# outputs, each made with the calling user's numeric uid and gid; nothing under the bound work directory is made by root.
# The container is a fake: the tools that need root or an OpenWrt root (debugfs, chroot, mknod, mke2fs, e2fsck, dumpe2fs,
# chown, install) are shims on PATH, and `install` records the owner it was asked for, so what the real script makes under the
# work directory is read from that record.

bats_require_minimum_version 1.5.0

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/router-own.XXXXXX")"
  export TEST_DIR
  export HPS_W="$TEST_DIR/w" HPS_R="$TEST_DIR/r" HPS_G="$TEST_DIR/g" HPS_SEED="$TEST_DIR/seed" HPS_CE="$TEST_DIR/ce"
  export BUILD_TMP="$TEST_DIR/ctmp"
  export INSTALL_LOG="$TEST_DIR/install.log"
  export HOST_UID=1234 HOST_GID=4321 AGENT_VERSION=0.14.20 PLUGIN_VERSION=0.3.22
  SHIM="$TEST_DIR/shim"
  mkdir -p "$HPS_W/gen-t" "$HPS_R/overlay/etc/init.d" "$HPS_R/overlay/etc/uci-defaults" "$HPS_R/overlay/usr/libexec/hps-router" \
    "$HPS_R/static" "$HPS_G" "$HPS_SEED/25.12.6" "$HPS_CE" "$BUILD_TMP" "$SHIM"
  : > "$INSTALL_LOG"
  printf 'x\n' > "$HPS_R/overlay/etc/init.d/hps-router-mgmt"
  printf 'x\n' > "$HPS_R/overlay/etc/uci-defaults/95-hps-router-key"
  printf 'x\n' > "$HPS_R/overlay/usr/libexec/hps-router/a"
  printf 'k\n' > "$HPS_R/static/authorized_keys"
  printf 'agent\n' > "$HPS_CE/a.apk"
  printf '#!/bin/sh\nexit 0\n' > "$HPS_G/check-allowlist.sh"
  head -c 8192 /dev/zero > "$HPS_W/base.p2"
  for f in network firewall dhcp system dropbear; do printf 'c\n' > "$HPS_W/gen-t/$f"; done
  printf "HPS_DNS_MODE='cluster'\nHPS_PLUGIN_REQUIRE_SCRIPTS=''\n" > "$HPS_W/gen-t/hps-router.params"
  printf '10.0.0.1\n' > "$HPS_W/gen-t/agent.bind"
  # the shims
  printf '#!/bin/bash\n# rdump / DIR: a stock root\nR=${2#/ }; R=${@: -0}\nd=${2##* }\nmkdir -p "$d/etc/config" "$d/etc/rc.d" "$d/etc/ctrl-exec-agent/state" "$d/etc/dropbear" "$d/dev" "$d/tmp" "$d/usr" "$d/var" "$d/root" "$d/lost+found" "$d/opt/ctrl-exec-scripts"\nprintf "# bind = 127.0.0.1\\nport = 7443\\n" > "$d/etc/ctrl-exec-agent/agent.conf"\nprintf "ctrl-exec-agent:x:1\\n" > "$d/etc/passwd"; printf "ctrl-exec-agent:x:1\\n" > "$d/etc/group"\n: > "$d/etc/banner"\n' > "$SHIM/debugfs"
  printf '#!/bin/bash\ncase "$*" in *apk\\ --no-network*) echo "apk run"; [[ -z "${FAKE_APK_FAIL:-}" ]] || { echo "ERROR: apk failed" ; exit 1; } ;; esac\nexit 0\n' > "$SHIM/chroot"
  printf '#!/bin/bash\n# mknod -m MODE path type major minor\n: > "$3"\n' > "$SHIM/mknod"
  printf '#!/bin/bash\nexit 0\n' > "$SHIM/chown"
  printf '#!/bin/bash\n# the image: the last two arguments are the file and the block count\nargs=("$@"); : > "${args[$((${#args[@]}-2))]}"\n' > "$SHIM/mke2fs"
  printf '#!/bin/bash\necho "e2fsck shim"\n' > "$SHIM/e2fsck"
  printf '#!/bin/bash\necho "Filesystem features: shim"\n' > "$SHIM/dumpe2fs"
  cat > "$SHIM/install" <<'SH'
#!/bin/bash
# records the owner asked for and the target, then installs as the calling user (no -o/-g)
o="" g="" args=()
while (($#)); do
  case "$1" in
    -o) o=$2; shift 2 ;;
    -g) g=$2; shift 2 ;;
    *) args+=("$1"); shift ;;
  esac
done
t=${args[$((${#args[@]}-1))]}
printf '%s %s:%s\n' "$t" "$o" "$g" >> "$INSTALL_LOG"
exec /usr/bin/install "${args[@]}"
SH
  chmod +x "$SHIM"/*
  PATH="$SHIM:$PATH"
  export PATH
}

teardown() {
  rm -rf "$TEST_DIR"
}

# every path under the work directory, one per line, relative
w_paths() { (cd "$HPS_W" && find . -mindepth 1 | sort); }

@test "a build makes under the work directory only the outputs, each with the caller's uid and gid, and the tree stays in the container's tmp" {
  w_paths > "$TEST_DIR/before"
  run bash "$ROOT/router-image/inside-build.sh" t
  [ "$status" -eq 0 ]
  [ -f "$HPS_W/build-t/new.p2" ]
  [ -f "$HPS_W/build-t/apk-1.log" ]
  [ -f "$HPS_W/build-t/audit-tree.txt" ]
  [ -d "$BUILD_TMP/build-t/root" ]
  # nothing under the work directory but build-t and what is in it, no tree
  w_paths > "$TEST_DIR/after"
  run ! grep -E '^\./build-t/root' "$TEST_DIR/after"
  run diff <(grep -v '^\./build-t' "$TEST_DIR/after") "$TEST_DIR/before"
  [ "$status" -eq 0 ]
  # every file and the directory it is in was made through install with the caller's owner
  while read -r p; do
    grep -qxF "$HPS_W/${p#./} 1234:4321" "$INSTALL_LOG" || { echo "not made with the caller as owner: $p"; return 1; }
  done < <(cd "$HPS_W" && find build-t -mindepth 0 | sed 's|^|./|')
  run ! grep -E "^$HPS_W/.* (0:0|:)$" "$INSTALL_LOG"
}

@test "a failed build still leaves its logs, owned by the caller, and no image" {
  FAKE_APK_FAIL=1 run bash "$ROOT/router-image/inside-build.sh" t
  [ "$status" -ne 0 ]
  [ -f "$HPS_W/build-t/apk-1.log" ]
  grep -q "apk failed" "$HPS_W/build-t/apk-1.log"
  [ ! -e "$HPS_W/build-t/new.p2" ]
  grep -qxF "$HPS_W/build-t/apk-1.log 1234:4321" "$INSTALL_LOG"
  run ! grep -E '^\./build-t/root' <(cd "$HPS_W" && find . | sort)
}

@test "nothing on the host is removed: files the work directory already holds stay" {
  mkdir -p "$HPS_W/build-t/other"
  printf 'old\n' > "$HPS_W/build-t/other/keep"
  printf 'old\n' > "$HPS_W/build-t/stale.log"
  run bash "$ROOT/router-image/inside-build.sh" t
  [ "$status" -eq 0 ]
  [ -f "$HPS_W/build-t/other/keep" ]
  [ -f "$HPS_W/build-t/stale.log" ]
  run ! grep -nE 'rm -rf? .*\$(W|OUT)|rm -rf? /w' "$ROOT/router-image/inside-build.sh"
}

@test "HOST_UID and HOST_GID must be numeric, and are required; refused before anything is made" {
  for bad in "root" "12a" "-1" "" "99999999999" "1 2"; do
    HOST_UID="$bad" run bash "$ROOT/router-image/inside-build.sh" t
    [ "$status" -ne 0 ]
    HOST_GID="$bad" run bash "$ROOT/router-image/inside-build.sh" t
    [ "$status" -ne 0 ]
  done
  [ -z "$(find "$HPS_W" -name build-t)" ]
  [ ! -e "$BUILD_TMP/build-t" ]
  unset HOST_UID
  run bash "$ROOT/router-image/inside-build.sh" t
  [ "$status" -ne 0 ]
  [[ "$output" == *"HOST_UID is not set"* ]]
}

@test "a leading zero is not read as octal" {
  HOST_UID=0000001234 HOST_GID=08 run bash "$ROOT/router-image/inside-build.sh" t
  [ "$status" -eq 0 ]
  grep -qxF "$HPS_W/build-t/new.p2 0000001234:08" "$INSTALL_LOG"
}

@test "build-router.sh passes the caller's numeric uid and gid to the container" {
  grep -q 'docker run .*\\$' "$ROOT/router-image/build-router.sh"
  grep -q -e '-e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)"' "$ROOT/router-image/build-router.sh"
}
