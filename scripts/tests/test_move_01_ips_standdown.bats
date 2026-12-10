#!/usr/bin/env bats
#
# Moving a base host to the layer, the single-host cutover, step 10: `hps-bootstrap ips-standdown` (bin/hps-ips-standdown) stops the
# serving daemons of the OLD boot server through supervisord and marks the state so that a container restart does not start them.
# supervisorctl is a shim over a state directory; the supervisor configuration is a fixture. Nothing here touches a machine.

ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
TOOL="$ROOT/bin/hps-ips-standdown"
SERVING="dnsmasq lighttpd ctrl-exec-api chronyd"
LOOPS="hps-jobs hps-monitor hps-dhcp-guard hps-issue-watch hps-state-sync hps-ips-warm hps-ctrl-exec-maintain"
KEPT="rsyslogd hps-log-rotate ctrl-exec-agent"

setup() {
  T="$BATS_TEST_TMPDIR"
  export HPS_CONFIG_BASE="$T/hps-config"
  mkdir -p "$HPS_CONFIG_BASE/services" "$T/sctl"
  export HPS_STANDDOWN_CONF="$HPS_CONFIG_BASE/services/supervisord.conf"
  export HPS_STANDDOWN_SUPERVISORCTL="$T/supervisorctl"
  export FAKE_SCTL="$T/sctl"
  : > "$HPS_STANDDOWN_CONF"
  for p in $SERVING $LOOPS $KEPT; do
    printf '[program:%s]\ncommand=/bin/true\nautostart=true\nautorestart=true\n\n' "$p" >> "$HPS_STANDDOWN_CONF"
    echo RUNNING > "$FAKE_SCTL/$p"
  done
  cat > "$HPS_STANDDOWN_SUPERVISORCTL" << 'EOF'
#!/bin/bash
# supervisorctl shim: -c CONF pid | status NAME | stop NAME | start NAME. FAKE_SCTL_DOWN: supervisord does not answer.
# FAKE_SCTL_STUCK: a program that does not stop. FAKE_SCTL_NOSTART: one that does not start.
shift 2
echo "$*" >> "$FAKE_SCTL/calls"
[[ -n ${FAKE_SCTL_DOWN:-} ]] && exit 2
case $1 in
  pid) echo 1 ;;
  status) printf '%s   %s   pid 9, uptime 0:01:00\n' "$2" "$(cat "$FAKE_SCTL/$2")" ;;
  stop) [[ $2 == "${FAKE_SCTL_STUCK:-}" ]] || echo STOPPED > "$FAKE_SCTL/$2" ;;
  start) [[ $2 == "${FAKE_SCTL_NOSTART:-}" ]] || echo RUNNING > "$FAKE_SCTL/$2" ;;
esac
exit 0
EOF
  chmod +x "$HPS_STANDDOWN_SUPERVISORCTL"
  printf 'since=1795999000\nby=test\nreason=cutover\n' > "$HPS_CONFIG_BASE/FREEZE"
}

autostart_of() { awk -v n="[program:$1]" '$0 == n { f = 1; next } f && /^autostart=/ { print; exit }' "$HPS_STANDDOWN_CONF"; }

@test "dry run is the default: nothing is stopped, written or marked" {
  run "$TOOL"
  [ "$status" -eq 0 ]
  [[ "$output" == *"IPS-STANDDOWN plan: stop hps-state-sync hps-ips-warm hps-jobs hps-issue-watch hps-monitor hps-dhcp-guard hps-ctrl-exec-maintain ctrl-exec-api lighttpd chronyd dnsmasq (in this order)"* ]]
  [[ "$output" == *"dry run: nothing changed; add --apply to act"* ]]
  [ ! -e "$HPS_CONFIG_BASE/STANDDOWN" ]
  [ ! -e "$FAKE_SCTL/calls" ]
  [ "$(autostart_of dnsmasq)" = autostart=true ]
}

@test "--apply stops the serving daemons and the loops, dnsmasq last, and writes the mark" {
  run "$TOOL" --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"IPS-STANDDOWN done: 11 programs stopped"* ]]
  [ -e "$HPS_CONFIG_BASE/STANDDOWN" ]
  for p in $SERVING $LOOPS; do [ "$(cat "$FAKE_SCTL/$p")" = STOPPED ]; done
  [ "$(grep '^stop ' "$FAKE_SCTL/calls" | tail -n 1)" = "stop dnsmasq" ]
  [ "$(grep '^stop ' "$FAKE_SCTL/calls" | head -n 1)" = "stop hps-state-sync" ]
}

@test "--apply leaves the container's own logging and agent running" {
  run "$TOOL" --apply
  [ "$status" -eq 0 ]
  for p in $KEPT; do [ "$(cat "$FAKE_SCTL/$p")" = RUNNING ]; [ "$(autostart_of "$p")" = autostart=true ]; done
  run grep -c -E '^stop (rsyslogd|hps-log-rotate|ctrl-exec-agent)' "$FAKE_SCTL/calls"
  [ "$output" = 0 ]
}

@test "--apply writes autostart=false for the stopped programs, so a restart does not start them" {
  run "$TOOL" --apply
  [ "$status" -eq 0 ]
  for p in $SERVING $LOOPS; do [ "$(autostart_of "$p")" = autostart=false ]; done
}

@test "the container's start with the mark keeps them off: --prepare" {
  run "$TOOL" --apply
  [ "$status" -eq 0 ]
  sed -i 's/^autostart=false/autostart=true/' "$HPS_STANDDOWN_CONF"
  run "$TOOL" --prepare
  [ "$status" -eq 0 ]
  [[ "$output" == *"the mark "*" is there; 11 programs are not started with the container"* ]]
  for p in $SERVING $LOOPS; do [ "$(autostart_of "$p")" = autostart=false ]; done
  for p in $KEPT; do [ "$(autostart_of "$p")" = autostart=true ]; done
}

@test "--prepare without the mark leaves every program autostart=true and says nothing" {
  run "$TOOL" --prepare
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  for p in $SERVING $LOOPS $KEPT; do [ "$(autostart_of "$p")" = autostart=true ]; done
}

@test "the stand-down is refused while the state is not frozen, and changes nothing" {
  rm -f "$HPS_CONFIG_BASE/FREEZE"
  run "$TOOL" --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"this boot server is not frozen"* ]]
  [ ! -e "$HPS_CONFIG_BASE/STANDDOWN" ]
  [ ! -e "$FAKE_SCTL/calls" ]
}

@test "--unfrozen-ok stands down an unfrozen boot server" {
  rm -f "$HPS_CONFIG_BASE/FREEZE"
  run "$TOOL" --unfrozen-ok --apply
  [ "$status" -eq 0 ]
  [ -e "$HPS_CONFIG_BASE/STANDDOWN" ]
}

@test "supervisord that does not answer is refused before the mark is written" {
  FAKE_SCTL_DOWN=1 run "$TOOL" --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"supervisord does not answer"* ]]
  [ ! -e "$HPS_CONFIG_BASE/STANDDOWN" ]
  [ "$(autostart_of dnsmasq)" = autostart=true ]
}

@test "a program that does not stop is named, the exit is 1 and the mark stays" {
  FAKE_SCTL_STUCK=lighttpd run "$TOOL" --apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"lighttpd: still running"* ]]
  [[ "$output" == *"FAILED: a program did not stop; the mark stays"* ]]
  [ -e "$HPS_CONFIG_BASE/STANDDOWN" ]
}

@test "repeating the stand-down says the same again" {
  run "$TOOL" --apply
  [ "$status" -eq 0 ]
  run "$TOOL" --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"already marked"* ]]
  [[ "$output" == *"IPS-STANDDOWN done: 11 programs stopped"* ]]
}

@test "--resume is a dry run by default" {
  run "$TOOL" --apply
  [ "$status" -eq 0 ]
  run "$TOOL" --resume
  [ "$status" -eq 0 ]
  [[ "$output" == *"dry run: nothing changed"* ]]
  [ -e "$HPS_CONFIG_BASE/STANDDOWN" ]
  [ "$(cat "$FAKE_SCTL/dnsmasq")" = STOPPED ]
}

@test "--resume --apply starts dnsmasq first, writes autostart=true and removes the mark" {
  run "$TOOL" --apply
  [ "$status" -eq 0 ]
  : > "$FAKE_SCTL/calls"
  run "$TOOL" --resume --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"IPS-STANDDOWN done: 11 programs running; the mark is removed"* ]]
  [ ! -e "$HPS_CONFIG_BASE/STANDDOWN" ]
  for p in $SERVING $LOOPS; do [ "$(cat "$FAKE_SCTL/$p")" = RUNNING ]; [ "$(autostart_of "$p")" = autostart=true ]; done
  [ "$(grep '^start ' "$FAKE_SCTL/calls" | head -n 1)" = "start dnsmasq" ]
}

@test "a program that does not start on --resume keeps the mark, exit 1" {
  run "$TOOL" --apply
  [ "$status" -eq 0 ]
  FAKE_SCTL_NOSTART=chronyd run "$TOOL" --resume --apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"chronyd: not running"* ]]
  [ -e "$HPS_CONFIG_BASE/STANDDOWN" ]
}

@test "a program missing from the configuration is skipped" {
  sed -i '/^\[program:chronyd\]/,/^$/d' "$HPS_STANDDOWN_CONF"
  run "$TOOL" --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"IPS-STANDDOWN done: 10 programs stopped"* ]]
}

@test "usage errors exit 2" {
  run "$TOOL" --resume --unfrozen-ok
  [ "$status" -eq 2 ]
  run "$TOOL" --bogus
  [ "$status" -eq 2 ]
}

@test "hps-bootstrap ips-standdown reaches the tool and takes no host" {
  run perl "$ROOT/bin/hps-bootstrap" ips-standdown
  [ "$status" -eq 0 ]
  [[ "$output" == *"IPS-STANDDOWN plan:"* ]]
  run perl "$ROOT/bin/hps-bootstrap" ips-standdown base-001
  [ "$status" -ne 0 ]
  [[ "$output" == *"takes no host"* ]]
  run perl "$ROOT/bin/hps-bootstrap" ips-standdown --apply
  [ "$status" -eq 0 ]
  [ -e "$HPS_CONFIG_BASE/STANDDOWN" ]
}

@test "the container's start calls the mark before the services are prepared" {
  run grep -n -E '^  (supervisor_configure_core_services|supervisor_standdown_prepare|supervisor_prepare_services)$' "$ROOT/lib/functions.d/supervisor-functions.sh"
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | sed 's/^[0-9]*://' | tr -d ' ' | paste -sd,)" = "supervisor_configure_core_services,supervisor_standdown_prepare,supervisor_prepare_services" ]
}

@test "supervisor_standdown_prepare applies the mark through the tool and never fails the start" {
  : > "$HPS_CONFIG_BASE/STANDDOWN"
  hps_log() { :; }
  hps_get_config() { return 1; }
  export HPS_SYSTEM_BASE="$ROOT"
  # shellcheck disable=SC1091
  source "$ROOT/lib/functions.d/supervisor-functions.sh"
  run supervisor_standdown_prepare
  [ "$status" -eq 0 ]
  [ "$(autostart_of dnsmasq)" = autostart=false ]
  HPS_SYSTEM_BASE="$T/none" run supervisor_standdown_prepare
  [ "$status" -eq 0 ]
}
