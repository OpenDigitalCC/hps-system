#!/usr/bin/env bats
#
# log_from_host (lib/functions.d/host-functions.sh): the one function http/api/api.sh called for the
# action log_message and never had. It writes one log line "[<mac>] [<function>] <message>" through hps_log,
# every text cleaned first (a message must not start a log line of its own). The last tests run the real
# hps_log with logger shimmed, and the api.sh action itself with the handler's other parts stubbed.

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-336.XXXXXX")"
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  source "$ROOT/lib/functions.d/host-functions.sh"
  mkdir -p "$TEST_DIR/bin"
  cat > "$TEST_DIR/bin/logger" <<'SHIM'
#!/usr/bin/env bash
printf '%s\n' "${!#}" >> "$TEST_DIR/logger.out"
SHIM
  cat > "$TEST_DIR/bin/pgrep" <<'SHIM'
#!/usr/bin/env bash
exit 0
SHIM
  chmod +x "$TEST_DIR/bin/logger" "$TEST_DIR/bin/pgrep"
  export TEST_DIR
  export PATH="$TEST_DIR/bin:$PATH"
  export HPS_LOG="$TEST_DIR/log"
  hps_log() { printf '%s|%s\n' "$1" "$2" >> "$TEST_DIR/hps_log.out"; }
}

teardown() {
  rm -rf "$TEST_DIR"
}

@test "an ordinary message: one line, mac and function in brackets, level info" {
  run log_from_host aa:bb:cc:dd:ee:ff n_set_hostname "waiting for dhcp (attempt 3/10)"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(cat "$TEST_DIR/hps_log.out")" = "info|[aa:bb:cc:dd:ee:ff] [n_set_hostname] waiting for dhcp (attempt 3/10)" ]
}

@test "the fourth argument sets the level: err and error, warn and warning, debug; anything else is info" {
  log_from_host m f one err
  log_from_host m f two error
  log_from_host m f three warn
  log_from_host m f four warning
  log_from_host m f five debug
  log_from_host m f six loud
  [ "$(cut -d'|' -f1 "$TEST_DIR/hps_log.out" | paste -sd' ')" = "error error warn warn debug info" ]
}

@test "missing mac and function are named unknown" {
  log_from_host "" "" hello
  [ "$(cat "$TEST_DIR/hps_log.out")" = "info|[unknown] [unknown] hello" ]
}

@test "a line break, a percent sign and a backslash in any of the three texts cannot start a log line of its own" {
  log_from_host $'aa\nbb' $'f%0ag' $'first\nsecond %0a third \\n'
  [ "$(wc -l < "$TEST_DIR/hps_log.out")" -eq 1 ]
  grep -qF '[aa | bb] [f?0ag] first | second ?0a third ?n' "$TEST_DIR/hps_log.out"
}

@test "the message is cut to the message limit and the function to 40 characters" {
  long="$(printf 'x%.0s' $(seq 1 1500))"
  log_from_host m "$long" "$long"
  line="$(cat "$TEST_DIR/hps_log.out")"
  fn="${line#*\] \[}"
  fn="${fn%%\]*}"
  [ "${#fn}" -eq 40 ]
  msg="${line##*\] }"
  [ "${#msg}" -eq 1000 ]
}

@test "with the real hps_log one message makes one syslog line, however it is written" {
  (
    source "$ROOT/lib/functions-core-lib.sh"
    log_from_host aa:bb:cc:dd:ee:ff w $'one\ntwo %0a three'
  )
  [ "$(wc -l < "$TEST_DIR/logger.out")" -eq 1 ]
  grep -qF '[aa:bb:cc:dd:ee:ff] [w] one | two ?0a three' "$TEST_DIR/logger.out"
}

@test "api.sh calls it with the request's mac, function and message, and the library that api.sh loads (every file of functions.d) defines it once" {
  grep -q '^      log_from_host "${REQUEST_MAC:-unknown}" "$function" "$message"$' "$ROOT/http/api/api.sh"
  grep -q 'for func_lib in "${LIB_DIR}/functions.d"/\*.sh' "$ROOT/lib/functions.sh"
  [ "$(grep -rhc '^log_from_host() {' "$ROOT/lib/functions.d" | paste -sd+ | bc)" -eq 1 ]
}
