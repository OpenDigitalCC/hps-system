#!/usr/bin/env bats
#
# The auth hook (scripts/ctrl-exec-auth-hook.sh) and a credential bound to a tenant
# (docs/TENANTS.md): beside hps-tenant, the credential may run hps-tenant-define, the
# script that takes a workload definition as the run's input, and only with its own
# tenant as the first argument, decoded as JSON, every element a string. Every other
# script is still denied, hps-tenant-admin (the allocation) among them. The refusal
# reasons must not hold a word that hps-log withholds. Fails closed.

bats_require_minimum_version 1.5.0

FULL="hpsop_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
TENT="hpsop_cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
EVIL="hpsop_dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
GONE="hpsop_eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"

hash_of() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-344.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  mkdir -p "$TEST_DIR/conf" "$TEST_DIR/bin" "$TEST_DIR/launch"
  HOOK="$TEST_DIR/conf/auth-hook-hps"
  export HOOK
  cp "$ROOT/scripts/ctrl-exec-auth-hook.sh" "$HOOK"
  chmod 0755 "$HOOK"
  printf 'ips_agent = ips.lab.hps\nscripts = hps-onboard hps-workload hps-workload-define hps-storage hps-tenant hps-tenant-define hps-tenant-admin\n' > "$TEST_DIR/conf/hps-operator.conf"
  {
    printf 'alice %s\n' "$(hash_of "$FULL")"
    printf 'tina %s acme\n' "$(hash_of "$TENT")"
    printf 'tim %s acme-evil\n' "$(hash_of "$EVIL")"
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

treq() {
  env -u ENVEXEC_ARGS_JSON ENVEXEC_CALLER=api ENVEXEC_LISTENER=tls ENVEXEC_ACTION="${4:-run}" ENVEXEC_SCRIPT="$2" \
    ENVEXEC_HOSTS="${5-ips.lab.hps}" ENVEXEC_SOURCE_IP=10.99.1.50 ENVEXEC_TOKEN="$1" ENVEXEC_USERNAME=erin ENVEXEC_ARGS_JSON="$3" "$API"
}

# ok <json>: tina (acme) may run hps-tenant-define with these args. no <json>: refused with 3.
ok() {
  run treq "$TENT" hps-tenant-define "$1"
  [ "$status" -eq 0 ] || { echo "expected allowed, got $status: $1"; return 1; }
}
no() {
  run treq "$TENT" hps-tenant-define "$1"
  [ "$status" -eq 3 ] || { echo "expected 3, got $status: $1"; return 1; }
}

@test "a tenant credential runs hps-tenant-define for its own tenant, and the run is logged with the tenant" {
  ok '["acme","web"]'
  ok '["acme","web","--replace","--dry-run"]'
  ok '["acme","web","--json"]'
  grep -q 'OPERATOR run operator=tina tenant=acme source=10.99.1.50 user=erin agent=ips.lab.hps script=hps-tenant-define args=\["acme","web"\]' "$TEST_DIR/syslog"
}

@test "hps-tenant-define is denied for another tenant, a prefix, another spelling and anything but a flat array of strings" {
  no '["acme-evil","web"]'
  no '["beta","web"]'
  no '["ac","web"]'
  no '["ACME","web"]'
  no '["web","acme"]'
  no '["acme ","web"]'
  no '[" acme","web"]'
  no '["acme\n","web"]'
  no '["acme\u0000","web"]'
  no '[]'
  no ''
  no 'null'
  no '"acme"'
  no 'acme'
  no '[["acme"],"web"]'
  no '[null,"acme"]'
  no '[1]'
  no '["acme",1]'
  no '["acme",null]'
  no '["acme",["web"]]'
  no '["acme",{"a":"b"}]'
  no '["acme"'
  no '["acme"] x'
  no '{"0":"acme"}'
  grep -q 'DENY action=run script=hps-tenant-define .*operator=tina tenant=acme' "$TEST_DIR/syslog"
  grep -q 'a tenant operator runs hps-tenant-define with its own tenant as the first argument' "$TEST_DIR/syslog"
  run treq "$EVIL" hps-tenant-define '["acme","web"]'
  [ "$status" -eq 3 ]
  run treq "$EVIL" hps-tenant-define '["acme-evil","web"]'
  [ "$status" -eq 0 ]
}

@test "every other script is still denied for a tenant credential, hps-tenant-admin and the plain define among them" {
  for s in hps-workload hps-workload-define hps-storage hps-onboard hps-node hps-tenant-admin hps-tenant-definex Hps-tenant-define \
    'hps-tenant-define ' ' hps-tenant-define' hps-tenant-define/x hps-tenant-define.sh hps-tenant-defin hps-tenant-admin-x ''; do
    run treq "$TENT" "$s" '["acme","web"]'
    [ "$status" -eq 3 ] || { echo "script '$s' got $status"; false; }
  done
  grep -q 'DENY action=run script=hps-tenant-admin .*operator=tina tenant=acme' "$TEST_DIR/syslog"
  grep -q 'a tenant operator runs only hps-tenant and hps-tenant-define, not hps-tenant-admin' "$TEST_DIR/syslog"
}

@test "hps-tenant-define must also be one of the IPS's ips-admin scripts" {
  printf 'ips_agent = ips.lab.hps\nscripts = hps-onboard hps-workload hps-tenant\n' > "$TEST_DIR/conf/hps-operator.conf"
  no '["acme","web"]'
  run treq "$TENT" hps-tenant '["acme","list"]'
  [ "$status" -eq 0 ]
}

@test "hps-tenant-define on another agent, another action, another listener, a revoked credential or without perl is denied" {
  run treq "$TENT" hps-tenant-define '["acme","web"]' run tch-001.lab.hps
  [ "$status" -eq 3 ]
  run treq "$TENT" hps-tenant-define '["acme","web"]' run ''
  [ "$status" -eq 3 ]
  for a in status cancel result 'run ' RUN; do
    run treq "$TENT" hps-tenant-define '["acme","web"]' "$a"
    [ "$status" -eq 3 ] || { echo "action '$a' got $status"; false; }
  done
  ENVEXEC_CALLER=api ENVEXEC_LISTENER=tls ENVEXEC_ACTION= ENVEXEC_SCRIPT=hps-tenant-define ENVEXEC_HOSTS=ips.lab.hps \
    ENVEXEC_SOURCE_IP=10.99.1.50 ENVEXEC_TOKEN="$TENT" ENVEXEC_ARGS_JSON='["acme","web"]' run "$API"
  [ "$status" -eq 3 ]
  run treq "$GONE" hps-tenant-define '["acme","web"]'
  [ "$status" -eq 2 ]
  ENVEXEC_CALLER=api ENVEXEC_LISTENER=tcp ENVEXEC_ACTION=run ENVEXEC_SCRIPT=hps-tenant-define ENVEXEC_HOSTS=ips.lab.hps \
    ENVEXEC_SOURCE_IP=10.99.1.50 ENVEXEC_TOKEN="$TENT" ENVEXEC_ARGS_JSON='["acme","web"]' run "$API"
  [ "$status" -eq 1 ]
  mkdir -p "$TEST_DIR/nobin"
  for t in sha256sum awk logger env; do
    ln -s "$(command -v "$t")" "$TEST_DIR/nobin/$t"
  done
  PATH="$TEST_DIR/nobin" run treq "$TENT" hps-tenant-define '["acme","web"]'
  [ "$status" -eq 3 ]
}

@test "a full operator may run both scripts for any tenant, and hps-tenant-admin" {
  run treq "$FULL" hps-tenant-define '["beta","web","--replace"]'
  [ "$status" -eq 0 ]
  run treq "$FULL" hps-tenant '["beta","list"]'
  [ "$status" -eq 0 ]
  run treq "$FULL" hps-tenant-admin '["set","beta","--mem-mib","4096"]'
  [ "$status" -eq 0 ]
  grep -q 'OPERATOR run operator=alice source=10.99.1.50 user=erin agent=ips.lab.hps script=hps-tenant-admin args=' "$TEST_DIR/syslog"
}

@test "what the hook logs never carries the run's input or a credential" {
  ENVEXEC_BODY='{"name":"web","note":"Zz9-marker"}' ENVEXEC_INPUT='Zz9-marker' run treq "$TENT" hps-tenant-define '["acme","web"]'
  [ "$status" -eq 0 ]
  run ! grep -q 'Zz9-marker' "$TEST_DIR/syslog"
  run ! grep -q "$TENT" "$TEST_DIR/syslog"
}

@test "the refusal reasons of the new branch are not withheld by hps-log" {
  run perl -I"$ROOT/lib/perl" -MHPS::Log -e '
    for my $t ("a tenant operator runs only hps-tenant and hps-tenant-define, not x",
               "a tenant operator runs x with its own tenant as the first argument, and only strings") {
      exit 1 if HPS::Log::is_secret($t);
    }
    exit 0'
  [ "$status" -eq 0 ]
}
