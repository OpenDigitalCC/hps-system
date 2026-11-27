#!/usr/bin/env bats
#
# cmd=log_message (boot_manager.sh) intake: the message and function name are
# untrusted text. host_log_message_normalise cuts them and keeps a line break, % or
# \ (which hps_log decodes) from starting a log line of its own. The last tests run
# the real hps_log with logger shimmed, to count the lines that would be written.

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-333.XXXXXX")"
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  source "$ROOT/lib/functions.d/host-functions.sh"
  mkdir -p "$TEST_DIR/bin"
  cat > "$TEST_DIR/bin/logger" <<'SHIM'
#!/usr/bin/env bash
# the message is the last argument; print it as the syslog line(s) it would make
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
}

teardown() {
  rm -rf "$TEST_DIR"
}

# real_log <text>: the text through the cleaner and the real hps_log.
real_log() {
  (
    source "$ROOT/lib/functions-core-lib.sh"
    msg="$(host_log_message_normalise "$1")"
    hps_log info "$msg"
  )
}

@test "an ordinary message is unchanged" {
  run host_log_message_normalise "n_set_hostname: waiting for dhcp (attempt 3/10), eth0 up"
  [ "$status" -eq 0 ]
  [ "$output" = "n_set_hostname: waiting for dhcp (attempt 3/10), eth0 up" ]
}

@test "a line break becomes a separator, not a new line" {
  run host_log_message_normalise $'first\nsecond\r\nthird'
  [ "$output" = "first | second | third" ]
  [ "$(printf '%s\n' "$output" | wc -l)" -eq 1 ]
}

@test "control characters, % and backslash become ?" {
  run host_log_message_normalise $'a\x01b\x1bc%0ad\\ne'
  [ "$output" = "a?b?c?0ad?ne" ]
}

@test "an over-long message is cut to 1000 characters; a given max is honoured" {
  long="$(head -c 5000 /dev/zero | tr '\0' x)"
  run host_log_message_normalise "$long"
  [ "${#output}" -eq 1000 ]
  run host_log_message_normalise "$long" 40
  [ "${#output}" -eq 40 ]
}

@test "many line breaks are cut as well" {
  nl="$(printf '\n%.0s' $(seq 1 2000))"
  run host_log_message_normalise "$nl"
  [ "${#output}" -le 1000 ]
  [[ "$output" != *$'\n'* ]]
}

@test "an encoded newline cannot produce a second log line" {
  # the CGI decodes %0a once to a real newline; hps_log would decode a %0a again
  : > "$TEST_DIR/logger.out"
  real_log $'honest\n[2026-11-27 10:00:00] [urgent] forged line'
  [ "$(wc -l < "$TEST_DIR/logger.out")" -eq 1 ]
  : > "$TEST_DIR/logger.out"
  real_log 'honest%0a[2026-11-27 10:00:00] [urgent] forged line'
  [ "$(wc -l < "$TEST_DIR/logger.out")" -eq 1 ]
  : > "$TEST_DIR/logger.out"
  real_log 'honest\nforged'
  [ "$(wc -l < "$TEST_DIR/logger.out")" -eq 1 ]
}

@test "an ordinary message through the real hps_log is one line carrying the text" {
  : > "$TEST_DIR/logger.out"
  real_log "n_boot: step done in 4 s"
  [ "$(wc -l < "$TEST_DIR/logger.out")" -eq 1 ]
  [[ "$(cat "$TEST_DIR/logger.out")" == *"n_boot: step done in 4 s" ]]
}

@test "boot_manager.sh cleans the message and the function name" {
  run grep -c '\$(host_log_message_normalise ' "$ROOT/http/cgi-bin/boot_manager.sh"
  [ "$output" -eq 2 ]
}
