#!/usr/bin/env bats
#
# key-server-setup (Tang socket, port, key directory, mDNS) and state-key-console, against fake systemctl,
# tang-show-keys, tangd-keygen and systemd-ask-password. The packaged units are those of Debian 13
# (tang 15-2): tangd.socket on port 80 with two ExecStartPre lines, tangd@.service with ExecStart and User.

bats_require_minimum_version 1.5.0
load state2_helpers

setup() {
  state2_setup
  state2_units
  SOCKD=$HPS_SYSROOT/etc/systemd/system/tangd.socket.d/10-hps.conf
  SVCD=$HPS_SYSROOT/etc/systemd/system/tangd@.service.d/10-hps.conf
  AVS=$HPS_SYSROOT/etc/avahi/services/tang.service
  DEFDIR=$TEST_DIR/var-lib-tang
}

teardown() {
  state2_teardown
}

@test "default run: socket drop-in for port 80, enabled, restarted, avahi file, URL and thumbprints printed" {
  run bash "$KSS" --name tang-x
  [ "$status" -eq 0 ]
  grep -qx 'ListenStream=' "$SOCKD"
  grep -qx 'ListenStream=80' "$SOCKD"
  [ ! -e "$SVCD" ]
  grep -qx 'systemctl enable tangd.socket' "$W/calls.log"
  grep -qx 'systemctl restart tangd.socket' "$W/calls.log"
  grep -qx 'systemctl daemon-reload' "$W/calls.log"
  grep -q '<name>tang-x</name>' "$AVS"
  grep -q '<type>_tang._tcp</type><port>80</port>' "$AVS"
  grep -qx 'host-name=tang-x' "$HPS_SYSROOT/etc/avahi/avahi-daemon.conf"
  grep -qx 'systemctl restart avahi-daemon' "$W/calls.log"
  [[ "$output" == *"http://tang-x.local"* ]]
  [[ "$output" == *"FAKETHUMBPRINT-SIG-1"* ]]
  [[ "$output" == *"$DEFDIR"* ]]
  # the keys are made in the packaged directory, which is handed to the service user
  grep -qx "tangd-keygen $DEFDIR" "$W/calls.log"
  [ "$(stat -c %a "$DEFDIR")" = 750 ]
}

@test "no packaged unit file is edited: drop-ins only" {
  run bash "$KSS" --name tang-x --port 7500 --key-dir "$TEST_DIR/keys"
  [ "$status" -eq 0 ]
  [ -f "$SOCKD" ]
  [ -f "$SVCD" ]
  run find "$HPS_SYSROOT" -type f
  [[ "$output" != *"/usr/lib/"* ]]
}

@test "repeating changes nothing and restarts nothing" {
  run bash "$KSS" --name tang-x --key-dir "$TEST_DIR/keys"
  [ "$status" -eq 0 ]
  : > "$W/calls.log"
  cp "$SOCKD" "$TEST_DIR/sock.before"
  cp "$SVCD" "$TEST_DIR/svc.before"
  cp "$AVS" "$TEST_DIR/avs.before"
  run bash "$KSS" --name tang-x --key-dir "$TEST_DIR/keys"
  [ "$status" -eq 0 ]
  [[ "$output" != *"wrote"* ]]
  cmp -s "$SOCKD" "$TEST_DIR/sock.before"
  cmp -s "$SVCD" "$TEST_DIR/svc.before"
  cmp -s "$AVS" "$TEST_DIR/avs.before"
  [[ "$output" == *"FAKETHUMBPRINT-SIG-1"* ]]
  run grep -E "^systemctl (restart|daemon-reload)" "$W/calls.log"
  [ "$status" -ne 0 ]
  run grep "^tangd-keygen" "$W/calls.log"
  [ "$status" -ne 0 ]
}

@test "--port: the socket listens on the new port only, nothing is left on 80" {
  run bash "$KSS" --name tang-x --port 7500
  [ "$status" -eq 0 ]
  grep -qx 'ListenStream=' "$SOCKD"
  grep -qx 'ListenStream=7500' "$SOCKD"
  ! grep -qx 'ListenStream=80' "$SOCKD"
  grep -qx 'systemctl restart tangd.socket' "$W/calls.log"
  grep -qx 'tang-show-keys 7500' "$W/calls.log"
  grep -q '<port>7500</port>' "$AVS"
  [[ "$output" == *"http://tang-x.local:7500"* ]]
  run systemctl show tangd.socket -p Listen --value
  [[ "$output" == *":7500 "* ]]
  [[ "$output" != *":80 "* ]]
}

@test "--port: fails (1) when the socket still listens on 80 afterwards" {
  touch "$W/listen_stuck80"
  run bash "$KSS" --name tang-x --port 7500
  [ "$status" -eq 1 ]
  [[ "$output" == *"does not listen on port 7500 only"* ]]
}

@test "--port back to 80 rewrites the drop-in and restarts" {
  run bash "$KSS" --name tang-x --port 7500
  : > "$W/calls.log"
  run bash "$KSS" --name tang-x --port 80
  [ "$status" -eq 0 ]
  grep -qx 'ListenStream=80' "$SOCKD"
  grep -qx 'systemctl restart tangd.socket' "$W/calls.log"
}

@test "--key-dir: service ExecStart and the socket's ExecStartPre lines point at the new directory; keys made there; mode 0750" {
  run bash "$KSS" --name tang-x --key-dir "$TEST_DIR/keys"
  [ "$status" -eq 0 ]
  grep -qx 'ExecStart=' "$SVCD"
  grep -qx "ExecStart=/usr/libexec/tangd $TEST_DIR/keys" "$SVCD"
  grep -qx 'ExecStartPre=' "$SOCKD"
  grep -qxF "ExecStartPre=-/bin/sh -c 'chmod 0440 $TEST_DIR/keys/*.jwk'" "$SOCKD"
  grep -qxF "ExecStartPre=-/bin/chown -R _tang:_tang $TEST_DIR/keys" "$SOCKD"
  ! grep -qF "$DEFDIR" "$SOCKD" "$SVCD"
  [ "$(stat -c %a "$TEST_DIR/keys")" = 750 ]
  grep -qx "tangd-keygen $TEST_DIR/keys" "$W/calls.log"
  [[ "$output" == *"key directory: $TEST_DIR/keys"* ]]
}

@test "--key-dir: existing keys are not made again" {
  mkdir -p "$TEST_DIR/keys"
  touch "$TEST_DIR/keys/a.jwk"
  run bash "$KSS" --name tang-x --key-dir "$TEST_DIR/keys"
  [ "$status" -eq 0 ]
  run grep '^tangd-keygen' "$W/calls.log"
  [ "$status" -ne 0 ]
}

@test "--no-mdns: no avahi file, avahi neither touched, started nor enabled" {
  rm "$BIN/avahi-daemon"
  run bash "$KSS" --name tang-x --no-mdns
  [ "$status" -eq 0 ]
  [ ! -e "$AVS" ]
  run grep -i avahi "$W/calls.log"
  [ "$status" -ne 0 ]
  grep -qx '#host-name=foo' "$HPS_SYSROOT/etc/avahi/avahi-daemon.conf"
}

@test "a missing package is named and refused (3), nothing installed or changed" {
  rm "$BIN/tang-show-keys"
  run bash "$KSS" --name tang-x
  [ "$status" -eq 3 ]
  [[ "$output" == *"tang (tang-show-keys)"* ]]
  [ ! -e "$SOCKD" ]
  run grep -E 'apt|dpkg' "$W/calls.log"
  [ "$status" -ne 0 ]
  state2_make_fakes
  rm "$BIN/avahi-daemon"
  run bash "$KSS" --name tang-x
  [ "$status" -eq 3 ]
  [[ "$output" == *"avahi-daemon"* ]]
  rm "$W/unit.tangd.socket"
  state2_make_fakes
  run bash "$KSS" --name tang-x
  [ "$status" -eq 3 ]
  [[ "$output" == *"package tang is not installed"* ]]
}

@test "usage errors (2): bad port, bad name, relative key dir, unknown option, --status with others" {
  run bash "$KSS" --port 0
  [ "$status" -eq 2 ]
  run bash "$KSS" --port 70000
  [ "$status" -eq 2 ]
  run bash "$KSS" --port x
  [ "$status" -eq 2 ]
  run bash "$KSS" --name 'bad name'
  [ "$status" -eq 2 ]
  run bash "$KSS" --key-dir relative
  [ "$status" -eq 2 ]
  run bash "$KSS" --frob
  [ "$status" -eq 2 ]
  run bash "$KSS" --status --port 81
  [ "$status" -eq 2 ]
  run bash "$KSS" --port
  [ "$status" -eq 2 ]
}

@test "not root: refused (3) unless the test hook is set" {
  run env -u HPS_KEY_SERVER_SETUP_NO_ROOT_CHECK bash "$KSS" --name tang-x
  [ "$status" -eq 3 ]
}

@test "--status: reports the facts and changes nothing" {
  run bash "$KSS" --name tang-x --port 7500 --key-dir "$TEST_DIR/keys"
  find "$HPS_SYSROOT" "$TEST_DIR/keys" | sort > "$TEST_DIR/tree.before"
  : > "$W/calls.log"
  run bash "$KSS" --status
  [ "$status" -eq 0 ]
  [[ "$output" == *"port:          7500"* ]]
  [[ "$output" == *"key dir:       $TEST_DIR/keys"* ]]
  [[ "$output" == *"tang-x advertises _tang._tcp"* ]]
  [[ "$output" == *"http://tang-x.local:7500"* ]]
  [[ "$output" == *"FAKETHUMBPRINT-EXC-2"* ]]
  [[ "$output" == *"enabled, active"* ]]
  find "$HPS_SYSROOT" "$TEST_DIR/keys" | sort > "$TEST_DIR/tree.after"
  cmp -s "$TEST_DIR/tree.before" "$TEST_DIR/tree.after"
  run grep -E '^systemctl (enable|start|restart|daemon-reload|stop)|^tangd-keygen' "$W/calls.log"
  [ "$status" -ne 0 ]
}

@test "--status before any setup: the packaged defaults, no root needed" {
  run env -u HPS_KEY_SERVER_SETUP_NO_ROOT_CHECK bash "$KSS" --status
  [ "$status" -eq 0 ]
  [[ "$output" == *"port:          80"* ]]
  [[ "$output" == *"(the packaged default)"* ]]
  [[ "$output" == *"no service file"* ]]
}

# ---------------------------------------------------------------- state-key-console

console_setup() {
  state2_key k1 11
  state2_init k1
  : > "$W/calls.log"
  cat > "$BIN/systemd-ask-password" <<'FAKE'
#!/usr/bin/env bash
W=${FAKE_WORLD:?}
printf 'systemd-ask-password %s\n' "$*" >> "$W/calls.log"
head -n 1 "$W/pw" > "$W/pw.line" || true
sed -i 1d "$W/pw"
cat "$W/pw.line"
FAKE
  chmod +x "$BIN/systemd-ask-password"
  : > "$W/up"
}

@test "console: a wrong key is asked again, the right one opens the volume, the key is never an argument" {
  console_setup
  state2_key wrong 33
  { base64 -w0 "$KD/wrong"; echo; base64 -w0 "$KD/k1"; echo; } > "$W/pw"
  run timeout 30 bash "$CONSOLE"
  [ "$status" -eq 0 ]
  [ -e "$W/active.hps-state" ]
  grep -q "$TEST_DIR/mnt/state" "$W/mounts"
  [ "$(grep -c '^systemd-ask-password' "$W/calls.log")" -eq 2 ]
  state2_assert_key_not_in_calls k1 wrong
  [[ "$output" != *"$(state2_b64 "$KD/k1")"* ]]
  state2_keydir_gone
}

@test "console: a key of the wrong length is refused without being tried" {
  console_setup
  { head -c 31 "$KD/k1" | base64 -w0; echo; base64 -w0 "$KD/k1"; echo; } > "$W/pw"
  run timeout 30 bash "$CONSOLE"
  [ "$status" -eq 0 ]
  [ "$(grep -c '^cryptsetup open --type luks2' "$W/calls.log")" -eq 1 ]
}

@test "console: ends at once when the volume is already open and mounted" {
  console_setup
  run timeout 30 bash "$SK" open --recovery < <(base64 -w0 "$KD/k1")
  [ "$status" -eq 0 ]
  : > "$W/calls.log"
  run timeout 30 bash "$CONSOLE"
  [ "$status" -eq 0 ]
  run grep '^systemd-ask-password' "$W/calls.log"
  [ "$status" -ne 0 ]
}
