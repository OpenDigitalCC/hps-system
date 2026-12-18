#!/bin/bash
set -euo pipefail

# read HPS config
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/functions.sh"

mac="$(hps_origin_tag)"

# Is a cluster configured?
get_active_cluster_name >/dev/null 2>&1 || {
  echo "ERROR: No active cluster configured"
  exit 1
}

# IPS-15: $mac is the host the request belongs to. A MAC recorded under a host
# (another port of the same machine) is that host; boot_mac stays the MAC that
# made the request (the iPXE init keeps it as hps.mac and boot_mac_last).
boot_mac="$mac"
mac="$(host_resolve_mac "$boot_mac")" || true
[[ -n "$mac" ]] || mac="$boot_mac"

### ───── Ensure command is present else fail fast ─────

if ! cgi_param exists cmd; then
  cgi_auto_fail "Command not specified"
  exit 1
fi
cmd="$(cgi_param get cmd)"

# A frozen state (docs/STATE.md, "The freeze"): the commands that write what a node tells the boot server are
# refused at once, 503 and the freeze line, before anything is written. The commands that read, and `init`
# (which records nothing of the boot while frozen), answer as always, so a node still boots.
cgi_frozen_refuse "$cmd" "$mac" || exit 1


# Command: Get TCH apkovol
if [[ "$cmd" == "get_tch_apkovol" ]]; then
  hps_log info "Generating Alpine apkovol"
  if tch_apkovol_create; then 
    exit 0
   else
    cgi_auto_fail "$cmd failed"
    exit 1
  fi
fi


# Command: host_allocate_networks
if [[ "$cmd" == "host_allocate_networks" ]]; then
  hps_log info "Allocating networks for remote host"
  cgi_header_plain
  storage_index=$(cgi_require_param index)
  result=$(ips_allocate_storage_ip "$storage_index" "$mac")
  echo "$result"
  exit 0
fi


# Command: keysafe_request_token - retired (CS-2.2); the Bash keysafe issued
# unsigned tokens that nothing checked. Answer 410 Gone for one release.
if [[ "$cmd" == "keysafe_request_token" ]]; then
  hps_log warn "[$mac] retired command keysafe_request_token refused (410 Gone)"
  cgi_fail "keysafe_request_token is retired; secrets are issued by the IPS over ctrl-exec" 410 "Gone"
  exit 0
fi



# Command: set status
if [[ "$cmd" == "set_status" ]]; then
  SET_STATUS="$(cgi_require_param status)"
  host_registry "$mac" set STATE "$SET_STATUS"
  cgi_success "$mac set to $SET_STATUS"
  exit 0
fi


#===============================================================================
# host_variable command handler
# -----------------------------
# Get, set, or unset host configuration variables via CGI interface.
#
# Parameters (via CGI):
#   cmd=host_variable
#   name=<variable_name>     (required)
#   value=<variable_value>   (optional - if present, sets the value)
#   action=unset            (optional - removes the variable)
#
# Behaviour:
#   - If 'action=unset': DELETE operation
#   - If 'value' parameter exists (even if empty): SET operation
#   - If 'value' parameter is missing: GET operation
#   - Uses host_registry function to manage the actual storage
#
# Returns:
#   - GET: Success with value if found, failure if key not found
#   - SET: Success message on update, failure on error
#   - UNSET: Success message on removal, failure on error
#
# Example usage:
#   GET:    curl "http://ips/cgi-bin/boot_manager.sh?cmd=host_variable&name=reboot_logging"
#   value= and action=unset are refused with 403: host keys are written on the
#   IPS only (the set/unset branches below are unreachable and kept for the
#   legacy node-manager's reading of the protocol).
#
#===============================================================================
if [[ "$cmd" == "host_variable" ]]; then
  var_name="$(cgi_require_param name)"
  action="$(cgi_param get action || echo "")"

  # Writes never come over the unauthenticated boot channel: a node could
  # otherwise rewrite its own STATE, system_pin or storage keys. Host keys
  # change on the IPS (hps-onboard, hps-storage, the job runner).
  if [[ "$action" == "unset" ]] || cgi_param exists value; then
    hps_log warn "host_variable: refused write of '$var_name' for $mac from ${REMOTE_ADDR:-unknown}"
    cgi_auto_fail "host_variable is read-only over CGI" 403 "Forbidden"
    exit 1
  fi

  # A caller the boot server cannot tell by its address (the boot server runs on the caller itself, in a container: the request
  # arrives from the machine's own bridge or gateway address, not the host's registered one) may name itself with mac=, for
  # the READ of TYPE only, and only when the address named no registered host. TYPE is no secret and a write never gets here.
  if [[ "$var_name" == "TYPE" ]] && cgi_param exists mac && ! host_registry "$mac" exists 2>/dev/null; then
    if named="$(host_resolve_mac "$(cgi_param get mac)")"; then mac="$named"; fi
  fi

  if [[ "$action" == "unset" ]]; then
    # UNSET operation - remove the variable
    if host_registry "$mac" unset "$var_name" >/dev/null 2>&1; then
      cgi_success "$mac unset $var_name"
      exit 0
    else
      cgi_auto_fail "Failed to unset $var_name"
      exit 1
    fi
  elif cgi_param exists value; then
    # SET operation - value parameter exists
    var_value="$(cgi_param get value)"
    if host_registry "$mac" set "$var_name" "$var_value" >/dev/null 2>&1; then
      cgi_success "$mac set $var_name to $var_value"
      exit 0
    else
      cgi_auto_fail "Failed to set $var_name"
      exit 1
    fi
  else
    # GET operation - no value parameter
    if current_value="$(host_registry "$mac" get "$var_name" 2>/dev/null)"; then
      cgi_success "$current_value"
      exit 0
    elif [[ "$var_name" == "nets" ]]; then
      # A host with no network attachments has an empty list, not a 404.
      cgi_success "[]"
      exit 0
    else
      # An absent key is an expected answer (a held node asks for the name it
      # has not been given yet); the 404 stays, the log line is info.
      cgi_auto_fail "Key '$var_name' not found" 404 "Not Found" info
      exit 1
    fi
  fi
fi


#===============================================================================
# cluster_variable command handler
# --------------------------------
# Read a cluster variable via the CGI interface. Read-only: a request carrying
# value= is refused with 403 (the boot channel is unauthenticated; cluster keys
# are written on the IPS by cluster-bootstrap / hps-onboard).
#
# Parameters (via CGI):
#   cmd=cluster_variable
#   name=<variable_name>     (required)
#
# Example usage:
#   GET:  curl "http://ips/cgi-bin/boot_manager.sh?cmd=cluster_variable&name=network_dhcp_ip"
#
#===============================================================================
if [[ "$cmd" == "cluster_variable" ]]; then

  # Get active cluster once (script top level: no local, exit not return)
  cluster=$(hps_get_config active_cluster) || {
    hps_log error "No active cluster configured"
    cgi_auto_fail "no active cluster configured"
    exit 1
  }
  
  name="$(cgi_require_param name)"

  if cgi_param exists value; then
    # Writes never come over the unauthenticated boot channel: cluster keys
    # change through cluster-bootstrap / hps-onboard on the IPS (root, ctrl-exec).
    hps_log warn "cluster_variable: refused write of '$name' from ${REMOTE_ADDR:-unknown}"
    cgi_auto_fail "cluster_variable is read-only over CGI" 403 "Forbidden"
    exit 1
  else
    # GET path
    if val="$(cluster_registry "$cluster" get "$name" 2>/dev/null)"; then
      cgi_success "$val"
      exit 0
    else
      # An unset key is an expected absence: nodes ask for optional keys
      # (host_reserve_*, zfs_arc_max_pct) and use their defaults on 404.
      cgi_auto_fail "Cluster key '$name' not found" 404 "Not Found" info
      exit 1
    fi
  fi
fi


#===============================================================================
# os_variable command handler
# ---------------------------
# Get OS configuration variables via CGI interface.
#
# Parameters (via CGI):
#   cmd=os_variable
#   os_id=<os_identifier>    (required, e.g., "x86_64:alpine:3.20")
#   name=<key_name>          (required)
#
# Behaviour:
#   - Validates os_id parameter exists
#   - Validates name parameter exists
#   - Checks OS section exists in registry
#   - Returns value for the specified key
#
# Returns:
#   - Success with value if found
#   - Failure if parameters missing, OS not found, or key not found
#
# Example usage:
#   curl "http://ips/cgi-bin/boot_manager.sh?cmd=os_variable&os_id=x86_64:alpine:3.20&name=repo_path"
#
#===============================================================================
if [[ "$cmd" == "os_variable" ]]; then
  os_id="$(cgi_require_param os_id)"
  var_name="$(cgi_require_param name)"

  if ! os_config_exists "$os_id"; then
    cgi_auto_fail "OS '$os_id' not found"
    exit 1
  fi

  if current_value="$(os_config_get "$os_id" "$var_name" 2>/dev/null)"; then
    cgi_success "$current_value"
    exit 0
  else
    cgi_auto_fail "Key '$var_name' not found for OS '$os_id'"
    exit 1
  fi
fi


# Command: Process ipxe menu
if [[ "$cmd" == "process_menu_item" ]]; then
  menu_item="$(cgi_require_param menu_item)"
  hps_log info "Processing ipxe menu item: $menu_item"
  handle_menu_item "$menu_item" "$mac"
  # Note: handle_menu_item manages its own exit/response
  exit 0
fi


# Command: write log entry
if [[ "$cmd" == "log_message" ]]; then
  # Untrusted text: cut and cleaned so it cannot start a log line of its own (host_log_message_normalise).
  LOG_MESSAGE="$(host_log_message_normalise "$(cgi_require_param message)")"
  REMOTE_FUNCT=""
  if cgi_param exists function; then
    REMOTE_FUNCT="[$(host_log_message_normalise "$(cgi_param get function)" 40)] "
  fi
  # Optional severity from the node (n_remote_log's third argument): err,
  # warning, debug; anything else logs at info.
  LOG_LEVEL=info
  if cgi_param exists level; then
    case "$(cgi_param get level)" in
      err|error)  LOG_LEVEL=error ;;
      warn|warning) LOG_LEVEL=warn ;;
      debug)      LOG_LEVEL=debug ;;
    esac
  fi
  cgi_header_plain
  hps_log "$LOG_LEVEL" "${REMOTE_FUNCT}${LOG_MESSAGE}"
  exit 0
fi


# Command: Determine current state
if [[ "$cmd" == "determine_state" ]]; then
  hps_log info "Host wants to know its state"
  state="$(host_registry "$mac" get STATE)"
  hps_log info "State: $state"
  cgi_success "$state"
  exit 0
fi


# Command: get the host config file
# TODO: deprecated / undesirable?
if [[ "$cmd" == "host_get_config" ]]; then
  hps_log info "Config requested"
  cgi_header_plain
  host_config_show $mac
  exit 0
fi


# Command: Configure this host
if [[ "$cmd" == "config_host" ]]; then
  hosttype="$(cgi_require_param hosttype)"
  host_registry "$mac" set TYPE "$hosttype"
  cgi_success "$mac configured as $hosttype"
  exit 0
fi


# Command: host audit collection (generic)
if [[ "$cmd" == "host_audit" ]]; then
  host_audit="$(cgi_require_param data)"
  hps_log debug "Calling: process_host_audit: ${host_audit} "
  process_host_audit "$mac" "${host_audit}"
  exit 0
fi


# Command: Network bootstrap via kickstart
if [[ "$cmd" == "kickstart" ]]; then
  hosttype="$(host_registry "$mac" get TYPE)"
  if [[ -z "${hosttype:-}" ]]; then
    cgi_auto_fail "Host TYPE not configured for kickstart"
    exit 1
  fi
  hps_log info "Kickstart - Configuring host $hosttype"
  generate_ks "$mac" "$hosttype"
  # Note: generate_ks outputs kickstart content directly
  exit 0
fi


# Command: Get remote node functions
if [[ "$cmd" == "get_remote_functions" ]]; then
  cgi_header_plain
  
  if [[ -z "$mac" ]]; then
    cgi_auto_fail "$cmd: Could not determine requesting node MAC"
    exit 1
  fi

  # A built NixOS image (hps-node-init) asks this right after its kernel has booted, and makes no node_bootstrap
  # request, so this is the first request of the booted system and the boot fetch is over (ce_pairing_window_start).
  # It does nothing when no pair_fetch_at is pending, so a repeat request, or a node whose boot_fetched arrived,
  # starts no second window and does not move pair_window_at.
  ce_pairing_window_start "$mac" || true
  # The booted image is running: the count of failed boots in a row ends.
  boot_failed_clear "$mac" || true

  if ! hps_get_remote_functions; then
    cgi_auto_fail "$cmd: Failed to generate function bundle for MAC $mac"
    exit 1
  fi
  
  exit 0
fi


# Command: Get installer functions
if [[ "$cmd" == "get_installer_functions" ]]; then
  hps_log debug "Request for get_installer_functions"
  cgi_header_plain
  
  type=$(host_registry "$mac" get TYPE)
  hps_log debug "---  get_installer_functions for mac $mac"
  os_id=$(host_registry "$mac" get os_id)
  osname=$(get_os_name $os_id)

  installer_func_file="${LIB_DIR}/host-installer/${osname}/installer-functions.sh"
  hps_log debug "Request for get_installer_functions from $installer_func_file"
  
  if [[ -f "$installer_func_file" ]]; then
    hps_log info "get_installer_functions Serving installer functions: $installer_func_file"
    cat "$installer_func_file"
    exit 0
  else
    hps_log error "get_installer_functions Installer functions not found: $installer_func_file"
    cgi_auto_fail "ERROR: Installer functions not found for ${osname}-${type}"
    exit 1
  fi
fi


# Command: Get the bootstrap functions
# DEPRECATED: use get_remote_functions
if [[ "$cmd" == "node_get_bootstrap_functions" ]]; then
  hps_log warn "DEPRECATED: node_get_bootstrap_functions - use get_remote_functions"
  cgi_header_plain
  hps_log info "Streaming create_bootstrap_core_lib"
  create_bootstrap_core_lib
  exit 0
fi


# Command: get the node function library appropriate for this distro
# DEPRECATED: use get_remote_functions
if [[ "$cmd" == "node_get_functions" ]]; then
  hps_log warn "DEPRECATED: node_get_functions - use get_remote_functions"
  cgi_header_plain
  DISTRO="$(cgi_require_param distro)"
  hps_log info "Node requests function lib for $DISTRO"
  node_build_functions "${DISTRO}"
  exit 0
fi


# Command: get a node plugin script (e.g. the hps-node ctrl-exec entry point)
# Served over CGI because the node-manager tree is not web-exposed. The name is
# validated to a safe charset and resolved only under node-manager/plugins.
if [[ "$cmd" == "get_node_plugin" ]]; then
  plugin_name="$(cgi_require_param name)"
  if [[ ! "$plugin_name" =~ ^[a-z][a-z0-9-]*$ ]]; then
    cgi_auto_fail "Invalid plugin name"
    exit 1
  fi
  plugin_file="$(hps_get_config system_base)/node-manager/plugins/${plugin_name}/${plugin_name}.sh"
  if [[ ! -f "$plugin_file" ]]; then
    hps_log error "get_node_plugin: not found: $plugin_file"
    cgi_auto_fail "Plugin not found: ${plugin_name}"
    exit 1
  fi
  cgi_header_plain
  cat "$plugin_file"
  exit 0
fi


#===============================================================================
# The node bundle (plan step 2, docs/BUNDLE.md). A node booted from the stock
# starter fetches these over the provisioning network: all plain, none secret.
#   node_bootstrap      the one script the kernel line's hook runs
#   node_bundle         the bundle, a tar.gz built from the tree on each request
#   node_packages       the store paths of this node's role, one per line
#   node_sysadmin_keys  the installation's sysadmin ssh public key(s)
#===============================================================================
# Command: boot_fetched. The iPXE script of a kernel and initrd boot asks it after its last initrd and before `boot`:
# the host has fetched everything the boot server hands out for the boot, so its pairing window starts now
# (ce_pairing_window_start; ADR 0002, amendment 2026-12-09). Answers a few bytes whatever the outcome, so the boot goes on.
if [[ "$cmd" == "boot_fetched" ]]; then
  hps_log info "[$mac] boot_fetched from ${REMOTE_ADDR:-?}"
  ce_pairing_window_start "$mac" || true
  cgi_success "ok"$'\n'
  exit 0
fi

# Command: boot_failed. The failure label of an iPXE boot script (ipxe_boot_guard) asks it when the download of the
# kernel or an initrd, or the boot itself, failed, just before the machine restarts to try again. The request is
# unauthenticated like the rest of the boot channel, so it can change nothing but a counter (host keys boot_failed_count and
# boot_failed_at of a host the registry knows) and write log lines: it starts nothing and sets no state. Answers a few bytes
# whatever the outcome, so the script goes on to restart. See boot_failed_record.
if [[ "$cmd" == "boot_failed" ]]; then
  boot_failed_record "$mac" || true
  cgi_success "ok"$'\n'
  exit 0
fi

if [[ "$cmd" == "node_bootstrap" ]]; then
  if ! out="$(node_bootstrap_script)"; then
    cgi_auto_fail "$cmd: no bootstrap script on this IPS" 404 "Not Found"
    exit 1
  fi
  hps_log info "[$mac] node bootstrap script served"
  # The Debian bootstrap image fetches its squashfs after iPXE has ended: this request is the first the booted
  # system makes, so the boot fetch is over (ce_pairing_window_start). A starter whose iPXE request arrived finds
  # nothing pending.
  ce_pairing_window_start "$mac" || true
  boot_failed_clear "$mac" || true
  cgi_success "$out"$'\n'
  exit 0
fi

# The Alpine starter's apkovl (docs/BUNDLE.md "The hook"): the stock initramfs takes the
# file name after the last "/" of apkovl= to decide how to unpack, so the command may be
# followed by /node.apkovl.tar.gz.
if [[ "$cmd" == "node_apkovl" || "$cmd" == node_apkovl/* ]]; then
  apkovl_tmp="$(mktemp /tmp/node-apkovl.XXXXXX)"
  trap 'rm -f "$apkovl_tmp"' EXIT
  if ! node_apkovl_tar > "$apkovl_tmp"; then
    cgi_auto_fail "$cmd: the apkovl cannot be built on this IPS" 500 "Internal Server Error"
    exit 1
  fi
  hps_log info "[$mac] node apkovl served: $(sha256sum < "$apkovl_tmp" | cut -c1-16), $(stat -c %s "$apkovl_tmp") bytes"
  printf 'Content-Type: application/gzip\nContent-Length: %s\n\n' "$(stat -c %s "$apkovl_tmp")"
  cat "$apkovl_tmp"
  exit 0
fi

if [[ "$cmd" == "node_bundle" ]]; then
  bundle_tmp="$(mktemp /tmp/node-bundle.XXXXXX)"
  trap 'rm -f "$bundle_tmp"' EXIT
  # which bundle: a host of TYPE BSL (or registered with the Debian OS) runs the bootstrap layer and gets the layer's
  # bundle; every other host gets the node bundle (docs/BOOTSTRAP.md "The layer's bundle"). A request from an address of
  # this machine is the layer host that holds the boot server (it is not in the registry under any MAC of its own)
  bundle_variant="$(node_bundle_variant "$(host_registry "$mac" get TYPE 2>/dev/null || true)" "$(host_registry "$mac" get os_id 2>/dev/null || true)" "${REMOTE_ADDR:-}")"
  if ! node_bundle_tar "" "$bundle_variant" > "$bundle_tmp"; then
    cgi_auto_fail "$cmd: the bundle cannot be built on this IPS" 500 "Internal Server Error"
    exit 1
  fi
  hps_log info "[$mac] node bundle served: $(sha256sum < "$bundle_tmp" | cut -c1-16), $(stat -c %s "$bundle_tmp") bytes$([[ "$bundle_variant" == node ]] || printf ' (%s)' "$bundle_variant")"
  printf 'Content-Type: application/gzip\nContent-Length: %s\n\n' "$(stat -c %s "$bundle_tmp")"
  cat "$bundle_tmp"
  exit 0
fi

if [[ "$cmd" == "node_packages" ]]; then
  packages_err="$(mktemp /tmp/node-packages.XXXXXX)"
  trap 'rm -f "$packages_err"' EXIT
  if ! packages_out="$(node_role_packages "$(host_registry "$mac" get os_id 2>/dev/null || true)" "$(host_registry "$mac" get TYPE 2>/dev/null || true)" 2> "$packages_err")"; then
    cgi_auto_fail "$cmd: no package list for this node: $(head -c 300 "$packages_err" | tr '\n' ' ')(see the IPS log)" 404 "Not Found"
    exit 1
  fi
  hps_log info "[$mac] node packages served: $(printf '%s\n' "$packages_out" | wc -l) store paths"
  cgi_success "$packages_out"$'\n'
  exit 0
fi

if [[ "$cmd" == "node_sysadmin_keys" ]]; then
  if ! keys_out="$(node_sysadmin_keys)"; then
    cgi_auto_fail "$cmd: this IPS holds no sysadmin key" 404 "Not Found" info
    exit 1
  fi
  hps_log info "[$mac] sysadmin key(s) served: $(printf '%s\n' "$keys_out" | wc -l)"
  cgi_success "$keys_out"$'\n'
  exit 0
fi


# Command: node_audit - a held node posts its hardware audit (hps-audit/1 JSON)
# POST only, size-capped, caller must be STATE=HELD (see host_audit_intake)
if [[ "$cmd" == "node_audit" ]]; then
  host_audit_intake "$mac"
  exit $?
fi


# Command: host_init_result - a node posts its init sequence result (JSON)
# POST only, size-capped, caller must be a known host (see host_init_intake)
if [[ "$cmd" == "host_init_result" ]]; then
  host_init_intake "$mac"
  exit $?
fi


# Command: host_init_progress - the init hook of a starter node reports the start and end
# of each early step, and once its network (JSON, for the IPS log only)
# POST only, size-capped, caller must be a known host (see host_progress_intake)
if [[ "$cmd" == "host_init_progress" ]]; then
  host_progress_intake "$mac"
  exit $?
fi


# Command: init - iPXE boot initialisation
if [[ "$cmd" == "init" ]]; then
  # A request that ends with no answer (the handler stopped before a header) is answered with a retry script, not
  # left as a server error (ipxe_init_unanswered); a request that answered keeps its status.
  trap 'if ipxe_init_unanswered "$boot_mac"; then exit 0; fi' EXIT
  ipxe_init_handler "$boot_mac"
  exit $?
fi


### ───── Unknown or unhandled command ─────

cgi_auto_fail "Unknown or unsupported command: $cmd"
exit 1
