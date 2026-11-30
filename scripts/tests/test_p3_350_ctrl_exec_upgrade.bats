#!/usr/bin/env bats
#
# Bring-up upgrades ctrl-exec when the HPS-served tarball is newer than the
# installed dispatcher: the tarball's version is read without installing it
# (top directory name, confirmed by VERSION), a newer one installs --dispatcher
# and --api with one log line (from, to), equal or older does nothing, an
# unreadable version does nothing with a warning, and a failed install never
# costs the boot server its dispatcher. The dispatcher, the API and install.sh
# are shims.

bats_require_minimum_version 1.5.0

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-350.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export CALLS="$TEST_DIR/calls"
  : > "$CALLS"
  hps_log() { echo "$*" >> "$TEST_DIR/hps.log"; }
  export -f hps_log

  export CTRL_EXEC_PERSIST_CONF="$TEST_DIR/srv/conf"
  export CTRL_EXEC_PERSIST_STATE="$TEST_DIR/srv/state"
  export CTRL_EXEC_DISPATCHER_CONF_DIR="$TEST_DIR/etc/ctrl-exec-dispatcher"
  export CTRL_EXEC_DISPATCHER_STATE_DIR="$TEST_DIR/var/lib/ctrl-exec"
  export CTRL_EXEC_DISPATCHER_TARBALL="$TEST_DIR/ctrl-exec-latest.tar.gz"
  export CTRL_EXEC_DISPATCHER="$TEST_DIR/bin/ctrl-exec-dispatcher"
  export PATH="$TEST_DIR/bin:$PATH"
  mkdir -p "$TEST_DIR/bin" "$TEST_DIR/pkg"

  # Dispatcher shim: --version from FAKE_VERSION (empty: prints nothing).
  cat > "$CTRL_EXEC_DISPATCHER" <<'EOS'
#!/usr/bin/env bash
if [[ "$1" == --version ]]; then
  [[ -n "${FAKE_VERSION-0.14.7}" ]] && echo "ctrl-exec-dispatcher ${FAKE_VERSION-0.14.7}"
  exit 0
fi
echo "dispatcher $*" >> "$CALLS"
[[ "$1" == setup-ca ]] && touch "$CTRL_EXEC_DISPATCHER_CONF_DIR/ca.crt"
exit 0
EOS
  printf '#!/bin/sh\nexit 0\n' > "$TEST_DIR/bin/ctrl-exec-api"
  chmod +x "$CTRL_EXEC_DISPATCHER" "$TEST_DIR/bin/ctrl-exec-api"

  # ce_api_bring_up is not under test here.
  source "$ROOT/lib/functions.d/ctrl-exec-functions.sh"
  ce_api_bring_up() { return 0; }
}

teardown() {
  rm -rf "$TEST_DIR"
}

# make_tarball <dir version> [<VERSION file text>|none]
make_tarball() {
  local d="$TEST_DIR/pkg/ctrl-exec-$1"
  rm -rf "$TEST_DIR/pkg"
  mkdir -p "$d"
  cat > "$d/install.sh" <<'EOS'
#!/usr/bin/env bash
echo "install.sh $*" >> "$CALLS"
[[ -n "${FAKE_INSTALL_FAIL:-}" && "$1" == "$FAKE_INSTALL_FAIL" ]] && exit 1
[[ -n "${FAKE_INSTALL_REMOVES:-}" ]] && rm -f "$CTRL_EXEC_DISPATCHER"
exit 0
EOS
  chmod +x "$d/install.sh"
  if [[ "${2:-$1}" != none ]]; then
    printf '%s\n' "${2:-$1}" > "$d/VERSION"
  fi
  tar -czf "$CTRL_EXEC_DISPATCHER_TARBALL" -C "$TEST_DIR/pkg" "ctrl-exec-$1"
}

@test "tarball version: the directory name, confirmed by VERSION, nothing installed" {
  make_tarball 0.14.9
  run _ce_tarball_version
  [ "$status" -eq 0 ]
  [ "$output" = "0.14.9" ]
  [ ! -s "$CALLS" ]
}

@test "tarball version: a tarball with no VERSION file is read from the directory name" {
  make_tarball 0.14.9 none
  run _ce_tarball_version
  [ "$status" -eq 0 ]
  [ "$output" = "0.14.9" ]
}

@test "tarball version: a VERSION file that disagrees with the name, or a foreign name, is unreadable" {
  make_tarball 0.14.9 0.14.8
  run _ce_tarball_version
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  rm -rf "$TEST_DIR/pkg"
  mkdir -p "$TEST_DIR/pkg/something-else"
  touch "$TEST_DIR/pkg/something-else/install.sh"
  tar -czf "$CTRL_EXEC_DISPATCHER_TARBALL" -C "$TEST_DIR/pkg" something-else
  run _ce_tarball_version
  [ "$status" -eq 1 ]
  rm -f "$CTRL_EXEC_DISPATCHER_TARBALL"
  run _ce_tarball_version
  [ "$status" -eq 1 ]
}

@test "version compare is numeric per part" {
  _ce_version_gt 0.14.10 0.14.9
  _ce_version_gt 0.15.0 0.14.99
  _ce_version_gt 1.0.0 0.99.99
  run ! _ce_version_gt 0.14.9 0.14.9
  run ! _ce_version_gt 0.14.9 0.14.10
}

@test "tarball newer: dispatcher and API are installed, one line says from and to" {
  make_tarball 0.14.9
  FAKE_VERSION=0.14.7 run ce_dispatcher_bring_up
  [ "$status" -eq 0 ]
  grep -qx 'install.sh --dispatcher' "$CALLS"
  grep -qx 'install.sh --api' "$CALLS"
  [ "$(grep -c 'upgrade: 0.14.7 -> 0.14.9' "$TEST_DIR/hps.log")" -eq 1 ]
}

@test "tarball newer by a two-digit part: 0.14.10 over 0.14.9 installs" {
  make_tarball 0.14.10
  FAKE_VERSION=0.14.9 run ce_dispatcher_bring_up
  [ "$status" -eq 0 ]
  grep -qx 'install.sh --dispatcher' "$CALLS"
}

@test "tarball equal: nothing is installed, nothing is logged" {
  make_tarball 0.14.9
  FAKE_VERSION=0.14.9 run ce_dispatcher_bring_up
  [ "$status" -eq 0 ]
  run ! grep -q 'install.sh' "$CALLS"
  run ! grep -q 'upgrade' "$TEST_DIR/hps.log"
}

@test "tarball older: never a downgrade" {
  make_tarball 0.14.7
  FAKE_VERSION=0.14.9 run ce_dispatcher_bring_up
  [ "$status" -eq 0 ]
  run ! grep -q 'install.sh' "$CALLS"
}

@test "tarball version unreadable: nothing installed, one warning" {
  make_tarball 0.14.9 0.14.8
  FAKE_VERSION=0.14.7 run ce_dispatcher_bring_up
  [ "$status" -eq 0 ]
  run ! grep -q 'install.sh' "$CALLS"
  [ "$(grep -c 'warn ctrl-exec dispatcher upgrade: cannot read the version of' "$TEST_DIR/hps.log")" -eq 1 ]
}

@test "no tarball at all: nothing installed, a warning, bring-up goes on" {
  FAKE_VERSION=0.14.7 run ce_dispatcher_bring_up
  [ "$status" -eq 0 ]
  grep -q 'warn ctrl-exec dispatcher upgrade: cannot read the version' "$TEST_DIR/hps.log"
}

@test "installed version unreadable: nothing installed, a warning naming the tarball version" {
  make_tarball 0.14.9
  FAKE_VERSION="" run ce_dispatcher_bring_up
  [ "$status" -eq 0 ]
  run ! grep -q 'install.sh' "$CALLS"
  grep -q 'cannot read the installed version; no upgrade attempted (tarball is 0.14.9)' "$TEST_DIR/hps.log"
}

@test "a failed dispatcher install is an error; the API install is still tried; bring-up carries on" {
  make_tarball 0.14.9
  FAKE_VERSION=0.14.7 FAKE_INSTALL_FAIL=--dispatcher run ce_dispatcher_bring_up
  [ "$status" -eq 0 ]
  grep -q 'error ctrl-exec dispatcher upgrade 0.14.7 -> 0.14.9: install --dispatcher failed; carrying on with the installed 0.14.7' "$TEST_DIR/hps.log"
  grep -qx 'install.sh --api' "$CALLS"
  grep -q 'ce_dispatcher_bring_up: dispatcher ready' "$TEST_DIR/hps.log"
  [ -x "$CTRL_EXEC_DISPATCHER" ]
}

@test "an install that leaves no dispatcher on PATH fails bring-up with the way back named" {
  make_tarball 0.14.9
  FAKE_VERSION=0.14.7 FAKE_INSTALL_FAIL=--dispatcher FAKE_INSTALL_REMOVES=1 run ce_dispatcher_bring_up
  [ "$status" -eq 1 ]
  grep -q 'the upgrade left no dispatcher on PATH' "$TEST_DIR/hps.log"
  grep -q 'install.sh --dispatcher' "$TEST_DIR/hps.log"
}

@test "run-hps.sh brings ctrl-exec up (and so upgrades it) before it execs supervisord" {
  f="$ROOT/scripts/run-hps.sh"
  d=$(grep -n 'ce_dispatcher_bring_up ||' "$f" | cut -d: -f1)
  a=$(grep -n 'ce_ips_agent_bring_up ||' "$f" | cut -d: -f1)
  s=$(grep -n '^exec supervisord' "$f" | cut -d: -f1)
  [ -n "$d" ] && [ -n "$a" ] && [ -n "$s" ]
  [ "$d" -lt "$s" ]
  [ "$a" -lt "$s" ]
}
