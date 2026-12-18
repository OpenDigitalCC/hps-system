# Define your functions below

CGI_URL="http://\${next-server}/cgi-bin/boot_manager.sh"

ipxe_header () {
# Send pxe header so we don't get a boot failure
# `ipxe_header quiet`: no log call-back (an ignored machine's boot request is logged once a day by the IPS, not on every request)
cgi_header_plain
# Set some variables to be used in IPXE scripts

local STATE="$(host_registry "$mac" get STATE)"
local CLUSTER_NAME="$(hps_get_config active_cluster)"

TITLE_PREFIX="$CLUSTER_NAME \${mac:hexraw} \${net0/ip} $STATE:"

if [[ "${1:-}" == quiet ]]; then
cat <<EOF
#!ipxe
echo
echo Connected to cluster $CLUSTER_NAME
echo Client IP: \${client_ip} MAC address: \${mac:hexraw}
echo Calling function: ${FUNCNAME[1]}
echo
EOF
  return 0
fi

cat <<EOF
#!ipxe
set logmsg $CLUSTER_NAME \${net0/ip} iPXE Header requested from function ${FUNCNAME[1]}
imgfetch --name log ${CGI_URL}?cmd=log_message&message=\${logmsg} || echo Log failed
echo
echo Connected to cluster $CLUSTER_NAME
echo Client IP: \${client_ip} MAC address: \${mac:hexraw}
echo Calling function: ${FUNCNAME[1]}
echo
EOF
}

ipxe_cgi_fail () {
  # IPXE failure message
  ipxe_header
  local cfmsg="$1"
  hps_log error "$cfmsg"
  echo "#!ipxe"
  echo "echo == ERROR =="
  echo "echo"
  echo "echo Error: $1"
  echo "echo"
  echo "sleep 10"
  echo "reboot"
  exit
}

# shellcheck disable=SC2120  # the one caller that passes `quiet` is ipxe_boot_ignored, in another file
ipxe_boot_from_disk () {
  # Boot from local disk by leaving iPXE, so that the firmware goes on to its next boot entry.
  # UEFI: a boot entry that returns success ends the boot: the firmware tries no further entry and
  # shows its own menu (bsltest-1, 7 December 2026: iPXE "exit", then BdsDxe loads UiApp and no disk is
  # tried). So under UEFI iPXE leaves with a failure status, which is what makes the firmware try the
  # next entry of its boot order. A BIOS firmware goes on to the next device on a plain exit.
  # `ipxe_boot_from_disk quiet` leaves out the log call-back of the header (an IGNORED machine).
  ipxe_header "${1:-}"
  echo "echo Handing back to the firmware to boot from disk"
  echo "sleep 5"
  echo "iseq \${platform} efi && exit 1 ||"
  echo "exit"
}


# ipxe_register_new_host <mac> <arch>: the registration of a machine the registry does not know. The result is a
# complete entry (STATE OFFERED or HELD, arch, initialised_at), never a bare one.
ipxe_register_new_host() {
  if [[ "$(ipxe_onboard_mode)" == offer ]]; then
    # Cluster key onboard_new_machines=offer: the machine is OFFERED, not audited; it waits until hps-onboard adopt
    # or ignore (docs/OPERATOR.md "Adopt, audit, role").
    host_initialise_config "$1" "$2" OFFERED
    ipxe_offered_first_seen "$1"
  else
    # Unknown hosts are held for onboarding: no menu, audit image only.
    host_initialise_config "$1" "$2" HELD
  fi
}

# ipxe_retry_script <line> <seconds>
# A valid iPXE answer that prints <line>, sleeps and asks `cmd=init` again (the form of ipxe_hold_script, without
# held=1: this is no hold round). A chain that fails or returns success falls through to the pause and the next request.
ipxe_retry_script() {
  local line="$1" n="${2:-10}"
  cgi_header_plain
  cat <<EOF
#!ipxe
echo ${line}
sleep ${n}
:retry
chain --replace --autofree ${CGI_URL}?cmd=init&manufacturer=\${manufacturer:uristring} || goto failed
echo HPS: the IPS answer ended without a boot
:failed
echo HPS: asking the IPS again in ${n} s
sleep ${n}
goto retry
EOF
}

# ipxe_init_unanswered <mac>
# The exit trap of `cmd=init` in boot_manager.sh. A request that ends with no answer at all (no header was written:
# the handler stopped before it answered) is never left as a bare server error: it gets a retry script and a warning.
# Returns 0 when it answered, 1 when the request had answered already (nothing is written).
ipxe_init_unanswered() {
  [[ -z "${CGI_HEADER_SENT:-}" ]] || return 1
  hps_log warn "[${1:-unknown}] the init request ended without an answer: answered a retry in 10 s"
  ipxe_retry_script "HPS: the boot server could not answer; asking again in 10 s" 10
  return 0
}

#===============================================================================
# ipxe_init_handler
# -----------------
# Main entry point for iPXE boot initialisation.
#
# Behaviour:
#   - Initialises host config if not exists
#   - Checks for rescue mode override
#   - Unknown MAC is registered with STATE=HELD; HELD boots the audit image
#     (ipxe_boot_audit) and is never offered a menu
#   - Dispatches to appropriate handler based on STATE
#   - CONFIGURED (type and network set, install not started) goes straight to
#     ipxe_boot_installer, the same handler as INSTALLING. The type was chosen
#     in the configure menu, so a second install menu would only repeat that
#     choice; the installer re-uses the stored TYPE/IP/HOSTNAME.
#
# Arguments:
#   $1: MAC the node booted from (resolved to its host by host_resolve_mac)
#
# Returns:
#   0 on success (handler executed)
#   1 on error (unknown state)
#
#===============================================================================
ipxe_init_handler() {
  # IPS-15: $1 is the MAC that booted. A MAC recorded under a host (another
  # port of the same machine) resolves to that host's key: state, role and
  # address are the host's. hps.mac stays the booted MAC (HPS_BOOT_MAC).
  HPS_BOOT_MAC="$1"
  mac="$(host_resolve_mac "$HPS_BOOT_MAC")" || true
  [[ -n "$mac" ]] || mac="$HPS_BOOT_MAC"

  # An IGNORED machine (hps-onboard ignore) is sent to its own disk at once: nothing is recorded or audited, and the
  # only log line is the one a day of ipxe_boot_ignored.
  if host_registry "$mac" exists > /dev/null 2>&1 && [[ "$(host_registry "$mac" get STATE 2>/dev/null)" == IGNORED ]]; then
    ipxe_boot_ignored "$mac"
    return $?
  fi

  hps_log info "[$mac] iPXE Initialisation requested"
  if [[ "$mac" != "$HPS_BOOT_MAC" ]]; then
    hps_log info "[$mac] booted from another port: $HPS_BOOT_MAC"
  fi
  
  # Detect architecture (TODO: audit to detect running arch)
  arch="x86_64"
  
  # Initialise config if needed
  # A frozen state (docs/STATE.md, "The freeze") is not written. A known host still boots: what the boot would
  # record about itself (last_boot_at, powered_off_at, boot_mac_last) is not recorded, and nothing else of the
  # boot changes. A host the registry does not know is not registered: it is refused with the freeze line.
  local frozen_line=""
  if declare -F hps_freeze_line > /dev/null 2>&1; then frozen_line="$(hps_freeze_line)" || frozen_line=""; fi

  if host_registry "$mac" exists; then
    hps_log info "Found config for $mac"
    # An assignment of this host is part way (host_network_configure writes IP, NETMASK, HOSTNAME, TYPE and STATE one
    # after another): the host record is not read or written now, the machine is asked to come back in 5 s.
    if host_assign_in_progress "$mac"; then
      hps_log warn "[$mac] boot request while the host is being assigned: answered a retry in 5 s"
      ipxe_retry_script "HPS: this machine is being assigned; asking again in 5 s" 5
      return 0
    fi
  else
    if [[ -n "$frozen_line" ]]; then
      hps_log warn "[$mac] unknown host not registered: $frozen_line"
      cgi_auto_fail "$frozen_line" 503 "Service Unavailable"
      return 1
    fi
    hps_log info "No config found, initialising"
    ipxe_register_new_host "$mac" "$arch"
  fi

  if [[ -n "$frozen_line" ]]; then
    hps_log info "[$mac] frozen: the boot is not recorded (last_boot_at, powered_off_at, boot_mac_last)"
  else
    host_registry "$mac" set last_boot_at "$(date +%s)"  # ADR 0002 check 3
    # A node that boots again is no longer off on purpose (hps-node power-off set the key).
    host_registry "$mac" delete powered_off_at > /dev/null 2>&1 || true
  fi

  # boot_mac_last is the MAC that holds the DHCP reservation of the host's address
  # (host_reserved_mac), so only a MAC the registry already records for this host
  # may be written there: an unrecorded MAC is a new host of its own (above), and
  # no MAC can take another host's reservation through this request. When the boot
  # moves the reservation to another port of the host, the DHCP file is rebuilt and
  # read BEFORE the boot goes on to the kernel (dhcp_follow_boot); an ordinary boot
  # from the reserved port changes nothing and reloads nothing.
  local reserved_before reserved_after booted_norm
  reserved_before="$(host_reserved_mac "$mac" 2> /dev/null)" || reserved_before=""
  booted_norm="$(normalise_mac "$HPS_BOOT_MAC" 2> /dev/null)" || booted_norm=""
  if [[ -n "$frozen_line" ]]; then
    :    # frozen: boot_mac_last is not written and the reservation does not follow
  elif [[ -n "$booted_norm" ]] && host_macs_of "$mac" | grep -qx -- "$booted_norm"; then
    host_registry "$mac" set boot_mac_last "$booted_norm"
  else
    hps_log warn "[$mac] booted MAC '${HPS_BOOT_MAC}' is not recorded for this host: boot_mac_last left as it is"
  fi
  # The host can be forgotten (hps-onboard forget) between the existence check above and the writes of last_boot_at
  # and boot_mac_last: a registry write creates its host, so the entry is then bare, with no STATE and no TYPE, and
  # a later hps-onboard add of that MAC is refused. Every entry the boot path creates has a STATE; one without it is
  # that leftover, so it is removed and the machine registered as the new machine it now is.
  if [[ -z "$frozen_line" && -z "$(host_registry "$mac" get STATE 2> /dev/null)" ]]; then
    hps_log warn "[$mac] the host was forgotten while this boot was recorded: registering it as a new machine"
    host_registry "$mac" destroy > /dev/null 2>&1 || true
    ipxe_register_new_host "$mac" "$arch"
    host_registry "$mac" set last_boot_at "$(date +%s)"
  fi
  reserved_after="$(host_reserved_mac "$mac" 2> /dev/null)" || reserved_after=""
  if [[ -n "$reserved_after" && "$reserved_after" != "$reserved_before" ]]; then
    dhcp_follow_boot "$(normalise_mac "$mac")" "$reserved_before" "$reserved_after"
  fi

  # Get current state
  state=$(host_registry "$mac" get STATE 2>/dev/null) || state=""
  
  # A request from a hold loop (held=1, ipxe_hold_script) whose state is no longer a hold answer is not answered with
  # the boot: it is answered with a reboot, so that the boot starts from fresh firmware (the 1.5 GB audit initrd failed
  # to load after a long hold loop). HELD decides inside ipxe_boot_held (it can still be a hold); OFFERED stays a hold;
  # IGNORED returned above (boot from disk loads nothing large). Nothing above this line differs for such a request, so
  # last_boot_at and the log lines are as for any boot request.
  rescue=$(host_registry "$mac" get RESCUE 2>/dev/null) || rescue=""
  # A layer host that is added and not deployed yet (UNMANAGED, deploy_pending, no deploy boot set) is itself in a hold:
  # it keeps waiting, and gets the restart only once deploy-boot has set RESCUE.
  local holding=0
  [[ "$state" == HELD || "$state" == OFFERED ]] && holding=1
  [[ "$state" == UNMANAGED ]] && declare -F ipxe_layer_undeployed > /dev/null && ipxe_layer_undeployed "$mac" && holding=1
  if { [[ "$holding" == 0 ]] || [[ "$rescue" == "true" ]]; } && ipxe_hold_round; then
    ipxe_boot_fresh "$mac" "state ${state:-unset}"
    return 0
  fi

  # Check rescue mode override
  if [[ "$rescue" == "true" ]]; then
    hps_log info "RESCUE mode active for MAC $mac"
    ipxe_network_boot "$mac"
    return 0
  fi
  
  hps_log info "Node STATE: $state"
  
  # Dispatch based on state
  case "$state" in
    HELD)
      # audit boot, or the hold loop once the audit is stored (IPS-14)
      hps_log debug "State: $state - held (no menu)"
      ipxe_boot_held "$mac"
      ;;

    OFFERED)
      # waits for hps-onboard adopt or ignore: the hold loop, no audit
      hps_log debug "State: $state - offered (waits for adopt or ignore)"
      [[ -n "$frozen_line" ]] || ipxe_offered_request "$mac"
      ipxe_boot_offered "$mac"
      ;;

    NETWORK_BOOT)
      hps_log info "State: $state - network boot"
      ipxe_network_boot "$mac"
      ;;
    
    UNCONFIGURED)
      hps_log info "State: $state - offering configure options"
      ipxe_configure_main_menu
      ;;
    
    CONFIGURED)
      hps_log info "State: $state - starting install"
      ipxe_boot_installer "$mac"
      ;;
    
    INSTALLED|DISK_BOOT|UNMANAGED)
      if [[ "$state" == UNMANAGED ]] && ipxe_layer_undeployed "$mac"; then
        ipxe_boot_layer_undeployed "$mac"   # a layer host added and not deployed yet: its disk is blank
      else
        hps_log info "State: $state - booting from disk"
        ipxe_boot_from_disk
      fi
      ;;
    
    INSTALLING)
      hps_log info "State: $state - continuing install"
      ipxe_boot_installer "$mac"
      ;;
    
    REINSTALL)
      if [[ -n "$frozen_line" ]]; then
        hps_log warn "[$mac] REINSTALL not started: $frozen_line"
        cgi_auto_fail "$frozen_line" 503 "Service Unavailable"
        return 1
      fi
      hps_log info "State: $state - unconfiguring host"
      host_registry "$mac" set STATE UNCONFIGURED
      ipxe_goto_menu init_menu
      ;;
    
    FAILED|INSTALL_FAILED)
      hps_log info "State: $state - install failed"
      ipxe_configure_main_menu
      ;;
    
    *)
      hps_log error "Unknown or unset state: $state"
      cgi_auto_fail "State '$state' unknown or unhandled"
      return 1
      ;;
  esac
  
  return 0
}



handle_menu_item() {
  # This function handles any ipxe menu function across all menus
  local item="$1"
  local mac="$2"

  case "$item" in

    init_menu)
      ipxe_configure_main_menu
      ;;

    host_configure_menu)
      ipxe_host_configure_menu
      ;;

    show_ipxe|show_cluster|show_host|show_paths)
      ipxe_show_info ${item}
      ;;

    unconfigure)
      host_config_delete "$mac"
      ipxe_reboot "Menu selected - Unconfigure $mac and reboot"
      ;;

    unmanage)
      host_registry "$mac" set STATE UNMANAGED
      ipxe_reboot "Menu selected - Set to UNMANAGED and reboot"
      ;;
  
    reboot)
      hps_log info "$item Reboot requested"
      ipxe_reboot "Menu selected - reboot"
      ;;

    disk_boot)
      hps_log info "$item Boot from local disk"
      ipxe_header
      echo "echo disk boot requested"
      echo "sleep 5"
      echo "sanboot --no-describe --drive 0x80"
      ;;

    reinstall)
      hps_log info "$item Reinstall requested"
      host_registry "$mac" set STATE REINSTALL
      ipxe_host_configure_menu
      ;;

    rescue)
      hps_log info "$item Entering iPXE rescue shell"
      ipxe_header
      echo "echo Local shell"
      echo "sleep 1"
      echo "shell"
      ;;

    boot_*)
      # Use regex to extract TYPE and optional PROFILE
      echo "$mac: $item"
      if [[ "$item" =~ ^boot_([^_]+)(_(.+))?$ ]]; then
        local HOST_TYPE="${BASH_REMATCH[1]}"
        local HOST_PROFILE="${BASH_REMATCH[3]:-DEFAULT}"
        
        host_registry "$mac" "set" "TYPE" "${HOST_TYPE}"
        host_registry "$mac" "set" "HOST_PROFILE" "${HOST_PROFILE}"
        hps_log info "$item Running boot installer for type: '${HOST_TYPE}' profile: '${HOST_PROFILE}'"
        ipxe_boot_installer "$mac"
      else
        hps_log error "Invalid install item format: $item"
        return 1
      fi
      ;;


    force_install_*)
      if [[ "${item}" == "force_install_on" ]] 
       then
        host_registry "$mac" set FORCE_INSTALL YES
        host_registry "$mac" set STATE UNCONFIGURED
        ipxe_goto_menu
       else
        host_registry "$mac" set FORCE_INSTALL NO
        ipxe_goto_menu
      fi       
      ;;

    *)
      hps_log info "Unknown menu item: $item"
      ipxe_cgi_fail "Unknown menu item: $item"
      ;;
  esac
}

ipxe_goto_menu () {
  # refreesh ipxe and go to main menu unless specified
  local MENU_CHOICE="${1:-init_menu}"
  ipxe_header
  echo "imgfree"
  echo "chain --replace ${CGI_URL}?cmd=process_menu_item&menu_item=$MENU_CHOICE"
}

ipxe_host_configure_menu () {
ipxe_header

cat <<EOF
menu ${TITLE_PREFIX} Select installation option:
item --gap What would you like to configure \${mac:hexraw} as?
item --gap Note: This will execute the installation immediately
item --gap 
item init_menu    < Back to initialisation menu
item --gap 
EOF

if cluster_has_installed_sch
 then
cat <<EOF
item --gap Install Thin Compute Host (TCH)
item boot_TCH_DEFAULT  > Default profile
item boot_TCH_KVM  > Profile: KVM virtualisation
item boot_TCH_DOCKER  > Profile: Docker host
item boot_TCH_BUILD  > Profile: Build tools for packaging
item --gap 
item --gap Install Disaster Recovery Host
item boot_DRH_DEFAULT  > Default profile

EOF
 else
cat <<EOF
item --gap 
item --gap At least one Storage Cluster Host (SCH) must be configured for a cluster 
item --gap before any other hosts can be installed.
item --gap 
EOF
fi

cat <<EOF
item --gap 
item --gap Install Storage Cluster Host (SCH)
item boot_SCH_DEFAULT  > Default profile

choose selection && goto HANDLE_MENU

:HANDLE_MENU
set logmsg ${FUNCNAME[1]} Menu selected: \${selection}
imgfetch --name log ${CGI_URL}?cmd=log_message&message=\${logmsg} || echo Log failed

chain --replace ${CGI_URL}?cmd=process_menu_item&menu_item=\${selection}

EOF
}

ipxe_configure_main_menu () {

# This menu is delivered if the cluster is configured, but the host is not
# Main menu, if we are not configured
hps_log debug "Delivering configure menu"
ipxe_header

# run iPXE audit
ipxe_host_audit_include

if [[ "$(host_registry "$mac" get FORCE_INSTALL)" == "YES" ]]; then
  FI_MENU="item force_install_off Disable forced installation"
  hps_log debug "Forced install set"
else
  FI_MENU="item force_install_on  Enable Forced installation, overwriting current O/S on next boot"
  hps_log debug "Forced install not set"
fi

cat <<EOF

menu ${TITLE_PREFIX} Select a host option:

item --gap Host options
item host_configure_menu > Host configuration menu
item show_ipxe    > Show host and cluster configuration
item --gap 
item boot_NRB_DEFAULT  > Network recovery boot
item --gap 
item --gap System options
item rescue       < Enter rescue shell
item disk_boot   < Boot from local disk
item reboot       < Reboot host
item --gap 

item --gap Advanced options
item unmanage     Set this host to not be managed by HPS
item unconfigure  Unconfigure this host
item reinstall    Reinstall current host
${FI_MENU}

choose selection && goto HANDLE_MENU

:HANDLE_MENU
set logmsg ${FUNCNAME[1]} Menu selected: \${selection}
imgfetch --name log ${CGI_URL}?cmd=log_message&message=\${logmsg} || echo Log failed

chain --replace ${CGI_URL}?cmd=process_menu_item&menu_item=\${selection}

EOF

}

ipxe_reboot () {
  local MSG=$1
  hps_log info "Reboot requested $MSG"
  ipxe_header
  [[ -n $MSG ]] && echo "echo $MSG"
  echo "echo Rebooting..."
  echo "sleep 5"
  echo "reboot"
}


## This function runs once when the user selects the install type from the install menu.
# it won't be called again unless the node is unconfigured
# It is the opportunity to configure the host variables, network etc
ipxe_boot_installer () {
  local mac="$1"

  local host_type="$(host_registry "$mac" get TYPE)"
  local host_profile="$(host_registry "$mac" get HOST_PROFILE)"
  local arch="$(host_registry "$mac" get arch)"

  local cluster
  cluster=$(hps_get_config active_cluster) || {
    hps_log error "[ipxe_boot_installer] No active cluster"
    return 1
  }

  local lc_type=$(echo ${host_type} | tr '[:upper:]' '[:lower:]')
  os_key="os_${lc_type}_${arch}"
  os_id=$(cluster_registry "$cluster" get "$os_key")
  # Fallback to any OS for this arch/type. OS hps_types are stored upper-case
  # ("TCH,SCH") and matched case-sensitively, so pass the type as stored.
  if [[ -z "$os_id" ]]; then
    os_id=$(os_config_select "$arch" "$host_type")
  fi
  hps_log debug "os_key: $os_key os_id: $os_id"

  host_registry "$mac" set os_id "$os_id"

  hps_log info "Installing new host of type $host_type ($arch) with $os_id"

  # Assign network addresses and other host config details
  host_network_configure "$mac"

  if [[ "${host_type}" != "TCH" ]]; then
    # set flag so that init knows to install
      host_registry "$mac" set STATE INSTALLING
      ipxe_network_boot "$mac"
    exit
  fi

  hps_log info "Setting up host for network boot"
  host_registry "$mac" set STATE NETWORK_BOOT
  ipxe_reboot "Configured for network boot - rebooting to apply"

}



# Network boot router - depending on O/S, depends on which network boot function provided
#
# The OS is the host's os_id when the OS registry has it (get_host_os_id), else the cluster default for its type. One
# OS has no record there: the bootstrap image (debian-boot-functions.sh) is built by hps-bootstrap and published under
# <resources>/bootstrap/<version>/, it is not an OS of the registry. hps-onboard deploy-boot marks a layer host for it
# with os_id x86_64:debian:13 and RESCUE true, and that pair routes to ipxe_boot_debian here without a registry
# record. An OS that cannot be named at all is a refusal that says which host and what is missing, never
# "ipxe_boot_ invalid".
ipxe_network_boot() {
  local mac="$1" os_id os_name boot_func own_id rescue
  own_id="$(host_registry "$mac" get os_id 2> /dev/null)" || own_id=""
  rescue="$(host_registry "$mac" get RESCUE 2> /dev/null)" || rescue=""
  if [[ "$rescue" == true && "$own_id" == "${HPS_BOOTSTRAP_OS_ID:-x86_64:debian:13}" ]]; then
    os_id="$own_id"
  else
    os_id="$(get_host_os_id "$mac" 2> /dev/null)" || os_id=""
  fi
  if [[ -z "$os_id" ]]; then
    hps_log error "[$mac] network boot: no OS to boot (os_id '${own_id}' is not in the OS registry and the cluster has no default for its type)"
    ipxe_cgi_fail "Host ${mac} has no OS to network boot: its os_id '${own_id:-unset}' is not in the OS registry and the cluster names no default OS for its type. Add the OS to the OS registry, set the host's os_id (hps-onboard assign --os), or for a layer host's deployment boot run hps-onboard deploy-boot"
    return 1
  fi
  os_name="$(get_os_name "$os_id")"
  hps_log debug "Net booting $os_name"
  boot_func="ipxe_boot_${os_name}"
  if [[ -n "$os_name" ]] && declare -f "$boot_func" > /dev/null; then
    "$boot_func" "$mac"
  else
    ipxe_cgi_fail "Host ${mac}: the OS '${os_id}' has no network boot function (${boot_func} is not defined)"
  fi
}


# Alpine network booter. 
# TODO: this could become more generic, merging in different O/S patterns
ipxe_boot_alpine() {
  # HOST_PROFILE STARTER: the stock starter and the node bundle (alpine-boot-functions.sh);
  # every other profile keeps the older path below until plan step 7 retires it.
  if [[ "$(host_registry "${mac:-}" get HOST_PROFILE 2>/dev/null)" == STARTER ]]; then
    alpine_ipxe_starter "${mac:-}"
    return $?
  fi
  local alpine_version="$(get_host_os_version "$mac")"
  
  # Get active cluster once (if function needs it)
  local cluster
  cluster=$(hps_get_config active_cluster) || {
    hps_log error "No active cluster configured"
    return 1
  }
  
  # Validate Alpine repository before attempting boot
  os_id=$(get_host_os_id "$mac")
  if ! validate_alpine_repository "$os_id" "main" ; then
    local alpine_version="$(get_host_os_version "$mac")"
    hps_log error "Alpine repository validation failed for TCH boot"
    ipxe_cgi_fail "Alpine ${alpine_version} repository not ready. Run: sync_alpine_repository \"${alpine_version}\" \"main\""
    return 1
  fi

  local client_ip=$(host_registry "$mac" get IP)
  local ips_address=$(cluster_registry "$cluster" get network_dhcp_ip)
  local network_cidr=$(cluster_registry "$cluster" get network_cidr)
  local hostname=$(host_registry "$mac" get HOSTNAME)

  # Extract netmask from CIDR (10.99.1.0/24 -> 255.255.255.0)
  local prefix_len="${network_cidr##*/}"
  local netmask=$(cidr_to_netmask "$prefix_len")

  local download_base="http://${ips_address}/$(get_distro_base_path "$os_id" http)"

  local os_id=$(get_host_os_id "$mac")

  apkovl_file_disk="$(get_tch_apkovl_filepath ${os_id})" 
  # Generate apk overlay if missing
  if [[ ! -f "${apkovl_file_disk}" ]]; then
    hps_log info "Generating Alpine apkovl for version $alpine_version"
    tch_apkovol_create "${apkovl_file_disk}" ${os_id}
  fi

  hps_log debug "Configuring TCH version $alpine_version with static IP: $client_ip"

  local boot_kernel_args="initrd=initramfs-lts"
  boot_kernel_args="${boot_kernel_args} console=ttyS0,115200n8"
  boot_kernel_args="${boot_kernel_args} alpine_repo=${download_base}/apks/main"
  boot_kernel_args="${boot_kernel_args} ip=${client_ip}::${ips_address}:${netmask}:${hostname}:eth0:off"
  boot_kernel_args="${boot_kernel_args} apkovl=$download_base/$(get_tch_apkovl_filename)"

  local kernel_rel="boot/vmlinuz-lts"
  local initrd_rel="boot/initramfs-lts"
  
  local boot_kernel_line="${download_base}/${kernel_rel} ${boot_kernel_args}"
  local boot_initrd_line="${download_base}/${initrd_rel}"

  _do_pxe_boot "$boot_kernel_line" "$boot_initrd_line"
}


# TODO: This doesn't currently work, ideally merge in with alpine to a generic booter
ipxe_installer-rocky () {

  # Select OS based on architecture and host type
  # First try architecture-specific config
  # this can be improved using the os_ functions
  
  # Get active cluster once (if function needs it)
  local cluster
  cluster=$(hps_get_config active_cluster) || {
    hps_log error "No active cluster configured"
    return 1
  }

  local os_name=$(os_registry "$os_id" get "name")
  local boot_server=$(cluster_registry "$cluster" get network_dhcp_ip)
  local distro_mount=$(get_distro_base_path "$os_id" "mount")
  local repo_base="http://${boot_server}/$(get_distro_base_path $os_id http)"
  # Define file locations based on OS type
  case "$os_name" in
    rocky|rockylinux|alma|almalinux)
      local kernel_rel="images/pxeboot/vmlinuz"
      local initrd_rel="images/pxeboot/initrd.img"
      # Generate iPXE using HTTP paths
      local kickstart_cmd="http://${boot_server}/cgi-bin/boot_manager.sh?cmd=kickstart"
      local boot_kernel_line="$repo_base/${kernel_rel}"
      local boot_kernel_line="${boot_kernel_line} initrd=initrd.img" 
      local boot_kernel_line="${boot_kernel_line} inst.stage2=${repo_base}"
      local boot_kernel_line="${boot_kernel_line} rd.live.ram=1"
      local boot_kernel_line="${boot_kernel_line} ip=dhcp console=ttyS0,115200n8"
      local boot_kernel_line="${boot_kernel_line} inst.ks=${kickstart_cmd}"
      local boot_kernel_line="${boot_kernel_line} inst.text"  # Force text mode
      local boot_kernel_line="${boot_kernel_line} inst.syslog=ips:514"
#  local boot_kernel_line="${boot_kernel_line} inst.vnc"   # Enable VNC for debugging
#  local boot_kernel_line="${boot_kernel_line} rd.debug"   # Enable debug logging
#  local boot_kernel_line="${boot_kernel_line} inst.loglevel=debug"  # Anaconda debug
      local boot_initrd_line="${repo_base}/${initrd_rel}"
      ;;
    alpine)
      local kernel_rel="boot/vmlinuz-lts"
      local initrd_rel="boot/initramfs-lts"
      ;;
    *)
      ipxe_cgi_fail "Unknown OS type: $os_name"
      ;;
  esac

  mount_distro_iso "$os_id"

  # Check files exist using mount path
  if [[ ! -f "${distro_mount}/${kernel_rel}" ]]; then
    ipxe_cgi_fail "Kernel not found: ${distro_mount}/${kernel_rel} for $host_type/$arch"
  fi

  if [[ ! -f "${distro_mount}/${initrd_rel}" ]]; then
    ipxe_cgi_fail "Initrd not found: ${distro_mount}/${initrd_rel} for $host_type/$arch"
  fi

  hps_log debug "Preparing PXE Boot for ${os_id} non-interactive installation"
  hps_log debug "boot_kernel_line: $boot_kernel_line"
  hps_log info "Installer instruction sent. "


    # Last check - Abort if we are already installed
  if [ "$(host_registry "$mac" get STATE)" == "INSTALLED" ]
   then
    ipxe_reboot "Host already installed, aborting installation for $mac"
  fi

  _do_pxe_boot "$boot_kernel_line" "$boot_initrd_line"
}




_do_pxe_boot () {
  local kernel="$1"
  local initrd="$2"
  # Validate required parameters
  if [[ -z "$kernel" ]] || [[ -z "$initrd" ]]; then
   hps_log error "Both kernel and initrd parameters are required"
    return 1
  fi
  hps_log info "Sending iPXE boot kernel and initrd"
  hps_log debug "kernel: $kernel"
  hps_log debug "initrd: $initrd"

  ipxe_header
  IPXE_BOOT_INSTALL=$(cat <<EOF
# created at $(date)
# Required to prevent corrupt initrd
imgfree

kernel $kernel
initrd $initrd
sleep 1
boot

EOF
  )
  # a failed download or boot restarts the machine (ipxe_boot_guard, nixos-boot-functions.sh)
  ipxe_boot_guard "${IPXE_BOOT_INSTALL}"
  hps_log debug "Files sent"
}


ipxe_host_audit_include () {

# No header sent as this is an include to be used inside other functions

hps_log debug "Loading iPXE  audit"

cat <<EOF
# System audit with validation
isset \${manufacturer} && set mfg \${manufacturer:uristring} || set mfg UNKNOWN
isset \${product} && set prod \${product:uristring} || set prod UNKNOWN  
isset \${serial} && set ser \${serial:uristring} || set ser NONE
isset \${memsize} && set mem \${memsize} || set mem 0
isset \${buildarch} && set buildarch \${buildarch} || set buildarch UNKNOWN
isset \${platform} && set plat \${platform} || set plat UNKNOWN

set audit_data mfg=\${mfg}|prod=\${prod}|ser=\${ser}|mem=\${mem}|buildarch=\${buildarch}|plat=\${plat}
imgfetch --name audit ${CGI_URL}?cmd=host_audit&prefix=host&data=\${audit_data:uristring} || echo Audit failed

set net_data ip=\${net0/ip}|gw=\${net0/gateway}|dns=\${net0/dns}|dhcp=\${net0/dhcp-server}
imgfetch --name netinfo ${CGI_URL}?cmd=host_audit&prefix=net&data=\${net_data:uristring} || echo Network failed


# SMBIOS data - check if valid before sending
#isset \${smbios/bios-vendor} && iseq \${smbios/bios-vendor} \${smbios/bios-vendor} && set bios_v \${smbios/bios-vendor:uristring} || set bios_v NOTFOUND
#isset \${smbios/bios-version} && iseq \${smbios/bios-version} \${smbios/bios-version} && set bios_ver \${smbios/bios-version:uristring} || set bios_ver NOTFOUND
#isset \${smbios/baseboard-manufacturer} && iseq \${smbios/baseboard-manufacturer} \${smbios/baseboard-manufacturer} && set board_mfg \${smbios/baseboard-manufacturer:uristring} || set board_mfg NOTFOUND

set smbios_data bios_vendor=\${bios_v}|bios_ver=\${bios_ver}|board_mfg=\${board_mfg}
imgfetch --name smbios ${CGI_URL}?cmd=host_audit&prefix=smbios&data=\${smbios_data:uristring} || echo SMBIOS failed

set audit_data mfg=\${manufacturer:uristring}|prod=\${product:uristring}|ser=\${serial:uristring}|mem=\${memsize}|buildarch=\${buildarch}|plat=\${platform}
imgfetch --name audit ${CGI_URL}?cmd=host_audit&prefix=audit&data=\${audit_data:uristring} || echo Audit failed

# Example 2: SMBIOS data
#set smbios_data bios_vendor=\${smbios/bios-vendor:uristring}|bios_ver=\${smbios/bios-version:uristring}|board_mfg=\${smbios/baseboard-manufacturer:uristring}
#imgfetch --name smbios ${CGI_URL}?cmd=host_audit&prefix=smbios&data=\${smbios_data:uristring} || echo SMBIOS failed

# Example 3: PCI devices
#pciscan
#set pci_data 0:1f.0=\${pci/0:1f.0/vendor}.\${pci/0:1f.0/device}|0:00.0=\${pci/0:00.0/vendor}.\${pci/0:00.0/device}
#imgfetch --name pci ${CGI_URL}?cmd=host_audit&prefix=pci&data=\${pci_data:uristring} || echo PCI failed

EOF
}



ipxe_show_info() {
  ipxe_header
  
  # Get active cluster once (if function needs it)
  local cluster
  cluster=$(hps_get_config active_cluster) || {
    hps_log error "No active cluster configured"
    return 1
  }

  local category="$1"
  case "$category" in
  
    show_ipxe)
      cat <<'EOF'
menu iPXE host data
item --gap MAC: ${mac}
item --gap IP: ${net0/ip}
item --gap Hostname: ${hostname}
item --gap Platform: ${platform} (${buildarch})
item --gap UUID: ${uuid}
item --gap Serial: \${serial}
item --gap Product: \${product}
item --gap
item init_menu    < Back to initialisation menu
item --gap
#item show_ipxe     > Show iPXE host data
item show_cluster > Show cluster configuration
item show_host    > Show host configuration
item show_paths   > Show HPS paths

choose selection && goto HANDLE_MENU

:HANDLE_MENU
chain --replace ${CGI_URL}?cmd=process_menu_item&menu_item=${selection}
EOF
      ;;

    show_cluster)
      echo "menu Cluster Configuration"
      # List all keys and their values
      if cluster_registry list >/dev/null 2>&1; then
        while IFS= read -r key; do
          local value
          value=$(cluster_registry "$cluster" get "$key" 2>/dev/null)
          echo "item --gap ${key}: ${value}"
        done < <(cluster_registry list | sort)
      else
        echo "item --gap [x] Cluster config not accessible"
      fi

      cat <<'EOF'

item --gap
item init_menu     < Back to initialisation menu
item --gap
item show_ipxe     > Show iPXE host data
#item show_cluster  > Show cluster configuration
item show_host     > Show host configuration
item show_paths    > Show HPS paths

choose selection && goto HANDLE_MENU

:HANDLE_MENU
chain --replace ${CGI_URL}?cmd=process_menu_item&menu_item=${selection}
EOF
      ;;

    show_host)
      echo "menu Host Configuration"
      if [[ ! -f "${HPS_CONFIG}" ]]
       then
        echo "item --gap [x] Host config not found: ${HPS_CONFIG}"
      else
        while IFS='=' read -r k v; do
          [[ "$k" =~ ^#.*$ || -z "$k" ]] && continue
          v="${v%\"}"; v="${v#\"}"
          echo "item --gap ${k}: ${v}"
        done < "${HPS_CONFIG}"
      fi

      cat <<'EOF'

item --gap
item init_menu     < Back to initialisation menu
item --gap
item show_ipxe     > Show iPXE host data
item show_cluster  > Show cluster configuration
#item show_host     > Show host configuration
item show_paths    > Show HPS paths

choose selection && goto HANDLE_MENU

:HANDLE_MENU
chain --replace ${CGI_URL}?cmd=process_menu_item&menu_item=${selection}
EOF
      ;;

    show_paths)
      echo "menu HPS Paths"

      if [[ ! -f "${HPS_CONFIG}" ]]; then
        echo "item --gap [x]  hps.conf not found: ${HPS_CONFIG}"
      else
        grep -E '^export ' "${HPS_CONFIG}" | while read -r line; do
          varname=$(echo "$line" | cut -d= -f1 | awk '{print $2}')
          value=$(echo "$line" | cut -d= -f2- | sed -e 's/^"//' -e 's/"$//')
          echo "item --gap ${varname}: ${value}"
        done
      fi

      cat <<'EOF'

item --gap
item init_menu     < Back to initialisation menu
item --gap
item show_ipxe     > Show iPXE host data
item show_cluster  > Show cluster configuration
item show_host     > Show host configuration
#item show_paths    > Show HPS paths

choose selection && goto HANDLE_MENU

:HANDLE_MENU
chain --replace ${CGI_URL}?cmd=process_menu_item&menu_item=${selection}
EOF
      ;;

    *)
      echo "echo Unknown item: $category"
      echo "sleep 3"
      echo "chain ${CGI_URL}?cmd=process_menu_item&menu_item=init_menu"
      ;;
  esac
}



