#!/usr/bin/env bats
#
# scripts/cluster-bootstrap.sh and the cluster key onboard_new_machines (docs/OPERATOR.md "Adopt, audit, role"): a
# cluster the script creates offers its new machines; a cluster that exists keeps what it has (unset means audit at
# once), so a code carry changes no running cluster. Real script, real registry, temp HPS_BASE (as test_p1_80).

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-602.XXXXXX")"
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$ROOT/scripts/cluster-bootstrap.sh"
  export HPS_SYSTEM_PATH="$ROOT"
  mkdir -p "$TEST_DIR/bin"
  printf '#!/usr/bin/env bash\necho "$*" >> "%s/logger.log"\n' "$TEST_DIR" > "$TEST_DIR/bin/logger"
  chmod +x "$TEST_DIR/bin/logger"
  export PATH="$TEST_DIR/bin:$PATH"
  export HPS_RESOLV_CONF="$TEST_DIR/resolv.conf"
  export HPS_BASE="$TEST_DIR/base"
  DB="$HPS_BASE/hps-config/clusters/lab/cluster.db"
  ARGS=(--name lab --dhcp-iface ens9 --network 10.100.1.0/24 --ips-ip 10.100.1.1
        --dhcp-range 10.100.1.100-10.100.1.199 --dns-domain lab.hps)
}

teardown() {
  rm -rf "$TEST_DIR"
}

@test "a cluster the script creates has onboard_new_machines=offer" {
  run "$SCRIPT" "${ARGS[@]}"
  [ "$status" -eq 0 ]
  [ "$(jq -r . "$DB/onboard_new_machines.json")" = "offer" ]
}

@test "--force on an existing cluster does not write the key: unset stays audit" {
  run "$SCRIPT" "${ARGS[@]}"
  [ "$status" -eq 0 ]
  rm "$DB/onboard_new_machines.json"
  run "$SCRIPT" "${ARGS[@]}" --force
  [ "$status" -eq 0 ]
  [ ! -e "$DB/onboard_new_machines.json" ]
}

@test "--force on an existing cluster keeps a value the person set" {
  run "$SCRIPT" "${ARGS[@]}"
  [ "$status" -eq 0 ]
  printf '"audit"' > "$DB/onboard_new_machines.json"
  run "$SCRIPT" "${ARGS[@]}" --force
  [ "$status" -eq 0 ]
  [ "$(jq -r . "$DB/onboard_new_machines.json")" = "audit" ]
}

@test "--onboard-new-machines audit and --audit-max-concurrent are written into a cluster the script creates" {
  run "$SCRIPT" "${ARGS[@]}" --onboard-new-machines audit --audit-max-concurrent 5
  [ "$status" -eq 0 ]
  [ "$(jq -r . "$DB/onboard_new_machines.json")" = "audit" ]
  [ "$(jq -r . "$DB/audit_max_concurrent.json")" = "5" ]
}

@test "without the options: offer, and audit_max_concurrent stays unset (the catalogue default)" {
  run "$SCRIPT" "${ARGS[@]}"
  [ "$status" -eq 0 ]
  [ "$(jq -r . "$DB/onboard_new_machines.json")" = "offer" ]
  [ ! -e "$DB/audit_max_concurrent.json" ]
}

@test "0 audits at once (no limit) is written as 0" {
  run "$SCRIPT" "${ARGS[@]}" --audit-max-concurrent 0
  [ "$status" -eq 0 ]
  [ "$(jq -r . "$DB/audit_max_concurrent.json")" = "0" ]
}

@test "--check names the two answers and writes nothing; a bad value is refused" {
  run "$SCRIPT" --check "${ARGS[@]}" --onboard-new-machines audit --audit-max-concurrent 5
  [ "$status" -eq 0 ]
  [[ "$output" == *"new machines       audit"* ]]
  [[ "$output" == *"audits at once     5"* ]]
  [ ! -e "$HPS_BASE" ]
  run "$SCRIPT" --check "${ARGS[@]}" --onboard-new-machines sometimes
  [ "$status" -eq 1 ]
  [[ "$output" == *"expected offer or audit"* ]]
  run "$SCRIPT" --check "${ARGS[@]}" --audit-max-concurrent 1001
  [ "$status" -eq 1 ]
  [[ "$output" == *"0 to 1000"* ]]
  run "$SCRIPT" --check "${ARGS[@]}" --audit-max-concurrent lots
  [ "$status" -eq 1 ]
}
