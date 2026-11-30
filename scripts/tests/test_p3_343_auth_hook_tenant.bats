#!/usr/bin/env bats
#
# The HPS auth hook (scripts/ctrl-exec-auth-hook.sh) with a credential bound to a
# tenant (docs/TENANTS.md). A third field in hps-operators ("<name> <sha256>
# <tenant>") makes the credential a tenant credential: it may pass the API's
# pre-route check, ping the IPS agent, and run exactly two scripts, hps-tenant and
# hps-tenant-define (test_p3_344), on the IPS's own agent, and only when the first element of ENVEXEC_ARGS_JSON,
# decoded as JSON, is exactly its tenant and every element is a string. Anything
# else is denied with code 3 and a DENY line naming operator and tenant. A
# two-field line is a full operator as before. Every new branch fails closed.
#
# Decision on spelling: the hook decides by the DECODED value, so a JSON-escaped
# spelling of the tenant ("acme" for acme) and surrounding JSON whitespace are
# the same as the plain form, and any value that decodes to something else is not.

bats_require_minimum_version 1.5.0

FULL="hpsop_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
TENT="hpsop_cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
EVIL="hpsop_dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
BAD1="hpsop_1111111111111111111111111111111111111111111111111111111111111111"
BAD2="hpsop_2222222222222222222222222222222222222222222222222222222222222222"
BAD3="hpsop_3333333333333333333333333333333333333333333333333333333333333333"
BAD4="hpsop_4444444444444444444444444444444444444444444444444444444444444444"
GONE="hpsop_eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"

hash_of() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-343.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  mkdir -p "$TEST_DIR/conf" "$TEST_DIR/bin" "$TEST_DIR/launch"
  HOOK="$TEST_DIR/conf/auth-hook-hps"
  export HOOK
  cp "$ROOT/scripts/ctrl-exec-auth-hook.sh" "$HOOK"
  chmod 0755 "$HOOK"
  printf 'ips_agent = ips.lab.hps\nscripts = hps-onboard hps-workload hps-workload-define hps-storage hps-tenant hps-tenant-define hps-tenant-admin\n' > "$TEST_DIR/conf/hps-operator.conf"
  {
    printf '# header\n'
    printf 'alice %s\n' "$(hash_of "$FULL")"
    printf 'tina %s acme\n' "$(hash_of "$TENT")"
    printf 'tim %s acme-evil\n' "$(hash_of "$EVIL")"
    printf 'bad1 %s Acme\n' "$(hash_of "$BAD1")"
    printf 'bad2 %s acme extra\n' "$(hash_of "$BAD2")"
    printf 'bad3 %s acme;id\n' "$(hash_of "$BAD3")"
    printf 'bad4 %s 1acme\n' "$(hash_of "$BAD4")"
  } > "$TEST_DIR/conf/hps-operators"

  cat > "$TEST_DIR/bin/logger" <<'EOT'
#!/bin/bash
echo "$*" >> "$TEST_DIR/syslog"
EOT
  chmod +x "$TEST_DIR/bin/logger"
  export PATH="$TEST_DIR/bin:$PATH"
  printf '#!/bin/bash\n"$HOOK"\nrc=$?\nexit "$rc"\n' > "$TEST_DIR/launch/ctrl-exec-api"
  chmod +x "$TEST_DIR/launch/ctrl-exec-api"
  API="$TEST_DIR/launch/ctrl-exec-api"
  unset ENVEXEC_PEER_UID ENVEXEC_TOKEN ENVEXEC_ARGS_JSON ENVEXEC_USERNAME ENVEXEC_CALLER ENVEXEC_LISTENER
}

teardown() {
  rm -rf "$TEST_DIR"
}

# treq <token> <script> <args-json> [action [hosts]]: an operator API call on the TLS listener.
# NOARGS=1 leaves ENVEXEC_ARGS_JSON out.
treq() {
  local env=(ENVEXEC_CALLER=api ENVEXEC_LISTENER=tls ENVEXEC_ACTION="${4:-run}" ENVEXEC_SCRIPT="$2"
    ENVEXEC_HOSTS="${5-ips.lab.hps}" ENVEXEC_SOURCE_IP=10.99.1.50 ENVEXEC_TOKEN="$1" ENVEXEC_USERNAME=erin)
  if [[ -z "${NOARGS:-}" ]]; then
    env+=(ENVEXEC_ARGS_JSON="$3")
  fi
  env -u ENVEXEC_ARGS_JSON "${env[@]}" "$API"
}

# ok <json>: tina (acme) may run hps-tenant with these args.
ok() {
  run treq "$TENT" hps-tenant "$1"
  [ "$status" -eq 0 ] || { echo "expected allowed, got $status: $1"; return 1; }
}

# no <json>: refused with 3.
no() {
  run treq "$TENT" hps-tenant "$1"
  [ "$status" -eq 3 ] || { echo "expected 3, got $status: $1"; return 1; }
}

@test "a tenant credential runs hps-tenant for its own tenant, and the run is logged with the tenant" {
  ok '["acme","list"]'
  ok '["acme","status","w1","--json"]'
  ok '["acme","restart","w1"]'
  grep -q 'OPERATOR run operator=tina tenant=acme source=10.99.1.50 user=erin agent=ips.lab.hps script=hps-tenant args=\["acme","list"\]' "$TEST_DIR/syslog"
}

@test "a tenant credential passes the pre-route check and pings the IPS agent only" {
  run treq "$TENT" '' '[]' api ''
  [ "$status" -eq 0 ]
  run treq "$TENT" '' '[]' ping ips.lab.hps
  [ "$status" -eq 0 ]
  grep -q 'OPERATOR ping operator=tina tenant=acme' "$TEST_DIR/syslog"
  run treq "$TENT" '' '[]' ping tch-001.lab.hps
  [ "$status" -eq 3 ]
  grep -q 'DENY action=ping .*operator=tina tenant=acme' "$TEST_DIR/syslog"
}

@test "another tenant as the first argument is denied, with a DENY line naming operator and tenant" {
  no '["acme-evil","list"]'
  no '["beta","list"]'
  no '["ACME","list"]'
  no '["ac","list"]'
  no '["list","acme"]'
  grep -q 'DENY action=run script=hps-tenant .*operator=tina tenant=acme' "$TEST_DIR/syslog"
}

@test "a first argument that only starts with the tenant name is denied, in both directions" {
  no '["acme-evil"]'
  no '["acme-evil","list"]'
  no '["acme2","list"]'
  no '["acme ","list"]'
  no '[" acme","list"]'
  no $'["acme\\n","list"]'
  no $'["acme\\u0000","list"]'
  no '["acme/../x","list"]'
  run treq "$EVIL" hps-tenant '["acme","list"]'
  [ "$status" -eq 3 ]
  run treq "$EVIL" hps-tenant '["acme-evil","list"]'
  [ "$status" -eq 0 ]
}

@test "every other script is denied for a tenant credential, whatever the arguments" {
  for s in hps-workload hps-storage hps-workload-define hps-onboard hps-node dataset-unlock hps-tenantx Hps-tenant 'hps-tenant ' ' hps-tenant' hps-tenant/x hps-tenant.sh hps-tenant-admin hps-tenant-definex Hps-tenant-define 'hps-tenant-define ' ' hps-tenant-define' hps-tenant-define/x hps-tenant-define.sh hps-tenant-defin hps-tenant-admin-x '' ; do
    run treq "$TENT" "$s" '["acme","list"]'
    [ "$status" -eq 3 ] || { echo "script '$s' got $status"; false; }
  done
  grep -q 'DENY action=run script=hps-workload .*operator=tina tenant=acme' "$TEST_DIR/syslog"
  grep -q 'DENY action=run script=hps-storage .*operator=tina tenant=acme' "$TEST_DIR/syslog"
  grep -q 'DENY action=run script=hps-workload-define .*operator=tina tenant=acme' "$TEST_DIR/syslog"
  run treq "$TENT" hps-tenant-admin '["acme","list"]'
  [ "$status" -eq 3 ]
  grep -q 'DENY action=run script=hps-tenant-admin .*operator=tina tenant=acme' "$TEST_DIR/syslog"
  grep -q 'a tenant operator runs only hps-tenant and hps-tenant-define' "$TEST_DIR/syslog"
}

@test "hps-tenant must also be one of the IPS's ips-admin scripts" {
  printf 'ips_agent = ips.lab.hps\nscripts = hps-onboard hps-workload\n' > "$TEST_DIR/conf/hps-operator.conf"
  no '["acme","list"]'
}

@test "empty arguments, and a missing ENVEXEC_ARGS_JSON, are denied" {
  no '[]'
  no ''
  no ' '
  NOARGS=1 run treq "$TENT" hps-tenant ''
  [ "$status" -eq 3 ]
}

@test "arguments that are not a flat array of strings are denied" {
  no '"acme"'
  no 'acme'
  no 'null'
  no 'true'
  no '5'
  no '{"0":"acme"}'
  no '{"a":["acme"]}'
  no '[["acme"]]'
  no '[["acme","list"]]'
  no '[["acme"],"list"]'
  no '[{"x":"acme"}]'
  no '[1]'
  no '[null,"acme"]'
  no '[null]'
  no '[true]'
  no '[false]'
  no '[0]'
  no '[1.5,"acme"]'
  no '[[]]'
  no '[{}]'
}

@test "one non-string element anywhere is denied, even after the tenant" {
  no '["acme",1]'
  no '["acme",null]'
  no '["acme",true]'
  no '["acme",["list"]]'
  no '["acme",{"a":"b"}]'
  no '["acme","list",2]'
  no '["acme","list",[]]'
}

@test "JSON that does not decode, or does not end, is denied" {
  no '["acme"'
  no '["acme",]'
  no '["acme"]]'
  no '["acme"] x'
  no '["acme"],["x"]'
  no $'["acme"]\n["x"]'
  no '["acme" "list"]'
  no "['acme']"
  no 'not json'
  no '[acme]'
  no $'["acme\xff"]'
  no '["acme"]garbage'
}

@test "JSON whitespace around a valid array is decided by the decoded value: allowed for the tenant, never for another" {
  ok ' ["acme","list"]'
  ok $'\n["acme","list"]\n'
  ok '["acme" , "list" ]'
  ok $'\t[ "acme" ]'
  no ' ["acme-evil","list"]'
  no $'\n["beta"]'
  no $'\n[" acme"]'
}

@test "a JSON-escaped spelling is decided by what it decodes to" {
  ok '["acme","list"]'
  ok '["acme","list"]'
  ok '["acme"]'
  no '["acme-evil","list"]'
  no '["acme\u0000"]'
  no '["Acme","list"]'
  no '["acme\n"]'
  no '["acme\u000a"]'
  no '["acme "]'
}

@test "an oversized argument list is denied" {
  big=$(printf 'x%.0s' $(seq 1 70000))
  no "[\"acme\",\"$big\"]"
}

@test "actions other than api, ping and run are denied for a tenant credential" {
  for a in status cancel result list_scripts 'run ' RUN Run; do
    run treq "$TENT" hps-tenant '["acme","list"]' "$a"
    [ "$status" -eq 3 ] || { echo "action '$a' got $status"; false; }
  done
  run treq "$TENT" hps-tenant '["acme","list"]' status
  grep -q 'DENY action=status .*operator=tina tenant=acme' "$TEST_DIR/syslog"
}

@test "a tenant credential runs only on the IPS's own agent" {
  run treq "$TENT" hps-tenant '["acme","list"]' run tch-001.lab.hps
  [ "$status" -eq 3 ]
  run treq "$TENT" hps-tenant '["acme","list"]' run ips.lab.hps,tch-001.lab.hps
  [ "$status" -eq 3 ]
  run treq "$TENT" hps-tenant '["acme","list"]' run ''
  [ "$status" -eq 3 ]
}

@test "a tenant credential on a listener other than tls is denied before anything else" {
  LISTENER=tcp ENVEXEC_CALLER=api ENVEXEC_LISTENER=tcp ENVEXEC_ACTION=run ENVEXEC_SCRIPT=hps-tenant ENVEXEC_HOSTS=ips.lab.hps \
    ENVEXEC_SOURCE_IP=10.99.1.50 ENVEXEC_TOKEN="$TENT" ENVEXEC_ARGS_JSON='["acme","list"]' run "$API"
  [ "$status" -eq 1 ]
}

@test "a revoked or unknown tenant credential is denied as bad credentials" {
  run treq "$GONE" hps-tenant '["acme","list"]'
  [ "$status" -eq 2 ]
  # revoked: its line is gone from the file
  grep -v '^tina ' "$TEST_DIR/conf/hps-operators" > "$TEST_DIR/conf/ops.new"
  mv "$TEST_DIR/conf/ops.new" "$TEST_DIR/conf/hps-operators"
  run treq "$TENT" hps-tenant '["acme","list"]'
  [ "$status" -eq 2 ]
  grep -q 'unknown or revoked operator' "$TEST_DIR/syslog"
}

@test "a two-field line is a full operator as before, and may also run hps-tenant for any tenant" {
  run treq "$FULL" hps-workload '["list","--json"]'
  [ "$status" -eq 0 ]
  run treq "$FULL" hps-storage '["list"]'
  [ "$status" -eq 0 ]
  run treq "$FULL" hps-tenant '["acme","list"]'
  [ "$status" -eq 0 ]
  run treq "$FULL" hps-tenant '["beta","status","w1"]'
  [ "$status" -eq 0 ]
  grep -q 'OPERATOR run operator=alice source=10.99.1.50 user=erin agent=ips.lab.hps script=hps-workload args=\["list","--json"\]' "$TEST_DIR/syslog"
  run ! grep -q 'operator=alice tenant=' "$TEST_DIR/syslog"
  run treq "$FULL" dataset-unlock '[]'
  [ "$status" -eq 3 ]
  run treq "$FULL" '' '[]' status
  [ "$status" -eq 3 ]
}

@test "a two-field line with trailing blanks is still a full operator, with no tenant" {
  printf 'carl %s   \n' "$(hash_of "$GONE")" >> "$TEST_DIR/conf/hps-operators"
  run treq "$GONE" hps-workload '["list"]'
  [ "$status" -eq 0 ]
}

@test "a malformed third field denies: an upper-case name, a leading digit, shell characters, a fourth field" {
  for t in "$BAD1" "$BAD2" "$BAD3" "$BAD4"; do
    run treq "$t" hps-tenant '["acme","list"]'
    [ "$status" -eq 2 ] || { echo "token $t got $status"; false; }
    run treq "$t" hps-workload '["list"]'
    [ "$status" -eq 2 ] || { echo "token $t (hps-workload) got $status"; false; }
    run treq "$t" '' '[]' api ''
    [ "$status" -eq 2 ] || { echo "token $t (api) got $status"; false; }
  done
  grep -q 'malformed tenant field' "$TEST_DIR/syslog"
  grep -q 'malformed operators line' "$TEST_DIR/syslog"
}

@test "a tenant name of 33 characters in the file is malformed" {
  long="a$(printf 'b%.0s' $(seq 1 32))"
  printf 'lng %s %s\n' "$(hash_of "$GONE")" "$long" >> "$TEST_DIR/conf/hps-operators"
  run treq "$GONE" hps-tenant "[\"$long\"]"
  [ "$status" -eq 2 ]
}

@test "without perl on the path the hook denies a tenant run, and nothing else changes" {
  mkdir -p "$TEST_DIR/nobin"
  for t in sha256sum awk logger env; do
    ln -s "$(command -v "$t")" "$TEST_DIR/nobin/$t"
  done
  PATH="$TEST_DIR/nobin" run treq "$TENT" hps-tenant '["acme","list"]'
  [ "$status" -eq 3 ]
  PATH="$TEST_DIR/nobin" run treq "$TENT" '' '[]' api ''
  [ "$status" -eq 0 ]
  PATH="$TEST_DIR/nobin" run treq "$FULL" hps-workload '["list"]'
  [ "$status" -eq 0 ]
}

@test "a perl that fails is a denial" {
  printf '#!/bin/bash\nexit 7\n' > "$TEST_DIR/bin/perl"
  chmod +x "$TEST_DIR/bin/perl"
  run treq "$TENT" hps-tenant '["acme","list"]'
  [ "$status" -eq 3 ]
}

@test "an empty action is denied for a tenant credential" {
  ENVEXEC_CALLER=api ENVEXEC_LISTENER=tls ENVEXEC_ACTION= ENVEXEC_SCRIPT=hps-tenant ENVEXEC_HOSTS=ips.lab.hps \
    ENVEXEC_SOURCE_IP=10.99.1.50 ENVEXEC_TOKEN="$TENT" ENVEXEC_ARGS_JSON='["acme","list"]' run "$API"
  [ "$status" -eq 3 ]
}

@test "an unreadable credential file or configuration denies every tenant call" {
  if [[ "$(id -u)" -eq 0 ]]; then
    skip "root reads everything"
  fi
  chmod 000 "$TEST_DIR/conf/hps-operators"
  run treq "$TENT" hps-tenant '["acme","list"]'
  [ "$status" -eq 2 ]
  chmod 644 "$TEST_DIR/conf/hps-operators"
  chmod 000 "$TEST_DIR/conf/hps-operator.conf"
  run treq "$TENT" hps-tenant '["acme","list"]'
  [ "$status" -eq 1 ]
}

@test "the credential never reaches the log" {
  treq "$TENT" hps-tenant '["acme","list"]' || true
  treq "$TENT" hps-workload '["acme","list"]' || true
  treq "$BAD1" hps-tenant '["acme","list"]' || true
  run ! grep -q -e "$TENT" -e "$BAD1" "$TEST_DIR/syslog"
}
