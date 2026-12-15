#!/bin/bash
#===============================================================================
# run-hps.sh - HPS System Entry Point
#===============================================================================
# Main entry point for HPS system startup.
# Called by entrypoint.sh in Docker or directly by sysadmin.
#
# Behaviour:
#   1. Initialize HPS system (create hps.conf, directories, registry)
#   2. Load all function libraries
#   3. Validate configuration (pre-start checks)
#   4. Check if cluster configured
#   5. Prepare services if cluster configured
#   6. Start supervisord
#
# Environment Variables:
#   HPS_BASE - Base installation path (default: /srv)
#              Set this to relocate HPS installation
#
# Usage:
#   /srv/hps-system/scripts/run-hps.sh
#   HPS_BASE=/opt/hps /opt/hps/hps-system/scripts/run-hps.sh
#
#===============================================================================

set -euo pipefail

#===============================================================================
# Configuration
#===============================================================================
# Base path - customizable via environment
export HPS_BASE="${HPS_BASE:-/srv}"

# Derive system path from base
SYSTEM_PATH="${HPS_BASE}/hps-system"

# Set container hostname to 'ips' if not already set
if [[ "$(hostname)" != "ips" ]]; then
  if hostname ips 2>/dev/null; then
    echo "ips" > /etc/hostname 2>/dev/null || true
  fi
fi

#===============================================================================
# Step 1: Bootstrap System (Tier 1)
#===============================================================================
# Load bootstrap library (provides simple hps_log)
if [[ ! -f "${SYSTEM_PATH}/lib/hps-system.sh" ]]; then
  echo "[RUN-HPS] ERROR: Bootstrap library not found: ${SYSTEM_PATH}/lib/hps-system.sh" >&2
  echo "[RUN-HPS] Ensure hps-system is installed at: ${SYSTEM_PATH}" >&2
  exit 1
fi

source "${SYSTEM_PATH}/lib/hps-system.sh" || {
  echo "[RUN-HPS] ERROR: Failed to source bootstrap library" >&2
  exit 1
}

# Verify critical functions loaded
if ! declare -f hps_log >/dev/null 2>&1; then
  echo "[RUN-HPS] FATAL: hps_log function not defined after sourcing hps-system.sh" >&2
  echo "[RUN-HPS] Check ${SYSTEM_PATH}/lib/hps-system.sh for syntax errors" >&2
  exit 1
fi

if ! declare -f hps_system_initialize >/dev/null 2>&1; then
  echo "[RUN-HPS] FATAL: hps_system_initialize function not defined after sourcing hps-system.sh" >&2
  echo "[RUN-HPS] Check ${SYSTEM_PATH}/lib/hps-system.sh for syntax errors" >&2
  exit 1
fi

# Now hps_log available (bootstrap version)
hps_log info "Starting HPS system bootstrap"
hps_log info "Base path: ${HPS_BASE}"

# Initialize system (create hps.conf, directories, registry)
hps_system_initialize || {
  hps_log error "System initialization failed"
  exit 1
}

hps_log info "✓ System bootstrap complete"

#===============================================================================
# Step 2: Load Function Libraries (Tier 2)
#===============================================================================
hps_log info "Loading function libraries"

if [[ ! -f "${SYSTEM_PATH}/lib/functions.sh" ]]; then
  hps_log error "Function library loader not found: ${SYSTEM_PATH}/lib/functions.sh"
  exit 1
fi

source "${SYSTEM_PATH}/lib/functions.sh" || {
  hps_log error "Failed to load function libraries"
  exit 1
}

# Verify critical functions loaded
if ! declare -f hps_get_config >/dev/null 2>&1; then
  echo "[RUN-HPS] ERROR: hps_get_config function not defined after sourcing functions.sh" >&2
  exit 1
fi

if ! declare -f system_registry >/dev/null 2>&1; then
  echo "[RUN-HPS] ERROR: system_registry function not defined after sourcing functions.sh" >&2
  exit 1
fi

# Log completion using full hps_log (now upgraded from bootstrap version)
echo "✓ Function libraries loaded - logging upgraded to full version"

#===============================================================================
# Step 3: Validate Configuration (Pre-Start Checks)
#===============================================================================
hps_log info "Running pre-start validation"

PRE_START_CHECKS="${SYSTEM_PATH}/scripts/pre-start-checks.sh"

if [[ ! -f "$PRE_START_CHECKS" ]]; then
  hps_log warn "Pre-start checks script not found: ${PRE_START_CHECKS}"
  hps_log warn "Continuing without validation"
else
  if bash "$PRE_START_CHECKS"; then
    hps_log info "✓ Pre-start validation passed"
  else
    validation_exit=$?
    if [[ $validation_exit -eq 1 ]]; then
      hps_log error "Pre-start validation failed with critical errors"
      hps_log error "Cannot start services - fix configuration and restart"
      exit 1
    else
      hps_log warn "Pre-start validation completed with warnings"
      hps_log warn "Continuing startup despite warnings"
    fi
  fi
fi

#===============================================================================
# Step 4: Check Cluster Configuration
#===============================================================================
hps_log info "Checking cluster configuration"

if system_registry exists ACTIVE_CLUSTER 2>/dev/null; then
  ACTIVE_CLUSTER=$(system_registry get ACTIVE_CLUSTER 2>/dev/null)
  
  if [[ -n "$ACTIVE_CLUSTER" ]]; then
    hps_log info "Active cluster found: ${ACTIVE_CLUSTER}"
    
    # Verify cluster directory exists
    cluster_dir=$(hps_get_config cluster_base 2>/dev/null)
    if [[ -d "$cluster_dir" ]]; then
      hps_log info "Cluster directory verified: ${cluster_dir}"
      CLUSTER_CONFIGURED=true
    else
      hps_log warn "Cluster '${ACTIVE_CLUSTER}' set but directory missing: ${cluster_dir}"
      CLUSTER_CONFIGURED=false
    fi
  else
    hps_log info "No active cluster configured"
    CLUSTER_CONFIGURED=false
  fi
else
  hps_log info "No active cluster configured"
  CLUSTER_CONFIGURED=false
fi

#===============================================================================
# Step 4b: Bring up the ctrl-exec dispatcher (CA + install), cluster-independent
#===============================================================================
if declare -f ce_dispatcher_bring_up >/dev/null 2>&1; then
  hps_log info "Bringing up ctrl-exec dispatcher"
  ce_dispatcher_bring_up || hps_log warn "ctrl-exec dispatcher bring-up failed; remote execution unavailable until resolved"
fi

#===============================================================================
# Step 4c: The IPS's own ctrl-exec agent (ips-admin; docs/OPERATOR.md). Its
# name is ips.<cluster domain>, so it needs a configured cluster.
#===============================================================================
if [[ "${CLUSTER_CONFIGURED}" == "true" ]] && declare -f ce_ips_agent_bring_up >/dev/null 2>&1; then
  hps_log info "Bringing up the IPS's own ctrl-exec agent (ips-admin)"
  ce_ips_agent_bring_up || hps_log warn "IPS agent bring-up failed; ips-admin and operator access unavailable until resolved"
fi

#===============================================================================
# Step 4d: What the floating boot server needs (docs/adr/0013-the-boot-server-floats.md):
# the float key when missing, and ips_active_host (the layer host this container
# runs on, HPS_LAYER_HOST) when it differs. A failure is said and does not stop the start.
#===============================================================================
if [[ "${CLUSTER_CONFIGURED}" == "true" && -x "${SYSTEM_PATH}/bin/hps-ips-float-start" ]]; then
  "${SYSTEM_PATH}/bin/hps-ips-float-start" || hps_log warn "hps-ips-float-start failed; the float key or ips_active_host may be missing"
fi

#===============================================================================
# Step 4e: The interface this boot server serves on, when the host that runs it says so
# (HPS_DHCP_IFACE, given by hps-ips-launch on a bootstrap layer host). It is kept in
# /run, beside no state: create_config_dnsmasq and hps-dhcp-guard read it before the
# cluster key network_dhcp_iface. Without the variable the file is removed.
#===============================================================================
if [[ "${HPS_DHCP_IFACE:-}" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,14}$ ]]; then
  printf '%s\n' "${HPS_DHCP_IFACE}" > "${HPS_DHCP_IFACE_FILE:-/run/hps-dhcp-iface}"
  hps_log info "DHCP interface given by the host: ${HPS_DHCP_IFACE}"
else
  rm -f -- "${HPS_DHCP_IFACE_FILE:-/run/hps-dhcp-iface}"
fi

#===============================================================================
# Step 4f: The layer host this container runs on (HPS_LAYER_HOST), kept in /run for
# hps-ips-float-start when it runs from hps-state thaw, whose environment (the
# operator API's) does not hold the variable. Without the variable the file is removed.
#===============================================================================
if [[ "${HPS_LAYER_HOST:-}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]]; then
  printf '%s\n' "${HPS_LAYER_HOST}" > "${HPS_LAYER_HOST_FILE:-/run/hps-layer-host}"
else
  rm -f -- "${HPS_LAYER_HOST_FILE:-/run/hps-layer-host}"
fi

#===============================================================================
# Step 4g: The HPS Console TUI (operator-menu/, docs/OPERATOR-MENU.md): the ccfe
# instance hps, its helper programs, the web login account and its password file.
# At every start, so a code carry updates the menus. An image without ccfe logs one
# line and skips; a failure is a warning and never stops the start.
#===============================================================================
if [[ -x "${SYSTEM_PATH}/operator-menu/bin/hps-console-install" ]]; then
  "${SYSTEM_PATH}/operator-menu/bin/hps-console-install" || hps_log warn "hps-console-install failed; the HPS Console TUI may be missing or out of date"
fi

#===============================================================================
# Step 5: Prepare Services (if cluster configured)
#===============================================================================
if [[ "${CLUSTER_CONFIGURED}" == "true" ]]; then
  hps_log info "Preparing services for cluster: ${ACTIVE_CLUSTER}"
  
  # Check if supervisor preparation function exists
  if declare -f _supervisor_pre_start >/dev/null 2>&1; then
    _supervisor_pre_start || {
      hps_log error "Service preparation failed"
      exit 1
    }
    hps_log info "✓ Services prepared"
  else
    hps_log warn "Function _supervisor_pre_start not found - skipping service preparation"
  fi
else
  hps_log info "No cluster configured - services will not be started"
  hps_log info "To configure a cluster, run:"
  hps_log info "  ${SYSTEM_PATH}/cli/cluster-configure.sh"
  hps_log info "or use the HPS Console TUI: docker exec -it <this container> hps-console (New cluster)"
  # The unconfigured state: no dnsmasq, no DHCP, no TFTP, no lighttpd. supervisord still starts, with
  # the core configuration and the HPS Console web program only, so the container stays up and the
  # Console is reachable (by docker exec and in a browser) while the first cluster is defined.
  if supervisor_configure_core_config; then
    supervisor_configure_console_web || hps_log warn "The HPS Console web program was not written (continuing)"
  else
    hps_log error "The core supervisor configuration could not be written: supervisord cannot start"
    exit 1
  fi
fi

#===============================================================================
# Step 6: Start Supervisord
#===============================================================================
hps_log info "Starting supervisord"


# Get supervisor configuration path
SUPERVISORD_CONF=$(hps_get_config supervisord_conf 2>/dev/null) || {
  hps_log error "Cannot determine supervisord configuration path"
  exit 1
}

# Verify supervisord binary available
if ! command -v supervisord >/dev/null 2>&1; then
  hps_log error "supervisord binary not found"
  exit 1
fi

hps_log info "Handing control to supervisord"
hps_log info "Configuration: ${SUPERVISORD_CONF}"

# Execute supervisord (replaces current process)
exec supervisord -c "${SUPERVISORD_CONF}"
