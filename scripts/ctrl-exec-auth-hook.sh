#!/bin/bash
# ctrl-exec-auth-hook.sh - HPS authorisation hook for ctrl-exec-api on the IPS.
#
# Installed by ce_api_bring_up as $CTRL_EXEC_DISPATCHER_CONF_DIR/auth-hook-hps
# and named by `auth_hook =` in ctrl-exec.conf. Called by ctrl-exec-api, and by
# ced (the dispatcher CLI), before every request with the context in ENVEXEC_*
# variables (see ctrl-exec's auth-hook.example).
#
#   Since ctrl-exec 0.14.7 the dispatcher tells the hook who is asking:
#   ENVEXEC_CALLER (cli = ced, api = a request the API serves) and
#   ENVEXEC_LISTENER (for an API caller unix, tcp or tls; empty for ced). Both
#   are set by ctrl-exec's code path, never from the request. Policy on the IPS:
#
#   1. a caller on the API's unix socket (ENVEXEC_SOURCE_IP "unix:..."): only
#      root may act (ENVEXEC_PEER_UID 0; the root job runner hps-jobs and
#      hps-run.sh). The web user (www-data) never reaches the socket at all
#      (api_socket_group = ctrl-exec); this is the second line;
#   2. ced (ENVEXEC_CALLER=cli), which only a holder of dispatcher.key (root,
#      ctrl-exec) can run: allowed;
#   3. an API caller on the TLS listener (ENVEXEC_CALLER=api,
#      ENVEXEC_LISTENER=tls): the API listens on TCP only when the cluster
#      key operator_api_listen is set (TLS, one address of the IPS;
#      ce_operator_api_configure). An operator call must arrive on tls; an API
#      caller on any other listener (plain tcp) is denied. Such a caller
#      must present an operator credential (the request token) that
#      hps-operator issued and has not revoked: its SHA-256 is in hps-operators beside this hook. An operator
#      may then
#        - pass the API's pre-route check (action api),
#        - ping the IPS's own agent,
#        - run an ips-admin script on the IPS's own agent,
#      where the agent name and the script names come from hps-operator.conf
#      beside this hook (ce_ips_agent_write_config). Never a node agent, never
#      another script, never two hosts, never a stored result (status). Every
#      operator run is logged: who, from where, the script and its arguments
#      (never the input: ctrl-exec gives hooks only its field names);
#      A credential bound to a tenant (a third field in hps-operators, see
#      HPS::Operator) is narrower: it may pass the pre-route check, ping the
#      IPS's agent, and run exactly two scripts, hps-tenant and hps-tenant-define
#      (the second takes the definition as the run's input), on the IPS's own
#      agent, and only when the first argument is exactly the credential's tenant
#      (ENVEXEC_ARGS_JSON decoded as JSON, never matched as text; it must be a
#      non-empty flat array of strings). Everything else a tenant credential
#      asks for is denied with code 3 and a DENY line naming operator and tenant;
#      whatever is unreadable or malformed on that path is denied too. The
#      script hps-tenant then authorises each workload by its own tenant label
#      (docs/TENANTS.md). A two-field line is a full operator as before, and may
#      run both scripts for any tenant;
#   4. everything else is denied and logged.
#
# The caller name (ctrl-exec 0.14.9 and later): on an allow for an operator (a full or a
# tenant credential) the hook prints exactly one line on stdout, "caller=<operator name>"
# (the name in hps-operators, which is 1 to 32 of a-z 0-9 -; ctrl-exec accepts 1 to 64 of
# A-Z a-z 0-9 . _ @ -), and ctrl-exec gives it to the script as ENVEXEC_CALLER_NAME so the
# tools can record who asked. Nothing else is ever written to stdout, and nothing at all
# on a deny. The unix socket (root: hps-jobs, hps-run.sh) and ced name no caller: neither
# is a person with an operator credential, and a tool then records who it did before
# (SUDO_USER, USER). The name is a record, never an authorisation (HPS::Event::caller_name).
# ctrl-exec before 0.14.9 ignores the hook's standard output, so the line is harmless there.
#
# An older dispatcher sets neither variable (ENVEXEC_CALLER absent). The hook
# then fails closed for operators: no TCP caller is ever treated as an operator,
# so remote operator access does not work (ce_api_bring_up keeps the operator API
# off for ctrl-exec < 0.14.7). HPS's own callers keep working: the unix socket
# (root) as above, and ced, recognised as before by its parent process, which
# is not the API's request handler (the only use left of /proc, for this case).
#
# Exit 0 = authorised; 1 denied, 2 bad credentials, 3 insufficient privilege
# (ctrl-exec's codes). Fail closed.
set -u
action="${ENVEXEC_ACTION:-}"
script="${ENVEXEC_SCRIPT:-}"
hosts="${ENVEXEC_HOSTS:-}"
src="${ENVEXEC_SOURCE_IP:-}"
uid="${ENVEXEC_PEER_UID:-}"
token="${ENVEXEC_TOKEN:-}"
user="${ENVEXEC_USERNAME:-}"
caller="${ENVEXEC_CALLER:-}"
listener="${ENVEXEC_LISTENER:-}"
args_json="${ENVEXEC_ARGS_JSON:-[]}"

HOOK_DIR="${0%/*}"
OPERATORS="${HOOK_DIR}/hps-operators"
OPCONF="${HOOK_DIR}/hps-operator.conf"

# The username is the caller's own claim: shown, never trusted.
user="${user//[^A-Za-z0-9_.@-]/?}"

deny() {
  logger -t hps-auth-hook -p auth.warning "DENY action=${action} script=${script} hosts=${hosts} source=${src} peer_uid=${uid:-none}${2:+ $2}: $3"
  exit "$1"
}

# parent_is_api: the process that ran this hook is ctrl-exec-api. Used only when
# the dispatcher is older than 0.14.7 and sets no ENVEXEC_CALLER.
parent_is_api() {
  local cmdline=""
  if [[ -r "/proc/${PPID}/cmdline" ]]; then
    cmdline=$(tr '\0' ' ' < "/proc/${PPID}/cmdline" 2> /dev/null) || cmdline=""
  fi
  [[ -z "$cmdline" || "$cmdline" == *ctrl-exec-api* ]]
}

# allow_operator <name>: the one allow of an operator call. Prints the caller line (the
# name was matched against ^[a-z][a-z0-9-]{0,31}$ before; checked again here, so
# a bad value prints nothing) as the last act, then exits 0.
allow_operator() {
  if [[ "$1" =~ ^[a-z][a-z0-9-]{0,31}$ ]]; then
    printf 'caller=%s\n' "$1"
  fi
  exit 0
}

# conf_value <key>: one "key = value" line of hps-operator.conf.
conf_value() {
  awk -v k="$1" -F '=' '
    $0 ~ "^[[:space:]]*" k "[[:space:]]*=" { sub(/^[^=]*=[[:space:]]*/, ""); sub(/[[:space:]]+$/, ""); print; exit }' "$OPCONF"
}

# tenant_args_ok <tenant>: ENVEXEC_ARGS_JSON is a JSON array of one or more
# strings, none of them a number, boolean, null, array or object, and the first
# is exactly <tenant> after decoding (so "acme" and a JSON-escaped spelling of
# it are the same value, and "acme-evil", " acme" and "acme\n" are not). Any
# failure, perl missing included, is false.
tenant_args_ok() {
  command -v perl > /dev/null 2>&1 || return 1
  [[ ${#args_json} -le 65536 ]] || return 1
  HOOK_ARGS_JSON="$args_json" HOOK_TENANT="$1" perl -e '
    use strict; use warnings; use JSON::PP;
    my ($j, $t) = @ENV{qw(HOOK_ARGS_JSON HOOK_TENANT)};
    exit 1 unless defined $j && length $j && defined $t && length $t;
    my $d = eval { JSON::PP->new->utf8->decode($j) };
    exit 1 unless ref $d eq "ARRAY" && @$d;
    my $enc = JSON::PP->new->allow_nonref;
    for my $v (@$d) {
      exit 1 if !defined $v || ref $v || $enc->encode($v) !~ /\A"/;
    }
    exit($d->[0] eq $t ? 0 : 1);
  ' > /dev/null 2>&1
}

operator_check() {
  [[ -r "$OPCONF" ]] || deny 1 "" "TCP caller, and no operator configuration (no IPS agent yet)"
  [[ -r "$OPERATORS" ]] || deny 2 "" "TCP caller, and no operator has been issued access"
  [[ "$token" =~ ^[A-Za-z0-9_-]{32,128}$ ]] || deny 2 "" "TCP caller presenting nothing an operator was issued"
  local hash line name tenant extra ips_agent scripts s ok=0 who
  hash=$(printf '%s' "$token" | sha256sum)
  hash="${hash%% *}"
  line=$(awk -v h="$hash" '$1 !~ /^#/ && $2 == h { print; exit }' "$OPERATORS")
  name="" tenant="" extra=""
  read -r name _ tenant extra <<< "$line" || true
  [[ "$name" =~ ^[a-z][a-z0-9-]{0,31}$ ]] || deny 2 "" "unknown or revoked operator"
  # The third field, when there is one, is the tenant. A line with a fourth
  # field, or a third that is not a tenant name, is malformed: denied, never
  # read as a full operator.
  [[ -z "$extra" ]] || deny 2 "operator=${name}" "malformed operators line (more than three fields)"
  if [[ -n "$tenant" && ! "$tenant" =~ ^[a-z][a-z0-9-]{0,31}$ ]]; then
    deny 2 "operator=${name}" "malformed tenant field in the operators line"
  fi
  who="operator=${name}"
  if [[ -n "$tenant" ]]; then
    who="operator=${name} tenant=${tenant}"
  fi
  ips_agent=$(conf_value ips_agent)
  scripts=$(conf_value scripts)
  [[ -n "$ips_agent" ]] || deny 1 "$who" "no IPS agent named in hps-operator.conf"
  case "$action" in
    api)
      allow_operator "$name" ;;
    ping)
      [[ "$hosts" == "$ips_agent" ]] || deny 3 "$who" "an operator reaches only ${ips_agent}"
      logger -t hps-auth-hook -p auth.info "OPERATOR ping ${who} source=${src} user=${user} hosts=${hosts}"
      allow_operator "$name" ;;
    run)
      [[ "$hosts" == "$ips_agent" ]] || deny 3 "$who" "an operator runs only on ${ips_agent}; nodes are driven through the IPS tools"
      for s in $scripts; do
        if [[ "$s" == "$script" ]]; then
          ok=1
        fi
      done
      [[ $ok -eq 1 ]] || deny 3 "$who" "${script} is not an ips-admin script"
      if [[ -n "$tenant" ]]; then
        # A tenant credential runs hps-tenant and hps-tenant-define for its own tenant, and nothing else.
        [[ "$script" == "hps-tenant" || "$script" == "hps-tenant-define" ]] ||
          deny 3 "$who" "a tenant operator runs only hps-tenant and hps-tenant-define, not ${script}"
        tenant_args_ok "$tenant" || deny 3 "$who" "a tenant operator runs ${script} with its own tenant as the first argument, and only strings"
      fi
      logger -t hps-auth-hook -p auth.notice "OPERATOR run ${who} source=${src} user=${user} agent=${hosts} script=${script} args=${args_json:0:1024}"
      allow_operator "$name" ;;
    *)
      deny 3 "$who" "action ${action} is not open to operators" ;;
  esac
}

case "$src" in
  unix:*)
    [[ "$uid" =~ ^[0-9]+$ ]] || deny 1 "" "no peer uid"
    [[ "$uid" -eq 0 ]] || deny 1 "" "peer uid is not root"
    logger -t hps-auth-hook -p auth.info "ALLOW action=${action} script=${script} hosts=${hosts} peer_uid=${uid}"
    exit 0 ;;
esac

case "$caller" in
  cli)
    # ced (the CLI), which only a holder of dispatcher.key (root, ctrl-exec)
    # can run.
    logger -t hps-auth-hook -p auth.info "ALLOW cli action=${action} script=${script} hosts=${hosts} source=${src}"
    exit 0 ;;
  api)
    # An operator call arrives on the TLS listener and nowhere else. (The unix
    # socket was handled above; a plain tcp listener is not offered.)
    [[ "$listener" == "tls" ]] || deny 1 "" "API caller on listener '${listener:-none}'; operator calls must arrive on tls"
    operator_check ;;
  "")
    # No ENVEXEC_CALLER: a dispatcher older than 0.14.7. Fail closed for
    # operators; keep ced working as before.
    if ! parent_is_api; then
      logger -t hps-auth-hook -p auth.info "ALLOW cli (no ENVEXEC_CALLER) action=${action} script=${script} hosts=${hosts} source=${src}"
      exit 0
    fi
    deny 1 "" "no ENVEXEC_CALLER (ctrl-exec older than 0.14.7): operator access refused" ;;
  *)
    deny 1 "" "unknown caller '${caller}'" ;;
esac
