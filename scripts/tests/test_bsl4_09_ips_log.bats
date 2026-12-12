#!/usr/bin/env bats
#
# Step 13 (the bootstrap layer): bootstrap/scripts/ips-log, the read-only node script behind `hps-bootstrap ips-log HOST`. It reads the
# newest lines of the container's log tree on the state volume (<state>/srv/hps-log: supervisord.log, ips/<date>.log, ips/<program>/
# <date>.log), bounded and redacted by the rule of bin/hps-log, so that "why did lighttpd exit" is answered without a shell on the host.
# The tree is a FIXTURE; podman is a shim.

load bsl2_helpers

setup() {
  bsl2_setup
  S="$ROOT/bootstrap/scripts/ips-log"
  STATE="$TEST_DIR/state"
  L="$STATE/srv/hps-log"
  mkdir -p "$L/ips/lighttpd" "$L/ips/dnsmasq"
  printf '%s\n' 'STATE_MOUNT=/var/lib/hps-ips' > "$TEST_DIR/persist/bootstrap.conf"
  cat > "$L/supervisord.log" << 'EOF'
2026-12-08 09:00:01,100 INFO supervisord started with pid 1
2026-12-08 09:00:02,200 INFO spawned: 'lighttpd' with pid 20
2026-12-08 09:00:02,900 INFO exited: lighttpd (exit status 255; not expected)
2026-12-08 09:00:03,000 INFO spawned: 'dnsmasq' with pid 21
2026-12-08 09:00:04,000 INFO gave up: lighttpd entered FATAL state, too many start retries too quickly
EOF
  printf '%s\n' 'Dec  7 08:00:00 192.0.2.5 [ips] lighttpd: old day' > "$L/ips/lighttpd/2026-12-07.log"
  printf '%s\n' 'Dec  8 09:00:02 192.0.2.5 [ips] lighttpd: 2026-12-08 09:00:02: (server.c.1234) opening errorlog failed: No such file or directory' \
    'Dec  8 09:00:02 192.0.2.5 [ips] lighttpd: Dec  8 09:00:02 (configfile.c.99) cannot open /srv/hps-resources/certs' > "$L/ips/lighttpd/2026-12-08.log"
  printf '%s\n' 'Dec  8 09:00:03 192.0.2.5 [ips] dnsmasq: started' > "$L/ips/dnsmasq/2026-12-08.log"
  printf '%s\n' 'Dec  8 09:00:00 192.0.2.5 [ips] hps: day file of the other local logs' > "$L/ips/2026-12-08.log"
  : > "$TEST_DIR/storage.conf"
  : > "$TEST_DIR/ips-store-used"
  printf '#!/bin/bash\necho "podman $* | CSC=${CONTAINERS_STORAGE_CONF:-unset}" >> "$TEST_DIR/calls"\necho "container stdout line 1"\necho "container api_key=zzz"\n' > "$TEST_DIR/bin/podman"
  chmod +x "$TEST_DIR/bin/podman"
  export HPS_IPS_DIR="$STATE" HPS_IPSCMD_STATE_MOUNTED=1 HPS_IPS_STORAGE_CONF="$TEST_DIR/storage.conf" HPS_IPSLOG_PODMAN="$TEST_DIR/bin/podman"
  : > "$TEST_DIR/calls"
}

teardown() { bsl2_teardown; }

snap() { (cd "$TEST_DIR" && find state -type f -exec sha256sum {} + | sort -k2; find state -type l -printf '%p -> %l\n' | sort); }

@test "without --program: supervisord.log, the newest ips day file, the programs that have a file, and the container's own output" {
  run bash "$S"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"ips-log: $L lines=50 program=- grep=-"* ]]
  [[ "$output" == *"== supervisord.log =="* ]]
  [[ "$output" == *"exited: lighttpd (exit status 255; not expected)"* ]]
  [[ "$output" == *"entered FATAL state"* ]]
  [[ "$output" == *"== ips/2026-12-08.log =="* ]]
  [[ "$output" == *"day file of the other local logs"* ]]
  [[ "$output" == *"lighttpd 2026-12-08.log "* ]]
  [[ "$output" == *"dnsmasq 2026-12-08.log "* ]]
  [[ "$output" == *"container stdout line 1"* ]]
  # podman is asked through the unit's storage configuration
  grep -q "^podman logs --tail 2000 hps-ips | CSC=$TEST_DIR/storage.conf\$" "$TEST_DIR/calls"
}

@test "--program NAME: the file of that program, newest day first and older ones to make up the lines, and the supervisor's lines that name it" {
  run bash "$S" --program lighttpd
  [ "$status" -eq 0 ]
  [[ "$output" == *"== supervisord.log: lines that name lighttpd =="* ]]
  [[ "$output" == *"exited: lighttpd (exit status 255; not expected)"* ]]
  [[ "$output" != *"spawned: 'dnsmasq'"* ]]
  [[ "$output" == *"== ips/lighttpd"* ]]
  [[ "$output" == *"opening errorlog failed"* ]]
  [[ "$output" == *"cannot open /srv/hps-resources/certs"* ]]
  [[ "$output" == *"lighttpd: old day"* ]]
  [[ "$output" != *"started"* ]]
  # --lines 2 takes the two newest lines only
  run bash "$S" --program lighttpd --lines 2
  [[ "$output" == *"cannot open /srv/hps-resources/certs"* ]]
  [[ "$output" != *"old day"* ]]
  # no podman for a program read
  : > "$TEST_DIR/calls"
  run bash "$S" --program lighttpd
  [ ! -s "$TEST_DIR/calls" ]
}

@test "a program with no file says so and lists those that have one" {
  run bash "$S" --program nosuch
  [ "$status" -eq 0 ]
  [[ "$output" == *"no log of nosuch under ips/"* ]]
  [[ "$output" == *"lighttpd 2026-12-08.log"* ]]
}

@test "a container store that root has not used since the boot is not opened: the files are read, podman is not called" {
  rm -f "$TEST_DIR/ips-store-used"
  printf '#!/bin/bash\nexit 3\n' > "$TEST_DIR/bin/unit-inactive"
  chmod +x "$TEST_DIR/bin/unit-inactive"
  export HPS_IPS_SYSTEMCTL="$TEST_DIR/bin/unit-inactive"
  : > "$TEST_DIR/calls"
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"== supervisord.log =="* ]]
  [[ "$output" == *"the container store has not been used yet since the boot"* ]]
  [ ! -s "$TEST_DIR/calls" ]
}

@test "--grep keeps the lines with the word, case-insensitively, after redaction" {
  run bash "$S" --program lighttpd --grep ERRORLOG
  [ "$status" -eq 0 ]
  [[ "$output" == *"opening errorlog failed"* ]]
  [[ "$output" != *"cannot open"* ]]
  run bash "$S" --grep fatal
  [[ "$output" == *"entered FATAL state"* ]]
  [[ "$output" != *"started with pid"* ]]
}

@test "--lines is 1 to 500: other values, an unsafe program or grep word and an unknown option are refused as usage, and write nothing" {
  before=$(snap)
  for a in "--lines 0" "--lines 501" "--lines x" "--lines -1" "--program ../x" "--program a/b" "--program a_b;c" "--grep a;b" "--grep a\$b" "--bogus" "--lines"; do
    # shellcheck disable=SC2086
    run bash "$S" $a
    [ "$status" -eq 2 ] || { echo "$a: $status"; return 1; }
  done
  run bash "$S" --lines 500
  [ "$status" -eq 0 ]
  [ "$before" == "$(snap)" ]
}

@test "refused: the state volume is not mounted, a STATE_MOUNT that is not an absolute path" {
  HPS_IPSCMD_STATE_MOUNTED=0 run bash "$S"
  [ "$status" -eq 3 ]
  [[ "$output" == *"refused: the state volume is not mounted"* ]]
  unset HPS_IPS_DIR
  printf 'STATE_MOUNT=/var/../x\n' > "$TEST_DIR/persist/bootstrap.conf"
  run bash "$S"
  [ "$status" -eq 3 ]
  [[ "$output" == *"STATE_MOUNT is an absolute path"* ]]
}

@test "a state volume with no log tree says so and exits 0" {
  rm -rf "$L"
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no log tree at $L"* ]]
}

@test "a line that names a secret, a PEM marker, an operator token or 64 hex digits is [redacted]; nothing else is" {
  printf '%s\n' 'Dec  8 09:00:05 x lighttpd: ssl.privkey = /x' \
    'Dec  8 09:00:05 x lighttpd: -----BEGIN PRIVATE KEY-----' \
    'Dec  8 09:00:05 x lighttpd: hpsop_abc123' \
    "Dec  8 09:00:05 x lighttpd: $(printf 'ab%.0s' {1..32})" \
    'Dec  8 09:00:05 x lighttpd: api_key=1234' \
    'Dec  8 09:00:05 x lighttpd: password rejected' \
    'Dec  8 09:00:05 x lighttpd: a monkey and keys are fine' > "$L/ips/lighttpd/2026-12-09.log"
  run bash "$S" --program lighttpd --lines 7
  [ "$status" -eq 0 ]
  [[ "$output" == *"ssl.privkey = /x"* ]]
  [[ "$output" != *"BEGIN"* ]]
  [[ "$output" != *"hpsop_"* ]]
  [[ "$output" != *"abababab"* ]]
  [[ "$output" != *"1234"* ]]
  [[ "$output" != *"rejected"* ]]
  [[ "$output" == *"a monkey and keys are fine"* ]]
  [ "$(grep -c '^\[redacted\]$' <<< "$output")" -eq 5 ]
  # the container's own output is redacted too
  run bash "$S"
  [[ "$output" != *"zzz"* ]]
  [[ "$output" == *"container stdout line 1"* ]]
}

@test "bounds: a file is read from its end, a cut line is dropped, a long line is cut, and the whole output is limited" {
  for i in $(seq 1 3000); do printf 'line number %05d of the lighttpd log with some padding to make the file big\n' "$i"; done > "$L/ips/lighttpd/2026-12-10.log"
  run bash "$S" --program lighttpd --lines 500
  [ "$status" -eq 0 ]
  [[ "$output" == *"line number 03000"* ]]
  [[ "$output" != *"line number 02000"* ]]
  [ "$(grep -c '^line number' <<< "$output")" -eq 500 ]
  # a read limit smaller than the file: the first (cut) line is dropped; every line printed is whole
  HPS_IPSLOG_BYTES=1000 run bash "$S" --program lighttpd --lines 500
  [ "$(grep -c '^line number' <<< "$output")" -le 14 ]
  ! grep -q '^[^l=(].*of the lighttpd log' <<< "$output" || { echo "a partial line"; return 1; }
  # a line of 2000 characters is cut at 500
  printf 'L%.0s' $(seq 1 2000) > "$L/ips/dnsmasq/2026-12-11.log"
  printf '\n' >> "$L/ips/dnsmasq/2026-12-11.log"
  run bash "$S" --program dnsmasq --lines 1
  [ "$(grep -c '^LLLL' <<< "$output")" -eq 1 ]
  [ "$(grep '^LLLL' <<< "$output" | head -n 1 | wc -c)" -le 502 ]
}

@test "a link is never followed: a link to a file outside the tree, a link as a directory, and a link as the tree" {
  printf 'outside secret-free line\n' > "$TEST_DIR/outside.log"
  ln -s "$TEST_DIR/outside.log" "$L/ips/lighttpd/2026-12-12.log"
  mkdir -p "$TEST_DIR/outdir"
  printf 'from the linked directory\n' > "$TEST_DIR/outdir/2026-12-12.log"
  ln -s "$TEST_DIR/outdir" "$L/ips/linked"
  run bash "$S" --program lighttpd --lines 100
  [[ "$output" != *"outside secret-free line"* ]]
  [[ "$output" == *"opening errorlog failed"* ]]
  run bash "$S" --program linked
  [[ "$output" != *"from the linked directory"* ]]
  [[ "$output" == *"no log of linked under ips/"* ]]
  rm -rf "$L"
  mkdir -p "$STATE/srv"
  ln -s "$TEST_DIR/outdir" "$L"
  run bash "$S"
  [[ "$output" == *"no log tree at $L"* ]]
}

@test "the script changes nothing on the state volume" {
  before=$(snap)
  run bash "$S"
  run bash "$S" --program lighttpd --grep exited
  [ "$before" == "$(snap)" ]
}

@test "ips-log is in the allowlist with the bootstrap profile and no input, and is executable" {
  grep -qx 'ips-log profile=bootstrap' "$ROOT/bootstrap/allowlist"
  [ -x "$S" ]
}
