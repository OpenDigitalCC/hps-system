#!/usr/bin/env bats
#
# router-image/check-allowlist.sh: after the openwrt plugin's own installer has run in the image tree,
# every script its install.sh names (and every name the router's parameters require, for example
# openwrt-dns-alias-change) has a scripts.conf entry and an executable file. Made-up trees; the last
# test runs the real plugin installer of the release source, read only, into a scratch root.

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/dnsup-05.XXXXXX")"
  export TEST_DIR
  R="$TEST_DIR/root"
  CK="$ROOT/router-image/check-allowlist.sh"
  mkdir -p "$R/etc/ctrl-exec-agent" "$R/opt/ctrl-exec-scripts" "$R/usr/share/ctrl-exec/plugins/ce-agent-plugins/openwrt"
  printf '#!/bin/sh\nSCRIPTS="openwrt-one openwrt-two"\n' > "$R/usr/share/ctrl-exec/plugins/ce-agent-plugins/openwrt/install.sh"
  : > "$R/etc/ctrl-exec-agent/scripts.conf"
  for s in openwrt-one openwrt-two openwrt-dns-alias-change; do
    printf '#!/bin/sh\n' > "$R/opt/ctrl-exec-scripts/$s.sh"
    chmod +x "$R/opt/ctrl-exec-scripts/$s.sh"
  done
  printf 'openwrt-one = /opt/ctrl-exec-scripts/openwrt-one.sh profile=openwrt\nopenwrt-two = /opt/ctrl-exec-scripts/openwrt-two.sh profile=openwrt\n' > "$R/etc/ctrl-exec-agent/scripts.conf"
}

teardown() {
  rm -rf "$TEST_DIR"
}

@test "the installer's own list is present: ok, and says how many were checked" {
  run bash "$CK" "$R"
  [ "$status" -eq 0 ]
  [[ "$output" == *"2 scripts checked"* ]]
}

@test "a required name the plugin version does not allowlist refuses the build, naming it" {
  run bash "$CK" "$R" "openwrt-dns-alias-change"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no scripts.conf entry for openwrt-dns-alias-change"* ]]
}

@test "a required name that the plugin does allowlist is accepted" {
  printf 'openwrt-dns-alias-change = /opt/ctrl-exec-scripts/openwrt-dns-alias-change.sh profile=openwrt\n' >> "$R/etc/ctrl-exec-agent/scripts.conf"
  run bash "$CK" "$R" "openwrt-dns-alias-change"
  [ "$status" -eq 0 ]
  [[ "$output" == *"3 scripts checked"* ]]
}

@test "an entry the installer left out of its own list refuses" {
  sed -i '/openwrt-two/d' "$R/etc/ctrl-exec-agent/scripts.conf"
  run bash "$CK" "$R"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no scripts.conf entry for openwrt-two"* ]]
}

@test "an entry whose script is not an executable file refuses" {
  chmod -x "$R/opt/ctrl-exec-scripts/openwrt-one.sh"
  run bash "$CK" "$R"
  [ "$status" -eq 1 ]
  [[ "$output" == *"openwrt-one = /opt/ctrl-exec-scripts/openwrt-one.sh, but"* ]]
}

@test "an entry without the profile refuses" {
  sed -i 's/ profile=openwrt//' "$R/etc/ctrl-exec-agent/scripts.conf"
  run bash "$CK" "$R"
  [ "$status" -eq 1 ]
  [[ "$output" == *"has no profile=openwrt"* ]]
}

@test "no agent in the image refuses; no argument is a usage error" {
  rm "$R/etc/ctrl-exec-agent/scripts.conf"
  run bash "$CK" "$R"
  [ "$status" -eq 1 ]
  run bash "$CK"
  [ "$status" -eq 2 ]
}

@test "inside-build.sh runs it after the installer, with the names the parameters record" {
  grep -q 'bash "\$GD/check-allowlist.sh" "\$R" "\$PLUGIN_REQ"' "$ROOT/router-image/inside-build.sh"
  grep -q "HPS_PLUGIN_REQUIRE_SCRIPTS" "$ROOT/router-image/inside-build.sh"
  # after the second installer run
  a=$(grep -n 'plugin-install-2.log" || true' "$ROOT/router-image/inside-build.sh" | tail -n 1 | cut -d: -f1)
  b=$(grep -n 'check-allowlist.sh' "$ROOT/router-image/inside-build.sh" | head -n 1 | cut -d: -f1)
  [ "$b" -gt "$a" ]
}

@test "the real plugin installer (release source, read only) allowlists openwrt-dns-alias-change" {
  P=/srv/projects/ctrl-exec/plugins/ce-agent-plugins/openwrt
  [ -f "$P/install.sh" ] || skip "no plugin source on this host"
  X="$TEST_DIR/real"
  mkdir -p "$X/etc/ctrl-exec-agent" "$X/usr/share/ctrl-exec/plugins/ce-agent-plugins"
  cp -r "$P" "$X/usr/share/ctrl-exec/plugins/ce-agent-plugins/openwrt"
  : > "$X/etc/ctrl-exec-agent/scripts.conf"
  printf '[agent]\n' > "$X/etc/ctrl-exec-agent/agent.conf"
  OWRT_INSTALL_ROOT="$X" OWRT_ALLOW_NONROOT=1 run sh "$X/usr/share/ctrl-exec/plugins/ce-agent-plugins/openwrt/install.sh"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run bash "$CK" "$X" "openwrt-dns-alias-change,openwrt-dns-domain-change"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -q '^openwrt-dns-alias-change = /opt/ctrl-exec-scripts/openwrt-dns-alias-change.sh profile=openwrt' "$X/etc/ctrl-exec-agent/scripts.conf"
}
