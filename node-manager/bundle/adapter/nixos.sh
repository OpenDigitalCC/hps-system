# shellcheck shell=bash
# adapter/nixos.sh - the NixOS part of the node bundle. Sourced by init; nothing
# runs when it is sourced.
#
# The per-OS part of HPS is three things (STRATEGY.md): how to boot the OS, how
# to add a package, how to start a service. Everything else in the bundle is
# OS-neutral. For NixOS:
#
#   boot arguments  not here: the IPS issues the kernel line
#                   (lib/functions.d/nixos-boot-functions.sh, nixos_starter_boot_lines)
#   pkg_add         install store paths from the IPS's binary cache
#   pkg_realise     the same, one path, outside the profile (the agent)
#   svc_start       a run-time systemd unit, in RAM (/run/systemd/system)
#   svc_reload      reload a service the starter already has (sshd)
#   svc_restart_later  restart services from a timer, after the caller has answered
#   svc_mask        keep a unit the OS ships from ever starting (the md last-resort timers)
#   svc_env         give a service of the OS a setting of its environment (hostnamed's file)
#   fw_open         open a TCP port in the host firewall (the iSCSI portal)
#
# and the small differences init and role ask the adapter about (adapter/alpine.sh has
# the same names): pkg_kind, pkg_agent_dir, pkg_nagios_check, pkg_nagios_plugins,
# pkg_stamp (what a package line is, and where it is), time_sync, net_keep_lease, host_cgroups,
# boot_bridge_up, net_others_off,
# user_unlock, sudo_grant,
# hostname_apply, os_compat, log_forward, md_monitor, zfs_hostid_set, svc_ensure,
# iscsid_conf_source.
#
# What an adapter for another OS provides (Alpine: plan step 4, adapter/alpine.sh,
# chosen by init's "case $os"): the same function names, with the same arguments,
# and these variables, set by adapter_init:
#   PKG_BIN        directory where added packages' programs appear
#   PKG_SBIN       the same for programs a package installs under sbin (open-iscsi,
#                  libvirt)
#   PKG_ETC        the same for the files a package installs under etc (the AppArmor
#                  abstractions: etc/apparmor.d)
#   SYS_BIN        the starter's own program directories, colon separated
#   LIBVIRT_CONF_DIR  where the libvirt of this OS reads libvirtd.conf and qemu.conf
#   SUDO_GROUP     the group whose members have sudo
#   PKG_LINE_RE    the shape of a line of the IPS's package list
#   ADAPTER_PATH_EXTRA  a directory added to the agent's script_path (the compatibility
#                  programs of an OS without systemd), or empty
#   ENSURE_SERVICES, MOUNT_CONFIGFS  stock services a role needs started, and whether
#                  configfs must be mounted for targetcli (OpenRC): empty on NixOS
#
# Every command is logged with run (defined by init) before it executes.

NIX_PROFILE="${HPS_NIX_PROFILE:-/nix/var/nix/profiles/hps-extra}"
SYSTEMD_RUN_DIR="${HPS_SYSTEMD_DIR:-/run/systemd/system}"
# The signing key of the upstream binary cache: the packages keep upstream's
# signatures (STRATEGY.md), so the node trusts the stock key and nothing else.
NIX_CACHE_KEY=cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY=

# adapter_init <ips> <os version>: set the variables above. PKG_PERL5LIB is
# read from the profile as it is now, so call it again after pkg_add.
# shellcheck disable=SC2034  # these variables are read by init, which sources this file
adapter_init() {
  ADAPTER_IPS="$1"
  ADAPTER_VERSION="$2"
  SUDO_GROUP=wheel
  PKG_BIN="$NIX_PROFILE/bin"
  PKG_SBIN="$NIX_PROFILE/sbin"
  PKG_ETC="$NIX_PROFILE/etc"
  SYS_BIN="/run/wrappers/bin:/run/current-system/sw/bin"
  LIBVIRT_CONF_DIR=/var/lib/libvirt
  PKG_LINE_RE='^/nix/store/'
  ADAPTER_PATH_EXTRA=""
  ENSURE_SERVICES=""
  MOUNT_CONFIGFS=""
  return 0
}

# pkg_kind <line>: what a line of the package list is, for init: agent | nagios-check |
# nagios-plugins | other. pkg_agent_dir, pkg_nagios_check, pkg_nagios_plugins: where that
# package is (a store path is where it is). pkg_stamp: what changes when its version does,
# for the service text (the path does that here: nothing).
pkg_kind() {
  if [[ "$1" =~ -ctrl-exec-agent-[0-9][0-9.]*$ ]]; then echo agent
  elif [[ "$1" =~ -nagios-check$ ]]; then echo nagios-check
  elif [[ "$1" =~ -hps-nagios-plugins$ ]]; then echo nagios-plugins
  else echo other; fi
}
pkg_agent_dir() { printf '%s\n' "$1"; }
pkg_nagios_check() { printf '%s\n' "$1"; }
pkg_nagios_plugins() { printf '%s\n' "$1"; }
pkg_stamp() { return 0; }

# _unsigned <store path>: true when the IPS repository's narinfo of the path has
# no signature: a local package (docs/BUNDLE.md "Local packages"). The upstream
# packages keep their upstream signatures and are checked against the stock key.
_unsigned() {
  local h="${1#/nix/store/}"
  h="${h:0:32}"
  ! curl -fs --max-time 20 "http://${ADAPTER_IPS}/packages/nixos/${ADAPTER_VERSION}/${h}.narinfo" | grep -q '^Sig:'
}

_nix_opts() {
  printf '%s\n' --option substituters "http://${ADAPTER_IPS}/packages/nixos/${ADAPTER_VERSION}" \
    --option trusted-public-keys "$NIX_CACHE_KEY" --option connect-timeout 5
}

# _pkg_key <store path>: what a package is called, whatever its version or hash: the name with the hash, the version and the
# output ("-bin", "-dev", "-lib", "-man", "-doc", "-info", "-out") taken off, and the output put back after a colon so that the
# outputs of one package are distinct: /nix/store/<hash>-jq-1.8.2-bin -> jq:bin, -qemu-host-cpu-only-headless-10.2.4 ->
# qemu-host-cpu-only-headless, -libvirt-12.0.0 -> libvirt.
_pkg_key() {
  local n="${1#/nix/store/}" out=""
  n="${n:33}"
  if [[ "$n" =~ ^(.+)-(bin|dev|lib|man|doc|info|out|static|debug)$ ]]; then n="${BASH_REMATCH[1]}"; out=":${BASH_REMATCH[2]}"; fi
  while [[ "$n" =~ ^(.+)-[0-9][A-Za-z0-9._+]*$ ]]; do n="${BASH_REMATCH[1]}"; done    # "-2.40-66" is one version
  printf '%s%s\n' "$n" "$out"
}

# _pkg_held: the store paths of the profile, one per line (nothing when it has none yet).
_pkg_held() {
  [[ -e "$NIX_PROFILE/manifest.json" ]] || return 0
  grep -oE '/nix/store/[0-9a-z]{32}-[A-Za-z0-9._+-]+' "$NIX_PROFILE/manifest.json" 2> /dev/null | LC_ALL=C sort -u || true
}

# _nix_why <file>: the reason nix gave for a failure, from its own "error:" lines: no option value, no key, one line.
_nix_why() {
  local why
  why="$(grep -E '^error:' "$1" 2> /dev/null | sed -E 's/^error:[[:space:]]*//; s/--option[[:space:]]+[^[:space:]]+[[:space:]]+[^[:space:]]+//g; s/(trusted-public-keys|substituters)[^[:space:]]*//g; s/[A-Za-z0-9._-]+-[0-9]:[A-Za-z0-9+\/=]{20,}//g' | tr -s ' \n' ' ;' | head -c 400 | sed -E 's/[; ]+$//')" || true
  printf '%s\n' "${why:-nix profile install exited with an error and gave no error line}"
}

# _pkg_install <nix args...>: run nix profile install; on failure leave the reason in PKG_FAIL_REASON (init prints it as the
# marked last line HPS-INIT-FAILED packages <reason>) and show nix's own text.
_pkg_install() {
  local err
  err="$(mktemp "${TMPDIR:-/tmp}/hps-nix-err.XXXXXX")"
  # not run(): the line says how many packages, never the store paths, the options or the cache key
  local -a paths=()
  local a
  for a in "$@"; do [[ "$a" == /nix/store/* ]] && paths+=("$a"); done
  log "+ nix profile install (${#paths[@]} package(s); options not shown)"
  if nix --extra-experimental-features nix-command profile install --profile "$NIX_PROFILE" "$@" 2> "$err"; then
    rm -f "$err"
    return 0
  fi
  grep -vE 'trusted-public-keys|substituters' "$err" >&2 || true
  # shellcheck disable=SC2034  # read by init, which sources this file
  PKG_FAIL_REASON="$(_nix_why "$err")"
  rm -f "$err"
  return 1
}

# pkg_add <store path>...: make the packages available in the profile. The paths
# come from the IPS (cmd=node_packages); the closure is substituted from the IPS
# repository, the plain HTTP Nix binary cache hps-starter filled, and nothing
# else. A path the node already holds costs nothing. Upstream packages are
# installed with their signatures checked; a local package (no signature) in a
# second call without the check, after the signed ones, so that what it shares
# with them is already there.
#
# A running node never has a package replaced: a package whose NAME (_pkg_key) is in the profile at another path is kept, one line
# says so, and the new path is taken at the next boot (a node that boots installs the whole list into an empty profile). Only a name
# the profile lacks is installed. Replacing libvirt or qemu under running guests, or putting a second copy of a package beside the old
# one (a file conflict in the profile), is what a refresh must never do. PKG_KEPT is the number kept.
pkg_add() {
  local -a signed=() unsigned=() opts=()
  local p h k
  local -A held_path=()
  PKG_KEPT=0
  PKG_KEPT_NAMES=""
  PKG_INSTALLED=0
  PKG_INSTALLED_NAMES=""
  mapfile -t opts < <(_nix_opts)
  while read -r h; do
    [[ -z "$h" ]] || held_path["$(_pkg_key "$h")"]="$h"
  done < <(_pkg_held)
  for p in "$@"; do
    [[ "$p" =~ ^/nix/store/[0-9a-z]{32}-[A-Za-z0-9._+-]+$ ]] || { log "pkg_add: '$p' is not a store path"; return 1; }
    k="$(_pkg_key "$p")"
    if [[ -n "${held_path[$k]:-}" ]]; then
      # already in the profile: nothing to install (a second run, a refresh); at another path: kept as it is
      if [[ "${held_path[$k]}" != "$p" ]]; then
        log "kept ${k%%:*}: ${held_path[$k]}, the repository now has $p; taken at the next boot"
        PKG_KEPT=$((PKG_KEPT + 1))
        PKG_KEPT_NAMES="${PKG_KEPT_NAMES:+$PKG_KEPT_NAMES }${k%%:*}"
      fi
      continue
    fi
    if _unsigned "$p"; then unsigned+=("$p"); else signed+=("$p"); fi
  done
  # the names (and the count) of what this call installs, for the summary init prints; a name once, whatever its outputs
  for p in "${signed[@]}" "${unsigned[@]}"; do
    k="$(_pkg_key "$p")"
    PKG_INSTALLED=$((PKG_INSTALLED + 1))
    [[ " $PKG_INSTALLED_NAMES " == *" ${k%%:*} "* ]] || PKG_INSTALLED_NAMES="${PKG_INSTALLED_NAMES:+$PKG_INSTALLED_NAMES }${k%%:*}"
  done
  if ((${#signed[@]} + ${#unsigned[@]} == 0)); then
    if ((PKG_KEPT > 0)); then log "pkg_add: every package is installed already ($PKG_KEPT kept at the release the node booted on)"; else log "pkg_add: every package is installed already"; fi
    return 0
  fi
  if ((${#signed[@]} > 0)); then
    _pkg_install "${opts[@]}" "${signed[@]}" || return 1
  fi
  if ((${#unsigned[@]} > 0)); then
    log "pkg_add: local (unsigned) packages: ${unsigned[*]}"
    _pkg_install "${opts[@]}" --option require-sigs false "${unsigned[@]}" || return 1
  fi
}

# pkg_realise <store path>: have one package's store path here, outside the
# profile, and print nothing. For a package the node runs by its path, so that
# a new version sits beside the old one and nothing is replaced under a running
# process (the agent and its executor). A local package is taken without the
# signature check, as pkg_add does.
pkg_realise() {
  local p="$1"
  local -a opts=()
  [[ "$p" =~ ^/nix/store/[0-9a-z]{32}-[A-Za-z0-9._+-]+$ ]] || { log "pkg_realise: '$p' is not a store path"; return 1; }
  [[ -e "$p" ]] && return 0
  mapfile -t opts < <(_nix_opts)
  if _unsigned "$p"; then opts+=(--option require-sigs false); fi
  log "+ nix-store --realise ${p:44} (options not shown)"
  nix-store --realise "${opts[@]}" "$p" > /dev/null
}

# svc_start [--when-exists FILE] [--port N] [--opt Key=Value]... <name> [VAR=value...] <command> [args...]
# Define the unit <name>.service in RAM and start it (a no-op when it runs).
#   --when-exists FILE   the unit is skipped, not failed, until FILE exists (the
#                        agent has no certificate before it is paired)
#   --port N             open TCP port N in the host firewall (the NixOS
#                        firewall is on, and only ssh is open)
#   --opt Key=Value      one more line of the unit's [Service] section (the user
#                        and the confinement of the agent; ExecStartPre=+ ...); a
#                        key given again replaces the default (Type, Restart)
#   --unit-opt Key=Value one more line of the unit's [Unit] section (After=, Wants=,
#                        StartLimitIntervalSec=)
# Sets SVC_CHANGED=1 when the unit's text differs from what was there (a new
# version of the program): a running service then runs the old one until it is
# restarted (svc_restart_later).
svc_start() {
  local when="" port=""
  local -a opt=() uopt=()
  while [[ "${1:-}" == --* ]]; do
    case "$1" in
      --stamp) shift 2 ;;    # for an OS whose unit text does not change with a package version
      --when-exists) when="$2"; shift 2 ;;
      --port) port="$2"; shift 2 ;;
      --opt) opt+=("$2"); shift 2 ;;
      --unit-opt) uopt+=("$2"); shift 2 ;;
      *) log "svc_start: unknown option $1"; return 2 ;;
    esac
  done
  local name="$1"
  shift
  local unit="${SYSTEMD_RUN_DIR}/${name}.service"
  local -a env=()
  while [[ "${1:-}" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; do
    env+=("$1")
    shift
  done
  mkdir -p "$SYSTEMD_RUN_DIR"
  {
    printf '[Unit]\nDescription=HPS %s (run-time unit, written by the node bundle)\nAfter=network.target\n' "$name"
    [[ -n "$when" ]] && printf 'ConditionPathExists=%s\n' "$when"
    local e
    for e in "${uopt[@]}"; do printf '%s\n' "$e"; done
    printf '\n[Service]\nType=simple\n'
    for e in "${env[@]}"; do
      printf 'Environment="%s"\n' "$e"
    done
    printf 'ExecStart=%s\nRestart=on-failure\nRestartSec=5\n' "$*"
    # 78: not paired yet; restarting cannot fix it
    printf 'RestartPreventExitStatus=78\n'
    for e in "${opt[@]}"; do printf '%s\n' "$e"; done
  } > "${unit}.new"
  if cmp -s "${unit}.new" "$unit" 2> /dev/null; then
    rm -f "${unit}.new"
  else
    # shellcheck disable=SC2034  # read by init
    [[ -e "$unit" ]] && SVC_CHANGED=1
    mv -f "${unit}.new" "$unit"
  fi
  [[ -z "$port" ]] || fw_open "$port"
  run systemctl daemon-reload
  run systemctl start "${name}.service"
}

# svc_restart_later <name>...: restart these services a few seconds from now, from
# a transient timer unit, not from the caller: the caller may be an action the
# agent is running, and the agent must have answered before it is restarted.
svc_restart_later() {
  run systemd-run --quiet --no-block --collect --on-active=5 --unit "hps-restart-$$" \
    systemctl try-restart "${@/%/.service}"
}

# svc_reload <name>: re-read the configuration of a service the OS already runs.
svc_reload() {
  run systemctl reload "${1}.service"
}

# fw_open <port>...: open TCP ports in the host firewall (the NixOS firewall is on,
# and only ssh is open). Idempotent; the rule lives as long as the boot.
fw_open() {
  local port
  for port in "$@"; do
    iptables -C nixos-fw -p tcp --dport "$port" -j nixos-fw-accept 2> /dev/null \
      || run iptables -I nixos-fw 1 -p tcp --dport "$port" -j nixos-fw-accept
  done
}

# svc_mask <unit>...: a unit the OS ships (name.timer, name@.service) is made to
# do nothing for this boot, by a run-time link to /dev/null.
svc_mask() {
  local u
  mkdir -p "$SYSTEMD_RUN_DIR"
  for u in "$@"; do
    [[ "$(readlink "$SYSTEMD_RUN_DIR/$u" 2> /dev/null)" == /dev/null ]] || run ln -sf /dev/null "$SYSTEMD_RUN_DIR/$u"
  done
  run systemctl daemon-reload
}

# svc_before_guests <service>: every guest's machine scope is ordered Before= this service,
# so that at shutdown the service stops FIRST and the guests' scopes (which systemd kills
# the moment they are stopped) afterwards. systemd stops units in the reverse of their
# start order, and nothing else orders a scope against a unit of ours: it is After=
# libvirtd.service, virtqemud.service and machine.slice only (the starter has no
# libvirt-guests.service), so the stop of hps-shutdown-storage and the SIGKILL of the
# scopes ran in the same second (lab 2026-11-17: guests killed, vm-stop found them off).
# A drop-in named for the prefix, machine-.scope.d, applies to every unit machine-*.scope,
# transient ones too (a scope already running takes it at the next daemon-reload, which
# svc_start of the service does). Written before the service is started.
svc_before_guests() {
  local d="$SYSTEMD_RUN_DIR/machine-.scope.d" f want
  f="$d/50-hps-order.conf"
  want="$(printf '# written by the HPS node bundle: a guest scope stops AFTER %s.service (docs/BUNDLE.md, power-off order)\n[Unit]\nBefore=%s.service\n' "$1" "$1")"
  [[ "$(cat "$f" 2> /dev/null)" == "$want" ]] && return 0
  mkdir -p "$d"
  printf '%s\n' "$want" > "$f.new"
  mv -f "$f.new" "$f"
}

# AppArmor (role_apparmor): the directories the profile texts' markers stand for (a store
# path each), the parser, the libvirtd profile's name, extra sed expressions for the texts
# (none: the texts are written for this layout), and a check of libvirt (none: it is built
# with the driver).
aa_roots() {
  local p
  p="$(readlink -f "$(role_bin apparmor_parser)")"
  AA_PARSER="${p%/bin/*}"
  AA_LIBVIRT="$(readlink -f "$(role_bin libvirtd)")"
  AA_LIBVIRT="${AA_LIBVIRT%/sbin/*}"
  AA_QEMU="$(readlink -f "$(role_bin qemu-system-x86_64)")"
  AA_QEMU="${AA_QEMU%/bin/*}"
}
aa_parser_path() { printf '%s\n' "$AA_PARSER/bin/apparmor_parser"; }
aa_libvirtd_path() { printf '%s\n' "$AA_LIBVIRT/sbin/.libvirtd-wrapped"; }
aa_sed_args() { return 0; }
aa_libvirt_check() { return 0; }
# where libvirt looks for TEMPLATE.qemu and writes the per-guest profiles (its compiled-in
# APPARMOR_DIR on NixOS)
aa_profile_dir() { printf '%s\n' /var/lib/apparmor.d/libvirt; }

# user_unlock, sudo_grant: nothing to do here (the wheel group has sudo; sshd takes the
# account as useradd made it)
user_unlock() { return 0; }
sudo_grant() { return 0; }

# hostname_apply <fqdn>: hostnamed reads the static name from the OS's own file unless
# told otherwise (NixOS: a link into the store); so it is told to read /etc/hostname
hostname_apply() {
  svc_env systemd-hostnamed "SYSTEMD_ETC_HOSTNAME=${HPS_ROOT}/etc/hostname"
  if [[ -n "${1:-}" ]]; then
    systemctl try-restart systemd-hostnamed.service 2> /dev/null || true
  fi
}

# os_compat: the programs the OS lacks, for the scripts: none (systemd is here)
os_compat() { return 0; }

# refresh_watch, zvol_links: systemd-run runs the refresh; udev makes the zvol links
refresh_watch() { return 0; }
zvol_links() { return 0; }

# iscsi_links: udev makes the by-path names of iSCSI disks
iscsi_links() { return 0; }

# md_dev_dir: udev's /dev/md is made 0755
md_dev_dir() { return 0; }

# acpi_button: systemd-logind handles the power button
acpi_button() { return 0; }

# libvirt_prepare: nothing (libvirt here has no default network)
libvirt_prepare() { return 0; }

# sshd_prepare: sshd's host keys exist already
sshd_prepare() { return 0; }

# time_sync, net_keep_lease, host_cgroups: systemd's timesyncd, networkd and slices do these
time_sync() { return 0; }
net_keep_lease() { return 0; }
host_cgroups() { return 0; }

# boot_bridge_up <bridge> <mac>: the boot NIC (the one that carries <mac>) becomes a member of
# <bridge>, and the bridge carries the NIC's MAC and the DHCP lease, so the host stays at the
# same address and guests can sit on the provisioning segment itself. What hps-net.sh does on a
# pinned image (it writes networkd files before networkd starts); the stock starter's network
# is NetworkManager (its nm-dispatcher runs at every lease event, networkd is not running), so
# this uses NetworkManager's own profiles and no address is moved by hand:
#   - a bridge profile with the NIC's MAC (bridge.mac-address), DHCP on it, the stock default
#     client identity (nothing set), so the IPS's reservation by MAC gives the same address;
#   - a bridge-slave profile for the NIC; the stock profile on the NIC is left in place but
#     not autoconnecting, so a rollback can bring it back.
# Safe on the link the bundle itself uses: nothing happens when the NIC is already a member of
# the bridge and the bridge has an address (idempotent); the address is read first; the step
# waits at most HPS_BRIDGE_WAIT seconds (45) for that SAME address on the bridge; if it does not
# return, the two new profiles are deleted, the stock profile is brought back, the address is
# waited for on the NIC and the step FAILS (return 1), loudly. The other Ethernet NICs are not
# this step's business: net_others_off (below) has set them aside before it runs, for every
# starter host, as hps-net does with 99-hps-others.network on a pinned image.
BOOT_BRIDGE_CON=hps-boot-bridge
BOOT_BRIDGE_MEMBER=hps-boot-member
# ipv4.dhcp-timeout of the boot bridge profile: 2147483647 (MAXINT32) is infinity (NetworkManager
# settings-ipv4: "A timeout for a DHCP transaction in seconds. If zero (the default), a globally
# configured default is used ... usually 45 seconds. Set to 2147483647 (MAXINT32) for infinity").
# With the default a boot server that is away for longer than the lease (1 hour) makes every
# activation fail after 45 s; each failure takes the bridge device down and up again, and every
# guest tap falls off it. With infinity the activation just waits for a lease and the bridge and
# its members stay. ipv4.may-fail (default yes) is left: it only matters after a timeout, and
# there is none.
BOOT_BRIDGE_DHCP_TIMEOUT=2147483647

# _bb_nic_of_mac <mac> <bridge>: the link that carries the MAC and is not the bridge.
_bb_nic_of_mac() {
  ip -o link show | awk -v m="$1" -v b="$2" '
    { n = $2; sub(/:$/, "", n); sub(/@.*/, "", n)
      for (i = 1; i < NF; i++) if ($i == "link/ether" && tolower($(i + 1)) == m && n != b) { print n; exit } }'
}

# _bb_addr <link>: the first global IPv4 address of the link, as a.b.c.d/n, or nothing.
_bb_addr() {
  ip -o -4 addr show dev "$1" scope global 2> /dev/null | awk '{ print $4; exit }'
}

# _bb_wait_addr <link> <cidr> <seconds>: the link has that address within the time.
_bb_wait_addr() {
  local t=0
  while ((t < $3)); do
    [[ "$(_bb_addr "$1")" == "$2" ]] && return 0
    sleep 1
    t=$((t + 1))
  done
  [[ "$(_bb_addr "$1")" == "$2" ]]
}

_bb_rollback() {
  local nic="$1" old="$2" want="$3" back="${HPS_BRIDGE_ROLLBACK_WAIT:-30}"
  log "ERROR: the bridge did not give back $want: rolling back to the plain NIC $nic"
  ips_log "error: boot bridge rolled back: no address on the bridge"
  nmcli connection delete "$BOOT_BRIDGE_MEMBER" > /dev/null 2>&1 || true
  nmcli connection delete "$BOOT_BRIDGE_CON" > /dev/null 2>&1 || true
  if [[ -n "$old" ]]; then
    run nmcli connection modify "$old" connection.autoconnect yes || true
    run nmcli -w 20 connection up "$old" ifname "$nic" || true
  else
    run nmcli -w 20 device connect "$nic" || true
  fi
  if _bb_wait_addr "$nic" "$want" "$back"; then
    log "rolled back: $nic has $want again; the boot bridge is NOT in place"
  else
    log "ERROR: after the rollback $nic has no $want: THIS HOST MAY BE UNREACHABLE (console: nmcli device status)"
    ips_log "error: boot bridge rollback did not bring $want back on $nic"
  fi
  return 1
}

boot_bridge_up() {
  local br="$1" mac="$2" nic want old wait="${HPS_BRIDGE_WAIT:-45}"
  command -v nmcli > /dev/null 2>&1 || { log "ERROR: nmcli is not on this node: the starter's network is not NetworkManager, no boot bridge"; return 1; }
  nmcli -t general status > /dev/null 2>&1 || { log "ERROR: NetworkManager does not answer (nmcli general status): the boot bridge needs the starter's NetworkManager; no boot bridge"; return 1; }
  nic="$(_bb_nic_of_mac "$mac" "$br")"
  [[ -n "$nic" ]] || { log "ERROR: no interface carries the boot MAC $mac"; return 1; }
  if ip -o link show dev "$nic" 2> /dev/null | grep -q " master $br " && [[ -n "$(_bb_addr "$br")" ]]; then
    log "boot bridge: $nic is already a member of $br, which has $(_bb_addr "$br")"
    return 0
  fi
  want="$(_bb_addr "$nic")"
  [[ -n "$want" ]] || { log "ERROR: boot NIC $nic has no IPv4 address: nothing to keep, no boot bridge"; return 1; }
  old="$(nmcli -g GENERAL.CONNECTION device show "$nic" 2> /dev/null | head -n 1 || true)"
  log "boot bridge: $nic ($mac, $want, profile '${old:-none}') into $br"
  nmcli connection delete "$BOOT_BRIDGE_MEMBER" > /dev/null 2>&1 || true
  nmcli connection delete "$BOOT_BRIDGE_CON" > /dev/null 2>&1 || true
  if ! { run nmcli connection add type bridge ifname "$br" con-name "$BOOT_BRIDGE_CON" bridge.stp no \
           bridge.mac-address "$mac" ipv4.method auto ipv4.dhcp-timeout "$BOOT_BRIDGE_DHCP_TIMEOUT" \
      && run nmcli connection add type bridge-slave ifname "$nic" master "$br" con-name "$BOOT_BRIDGE_MEMBER" \
      && { [[ -z "$old" ]] || run nmcli connection modify "$old" connection.autoconnect no; } \
      && run nmcli -w 0 connection up "$BOOT_BRIDGE_CON" \
      && run nmcli -w 0 connection up "$BOOT_BRIDGE_MEMBER"; }; then
    log "boot bridge: a nmcli command failed"
    _bb_rollback "$nic" "$old" "$want"
    return 1
  fi
  if ! _bb_wait_addr "$br" "$want" "$wait"; then
    _bb_rollback "$nic" "$old" "$want"
    return 1
  fi
  log "boot bridge: $br has $want, MAC $mac, $nic is its member"
  # the other NICs are not touched here: net_others_off has already set them aside (init runs it
  # before this step, for every starter host, with or without a bridge)
  return 0
}

# net_others_off <boot mac> <boot bridge or empty>: a starter host never keeps an address, a
# route or DNS from a NIC that is not the boot NIC. The stock starter runs NetworkManager, which
# puts DHCP on every Ethernet port with a carrier from the moment it starts; a pinned image
# prevents that before networking starts (hps-net.sh writes Unmanaged for every link but the boot
# NIC). The bundle cannot be earlier than its own start, so this is the first thing init does, and
# it takes back what NetworkManager may already have done:
#   - NetworkManager is told to leave every physical Ethernet device but the boot NIC alone, in
#     a conf.d file under /run (see _no_nm_conf: why that holds where `managed no` alone does not);
#   - each such device is disconnected (a DHCP exchange in flight stops), its addresses and routes
#     are flushed, and its link is set down (the kernel would otherwise take an IPv6 address and
#     default route from a router advertisement on it, as an up link with no manager does);
#   - the default route is read back: via the boot NIC (or its bridge) is the answer; one via a
#     foreign NIC is removed and said.
# A device that is already a port of a bridge or bond is not set down (a layout NIC that
# net-bridge-ensure enslaved, seen again by a bundle-refresh); it stays in the unmanaged set.
# The boot NIC's own lease, default route and DNS are never touched, and nothing is touched when
# the boot NIC cannot be found (the step fails, saying so). Bridges, VLAN devices and guest taps are
# not physical devices and are not listed here: net-bridge-ensure keeps the ones it makes away from
# NetworkManager, and the conf.d file names the guests' taps (vnet*) once.
# HPS_SYS_NET (tests): where the kernel's list of network devices is.
# How long net_others_off waits for the boot NIC to hold an IPv4 address before it sets
# anything aside (seconds). The boot server now reserves the host's address for the one MAC
# that booted, so the boot NIC normally has it from its first lease; the wait covers a
# slow DHCP answer and a lease the starter's NetworkManager is still retrying. Measured on
# s1 (2026-11-27, when both NICs were offered the address and the boot NIC had to fall back
# to a pool address): 9 to 14 s from the conflict to the pool lease. 45 s is three times the
# worst of that and equals HPS_BRIDGE_WAIT, the time the bridge step allows its own lease.
BOOT_NIC_ADDR_WAIT="${HPS_BOOT_NIC_ADDR_WAIT:-45}"

# _no_note <text>: what the step did, to the console and the journal (log) and to the IPS
# (a progress report, when init has the means: it has not in the unit tests).
_no_note() {
  log "other NICs: $1"
  if declare -F prog_note > /dev/null; then prog_note "other NICs" "$1"; fi
  return 0
}

# _no_held <nic>...: "enp1s0=10.11.0.15/24 enp2s0=none", what each NIC holds, for a report.
_no_held() {
  local n a out=""
  for n in "$@"; do
    a="$(_bb_addr "$n")"
    out="${out:+$out }${n}=${a:-none}"
  done
  printf '%s\n' "$out"
}

# _no_have <program>: the program is there (a seam for the tests)
_no_have() { command -v "$1" > /dev/null 2>&1; }

# _no_addrs <nic>: every global IPv4 address of the link, "a/n,b/m", "none", or "unknown" when
# `ip` is missing or fails.
_no_addrs() {
  local out
  _no_have ip || { echo unknown; return 0; }
  out="$(ip -o -4 addr show dev "$1" scope global 2> /dev/null | awk '{ printf "%s%s", (n++ ? "," : ""), $4 }')" || out=unknown
  printf '%s\n' "${out:-none}"
}

# _no_defaults: the IPv4 default routes, `ip -4 route show default`, one after the other joined by
# "; " and without the word "default", or "none", or "unknown".
_no_defaults() {
  local out
  _no_have ip || { echo unknown; return 0; }
  out="$(ip -4 route show default 2> /dev/null | awk '{ sub(/^default /, ""); printf "%s%s", (n++ ? "; " : ""), $0 }')" || out=unknown
  printf '%s\n' "${out:-none}"
}

# _no_resolver: "dns: <servers>; search: <domains>" as the node's resolver reports them: the
# resolv.conf the libc reads (HPS_RESOLV_CONF in tests), where NetworkManager writes them on the
# starter; when that names the local stub of systemd-resolved (127.0.0.53), resolvectl's lists
# behind it. A file that cannot be read gives "unknown".
_no_resolver() {
  local conf="${HPS_RESOLV_CONF:-/etc/resolv.conf}" dns search d s
  if [[ ! -r "$conf" ]]; then
    echo "dns: unknown; search: unknown"
    return 0
  fi
  dns="$(awk '$1 == "nameserver" { printf "%s%s", (n++ ? " " : ""), $2 }' "$conf" 2> /dev/null || true)"
  search="$(awk '$1 == "search" || $1 == "domain" { for (i = 2; i <= NF; i++) printf "%s%s", (n++ ? " " : ""), $i }' "$conf" 2> /dev/null || true)"
  if [[ "$dns" == "127.0.0.53" ]] && _no_have resolvectl; then
    d="$(resolvectl dns 2> /dev/null | sed 's/^[^:]*:[[:space:]]*//' | tr -s ' \n' '  ' || true)"
    s="$(resolvectl domain 2> /dev/null | sed 's/^[^:]*:[[:space:]]*//' | tr -s ' \n' '  ' || true)"
    d="${d# }"
    d="${d% }"
    s="${s# }"
    s="${s% }"
    if [[ -n "$d" ]]; then dns="$d"; fi
    if [[ -n "$s" ]]; then search="$s"; fi
  fi
  printf 'dns: %s; search: %s\n' "${dns:-none}" "${search:-none}"
}

# _no_report <before|after> <nic>...: one note with what each NIC holds (IPv4 addresses), the IPv4
# default routes and the resolver's DNS servers and search domains, so the log shows whether a
# foreign lease's router, DNS server or domain were in force on either side of the step. Never
# fails; a tool that is missing says "unknown". At most 900 characters (the boot server keeps
# 1000 of a note).
_no_report() {
  local when="$1" n out="" s
  shift
  for n in "$@"; do out="${out:+$out }${n}=$(_no_addrs "$n")"; done
  s="report $when: nics: $out; default: $(_no_defaults); $(_no_resolver)"
  _no_note "${s:0:900}"
  return 0
}

_no_nics() {
  local d sys="${HPS_SYS_NET:-/sys/class/net}"
  for d in "$sys"/*; do
    if [[ -e "$d/device" && "$(cat "$d/type" 2> /dev/null || true)" == 1 ]]; then printf '%s\n' "${d##*/}"; fi
  done
  return 0
}

_no_enslaved() {
  ip -o link show dev "$1" 2> /dev/null | grep -q ' master '
}

# _no_boot_addr <boot nic> <bridge or empty>: the IPv4 address the boot NIC holds, or its bridge
# when the NIC is a port of it (a bundle-refresh after the boot bridge was made).
_no_boot_addr() {
  local a
  a="$(_bb_addr "$1")"
  if [[ -z "$a" && -n "${2:-}" ]] && _no_enslaved "$1"; then a="$(_bb_addr "$2")"; fi
  printf '%s\n' "$a"
}

# _no_default_devs <4|6>: the device of each default route, one per line
_no_default_devs() {
  ip -o "-$1" route show default 2> /dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p'
  return 0
}

# _no_nm_conf <device>...: a conf.d file of this boot (/run/NetworkManager/conf.d) with two
# device sections, managed=0: the foreign NICs by name, and the guests' taps (vnet*). A section
# of its own, not the key unmanaged-devices, because a later file that sets that key replaces the
# list (net-bridge-ensure writes its own file for the bridges); two sections of different names
# add up. Why a file and not `nmcli device set <dev> managed no` alone: that is the running
# daemon's memory; a restart of NetworkManager, or the device going away and coming back,
# starts from the configuration again and the NIC is managed (DHCP) again. /run and not /etc:
# /etc is a link farm into the read-only store on NixOS, and the node's root is RAM, so what is
# written for this boot is exactly what this is. Then the configuration is reloaded.
_no_nm_conf() {
  local dir="${HPS_ROOT}/run/NetworkManager/conf.d" file n spec=""
  file="$dir/90-hps-other-nics.conf"
  for n in "$@"; do spec="${spec:+$spec;}interface-name:$n"; done
  mkdir -p "$dir"
  {
    printf '# written by the HPS node bundle (docs/BUNDLE.md "Other NICs"); /run, so for this boot only\n'
    if [[ -n "$spec" ]]; then
      printf '[device-hps-other-nics]\nmatch-device=%s\nmanaged=0\n\n' "$spec"
    fi
    printf '[device-hps-guest-taps]\nmatch-device=interface-name:vnet*\nmanaged=0\n'
  } > "$file.new"
  if cmp -s "$file.new" "$file" 2> /dev/null; then
    rm -f "$file.new"
    return 0
  fi
  mv -f "$file.new" "$file"
  run nmcli general reload conf || log "warning: NetworkManager did not reload its configuration; the per-device 'managed no' below holds until it restarts"
}

# _no_aside_one <nic> <nm 0|1>: one foreign NIC is set aside: disconnected and set unmanaged
# (when NetworkManager answers), its addresses and routes flushed and its link set down; a port
# of a bridge or bond is not set down.
_no_aside_one() {
  local n="$1" nm="$2"
  if ((nm)); then
    run nmcli -w 10 device disconnect "$n" || log "other NICs: $n was not connected (or is already unmanaged)"
    run nmcli device set "$n" managed no || log "warning: nmcli could not set $n unmanaged"
  fi
  if _no_enslaved "$n"; then
    log "other NICs: $n is a port of a bridge or bond: not taken down"
    return 0
  fi
  run ip addr flush dev "$n" || true
  run ip -4 route flush dev "$n" || true
  run ip -6 route flush dev "$n" || true
  run ip link set dev "$n" down || log "warning: $n could not be set down"
  return 0
}

net_others_off() {
  local raw="${1:-}" br="${2:-}" mac nic n a rc=0 nm=0 dev left fam
  local -a nics=() foreign=() routes=()
  local sys="${HPS_SYS_NET:-/sys/class/net}"
  mac="${raw//:/}"
  mac="${mac,,}"
  if [[ ! "$mac" =~ ^[0-9a-f]{12}$ ]]; then
    log "ERROR: hps.mac is absent or malformed: the boot NIC is unknown, so the other NICs cannot be set aside and are left as they are"
    return 1
  fi
  mac="${mac:0:2}:${mac:2:2}:${mac:4:2}:${mac:6:2}:${mac:8:2}:${mac:10:2}"
  nic="$(_bb_nic_of_mac "$mac" "$br")"
  if [[ -z "$nic" ]]; then
    log "ERROR: no interface carries the boot MAC $mac: the other NICs cannot be told from the boot NIC and are left as they are"
    return 1
  fi
  mapfile -t nics < <(_no_nics)
  for n in "${nics[@]}"; do
    [[ -n "$n" && "$n" != "$nic" && "$n" != "$br" ]] || continue
    a="$(cat "$sys/$n/address" 2> /dev/null || true)"
    [[ "${a,,}" != "$mac" ]] || continue
    if [[ ! "$n" =~ ^[A-Za-z0-9._-]{1,15}$ ]]; then
      log "other NICs: '$n' is not a usable device name: left as it is"
      continue
    fi
    foreign+=("$n")
  done
  log "other NICs: boot NIC $nic ($mac); set aside: ${foreign[*]:-none}"

  # The boot NIC must hold an IPv4 address (any) before anything is set aside: a foreign NIC
  # may hold the only working address (the stock starter's NetworkManager asks DHCP on every
  # NIC at once, and when the boot NIC lost its first lease the other one carried the node),
  # and disconnecting it first leaves the node with no address and the rest of init with no
  # IPS. If the bound passes with no address on the boot NIC, nothing is set aside, the step
  # fails, loudly (a failed role step is named in the IPS log and init's result), and init goes
  # on, so the node stays reachable on whatever address it has.
  local waited=0 have="" all=("$nic" "${foreign[@]}")
  # A foreign NIC that holds no IPv4 address yet has nothing to lose: it is set aside now, before
  # the wait, so a lease it was still asking for is never taken (the wait can last 45 s). One that
  # already holds an address waits with the rest, for the reason above.
  local -a early=()
  if command -v nmcli > /dev/null 2>&1 && nmcli -t general status > /dev/null 2>&1; then nm=1; fi
  for n in "${foreign[@]}"; do
    if [[ "$(_no_addrs "$n")" == none ]]; then early+=("$n"); fi
  done
  if ((${#early[@]} > 0)); then
    _no_note "no address yet on ${early[*]}: set aside before the wait for the boot NIC"
    if ((nm)); then _no_nm_conf "${early[@]}"; fi
    for n in "${early[@]}"; do _no_aside_one "$n" "$nm"; done
  fi
  have="$(_no_boot_addr "$nic" "$br")"
  while [[ -z "$have" ]] && ((waited < BOOT_NIC_ADDR_WAIT)); do
    sleep 1
    waited=$((waited + 1))
    have="$(_no_boot_addr "$nic" "$br")"
  done
  if [[ -z "$have" ]]; then
    _no_note "boot NIC $nic had no IPv4 address after ${waited}s; the other NICs are left as they are (now: $(_no_held "${all[@]}"))"
    return 1
  fi
  if ((waited > 0)); then
    _no_note "waited ${waited}s for the boot NIC $nic to hold an address: $have (now: $(_no_held "${all[@]}"))"
  else
    _no_note "boot NIC $nic holds $have; setting aside ${foreign[*]:-none} (now: $(_no_held "${all[@]}"))"
  fi
  # what is in force just before anything is set aside, and (below) just after: the boot bridge is
  # listed too when there is one
  local -a seen=("${all[@]}")
  if [[ -n "$br" ]]; then seen+=("$br"); fi
  _no_report before "${seen[@]}"

  if ((nm)); then
    _no_nm_conf "${foreign[@]}"
  else
    log "NetworkManager does not answer: only the addresses and routes of the other NICs are taken away"
  fi
  # the default routes a foreign NIC holds now, before anything is taken away (the flush below
  # removes them, and the log must say that a foreign NIC had one)
  local -a taken=()
  for fam in 4 6; do
    mapfile -t routes < <(_no_default_devs "$fam")
    for dev in "${routes[@]}"; do
      if [[ -n "$dev" && " ${foreign[*]} " == *" $dev "* ]]; then taken+=("$fam:$dev"); fi
    done
  done
  for n in "${foreign[@]}"; do
    if [[ " ${early[*]:-} " != *" $n "* ]]; then _no_aside_one "$n" "$nm"; fi
    if _no_enslaved "$n"; then continue; fi
    left="$(ip -o addr show dev "$n" scope global 2> /dev/null || true)"
    if [[ -n "$left" ]]; then
      log "ERROR: $n still has an address after it was set aside: $left"
      rc=1
    fi
    if ((nm)); then
      left="$(nmcli -g IP4.DNS,IP6.DNS device show "$n" 2> /dev/null | tr -d '[:space:]' || true)"
      if [[ -n "$left" ]]; then
        log "ERROR: NetworkManager still lists DNS servers for $n: $left"
        rc=1
      fi
    fi
  done

  # the default route: via the boot NIC (or its bridge); one a foreign NIC took is removed (the
  # flush did it, except on a port of a bridge, which is not flushed: deleted here)
  for fam in 4 6; do
    mapfile -t routes < <(_no_default_devs "$fam")
    for dev in "${routes[@]}"; do
      [[ -n "$dev" && "$dev" != "$nic" && "$dev" != "$br" ]] || continue
      if [[ " ${foreign[*]} " == *" $dev "* ]]; then run ip "-$fam" route del default dev "$dev" || true; fi
    done
    for dev in "${taken[@]}"; do
      if [[ "${dev%%:*}" == "$fam" ]]; then log "other NICs: the IPv$fam default route had been taken by ${dev#*:}, a foreign NIC: removed"; fi
    done
    mapfile -t routes < <(_no_default_devs "$fam")
    for dev in "${routes[@]}"; do
      [[ -n "$dev" ]] || continue
      if [[ "$dev" == "$nic" || "$dev" == "$br" ]]; then
        log "other NICs: the IPv$fam default route is via $dev, the boot NIC${br:+ or its bridge}"
      else
        log "ERROR: the IPv$fam default route is via $dev, not the boot NIC $nic${br:+ or $br}"
        rc=1
      fi
    done
    if ((${#routes[@]} == 0)); then
      if [[ "$fam" == 4 ]]; then log "other NICs: no IPv4 default route (the boot network gives none)"; fi
    fi
  done
  _no_note "set aside: ${foreign[*]:-none}; now: $(_no_held "${all[@]}")"
  _no_report after "${seen[@]}"
  return "$rc"
}

# log_forward: the journal's lines to the IPS (lib/hps-log-journal, jq and the shell)
log_forward() {
  role_need jq
  # KillMode=mixed: the stop signals the script only, which drains the pipeline before it exits
  # (lib/hps-log-journal); the rest of the cgroup is killed only after TimeoutStopSec
  svc_start --opt KillMode=mixed --opt TimeoutStopSec=15 hps-log-journal "PATH=$(role_path)" "HPS_CMDLINE=$HPS_CMDLINE" \
    "$(command -v bash)" "$HPS_RUN_DIR/bundle/lib/hps-log-journal"
}

# md_monitor: the starter's own mdmonitor.service, which udev starts with the first array
md_monitor() { return 0; }

# zfs_hostid_set: the kernel line's spl.spl_hostid does it (nixos_starter_boot_lines)
zfs_hostid_set() { return 0; }

# svc_ensure <name>: a stock service is running (none is asked for here)
svc_ensure() {
  systemctl is-active --quiet "${1}.service" || run systemctl start "${1}.service"
}

# iscsid_conf_source: the open-iscsi package's own iscsid.conf, in its store path
iscsid_conf_source() {
  local iscsid pkg
  iscsid="$(role_bin iscsid)" || return 1
  pkg="$(readlink -f "$iscsid")"
  pkg="${pkg%/sbin/*}"
  pkg="${pkg%/bin/*}"
  printf '%s\n' "$pkg/etc/iscsi/iscsid.conf"
}

# svc_env <unit> <VAR=value>: the service <unit> (one the OS ships) gets this environment
# variable from now on, by a run-time drop-in that sorts after the OS's own (zz-), and is
# restarted if it runs. NixOS points systemd-hostnamed at /etc/static/hostname, a link into
# the store that no node can change: SYSTEMD_ETC_HOSTNAME=/etc/hostname makes it read the
# file the bundle writes.
svc_env() {
  local d="${SYSTEMD_RUN_DIR}/${1}.service.d"
  mkdir -p "$d"
  printf '[Service]\nEnvironment=%s\n' "$2" > "$d/zz-hps.conf"
  run systemctl daemon-reload
  systemctl try-restart "${1}.service" > /dev/null 2>&1 || true
}
