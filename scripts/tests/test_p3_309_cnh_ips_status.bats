#!/usr/bin/env bats
#
# cnh-ips-status: read-only; ready only when hps-ips.service is active, UDP 67 and 69 are bound on the
# IPS address of ips.env (or the wildcard) and the HTTP boot path answers 200 with a body there.

bats_require_minimum_version 1.5.0
load p2_30_helpers
load p3_171_helpers

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-309.XXXXXX")"
  export TEST_DIR
  p3_171_setup
  I="$HPS_CNH_ROOT/var/lib/hps-ips"
  mkdir -p "$I"
  printf 'IMAGE=localhost/x:latest\nIFACE=ens4\nADDRESS=127.0.0.1/24\n' > "$I/ips.env"
  export HPS_PROC_NET_UDP="$TEST_DIR/udp"
  udp 0100007F:0043 0100007F:0045
  HTTP_PID=""
}

teardown() {
  [[ -z "$HTTP_PID" ]] || kill "$HTTP_PID" 2> /dev/null || true
  rm -rf "$TEST_DIR"
}

# udp <local address:port>...: a /proc/net/udp with those sockets.
udp() {
  local a
  printf '  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode ref pointer drops\n' > "$HPS_PROC_NET_UDP"
  for a in "$@"; do
    printf '  1: %s 00000000:0000 07 00000000:00000000 00:00000000 00000000     0        0 1 2 ffff 0\n' "$a" >> "$HPS_PROC_NET_UDP"
  done
}

# serve <status line> <body>: a one-request-at-a-time HTTP server on a free port of 127.0.0.1.
serve() {
  rm -f "$TEST_DIR/port"
  perl -MIO::Socket::INET -e '
    my ($status, $body) = @ARGV;
    my $s = IO::Socket::INET->new(Listen => 5, LocalAddr => "127.0.0.1", LocalPort => 0, ReuseAddr => 1) or die;
    $| = 1; print $s->sockport, "\n";
    while (my $c = $s->accept) { while (<$c>) { last if /^\r?\n$/ } print $c "HTTP/1.0 $status\r\n\r\n$body"; close $c }' "$1" "$2" > "$TEST_DIR/port" &
  HTTP_PID=$!
  local n=0
  while [[ ! -s "$TEST_DIR/port" && $n -lt 50 ]]; do sleep 0.1; n=$((n + 1)); done
  HPS_IPS_HTTP_PORT=$(cat "$TEST_DIR/port")
  export HPS_IPS_HTTP_PORT
}

@test "all four checks pass: IPS ready, exit 0, and the last line names the address" {
  serve "200 OK" "hps.test"
  run bash "$S/cnh-ips-status"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "IPS ready address=127.0.0.1" ]
  [[ "$output" == *"check unit: pass"* && "$output" == *"check dhcp: pass"* && "$output" == *"check tftp: pass"* && "$output" == *"check http: pass"* ]]
  grep -qxF "systemctl is-active --quiet hps-ips.service" "$SHIM_LOG"
}

@test "it is read-only: only is-active is asked of systemd, nothing is written" {
  serve "200 OK" "hps.test"
  run bash "$S/cnh-ips-status"
  [ "$status" -eq 0 ]
  run ! grep -vE '^systemctl is-active ' "$SHIM_LOG"
  [ "$(cat "$I/ips.env")" = "$(printf 'IMAGE=localhost/x:latest\nIFACE=ens4\nADDRESS=127.0.0.1/24')" ]
}

@test "the wildcard address counts as bound" {
  serve "200 OK" "hps.test"
  udp 00000000:0043 00000000:0045
  run bash "$S/cnh-ips-status"
  [ "$status" -eq 0 ]
}

@test "the unit not active: not ready, exit 1, named" {
  serve "200 OK" "hps.test"
  FAKE_ACTIVE_RC=3 run bash "$S/cnh-ips-status"
  [ "$status" -eq 1 ]
  [[ "$output" == *"check unit: fail"* ]]
  [[ "${lines[-1]}" == "IPS not ready: unit: hps-ips.service is not active" ]]
}

@test "no DHCP socket: not ready, and it says DHCP" {
  serve "200 OK" "hps.test"
  udp 0100007F:0045
  run bash "$S/cnh-ips-status"
  [ "$status" -eq 1 ]
  [[ "${lines[-1]}" == "IPS not ready: dhcp: nothing listens for DHCP (UDP 67) on 127.0.0.1" ]]
}

@test "a socket on another address is not the IPS's" {
  serve "200 OK" "hps.test"
  udp 0200007F:0043 0200007F:0045
  run bash "$S/cnh-ips-status"
  [ "$status" -eq 1 ]
  [[ "${lines[-1]}" == *"dhcp: "*"tftp: "* ]]
}

@test "the boot path answering an error or an empty body: not ready" {
  serve "500 Internal Server Error" "oops"
  run bash "$S/cnh-ips-status"
  [ "$status" -eq 1 ]
  [[ "${lines[-1]}" == "IPS not ready: http: "* ]]
  kill "$HTTP_PID"
  serve "200 OK" ""
  run bash "$S/cnh-ips-status"
  [ "$status" -eq 1 ]
  [[ "${lines[-1]}" == "IPS not ready: http: "* ]]
}

@test "nothing listening on HTTP: not ready, within the timeout" {
  export HPS_IPS_HTTP_PORT=9 HPS_IPS_HTTP_TIMEOUT=2
  run bash "$S/cnh-ips-status"
  [ "$status" -eq 1 ]
  [[ "${lines[-1]}" == "IPS not ready: http: "* ]]
}

@test "no ips.env (no IPS configured, or stopped): not ready" {
  mv "$I/ips.env" "$I/ips.env.stopped"
  run bash "$S/cnh-ips-status"
  [ "$status" -eq 1 ]
  [[ "${lines[-1]}" == "IPS not ready: no "*"ips.env"* ]]
}

@test "arguments are a usage error (2)" {
  run bash "$S/cnh-ips-status" now
  [ "$status" -eq 2 ]
}
