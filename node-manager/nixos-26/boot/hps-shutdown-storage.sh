#!/usr/bin/env bash
#
# hps-shutdown-storage - quiesce this node's storage before it powers off.
#
# Runs as the ExecStop of hps-shutdown-storage.service, so it runs on every
# poweroff or reboot however it was asked for (ACPI power button, `systemctl
# poweroff`, node-poweroff over ctrl-exec): after the unit's After= targets
# are still up (libvirt, the network, the iSCSI initiator, the log forwarder)
# and before they are stopped. Order, each step bounded by a timeout and logged
# when it is hit:
#   1. running guests    vm-stop <vm> --timeout N --force   (clean ACPI first),
#                        group by group in stop order: priority 5 first, 1 last,
#                        consumers of storage before its providers; the guests
#                        of one group (same priority, same storage role) are
#                        stopped at the same time, so a group takes as long as
#                        its slowest guest (at most the guest timeout plus the
#                        step timeout, 120 s), not the sum
#   2. md mirrors        mirror-stop <name>                 (each sidecar)
#   3. iSCSI targets     iscsi-unexport <iqn>               (each target)
#   4. iSCSI sessions    iscsiadm -m node --logoutall=all
#   5. ZFS pools         zpool export <pool>                (each imported pool)
# The node scripts of ctrl-exec are reused from HPS_SCRIPTS_DIR. A step that
# fails or times out is logged as a fault and the sequence goes on: a node that
# was asked to power off must not hang here. Exit 0 when every step was clean,
# 1 otherwise (the shutdown proceeds either way).
#
# Test hooks: HPS_SCRIPTS_DIR (default /opt/ctrl-exec-scripts), HPS_GUEST_ORDER_DIR
# (default /run/hps/guests, written by vm-start), HPS_MIRROR_DIR
# (default /run/hps/mirrors), HPS_CONFIGFS_ISCSI (default
# /sys/kernel/config/target/iscsi), HPS_SHUTDOWN_STEP_TIMEOUT (per command,
# default 60 s), HPS_SHUTDOWN_GUEST_TIMEOUT (clean-stop wait per guest,
# default 60 s), HPS_SHUTDOWN_EXPORT_TRIES (default 3) and HPS_SHUTDOWN_EXPORT_WAIT
# (seconds between tries, default 3), HPS_PROC (default /proc, read for the holders).

set -euo pipefail

: "${HPS_SCRIPTS_DIR:=/opt/ctrl-exec-scripts}"
: "${HPS_MIRROR_DIR:=/run/hps/mirrors}"
: "${HPS_CONFIGFS_ISCSI:=/sys/kernel/config/target/iscsi}"
: "${HPS_SHUTDOWN_STEP_TIMEOUT:=60}"
: "${HPS_SHUTDOWN_GUEST_TIMEOUT:=60}"
: "${HPS_GUEST_ORDER_DIR:=/run/hps/guests}"
: "${HPS_SHUTDOWN_EXPORT_TRIES:=3}"
: "${HPS_SHUTDOWN_EXPORT_WAIT:=3}"
: "${HPS_PROC:=/proc}"

# The system profile is where virsh, mdadm, zpool and iscsiadm live on NixOS.
PATH="$PATH:/run/wrappers/bin:/run/current-system/sw/bin"

FAULTS=0

log() {
  printf '[hps-shutdown-storage] %s\n' "$*" >&2
}

fault() {
  log "FAULT: $*"
  FAULTS=$((FAULTS + 1))
}

# bounded <seconds> <command...>: log, run with a timeout, return its status.
# Status 124 (timeout) is logged as such.
bounded() {
  local secs=$1 rc=0
  shift
  printf '+ timeout %s %s\n' "$secs" "$*" >&2
  timeout "$secs" "$@" || rc=$?
  if [[ "$rc" -eq 124 ]]; then
    log "timeout after $secs s: $*"
  fi
  return "$rc"
}

# guest_groups <vm>...: the guests in stop order, one per line as "<group> <vm>".
# vm-start records "<priority> <provides storage 0|1>" per guest in
# $HPS_GUEST_ORDER_DIR/<vm> (the workload VM's priority, 1-5; a guest without a
# record counts as 3, a consumer). Priority 5 stops first and 1 last
# (docs/WORKLOADS.md); within one priority the storage consumers (VMs with md
# mirrors over iSCSI legs, nested TCH nodes) stop before the providers (nested
# SCH nodes, exporters), so no consumer loses its legs while it still runs
# (incident 2026-11-12). The group is the rank of that order, (5 - priority) * 2
# + provides: guests of one group do not depend on each other and stop at the
# same time (stop_group). Inside a group virsh's order is kept.
guest_groups() {
  local vm prio prov i=0
  for vm in "$@"; do
    prio=3
    prov=0
    if [[ -r "$HPS_GUEST_ORDER_DIR/$vm" ]]; then
      read -r prio prov < "$HPS_GUEST_ORDER_DIR/$vm" || true
    fi
    [[ "$prio" =~ ^[1-5]$ ]] || prio=3
    [[ "$prov" == 1 ]] || prov=0
    printf '%d %d %s\n' "$(( (5 - prio) * 2 + prov ))" "$i" "$vm"
    i=$((i + 1))
  done | sort -n -k1,1 -k2,2 | cut -d' ' -f1,3
}

# stop_group <group> <vm>...: one group of guests, stopped at the same time. Every
# vm-stop is started (clean stop, forced after the timeout, the whole bounded by
# the budget) before the first is waited for, then each is waited for in turn and
# every one that failed is a fault of its own: a failed or slow stop does not hide
# another's and does not end the sequence. The caller does not go on to the next
# group until every member is done, so the groups stay strictly in order. The
# bound of a group is the bound of one guest (the budget), not the sum.
stop_group() {
  local group=$1 budget=$2 vm i rc role=consumers
  local -a vms pids
  shift 2
  vms=("$@")
  pids=()
  [[ $((group % 2)) -eq 0 ]] || role=providers
  log "stopping ${#vms[@]} guest(s) together (priority $((5 - group / 2)), storage $role): ${vms[*]}"
  for vm in "${vms[@]}"; do
    log "stopping guest $vm"
    bounded "$budget" "$HPS_SCRIPTS_DIR/vm-stop" "$vm" --timeout "$HPS_SHUTDOWN_GUEST_TIMEOUT" --force &
    pids+=("$!")
  done
  for i in "${!vms[@]}"; do
    rc=0
    wait "${pids[$i]}" || rc=$?
    [[ "$rc" -eq 0 ]] || fault "guest ${vms[$i]} did not stop (exit $rc)"
  done
}

# stop_guests: every running libvirt guest, group by group in stop order
# (guest_groups), each group at the same time (stop_group).
stop_guests() {
  local vms lines budget key vm cur=""
  local -a group=()
  if ! command -v virsh > /dev/null 2>&1; then
    log "no virsh on this node: no guests to stop"
    return 0
  fi
  if ! vms=$(timeout "$HPS_SHUTDOWN_STEP_TIMEOUT" virsh -c qemu:///system list --name 2> /dev/null); then
    log "virsh list failed or timed out: assuming no running guests"
    return 0
  fi
  budget=$((HPS_SHUTDOWN_GUEST_TIMEOUT + HPS_SHUTDOWN_STEP_TIMEOUT))
  # shellcheck disable=SC2086  # $vms is virsh's list of names, one per line
  lines=$(guest_groups $vms)
  [[ -z "$lines" ]] || log "guest stop order: $(cut -d' ' -f2 <<< "$lines" | tr '\n' ' ')"
  while read -r key vm; do
    [[ -n "$vm" ]] || continue
    if [[ -n "$cur" && "$key" != "$cur" ]]; then
      stop_group "$cur" "$budget" "${group[@]}"
      group=()
    fi
    cur=$key
    group+=("$vm")
  done <<< "$lines"
  if [[ "${#group[@]}" -gt 0 ]]; then
    stop_group "$cur" "$budget" "${group[@]}"
  fi
}

# stop_mirrors: every mirror HPS assembled (one sidecar each).
stop_mirrors() {
  local f name
  for f in "$HPS_MIRROR_DIR"/*.json; do
    [[ -e "$f" ]] || continue
    name=$(basename "$f" .json)
    log "stopping mirror $name"
    bounded "$HPS_SHUTDOWN_STEP_TIMEOUT" "$HPS_SCRIPTS_DIR/mirror-stop" "$name" \
      || fault "mirror $name did not stop"
  done
}

# unexport_targets: every iSCSI target this node serves (a zvol under a target
# is busy and would stop its pool exporting).
unexport_targets() {
  local d iqn
  for d in "$HPS_CONFIGFS_ISCSI"/iqn.*; do
    [[ -e "$d" ]] || continue
    iqn=$(basename "$d")
    log "removing iSCSI target $iqn"
    bounded "$HPS_SHUTDOWN_STEP_TIMEOUT" "$HPS_SCRIPTS_DIR/iscsi-unexport" "$iqn" \
      || fault "target $iqn was not removed"
  done
}

# logout_sessions: every iSCSI initiator session (mirror legs held on peers).
logout_sessions() {
  local rc=0
  if ! command -v iscsiadm > /dev/null 2>&1; then
    log "no iscsiadm on this node: no sessions to log out"
    return 0
  fi
  bounded "$HPS_SHUTDOWN_STEP_TIMEOUT" iscsiadm -m node --logoutall=all || rc=$?
  # 21: no matching sessions, nothing to do
  if [[ "$rc" -ne 0 && "$rc" -ne 21 ]]; then
    fault "iSCSI logout exited $rc"
  fi
}

# pool_holders <pool>: what keeps a pool busy, as log lines (an export that fails said only
# "pool is busy" and left nothing to look at once the node was off): the datasets and whether
# they are mounted, every process outside PID 1's mount namespace that holds a mount of the
# pool (a mount there is not released by an unmount from here), every open zvol device.
pool_holders() {
  local pool=$1 p ns pid1 d f t
  command -v zfs > /dev/null 2>&1 && timeout "$HPS_SHUTDOWN_STEP_TIMEOUT" zfs list -H -o name,mounted -r "$pool" 2> /dev/null \
    | while read -r d f; do log "holders: dataset $d mounted=$f"; done
  pid1=$(readlink "$HPS_PROC/1/ns/mnt" 2> /dev/null || true)
  for p in "$HPS_PROC"/[0-9]*; do
    ns=$(readlink "$p/ns/mnt" 2> /dev/null) || continue
    [[ -n "$ns" && "$ns" != "$pid1" ]] || continue
    grep -q " /$pool" "$p/mountinfo" 2> /dev/null || continue
    log "holders: pid ${p##*/} ($(cat "$p/comm" 2> /dev/null)) holds a mount of $pool in its own mount namespace $ns"
  done
  for p in "$HPS_PROC"/[0-9]*; do
    for f in "$p"/fd/*; do
      t=$(readlink "$f" 2> /dev/null) || continue
      case "$t" in
        /dev/zd* | /dev/zvol/*) log "holders: pid ${p##*/} ($(cat "$p/comm" 2> /dev/null)) has $t open" ;;
      esac
    done
  done
}

# export_pools: every imported ZFS pool. A busy pool is tried again (a guest that has just
# been stopped may still be closing its zvol), HPS_SHUTDOWN_EXPORT_TRIES times; every failed
# try says what holds the pool (pool_holders).
export_pools() {
  local pools pool try ok
  if ! command -v zpool > /dev/null 2>&1; then
    log "no zpool on this node: no pools to export"
    return 0
  fi
  if ! pools=$(timeout "$HPS_SHUTDOWN_STEP_TIMEOUT" zpool list -H -o name 2> /dev/null); then
    log "zpool list failed or timed out: cannot tell which pools are imported"
    fault "pool list unavailable"
    return 0
  fi
  for pool in $pools; do
    log "exporting pool $pool"
    ok=0
    for ((try = 1; try <= HPS_SHUTDOWN_EXPORT_TRIES; try++)); do
      if bounded "$HPS_SHUTDOWN_STEP_TIMEOUT" zpool export "$pool"; then
        ok=1
        break
      fi
      log "pool $pool is busy or did not export (try $try of $HPS_SHUTDOWN_EXPORT_TRIES)"
      pool_holders "$pool"
      ((try >= HPS_SHUTDOWN_EXPORT_TRIES)) || sleep "$HPS_SHUTDOWN_EXPORT_WAIT"
    done
    [[ "$ok" -eq 1 ]] || fault "pool $pool was not exported"
  done
}

main() {
  log "begin: guests, mirrors, iSCSI targets and sessions, pools"
  stop_guests
  stop_mirrors
  unexport_targets
  logout_sessions
  export_pools
  if [[ "$FAULTS" -eq 0 ]]; then
    log "done: storage quiesced"
    return 0
  fi
  log "done with $FAULTS fault(s); powering off anyway"
  return 1
}

main "$@"
