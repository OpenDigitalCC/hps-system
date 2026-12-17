# shellcheck shell=bash
#===============================================================================
# NixOS netboot, driven by build manifests.
#
# The builder (nix/build.sh) writes, under ${resources}/nixos:
#   <pin>/<profile>/{bzImage,initrd,boot.json}      and   latest  (the pin)
#   firmware/<store hash>-<name>.cpio               (shared firmware layers)
# boot.json carries the kernel command line and init path, and for a profile
# with a firmware layer (the audit image) extra_initrds: [{path, ...}], paths
# under ${resources}/nixos; nothing about a NixOS boot is hard-coded here.
# lighttpd serves the tree at /nixos/.
#===============================================================================

# nixos_resolve_pin [mac]
# Pin to boot: the host's system_pin, else the cluster's nixos_default_pin,
# else the builder's "latest" file. Prints the pin; returns 1 if none.
nixos_resolve_pin() {
  local mac="${1:-}"
  local pin="" cluster root

  if [[ -n "$mac" ]]; then
    pin="$(host_registry "$mac" get system_pin 2>/dev/null)" || pin=""
  fi
  if [[ -z "$pin" ]]; then
    cluster="$(hps_get_config active_cluster 2>/dev/null)" || cluster=""
    if [[ -n "$cluster" ]]; then
      pin="$(cluster_registry "$cluster" get nixos_default_pin 2>/dev/null)" || pin=""
    fi
  fi
  if [[ -z "$pin" ]]; then
    root="$(hps_get_config resources)" || return 1
    if [[ -r "${root}/nixos/latest" ]]; then
      pin="$(tr -d '[:space:]' < "${root}/nixos/latest")"
    fi
  fi
  [[ -n "$pin" ]] || return 1
  printf '%s\n' "$pin"
}

# nixos_manifest_path <profile> [pin]
# Path of boot.json for a profile. Without a pin, the cluster default or
# latest is used. Profile and pin are validated; they become path parts.
nixos_manifest_path() {
  local profile="${1:-}"
  local pin="${2:-}"
  local root

  if [[ ! "$profile" =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
    hps_log error "nixos_manifest_path: invalid profile '${profile}'"
    return 1
  fi
  if [[ -z "$pin" ]]; then
    pin="$(nixos_resolve_pin)" || {
      hps_log error "nixos_manifest_path: no pin (no cluster nixos_default_pin, no latest)"
      return 1
    }
  fi
  if [[ ! "$pin" =~ ^[a-z0-9][a-z0-9.-]+$ ]]; then
    hps_log error "nixos_manifest_path: invalid pin '${pin}'"
    return 1
  fi
  root="$(hps_get_config resources)" || return 1
  printf '%s/nixos/%s/%s/boot.json\n' "$root" "$pin" "$profile"
}

# nixos_ips_address
# Address the node uses to reach the IPS (the same value ipxe_boot_alpine uses).
nixos_ips_address() {
  local cluster
  cluster="$(hps_get_config active_cluster)" || return 1
  cluster_registry "$cluster" get network_dhcp_ip
}

# nixos_zfs_hostid <host key mac>
# The node's ZFS hostid: the first 8 hex digits of the sha256 of the host key
# MAC as 12 lower-case hex digits (no separators). Deterministic, so a node has
# the same id on every boot and nothing needs storing; different for every
# host. 00000000 means "unset" to the spl module, so it is never returned
# (00000001 instead). Prints the 8 digits; returns 1 for a malformed MAC.
nixos_zfs_hostid() {
  local key id
  key="$(normalise_mac "${1:-}" 2> /dev/null)" || return 1
  id="$(printf '%s' "$key" | sha256sum | cut -c1-8)"
  [[ "$id" == 00000000 ]] && id=00000001
  printf '%s\n' "$id"
}

# nixos_boot_lines <mac> <profile> [pin]
# The iPXE kernel/initrd/boot lines for a profile, from its manifest.
# Pin: argument, else the host's system_pin, else cluster default, else latest.
# Returns 1 with a log line (no output) when the manifest is unusable.
nixos_boot_lines() {
  local mac="${1:-}"
  local profile="${2:-}"
  local pin="${3:-}"
  local manifest ips cmdline init

  if [[ -z "$pin" ]]; then
    pin="$(nixos_resolve_pin "$mac")" || {
      hps_log error "[$mac] no NixOS pin (host system_pin, cluster nixos_default_pin, latest all unset)"
      return 1
    }
  fi
  manifest="$(nixos_manifest_path "$profile" "$pin")" || return 1
  if [[ ! -r "$manifest" ]]; then
    hps_log error "[$mac] NixOS manifest missing: ${manifest}"
    return 1
  fi
  ips="$(nixos_ips_address)" || ips=""
  if [[ -z "$ips" ]]; then
    hps_log error "[$mac] NixOS boot: IPS address (network_dhcp_ip) not set"
    return 1
  fi
  cmdline="$(jq -r '.cmdline // ""' "$manifest")" || return 1
  init="$(jq -r '.init // empty' "$manifest")" || return 1
  if [[ -z "$init" ]]; then
    hps_log error "[$mac] NixOS manifest has no init: ${manifest}"
    return 1
  fi
  local extra
  extra="$(nixos_extra_initrds "$manifest")" || {
    hps_log error "[$mac] NixOS manifest names an unusable extra initrd: ${manifest}"
    return 1
  }
  # The firmware layer (extra initrds) is for real hardware. A virtual machine
  # needs none of it, and 862 MB of it more than doubles what the EFI stub has
  # to allocate (a 3.5 GiB guest ran out of resources, 17 December 2026).
  local fw_note=""
  if [[ -n "$extra" ]]; then
    if nixos_machine_is_virtual "$mac"; then
      hps_log info "[$mac] firmware layer left off the ${profile} boot: ${NIXOS_VIRTUAL_WHY}"
      fw_note="echo HPS: firmware layer left off, ${NIXOS_VIRTUAL_WHY}"
      extra=""
    else
      hps_log info "[$mac] firmware layer kept on the ${profile} boot: ${NIXOS_VIRTUAL_WHY}"
      fw_note="echo HPS: firmware layer loaded, ${NIXOS_VIRTUAL_WHY}"
    fi
  fi

  local base="http://${ips}/nixos/${pin}/${profile}"
  local args="$cmdline"
  # build.sh's cmdline may already carry init=; add it only when absent.
  if [[ " ${args} " != *" init="* ]]; then
    args="${args:+${args} }init=${init}"
  fi
  # Each extra initrd also by name for the EFI stub, beside initrd=initrd: a
  # kernel that reads initrd= from its command line (no LoadFile2 initrd from
  # iPXE) then still gets every image. iPXE names an image after the last
  # part of its URL.
  local rel
  while IFS= read -r rel; do
    [[ -n "$rel" ]] && args="${args} initrd=${rel##*/}"
  done <<< "$extra"
  args="${args} hps.ips=${ips} hps.mac=${HPS_BOOT_MAC:-$mac} hps.profile=${profile} hps.pin=${pin}"
  # Per-node ZFS hostid (scale test phase 2): derived from the host key MAC
  # (mac here is the registry key, never an alias boot MAC), so every port a
  # node can boot from gives the same id. spl reads spl.spl_hostid from the
  # kernel command line when it loads and prefers it to /etc/hostid; the image
  # keeps a fixed build-time networking.hostId only to satisfy NixOS.
  local zfs_hostid
  if zfs_hostid="$(nixos_zfs_hostid "$mac")"; then
    args="${args} spl.spl_hostid=0x${zfs_hostid}"
    if [[ "$(host_registry "$mac" get zfs_hostid 2>/dev/null)" != "$zfs_hostid" ]]; then
      host_registry "$mac" set zfs_hostid "$zfs_hostid" > /dev/null 2>&1 || hps_log warn "[$mac] could not record zfs_hostid"
    fi
  else
    hps_log warn "[$mac] no ZFS hostid derived (malformed host key MAC); the image default applies"
  fi
  # Registry hostname, when assigned: lets the node name its logs from the
  # first line (hps-log-target reads it); held/audit nodes have none.
  local hostname
  hostname="$(host_registry "$mac" get HOSTNAME 2>/dev/null)" || hostname=""
  if [[ "$hostname" =~ ^[A-Za-z0-9][A-Za-z0-9.-]{0,62}$ ]]; then
    args="${args} hps.hostname=${hostname}"
  fi
  # Cluster DNS domain: the node makes its hostname <name>.<domain> so that
  # the ctrl-exec agent registers under a well-formed FQDN (hps-pair).
  local domain cluster
  cluster="$(hps_get_config active_cluster 2>/dev/null)" || cluster=""
  domain=""
  if [[ -n "$cluster" ]]; then
    domain="$(cluster_registry "$cluster" get network_dns_domain 2>/dev/null)" || domain=""
  fi
  if [[ "$domain" =~ ^[a-z0-9][a-z0-9.-]*$ ]]; then
    args="${args} hps.domain=${domain}"
  fi
  # Boot-NIC bridge (host key boot_bridge): hps-net makes the boot NIC a
  # member of it so guests can attach to the provisioning segment itself.
  local bridge
  bridge="$(host_registry "$mac" get boot_bridge 2>/dev/null)" || bridge=""
  if [[ "$bridge" =~ ^br-[a-z0-9-]{1,12}$ ]]; then
    args="${args} hps.bridge=${bridge}"
  fi
  # Console port (host key boot_console): the kernel has ONE serial console, and
  # it follows the FIRST console=ttyS word of the line; a later one does not
  # re-bind it, named twice or not. The image's own console=ttyS words (ttyS0,
  # then ttyS1, the DL360's iLO port) are therefore taken out and the named port
  # is put last: it is then the only serial console and /dev/console. Nothing
  # changes when the key is unset: the image's own set stays as it is.
  local console_port
  console_port="$(nixos_boot_console "$mac")"
  if [[ -n "$console_port" ]]; then
    args="$(nixos_drop_serial_consoles "$args")"
    args="${args} console=${console_port},115200n8"
  fi
  # Builder image only: the cluster key egress_proxy (http://<host>:<port>)
  # becomes hps.proxy=, the one way out the builder uses (docs/BUILDER.md).
  # A value of another shape is logged and left out.
  if [[ "$profile" == node-builder && -n "$cluster" ]]; then
    local proxy
    proxy="$(cluster_registry "$cluster" get egress_proxy 2>/dev/null)" || proxy=""
    if [[ "$proxy" =~ ^http://[A-Za-z0-9][A-Za-z0-9.-]{0,252}:[0-9]{1,5}$ ]]; then
      args="${args} hps.proxy=${proxy}"
    elif [[ -n "$proxy" ]]; then
      hps_log warn "[$mac] cluster key egress_proxy '${proxy}' is not http://<host>:<port>: left off the command line"
    fi
  fi
  # Audit image only: the cluster key held_reboot_after_audit=false (IPS-14)
  # keeps it up after the audit (default: it reboots into the hold loop).
  if [[ "$profile" == audit && -n "$cluster" ]]; then
    local keep_up
    keep_up="$(cluster_registry "$cluster" get held_reboot_after_audit 2>/dev/null)" || keep_up=""
    case "$keep_up" in
      false|0|no) args="${args} hps.audit_reboot=0" ;;
    esac
  fi
  [[ -z "$fw_note" ]] || printf '%s\n' "$fw_note"
  printf 'kernel %s/bzImage %s\n' "$base" "$args"
  # Extra (uncompressed) initrds BEFORE the image's own compressed one: the
  # kernel unpacks them in this order, and an uncompressed archive after a
  # compressed one relies on the decompressor reporting where its data ended
  # (chain P run 29, 2026-11-11: an uncompressed cpio after the compressed
  # stage 1 left the DL360 silent). Uncompressed first is the early-microcode
  # layout.
  while IFS= read -r rel; do
    [[ -n "$rel" ]] && printf 'initrd http://%s/nixos/%s\n' "$ips" "$rel"
  done <<< "$extra"
  printf 'initrd %s/initrd\n' "$base"
  printf 'boot\n'
}

# nixos_machine_is_virtual <mac>
# Returns 0 when the machine is known to be a virtual machine (QEMU guest), else 1; either way it sets
# NIXOS_VIRTUAL_WHY to the reason, in plain words. Order of evidence:
#   1. The boot request's manufacturer parameter (the DHCP boot URL carries ${manufacturer:uristring}, iPXE's SMBIOS
#      system manufacturer; the hold script's chain carries it too). QEMU guests report QEMU. An absent or empty
#      parameter is "unknown" (an iPXE or a script that does not send it), never "physical".
#   2. When the request says nothing: the system manufacturer of the stored audit (key audit, dmi.sys_vendor).
# Anything else, including no evidence at all, is treated as real hardware and keeps the layer. No key forces it either
# way. A VM given another identity (host-vm-add --smbios-vendor) looks physical and keeps the layer.
nixos_machine_is_virtual() {
  local mac="${1:-}" vendor="" source="the boot request" audit=""
  if declare -F cgi_param > /dev/null 2>&1; then
    vendor="$(ipxe_clean_smbios "$(cgi_param get manufacturer 2> /dev/null || true)")"
  fi
  if [[ -z "$vendor" ]]; then
    source="the stored audit"
    audit="$(host_registry "$mac" get audit 2> /dev/null)" || audit=""
    if [[ -n "$audit" ]]; then
      vendor="$(ipxe_clean_smbios "$(jq -r '.dmi.sys_vendor // empty' <<< "$audit" 2> /dev/null || true)")"
    fi
  fi
  if [[ -z "$vendor" ]]; then
    NIXOS_VIRTUAL_WHY="the machine did not say what it is (no manufacturer in the request or the audit), so it is treated as real hardware"
    return 1
  fi
  if [[ "${vendor,,}" == qemu ]]; then
    NIXOS_VIRTUAL_WHY="${source} gives the manufacturer QEMU, a virtual machine, which needs no hardware firmware"
    return 0
  fi
  NIXOS_VIRTUAL_WHY="${source} gives the manufacturer ${vendor}, real hardware"
  return 1
}

# nixos_extra_initrds <manifest>
# The manifest's extra_initrds paths (relative to ${resources}/nixos), one per
# line; nothing for a manifest without them (every pin built before the
# firmware layer). Returns 1, with a log line, when the list is malformed, a
# path is not firmware/<plain file name>, or the file is not published: the
# boot is refused rather than served without its firmware.
nixos_extra_initrds() {
  local manifest="$1" root paths rel
  paths="$(jq -r '(.extra_initrds // []) | if type == "array" then .[] | (if (.path | type) == "string" and .path != "" then .path else "<no path>" end) else error("not a list") end' "$manifest" 2>/dev/null)" || {
    hps_log error "NixOS manifest ${manifest}: extra_initrds is not a list of {path, ...}"
    return 1
  }
  [[ -n "$paths" ]] || return 0
  root="$(hps_get_config resources)" || return 1
  while IFS= read -r rel; do
    if [[ ! "$rel" =~ ^firmware/[A-Za-z0-9][A-Za-z0-9._+-]*$ ]]; then
      hps_log error "NixOS manifest ${manifest}: extra initrd '${rel}' is not firmware/<file name>"
      return 1
    fi
    if [[ ! -r "${root}/nixos/${rel}" ]]; then
      hps_log error "NixOS manifest ${manifest}: extra initrd ${root}/nixos/${rel} is missing"
      return 1
    fi
  done <<< "$paths"
  printf '%s\n' "$paths"
}

# nixos_emit_boot <mac> <profile> [pin]
# Full iPXE script for a profile; on failure sends the iPXE error screen.
nixos_emit_boot() {
  local mac="$1"
  local profile="$2"
  local pin="${3:-}"
  local lines manifest

  if [[ -z "$pin" ]]; then
    pin="$(nixos_resolve_pin "$mac")" || {
      cgi_auto_fail "No NixOS pin for ${mac}: set cluster nixos_default_pin or build an image (nixos/latest)"
      return 1
    }
  fi
  manifest="$(nixos_manifest_path "$profile" "$pin")" || {
    cgi_auto_fail "NixOS profile '${profile}' or pin '${pin}' is invalid"
    return 1
  }
  lines="$(nixos_boot_lines "$mac" "$profile" "$pin")" || {
    cgi_auto_fail "NixOS boot unavailable: manifest ${manifest} missing or invalid"
    return 1
  }
  nixos_pairing_boot_begin "$mac"
  ipxe_header
  echo "# Required to prevent corrupt initrd"
  echo "imgfree"
  ipxe_with_fetch_done "$lines"
}

# nixos_starter_hook <ips>
# The kernel arguments that make the unmodified starter run one script from the
# IPS, as root, at boot (plan step 2, docs/BUNDLE.md "The hook"): systemd's own
# systemd.run=, which the stock systemd turns into a unit,
# kernel-command-line.service. systemd.wants= is needed as well: the starter's
# default target is multi-user.target (a link in /etc), which beats the target
# the generator makes, so the unit would be written and never started. The
# unit does not power the node off afterwards. The command waits for the network
# (curl retries), fetches the bootstrap script and pipes it to a shell.
# iPXE has command operators of its own: a && or || or ; in this line would end
# the kernel command and start another (lab 2026-11-16: "exec: command not
# found" at the && of an earlier form), so the command uses a single pipe and
# none of those. iPXE passes the other words on joined by single spaces, and
# the quotes arrive as characters (the nested guest booted through iPXE 1.21).
nixos_starter_hook() {
  local ips="$1"
  printf 'systemd.run="/bin/sh -c '\''/run/current-system/sw/bin/curl -fsS --connect-timeout 10 --max-time 60 --retry 60 --retry-delay 2 --retry-all-errors http://%s/cgi-bin/boot_manager.sh?cmd=node_bootstrap | /bin/sh'\''"' "$ips"
  printf ' systemd.run_success_action=none systemd.run_failure_action=none systemd.wants=kernel-command-line.service'
}

# nixos_starter_apparmor_args <stock cmdline>
# The boot-arguments part of AppArmor on a starter node (docs/BUNDLE.md
# "AppArmor"): the stock starter's kernel has AppArmor built in but its
# lsm= list leaves it out (lsm=landlock,yama,bpf). The kernel line becomes what a
# pinned node's has, lsm=landlock,yama,apparmor,bpf apparmor=1: apparmor is added
# to the stock list before bpf (at the end when there is no bpf), a stock line
# with no lsm= gets the whole pinned list, and apparmor=1 follows. Prints the
# arguments.
nixos_starter_apparmor_args() {
  local cmdline="$1" word out="" lsm_seen=""
  for word in $cmdline; do
    case "$word" in
      lsm=*)
        lsm_seen=1
        if [[ ",${word#lsm=}," != *",apparmor,"* ]]; then
          if [[ ",${word#lsm=}," == *",bpf,"* ]]; then
            word="lsm=$(printf '%s' "${word#lsm=}" | sed 's/\(^\|,\)bpf\(,\|$\)/\1apparmor,bpf\2/')"
          else
            word="${word},apparmor"
          fi
        fi
        ;;
      apparmor=*) continue ;;
    esac
    out="${out:+$out }$word"
  done
  [[ -n "$lsm_seen" ]] || out="${out:+$out }lsm=landlock,yama,apparmor,bpf"
  printf '%s apparmor=1\n' "$out"
}

# nixos_boot_console <mac>
# The serial port the host asks to carry its console (host key boot_console,
# docs/STARTER.md "Seeing a starter boot"): ttyS0 to ttyS3, nothing when the key
# is unset. A value of any other shape is never put on a kernel line: it is
# logged (cleaned of anything but a few safe characters, cut short) and nothing
# is printed, so the line stays what it is without the key. Always returns 0.
nixos_boot_console() {
  local mac="${1:-}" v
  v="$(host_registry "$mac" get boot_console 2> /dev/null)" || v=""
  [[ -n "$v" ]] || return 0
  if [[ "$v" =~ ^ttyS[0-3]$ ]]; then
    printf '%s\n' "$v"
  else
    v="${v//[^A-Za-z0-9._-]/?}"
    hps_log warn "[$mac] host key boot_console '${v:0:24}' is not ttyS0 to ttyS3: ignored"
  fi
  return 0
}

# nixos_drop_serial_consoles <args>
# The argument string without its console=ttyS words (any baud), every other word
# untouched and in place; console=tty0 stays. Prints the string.
nixos_drop_serial_consoles() {
  local pad=" ${1:-} "
  while [[ "$pad" =~ ^(.*)\ console=ttyS[^\ ]*(\ .*)$ ]]; do
    pad="${BASH_REMATCH[1]}${BASH_REMATCH[2]}"
  done
  pad="${pad# }"
  printf '%s\n' "${pad% }"
}

# nixos_starter_console_args [ttyS<n>]
# The console arguments of a starter line. With no argument the set the pinned
# images carry, byte for byte: console=tty0 console=ttyS0,115200n8
# console=ttyS1,115200n8. With a port named, exactly one serial console: that port.
# The kernel has one serial console and it follows the FIRST console=ttyS word, so
# a line that names the wanted port after ttyS0 or ttyS1 leaves /dev/console on the
# first one (a one-port VM has no ttyS1: the serial getty loops on it).
nixos_starter_console_args() {
  local want="${1:-}"
  if [[ -z "$want" ]]; then
    printf '%s\n' "console=tty0 console=ttyS0,115200n8 console=ttyS1,115200n8"
    return 0
  fi
  printf '%s\n' "console=tty0 console=${want},115200n8"
}

# nixos_starter_boot_lines <mac> <version>
# The iPXE kernel/initrd/boot lines of the stock starter of a NixOS release:
# the distribution's own netboot kernel and initramfs that hps-starter sync
# nixos put under <resources>/starter/nixos/<version>/, with the stock kernel
# arguments its manifest records and a serial console, followed by what the
# node bundle needs (plan step 2): the hook (nixos_starter_hook) and hps.ips,
# hps.mac, hps.os, hps.profile and, when the cluster has one, hps.domain. No pin,
# and nothing of HPS is in the image: everything arrives from the IPS after boot.
# Returns 1 with a log line (no output) when the starter is not usable.
nixos_starter_boot_lines() {
  local mac="${1:-}"
  local version="${2:-}"
  local root manifest ips cmdline

  if [[ ! "$version" =~ ^[0-9][0-9A-Za-z.-]*$ ]]; then
    hps_log error "[$mac] NixOS starter: invalid release '${version}' (the host's os_id must end in the release, x86_64:nixos:26.05)"
    return 1
  fi
  root="$(hps_get_config resources)" || return 1
  manifest="${root}/starter/nixos/${version}/manifest.json"
  if [[ ! -r "$manifest" || ! -r "${manifest%/*}/bzImage" || ! -r "${manifest%/*}/initrd" ]]; then
    hps_log error "[$mac] NixOS starter ${version} missing under ${manifest%/*}: run hps-starter sync nixos"
    return 1
  fi
  ips="$(nixos_ips_address)" || ips=""
  if [[ -z "$ips" ]]; then
    hps_log error "[$mac] NixOS starter boot: IPS address (network_dhcp_ip) not set"
    return 1
  fi
  cmdline="$(jq -r '.cmdline // ""' "$manifest")" || return 1
  if [[ " ${cmdline} " != *" init="* ]]; then
    hps_log error "[$mac] NixOS starter manifest has no init= in its cmdline: ${manifest}"
    return 1
  fi
  if [[ ! "$ips" =~ ^[0-9A-Za-z.:-]+$ ]]; then
    hps_log error "[$mac] NixOS starter boot: IPS address '${ips}' is not usable in a kernel line"
    return 1
  fi
  local os_id domain cluster args
  os_id="$(host_registry "$mac" get os_id 2>/dev/null)" || os_id=""
  cmdline="$(nixos_starter_apparmor_args "$cmdline")"
  local console
  console="$(nixos_starter_console_args "$(nixos_boot_console "$mac")")"
  args="${cmdline} ${console} hps.ips=${ips} hps.mac=${HPS_BOOT_MAC:-$mac} hps.os=${os_id} hps.profile=STARTER"
  # The node's own ZFS hostid, as on the pinned images (nixos_boot_lines): the stock
  # starter has one hostid for every node, so a pool left imported by a power loss
  # would import on any other node without -f. The spl module reads the argument
  # when it loads and prefers it to /etc/hostid.
  local zfs_hostid
  if zfs_hostid="$(nixos_zfs_hostid "$mac")"; then
    args="${args} spl.spl_hostid=0x${zfs_hostid}"
    if [[ "$(host_registry "$mac" get zfs_hostid 2>/dev/null)" != "$zfs_hostid" ]]; then
      host_registry "$mac" set zfs_hostid "$zfs_hostid" > /dev/null 2>&1 || hps_log warn "[$mac] could not record zfs_hostid"
    fi
  else
    hps_log warn "[$mac] no ZFS hostid derived (malformed host key MAC); the starter's own applies"
  fi
  cluster="$(hps_get_config active_cluster 2>/dev/null)" || cluster=""
  domain=""
  if [[ -n "$cluster" ]]; then
    domain="$(cluster_registry "$cluster" get network_dns_domain 2>/dev/null)" || domain=""
  fi
  if [[ "$domain" =~ ^[a-z0-9][a-z0-9.-]*$ ]]; then
    args="${args} hps.domain=${domain}"
  fi
  # As on the pinned line (nixos_boot_lines): the registry hostname, and the boot-NIC
  # bridge (host key boot_bridge). The bundle's first step (node-manager/bundle/role,
  # role_boot_bridge) puts the boot NIC under that bridge: the capability boot_bridge of
  # lib/starter/nixos.caps, which hps-onboard boot-mode reads.
  local hostname bridge
  hostname="$(host_registry "$mac" get HOSTNAME 2>/dev/null)" || hostname=""
  if [[ "$hostname" =~ ^[A-Za-z0-9][A-Za-z0-9.-]{0,62}$ ]]; then
    args="${args} hps.hostname=${hostname}"
  fi
  bridge="$(host_registry "$mac" get boot_bridge 2>/dev/null)" || bridge=""
  if [[ "$bridge" =~ ^br-[a-z0-9-]{1,12}$ ]]; then
    args="${args} hps.bridge=${bridge}"
  fi
  local base="http://${ips}/starter/nixos/${version}"
  printf 'kernel %s/bzImage %s %s\n' "$base" "$args" "$(nixos_starter_hook "$ips")"
  printf 'initrd %s/initrd\n' "$base"
  printf 'boot\n'
}

# nixos_emit_starter_boot <mac> <version>
# Full iPXE script for the stock starter; on failure sends the iPXE error screen.
nixos_emit_starter_boot() {
  local mac="$1"
  local version="$2"
  local lines
  lines="$(nixos_starter_boot_lines "$mac" "$version")" || {
    cgi_auto_fail "NixOS starter ${version} unavailable: run hps-starter sync nixos on the IPS"
    return 1
  }
  nixos_pairing_boot_begin "$mac"
  ipxe_header
  echo "# Required to prevent corrupt initrd"
  echo "imgfree"
  ipxe_with_fetch_done "$lines"
}

# ipxe_boot_audit <mac>
# Held hosts boot the audit profile at the cluster default pin, else latest
# (they have no system_pin yet).
ipxe_boot_audit() {
  local mac="${1:-${mac:-}}"
  hps_log info "[$mac] held: booting audit image"
  # The audit image runs the ctrl-exec agent and pairs (CS-1.10), so a held
  # node gets the pairing window like an assigned one (nixos_emit_boot).
  nixos_emit_boot "$mac" audit || return 1
}

# ipxe_hold_retry_seconds
# Seconds a held node waits between boot requests: cluster key
# hold_retry_seconds, an integer 5..3600, default 30. A value outside that
# range is logged and replaced by the default.
ipxe_hold_retry_seconds() {
  local cluster val=""
  cluster="$(hps_get_config active_cluster 2>/dev/null)" || cluster=""
  if [[ -n "$cluster" ]]; then
    val="$(cluster_registry "$cluster" get hold_retry_seconds 2>/dev/null)" || val=""
  fi
  if [[ -z "$val" ]]; then
    echo 30
    return 0
  fi
  if [[ "$val" =~ ^[0-9]{1,4}$ ]] && (( 10#$val >= 5 && 10#$val <= 3600 )); then
    echo $(( 10#$val ))
    return 0
  fi
  hps_log warn "cluster key hold_retry_seconds='${val}' is not an integer 5..3600; using 30"
  echo 30
}

# ipxe_held_needs_audit <mac>
# True (0) when a held host must boot the audit image: it has no stored audit,
# or the audit is marked stale (hps-onboard reaudit; cleared when a new audit
# is stored by host_audit_intake).
ipxe_held_needs_audit() {
  local mac="$1" stale=""
  host_registry "$mac" exists audit 2>/dev/null || return 0
  stale="$(host_registry "$mac" get audit_stale 2>/dev/null)" || stale=""
  [[ "$stale" == "true" ]]
}

# ipxe_int_cluster_key <key> <min> <max> <default>
# A cluster key that must be a decimal integer in MIN..MAX; absent gives the
# default, an invalid value is logged (warn) and gives the default.
ipxe_int_cluster_key() {
  local key="$1" min="$2" max="$3" def="$4" cluster val=""
  cluster="$(hps_get_config active_cluster 2>/dev/null)" || cluster=""
  if [[ -n "$cluster" ]]; then
    val="$(cluster_registry "$cluster" get "$key" 2>/dev/null)" || val=""
  fi
  if [[ -z "$val" ]]; then
    echo "$def"
    return 0
  fi
  if [[ "$val" =~ ^[0-9]{1,6}$ ]] && (( 10#$val >= min && 10#$val <= max )); then
    echo $(( 10#$val ))
    return 0
  fi
  hps_log warn "cluster key ${key}='${val}' is not an integer ${min}..${max}; using ${def}"
  echo "$def"
}

# ipxe_audit_max_concurrent
# Cluster key audit_max_concurrent (IPS-16): how many audit boots the IPS serves
# at once. An integer 0..1000, default 2; 0 means no limit.
ipxe_audit_max_concurrent() {
  ipxe_int_cluster_key audit_max_concurrent 0 1000 2
}

# ipxe_audit_timeout_seconds
# Cluster key audit_timeout_seconds (IPS-16): how long after the IPS served the
# audit image a host counts as auditing when no audit has been stored. An
# integer 30..86400, default 900.
ipxe_audit_timeout_seconds() {
  ipxe_int_cluster_key audit_timeout_seconds 30 86400 900
}

# ipxe_host_auditing <mac> <now> <timeout>
# True (0) when the host is auditing now: the IPS served it the audit image
# (host key audit_started_at, epoch) less than <timeout> seconds ago and no
# fresh audit is stored since (host_audit_intake deletes the key).
ipxe_host_auditing() {
  local mac="$1" now="$2" timeout="$3" started=""
  started="$(host_registry "$mac" get audit_started_at 2>/dev/null)" || return 1
  [[ "$started" =~ ^[0-9]+$ ]] || return 1
  ipxe_held_needs_audit "$mac" || return 1
  (( now - 10#$started < timeout ))
}

# ipxe_first_seen <mac>
# Epoch of the host's registry creation (host key initialised_at); a host
# without a usable one sorts last.
ipxe_first_seen() {
  local v="" e=""
  v="$(host_registry "$1" get initialised_at 2>/dev/null)" || v=""
  e="$(date -d "$v" +%s 2>/dev/null)" || e=""
  [[ "$e" =~ ^[0-9]+$ ]] || e=9999999999
  echo "$e"
}

# ipxe_audit_admit <mac>
# IPS-16 audit admission. Decides, under a lock so concurrent requests cannot
# both take the last slot, whether the held host that needs an audit gets the
# audit image now. Prints "admit" or "wait <running>" and returns 0 / 1.
#
#   running  hosts (other than this one) that are auditing: audit_started_at
#            set, younger than audit_timeout_seconds, no audit stored since.
#   ahead    other held hosts waiting for an audit that were first seen
#            earlier (initialised_at, then MAC) and are still asking (their
#            last_boot_at is within 3 x hold_retry_seconds + 30 s); a host
#            that went away does not keep a slot back.
#   admit    the host is already auditing (a repeat request, e.g. after a
#            reboot of the audit image: audit_started_at is kept, so the
#            timeout counts from the first serve); or the limit is 0; or
#            limit - running > ahead (first seen, first audited).
# Admission sets audit_started_at and logs at info.
ipxe_audit_admit() {
  local mac="$1"
  local lock="${HPS_AUDIT_LOCK:-/tmp/hps-audit-admission.lock}"
  (
    local limit now timeout retry window h running=0 ahead=0 me_seen h_seen last self
    limit="$(ipxe_audit_max_concurrent)"
    timeout="$(ipxe_audit_timeout_seconds)"
    retry="$(ipxe_hold_retry_seconds)"
    window=$(( 3 * retry + 30 ))
    LC_COLLATE=C  # the MAC order below is bytewise, whatever locale the CGI runs in
    now="$(date +%s)"
    exec 9> "$lock" || { echo "admit"; exit 0; }
    flock -w 10 9 || { hps_log warn "[$mac] audit admission lock busy; admitting"; echo "admit"; exit 0; }

    if ipxe_host_auditing "$mac" "$now" "$timeout"; then
      hps_log info "[$mac] audit image re-served (its audit is already running)"
      echo "admit"
      exit 0
    fi
    # list_cluster_hosts gives registry keys (12 hex digits); $mac is what the
    # host sent (iPXE delimits it), so compare keys, or the host counts itself
    self="$(normalise_mac "$mac" 2> /dev/null)" || self="$mac"
    me_seen="$(ipxe_first_seen "$mac")"
    while IFS= read -r h; do
      [[ -n "$h" && "$h" != "$mac" && "$h" != "$self" ]] || continue
      if ipxe_host_auditing "$h" "$now" "$timeout"; then
        running=$(( running + 1 ))
        continue
      fi
      [[ "$(host_registry "$h" get STATE 2>/dev/null)" == HELD ]] || continue
      ipxe_held_needs_audit "$h" || continue
      last="$(host_registry "$h" get last_boot_at 2>/dev/null)" || last=""
      [[ "$last" =~ ^[0-9]+$ ]] || continue
      (( now - 10#$last <= window )) || continue
      h_seen="$(ipxe_first_seen "$h")"
      if (( h_seen < me_seen )) || { (( h_seen == me_seen )) && [[ "$h" < "$self" ]]; }; then
        ahead=$(( ahead + 1 ))
      fi
    done < <(list_cluster_hosts 2>/dev/null)

    if (( limit == 0 )) || (( limit - running > ahead )); then
      host_registry "$mac" set audit_started_at "$now" > /dev/null 2>&1 || true
      hps_log info "[$mac] audit admitted: ${running} other(s) running, limit ${limit} (0 = none), ${ahead} waiting ahead"
      echo "admit"
      exit 0
    fi
    echo "wait ${running}"
    exit 1
  )
}

# ipxe_hold_script <mac> <message>
# The hold script (IPS-14): print "HPS: <mac> is held; <message>", sleep, chain
# back to the boot URL; the chain failing retries. <message> may contain
# @RETRY@, replaced by the retry interval. Nothing secret is in the script.
# The script has no exit: a chain that returns success (the answer was an empty or truncated script, e.g. while
# the IPS restarts) used to end the script with status 0, and the firmware then dropped to its shell and never
# asked again. Success and failure of the chain both fall through to the pause and the next request.
#
# Every round asks with held=1 (ipxe_hold_round): when the answer is no longer a hold, the boot manager answers a
# reboot (ipxe_boot_fresh) in place of the boot, so the boot starts from fresh firmware. A boot that follows a long
# hold loop on the same firmware run failed with EFI_OUT_OF_RESOURCES while loading the 1.5 GB audit initrd (15 and
# 16 December 2026). --autofree frees the image of each round (without it every answer stays registered in iPXE).
ipxe_hold_script() {
  local mac="$1" msg="$2" word="${3:-held}" n
  n="$(ipxe_hold_retry_seconds)"
  msg="${msg//@RETRY@/${n}}"
  cgi_header_plain
  cat <<EOF
#!ipxe
echo HPS: ${mac} is ${word}; ${msg}
sleep ${n}
:retry
chain --replace --autofree ${CGI_URL}?cmd=init&held=1&manufacturer=\${manufacturer:uristring} || goto failed
echo HPS: the IPS answer ended without a boot
:failed
echo HPS: asking the IPS again in ${n} s
sleep ${n}
goto retry
EOF
}

# ipxe_hold_round
# True when this boot request comes from a hold script's loop (held=1 in the query), that is, from firmware that has
# already been through at least one hold round. The parameter only ever makes the boot manager answer a reboot, so a
# caller that sets it for itself gains nothing but a restart.
ipxe_hold_round() {
  declare -F cgi_param > /dev/null 2>&1 || return 1
  [[ "$(cgi_param get held 2> /dev/null || true)" == 1 ]]
}

# ipxe_boot_fresh <mac> <what>
# The answer to a hold round whose state has moved on (adopted, assigned, a role to boot ...): restart the machine so
# that the next request, from fresh firmware and without held=1, gets the real answer at once. <what> says what the
# answer would have been (for the log and the console). If `reboot` returns (it fails), the script goes on to ask
# without held=1, so the machine still boots and never loops on reboot.
ipxe_boot_fresh() {
  local mac="${1:-${mac:-}}" what="${2:-the boot}"
  hps_log info "[$mac] hold loop over (${what}): answered a reboot, the boot follows from fresh firmware"
  cgi_header_plain
  cat <<EOF
#!ipxe
echo HPS: ${mac} has left the hold (${what})
echo HPS: restarting so that the boot starts from fresh firmware
sleep 3
reboot
echo HPS: the restart failed; asking the IPS to boot
chain --replace --autofree ${CGI_URL}?cmd=init
EOF
}

# ipxe_boot_held <mac>
# A HELD host without a (fresh) audit boots the audit image when the audit
# admission (IPS-16, ipxe_audit_admit) has a slot for it; otherwise it gets the
# hold script with the reason. One with its audit stored waits at iPXE: a
# script that prints the hold message, sleeps, then chains back to the boot
# URL the DHCP boot option points at (boot_manager.sh?cmd=init). The next
# request after hps-onboard assign finds the host assigned and boots its role
# (assigned hosts never come here, so audits never delay a role boot); no power
# action is involved. If the IPS is down the chain fails, iPXE shows its error
# and the script retries.
ipxe_boot_held() {
  local mac="${1:-${mac:-}}"
  local verdict running
  if ipxe_held_needs_audit "$mac"; then
    if verdict="$(ipxe_audit_admit "$mac")"; then
      # A slot has come free for a machine that has been holding: the audit image is not served on firmware that has been
      # through the hold loop. The admission has set audit_started_at, so the request after the restart is "re-served"
      # and gets the audit image at once (ipxe_host_auditing).
      if ipxe_hold_round; then
        ipxe_boot_fresh "$mac" "the audit boot"
        return 0
      fi
      if ! ipxe_boot_audit "$mac"; then
        host_registry "$mac" delete audit_started_at > /dev/null 2>&1 || true
        return 1
      fi
      return 0
    fi
    running="${verdict#wait }"
    hps_log debug "[$mac] held, no audit slot free (${running} running): hold script"
    ipxe_hold_script "$mac" "waiting for an audit slot (${running} running, retry in @RETRY@ s)"
    return 0
  fi
  hps_log debug "[$mac] held with audit stored: hold script, retry in $(ipxe_hold_retry_seconds)s"
  ipxe_hold_script "$mac" "waiting for a role (retry in @RETRY@ s)"
}

# ipxe_onboard_mode
# Cluster key onboard_new_machines: prints offer or audit. Unset (a cluster made before the key), empty or any
# other value prints audit: an unknown machine is audited at once, as it always was. cluster-bootstrap.sh writes
# offer into a cluster it creates.
ipxe_onboard_mode() {
  local cluster val=""
  cluster="$(hps_get_config active_cluster 2>/dev/null)" || cluster=""
  if [[ -n "$cluster" ]]; then
    val="$(cluster_registry "$cluster" get onboard_new_machines 2>/dev/null)" || val=""
  fi
  val="${val//\"/}"
  if [[ "$val" == offer ]]; then
    echo offer
  else
    echo audit
  fi
}

# ipxe_clean_smbios <text>
# What a boot request says about the machine (iPXE manufacturer, product, serial) is untrusted text: letters, digits and
# a few marks, at most 64 characters.
ipxe_clean_smbios() {
  local v="${1:-}"
  v="${v//[^A-Za-z0-9 ._:+\/-]/}"
  printf '%s' "${v:0:64}"
}

# ipxe_offered_first_seen <mac>
# The first boot request of a machine the registry did not know, in a cluster that offers: record what is known without
# an audit (the address it asked from; the SMBIOS vendor, product and serial when the request carries them: the boot URL
# of the DHCP offer carries none today) and log one HPS-EVENT line. offer_count is counted by ipxe_offered_request.
ipxe_offered_first_seen() {
  local mac="$1" ip="${REMOTE_ADDR:-}" v p s
  host_registry "$mac" set offer_count 0 > /dev/null 2>&1 || true
  [[ -z "$ip" ]] || host_registry "$mac" set offer_ip "$ip" > /dev/null 2>&1 || true
  if declare -F cgi_param > /dev/null 2>&1; then
    v="$(ipxe_clean_smbios "$(cgi_param get manufacturer 2>/dev/null || true)")"
    p="$(ipxe_clean_smbios "$(cgi_param get product 2>/dev/null || true)")"
    s="$(ipxe_clean_smbios "$(cgi_param get serial 2>/dev/null || true)")"
    [[ -z "$v" ]] || host_registry "$mac" set offer_vendor "$v" > /dev/null 2>&1 || true
    [[ -z "$p" ]] || host_registry "$mac" set offer_product "$p" > /dev/null 2>&1 || true
    [[ -z "$s" ]] || host_registry "$mac" set offer_serial "$s" > /dev/null 2>&1 || true
  fi
  hps_log info "[$mac] offered: a machine the registry did not know asked to boot from ${ip:-an unknown address}"
  if declare -F hps_event > /dev/null 2>&1; then
    hps_event notice node "$mac" offered "offered: a machine the registry did not know asked to boot from ${ip:-an unknown address}; hps-onboard adopt $mac or hps-onboard ignore $mac" || true
  fi
}

# ipxe_offered_request <mac>
# One more boot request of an OFFERED machine.
ipxe_offered_request() {
  local mac="$1" n=""
  n="$(host_registry "$mac" get offer_count 2>/dev/null)" || n=""
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  host_registry "$mac" set offer_count "$(( 10#$n + 1 ))" > /dev/null 2>&1 || true
}

# ipxe_boot_offered <mac>
# An OFFERED machine waits: the hold script (print, sleep for hold_retry_seconds, chain back to the boot URL; a failed
# chain retries, so it waits for ever and starts by itself once hps-onboard adopt, ignore or assign has changed its
# state). Nothing is audited and no image is served.
ipxe_boot_offered() {
  local mac="${1:-${mac:-}}"
  hps_log debug "[$mac] offered: hold script, retry in $(ipxe_hold_retry_seconds)s"
  ipxe_hold_script "$mac" "waiting for the person to adopt or ignore it (retry in @RETRY@ s)" offered
}

# ipxe_layer_undeployed <mac>
# True for a layer host (TYPE has BSL) that hps-onboard add registered and whose deployment is not done: the host key
# deploy_pending is true (set by add, removed by hps-onboard deploy-boot --off). A host without the key (added before it
# existed, or deployed) is not undeployed, so it keeps booting from its disk. The deployment boot itself (RESCUE true) is
# answered before the state dispatch, so this is only reached while nothing has set it.
ipxe_layer_undeployed() {
  local mac="${1:-${mac:-}}" pending types
  pending="$(host_registry "$mac" get deploy_pending 2>/dev/null)" || pending=""
  [[ "$pending" == true ]] || return 1
  types="$(host_registry "$mac" get TYPE 2>/dev/null)" || types=""
  [[ ",${types}," == *,BSL,* ]]
}

# ipxe_boot_layer_undeployed <mac>
# A layer host that is added and not deployed yet waits: the hold script, so the machine asks again every
# hold_retry_seconds and starts the deployment image by itself once deploy-boot has set it. Never its blank disk.
ipxe_boot_layer_undeployed() {
  local mac="${1:-${mac:-}}" name
  name="$(host_registry "$mac" get HOSTNAME 2>/dev/null)" || name=""
  hps_log info "[$mac] layer host ${name:-$mac} is not deployed yet: hold script, retry in $(ipxe_hold_retry_seconds)s"
  ipxe_hold_script "${name:-$mac}" "waiting for its deployment (retry in @RETRY@ s)" "a layer host that is not deployed yet"
}

# ipxe_boot_ignored <mac>
# An IGNORED machine is sent back to its own disk: the answer a disk host gets when it is handed back to its disk
# (ipxe_boot_from_disk: iPXE leaves, with a failure status under UEFI so that the firmware tries its next boot entry,
# and with a plain exit under BIOS so that it tries the next device). Nothing is audited or written but one log line a
# day (host key ignore_log_day).
ipxe_boot_ignored() {
  local mac="${1:-${mac:-}}" today last=""
  today="$(date -u +%Y-%m-%d)"
  last="$(host_registry "$mac" get ignore_log_day 2>/dev/null)" || last=""
  if [[ "$last" != "$today" ]]; then
    hps_log info "[$mac] ignored: sent back to its own disk (logged once a day)"
    host_registry "$mac" set ignore_log_day "$today" > /dev/null 2>&1 || true
  fi
  ipxe_boot_from_disk quiet
}

# nixos_image_profile <host profile>
# Map a registry HOST_PROFILE to a built image profile.
# CONVERGED and DEFAULT stay: no build makes node-converged or node-base any more,
# but a host record may still name them and a pin built before holds their images,
# so the host must still get its boot script. HPS::Onboard::image_for_profile is the
# same map (a test holds the two together).
nixos_image_profile() {
  case "${1:-}" in
    CONVERGED) echo node-converged ;;
    CONTAINER_HOST) echo node-cnh ;;
    BUILDER)   echo node-builder ;;
    DEFAULT)   echo node-base ;;
    *)         return 1 ;;
  esac
}

# ipxe_boot_nixos <mac>
# Network boot of an assigned NixOS host: image profile from HOST_PROFILE.
# HOST_PROFILE STARTER boots the stock starter of the release in the host's
# os_id (x86_64:nixos:<release>) instead of a built image: no pin. It pairs like
# any RAM-booted node, so its boot gets the pairing window; the node bundle
# (nixos_starter_hook) does the pairing.
ipxe_boot_nixos() {
  local mac="${1:-${mac:-}}"
  local host_profile image os_id
  host_profile="$(host_registry "$mac" get HOST_PROFILE 2>/dev/null)" || host_profile=""
  if [[ "$host_profile" == STARTER ]]; then
    os_id="$(host_registry "$mac" get os_id 2>/dev/null)" || os_id=""
    hps_log info "[$mac] NixOS network boot: stock starter ${os_id##*:}"
    nixos_emit_starter_boot "$mac" "${os_id##*:}" || return 1
    return 0
  fi
  image="$(nixos_image_profile "$host_profile")" || {
    cgi_auto_fail "No NixOS image profile for host profile '${host_profile}' (known: CONVERGED, CONTAINER_HOST, BUILDER, DEFAULT)"
    return 1
  }
  hps_log info "[$mac] NixOS network boot: host profile ${host_profile} -> image ${image}"
  nixos_emit_boot "$mac" "$image" || return 1
}

# nixos_pairing_boot_begin <mac>
# A RAM-booted node pairs with ctrl-exec on every boot: clear the previous
# pairing record and the previous window (pair_window_at), and note that this
# boot script was handed out (host key pair_fetch_at). The window is not opened
# here: it starts when the boot server has seen the host finish fetching its
# image (ce_pairing_window_start, ADR 0002 amendment 2026-12-09). A host that
# never finishes the fetch keeps pair_fetch_at and gets no window. A failure to
# write is logged, never fatal.
nixos_pairing_boot_begin() {
  local mac="$1"
  host_registry "$mac" delete ctrl_exec_paired_at > /dev/null 2>&1 || true
  host_registry "$mac" delete ctrl_exec_paired > /dev/null 2>&1 || true
  host_registry "$mac" delete pair_window_at > /dev/null 2>&1 || true
  if ! host_registry "$mac" set pair_fetch_at "$(date +%s)" > /dev/null 2>&1; then
    hps_log warn "[$mac] pair_fetch_at not recorded: this boot gets no pairing window"
  fi
  return 0
}

# ipxe_with_fetch_done <lines>
# Prints the kernel/initrd/boot lines of a pairing boot with the end of the
# fetch told to the boot server before the last line: kernel and every initrd
# are fetched by the lines above it, so when iPXE reaches the next line the last
# large file has arrived. The request (cmd=boot_fetched) is answered with a few
# bytes, the image it makes is freed before `boot` (the kernel would take it for
# an initrd), and a failure of either goes on to boot (the node's own
# cmd=node_bootstrap request then starts the window of a starter).
ipxe_with_fetch_done() {
  local lines="$1" out
  out="$(ipxe_fetch_done_body "$lines")"
  ipxe_boot_guard "$out"
}

# ipxe_fetch_done_body <lines>: the lines of ipxe_with_fetch_done before the failure guard is put round them.
ipxe_fetch_done_body() {
  local lines="$1" body
  body="${lines%$'\n'boot}"
  if [[ "$body" == "$lines" ]]; then
    hps_log error "ipxe_with_fetch_done: the boot lines do not end in boot; no end-of-fetch request added"
    printf '%s\n' "$lines"
    return 0
  fi
  printf '%s\n' "$body"
  printf '%s\n' "imgfetch --name hpsfetched ${CGI_URL}?cmd=boot_fetched || echo HPS: the boot server was not told the fetch ended"
  printf '%s\n' "imgfree hpsfetched || echo"
  printf '%s\n' "boot"
}

# ipxe_boot_guard <script text>
# A failed boot restarts the machine instead of leaving it in the firmware shell (16 and 17 December 2026: an audit
# initrd that the EFI stub could not load ended the script, and the machine sat in the EFI shell until a person reset
# it; on memory at the edge of what the boot needs the failure comes and goes, and a plain reset boots it).
# Every kernel, initrd and boot line of a network boot of an image gets `|| goto bootfailed`, and the script ends
# with the label: print one line, tell the boot server (cmd=boot_failed: it counts and logs, see boot_failed_record),
# sleep 30 s, `reboot`. If `reboot` returns, the script asks the boot manager again (as ipxe_boot_fresh and the hold
# script do) so the machine never rests in the firmware shell. A `boot` that returns success falls into the label too.
# Used by every emitter of such a boot: ipxe_with_fetch_done (the NixOS images, the audit image, both starters),
# ipxe_boot_debian and _do_pxe_boot. The kernel line has no `||` of its own (nixos_starter_hook keeps it so).
ipxe_boot_guard() {
  local text="$1" line
  while IFS= read -r line; do
    case "$line" in
      "kernel "* | "initrd "* | boot) printf '%s || goto bootfailed\n' "$line" ;;
      *) printf '%s\n' "$line" ;;
    esac
  done <<< "$text"
  cat <<EOF
:bootfailed
echo HPS: the boot failed; restarting in 30 s to try again
imgfetch --name hpsbootfailed ${CGI_URL}?cmd=boot_failed || echo HPS: the boot server was not told
imgfree hpsbootfailed || echo
sleep 30
reboot
echo HPS: the restart failed; asking the boot manager again
chain --replace --autofree ${CGI_URL}?cmd=init
EOF
}

# The number of failed boots in a row (host key boot_failed_count) at which a person is told, and then every again.
BOOT_FAILED_ALERT_EVERY=5

# boot_failed_record <mac>
# The boot manager's side of cmd=boot_failed, asked by the failure label of ipxe_boot_guard. The request is
# unauthenticated like every request of the boot channel, and it can change nothing but two host keys of a host the
# registry already knows (boot_failed_count, boot_failed_at) and write log lines: it starts nothing, changes no state and
# creates no host. A person sees a machine that fails every time in the log (one line per failure) and in the event line
# of the BOOT_FAILED_ALERT_EVERY-th failure in a row (HPS-ALERT kind=boot state=boot-stalled, in hps-log attention).
# No issue is opened: the boot manager runs as the web user and the issue register is written by the root watcher
# (hps-issue-watch, HPS::Issues); there is no way in from here and none is built. boot_failed_clear ends the count.
boot_failed_record() {
  local mac="${1:-${mac:-}}" n=""
  if ! host_registry "$mac" exists > /dev/null 2>&1; then
    hps_log warn "[$mac] boot_failed from ${REMOTE_ADDR:-?}: not a known host, nothing recorded"
    return 0
  fi
  n="$(host_registry "$mac" get boot_failed_count 2> /dev/null)" || n=""
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  n=$(( 10#$n + 1 ))
  host_registry "$mac" set boot_failed_count "$n" > /dev/null 2>&1 || hps_log warn "[$mac] boot_failed_count not recorded"
  host_registry "$mac" set boot_failed_at "$(date +%s)" > /dev/null 2>&1 || true
  hps_log warn "[$mac] the boot failed on the machine (${n} in a row): it restarts in 30 s and tries again"
  if (( n % BOOT_FAILED_ALERT_EVERY == 0 )) && declare -F hps_event > /dev/null 2>&1; then
    hps_event warning boot "$mac" boot-stalled "the boot of the image failed ${n} times in a row; it keeps restarting: look at its console and memory" || true
  fi
  return 0
}

# boot_failed_clear <mac>
# A later successful step of the machine (its audit stored, the first request of a booted image) ends the count. When
# the count had reached the alert, the clearing event ends the standing line.
boot_failed_clear() {
  local mac="${1:-${mac:-}}" n=""
  n="$(host_registry "$mac" get boot_failed_count 2> /dev/null)" || return 0
  host_registry "$mac" delete boot_failed_count > /dev/null 2>&1 || true
  host_registry "$mac" delete boot_failed_at > /dev/null 2>&1 || true
  hps_log info "[$mac] booted after ${n:-0} failed boot(s): count cleared"
  if [[ "$n" =~ ^[0-9]+$ ]] && (( 10#$n >= BOOT_FAILED_ALERT_EVERY )) && declare -F hps_event > /dev/null 2>&1; then
    hps_event notice boot "$mac" booted "the machine booted after ${n} failed boots in a row" || true
  fi
  return 0
}
