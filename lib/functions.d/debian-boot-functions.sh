#!/bin/bash
# shellcheck shell=bash
# debian-boot-functions.sh - network boot of a host whose OS is Debian: the bootstrap image (step 13), and nothing else.
#
# This is the smallest part of a Debian network booter that step 13 needs: it serves the files of a published bootstrap
# image (hps-bootstrap build, <resources>/bootstrap/<version>/) to ONE named host, for its deployment (bootstrap-deploy
# runs from this RAM boot, because the NixOS base lacks sgdisk, mkfs.vfat and grub-install). It installs nothing: no
# preseed, no debootstrap on the host. A host reaches it only when it is registered with the Debian OS
# (os_id x86_64:debian:13, the dispatcher of ipxe_network_boot) and has a published image to boot.
#
# The image is chosen by the host key bootstrap_version (12 hex digits) or, without it, the newest published one.
# Kernel line: boot=live fetch=<url>/rootfs.squashfs (live-boot fetches the squashfs into RAM), ip=dhcp on the NIC that
# booted, and hps.ips= and hps.mac= as the node scripts read them from /proc/cmdline. Not observed on real hardware.

# debian_bootstrap_version <mac>: the image version to boot, or return 1 with a log line
debian_bootstrap_version() {
  local mac="${1:-}" root ver="" d newest=""
  root="$(hps_get_config resources)" || return 1
  ver="$(host_registry "$mac" get bootstrap_version 2> /dev/null)" || ver=""
  if [[ -n "$ver" ]]; then
    if [[ ! "$ver" =~ ^[0-9a-f]{12}$ ]]; then
      hps_log error "[$mac] bootstrap_version '${ver}' is not 12 hex digits"
      return 1
    fi
  else
    for d in "${root}"/bootstrap/*/; do
      [[ -f "${d}manifest.json" ]] || continue
      [[ "$(basename "$d")" =~ ^[0-9a-f]{12}$ ]] || continue
      if [[ -z "$newest" || "${d}manifest.json" -nt "${newest}manifest.json" ]]; then newest="$d"; fi
    done
    [[ -n "$newest" ]] && ver="$(basename "$newest")"
  fi
  if [[ -z "$ver" ]]; then
    hps_log error "[$mac] no published bootstrap image (hps-bootstrap build)"
    return 1
  fi
  for d in vmlinuz initrd rootfs.squashfs manifest.json; do
    if [[ ! -f "${root}/bootstrap/${ver}/${d}" ]]; then
      hps_log error "[$mac] bootstrap/${ver}/${d} is not there"
      return 1
    fi
  done
  printf '%s\n' "$ver"
}

# debian_boot_hook <ips>
# The hook of the layer's RAM boot: the same kind of kernel words as nixos_starter_hook (systemd.run= and its companions),
# with the absolute paths of Debian. The stock image holds nothing of HPS, so the IPS's kernel line makes systemd run one
# command as root at boot: fetch the bootstrap script (cmd=node_bootstrap) and give it to sh. That script fetches the layer's
# bundle (cmd=node_bundle, which the IPS answers with the layer variant for a host of TYPE BSL), unpacks it under /run/hps and
# runs its init (docs/BOOTSTRAP.md "The layer's bundle").
#
# iPXE has operators of its own (docs/BUNDLE.md "The hook"): no &&, ||, ;, $, backslash or backtick, and one pipe. The double
# quotes and the single quotes reach the kernel as characters. test_p3_263 and test_bsl4_01 check the line for all of this.
# The network is not up when the unit starts (the line has ip=dhcp, and systemd-network-generator turns it into a networkd
# profile): curl --retry-all-errors waits for it, up to two minutes, then the unit fails and says why on the console.
debian_boot_hook() {
  local ips="$1"
  printf 'systemd.run="/bin/sh -c '\''/usr/bin/curl -fsS --connect-timeout 10 --max-time 60 --retry 60 --retry-delay 2 --retry-all-errors http://%s/cgi-bin/boot_manager.sh?cmd=node_bootstrap | /bin/sh'\''"' "$ips"
  printf ' systemd.run_success_action=none systemd.run_failure_action=none systemd.wants=kernel-command-line.service'
}

# ipxe_boot_debian <mac>
ipxe_boot_debian() {
  local mac="${1:-${mac:-}}" ver ips base cmdline
  ver="$(debian_bootstrap_version "$mac")" || {
    cgi_auto_fail "No bootstrap image to boot: run hps-bootstrap build on the IPS"
    return 1
  }
  ips="$(nixos_ips_address)" || {
    cgi_auto_fail "The boot server's address is not set (cluster key network_dhcp_ip)"
    return 1
  }
  base="http://${ips}/bootstrap/${ver}"
  # the console of the host (host key boot_console, ttyS0 to ttyS3; ttyS0 when unset): the screen and one serial port, the same words
  # the disk boot gets from bootstrap-slot-write, so a RAM boot and a deployed host show their boot on the same consoles
  local console_port
  console_port="$(nixos_boot_console "$mac")"
  console_port="${console_port:-ttyS0}"
  cmdline="boot=live fetch=${base}/rootfs.squashfs ip=dhcp console=tty0 console=${console_port},115200n8 hps.ips=${ips} hps.mac=${mac}"
  # the cluster DNS domain, so that the image can make the host's FQDN from the name the boot server registered (bootstrap-agent;
  # not a secret)
  local domain
  domain="$(cluster_dns_domain 2> /dev/null)" || domain=""
  [[ -z "$domain" ]] || cmdline+=" hps.domain=${domain}"
  # the hook: the image holds none of HPS, so the line fetches the layer's bundle at boot
  cmdline+=" $(debian_boot_hook "$ips")"
  hps_log info "[$mac] Debian network boot: bootstrap image ${ver}"
  # The window starts when the hook asks for cmd=node_bootstrap: the squashfs is fetched after iPXE has ended.
  nixos_pairing_boot_begin "$mac"
  ipxe_header
  echo "# Required to prevent corrupt initrd"
  echo "imgfree"
  # a failed download or boot restarts the machine (ipxe_boot_guard)
  ipxe_boot_guard "kernel ${base}/vmlinuz ${cmdline}
initrd ${base}/initrd
sleep 1
boot"
}
