#!/usr/bin/env bash
#===============================================================================
# cluster-start-services.sh
# -------------------------
# Start the services of the active cluster in a running boot server container:
# the step question 20 of cli/cluster-configure.sh took ("Start cluster services
# now?"), and what run-hps.sh does at the start of a container that already has
# a cluster. Used by hps-menu-local after cluster-bootstrap.sh (docs/OPERATOR-MENU.md).
#
# In order: the IPS's own ctrl-exec agent (ips-admin), the float key, then
# _supervisor_pre_start: the supervisor configuration (core, services, the
# HPS Console web program), the service configurations (dnsmasq, lighttpd,
# rsyslog, chrony), and a reread and update of the running supervisord, which
# starts the programs the new configuration names.
#
# Environment: HPS_BASE (default /srv), HPS_SYSTEM_PATH (default: the tree this
# script is in).
# Exit: 0 started, 1 failed.
#===============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export HPS_BASE="${HPS_BASE:-/srv}"
export HPS_SYSTEM_PATH="${HPS_SYSTEM_PATH:-$(cd "$SCRIPT_DIR/.." && pwd)}"

fail() {
  echo "cluster-start-services: $*" >&2
  exit 1
}

[[ -f "$HPS_SYSTEM_PATH/lib/hps-system.sh" ]] || fail "bootstrap library not found: $HPS_SYSTEM_PATH/lib/hps-system.sh"
# shellcheck source=/dev/null
source "$HPS_SYSTEM_PATH/lib/hps-system.sh"
hps_ensure_base_path || fail "cannot prepare $HPS_BASE"
hps_ensure_config || fail "cannot read hps.conf"
hps_ensure_directories || fail "cannot read the base directories (hps.conf)"
# shellcheck source=/dev/null
source "$HPS_SYSTEM_PATH/lib/functions.sh" || fail "cannot load function libraries"

cluster=$(system_registry get ACTIVE_CLUSTER 2>/dev/null) || cluster=""
[[ -n "$cluster" ]] || fail "no active cluster: run the New cluster step first"

hps_log info "Starting services for cluster: ${cluster}"

# The dispatcher configuration was written at the start of the container: with no cluster then, the pairing listener
# was set to loopback. Write it again for this cluster (a container that began with a cluster changes nothing).
if declare -f ce_dispatcher_cluster_refresh > /dev/null 2>&1; then
  ce_dispatcher_cluster_refresh || hps_log warn "the dispatcher configuration was not written for the cluster; nodes may not reach the pairing listener until the container restarts"
fi
if declare -f ce_ips_agent_bring_up > /dev/null 2>&1; then
  ce_ips_agent_bring_up || hps_log warn "IPS agent bring-up failed; ips-admin and operator access unavailable until resolved"
fi
if [[ -x "$HPS_SYSTEM_PATH/bin/hps-ips-float-start" ]]; then
  "$HPS_SYSTEM_PATH/bin/hps-ips-float-start" || hps_log warn "hps-ips-float-start failed; the float key or ips_active_host may be missing"
fi

declare -f _supervisor_pre_start > /dev/null 2>&1 || fail "_supervisor_pre_start is not defined: the function libraries did not load"
_supervisor_pre_start || fail "service preparation failed"

echo "Services of cluster '${cluster}' are started (supervisord reread and update done)."
