#!/usr/bin/env bats
#
# The HPS auth hook (scripts/ctrl-exec-auth-hook.sh) names the caller for ctrl-exec 0.14.9
# and later: on an allow for an operator call (a full or a tenant credential) it prints
# exactly one line on stdout, "caller=<operator name>", and nothing else on stdout ever.
# On a deny, and for root on the unix socket and for ced, stdout is empty. ctrl-exec before
# 0.14.9 ignores the hook's stdout, so the line is harmless there; the exit codes and the
# DENY lines are as before (test_p3_191, 343, 344).

bats_require_minimum_version 1.5.0

FULL="hpsop_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
TENT="hpsop_cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
GONE="hpsop_eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
BAD1="hpsop_1111111111111111111111111111111111111111111111111111111111111111"
BAD2="hpsop_2222222222222222222222222222222222222222222222222222222222222222"

hash_of() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-346.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  mkdir -p "$TEST_DIR/conf" "$TEST_DIR/bin" "$TEST_DIR/launch"
  HOOK="$TEST_DIR/conf/auth-hook-hps"
  export HOOK
  cp "$ROOT/scripts/ctrl-exec-auth-hook.sh" "$HOOK"
  chmod 0755 "$HOOK"
  printf 'ips_agent = ips.lab.hps\nscripts = hps-onboard hps-workload hps-tenant hps-tenant-define\n' > "$TEST_DIR/conf/hps-operator.conf"
  {
    printf '# header\n'
    printf 'alice %s\n' "$(hash_of "$FULL")"
    printf 'tina-2 %s acme\n' "$(hash_of "$TENT")"
    printf 'Bad1 %s\n' "$(hash_of "$BAD1")"
    printf 'bad2 %s acme extra\n' "$(hash_of "$BAD2")"
  } > "$TEST_DIR/conf/hps-operators"
  cat > "$TEST_DIR/bin/logger" <<'EOT'
#!/bin/bash
echo "$*" >> "$TEST_DIR/syslog"
EOT
  chmod +x "$TEST_DIR/bin/logger"
  export PATH="$TEST_DIR/bin:$PATH"
  for p in ctrl-exec-api ctrl-exec-dispatcher; do
    printf '#!/bin/bash\n"$HOOK"\nrc=$?\nexit "$rc"\n' > "$TEST_DIR/launch/$p"
    chmod +x "$TEST_DIR/launch/$p"
  done
  API="$TEST_DIR/launch/ctrl-exec-api"
  CED="$TEST_DIR/launch/ctrl-exec-dispatcher"
  unset ENVEXEC_PEER_UID ENVEXEC_TOKEN ENVEXEC_ARGS_JSON ENVEXEC_USERNAME ENVEXEC_CALLER ENVEXEC_LISTENER
}

teardown() {
  rm -rf "$TEST_DIR"
}

# req <launcher> <action> <script> <hosts> <source> [token] [args-json]
req() {
  local caller=api listener=tls
  if [[ "$1" == "$CED" ]]; then
    caller=cli
    listener=
  fi
  if [[ "$5" == unix:* ]]; then
    listener=unix
  fi
  ENVEXEC_CALLER="$caller" ENVEXEC_LISTENER="$listener" \
    ENVEXEC_ACTION="$2" ENVEXEC_SCRIPT="$3" ENVEXEC_HOSTS="$4" ENVEXEC_SOURCE_IP="$5" \
    ENVEXEC_TOKEN="${6:-}" ENVEXEC_ARGS_JSON="${7:-[\"list\",\"--json\"]}" ENVEXEC_USERNAME=alice "$1"
}

@test "a full operator's run is allowed with exactly one line: caller=alice" {
  run --separate-stderr req "$API" run hps-onboard ips.lab.hps 192.0.2.7 "$FULL"
  [ "$status" -eq 0 ]
  [ "$output" = "caller=alice" ]
  [ "${#lines[@]}" -eq 1 ]
}

@test "a full operator's ping and pre-route check carry the caller line too" {
  run --separate-stderr req "$API" ping "" ips.lab.hps 192.0.2.7 "$FULL"
  [ "$status" -eq 0 ]
  [ "$output" = "caller=alice" ]
  run --separate-stderr req "$API" api "" "" 192.0.2.7 "$FULL"
  [ "$status" -eq 0 ]
  [ "$output" = "caller=alice" ]
}

@test "a tenant operator's allowed run names the operator (not the tenant)" {
  run --separate-stderr req "$API" run hps-tenant ips.lab.hps 192.0.2.7 "$TENT" '["acme","list"]'
  [ "$status" -eq 0 ]
  [ "$output" = "caller=tina-2" ]
  run --separate-stderr req "$API" run hps-tenant-define ips.lab.hps 192.0.2.7 "$TENT" '["acme","web"]'
  [ "$status" -eq 0 ]
  [ "$output" = "caller=tina-2" ]
}

@test "every deny prints nothing on stdout" {
  # wrong tenant, a script outside the list, another host, an action not open, bad credentials,
  # a revoked token, a malformed line, no token, a plain tcp listener
  run --separate-stderr req "$API" run hps-tenant ips.lab.hps 192.0.2.7 "$TENT" '["other","list"]'
  [ "$status" -eq 3 ]; [ -z "$output" ]
  run --separate-stderr req "$API" run hps-workload ips.lab.hps 192.0.2.7 "$TENT" '["acme"]'
  [ "$status" -eq 3 ]; [ -z "$output" ]
  run --separate-stderr req "$API" run hps-onboard tch-001.lab.hps 192.0.2.7 "$FULL"
  [ "$status" -eq 3 ]; [ -z "$output" ]
  run --separate-stderr req "$API" run dataset-unlock ips.lab.hps 192.0.2.7 "$FULL"
  [ "$status" -eq 3 ]; [ -z "$output" ]
  run --separate-stderr req "$API" status "" ips.lab.hps 192.0.2.7 "$FULL"
  [ "$status" -eq 3 ]; [ -z "$output" ]
  run --separate-stderr req "$API" run hps-onboard ips.lab.hps 192.0.2.7 "$GONE"
  [ "$status" -eq 2 ]; [ -z "$output" ]
  run --separate-stderr req "$API" run hps-onboard ips.lab.hps 192.0.2.7 "$BAD1"
  [ "$status" -eq 2 ]; [ -z "$output" ]
  run --separate-stderr req "$API" run hps-onboard ips.lab.hps 192.0.2.7 "$BAD2"
  [ "$status" -eq 2 ]; [ -z "$output" ]
  run --separate-stderr req "$API" run hps-onboard ips.lab.hps 192.0.2.7 ""
  [ "$status" -eq 2 ]; [ -z "$output" ]
  LISTENER_OVERRIDE=1 ENVEXEC_CALLER=api ENVEXEC_LISTENER=tcp ENVEXEC_ACTION=run ENVEXEC_SCRIPT=hps-onboard \
    ENVEXEC_HOSTS=ips.lab.hps ENVEXEC_SOURCE_IP=192.0.2.7 ENVEXEC_TOKEN="$FULL" run --separate-stderr "$HOOK"
  [ "$status" -eq 1 ]; [ -z "$output" ]
}

@test "no operator configuration, or a missing IPS agent: denied, stdout empty" {
  rm "$TEST_DIR/conf/hps-operator.conf"
  run --separate-stderr req "$API" run hps-onboard ips.lab.hps 192.0.2.7 "$FULL"
  [ "$status" -eq 1 ]; [ -z "$output" ]
  printf 'scripts = hps-onboard\n' > "$TEST_DIR/conf/hps-operator.conf"
  run --separate-stderr req "$API" run hps-onboard ips.lab.hps 192.0.2.7 "$FULL"
  [ "$status" -eq 1 ]; [ -z "$output" ]
}

@test "root on the unix socket is allowed with nothing on stdout; others denied with nothing" {
  ENVEXEC_PEER_UID=0 run --separate-stderr req "$API" run hps-node tch-001.lab.hps unix:/run/ctrl-exec-api/api.sock
  [ "$status" -eq 0 ]; [ -z "$output" ]
  ENVEXEC_PEER_UID=33 run --separate-stderr req "$API" run hps-node tch-001.lab.hps unix:/run/ctrl-exec-api/api.sock
  [ "$status" -eq 1 ]; [ -z "$output" ]
}

@test "ced is allowed with nothing on stdout" {
  run --separate-stderr req "$CED" run dataset-unlock sch-001.lab.hps 127.0.0.1
  [ "$status" -eq 0 ]; [ -z "$output" ]
}

@test "no ENVEXEC_CALLER (ctrl-exec older than 0.14.7): ced allowed and operators refused, stdout empty" {
  run --separate-stderr env -u ENVEXEC_CALLER ENVEXEC_ACTION=run ENVEXEC_SCRIPT=x ENVEXEC_HOSTS=h ENVEXEC_SOURCE_IP=127.0.0.1 "$CED"
  [ "$status" -eq 0 ]; [ -z "$output" ]
  run --separate-stderr env -u ENVEXEC_CALLER ENVEXEC_ACTION=run ENVEXEC_SCRIPT=hps-onboard ENVEXEC_HOSTS=ips.lab.hps ENVEXEC_SOURCE_IP=192.0.2.7 ENVEXEC_TOKEN="$FULL" "$API"
  [ "$status" -eq 1 ]; [ -z "$output" ]
}

@test "the caller line is the only thing the hook writes: stdout of an allow is the one line, byte for byte" {
  ENVEXEC_CALLER=api ENVEXEC_LISTENER=tls ENVEXEC_ACTION=run ENVEXEC_SCRIPT=hps-onboard ENVEXEC_HOSTS=ips.lab.hps \
    ENVEXEC_SOURCE_IP=192.0.2.7 ENVEXEC_TOKEN="$FULL" ENVEXEC_ARGS_JSON='["list"]' "$HOOK" > "$TEST_DIR/out" 2> /dev/null
  [ "$(od -An -c "$TEST_DIR/out" | tr -d ' \n')" = 'caller=alice\n' ]
}

@test "the caller line fits ctrl-exec's format for every name the hook accepts" {
  # ctrl-exec 0.14.9 takes 1 to 64 of A-Z a-z 0-9 . _ @ -; an operator name is a-z 0-9 - from a letter, 1 to 32.
  printf 'a %s\n' "$(hash_of "$FULL")" > "$TEST_DIR/conf/hps-operators"
  run --separate-stderr req "$API" run hps-onboard ips.lab.hps 192.0.2.7 "$FULL"
  [[ "$output" =~ ^caller=[A-Za-z0-9._@-]{1,64}$ ]]
  printf 'a%s %s\n' "bcdefghijklmnopqrstuvwxyz-01234" "$(hash_of "$FULL")" > "$TEST_DIR/conf/hps-operators"
  run --separate-stderr req "$API" run hps-onboard ips.lab.hps 192.0.2.7 "$FULL"
  [[ "$output" =~ ^caller=[A-Za-z0-9._@-]{1,64}$ ]]
  [ "${#output}" -eq 39 ]
}
