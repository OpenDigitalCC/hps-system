#!/usr/bin/env bats
#
# IPS-65 D6: the ctrl-exec packages of a router image are taken by the versions the router's
# parameters name, from what the package repository holds, each checked against the checksum the
# repository holds for it. router-image/ce-packages.sh; build-router.sh reads AGENT_VERSION and
# PLUGIN_VERSION from the parameters and names no version of its own.

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/dnsup-02.XXXXXX")"
  export TEST_DIR
  SEED="$TEST_DIR/seed"
  OUT="$TEST_DIR/out"
  mkdir -p "$SEED/0.14.20" "$SEED/plugins-0.3.22" "$SEED/plugins-0.3.23"
  printf 'agent\n' > "$SEED/0.14.20/ctrl-exec-agent_0.14.20_x86_64.apk"
  (cd "$SEED/0.14.20" && sha256sum ctrl-exec-agent_0.14.20_x86_64.apk > ctrl-exec-agent_0.14.20_x86_64.apk.sha256)
  # 0.3.22: a checksum file of its own; 0.3.23: a SHA256SUMS of the directory (as HPS's verified copy has)
  printf 'plugin22\n' > "$SEED/plugins-0.3.22/ctrl-exec-plugin-openwrt_0.3.22_all.apk"
  (cd "$SEED/plugins-0.3.22" && sha256sum ctrl-exec-plugin-openwrt_0.3.22_all.apk > ctrl-exec-plugin-openwrt_0.3.22_all.apk.sha256)
  printf 'plugin23\n' > "$SEED/plugins-0.3.23/ctrl-exec-plugin-openwrt_0.3.23_all.apk"
  printf 'other\n' > "$SEED/plugins-0.3.23/other.tar.gz"
  (cd "$SEED/plugins-0.3.23" && sha256sum other.tar.gz ctrl-exec-plugin-openwrt_0.3.23_all.apk > SHA256SUMS)
  PK="$ROOT/router-image/ce-packages.sh"
}

teardown() {
  rm -rf "$TEST_DIR"
}

@test "0.3.23 is taken from the SHA256SUMS the repository holds" {
  run bash "$PK" "$SEED" 0.14.20 0.3.23 "$OUT"
  [ "$status" -eq 0 ]
  [ -f "$OUT/ctrl-exec-plugin-openwrt_0.3.23_all.apk" ]
  [ -f "$OUT/ctrl-exec-agent_0.14.20_x86_64.apk" ]
  [[ "$output" == *"plugin 0.3.23 "* ]]
  [[ "$output" == *"agent 0.14.20 "* ]]
}

@test "the plugin version is a parameter: 0.3.22 is taken from its own .sha256" {
  run bash "$PK" "$SEED" 0.14.20 0.3.22 "$OUT"
  [ "$status" -eq 0 ]
  [ -f "$OUT/ctrl-exec-plugin-openwrt_0.3.22_all.apk" ]
  [ ! -e "$OUT/ctrl-exec-plugin-openwrt_0.3.23_all.apk" ]
}

@test "a version the repository does not hold refuses the build and lists what it holds" {
  run bash "$PK" "$SEED" 0.14.20 0.3.99 "$OUT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"the repository holds no plugin 0.3.99"* ]]
  [[ "$output" == *"plugins-0.3.23"* ]]
}

@test "a package that does not match the checksum the repository holds is not used" {
  printf 'tampered\n' > "$SEED/plugins-0.3.23/ctrl-exec-plugin-openwrt_0.3.23_all.apk"
  run bash "$PK" "$SEED" 0.14.20 0.3.23 "$OUT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"the repository holds"*"not used"* ]]
  [ ! -e "$OUT/ctrl-exec-plugin-openwrt_0.3.23_all.apk" ]
}

@test "a package with no checksum held is not used" {
  rm "$SEED/plugins-0.3.23/SHA256SUMS"
  run bash "$PK" "$SEED" 0.14.20 0.3.23 "$OUT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no checksum held"* ]]
}

@test "a malformed version is a usage error" {
  run bash "$PK" "$SEED" 0.14.20 "0.3.23/../x" "$OUT"
  [ "$status" -eq 2 ]
}

@test "build-router.sh names no ctrl-exec version of its own and reads both from the parameters" {
  run grep -nE '0\.(14|3)\.[0-9]+' "$ROOT/router-image/build-router.sh" "$ROOT/router-image/inside-build.sh"
  [ "$status" -eq 1 ]
  grep -q "^AGENT_VERSION=\$(sed -n 's/^AGENT_VERSION=//p' \"\$PARAMS\")" "$ROOT/router-image/build-router.sh"
  grep -q "^PLUGIN_VERSION=\$(sed -n 's/^PLUGIN_VERSION=//p' \"\$PARAMS\")" "$ROOT/router-image/build-router.sh"
}

@test "build-router.sh refuses parameters with no PLUGIN_VERSION before anything is built" {
  mkdir -p "$TEST_DIR/b"
  printf 'NAME=t\nAGENT_VERSION=0.14.20\n' > "$TEST_DIR/p.conf"
  CE_SEED="$SEED" ROUTER_BUILD_DIR="$TEST_DIR/b" run bash "$ROOT/router-image/build-router.sh" "$TEST_DIR/p.conf" "$TEST_DIR/o.qcow2"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no PLUGIN_VERSION in"* ]]
}

@test "inside-build.sh installs the versions it is given, and refuses to run without them" {
  grep -q 'ctrl-exec-plugin-openwrt_${PLUGIN_VERSION}_all.apk' "$ROOT/router-image/inside-build.sh"
  AGENT_VERSION='' PLUGIN_VERSION='' run bash "$ROOT/router-image/inside-build.sh" t
  [ "$status" -ne 0 ]
  [[ "$output" == *"AGENT_VERSION is not set"* ]]
}
