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
  run find "$HPS_SYSROOT/etc" -type f
  [[ "$output" != *"/usr/lib/"* ]]
  [[ "$output" == *"tangd.socket.d/10-hps.conf"* ]]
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
  run grep -E "^systemctl restart" "$W/calls.log"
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

@test "--port moves a key server that is set up on port 80: listener and mDNS move, the keys in the key directory are kept" {
  run bash "$KSS" --name tang-x --key-dir "$TEST_DIR/keys"
  [ "$status" -eq 0 ]
  grep -qx 'ListenStream=80' "$SOCKD"
  printf 'KEYMATERIAL-A\n' > "$TEST_DIR/keys/kept.jwk"
  cp "$TEST_DIR/keys/kept.jwk" "$TEST_DIR/kept.before"
  cp -r "$TEST_DIR/keys" "$TEST_DIR/keys.before"
  : > "$W/calls.log"
  run bash "$KSS" --name tang-x --key-dir "$TEST_DIR/keys" --port 7500
  [ "$status" -eq 0 ]
  grep -qx 'ListenStream=7500' "$SOCKD"
  ! grep -qx 'ListenStream=80' "$SOCKD"
  grep -qx 'systemctl restart tangd.socket' "$W/calls.log"
  grep -q '<port>7500</port>' "$AVS"
  [[ "$output" == *"http://tang-x.local:7500"* ]]
  # no new keys: the key generator is not called and the files are those that were there
  run grep '^tangd-keygen' "$W/calls.log"
  [ "$status" -ne 0 ]
  cmp -s "$TEST_DIR/keys/kept.jwk" "$TEST_DIR/kept.before"
  run diff -r "$TEST_DIR/keys.before" "$TEST_DIR/keys"
  [ "$status" -eq 0 ]
  # the key directory of the service is the same one
  grep -qx "ExecStart=/usr/libexec/tangd $TEST_DIR/keys" "$SVCD"
  # nothing is printed of the key material
  [[ "$output" != *"KEYMATERIAL-A"* ]]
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
  rm -f "$HPS_SYSROOT/usr/lib/systemd/system/tangd.socket"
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


@test "systemd re-reads its units before tangd.socket is asked for: a stale systemctl cat does not mean the package is missing" {
  touch "$W/stale_cat"
  run bash "$KSS" --name tang-x
  [ "$status" -eq 0 ]
  local reload cat
  reload=$(grep -n '^systemctl daemon-reload$' "$W/calls.log" | head -1 | cut -d: -f1)
  cat=$(grep -n '^systemctl cat tangd.socket$' "$W/calls.log" | head -1 | cut -d: -f1)
  [ "$reload" -lt "$cat" ]
}

@test "systemctl cat failing while the unit file exists is not called a missing package" {
  mkdir -p "$TEST_DIR/bin2"
  rm "$W/unit.tangd.socket"
  run bash "$KSS" --name tang-x
  [ "$status" -eq 1 ]
  [[ "$output" == *"although the unit file exists"* ]]
  [[ "$output" != *"not installed"* ]]
  rm "$HPS_SYSROOT/usr/lib/systemd/system/tangd.socket"
  run bash "$KSS" --name tang-x
  [ "$status" -eq 3 ]
  [[ "$output" == *"package tang is not installed"* ]]
}

@test "the thumbprints end with a newline before any later text" {
  run bash "$KSS" --name tang-x
  [ "$status" -eq 0 ]
  [[ "${lines[-1]}" == "FAKETHUMBPRINT-EXC-2" ]]
  run bash "$KSS" --status
  [[ "${lines[-1]}" == "FAKETHUMBPRINT-EXC-2" ]]
  [ -z "$(bash "$KSS" --status | tail -c 1 | tr -d '\n')" ]
}

# ---- a host that runs the boot server: port 80 is the web server's ---------------------------------------------------------

@test "IPS_IMAGE in bootstrap.conf: the default port 80 is refused (3) with one line naming --port, and nothing is changed" {
  mkdir -p "$TEST_DIR/persist"
  printf 'IPS_ADDRESS=192.0.2.5\nIPS_IMAGE=hps-ips:1\n' > "$TEST_DIR/persist/bootstrap.conf"
  export HPS_PERSIST="$TEST_DIR/persist"
  run bash "$KSS" --name tang-x
  [ "$status" -eq 3 ]
  [[ "$output" == *"refused: "*"IPS_IMAGE"*"--port N"*"7500"* ]]
  [ ! -e "$SOCKD" ]
  run bash "$KSS" --name tang-x --port 80
  [ "$status" -eq 3 ]
  [ ! -e "$SOCKD" ]
  run bash "$KSS" --name tang-x --port 7500
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'ListenStream=7500' "$SOCKD"
  # --status is read only and is not refused
  run bash "$KSS" --status
  [ "$status" -eq 0 ]
}

@test "--keep-port: the socket listens on both ports, mDNS and the URL are the new one, the keys are kept; a plain --port drops the kept port" {
  run bash "$KSS" --name tang-x --key-dir "$TEST_DIR/keys"
  [ "$status" -eq 0 ]
  printf 'KEYMATERIAL-A\n' > "$TEST_DIR/keys/kept.jwk"
  cp -r "$TEST_DIR/keys" "$TEST_DIR/keys.before"
  : > "$W/calls.log"
  run bash "$KSS" --name tang-x --key-dir "$TEST_DIR/keys" --port 7500 --keep-port 80
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'ListenStream=' "$SOCKD"
  grep -qx 'ListenStream=7500' "$SOCKD"
  grep -qx 'ListenStream=80' "$SOCKD"
  grep -qx 'systemctl restart tangd.socket' "$W/calls.log"
  grep -q '<port>7500</port>' "$AVS"
  [[ "$output" == *"http://tang-x.local:7500"* ]]
  run grep '^tangd-keygen' "$W/calls.log"
  [ "$status" -ne 0 ]
  run diff -r "$TEST_DIR/keys.before" "$TEST_DIR/keys"
  [ "$status" -eq 0 ]
  run systemctl show tangd.socket -p Listen --value
  [[ "$output" == *":7500 "* ]]
  [[ "$output" == *":80 "* ]]
  run bash "$KSS" --status
  [ "$status" -eq 0 ]
  [[ "$output" == *"port:          7500"* ]]
  [[ "$output" == *"kept port:     80"* ]]
  : > "$W/calls.log"
  run bash "$KSS" --name tang-x --key-dir "$TEST_DIR/keys" --port 7500
  [ "$status" -eq 0 ]
  grep -qx 'ListenStream=7500' "$SOCKD"
  ! grep -qx 'ListenStream=80' "$SOCKD"
  grep -qx 'systemctl restart tangd.socket' "$W/calls.log"
  run diff -r "$TEST_DIR/keys.before" "$TEST_DIR/keys"
  [ "$status" -eq 0 ]
  run bash "$KSS" --status
  [[ "$output" != *"kept port"* ]]
}

@test "--keep-port a second non-80 port: both ports are listened on" {
  run bash "$KSS" --name tang-x --port 7501 --keep-port 7500
  [ "$status" -eq 0 ]
  grep -qx 'ListenStream=7501' "$SOCKD"
  grep -qx 'ListenStream=7500' "$SOCKD"
  run systemctl show tangd.socket -p Listen --value
  [[ "$output" == *":7501 "* && "$output" == *":7500 "* && "$output" != *":80 "* ]]
}

@test "--keep-port: fails (1) when a kept port is not listened on afterwards" {
  touch "$W/listen_stuck80"
  run bash "$KSS" --name tang-x --port 7500 --keep-port 7501
  [ "$status" -eq 1 ]
}

@test "--keep-port refusals (2): equal to --port, bad value, without --port, with --status" {
  local bad
  for bad in "--port 7500 --keep-port 7500" "--port 80 --keep-port 80" "--port 7500 --keep-port 81" "--port 7500 --keep-port 1023" \
    "--port 7500 --keep-port 65536" "--port 7500 --keep-port x" "--port 7500 --keep-port -80" "--port 7500 --keep-port" "--keep-port 80" \
    "--status --keep-port 80"; do
    # shellcheck disable=SC2086  # the words are the test
    run bash "$KSS" --name tang-x $bad
    [ "$status" -eq 2 ] || { echo "$bad: $status"; false; }
  done
  [ ! -e "$SOCKD" ]
}

@test "IPS_IMAGE: --keep-port 80 is allowed, with one note that the boot server cannot start there until port 80 is dropped" {
  mkdir -p "$TEST_DIR/persist"
  printf 'IPS_ADDRESS=192.0.2.5\nIPS_IMAGE=hps-ips:1\n' > "$TEST_DIR/persist/bootstrap.conf"
  export HPS_PERSIST="$TEST_DIR/persist"
  run bash "$KSS" --name tang-x --port 7500 --keep-port 80
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'ListenStream=80' "$SOCKD"
  grep -qx 'ListenStream=7500' "$SOCKD"
  [[ "$output" == *"boot server cannot start on this host until port 80 is dropped with setup --port 7500"* ]]
  [ "$(printf '%s\n' "$output" | grep -c 'cannot start')" -eq 1 ]
  run bash "$KSS" --name tang-x --port 7500
  [ "$status" -eq 0 ]
  [[ "$output" != *"cannot start"* ]]
  ! grep -qx 'ListenStream=80' "$SOCKD"
}

@test "no IPS_IMAGE (a key device, a host with no boot server): port 80 stays the default" {
  mkdir -p "$TEST_DIR/persist"
  printf 'IPS_ADDRESS=192.0.2.5\n' > "$TEST_DIR/persist/bootstrap.conf"
  export HPS_PERSIST="$TEST_DIR/persist"
  run bash "$KSS" --name tang-x
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'ListenStream=80' "$SOCKD"
}

# ---- the record of the role in bootstrap.conf: it is what brings a key server back after a restart ------------------------------

# a deployed host: bootstrap.conf on a fake hps-persist, the key directory beside it
deployed() {
  PERSIST=$TEST_DIR/persist
  mkdir -p "$PERSIST"
  printf 'IPS_ADDRESS=192.0.2.5\nSTATE_KEY=x\n' > "$PERSIST/bootstrap.conf"
  export HPS_PERSIST="$PERSIST"
  KEYS=$PERSIST/tang
}

# a restart of a live-boot host: /etc is in RAM, so every file key-server-setup wrote there is gone
restart_host() {
  rm -rf "$HPS_SYSROOT/etc/systemd/system/tangd.socket.d" "$HPS_SYSROOT/etc/systemd/system/tangd@.service.d" "$HPS_SYSROOT/etc/avahi/services/tang.service"
  rm -f "$W/active_unit.tangd.socket"
}

@test "record: setup with the key directory on hps-persist writes KEY_SERVER, the port, and keeps bootstrap.conf.prev; the other lines are kept" {
  deployed
  run bash "$KSS" --name tang-x --key-dir "$KEYS" --port 7500
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'KEY_SERVER=yes' "$PERSIST/bootstrap.conf"
  grep -qx 'KEY_SERVER_PORT=7500' "$PERSIST/bootstrap.conf"
  ! grep -q 'KEY_SERVER_KEEP_PORT' "$PERSIST/bootstrap.conf"
  grep -qx 'STATE_KEY=x' "$PERSIST/bootstrap.conf"
  [ "$(cat "$PERSIST/bootstrap.conf.prev")" = "$(printf 'IPS_ADDRESS=192.0.2.5\nSTATE_KEY=x')" ]
  # a second run changes nothing in the file, and keeps the first .prev
  cp "$PERSIST/bootstrap.conf" "$TEST_DIR/conf.before"
  run bash "$KSS" --name tang-x --key-dir "$KEYS" --port 7500
  [ "$status" -eq 0 ]
  cmp -s "$TEST_DIR/conf.before" "$PERSIST/bootstrap.conf"
  [ "$(grep -c '^IPS_ADDRESS' "$PERSIST/bootstrap.conf.prev")" -eq 1 ]
  ! grep -q 'KEY_SERVER' "$PERSIST/bootstrap.conf.prev"
}

@test "record: --keep-port is recorded while the move is in progress and the later plain --port drops it" {
  deployed
  run bash "$KSS" --name tang-x --key-dir "$KEYS"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'KEY_SERVER_PORT=80' "$PERSIST/bootstrap.conf"
  run bash "$KSS" --name tang-x --key-dir "$KEYS" --port 7500 --keep-port 80
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'KEY_SERVER_PORT=7500' "$PERSIST/bootstrap.conf"
  grep -qx 'KEY_SERVER_KEEP_PORT=80' "$PERSIST/bootstrap.conf"
  run bash "$KSS" --name tang-x --key-dir "$KEYS" --port 7500
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'KEY_SERVER_PORT=7500' "$PERSIST/bootstrap.conf"
  ! grep -q 'KEY_SERVER_KEEP_PORT' "$PERSIST/bootstrap.conf"
  [ "$(grep -c '^KEY_SERVER=' "$PERSIST/bootstrap.conf")" -eq 1 ]
}

@test "record: nothing is recorded, and one line says so, for another key directory or a host with no bootstrap.conf" {
  deployed
  run bash "$KSS" --name tang-x --key-dir "$TEST_DIR/elsewhere" --port 7500
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"not recorded: the key directory is not $PERSIST/tang"* ]]
  ! grep -q 'KEY_SERVER' "$PERSIST/bootstrap.conf"
  rm -f "$PERSIST/bootstrap.conf"
  run bash "$KSS" --name tang-x --key-dir "$KEYS" --port 7500
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"not recorded: no $PERSIST/bootstrap.conf"* ]]
  [ ! -e "$PERSIST/bootstrap.conf" ]
}

@test "record: after a restart, the call init makes from the record brings the socket, the port and mDNS back and leaves the keys as they were" {
  deployed
  run bash "$KSS" --name tang-x --key-dir "$KEYS" --port 7500
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  printf 'KEYMATERIAL-A\n' > "$KEYS/kept.jwk"
  cp -r "$KEYS" "$TEST_DIR/keys.before"
  restart_host
  [ ! -e "$SOCKD" ]
  : > "$W/calls.log"
  # the call init makes: --key-dir <hps-persist>/tang and the recorded port
  run bash "$KSS" --key-dir "$HPS_PERSIST/tang" --port 7500
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'ListenStream=7500' "$SOCKD"
  [ -f "$SVCD" ]
  grep -q '<port>7500</port>' "$AVS"
  grep -qx 'systemctl enable tangd.socket' "$W/calls.log"
  run grep '^tangd-keygen' "$W/calls.log"
  [ "$status" -ne 0 ]
  run diff -r "$TEST_DIR/keys.before" "$KEYS"
  [ "$status" -eq 0 ]
  [[ "$output" == "" ]]
  # run again in the same boot (a bundle refresh): nothing is rewritten and nothing restarts
  : > "$W/calls.log"
  run bash "$KSS" --key-dir "$HPS_PERSIST/tang" --port 7500
  [ "$status" -eq 0 ]
  [[ "$output" != *"wrote"* ]]
  run grep -E '^systemctl restart' "$W/calls.log"
  [ "$status" -ne 0 ]
  run diff -r "$TEST_DIR/keys.before" "$KEYS"
  [ "$status" -eq 0 ]
}

@test "status: recorded yes with its port, and the kept port of a move" {
  deployed
  run bash "$KSS" --name tang-x --key-dir "$KEYS" --port 7500
  run bash "$KSS" --status
  [ "$status" -eq 0 ]
  [[ "$output" == *"recorded:      yes, port 7500"* ]]
  [[ "$output" != *"kept port)"* ]]
  run bash "$KSS" --name tang-x --key-dir "$KEYS" --port 7500 --keep-port 80
  run bash "$KSS" --status
  [[ "$output" == *"recorded:      yes, port 7500 (and kept port 80)"* ]]
}

@test "status: no record says it will not survive a restart; a host set up before the record has the drop-in and says so, and setup again records it and leaves the keys" {
  deployed
  run bash "$KSS" --status
  [[ "$output" == *"recorded:      no"* ]]
  [[ "$output" != *"will not survive"* ]]
  # a host set up before the record: drop-in, keys, no KEY_SERVER lines (setup with no bootstrap.conf records nothing)
  mv "$PERSIST/bootstrap.conf" "$PERSIST/bootstrap.conf.hold"
  run bash "$KSS" --name tang-x --key-dir "$KEYS" --port 7500
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  mv "$PERSIST/bootstrap.conf.hold" "$PERSIST/bootstrap.conf"
  printf 'KEYMATERIAL-A\n' > "$KEYS/kept.jwk"
  cp -r "$KEYS" "$TEST_DIR/keys.before"
  run bash "$KSS" --status
  [ "$status" -eq 0 ]
  [[ "$output" == *"recorded:      no (it will not survive a restart: run key-server HOST setup)"* ]]
  : > "$W/calls.log"
  run bash "$KSS" --name tang-x --key-dir "$KEYS" --port 7500
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'KEY_SERVER=yes' "$PERSIST/bootstrap.conf"
  grep -qx 'KEY_SERVER_PORT=7500' "$PERSIST/bootstrap.conf"
  run grep '^tangd-keygen' "$W/calls.log"
  [ "$status" -ne 0 ]
  run diff -r "$TEST_DIR/keys.before" "$KEYS"
  [ "$status" -eq 0 ]
  run bash "$KSS" --status
  [[ "$output" == *"recorded:      yes, port 7500"* ]]
}
