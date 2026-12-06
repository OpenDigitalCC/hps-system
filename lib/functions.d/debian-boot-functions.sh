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
  cmdline="boot=live fetch=${base}/rootfs.squashfs ip=dhcp console=ttyS0,115200n8 hps.ips=${ips} hps.mac=${mac}"
  # the cluster DNS domain, so that the image can make the host's FQDN from the name the boot server registered (bootstrap-agent;
  # not a secret)
  local domain
  domain="$(cluster_dns_domain 2> /dev/null)" || domain=""
  [[ -z "$domain" ]] || cmdline+=" hps.domain=${domain}"
  hps_log info "[$mac] Debian network boot: bootstrap image ${ver}"
  ipxe_header
  echo "# Required to prevent corrupt initrd"
  echo "imgfree"
  echo "kernel ${base}/vmlinuz ${cmdline}"
  echo "initrd ${base}/initrd"
  echo "sleep 1"
  echo "boot"
  nixos_open_pairing_window "$mac"
}
