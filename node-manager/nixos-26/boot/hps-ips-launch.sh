#!/usr/bin/env bash
#
# hps-ips-launch - start and stop the IPS container of a container host.
#
# Run by hps-ips.service (nix/modules/profiles/container-host.nix):
#   ExecStart     hps-ips-launch start      (stays in the foreground: podman run)
#   ExecStop      hps-ips-launch stop
#   ExecStopPost  hps-ips-launch stop-post
#
# Settings come from /var/lib/hps-ips/ips.env, written by cnh-ips-run, one
# KEY=VALUE per line (IMAGE, IFACE, ADDRESS, and HOST where the bootstrap layer
# names its host: bootstrap-ips-prepare writes it); the file is parsed, never
# sourced, and every value is checked again here. The unit only starts when
# that file exists (ConditionPathExists), so a CNH with no IPS configured, or
# one stopped with cnh-ips-stop, runs nothing.
#
# start:
#   1. ip link set <IFACE> up; ip addr replace <ADDRESS> dev <IFACE>
#      (hps-net leaves every non-boot link unmanaged, so networkd keeps off it)
#      then gratuitous ARP for the address (arping -U -c 3 -I <IFACE>; a failure is logged and the start goes on)
#   2. when the NixOS firewall chain nixos-fw exists: accept everything that
#      arrives on <IFACE> (the IPS owns that network: DHCP, TFTP and its data
#      ports, DNS, HTTP, syslog, chrony, ctrl-exec pairing)
#   3. <state>/live.holder is written (atomically, before the container starts): lines host=, boot_id=, generation= (of <state>/srv)
#      and since= (UTC). The receiver of the state copy refuses to receive while it exists (docs/adr/0013-the-boot-server-floats.md).
#      With HOST set the container is given it as HPS_LAYER_HOST: it records the cluster key ips_active_host from it at its start.
#   4. exec podman run, the lab IPS shape (lab/ips/compose.yml: privileged,
#      cgroup host, /srv and /srv/hps-system bind mounts, the cgroup tree) with
#      host networking and its output in the journal (tag hps-ips), so it is
#      forwarded with the node's own log to the IPS that provisions this node.
# stop:       podman stop --time 30 hps-ips
# stop-post:  the holder file and the firewall rule are removed, and the address start put on the interface is taken off again (drop_address)
#             unless it is the host's own address (HOST_ADDRESS of bootstrap.conf) or that cannot be told (no bootstrap.conf: a container host).
#             ExecStopPost runs after a stop, a failed start and a container that exits, so every way the unit ends is covered.
#
# Exit: 0 ok, 2 usage, 3 refused (ips.env missing or a value malformed),
# 1 a command failed.
#
# Overrides for tests: HPS_CNH_ROOT (prefix of /var/lib/hps-ips and of /hps-persist), HPS_BOOTSTRAP_CONF (bootstrap.conf).

set -euo pipefail

: "${HPS_CNH_ROOT:=}"

IPSDIR="$HPS_CNH_ROOT/var/lib/hps-ips"
ENVFILE="$IPSDIR/ips.env"
ADDRFILE="$IPSDIR/live.address"
BOOTCONF="${HPS_BOOTSTRAP_CONF:-$HPS_CNH_ROOT/hps-persist/bootstrap.conf}"
NAME=hps-ips
IMAGE=""
IFACE=""
ADDRESS=""
HOST=""

log() {
  printf '[hps-ips-launch] %s\n' "$*" >&2
}

refuse() {
  log "refused: $*"
  exit 3
}

# run <command...>: log then execute.
run() {
  printf '+ %s\n' "$*" >&2
  "$@"
}

valid_cidr() {
  local ip=${1%/*} prefix=${1#*/} o
  [[ "$1" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$ ]] || return 1
  [[ $prefix -ge 1 && $prefix -le 32 ]] || return 1
  for o in ${ip//./ }; do
    [[ $((10#$o)) -le 255 ]] || return 1
  done
  return 0
}

read_env() {
  local line key value
  [[ -f "$ENVFILE" ]] || refuse "no $ENVFILE (cnh-ips-run writes it)"
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -z "$line" || "$line" == \#* ]] && continue
    key=${line%%=*}
    value=${line#*=}
    case "$key" in
      IMAGE) IMAGE=$value ;;
      IFACE) IFACE=$value ;;
      ADDRESS) ADDRESS=$value ;;
      HOST) HOST=$value ;;
      *) refuse "unknown key '$key' in $ENVFILE" ;;
    esac
  done < "$ENVFILE"
  [[ "$IMAGE" =~ ^[a-z0-9][a-z0-9._/:@-]{0,254}$ && "$IMAGE" != *..* ]] || refuse "IMAGE '$IMAGE' in $ENVFILE is not a plain image reference"
  [[ "$IFACE" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,14}$ ]] || refuse "IFACE '$IFACE' in $ENVFILE is not an interface name"
  valid_cidr "$ADDRESS" || refuse "ADDRESS '$ADDRESS' in $ENVFILE is not an IPv4 address/prefix"
  [[ -z "$HOST" || "$HOST" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]] || refuse "HOST '$HOST' in $ENVFILE is not a host name"
}

have_nixos_fw() {
  run iptables -w -n -L nixos-fw > /dev/null 2>&1
}

firewall_open() {
  if ! have_nixos_fw; then
    log "no nixos-fw iptables chain: firewall rule not needed"
    return 0
  fi
  if run iptables -w -C nixos-fw -i "$IFACE" -j nixos-fw-accept 2> /dev/null; then
    log "nixos-fw already accepts $IFACE"
    return 0
  fi
  run iptables -w -I nixos-fw 1 -i "$IFACE" -j nixos-fw-accept
}

firewall_close() {
  have_nixos_fw || return 0
  while run iptables -w -C nixos-fw -i "$IFACE" -j nixos-fw-accept 2> /dev/null; do
    run iptables -w -D nixos-fw -i "$IFACE" -j nixos-fw-accept
  done
}

# announce_address: gratuitous ARP for the service address, so that the switches and the other hosts of the segment learn that it has moved
# to this host (docs/adr/0013-the-boot-server-floats.md, "Takeover: self heal"). iputils-arping is in the layer image. A failure is logged and
# does not stop the start.
announce_address() {
  local rc=0
  run arping -U -c 3 -I "$IFACE" "${ADDRESS%/*}" || rc=$?
  if ((rc != 0)); then
    log "arping -U for ${ADDRESS%/*} on $IFACE failed (exit $rc): the start goes on"
  fi
  return 0
}

# holder_write: <state>/live.holder, beside its name and renamed (never half written)
holder_write() {
  local gen=0 boot_id=unknown host="$HOST" since tmp="$IPSDIR/.live.holder.$$.tmp"
  [[ -r "$IPSDIR/srv/hps-config/GENERATION" ]] && gen=$(tr -cd '0-9' < "$IPSDIR/srv/hps-config/GENERATION")
  [[ -n "$gen" ]] || gen=0
  [[ -r "${HPS_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}" ]] && boot_id=$(tr -cd '0-9a-f-' < "${HPS_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}")
  [[ -n "$host" ]] || host=$(hostname)
  since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  printf 'host=%s\nboot_id=%s\ngeneration=%s\nsince=%s\n' "$host" "$boot_id" "$gen" "$since" > "$tmp"
  mv -f -- "$tmp" "$IPSDIR/live.holder"
  log "live.holder written: host $host, generation $gen"
}

# drop_address: the address that start put on the interface (<state>/live.address) is taken off again, unless it is the host's own address
# (HOST_ADDRESS of bootstrap.conf: the layer's, it stays) or the host's own address cannot be told (no bootstrap.conf: a container host).
# The same rule as drop_service_address of bootstrap/scripts/hps-ips-float. An address that is already gone is no error.
drop_address() {
  local line iface="" addr="" own="" bare out
  [[ -f "$ADDRFILE" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    case "$line" in
      IFACE=*) iface=${line#IFACE=} ;;
      ADDRESS=*) addr=${line#ADDRESS=} ;;
    esac
  done < "$ADDRFILE"
  if [[ ! "$iface" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,14}$ ]] || ! valid_cidr "$addr"; then
    rm -f -- "$ADDRFILE"
    log "live.address is not usable: no address removed"
    return 0
  fi
  bare=${addr%/*}
  if [[ -r "$BOOTCONF" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
      [[ "$line" == HOST_ADDRESS=* ]] && own=${line#HOST_ADDRESS=}
    done < "$BOOTCONF"
    own=${own%/*}
  fi
  if [[ -z "$own" ]]; then
    rm -f -- "$ADDRFILE"
    log "the address of this host is not known (no HOST_ADDRESS in $BOOTCONF): $addr is kept on $iface"
    return 0
  fi
  if [[ "$own" == "$bare" ]]; then
    rm -f -- "$ADDRFILE"
    log "the address $bare is the host's own address: kept on $iface"
    return 0
  fi
  if ip addr del "$addr" dev "$iface" > /dev/null 2>&1; then
    rm -f -- "$ADDRFILE"
    log "the address $addr is removed from $iface"
    return 0
  fi
  out=$(ip -o -4 addr show dev "$iface" 2> /dev/null || true)
  if [[ "$out" == *" $addr "* ]]; then
    log "the address $addr could not be removed from $iface"
  else
    rm -f -- "$ADDRFILE"
    log "the address $addr is already off $iface"
  fi
  return 0
}

start() {
  [[ -d "$IPSDIR/srv" ]] || refuse "no $IPSDIR/srv (cnh-ips-bootstrap fills it)"
  [[ -d "$IPSDIR/hps-system" ]] || refuse "no $IPSDIR/hps-system (cnh-ips-bootstrap fills it)"
  # The bootstrap layer's unit names its storage.conf in CONTAINERS_STORAGE_CONF (bootstrap-ips-prepare writes it); podman then keeps
  # its store on the state volume. A container host sets nothing, and nothing here changes for it.
  if [[ -n "${CONTAINERS_STORAGE_CONF:-}" ]]; then
    [[ -r "$CONTAINERS_STORAGE_CONF" ]] || refuse "CONTAINERS_STORAGE_CONF names $CONTAINERS_STORAGE_CONF, which is not there (bootstrap-ips-prepare writes it; the container store is on the state volume)"
  fi
  run ip link set dev "$IFACE" up
  # what this start puts on the interface is noted first, so that stop-post takes it off again after a failed start as well
  printf 'IFACE=%s\nADDRESS=%s\n' "$IFACE" "$ADDRESS" > "$ADDRFILE"
  run ip addr replace "$ADDRESS" dev "$IFACE"
  firewall_open
  announce_address
  run mkdir -p -- "$IPSDIR/srv/hps-system"
  holder_write
  local env_args=()
  # a layer host also says which interface the container serves on: the cluster key network_dhcp_iface names the
  # interface of the host the state was written on, which this host may not have (a cutover, a takeover)
  [[ -z "$HOST" ]] || env_args=(--env "HPS_LAYER_HOST=$HOST" --env "HPS_DHCP_IFACE=$IFACE")
  printf '+ exec podman run %s on %s (%s)\n' "$IMAGE" "$IFACE" "$ADDRESS" >&2
  exec podman run --name "$NAME" --replace --rm \
    --privileged --cgroupns=host --network=host --hostname=ips \
    --log-driver=journald --log-opt=tag=hps-ips \
    --stop-timeout=30 \
    "${env_args[@]}" \
    --volume "$IPSDIR/srv:/srv" \
    --volume "$IPSDIR/hps-system:/srv/hps-system" \
    --volume /sys/fs/cgroup:/sys/fs/cgroup:rw \
    "$IMAGE"
}

main() {
  case "${1:-}" in
    start)
      read_env
      start
      ;;
    stop)
      run podman stop --time 30 "$NAME" || log "podman stop $NAME exited $? (not running?)"
      ;;
    stop-post)
      # the holder file goes first: it must not outlive the container even when ips.env cannot be read
      rm -f -- "$IPSDIR/live.holder"
      drop_address
      read_env
      firewall_close
      ;;
    *)
      printf 'Usage: hps-ips-launch start|stop|stop-post\n' >&2
      exit 2
      ;;
  esac
}

main "$@"
