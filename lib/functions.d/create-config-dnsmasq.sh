# shellcheck shell=bash
#===============================================================================
# create_config_dnsmasq
# ---------------------
# Generate dnsmasq configuration file for DHCP/DNS/TFTP services.
#
# Behaviour:
#   - Gets all configuration from cluster registry
#   - Creates dnsmasq.conf in cluster services directory
#   - Initializes dns_hosts and dhcp_addresses files
#   - Configures DHCP, DNS, and TFTP services
#
# Returns:
#   0 on success
#   1 if required configuration missing
#
# Example usage:
#   create_config_dnsmasq
#
#===============================================================================
create_config_dnsmasq() {
  # Get service paths
  local services_dir
  services_dir=$(hps_get_config cluster_services) || {
    hps_log error "Cannot determine cluster services directory"
    return 1
  }

  # Get active cluster once (if function needs it)
  local cluster
  cluster=$(hps_get_config active_cluster) || {
    hps_log error "No active cluster configured"
    return 1
  }
  
  
  local dnsmasq_conf="${services_dir}/dnsmasq.conf"
  local dns_hosts="${services_dir}/dns_hosts"
  local dhcp_addresses="${services_dir}/dhcp_addresses"
  local dns_wildcards="${services_dir}/dns_wildcards"
  local dns_servers="${services_dir}/dns_servers"
  
  # Get TFTP directory (populated at pre-start from the system tftp/ tree)
  local tftp_dir
  tftp_dir=$(hps_get_config tftp) || {
    hps_log error "Cannot determine TFTP directory"
    return 1
  }
  
  # Get cluster network configuration from registry
  local dhcp_ip
  dhcp_ip=$(cluster_registry "$cluster" get network_dhcp_ip 2>/dev/null)
  if [[ -z "$dhcp_ip" ]]; then
    hps_log error "No DHCP IP configured in cluster registry (network_dhcp_ip)"
    return 1
  fi
  
  local dhcp_iface
  dhcp_iface=$(cluster_registry "$cluster" get network_dhcp_iface 2>/dev/null)
  # The host that runs this boot server may have said which interface it serves on (the layer gives HPS_DHCP_IFACE,
  # run-hps.sh writes the file): that stands before the cluster key, which names the interface of the host the state
  # was written on (HPS::DhcpGuard::served_iface is the same rule).
  local served_file=${HPS_DHCP_IFACE_FILE:-/run/hps-dhcp-iface} served=""
  if [[ -r "$served_file" ]]; then
    read -r served < "$served_file" || true
    if [[ "$served" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,14}$ ]]; then
      [[ "$served" == "$dhcp_iface" ]] || hps_log info "DHCP interface: $served (given by the host; the cluster key network_dhcp_iface says '${dhcp_iface}')"
      dhcp_iface=$served
    fi
  fi
  if [[ -z "$dhcp_iface" ]]; then
    hps_log error "No DHCP interface configured in cluster registry (network_dhcp_iface)"
    return 1
  fi
  
  local network_cidr
  network_cidr=$(cluster_registry "$cluster" get network_cidr 2>/dev/null)
  if [[ -z "$network_cidr" ]]; then
    hps_log error "No network CIDR configured in cluster registry (network_cidr)"
    return 1
  fi
  
  local dhcp_rangesize
  dhcp_rangesize=$(cluster_registry "$cluster" get network_dhcp_rangesize 2>/dev/null)
  dhcp_rangesize=${dhcp_rangesize:-50}
  
  # Explicit range (set by cluster-bootstrap.sh) wins over the computed one.
  local dhcp_range_start dhcp_range_end dhcp_range
  dhcp_range_start=$(cluster_registry "$cluster" get network_dhcp_range_start 2>/dev/null) || dhcp_range_start=""
  dhcp_range_end=$(cluster_registry "$cluster" get network_dhcp_range_end 2>/dev/null) || dhcp_range_end=""
  if [[ -n "$dhcp_range_start" && -n "$dhcp_range_end" ]]; then
    dhcp_range="${dhcp_range_start},${dhcp_range_end},1h"
  else
    dhcp_range=$(generate_dhcp_range_simple "${network_cidr}" "${dhcp_ip}" "${dhcp_rangesize}")
  fi

  local dns_domain
  dns_domain=$(cluster_registry "$cluster" get network_dns_domain 2>/dev/null)
  dns_domain=${dns_domain:-local}

  # A cluster with a service address (network_service_address, docs/CLUSTER-CONFIG.md): the boot server's address is a
  # second address of the interface. dnsmasq would name the interface's own address as the next server, the router and
  # the DNS server, where nothing of the boot server listens (found on pm1, 15 December 2026: iPXE's retries went to
  # the next server and were reset). So the three are named. Without a service address nothing is added.
  local service_address boot_server="" service_options=""
  service_address=$(cluster_registry "$cluster" get network_service_address 2>/dev/null) || service_address=""
  if [[ -n "$service_address" ]]; then
    boot_server=",,${dhcp_ip}"
    service_options="dhcp-option=option:router,${dhcp_ip}"$'\n'"dhcp-option=option:dns-server,${dhcp_ip}"$'\n'
  fi

  # The cluster as DNS upstream of its routers (IPS-64): network_dns_listen names addresses of this
  # host the resolver also answers on, besides the provisioning address. Empty: provisioning only.
  # dnsmasq cannot restrict queries by source address: services/dns_permit.nft does (docs/NETWORKING-DNS.md).
  # The permit rules are generated and loaded FIRST; the extra addresses are written only if that worked
  # (fail closed: with the rules not loaded dnsmasq answers on the provisioning address only), and the
  # line "# dns-listen-extras:" records which, for dns_regenerate.
  local dns_listen_extra="" dns_listen_ip dns_listen_list="" dns_listen_have
  dns_listen_have=$(dns_listen_extras "$cluster")
  if [[ -n "$dns_listen_have" ]]; then
    if build_dns_upstream_file "$cluster"; then
      for dns_listen_ip in $dns_listen_have; do
        dns_listen_extra+="listen-address=${dns_listen_ip}"$'\n'
        dns_listen_list+="${dns_listen_list:+ }${dns_listen_ip}"
      done
    else
      hps_log error "dnsmasq.conf is written without the extra listen addresses (${dns_listen_have//$'\n'/ }): the permit rules are not loaded"
    fi
  fi

  hps_log info "Configuring dnsmasq on ${dhcp_ip}..."
  
  # Generate dnsmasq configuration
  cat > "${dnsmasq_conf}" <<EOF
# dnsmasq base configuration for PXE/TFTP/DHCP
# ---------------------------
# System config
# ---------------------------
# Log to syslog (daemon facility); rsyslog files it per service
log-facility=DAEMON
# Bind only to this IP (set dynamically from cluster config)
listen-address=${dhcp_ip}
# dns-listen-extras: ${dns_listen_list:-none}
${dns_listen_extra}# Answer on this interface only (the IPS is host-networked)
interface=${dhcp_iface}
bind-interfaces

# ---------------------------
# DHCP configuration
# ---------------------------
# Enable DHCP
dhcp-range=${dhcp_range}
# Optional: Log DHCP requests
log-dhcp
# DHCP reservations file
dhcp-hostsfile=${dhcp_addresses}
dhcp-authoritative
# The guard probe (hps-dhcp-guard, docs/DHCP-GUARD.md) is never answered
dhcp-host=02:48:50:53:00:01,ignore

# ---------------------------
# DNS configuration
# ---------------------------
port=53
domain=${dns_domain}
${service_options}dhcp-option=option:domain-search,"${dns_domain}"
# Additional host names
addn-hosts=${dns_hosts}
# Names answered for a whole workload, <vm>.<domain> and *.<vm>.<domain> (address=
# lines written by dns_regenerate; dnsmasq reads them at start, so a change restarts it)
conf-file=${dns_wildcards}
# One forward per segment domain (to the router that declares provides_network on it) and the
# upstream servers of the cluster (network_dns_upstream), written by hps-dns-upstream; dnsmasq re-reads
# this file at SIGHUP (IPS-64)
servers-file=${dns_servers}
# Do not use /etc/hosts or /etc/resolv.conf
no-hosts
no-resolv
# For debugging
log-queries
# Option 1: Completely disable IPv6 DNS
filter-AAAA
expand-hosts 
local=/${dns_domain}/

# ---------------------------
# TFTP
# ---------------------------
# Enable TFTP
enable-tftp
tftp-root=${tftp_dir}

# ---------------------------
# PXE config
# ---------------------------
# Match iPXE clients by option 175
dhcp-match=set:ipxe,175
# Match UEFI x86-64 clients by architecture (7 = EFI BC, 9 = EFI x86-64)
dhcp-match=set:efi64,option:client-arch,7
dhcp-match=set:efi64,option:client-arch,9
# UEFI clients not yet running iPXE: SNP-only iPXE
dhcp-boot=tag:efi64,tag:!ipxe,snponly.efi${boot_server}
# BIOS clients not yet running iPXE
dhcp-boot=tag:!efi64,tag:!ipxe,undionly.kpxe${boot_server}
# For iPXE clients. iPXE expands \${manufacturer:uristring} (its SMBIOS system manufacturer, QEMU in a QEMU guest) in the
# URL it is given; empty where it has none. The boot manager leaves the firmware layer off a virtual machine's boot.
dhcp-boot=tag:ipxe,http://${dhcp_ip}/cgi-bin/boot_manager.sh?cmd=init&manufacturer=\${manufacturer:uristring}${boot_server}
EOF

  # Ensure required files exist
  touch "${dhcp_addresses}" || {
    hps_log error "Failed to create ${dhcp_addresses}"
    return 1
  }
  
  touch "${dns_hosts}" || {
    hps_log error "Failed to create ${dns_hosts}"
    return 1
  }

  touch "${dns_wildcards}" || {
    hps_log error "Failed to create ${dns_wildcards}"
    return 1
  }

  touch "${dns_servers}" || {
    hps_log error "Failed to create ${dns_servers}"
    return 1
  }
  
  hps_log info "dnsmasq config generated at: ${dnsmasq_conf}"
  return 0
}
