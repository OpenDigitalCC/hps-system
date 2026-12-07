# shellcheck shell=bash
# adapter/debian.sh - the Debian part of the bundle: the bootstrap layer's (docs/BOOTSTRAP.md "The layer's bundle"). Sourced
# by the layer's init; nothing runs when it is sourced.
#
# The per-OS part of HPS is three things (STRATEGY.md): how to boot the OS, how to add a package, how to start a service.
# For the layer on Debian 13:
#
#   boot arguments  not here: the IPS issues the kernel line for a RAM boot (lib/functions.d/debian-boot-functions.sh,
#                   debian_boot_hook) and bootstrap-slot-write writes the one for a disk boot
#   pkg_add         there is none: the packages of the layer are the packages of its image (hps-bootstrap build); a
#                   package never arrives over the wire, so the adapter has no pkg_add and a bundle that asks for one fails
#   svc_start       a unit of the bundle, written to /run/systemd/system by unit_install, started by systemctl
#   svc_reload      re-read the configuration of a service the image already runs (the agent's scripts.conf)
#   svc_restart_later  restart services from a timer, after the caller has answered
#   svc_mask        keep a unit the OS ships from starting
#
# and the few things the layer's init asks, with the names the other adapters use: os_compat, hostname_apply. Besides
# those, the Debian adapter has what the layer needs: unit_install, units_reload and net_reload.
#
# Variables set by adapter_init: SYSTEMD_RUN_DIR (where run-time units go), NETWORK_RUN_DIR, SYS_BIN, SUDO_GROUP,
# UNITS_CHANGED (the units unit_install replaced since the last units_reload).

# adapter_init <ips> <os version>
# shellcheck disable=SC2034  # read by the files that source this adapter
adapter_init() {
  SYSTEMD_RUN_DIR="${HPS_SYSTEMD_DIR:-${HPS_ROOT:-}/run/systemd/system}"
  NETWORK_RUN_DIR="${HPS_NETWORK_DIR:-${HPS_ROOT:-}/run/systemd/network}"
  SYS_BIN="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
  SUDO_GROUP=sudo
  UNITS_CHANGED=""
  : "${1:-}" "${2:-}"
}

# unit_install <file>: a unit of the bundle, into /run/systemd/system, replaced only when it differs. The name is
# remembered in UNITS_CHANGED, which units_reload reads.
unit_install() {
  local src="$1" name dest
  name="$(basename "$src")"
  dest="$SYSTEMD_RUN_DIR/$name"
  mkdir -p "$SYSTEMD_RUN_DIR"
  if cmp -s "$src" "$dest" 2> /dev/null; then
    return 0
  fi
  cp "$src" "$dest.new"
  chmod 0644 "$dest.new"
  mv -f "$dest.new" "$dest"
  UNITS_CHANGED="${UNITS_CHANGED:+$UNITS_CHANGED }$name"
  log "unit $name written to $SYSTEMD_RUN_DIR"
}

# units_reload: systemd reads the units again, when unit_install changed any
units_reload() {
  [[ -n "$UNITS_CHANGED" ]] || return 0
  run systemctl daemon-reload
}

# svc_reload <name>: re-read the configuration of a service the image already runs (a no-op when it is not running)
svc_reload() {
  if systemctl is-active --quiet "${1}.service" 2> /dev/null; then
    run systemctl reload "${1}.service"
  else
    log "${1} is not running: it reads its configuration when it starts"
  fi
}

# svc_restart_later <name>...: restart services from a timer a few seconds from now
svc_restart_later() {
  run systemd-run --quiet --no-block --collect --on-active=5 --unit "hps-restart-$$" \
    systemctl try-restart "${@/%/.service}"
}

# svc_mask <unit>...: a unit the OS ships is made to do nothing for this boot, by a run-time link to /dev/null
svc_mask() {
  local u
  mkdir -p "$SYSTEMD_RUN_DIR"
  for u in "$@"; do
    [[ "$(readlink "$SYSTEMD_RUN_DIR/$u" 2> /dev/null)" == /dev/null ]] || run ln -sf /dev/null "$SYSTEMD_RUN_DIR/$u"
  done
  run systemctl daemon-reload
}

# net_reload: systemd-networkd reads its files again (a new bridge or address; never called when nothing changed)
# networkctl speaks to networkd over the system bus. At a boot the bundle's init runs from the kernel-line hook, beside the
# rest of the boot, and the bus may not be up yet: the first layer boot failed its network step with "Failed to connect to
# system bus" (bsltest-1, 7 December 2026). So the bus is asked for first (systemctl needs no bus), and the reload is
# tried a bounded number of times with a pause.
#
# A networkd that started before the bus is not on it: the reload then fails with "Unit dbus-org.freedesktop.network1.service
# not found" for as long as it is tried (bsltest-1, 7 December 2026, ten tries). So after the tries networkd is restarted,
# which needs no bus and reads the files as it starts; the step fails only when that fails too.
net_reload() {
  local n=0 tries="${HPS_NET_RELOAD_TRIES:-3}" pause="${HPS_NET_RELOAD_PAUSE:-1}"
  systemctl start dbus.service > /dev/null 2>&1 || log "dbus.service could not be started; networkctl is tried all the same"
  until run networkctl reload; do
    n=$((n + 1))
    if [[ "$n" -ge "$tries" ]]; then
      log "networkctl reload failed $n times: networkd is restarted instead, and reads the network files as it starts"
      run systemctl restart systemd-networkd.service
      return
    fi
    sleep "$pause"
  done
}

# svc_ensure <name>: a service the image's packages ship is running; started when it is not, and a failed state cleared
# first so that a start limit met earlier in the boot does not refuse it. Nothing is done to a service that runs.
svc_ensure() {
  if systemctl is-active --quiet "${1}.service" 2> /dev/null; then
    return 0
  fi
  systemctl reset-failed "${1}.service" > /dev/null 2>&1 || true
  run systemctl start "${1}.service"
}

hostname_apply() {
  return 0
}

os_compat() {
  return 0
}
