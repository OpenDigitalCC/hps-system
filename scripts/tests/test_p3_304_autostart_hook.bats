#!/usr/bin/env bats
#
# Guests after a host restart: after a pairing is approved, http/api/api.sh queues
# `workload-autostart <mac>` for every host that pairs, whatever its TYPE, behind the
# net and storage hooks: when a net-up was queued the job names it (--after-net-job
# <id>), when a storage-up was queued it names that too (--after-job <id>), when the
# storage-up could not be queued no autostart is queued, and a host with neither
# hook's job gets the job with nothing to wait for.
# Same CGI rig as test_p3_199 (fake function library, real job helpers).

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

@test "1: a converged host with a pool: the autostart follows the storage-up and names it" {
  host TYPE SCH,TCH
  host os_id x86_64:nixos:26.05
  host storage_state up
  run call_api
  [ "$status" -eq 0 ]
  [[ "$output" == *'"paired": true'* ]]
  [ "$(kinds)" = "net-up storage-up workload-autostart workload-autostart-retry" ]
  up=$(jq -r .id "$(job_of storage-up)")
  net=$(jq -r .id "$(job_of net-up)")
  [ "$(jq -c .args "$(job_of workload-autostart)")" = "[\"aabbccddee01\",\"--after-net-job\",\"$net\",\"--after-job\",\"$up\"]" ]
  grep -q "autostart hook: queued workload-autostart for aabbccddee01 as job .* (after net-up job $net) (after storage-up job $up)" "$TEST_DIR/hps.log"
  # the retry job waits for the storage-up only
  [ "$(jq -c .args "$(job_of workload-autostart-retry)")" = "[\"aabbccddee01\",\"--after-job\",\"$up\"]" ]
}

@test "2: a compute host with no pool: the autostart follows the net-up and has no storage-up to follow" {
  host TYPE TCH
  host os_id x86_64:nixos:26.05
  run call_api
  [ "$status" -eq 0 ]
  [ "$(kinds)" = "net-up workload-autostart" ]
  net=$(jq -r .id "$(job_of net-up)")
  [ "$(jq -c .args "$(job_of workload-autostart)")" = "[\"aabbccddee01\",\"--after-net-job\",\"$net\"]" ]
  grep -q "autostart hook: queued workload-autostart for aabbccddee01 as job .* (after net-up job $net)" "$TEST_DIR/hps.log"
}

@test "2b: a net-up that could not be queued: the autostart is queued as before, with nothing to wait for" {
  host TYPE TCH
  host os_id x86_64:nixos:26.05
  FAKE_FAIL_KIND=net-up run call_api
  [ "$status" -eq 0 ]
  [ "$(kinds)" = "workload-autostart" ]
  [ "$(jq -c .args "$(job_of workload-autostart)")" = '["aabbccddee01"]' ]
}

@test "2c: a host the net hook does nothing for (not NixOS): the autostart is queued as before" {
  host TYPE TCH
  host os_id x86_64:debian:13
  run call_api
  [ "$status" -eq 0 ]
  [ "$(kinds)" = "workload-autostart" ]
  [ "$(jq -c .args "$(job_of workload-autostart)")" = '["aabbccddee01"]' ]
}

@test "2d: the request resets the net-up job id, so a pairing never names another one's job" {
  run grep -c 'API_NET_UP_JOB=""' "$ROOT/http/api/api.sh"
  [ "$output" -ge 1 ]
}

@test "3: a storage-only host (SCH) gets the autostart too, behind its storage-up" {
  host TYPE SCH
  host storage_state up
  run call_api
  [ "$status" -eq 0 ]
  [ "$(kinds)" = "storage-up workload-autostart workload-autostart-retry" ]
  up=$(jq -r .id "$(job_of storage-up)")
  [ "$(jq -c .args "$(job_of workload-autostart)")" = "[\"aabbccddee01\",\"--after-job\",\"$up\"]" ]
}

@test "4: a host with no TYPE at all gets the autostart as well" {
  run call_api
  [ "$status" -eq 0 ]
  [ "$(kinds)" = "workload-autostart" ]
  [ "$(jq -c .args "$(job_of workload-autostart)")" = '["aabbccddee01"]' ]
}

@test "5: the storage-up could not be queued: no autostart, an error line, the pairing succeeds" {
  host TYPE SCH,TCH
  host storage_state up
  FAKE_FAIL_KIND=storage-up run call_api
  [ "$status" -eq 0 ]
  [[ "$output" == *'"paired": true'* ]]
  [ -z "$(kinds)" ]
  grep -q "storage hook: could not queue storage-up for aabbccddee01" "$TEST_DIR/hps.log"
  grep -q "autostart hook: storage-up for $FAKE_MAC could not be queued; no guest is started" "$TEST_DIR/hps.log"
}

@test "6: the autostart could not be queued: logged, the pairing succeeds" {
  host TYPE TCH
  FAKE_FAIL_KIND=workload-autostart run call_api
  [ "$status" -eq 0 ]
  [[ "$output" == *'"paired": true'* ]]
  grep -q "autostart hook: could not queue workload-autostart for aabbccddee01" "$TEST_DIR/hps.log"
}

@test "7: a denied pairing queues nothing" {
  host TYPE SCH,TCH
  host storage_state up
  FAKE_APPROVE_RC=1 run call_api
  [[ "$output" == *"403"* ]]
  [ -z "$(kinds)" ]
  run ! grep -q "autostart hook" "$TEST_DIR/hps.log"
}

@test "8: a second pairing of the host, its pool record gone: the autostart names no storage-up" {
  host TYPE SCH,TCH
  host storage_state up
  run call_api
  [ "$status" -eq 0 ]
  rm -f "$HPS_JOBS_DIR"/new/*.json
  rm -f "$TEST_DIR/hosts/$FAKE_MAC/storage_state"
  run call_api
  [ "$(jq -c .args "$(job_of workload-autostart)")" = '["aabbccddee01"]' ]
}

@test "9: the bash job validator takes workload-autostart <mac> [--after-job <id>] only" {
  # shellcheck source=/dev/null
  source "$ROOT/lib/functions.d/jobs-functions.sh"
  hps_job_validate workload-autostart aabbccddee01
  hps_job_validate workload-autostart aabbccddee01 --after-job 0a1b2c3d
  run hps_job_validate workload-autostart
  [ "$status" -eq 1 ]
  run hps_job_validate workload-autostart sch-001
  [ "$status" -eq 1 ]
  run hps_job_validate workload-autostart aabbccddee01 --after-job
  [ "$status" -eq 1 ]
  run hps_job_validate workload-autostart aabbccddee01 --after-job XYZ
  [ "$status" -eq 1 ]
  run hps_job_validate workload-autostart aabbccddee01 --dry-run 0a1b2c3d
  [ "$status" -eq 1 ]
  run hps_job_validate workload-autostart aabbccddee01 --after-job 0a1b2c3d x
  [ "$status" -eq 1 ]
  hps_job_validate workload-autostart aabbccddee01 --after-job 0a1b2c3d --on-storage-arrival
  run hps_job_validate workload-autostart aabbccddee01 --on-storage-arrival
  [ "$status" -eq 1 ]
  run hps_job_validate workload-autostart aabbccddee01 --after-job 0a1b2c3d --dry-run
  [ "$status" -eq 1 ]
  run hps_job_validate workload-autostart-retry aabbccddee01 --after-job 0a1b2c3d --on-storage-arrival
  [ "$status" -eq 1 ]
  run perl -I "$ROOT/lib/perl" -MHPS::Jobs -e 'print defined HPS::Jobs::validate("workload-autostart", "aabbccddee01", "--after-job", "0a1b2c3d", "--on-storage-arrival") ? "refused" : "ok"'
  [ "$output" = "ok" ]
}

# every argument list below is judged by the Bash and the Perl validator alike; they must agree
@test "9b: the bash and Perl validators agree on workload-autostart with --after-net-job" {
  # shellcheck source=/dev/null
  source "$ROOT/lib/functions.d/jobs-functions.sh"
  local m=aabbccddee01 n=1a2b3c4d u=0a1b2c3d
  local -a good=(
    "$m"
    "$m --after-net-job $n"
    "$m --after-job $u"
    "$m --after-net-job $n --after-job $u"
    "$m --after-job $u --on-storage-arrival"
    "$m --after-net-job $n --after-job $u --on-storage-arrival"
  )
  local -a bad=(
    "$m --after-net-job"
    "$m --after-net-job XYZ"
    "$m --after-net-job $n --after-net-job $n"
    "$m --after-job $u --after-net-job $n"
    "$m --after-net-job $n --on-storage-arrival"
    "$m --on-storage-arrival"
    "$m --after-net-job $n --after-job $u x"
    "$m --after-net-job $n --after-job $u --on-storage-arrival x"
    "$m --after-net-job $n --dry-run"
    "$m --after-net-job ${n}0"
  )
  local args
  for args in "${good[@]}"; do
    # shellcheck disable=SC2086
    hps_job_validate workload-autostart $args
    # shellcheck disable=SC2086
    run perl -I "$ROOT/lib/perl" -MHPS::Jobs -e 'print defined HPS::Jobs::validate("workload-autostart", @ARGV) ? "refused" : "ok"' -- $args
    [ "$output" = "ok" ]
  done
  for args in "${bad[@]}"; do
    # shellcheck disable=SC2086
    run hps_job_validate workload-autostart $args
    [ "$status" -eq 1 ]
    # shellcheck disable=SC2086
    run perl -I "$ROOT/lib/perl" -MHPS::Jobs -e 'print defined HPS::Jobs::validate("workload-autostart", @ARGV) ? "refused" : "ok"' -- $args
    [ "$output" = "refused" ]
  done
  # the retry job has no net-up
  run hps_job_validate workload-autostart-retry $m --after-net-job $n
  [ "$status" -eq 1 ]
}

@test "10: hps-jobs lists the kind in its usage and the Perl allowlist agrees with the Bash one" {
  run grep -c "workload-autostart <mac> \[--after-net-job <id>\] \[--after-job <id>" "$ROOT/bin/hps-jobs"
  [ "$output" -ge 1 ]
  run perl -I "$ROOT/lib/perl" -MHPS::Jobs -e 'print defined HPS::Jobs::validate("workload-autostart", "aabbccddee01", "--after-job", "0a1b2c3d") ? "refused" : "ok"'
  [ "$output" = "ok" ]
  run perl -I "$ROOT/lib/perl" -MHPS::Jobs -e 'print defined HPS::Jobs::validate("workload-autostart", "aabbccddee01", "--after-job", "XYZ") ? "refused" : "ok"'
  [ "$output" = "refused" ]
}

@test "11: hps-issue-watch runs the guest watch with the healer, and every new file compiles" {
  run grep -c 'HPS::GuestWatch' "$ROOT/bin/hps-issue-watch"
  [ "$output" -ge 2 ]
  run grep -F '$guests->tick' "$ROOT/bin/hps-issue-watch"
  [ "$status" -eq 0 ]
  run perl -I "$ROOT/lib/perl" -c "$ROOT/bin/hps-issue-watch"
  [ "$status" -eq 0 ]
  run perl -I "$ROOT/lib/perl" -c "$ROOT/bin/hps-workload"
  [ "$status" -eq 0 ]
  run perl -I "$ROOT/lib/perl" -c "$ROOT/lib/perl/HPS/Workload/Autostart.pm"
  [ "$status" -eq 0 ]
}

@test "12: a pairing storage host also gets a workload-autostart-retry behind its storage-up, and the log line says why" {
  host TYPE SCH
  host storage_state up
  run call_api
  [ "$status" -eq 0 ]
  [ "$(kinds)" = "storage-up workload-autostart workload-autostart-retry" ]
  up=$(jq -r .id "$(job_of storage-up)")
  [ "$(jq -c .args "$(job_of workload-autostart-retry)")" = "[\"aabbccddee01\",\"--after-job\",\"$up\"]" ]
  grep -q "autostart hook: queued workload-autostart-retry for aabbccddee01 as job .* (after storage-up job $up): storage arrived" "$TEST_DIR/hps.log"
}

@test "13: a host with no storage-up (a compute host with no pool) queues no retry" {
  host TYPE TCH
  run call_api
  [ "$status" -eq 0 ]
  [ "$(kinds)" = "workload-autostart" ]
}

@test "14: the retry could not be queued: logged, the pairing and the host's own autostart stand" {
  host TYPE SCH
  host storage_state up
  FAKE_FAIL_KIND=workload-autostart-retry run call_api
  [ "$status" -eq 0 ]
  [[ "$output" == *'"paired": true'* ]]
  [ "$(kinds)" = "storage-up workload-autostart" ]
  grep -q "autostart hook: could not queue workload-autostart-retry for aabbccddee01" "$TEST_DIR/hps.log"
}

@test "15: the storage-up could not be queued: no retry either" {
  host TYPE SCH
  host storage_state up
  FAKE_FAIL_KIND=storage-up run call_api
  [ -z "$(kinds)" ]
}

@test "16: the bash job validator takes workload-autostart-retry <mac> --after-job <id> only, and agrees with Perl" {
  # shellcheck source=/dev/null
  source "$ROOT/lib/functions.d/jobs-functions.sh"
  hps_job_validate workload-autostart-retry aabbccddee01 --after-job 0a1b2c3d
  run hps_job_validate workload-autostart-retry aabbccddee01
  [ "$status" -eq 1 ]
  run hps_job_validate workload-autostart-retry aabbccddee01 --after-job XYZ
  [ "$status" -eq 1 ]
  run hps_job_validate workload-autostart-retry sch-001 --after-job 0a1b2c3d
  [ "$status" -eq 1 ]
  run hps_job_validate workload-autostart-retry aabbccddee01 --dry-run 0a1b2c3d
  [ "$status" -eq 1 ]
  run perl -I "$ROOT/lib/perl" -MHPS::Jobs -e 'print defined HPS::Jobs::validate("workload-autostart-retry", "aabbccddee01") ? "refused" : "ok"'
  [ "$output" = "refused" ]
  run grep -c "workload-autostart-retry <mac> --after-job <id>" "$ROOT/bin/hps-jobs"
  [ "$output" -ge 1 ]
}
