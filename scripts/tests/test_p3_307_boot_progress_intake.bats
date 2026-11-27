#!/usr/bin/env bats
#
# cmd=host_init_progress (host_progress_intake): the early-boot progress report of a
# starter node's init hook. A known host only, POST only, size-capped; every string is
# cut and reduced to safe characters; it is logged (hps-log ips --grep <mac>) and
# nothing is stored in the registry.

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-307.XXXXXX")"
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  load p1_50_helpers
  source "$ROOT/lib/functions.d/host-functions.sh"
  p1_50_stubs
  MAC=52:54:00:aa:bb:01
  p1_50_host "$MAC" STATE NETWORK_BOOT
  p1_50_host "$MAC" init_result '{"keep":"me"}'
  export REQUEST_METHOD=POST
  unset CONTENT_LENGTH HTTP_X_HPS_MAC HPS_PROGRESS_MAX_BYTES
  H="$TEST_DIR/hosts/525400aabb01"
  : > "$TEST_DIR/hps.log"
}

teardown() {
  rm -rf "$TEST_DIR"
}

post() { host_progress_intake "$MAC" <<< "$1"; }

@test "a step start is logged and nothing is stored" {
  run post '{"bundle":"0123456789abcdef","phase":"start","step":"sysadmin","rc":0,"seconds":0,"tail":"","nics":[]}'
  [ "$status" -eq 0 ]
  [[ "$output" == *ok ]]
  grep -qx "info \[$MAC\] boot progress: sysadmin start (bundle 0123456789abcdef)" "$TEST_DIR/hps.log"
  [ "$(cat "$H/init_result")" = '{"keep":"me"}' ]
  [ ! -e "$H/init_ok" ]
  [ "$(ls "$H" | LC_ALL=C sort | tr '\n' ' ')" = "STATE init_result " ]
}

@test "a step end is logged with its seconds, a failed one as a warning with its tail" {
  run post '{"phase":"end","step":"packages","rc":0,"seconds":7,"tail":"","nics":[]}'
  [ "$status" -eq 0 ]
  grep -qx "info \[$MAC\] boot progress: packages ok (7s)" "$TEST_DIR/hps.log"
  run post '{"phase":"end","step":"sysadmin","rc":1,"seconds":12,"tail":"[hps-init] + useradd -m sysadmin\nuseradd: cannot lock /etc/passwd","nics":[]}'
  [ "$status" -eq 0 ]
  grep -qx "warn \[$MAC\] boot progress: sysadmin FAILED rc=1 (12s): \[hps-init\] + useradd -m sysadmin | useradd: cannot lock /etc/passwd" "$TEST_DIR/hps.log"
}

@test "the network report is one line per NIC" {
  run post '{"phase":"net","step":"network","nics":["enp1s0 52:54:00:aa:bb:01 UP 192.0.2.150/24","enp2s0 52:54:00:aa:bb:02 UP 192.0.2.15/24","enp3s0 52:54:00:aa:bb:03 DOWN no-ipv4"]}'
  [ "$status" -eq 0 ]
  grep -qx "info \[$MAC\] boot network: enp1s0 52:54:00:aa:bb:01 UP 192.0.2.150/24" "$TEST_DIR/hps.log"
  grep -qx "info \[$MAC\] boot network: enp2s0 52:54:00:aa:bb:02 UP 192.0.2.15/24" "$TEST_DIR/hps.log"
  grep -qx "info \[$MAC\] boot network: enp3s0 52:54:00:aa:bb:03 DOWN no-ipv4" "$TEST_DIR/hps.log"
  [ "$(grep -c 'boot network' "$TEST_DIR/hps.log")" -eq 3 ]
  : > "$TEST_DIR/hps.log"
  run post '{"phase":"net","step":"network","nics":[]}'
  grep -qx "info \[$MAC\] boot network: no NIC reported" "$TEST_DIR/hps.log"
}

@test "an unknown caller is refused with 403, logged, and nothing is created" {
  run host_progress_intake 52:54:00:00:00:99 <<< '{"phase":"start","step":"x"}'
  [ "$status" -eq 1 ]
  [[ "$output" == "Status: 403"* ]]
  [ ! -e "$TEST_DIR/hosts/525400000099" ]
  grep -q "host_init_progress refused: unknown caller '52:54:00:00:00:99'" "$TEST_DIR/hps.log"
  run host_progress_intake "" <<< '{"phase":"start","step":"x"}'
  [ "$status" -eq 1 ]
  run host_progress_intake $'evil\n%0aforged' <<< '{"phase":"start","step":"x"}'
  [ "$status" -eq 1 ]
  [ "$(grep -c '' "$TEST_DIR/hps.log")" -eq 3 ]
}

@test "GET is refused with 405" {
  REQUEST_METHOD=GET run post '{"phase":"start","step":"x"}'
  [ "$status" -eq 1 ]
  [[ "$output" == "Status: 405"* ]]
  if grep -q "boot progress" "$TEST_DIR/hps.log"; then false; fi
}

@test "an X-HPS-MAC header naming another MAC is refused with 403; the caller's own (any case) is accepted" {
  export HTTP_X_HPS_MAC=52:54:00:00:00:99
  run post '{"phase":"start","step":"x"}'
  [ "$status" -eq 1 ]
  [[ "$output" == "Status: 403"* ]]
  export HTTP_X_HPS_MAC=52:54:00:AA:BB:01
  run post '{"phase":"start","step":"x"}'
  [ "$status" -eq 0 ]
}

@test "a body over the 4 KiB cap is refused with 413, even when Content-Length lies" {
  head -c 5000 /dev/zero | tr '\0' 'x' > "$TEST_DIR/big.json"
  run host_progress_intake "$MAC" < "$TEST_DIR/big.json"
  [ "$status" -eq 1 ]
  [[ "$output" == "Status: 413"* ]]
  export CONTENT_LENGTH=9000
  run post '{"phase":"start","step":"x"}'
  [ "$status" -eq 1 ]
  [[ "$output" == "Status: 413"* ]]
  if grep -q "boot progress" "$TEST_DIR/hps.log"; then false; fi
}

@test "a valid body just under the cap is accepted, and the log line stays within its caps" {
  local t
  t="$(head -c 3000 /dev/zero | tr '\0' 'y')"
  run post "{\"phase\":\"end\",\"step\":\"$(head -c 200 /dev/zero | tr '\0' 's')\",\"rc\":2,\"seconds\":1,\"tail\":\"$t\"}"
  [ "$status" -eq 0 ]
  # step cut to 40, tail to 1000
  grep -q "boot progress: $(head -c 40 /dev/zero | tr '\0' 's') FAILED rc=2 (1s): $(head -c 1000 /dev/zero | tr '\0' 'y')\$" "$TEST_DIR/hps.log"
  [ "$(wc -c < "$TEST_DIR/hps.log")" -lt 1200 ]
}

@test "at most 16 NIC lines, each cut to 120 characters" {
  local nics="" i
  for i in $(seq 1 20); do nics="${nics}\"nic$i $(head -c 140 /dev/zero | tr "\0" n)\","; done
  run post "{\"phase\":\"net\",\"step\":\"network\",\"nics\":[${nics%,}]}"
  [ "$status" -eq 0 ]
  [ "$(grep -c 'boot network' "$TEST_DIR/hps.log")" -eq 16 ]
  [ "$(awk '{ if (length($0) > m) m = length($0) } END { print m }' "$TEST_DIR/hps.log")" -le 160 ]
  if grep -q 'nic17 ' "$TEST_DIR/hps.log"; then false; fi
}

@test "hostile characters are filtered: no percent, backslash, control or non-ASCII character reaches the log, no line is forged" {
  run post '{"phase":"end","step":"a%0aforged","rc":1,"seconds":1,"tail":"x\u001b[31m \\x41 \\n\\x0a %0a%0d é中 \r\nINFO [52:54:00:00:00:01] boot progress: fake ok (0s)","nics":[]}'
  [ "$status" -eq 0 ]
  [ "$(grep -c '' "$TEST_DIR/hps.log")" -eq 1 ]
  if grep -q '[%\\]' "$TEST_DIR/hps.log"; then false; fi
  if grep -qP '[^\x20-\x7e]' "$TEST_DIR/hps.log"; then false; fi
  grep -q 'boot progress: a?0aforged FAILED rc=1 (1s): x?\[31m' "$TEST_DIR/hps.log"
  run post '{"phase":"net","step":"network","nics":["en%0ap1s0 \u0000 \\\\x41 52:54:00:aa:bb:01"]}'
  [ "$(grep -c 'boot network' "$TEST_DIR/hps.log")" -eq 1 ]
  if grep -q '[%\\]' "$TEST_DIR/hps.log"; then false; fi
}

@test "numbers are whole and bounded; a non-number is 0" {
  run post '{"phase":"end","step":"s","rc":999999,"seconds":99999999,"tail":""}'
  grep -q 'boot progress: s FAILED rc=255 (86400s)' "$TEST_DIR/hps.log"
  run post '{"phase":"end","step":"t","rc":"x","seconds":-5,"tail":""}'
  grep -q 'boot progress: t ok (0s)' "$TEST_DIR/hps.log"
}

@test "a body that is not a progress report is refused with 400 and logs no progress line" {
  local b
  for b in 'not json' '[]' '{}' '{"phase":"bogus","step":"x"}' '{"phase":"start"}' '{"phase":"start","step":""}' '{"phase":"start","step":{"a":1}}' '{"phase":"net","step":"n","nics":"x"}' ''; do
    run post "$b"
    [ "$status" -eq 1 ]
    [[ "$output" == "Status: 400"* ]]
  done
  if grep -q "boot progress\|boot network" "$TEST_DIR/hps.log"; then false; fi
}

@test "the command is dispatched by boot_manager.sh to host_progress_intake" {
  run grep -A3 'cmd" == "host_init_progress"' "$ROOT/http/cgi-bin/boot_manager.sh"
  [[ "$output" == *'host_progress_intake "$mac"'* ]]
}

@test "a note is one fact of a step, logged as a boot note, and stores nothing" {
  run post '{"phase":"note","step":"other NICs","tail":"waited 11s for the boot NIC enp1s0 to hold an address: 10.11.0.15/24","bundle":"0123456789abcdef"}'
  [ "$status" -eq 0 ]
  grep -qx "info \[$MAC\] boot note: other NICs: waited 11s for the boot NIC enp1s0 to hold an address: 10.11.0.15/24" "$TEST_DIR/hps.log"
  [ "$(ls "$H" | LC_ALL=C sort | tr '\n' ' ')" = "STATE init_result " ]
}

@test "a note with no text is logged with its step only; hostile characters are filtered as in every report" {
  run post '{"phase":"note","step":"reports"}'
  [ "$status" -eq 0 ]
  grep -qx "info \[$MAC\] boot note: reports" "$TEST_DIR/hps.log"
  run post '{"phase":"note","step":"x","tail":"a%0aforged\\n line"}'
  [ "$status" -eq 0 ]
  [ "$(grep -c 'boot note' "$TEST_DIR/hps.log")" -eq 2 ]
  ! grep -q '%' "$TEST_DIR/hps.log"
}
