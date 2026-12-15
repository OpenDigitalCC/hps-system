# shellcheck shell=bash

# at initial containwer start, subsequent supervisor starts or restarts, prepare the services
_supervisor_pre_start () {
  supervisor_configure_core_config
  supervisor_configure_core_services
  supervisor_configure_console_web || hps_log warn "_supervisor_pre_start: the HPS Console web program was not written (continuing)"
  supervisor_standdown_prepare
  supervisor_service_address_ensure
  supervisor_prepare_services
  supervisor_prepare_jobs
  supervisor_fix_state_permissions
  supervisor_reload_core_config
}

# The service address of a cluster made with `cluster-bootstrap.sh --service-address` (bin/hps-service-address): the container is
# host-networked, so the address is added to the host's interface here, at every start, when no address of the host has it, after
# a duplicate address check. A cluster without the key is untouched; while the stand-down mark is there nothing is added. A refusal
# (another machine answers for the address) or a failure is an error in the log and never fails the start: dnsmasq then fails to
# bind, and the log says why.
supervisor_service_address_ensure () {
  local tool line cb rc=0
  tool="${HPS_SYSTEM_BASE:-$(hps_get_config system_base 2>/dev/null || true)}/bin/hps-service-address"
  [[ -x "$tool" ]] || return 0
  cb="${HPS_CONFIG_BASE:-$(hps_get_config config_base 2>/dev/null || true)}"
  line="$(HPS_CONFIG_BASE="${cb:-/srv/hps-config}" "$tool" ensure 2>&1)" || rc=$?
  if (( rc != 0 )); then
    hps_log error "supervisor_service_address_ensure: the service address was not added (exit ${rc}: ${line##*$'\n'})"
  elif [[ -n "$line" ]]; then
    hps_log info "supervisor_service_address_ensure: ${line##*$'\n'}"
  fi
  return 0
}

# The stand-down mark (bin/hps-ips-standdown, docs/BOOTSTRAP.md "The single-host cutover"): while the file STANDDOWN is in the
# config base, the serving daemons and the loops that act on the cluster are written autostart=false, so a restart of the
# container leaves them stopped until `hps-bootstrap ips-standdown --resume --apply`. Without the mark they are autostart=true.
# A failure is an error in the log and never fails the start.
supervisor_standdown_prepare () {
  local tool line rc=0
  tool="${HPS_SYSTEM_BASE:-$(hps_get_config system_base 2>/dev/null || true)}/bin/hps-ips-standdown"
  if [[ ! -x "$tool" ]]; then
    hps_log warn "supervisor_standdown_prepare: no $tool; the stand-down mark is not read"
    return 0
  fi
  line="$("$tool" --prepare 2>&1)" || rc=$?
  if (( rc != 0 )); then
    hps_log error "supervisor_standdown_prepare: the stand-down mark was not applied (exit ${rc}: ${line##*$'\n'})"
  elif [[ -n "$line" ]]; then
    hps_log warn "supervisor_standdown_prepare: ${line##*$'\n'}"
  fi
  return 0
}

# Hand IPS state to group hps before services start (the CGI runs as www-data,
# a member of hps; root writers are covered by umask 002 and setgid dirs).
# Covers HPS_CONFIG_BASE and HPS_LOG; never touches a path named keysafe
# (root-only); resources are served read-only and are left alone.
# Idempotent; logs a count; refuses an empty variable or /.
supervisor_fix_state_permissions () {
  local target total=0
  for target in "${HPS_CONFIG_BASE:-}" "${HPS_LOG:-}"; do
    if [[ -z "$target" || "$target" == "/" ]]; then
      hps_log error "supervisor_fix_state_permissions: refusing to run against '${target}'"
      return 1
    fi
  done
  for target in "$HPS_CONFIG_BASE" "$HPS_LOG"; do
    hps_state_fix_tree "$target" || return 1
    total=$((total + HPS_STATE_FIX_COUNT))
  done
  hps_log info "supervisor_fix_state_permissions: ${total} path(s) checked under ${HPS_CONFIG_BASE} and ${HPS_LOG}"
  return 0
}

# The privileged-action queue (jobs/{new,run,done,failed} of the active
# cluster), created group hps / setgid / group-writable so the CGI can write
# new/. hps-jobs creates the same on start; this makes them exist before the
# first CGI request. No active cluster yet: logged, not an error.
supervisor_prepare_jobs () {
  if ! hps_jobs_ensure_dirs 2>/dev/null; then
    hps_log warn "supervisor_prepare_jobs: no job queue yet (no active cluster?); hps-jobs creates it on start"
    return 0
  fi
  hps_log info "supervisor_prepare_jobs: job queue ready at $(hps_jobs_dir)"
  return 0
}

# The bootstrap kit a host HPS does not boot fetches (packages/bootstrap-kit/, docs/STATE.md): written from the tree
# this boot server runs, at every start, so it always matches the code. Idempotent (bin/hps-bootstrap-kit writes nothing
# when the files are already these). One log line; a failure is a warning and never fails the start.
supervisor_publish_bootstrap_kit () {
  local res sys line rc=0
  res="$(hps_get_config resources 2>/dev/null)" || res=""
  sys="${HPS_SYSTEM_BASE:-$(hps_get_config system_base 2>/dev/null || true)}"
  if [[ -z "$res" || -z "$sys" || ! -x "$sys/bin/hps-bootstrap-kit" ]]; then
    hps_log warn "supervisor_publish_bootstrap_kit: no resources directory or no bin/hps-bootstrap-kit ('${res}', '${sys}'); the kit is not refreshed"
    return 0
  fi
  line="$("$sys/bin/hps-bootstrap-kit" --tree "$sys" --resources "$res" 2>&1)" || rc=$?
  if (( rc == 0 )); then
    hps_log info "supervisor_publish_bootstrap_kit: ${line##*$'\n'}"
  else
    hps_log warn "supervisor_publish_bootstrap_kit: the bootstrap kit was not written (exit ${rc}: ${line##*$'\n'}); the start goes on"
  fi
  return 0
}

# Get all services ready to start
supervisor_prepare_services () {
#  _set_ips_hostname
  supervisor_populate_tftp
  os_seed_nixos || hps_log warn "supervisor_prepare_services: os_seed_nixos failed (continuing)"
  create_config_lighttpd
  create_config_dnsmasq
  update_dns_dhcp_files
  create_config_rsyslog
  create_config_chrony
  supervisor_publish_bootstrap_kit
}


# Select the iPXE binaries of the latest pin (IPS-09): <resources>/nixos/latest
# names the pin, <pin>/ipxe/ipxe.json lists the files with their sha256. Sets
# SUPERVISOR_PIN_IPXE_DIR to the pin's ipxe directory when every listed file
# is present and matches its recorded hash; otherwise leaves it empty and logs
# why, so the caller falls back to the image's own (Debian) iPXE.
SUPERVISOR_PIN_IPXE_DIR=""
supervisor_select_pin_ipxe () {
  local res pin dir name want got n=0
  SUPERVISOR_PIN_IPXE_DIR=""
  res="$(hps_get_config resources 2>/dev/null)" || res=""
  if [[ -z "$res" || ! -r "$res/nixos/latest" ]]; then
    hps_log warn "supervisor_select_pin_ipxe: no latest pin; using the image's iPXE (Debian)"
    return 0
  fi
  pin="$(tr -d '[:space:]' < "$res/nixos/latest")"
  dir="$res/nixos/$pin/ipxe"
  if [[ ! "$pin" =~ ^[a-z0-9][a-z0-9.-]+$ || ! -f "$dir/ipxe.json" ]]; then
    hps_log warn "supervisor_select_pin_ipxe: latest pin '$pin' has no ipxe/ipxe.json; using the image's iPXE (Debian)"
    return 0
  fi
  while IFS= read -r name; do
    n=$((n + 1))
    want="$(jq -r --arg f "$name" '.sha256[$f] // empty' "$dir/ipxe.json")"
    if [[ ! "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ || ! -s "$dir/$name" || -z "$want" ]]; then
      hps_log error "supervisor_select_pin_ipxe: pin $pin ipxe/$name missing, empty or without sha256; using the image's iPXE (Debian)"
      return 0
    fi
    got="$(sha256sum "$dir/$name" | cut -d' ' -f1)"
    if [[ "$got" != "$want" ]]; then
      hps_log error "supervisor_select_pin_ipxe: pin $pin ipxe/$name sha256 $got, ipxe.json says $want; using the image's iPXE (Debian)"
      return 0
    fi
  done < <(jq -r '.files[]? // empty' "$dir/ipxe.json")
  if [[ $n -eq 0 ]]; then
    hps_log error "supervisor_select_pin_ipxe: pin $pin ipxe.json lists no files; using the image's iPXE (Debian)"
    return 0
  fi
  SUPERVISOR_PIN_IPXE_DIR="$dir"
  hps_log info "supervisor_select_pin_ipxe: using iPXE $(jq -r '.version // "unknown"' "$dir/ipxe.json") from pin $pin"
  return 0
}

# Copy the boot loaders into the TFTP root (hps_get_config tftp), only when
# missing or different: the latest pin's iPXE where it has one (see
# supervisor_select_pin_ipxe), the image's ${HPS_SYSTEM_BASE}/tftp otherwise.
supervisor_populate_tftp () {
  local src dest f name copied=0
  src="$(hps_get_config system_base)/tftp"
  dest="$(hps_get_config tftp)" || {
    hps_log error "supervisor_populate_tftp: cannot determine TFTP root"
    return 1
  }
  if [[ ! -d "$src" ]]; then
    hps_log error "supervisor_populate_tftp: source directory missing: $src"
    return 1
  fi
  mkdir -p "$dest" || {
    hps_log error "supervisor_populate_tftp: cannot create $dest"
    return 1
  }
  supervisor_select_pin_ipxe
  for f in "$src"/*; do
    [[ -f "$f" ]] || continue
    name="$(basename "$f")"
    if [[ -n "$SUPERVISOR_PIN_IPXE_DIR" && -f "$SUPERVISOR_PIN_IPXE_DIR/$name" ]]; then
      f="$SUPERVISOR_PIN_IPXE_DIR/$name"
    fi
    if [[ -f "$dest/$name" ]] && cmp -s "$f" "$dest/$name"; then
      continue
    fi
    cp -f -- "$f" "$dest/$name" || {
      hps_log error "supervisor_populate_tftp: copy failed: $name"
      return 1
    }
    hps_log info "supervisor_populate_tftp: installed $name into $dest"
    copied=$((copied + 1))
  done
  hps_log info "supervisor_populate_tftp: $copied file(s) copied to $dest"
  return 0
}

supervisor_reload_core_config () {
  local SUPERVISORD_CONF
  SUPERVISORD_CONF="$(hps_get_config supervisord_conf)"
  hps_log info "Reread: $(supervisorctl -c "$SUPERVISORD_CONF" reread) $?"
  hps_log info "Update: $(supervisorctl -c "$SUPERVISORD_CONF" update) $?"
}


#:name: supervisor_reload_services
#:group: supervisor
#:synopsis: Send HUP signal to supervisor services (all or specific service).
#:usage: supervisor_reload_services [service_name]
#:description:
#  Sends HUP signal to reload supervisor-managed services.
#  If no argument provided, signals all services.
#  If service_name provided, signals only that specific service.
#  Validates that supervisorctl command succeeds and logs results.
#:parameters:
#  service_name - (optional) Name of specific service to reload (e.g., lighttpd, dnsmasq)
#:returns:
#  0 on success
#  1 if SUPERVISORD_CONF is not set or file doesn't exist
#  2 if supervisorctl command fails
supervisor_reload_services() {
  local SUPERVISORD_CONF
  SUPERVISORD_CONF="$(hps_get_config supervisord_conf)"
  local service_name="${1:-}"
  
  # Validate SUPERVISORD_CONF is set
  if [[ -z "${SUPERVISORD_CONF}" ]]; then
    hps_log error "SUPERVISORD_CONF is not set"
    return 1
  fi
  
  # Validate configuration file exists
  if [[ ! -f "${SUPERVISORD_CONF}" ]]; then
    hps_log error "Supervisor configuration file not found: ${SUPERVISORD_CONF}"
    return 1
  fi
  
  # Determine target for HUP signal
  local target="all"
  if [[ -n "${service_name}" ]]; then
    target="${service_name}"
    hps_log info "Sending HUP signal to supervisor service: ${service_name}"
  else
    hps_log info "Sending HUP signal to all supervisor services"
  fi
  
  # Execute HUP signal and capture output
  local result
  local exit_code
  result=$(supervisorctl -c "${SUPERVISORD_CONF}" signal HUP "${target}" 2>&1)
  exit_code=$?
  result=$(printf '%s' "$result" | tr '\n' ' ' | sed 's/  */ /g' | sed 's/ $//')
  
  # Log results
  if [[ ${exit_code} -eq 0 ]]; then
    hps_log info "HUP signal sent successfully to ${target}: ${result}"
    return 0
  else
    hps_log error "Failed to send HUP signal to ${target} (exit code: ${exit_code}): ${result}"
    return 2
  fi
}

#:name: supervisor_restart_service
#:group: supervisor
#:synopsis: Restart one supervisor-managed service (a HUP does not make dnsmasq re-read its configuration).
#:usage: supervisor_restart_service service_name
#:description:
#  Runs `supervisorctl restart <service>`. Used where the service's configuration
#  file changed and a HUP would not be enough: dnsmasq reads its address= lines
#  (the workload wildcards, IPS-42) only at start.
#:returns:
#  0 on success
#  1 if no service name was given, SUPERVISORD_CONF is not set or the file doesn't exist
#  2 if supervisorctl fails
supervisor_restart_service() {
  local SUPERVISORD_CONF service_name="${1:-}"
  SUPERVISORD_CONF="$(hps_get_config supervisord_conf)"
  if [[ -z "${service_name}" ]]; then
    hps_log error "supervisor_restart_service: no service name"
    return 1
  fi
  if [[ -z "${SUPERVISORD_CONF}" || ! -f "${SUPERVISORD_CONF}" ]]; then
    hps_log error "Supervisor configuration file not found: ${SUPERVISORD_CONF:-unset}"
    return 1
  fi
  local result exit_code
  result=$(supervisorctl -c "${SUPERVISORD_CONF}" restart "${service_name}" 2>&1)
  exit_code=$?
  result=$(printf '%s' "$result" | tr '\n' ' ' | sed 's/  */ /g' | sed 's/ $//')
  if [[ ${exit_code} -eq 0 ]]; then
    hps_log info "Restarted supervisor service ${service_name}: ${result}"
    return 0
  fi
  hps_log error "Failed to restart ${service_name} (exit code: ${exit_code}): ${result}"
  return 2
}


