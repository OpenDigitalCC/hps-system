#!/usr/bin/env bats
#
# Rebuild R1, L4: the pairing hooks for a base host (TYPE BASE): no storage-up, no net-up, no retry, and a workload-autostart
# with nothing to wait for: its machines start with no storage host up. A TCH host, which has both, is the contrast.
bats_require_minimum_version 1.5.0

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-302.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  mkdir -p "$TEST_DIR/tree/http/api" "$TEST_DIR/tree/lib" "$TEST_DIR/hosts"
  cp "$ROOT/http/api/api.sh" "$TEST_DIR/tree/http/api/api.sh"
  export HPS_JOBS_DIR="$TEST_DIR/jobs"
  cat > "$TEST_DIR/tree/lib/functions.sh" <<EOT
hps_log() { echo "\$*" >> "$TEST_DIR/hps.log"; }
source "$ROOT/lib/hps-state.sh"
source "$ROOT/lib/functions.d/jobs-functions.sh"
# FAKE_FAIL_KIND: the queue refuses jobs of that kind
eval "\$(declare -f hps_job_submit | sed '1s/hps_job_submit/hps_job_submit_real/')"
hps_job_submit() {
  [[ "\$1" == "\${FAKE_FAIL_KIND:-}" ]] && return 1
  hps_job_submit_real "\$@"
}
hps_origin_tag() { echo "\$FAKE_MAC"; }
host_config_exists() { return 0; }
cgi_resolve_caller_mac() { echo "\$1"; }
ce_approve_pair_request() { return "\${FAKE_APPROVE_RC:-0}"; }
host_registry() {
  local f="$TEST_DIR/hosts/\$1/\$3"
  [[ "\$2" == get && -f "\$f" ]] && cat "\$f"
}
EOT
  export FAKE_MAC="aa:bb:cc:dd:ee:01"
  mkdir -p "$TEST_DIR/hosts/$FAKE_MAC"
  export BODY='{"action":"ctrl_exec_pair_request","reqid":"R1"}'
}

teardown() {
  rm -rf "$TEST_DIR"
}

call_api() {
  REQUEST_METHOD=POST CONTENT_TYPE=application/json CONTENT_LENGTH="${#BODY}" \
    REMOTE_ADDR=10.0.0.9 bash "$TEST_DIR/tree/http/api/api.sh" <<< "$BODY"
}

host() {
  printf '%s' "$2" > "$TEST_DIR/hosts/$FAKE_MAC/$1"
}

# job_of <kind>: the file of the queued job of that kind.
job_of() {
  grep -l "\"kind\":\"$1\"" "$HPS_JOBS_DIR"/new/*.json
}

kinds() {
  local f
  for f in "$HPS_JOBS_DIR"/new/*.json; do
    [[ -e "$f" ]] && jq -r .kind "$f"
  done | sort | paste -sd' ' -
}

@test "a BASE host that pairs gets one job, workload-autostart, with nothing named to wait for" {
  host STATE NETWORK_BOOT
  host TYPE BASE
  host os_id x86_64:nixos:26.05
  run call_api
  [ "$status" -eq 0 ]
  [[ "$output" == *'"paired": true'* ]]
  [ "$(kinds)" = "workload-autostart" ]
  f=$(job_of workload-autostart)
  run ! grep -q -e "--after-job" -e "--after-net-job" "$f"
  grep -q "storage hook: .* is not an SCH host" "$TEST_DIR/hps.log"
  grep -q "net hook: .* is not an SCH or TCH host" "$TEST_DIR/hps.log"
}

@test "a BASE host with a storage_state key still gets no storage-up and no retry" {
  host STATE NETWORK_BOOT
  host TYPE BASE
  host storage_state up
  run call_api
  [ "$status" -eq 0 ]
  [ "$(kinds)" = "workload-autostart" ]
}

@test "contrast: a TCH,SCH host with a pool gets net-up, storage-up, autostart (naming both) and the retry" {
  host STATE NETWORK_BOOT
  host TYPE SCH,TCH
  host os_id x86_64:nixos:26.05
  host storage_state up
  run call_api
  [ "$status" -eq 0 ]
  [ "$(kinds)" = "net-up storage-up workload-autostart workload-autostart-retry" ]
  grep -q -e "--after-job" "$(job_of workload-autostart)"
}
