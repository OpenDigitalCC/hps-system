# shellcheck shell=bash

# _rsyslog_forward_valid <ipv4> <prefix>: a forward target and host prefix
# (ips_syslog_forward, the generator below): an IPv4 address that is not
# loopback, and 1-32 of a-z 0-9 - starting with a letter or digit.
_rsyslog_forward_valid() {
  local ip="$1" prefix="$2" o
  [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  for o in "${BASH_REMATCH[@]:1}"; do
    ((10#$o <= 255)) || return 1
  done
  case "$ip" in
    127.* | 0.0.0.0 | 255.255.255.255) return 1 ;;
  esac
  [[ "$prefix" =~ ^[a-z0-9][a-z0-9-]{0,31}$ ]]
}

# _rsyslog_forward_block: the optional forward of everything to a collector,
# from the cluster keys syslog_forward_host and syslog_forward_prefix (set by
# the operator action ips-syslog-forward; docs/OPERATOR.md). Prints nothing
# when they are unset; logs and prints nothing when they are not valid. Host
# names go upstream as <prefix>.<hostname>, so one collector can hold several
# clusters (the format lab/syslog-lab.pl --upstream used).
_rsyslog_forward_block() {
  local cluster ip prefix
  cluster=$(hps_get_config active_cluster 2> /dev/null) || return 0
  [[ -n "$cluster" ]] || return 0
  ip=$(cluster_registry "$cluster" get syslog_forward_host 2> /dev/null) || ip=""
  prefix=$(cluster_registry "$cluster" get syslog_forward_prefix 2> /dev/null) || prefix=""
  ip="${ip//\"/}"
  prefix="${prefix//\"/}"
  [[ -n "$ip" ]] || return 0
  if ! _rsyslog_forward_valid "$ip" "$prefix"; then
    hps_log warn "create_config_rsyslog: syslog_forward_host '${ip}' / syslog_forward_prefix '${prefix}' not valid; not forwarding"
    return 0
  fi
  printf '## # Forward everything to a collector (operator action ips-syslog-forward)\n'
  printf 'template(name="HPSForward" type="string" string="<%%PRI%%>%%TIMESTAMP:::date-rfc3339%% %s.%%HOSTNAME%% %%syslogtag:1:32%%%%msg:::sp-if-no-1st-sp%%%%msg%%\\n")\n' "$prefix"
  printf '*.* action(type="omfwd" target="%s" port="514" protocol="tcp" template="HPSForward" action.resumeRetryCount="-1" queue.type="LinkedList" queue.size="10000")\n' "$ip"
}

# _rsyslog_cidr_regex <a.b.c.d/p>: a regular expression (the text between ^( and )$) that
# matches the dotted text of every IPv4 address inside the network, for $fromhost-ip. rsyslog
# has no network-membership test, so the network becomes octets: the whole octets of the
# prefix are written out, the one octet a prefix cuts is the list of its values, the rest is
# any octet. The prefix is 8 to 32 (a broader network would not tell a sender from another).
# The backslash is doubled, as inside a double-quoted rsyslog string.
_rsyslog_cidr_regex() {
  local cidr="$1" o p n rem i size lo hi v part re="" sep='\\.'
  [[ "$cidr" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})/([0-9]{1,2})$ ]] || return 1
  local -a oct=("${BASH_REMATCH[@]:1:4}")
  p=$((10#${BASH_REMATCH[5]}))
  for i in 0 1 2 3; do
    oct[i]=$((10#${oct[i]}))
    ((oct[i] <= 255)) || return 1
  done
  ((p >= 8 && p <= 32)) || return 1
  n=$((p / 8))
  rem=$((p % 8))
  for ((i = 0; i < 4; i++)); do
    if ((i < n)); then
      part="${oct[i]}"
    elif ((i == n && rem > 0)); then
      size=$((1 << (8 - rem)))
      lo=$((oct[i] & ~(size - 1) & 255))
      hi=$((lo + size - 1))
      part=""
      for ((v = lo; v <= hi; v++)); do
        part+="${part:+|}$v"
      done
      part="($part)"
    else
      part='[0-9]{1,3}'
    fi
    re+="${re:+$sep}$part"
  done
  printf '%s' "$re"
}

# _rsyslog_node_networks: the networks this cluster's own machines send syslog from, one
# a.b.c.d/p per line: the provisioning network (network_cidr), the storage networks
# (network_storage_vlanN_subnet) and a network_layout network of purpose provisioning. What the
# generated file can know is the layout of the networks; the hosts in them change as nodes pair,
# and the file is made once (docs/LOGGING.md "Whose lines"). The workload and transit networks
# are not listed: no node sends its syslog to the boot server from them.
_rsyslog_node_networks() {
  local cluster cidr count base i layout
  cluster=$(hps_get_config active_cluster 2> /dev/null) || return 0
  [[ -n "$cluster" ]] || return 0
  cidr=$(cluster_registry "$cluster" get network_cidr 2> /dev/null) || cidr=""
  cidr="${cidr//\"/}"
  [[ -n "$cidr" ]] && printf '%s\n' "$cidr"
  count=$(cluster_registry "$cluster" get network_storage_count 2> /dev/null) || count=0
  base=$(cluster_registry "$cluster" get network_storage_base_vlan 2> /dev/null) || base=""
  count="${count//\"/}"
  base="${base//\"/}"
  if [[ "$count" =~ ^[0-9]+$ && "$base" =~ ^[0-9]+$ ]]; then
    for ((i = 0; i < count && i < 10; i++)); do
      cidr=$(cluster_registry "$cluster" get "network_storage_vlan$((base + i))_subnet" 2> /dev/null) || cidr=""
      cidr="${cidr//\"/}"
      [[ -n "$cidr" ]] && printf '%s\n' "$cidr"
    done
  fi
  layout=$(cluster_registry "$cluster" get network_layout 2> /dev/null) || layout=""
  if [[ -n "$layout" ]]; then
    printf '%s' "$layout" | perl -MJSON::PP -e '
      my $t = do { local $/; <STDIN> }; $t =~ s/\A"|"\z//g;
      my $d = eval { JSON::PP->new->decode($t) } or exit 0;
      ref $d eq "HASH" or exit 0;
      for my $n (sort keys %$d) {
        my $x = $d->{$n};
        print "$x->{cidr}\n" if ref $x eq "HASH" && ($x->{purpose} // "") eq "provisioning" && defined $x->{cidr} && !ref $x->{cidr};
      }' 2> /dev/null || true
  fi
  return 0
}

# _rsyslog_sender_condition: the rsyslog condition "the sender is in a network the cluster's
# nodes live in", or nothing when the networks cannot be read (then the view rule is the host
# name form alone, as it was, and one warning says so).
_rsyslog_sender_condition() {
  local cidr re alt="" nets=0
  while IFS= read -r cidr; do
    [[ -n "$cidr" ]] || continue
    if re=$(_rsyslog_cidr_regex "$cidr"); then
      alt+="${alt:+|}${re}"
      nets=$((nets + 1))
    else
      hps_log warn "create_config_rsyslog: network '${cidr}' not usable for the views' sender test (a prefix of 8 to 32 is needed); left out"
    fi
  done < <(_rsyslog_node_networks)
  if ((nets == 0)); then
    hps_log warn "create_config_rsyslog: no node network could be read; the views take a line by its host name alone"
    return 0
  fi
  # rsyslog refuses a bare $ inside a double-quoted string: the end anchor is written \$
  printf 're_match($fromhost-ip, "^(%s)\\$")' "$alt"
}

# _rsyslog_own_condition: the rsyslog condition for "this line belongs to this cluster",
# which gates audit.log, metrics.log and events.log (docs/LOGGING.md "Whose lines"). A line is
# this cluster's when it comes from this IPS itself (the loopback sender), or when BOTH hold:
#   the sender address lies in a network the cluster's nodes live in (_rsyslog_sender_condition), and
#   the host name in the line is as this cluster names its hosts: a single label, or
#   <label>.<the cluster's network_dns_domain> (docs/NAMING.md).
# A line forwarded here by the IPS of another cluster (the lab's arrangement, ips-syslog-forward)
# carries <prefix>.<hostname> as its host name (_rsyslog_forward_block), so it fails the second
# test, and the nested IPS's address is not the test (it is on the nodes' network). A tenant's
# forwarder is filed before the views (_rsyslog_tenant_block). Lines that do not match still go
# to the day files, which hold everything received.
_rsyslog_own_condition() {
  local cluster domain="" re sender
  cluster=$(hps_get_config active_cluster 2> /dev/null) || cluster=""
  if [[ -n "$cluster" ]]; then
    domain=$(cluster_registry "$cluster" get network_dns_domain 2> /dev/null) || domain=""
  fi
  domain="${domain//\"/}"
  domain="${domain,,}"
  [[ "$domain" =~ ^[a-z0-9][a-z0-9.-]*$ ]] || domain=""
  re='^[a-z0-9_-]+'
  if [[ -n "$domain" ]]; then
    re+="(\\\\.${domain//./\\\\.})?"
  fi
  # rsyslog refuses a bare $ inside a double-quoted string: the end anchor is written \$
  re+='\$'
  sender=$(_rsyslog_sender_condition)
  if [[ -n "$sender" ]]; then
    printf '($fromhost-ip == "127.0.0.1" or (%s and re_match($hostname, "%s")))' "$sender" "$re"
  else
    printf '($fromhost-ip == "127.0.0.1" or re_match($hostname, "%s"))' "$re"
  fi
}

# _rsyslog_tenant_forwarders: "<ip> <tenant>" per line from the cluster key syslog_tenant_forwarders
# (docs/LOGGING.md "A tenant's forwarded lines"). The key is checked as HPS::ClusterConfig checks it;
# a value that is not valid logs one warning and gives none.
_rsyslog_tenant_forwarders() {
  local cluster raw e ip t seen=" " out="" count=0
  cluster=$(hps_get_config active_cluster 2> /dev/null) || return 0
  [[ -n "$cluster" ]] || return 0
  raw=$(cluster_registry "$cluster" get syslog_tenant_forwarders 2> /dev/null) || raw=""
  raw="${raw//\"/}"
  raw="${raw//,/ }"
  [[ -n "${raw//[[:space:]]/}" ]] || return 0
  for e in $raw; do
    ip="${e%%=*}"
    t="${e#*=}"
    count=$((count + 1))
    if [[ "$e" != *=* || "$t" == *=* ]] || ! _rsyslog_forward_valid "$ip" "$t" || [[ "$seen" == *" $ip "* ]] || ((count > 16)); then
      hps_log warn "create_config_rsyslog: syslog_tenant_forwarders entry '${e}' not valid; no tenant forwarder is set up"
      return 0
    fi
    seen+="$ip "
    out+="$ip $t"$'\n'
  done
  printf '%s' "$out"
}

# _rsyslog_tenant_block <log dir>: one rule for each tenant forwarder, written before the views and
# stopping its message, so a forwarder's line is in tenant/<tenant>/<host>/<date>.log and nowhere
# else: not the views, not the per-address day file. The host name is text from the line; it names
# a directory, so it is used only when it is plain: lower case, 1 to 63 of a-z 0-9 _ . -, not
# starting with a dot or a dash (so no "..", no slash, no option-like name). Anything else is
# filed under "unsafe". The tenant name is from the key, checked above.
_rsyslog_tenant_block() {
  local dir="$1" ip t pairs tenants=" "
  pairs=$(_rsyslog_tenant_forwarders)
  [[ -n "$pairs" ]] || return 0
  printf '## # Tenant forwarders (cluster key syslog_tenant_forwarders): a tenant'"'"'s lines are filed under\n'
  printf '## # tenant/<tenant>/<host>/<date>.log, never in the views and never in the forwarder'"'"'s own day file\n'
  while read -r ip t; do
    [[ -n "$ip" ]] || continue
    if [[ "$tenants" != *" $t "* ]]; then
      tenants+="$t "
      printf 'template(name="HPSTenantFile_%s" type="string" string="%s/tenant/%s/%%$.tenanthost%%/%%$YEAR%%-%%$MONTH%%-%%$DAY%%.log")\n' "${t//-/_}" "$dir" "$t"
    fi
  done <<< "$pairs"
  while read -r ip t; do
    [[ -n "$ip" ]] || continue
    printf 'if ($fromhost-ip == "%s") then {\n' "$ip"
    printf '  set $.tenanthost = re_extract(tolower($hostname), "^[a-z0-9_][a-z0-9_.-]{0,62}\\$", 0, 0, "unsafe");\n'
    printf '  action(type="omfile" dynaFile="HPSTenantFile_%s" template="HPSLogFormat")\n  stop\n}\n' "${t//-/_}"
  done <<< "$pairs"
}

# The programs whose lines are the audit trail (docs/LOGGING.md): every
# ctrl-exec call and every operator call. They go to audit.log, from any
# sender, and are not filed in the per-host or per-service day files.
RSYSLOG_AUDIT_PROGRAMS=(ctrl-exec-api ctrl-exec-agent ctrl-exec-executor ctrl-exec-dispatcher hps-auth-hook ips-admin)

# Lines that cannot carry a marker yet (docs/LOGGING.md "Derived lines"):
# "<name>|<rsyslog condition>|<priority>|<kind>|<state>". rsyslog writes each
# match to events.log as an event line of that priority, kind and state, subject
# "-" and the original text after it. The first match wins. A tool that grows
# its own marker leaves this table: its line then carries HPS-EVENT already and
# is never derived.
RSYSLOG_DERIVED_EVENTS=(
  'ipxe-init|$msg contains "iPXE Initialisation requested"|info|boot|requested'
  'boot|$msg contains "NixOS network boot:" or $msg contains "held: booting audit image"|info|boot|started'
  'init|$msg contains "host_init_result stored"|info|boot|done'
  'up|$msg contains "Reached target Multi-User System"|info|node|up'
  'off|$msg contains "reboot: Power down" or $msg contains "Reached target System Power Off"|info|node|off'
  'down|$msg contains "Stopping HPS: stop guests"|info|node|down'
  'held|$msg contains " is HELD " or ($programname startswith "console-" and $msg contains "held for onboarding")|notice|pairing|held'
  'bmc|$msg contains "hps-bmc: action=" and not ($msg contains "action=status") and not ($msg contains "action=sensors") and not ($msg contains "action=storage")|notice|power|done'
  'node-fault|$msg contains "hps-node:" and $msg contains "FAULT"|warning|node|error'
  'node|$msg contains "hps-node:"|notice|node|done'
  'storage|$msg contains "hps-storage:" and $msg contains " exit "|notice|storage|done'
  'ips-check|$programname == "hps-ips-check" and ($msg contains "FAIL " or $msg contains "summary:")|warning|service|failed'
  'error|$syslogseverity <= 3 and not ($msg contains "hps-monitor: ") and ($programname startswith "hps" or $programname startswith "ctrl-exec" or $programname == ["dnsmasq", "dnsmasq-dhcp", "dnsmasq-tftp", "lighttpd", "chronyd", "supervisord", "rsyslogd"])|warning|log|error'
  'error-other|$syslogseverity <= 3 and not ($msg contains "hps-monitor: ")|info|log|error'
)

# _rsyslog_log_views_block <log dir>: the three views beside the day tree:
#   audit.log    the audit programs (routing, in the block below, stops them)
#   metrics.log  hps-monitor's per-check and tick lines, "<rfc3339> metric <host> <tag> <msg>"
#   events.log   a marker line (HPS-EVENT / HPS-ALERT) of a local program, or else
#                the first matching derived line
# Written before the routing rules, which stop each message.
_rsyslog_log_views_block() {
  local dir="$1" row name cond pri kind state progs="" p own
  own=$(_rsyslog_own_condition)
  for p in "${RSYSLOG_AUDIT_PROGRAMS[@]}"; do
    progs+="${progs:+, }\"$p\""
  done
  printf '## # Whose lines: the three views take this cluster'"'"'s lines only (this IPS and its hosts).\n'
  printf '## # A line forwarded from another cluster falls through to the day files below.\n'
  printf '## # Audit: the ctrl-exec and operator-call records, in audit.log only\n'
  printf 'template(name="HPSAuditFormat" type="string" string="%%timegenerated:::date-rfc3339%% %%fromhost-ip%% [%%HOSTNAME%%] %%syslogtag%% %%msg%%\\n")\n'
  printf 'if (%s) then {\n' "$own"
  printf 'if ($programname == [%s]) then {\n' "$progs"
  # The boot server's own refusals are also copied to ips/hps-auth-hook/<date>.log, which
  # hps-issue-watch follows for the repeated-refusal alert (HPS::RefusalWatch).
  printf '  if ($programname == "hps-auth-hook" and $fromhost-ip == "127.0.0.1" and $msg contains "DENY ") then {\n'
  printf '    action(type="omfile" dynaFile="IPSServiceLogFile" template="HPSLogFormat")\n  }\n'
  printf '  action(type="omfile" file="%s/audit.log" template="HPSAuditFormat")\n' "$dir"
  printf '  stop\n}\n}\n\n'
  printf '## # Metrics: hps-monitor results, in the form hps-metrics reads\n'
  printf 'template(name="HPSMetricFormat" type="string" string="%%timegenerated:::date-rfc3339%% metric %%hostname%% %%syslogtag%%%%msg:::sp-if-no-1st-sp%%%%msg%%\\n")\n'
  printf 'if (%s) then {\n' "$own"
  printf 'if ($msg contains "hps-monitor: host=" or $msg contains "hps-monitor: tick ") then {\n'
  printf '  action(type="omfile" file="%s/metrics.log" template="HPSMetricFormat")\n}\n}\n\n' "$dir"
  printf '## # Events: marker lines of the IPS'"'"'s own programs, and the derived lines\n'
  printf 'template(name="HPSEventFormat" type="string" string="%%timegenerated:::date-rfc3339%% %%hostname%%%%msg:::sp-if-no-1st-sp%%%%msg%%\\n")\n'
  for row in "${RSYSLOG_DERIVED_EVENTS[@]}"; do
    IFS='|' read -r name cond pri kind state <<< "$row"
    local marker=HPS-EVENT
    [[ "$pri" == warning || "$pri" == urgent ]] && marker=HPS-ALERT
    printf 'template(name="HPSDerived_%s" type="string" string="%%timegenerated:::date-rfc3339%% %%hostname%% %s pri=%s kind=%s subject=- state=%s %%syslogtag%%%%msg:::sp-if-no-1st-sp%%%%msg%%\\n")\n' \
      "${name//-/_}" "$marker" "$pri" "$kind" "$state"
  done
  printf 'if (%s) then {\n' "$own"
  printf 'if ($fromhost-ip == "127.0.0.1" and ($msg contains "HPS-EVENT pri=" or $msg contains "HPS-ALERT pri=")) then {\n'
  printf '  action(type="omfile" file="%s/events.log" template="HPSEventFormat")\n}' "$dir"
  for row in "${RSYSLOG_DERIVED_EVENTS[@]}"; do
    IFS='|' read -r name cond pri kind state <<< "$row"
    printf ' else if (%s) then {\n  action(type="omfile" file="%s/events.log" template="HPSDerived_%s")\n}' "$cond" "$dir" "${name//-/_}"
  done
  printf '\n}\n'
}

create_config_rsyslog () {

local RSYSLOG_CONF
RSYSLOG_CONF="$(get_path_cluster_services_dir)/rsyslog.conf"

local RSYSLOG_LOG_DIR
RSYSLOG_LOG_DIR=$(hps_get_config log) || {
  hps_log error "Cannot determine log directory"
  return 1
}


mkdir -p ${RSYSLOG_LOG_DIR}

# The network listeners (UDP and TCP 514) bind to the cluster's boot server address, network_dhcp_ip, as lighttpd does
# (create_config_lighttpd). The container is host-networked, so a wildcard listener is a listener on every address of the
# host. Nodes send to that address (hps.ips= on the kernel line, else their default gateway: hps-log-target.sh, the Alpine
# adapter). On the docker-run lab boot server the address is the container's own. Local services log through /dev/log
# (imuxsock). With no usable address the listener falls back to loopback only (never a wildcard) and an error is logged:
# the IPS keeps its own logging, and no node's lines are taken until the address is set.
local RSYSLOG_CLUSTER RSYSLOG_LISTEN_IP=""
RSYSLOG_CLUSTER=$(hps_get_config active_cluster 2>/dev/null) || RSYSLOG_CLUSTER=""
if [[ -n "$RSYSLOG_CLUSTER" ]]; then
  RSYSLOG_LISTEN_IP=$(cluster_registry "$RSYSLOG_CLUSTER" get network_dhcp_ip 2>/dev/null) || RSYSLOG_LISTEN_IP=""
  RSYSLOG_LISTEN_IP=${RSYSLOG_LISTEN_IP//\"/}
fi
if [[ ! "$RSYSLOG_LISTEN_IP" =~ ^(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])(\.(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])){3}$ ]]; then
  hps_log error "create_config_rsyslog: network_dhcp_ip is not set in the cluster registry or is not an IPv4 address ('${RSYSLOG_LISTEN_IP}'): the syslog listeners are on 127.0.0.1 only"
  RSYSLOG_LISTEN_IP="127.0.0.1"
fi

hps_log info "Configuring rsyslog (listening on ${RSYSLOG_LISTEN_IP}:514)"

# Before the routing rules, which stop each message.
local FORWARD_BLOCK
FORWARD_BLOCK=$(_rsyslog_forward_block)
local TENANT_BLOCK
TENANT_BLOCK=$(_rsyslog_tenant_block "${RSYSLOG_LOG_DIR}")
local VIEWS_BLOCK
VIEWS_BLOCK=$(_rsyslog_log_views_block "${RSYSLOG_LOG_DIR}")
if [[ -n "$FORWARD_BLOCK" ]]; then
  hps_log info "rsyslog: forwarding everything ($(printf '%s' "$FORWARD_BLOCK" | grep -o 'target="[^"]*"'))"
fi

cat > "${RSYSLOG_CONF}" <<EOF

#===============================================================================
# rsyslog.conf - Basic configuration for HPS centralized logging
#===============================================================================
# Global directives (maxMessageSize: hps-monitor sends one record per result; a vms line of a big host is over the 8k default)
global(
  workDirectory="${RSYSLOG_LOG_DIR}"
  maxMessageSize="64k"
)

# Set default file permissions (a+r)
\$FileCreateMode 0644
\$DirCreateMode 0755

# Load required modules
module(load="imudp")    # UDP syslog reception
module(load="imtcp")    # TCP syslog reception
module(load="imuxsock" SysSock.Name="/dev/log") # Local system logging (services, hps_log)
# imklog is not loaded: a container has no kernel log of its own

# Provide UDP and TCP syslog reception on the boot server address only (the container shares the host's network)
input(type="imudp" port="514" address="${RSYSLOG_LISTEN_IP}")

input(type="imtcp" port="514" address="${RSYSLOG_LISTEN_IP}")


## # Template for log format

# Template for all log formatting - include both IP and hostname
template(name="HPSLogFormat" type="string"
  string="%TIMESTAMP% %fromhost-ip% [%HOSTNAME%] %syslogtag% %msg%\n"
)


## # Templates for file formats

# Template for local IPS logs
template(name="IPSLogFile" type="string"
  string="${RSYSLOG_LOG_DIR}/ips/%\$YEAR%-%\$MONTH%-%\$DAY%.log"
)

# Template for remote host logs
template(name="RemoteLogFile" type="string"
  string="${RSYSLOG_LOG_DIR}/%fromhost-ip%/%\$YEAR%-%\$MONTH%-%\$DAY%.log"
)

# One file per IPS service: ips/<programname>/<date>.log
template(name="IPSServiceLogFile" type="string"
  string="${RSYSLOG_LOG_DIR}/ips/%programname%/%\$YEAR%-%\$MONTH%-%\$DAY%.log"
)

${FORWARD_BLOCK}

${TENANT_BLOCK}

${VIEWS_BLOCK}


## # Log message routing

# Route local IPS service logs to one file per program. The program names are a
# fixed list (they become directory names); only local senders match, so a
# node cannot write into the service tree.
if (\$fromhost-ip == "127.0.0.1") and (\$programname == ["dnsmasq", "dnsmasq-dhcp", "dnsmasq-tftp", "lighttpd", "chronyd", "supervisord", "hps", "hps-jobs", "hps-monitor", "hps-issue-watch", "hps-log-rotate", "hps-ctrl-exec-maintain", "hps-dhcp-guard", "hps-state-sync", "hps-ips-warm"]) then {
  *.* action(type="omfile" dynaFile="IPSServiceLogFile" template="HPSLogFormat")
  stop
}

# Route all other local logs to ips/<date>.log with the same format
if \$fromhost-ip == "127.0.0.1" then {
  *.* action(type="omfile" dynaFile="IPSLogFile" template="HPSLogFormat")
  stop
}

# Route all remote logs to from-ip/* with the same format
if \$fromhost-ip != "127.0.0.1" then {
  *.* action(type="omfile" dynaFile="RemoteLogFile" template="HPSLogFormat")
  stop
}

EOF
  hps_log info "[OK] rsyslog config generated at: ${RSYSLOG_CONF}"

}


