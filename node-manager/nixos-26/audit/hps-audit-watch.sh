#!/usr/bin/env bash
#
# hps-audit-watch - leave the hold when the host is assigned.
#
# Runs in the audit image as its own service, after hps-audit. A held host that
# reboots after its audit waits at iPXE, which asks the IPS again every
# hold_retry_seconds. A host that stays up (hps.audit_reboot=0, a failed
# reboot, a failed post) has no such loop, so this script supplies it: it asks
# the boot server for the host's STATE every hold_retry_seconds and reboots the
# node when the answer is anything but HELD, so the next network boot gets the
# role the operator assigned. A host that stays HELD is only read from: no
# write, no reboot. An unreachable or unclear answer is not a change: it is
# asked again.
#
# The poll interval is the cluster key hold_retry_seconds (cmd=cluster_variable,
# an integer 5..3600; default 30 when it is absent, unreadable or outside that
# range), read again on every round. The host is the one the boot server
# resolves from the request address.
#
# Overrides for tests: HPS_CMDLINE (default /proc/cmdline), HPS_IPS (skip
# discovery), HPS_CURL (default curl), HPS_REBOOT_CMD (default
# `systemctl reboot`), HPS_WATCH_SLEEP (default sleep), HPS_WATCH_MAX_ROUNDS
# (0 = no limit, the default; a test sets a number).

set -euo pipefail

: "${HPS_CMDLINE:=/proc/cmdline}"
: "${HPS_CURL:=curl}"
: "${HPS_REBOOT_CMD:=systemctl reboot}"
: "${HPS_WATCH_SLEEP:=sleep}"
: "${HPS_WATCH_MAX_ROUNDS:=0}"

log() {
  printf '[hps-audit-watch] %s\n' "$*" >&2
}

cmdline_value() {
  local key="$1" word
  local -a words=()
  read -r -a words < "$HPS_CMDLINE" || true
  for word in "${words[@]}"; do
    if [[ "$word" == "$key="* ]]; then
      printf '%s\n' "${word#"$key"=}"
      return 0
    fi
  done
  return 1
}

discover_ips() {
  if [[ -n "${HPS_IPS:-}" ]]; then
    printf '%s\n' "$HPS_IPS"
    return 0
  fi
  if cmdline_value hps.ips; then
    return 0
  fi
  ip -j route | jq -r '[.[] | select(.dst == "default")][0].gateway // empty'
}

# ask <ips> <cmd and parameters>: the body of the answer; non-zero when none.
ask() {
  "$HPS_CURL" -fsS --max-time 10 "http://$1/cgi-bin/boot_manager.sh?$2" 2> /dev/null
}

# retry_seconds <ips>: the poll interval, 5..3600, else 30.
retry_seconds() {
  local v=""
  v=$(ask "$1" "cmd=cluster_variable&name=hold_retry_seconds" || true)
  v="${v//[[:space:]]/}"
  if [[ "$v" =~ ^[0-9]{1,4}$ ]] && ((10#$v >= 5 && 10#$v <= 3600)); then
    printf '%s\n' $((10#$v))
  else
    printf '30\n'
  fi
}

main() {
  local ips state n rounds=0
  local -a cmd
  ips=$(discover_ips || true)
  if [[ -z "$ips" ]]; then
    log "no IPS address (hps.ips= missing and no default gateway); nothing to watch"
    return 0
  fi
  log "watching the state of this host at $ips"
  while true; do
    state=$(ask "$ips" "cmd=host_variable&name=STATE" || true)
    state="${state//[[:space:]]/}"
    if [[ -n "$state" && "$state" != "HELD" && "$state" =~ ^[A-Za-z_]+$ ]]; then
      log "state is now $state; rebooting to boot the assigned role"
      read -r -a cmd <<< "$HPS_REBOOT_CMD"
      if "${cmd[@]}"; then
        return 0
      fi
      log "reboot command failed ($HPS_REBOOT_CMD); asking again"
    fi
    rounds=$((rounds + 1))
    if ((HPS_WATCH_MAX_ROUNDS > 0 && rounds >= HPS_WATCH_MAX_ROUNDS)); then
      return 0
    fi
    n=$(retry_seconds "$ips")
    "$HPS_WATCH_SLEEP" "$n"
  done
}

main "$@"
