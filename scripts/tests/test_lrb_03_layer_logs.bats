#!/usr/bin/env bats
#
# The layer's logs (docs/BOOTSTRAP.md "The layer's logs"): hps-log-forward.service sends the journal of the layer's own units to the boot
# server's syslog (bootstrap/lib/hps-log-forward, bootstrap/lib/hps-log-send, bootstrap/units/hps-log-forward.service), and init starts it.
# journalctl is a shim, the boot server is a listener of this test on 127.0.0.1, systemctl and the rest are shims. No network, no root.
#   the bundle holds the three files; init starts the unit at a boot, leaves it at a refresh, restarts it when a file changed
#   the lines: RFC 3164, the journal's facility and priority, the host name of bootstrap.conf, one line per entry
#   the units: the layer's own, each of which exists in the bundle (or is the image's or systemd's)
#   the target: IPS_ADDRESS, hps.ips= when there is no conf; on a host that has a boot server image BOTH its container and the outer boot server
#     (each with its own connection, each bound to HOST_ADDRESS), one of them down does not stop the other, and the status file says which
#   a refresh over a bundle that had no forwarder: the unit is written, systemd told, the unit started (real-host fixes, 9 December 2026)
#   no boot server: the lines wait and arrive when one answers; a stop with no answer gives up; nothing blocks
#   what is never sent: a key, a token, a PEM marker, 64 hex digits; and the rate limit

bats_require_minimum_version 1.5.0

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/lrb-03.XXXXXX")"
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export TEST_DIR ROOT
  export CALLS="$TEST_DIR/calls.log"
  : > "$CALLS"
  export HPS_RUN_DIR="$TEST_DIR/run"
  export HPS_ROOT="$TEST_DIR/root"
  export HPS_CMDLINE="$TEST_DIR/cmdline"
  export HPS_PERSIST="$TEST_DIR/persist"
  export HPS_CONSOLE="$TEST_DIR/console"
  export HPS_LOG_STATUS="$TEST_DIR/log-forward.status" HPS_LOG_STATUS_EVERY=0
  export HPS_PATH_EXTRA="$TEST_DIR/bin"
  export HPS_TIMESYNC_DIR="$TEST_DIR/timesyncd.d" HPS_TIMESYNC_NO_RESTART=1
  export HPS_NAGIOS_CHECK="$TEST_DIR/pkg/nagios-check/nagios-check.pl"
  export HPS_STD_PLUGINS="$TEST_DIR/pkg/std"
  mkdir -p "$TEST_DIR/bin" "$TEST_DIR/persist" "$HPS_ROOT/etc/ctrl-exec-agent" "$TEST_DIR/active" "$HPS_RUN_DIR"
  printf '# agent\nport = 7443\n\n[profile default]\nrun_as = nobody\n' > "$HPS_ROOT/etc/ctrl-exec-agent/agent.conf"
  printf 'IPS_ADDRESS=10.9.9.9\nHOST_NAME=bsl1\n' > "$HPS_PERSIST/bootstrap.conf"
  echo "BOOT_IMAGE=/slots/1/vmlinuz boot=live hps.ips=10.9.9.9 hps.mac=aa:bb:cc:dd:ee:ff hps.bundle=kept" > "$HPS_CMDLINE"
  shims
  unpack_layer
}

teardown() {
  if [[ -f "$TEST_DIR/listener.pid" ]]; then kill "$(cat "$TEST_DIR/listener.pid")" 2> /dev/null || true; fi
  if [[ -f "$TEST_DIR/listeners.pid" ]]; then
    while read -r p; do kill "$p" 2> /dev/null || true; done < "$TEST_DIR/listeners.pid"
  fi
  rm -rf "$TEST_DIR"
}

shims() {
  local b="$TEST_DIR/bin"
  printf '#!/bin/bash\necho "curl $*" >> "$CALLS"\nexit 22\n' > "$b/curl"
  cat > "$b/systemctl" << 'F'
#!/bin/bash
echo "systemctl $*" >> "$CALLS"
verb=""
for a in "$@"; do
  case "$a" in -*) ;; *) verb="$a"; break ;; esac
done
case "$verb" in
  is-active) u="${@: -1}"; [[ -e "$TEST_DIR/active/$u" ]] ;;
  start | restart) for a in "$@"; do case "$a" in *.service | *.target | *.timer) touch "$TEST_DIR/active/$a" ;; esac; done ;;
  *) exit 0 ;;
esac
F
  for s in networkctl systemd-run chown chgrp; do
    printf '#!/bin/bash\necho "%s $*" >> "$CALLS"\nexit 0\n' "$s" > "$b/$s"
  done
  # journalctl: records its arguments, prints the entries of $TEST_DIR/journal.json
  cat > "$b/journalctl" << 'F'
#!/bin/bash
echo "journalctl $*" >> "$CALLS"
cat "$TEST_DIR/journal.json"
F
  chmod +x "$b"/*
}

unpack_layer() {
  source "$ROOT/lib/functions.d/node-bundle-functions.sh"
  hps_log() { :; }
  node_bundle_tar "$ROOT" layer > "$TEST_DIR/bundle.tgz"
  mkdir -p "$HPS_RUN_DIR/b/x"
  tar -xzf "$TEST_DIR/bundle.tgz" -C "$HPS_RUN_DIR/b/x"
  ln -sfn b/x "$HPS_RUN_DIR/bundle"
  BUNDLE="$HPS_RUN_DIR/b/x"
}

# entry <facility> <priority> <identity> <pid> <message> [host]: one journal entry, as journalctl -o json prints it
entry() {
  jq -nc --arg f "$1" --arg p "$2" --arg i "$3" --arg pid "$4" --arg m "$5" --arg h "${6:-debian}" \
    '{__REALTIME_TIMESTAMP: "1796810400000000", SYSLOG_FACILITY: $f, PRIORITY: $p, SYSLOG_IDENTIFIER: $i, _PID: $pid, _HOSTNAME: $h, MESSAGE: $m}'
}

# the forward, read once, into a file instead of the boot server
forward_once() {
  HPS_LOG_ONCE=1 HPS_JOURNALCTL="$TEST_DIR/bin/journalctl" HPS_LOG_OUT="$TEST_DIR/out" run bash "$BUNDLE/lib/hps-log-forward"
}

# listen_start: a boot server's port on 127.0.0.1 that files what arrives in $TEST_DIR/received; the port is in $TEST_DIR/port
listen_start() {
  cat > "$TEST_DIR/listener.pl" << 'F'
use strict; use warnings; use IO::Socket::INET;
my ($dir, $want) = @ARGV;
my $s = IO::Socket::INET->new(Listen => 5, LocalAddr => '127.0.0.1', LocalPort => $want, Proto => 'tcp', ReuseAddr => 1) or die "listen: $!";
open(my $p, '>', "$dir/port") or die; print $p $s->sockport, "\n"; close $p;
open(my $o, '>>', "$dir/received") or die; $o->autoflush(1);
while (my $c = $s->accept) { while (my $l = <$c>) { print $o $l } close $c }
F
  perl "$TEST_DIR/listener.pl" "$TEST_DIR" "${1:-0}" > /dev/null 2>&1 3>&- &
  echo $! > "$TEST_DIR/listener.pid"
  local i
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    [[ -s "$TEST_DIR/port" ]] && return 0
    sleep 0.25
  done
  return 1
}

# ---- the bundle and init -----------------------------------------------------------------------------------------------------

@test "the layer bundle holds the forwarder, its sender and its unit" {
  [ -x "$BUNDLE/lib/hps-log-forward" ] && [ -x "$BUNDLE/lib/hps-log-send" ]
  [ -f "$BUNDLE/units/hps-log-forward.service" ]
  [ "$(head -1 "$BUNDLE/lib/hps-log-forward")" = "#!/usr/bin/env bash" ]
  [ "$(head -1 "$BUNDLE/lib/hps-log-send")" = "#!/usr/bin/perl" ]
}

@test "the unit orders nothing before it, waits for nothing, and stops as the node's forwarder does" {
  u="$ROOT/bootstrap/units/hps-log-forward.service"
  ! grep -Eq '^(Before|Requires|RequiredBy|Wants)=' "$u"
  grep -qx 'KillMode=mixed' "$u"
  grep -qx 'TimeoutStopSec=15' "$u"
  grep -qx 'Restart=on-failure' "$u"
  grep -qx 'ExecStart=/usr/bin/bash /usr/local/lib/hps-bootstrap/hps-log-forward' "$u"
}

@test "init at a boot: the unit is written, the scripts are linked, the unit is started without waiting" {
  run bash "$BUNDLE/init" boot
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(readlink "$HPS_ROOT/usr/local/lib/hps-bootstrap/hps-log-forward")" = "$HPS_RUN_DIR/bundle/lib/hps-log-forward" ]
  [ "$(readlink "$HPS_ROOT/usr/local/lib/hps-bootstrap/hps-log-send")" = "$HPS_RUN_DIR/bundle/lib/hps-log-send" ]
  grep -qx 'systemctl start --no-block hps-log-forward.service' "$CALLS"
  [ -f "$HPS_RUN_DIR/log-forward.stamp" ]
}

@test "init at a refresh leaves a running forwarder alone, and restarts it when a file of it changed" {
  bash "$BUNDLE/init" boot > /dev/null 2>&1
  : > "$CALLS"
  run bash "$BUNDLE/init" refresh
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"hps-log-forward: unchanged and running"* ]]
  ! grep -q 'hps-log-forward.service' "$CALLS"
  printf '# a fix\n' >> "$BUNDLE/lib/hps-log-send"
  : > "$CALLS"
  run bash "$BUNDLE/init" refresh
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'systemctl restart --no-block hps-log-forward.service' "$CALLS"
}

@test "init on a host with no boot server address says so and starts nothing" {
  rm -f "$HPS_PERSIST/bootstrap.conf"
  echo "BOOT_IMAGE=/slots/1/vmlinuz boot=live" > "$HPS_CMDLINE"
  run bash "$BUNDLE/init" local
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"the journal stays local"* ]]
  ! grep -q 'hps-log-forward.service' "$CALLS"
}

# ---- the units and the lines ---------------------------------------------------------------------------------------------------

@test "the forwarder follows the layer's units: the host VMs, the cluster VM, the boot server, the bridges, init, the unlock, the agent" {
  entry 3 6 systemd 1 'Started hps-host-vm@a.service.' > "$TEST_DIR/journal.json"
  forward_once
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  j="$(grep '^journalctl' "$CALLS")"
  for u in 'hps-host-vm@*' hps-cluster-vm hps-ips hps-ips-float hps-bridges hps-network hps-layer-init hps-reserve-refresh hps-state-unlock hps-agent-pair ctrl-exec-agent ctrl-exec-executor kernel-command-line hps-refresh hps-log-forward; do
    [[ "$j" == *" -u $u "* || "$j" == *" -u $u" ]] || { echo "no -u $u in: $j"; return 1; }
  done
  [[ "$j" == *"-b "* ]]
}

@test "each hps unit the forwarder names is in the bundle (the rest are the image's and systemd's)" {
  for u in hps-cluster-vm hps-ips hps-ips-float hps-bridges hps-network hps-layer-init hps-reserve-refresh hps-state-unlock hps-agent-pair hps-log-forward; do
    [ -f "$BUNDLE/units/$u.service" ] || { echo "no $u.service"; return 1; }
  done
  [ -f "$BUNDLE/units/hps-host-vm@.service" ]
  grep -q "hps-refresh" "$ROOT/node-manager/bundle/actions/bundle-refresh"
}

@test "a line is RFC 3164 with the journal's facility and priority, the host name of bootstrap.conf, one line per entry" {
  { entry 3 3 hps-host-vm 4242 'vm-start: it failed'; entry 1 6 init 7 $'two\nlines'; } > "$TEST_DIR/journal.json"
  forward_once
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(sed -n 1p "$TEST_DIR/out")" = '<27>Dec  9 10:00:00 bsl1 hps-host-vm[4242]: vm-start: it failed' ]
  [ "$(sed -n 2p "$TEST_DIR/out")" = '<14>Dec  9 10:00:00 bsl1 init[7]: two lines' ]
  [ "$(wc -l < "$TEST_DIR/out")" -eq 2 ]
}

@test "without HOST_NAME the journal's host name is kept" {
  printf 'IPS_ADDRESS=10.9.9.9\n' > "$HPS_PERSIST/bootstrap.conf"
  entry 3 6 init 7 hello nodeX > "$TEST_DIR/journal.json"
  forward_once
  [ "$(cat "$TEST_DIR/out")" = '<30>Dec  9 10:00:00 nodeX init[7]: hello' ]
}

# ---- what is never sent -----------------------------------------------------------------------------------------------------

@test "a key, a token, a PEM marker and 64 hexadecimal digits are not sent" {
  hex="$(printf 'ab%.0s' $(seq 32))"
  {
    entry 3 6 state-key 1 'open and mounted at /var/lib/hps-ips'
    entry 3 6 state-key 2 "key $hex"
    entry 3 6 state-key 3 'KEY=abc'
    entry 3 6 agent-setup 4 'token=abcdef'
    entry 3 6 agent-setup 5 '-----BEGIN PRIVATE KEY-----'
    entry 3 6 ips-op 6 'hpsop_Abcdef123456 used'
    entry 3 6 state-key 9 'to open it, log in on the console and run: state-key open --recovery (the recovery key: shown once)'
    entry 3 6 state-key 7 'RECOVERY aGVsbG8gd29ybGQgdGhpcyBpcyBhIDMyIGJ5dGUga2V5IQ1234=='
    entry 3 6 disk 8 'using /dev/disk/by-id/ata-HPE_MK000480GWCEV_S1234567890'
  } > "$TEST_DIR/journal.json"
  forward_once
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(grep -c '\[redacted\]' "$TEST_DIR/out")" -eq 6 ]
  ! grep -q "$hex" "$TEST_DIR/out"
  ! grep -q 'abcdef\|BEGIN\|hpsop_\|aGVsbG8' "$TEST_DIR/out"
  grep -q 'open and mounted at /var/lib/hps-ips' "$TEST_DIR/out"
  grep -q 'the recovery key: shown once' "$TEST_DIR/out"
  grep -q 'ata-HPE_MK000480GWCEV_S1234567890' "$TEST_DIR/out"
}

@test "the units that are forwarded print no key or pairing code: state-key open and the pairing say 'never shown' or print none" {
  # state-key open: the key is in /run/hps-state-key only; its log lines never carry it
  grep -q 'No secret is on the kernel line' "$ROOT/bootstrap/scripts/bootstrap-agent"
  grep -q 'state-key never writes a key to a log' "$ROOT/bootstrap/units/hps-state-unlock.service"
}

@test "the rate limit drops the excess, counts it, and says so once" {
  : > "$TEST_DIR/journal.json"
  for i in 1 2 3 4 5 6 7 8 9 10; do entry 3 6 init "$i" "line $i" >> "$TEST_DIR/journal.json"; done
  HPS_LOG_RATE_MAX=4 forward_once
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(grep -c 'init\[' "$TEST_DIR/out")" -eq 4 ]
  [ "$(grep -c 'were dropped by the rate limit' "$TEST_DIR/out")" -eq 1 ]
  grep -q '6 line(s) were dropped by the rate limit of 4 in 10s' "$TEST_DIR/out"
}

# ---- the boot server: where, and when it does not answer ---------------------------------------------------------------------------

send() { # <conf text>: the bootstrap.conf of the test
  printf '%s' "$1" > "$HPS_PERSIST/bootstrap.conf"
}

@test "the lines go to IPS_ADDRESS of bootstrap.conf over TCP" {
  listen_start
  send "IPS_ADDRESS=127.0.0.1
HOST_NAME=bsl1
"
  printf '%s\001%s\001%s\001%s\001%s\n' 30 'Dec  9 10:00:00' debian tag 'hello' > "$TEST_DIR/in"
  HPS_LOG_PORT="$(cat "$TEST_DIR/port")" run perl "$BUNDLE/lib/hps-log-send" < "$TEST_DIR/in"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  sleep 0.3
  [ "$(cat "$TEST_DIR/received")" = '<30>Dec  9 10:00:00 bsl1 tag: hello' ]
}

# listen_at <address> <port> <file>: a boot server's port on <address> (127.x on the test host); each connection's lines are filed as "SRC=<peer> <line>"
listen_at() {
  cat > "$TEST_DIR/listener-at.pl" << 'F'
use strict; use warnings; use IO::Socket::INET;
my ($addr, $port, $file) = @ARGV;
my $s = IO::Socket::INET->new(Listen => 5, LocalAddr => $addr, LocalPort => $port, Proto => 'tcp', ReuseAddr => 1) or die "listen $addr:$port: $!";
open(my $o, '>>', $file) or die; $o->autoflush(1);
while (my $c = $s->accept) { my $peer = $c->peerhost; while (my $l = <$c>) { print $o "SRC=$peer $l" } close $c }
F
  perl "$TEST_DIR/listener-at.pl" "$1" "$2" "$3" > /dev/null 2>&1 3>&- &
  echo $! >> "$TEST_DIR/listeners.pid"
  sleep 0.5
}

free_port() {
  perl -MIO::Socket::INET -e 'my $s = IO::Socket::INET->new(Listen => 1, LocalAddr => "127.0.0.1", Proto => "tcp") or die; print $s->sockport'
}

one_line() { # <text>: the input of the sender, one line
  printf '%s\001%s\001%s\001%s\001%s\n' 30 'Dec  9 10:00:00' h tag "$1" > "$TEST_DIR/in"
}

@test "a host that holds a boot server image sends to BOTH its container and the outer boot server, each bound to HOST_ADDRESS" {
  port="$(free_port)"
  listen_at 127.0.0.1 "$port" "$TEST_DIR/inner"
  listen_at 127.0.0.2 "$port" "$TEST_DIR/outer"
  send "IPS_ADDRESS=127.0.0.2
IPS_IMAGE=hps-ips:1
IPS_CONTAINER_ADDRESS=127.0.0.1/24
HOST_ADDRESS=127.0.0.3/24
"
  one_line 'to both'
  HPS_LOG_PORT="$port" run timeout 60 perl "$BUNDLE/lib/hps-log-send" < "$TEST_DIR/in"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  sleep 0.5
  [ "$(cat "$TEST_DIR/inner")" = 'SRC=127.0.0.3 <30>Dec  9 10:00:00 h tag: to both' ]
  [ "$(cat "$TEST_DIR/outer")" = 'SRC=127.0.0.3 <30>Dec  9 10:00:00 h tag: to both' ]
}

@test "the outer boot server alone (no image) and the container alone (the same address) are one target each" {
  port="$(free_port)"
  listen_at 127.0.0.1 "$port" "$TEST_DIR/inner"
  send "IPS_ADDRESS=127.0.0.1
IPS_IMAGE=hps-ips:1
IPS_CONTAINER_ADDRESS=127.0.0.1/24
"
  one_line 'once'
  HPS_LOG_PORT="$port" run timeout 60 perl "$BUNDLE/lib/hps-log-send" < "$TEST_DIR/in"
  sleep 0.5
  [ "$(grep -c 'tag: once' "$TEST_DIR/inner")" -eq 1 ]
  [ "$(grep -c '^target=' "$TEST_DIR/log-forward.status")" -eq 1 ]
}

@test "the outer boot server down: the container still gets the lines, the status says which target dropped them and why" {
  port="$(free_port)"
  listen_at 127.0.0.1 "$port" "$TEST_DIR/inner"
  send "IPS_ADDRESS=127.0.0.2
IPS_IMAGE=hps-ips:1
IPS_CONTAINER_ADDRESS=127.0.0.1/24
"
  { one_line 'first'; cat "$TEST_DIR/in"; one_line 'second'; cat "$TEST_DIR/in"; } > "$TEST_DIR/in2"
  HPS_LOG_PORT="$port" run timeout 60 perl "$BUNDLE/lib/hps-log-send" < "$TEST_DIR/in2"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  sleep 0.5
  [ "$(wc -l < "$TEST_DIR/inner")" -eq 2 ]
  st="$TEST_DIR/log-forward.status"
  grep -qx 'schema=hps-log-forward-status/1' "$st"
  grep -qx 'sent=2' "$st"
  grep -qx 'dropped=2' "$st"
  grep -q "^target=127.0.0.1 port=$port role=container state=up sent=2 dropped=0\$" "$st"
  grep -q "^target=127.0.0.2 port=$port role=outer state=down sent=0 dropped=2\$" "$st"
  grep -q "^last_error=127.0.0.2:$port .*Connection refused" "$st"
}

@test "the status file is rewritten at most every 10 s by default, by rename, and holds no line text" {
  port="$(free_port)"
  listen_at 127.0.0.1 "$port" "$TEST_DIR/inner"
  send "IPS_ADDRESS=127.0.0.1
"
  one_line 'secretless text'
  HPS_LOG_STATUS_EVERY=10 HPS_LOG_PORT="$port" run timeout 60 perl "$BUNDLE/lib/hps-log-send" < "$TEST_DIR/in"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  # the first write is at the start, the line comes less than 10 s later: the file still says sent=0
  grep -qx 'sent=0' "$TEST_DIR/log-forward.status"
  ! grep -q 'secretless' "$TEST_DIR/log-forward.status"
  grep -q 'every\|HPS_LOG_STATUS_EVERY' "$BUNDLE/lib/hps-log-send"
  [ -z "$(ls "$TEST_DIR" | grep 'log-forward.status\.')" ]
}

@test "the forwarder tells the sender where the status file is" {
  grep -q 'export HPS_LOG_STATUS=' "$BUNDLE/lib/hps-log-forward"
}

@test "a refresh over a bundle that had no forwarder writes the unit, tells systemd, then starts it" {
  # the host runs an older bundle: no unit file, no stamp, no unit active
  [ ! -e "$HPS_ROOT/run/systemd/system/hps-log-forward.service" ]
  [ ! -e "$HPS_RUN_DIR/log-forward.stamp" ]
  run bash "$BUNDLE/init" refresh
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ -f "$HPS_ROOT/run/systemd/system/hps-log-forward.service" ]
  reload="$(grep -n '^systemctl daemon-reload' "$CALLS" | head -n 1 | cut -d: -f1)"
  start="$(grep -n '^systemctl start --no-block hps-log-forward.service' "$CALLS" | head -n 1 | cut -d: -f1)"
  [ -n "$reload" ] && [ -n "$start" ]
  [ "$reload" -lt "$start" ]
  [ -f "$HPS_RUN_DIR/log-forward.stamp" ]
}

@test "a refresh starts a forwarder that is installed and stopped" {
  bash "$BUNDLE/init" boot > /dev/null 2>&1
  rm -f "$TEST_DIR/active/hps-log-forward.service"
  : > "$CALLS"
  run bash "$BUNDLE/init" refresh
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'systemctl start --no-block hps-log-forward.service' "$CALLS"
}

@test "the layer bundle a boot server packs carries the forwarder, the sender and the unit, at the paths the unit runs" {
  tar -tzf "$TEST_DIR/bundle.tgz" > "$TEST_DIR/bundle.list"
  grep -qx './lib/hps-log-forward' "$TEST_DIR/bundle.list"
  grep -qx './lib/hps-log-send' "$TEST_DIR/bundle.list"
  grep -qx './units/hps-log-forward.service' "$TEST_DIR/bundle.list"
  grep -q '"\$b/lib/hps-log-forward" "\$b/lib/hps-log-send"' "$ROOT/lib/functions.d/node-bundle-functions.sh"
}

@test "the boot server files a line from an address no host has: the rule for every remote line has no registry condition" {
  # lib/functions.d/create-config-rsyslog.sh: all non-local lines go to <log>/<source address>/<date>.log, whoever the sender is
  grep -q 'Route all remote logs to from-ip' "$ROOT/lib/functions.d/create-config-rsyslog.sh"
  grep -q 'if \\$fromhost-ip != "127.0.0.1" then {' "$ROOT/lib/functions.d/create-config-rsyslog.sh"
  grep -q '%fromhost-ip%/' "$ROOT/lib/functions.d/create-config-rsyslog.sh"
}

@test "with no bootstrap.conf the address is hps.ips= of the kernel line" {
  listen_start
  rm -f "$HPS_PERSIST/bootstrap.conf"
  echo "boot=live hps.ips=127.0.0.1 hps.mac=aa" > "$HPS_CMDLINE"
  printf '%s\001%s\001%s\001%s\001%s\n' 30 'Dec  9 10:00:00' h tag 'by cmdline' > "$TEST_DIR/in"
  HPS_LOG_PORT="$(cat "$TEST_DIR/port")" run timeout 60 perl "$BUNDLE/lib/hps-log-send" < "$TEST_DIR/in"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  sleep 0.3
  grep -q 'h tag: by cmdline' "$TEST_DIR/received"
}

@test "no boot server answering: the lines wait, nothing is lost, and they arrive when one answers" {
  send "IPS_ADDRESS=127.0.0.1
"
  # find a free port, then do not listen on it yet
  port="$(perl -MIO::Socket::INET -e 'my $s = IO::Socket::INET->new(Listen => 1, LocalAddr => "127.0.0.1", Proto => "tcp") or die; print $s->sockport')"
  { printf '%s\001%s\001%s\001%s\001%s\n' 30 'Dec  9 10:00:00' h tag 'first'; printf '%s\001%s\001%s\001%s\001%s\n' 30 'Dec  9 10:00:01' h tag 'second'; } > "$TEST_DIR/in"
  HPS_LOG_PORT="$port" HPS_LOG_RETRY=1 perl "$BUNDLE/lib/hps-log-send" < "$TEST_DIR/in" > "$TEST_DIR/send.out" 2> "$TEST_DIR/send.err" 3>&- &
  sender=$!
  sleep 2
  kill -0 "$sender"
  grep -q "does not answer: lines wait in the journal" "$TEST_DIR/send.err"
  [ "$(grep -c 'does not answer' "$TEST_DIR/send.err")" -eq 1 ]
  [ ! -s "$TEST_DIR/received" ]
  listen_start "$port"
  wait "$sender"
  sleep 0.3
  [ "$(wc -l < "$TEST_DIR/received")" -eq 2 ]
  grep -q 'tag: first' "$TEST_DIR/received"
  grep -q 'tag: second' "$TEST_DIR/received"
  grep -q "connected to 127.0.0.1:$port" "$TEST_DIR/send.err"
}

@test "a stop with no boot server giving an answer gives the held line up after 5 s and exits" {
  send "IPS_ADDRESS=127.0.0.1
"
  port="$(perl -MIO::Socket::INET -e 'my $s = IO::Socket::INET->new(Listen => 1, LocalAddr => "127.0.0.1", Proto => "tcp") or die; print $s->sockport')"
  printf '%s\001%s\001%s\001%s\001%s\n' 30 'Dec  9 10:00:00' h tag 'held' > "$TEST_DIR/in"
  : > "$TEST_DIR/stop"
  HPS_LOG_STOPFILE="$TEST_DIR/stop" HPS_LOG_PORT="$port" HPS_LOG_RETRY=1 run timeout 60 perl "$BUNDLE/lib/hps-log-send" < "$TEST_DIR/in"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"dropped"* ]]
}

@test "the forwarder with no boot server does not block: it runs in its own unit, nothing waits for it" {
  # init starts it with --no-block and orders nothing on it
  grep -q 'run systemctl start --no-block hps-log-forward.service' "$ROOT/bootstrap/init"
  ! grep -rn 'hps-log-forward' "$ROOT/bootstrap/units" | grep -v 'hps-log-forward.service:'
}
