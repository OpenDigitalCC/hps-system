# Define your functions below


# cgi_auto_fail
# -------------
# Fail helper that auto-selects the correct fail function based on client type.
#
# Detects client type with detect_client_type(), then calls:
#   - ipxe_cgi_fail <msg>   if client is ipxe
#   - cgi_fail <msg>        otherwise (cli, browser, unknown)
#
# Non-iPXE callers get an HTTP error status (default 500; pass a code and text
# as $2 $3 for another, e.g. 404 "Not Found") so `curl -f` fails. iPXE callers
# keep the iPXE-script failure body.
#
# Usage:
#   cgi_auto_fail "Missing required parameter"
#   cgi_auto_fail "Key not found" 404 "Not Found"
#   cgi_auto_fail "Key not found" 404 "Not Found" info   # expected absence: log at info
cgi_auto_fail() {
  local msg="${1:?Usage: cgi_auto_fail <message> [code text [level]]}"
  local code="${2:-}" text="${3:-}" level="${4:-}"
  local client_type
  client_type="$(detect_client_type)"

  case "$client_type" in
    ipxe)
      ipxe_cgi_fail "$msg"
      ;;
    cli|browser|script|unknown)
      cgi_fail "$msg" "$code" "$text" "$level"
      ;;
    *)
      hps_log error "$msg"
      echo "$msg"
      ;;    
  esac
}



cgi_log() {
  local msg="$1"
  local timestamp
  timestamp=$(date +"%F %T")
  echo "[${timestamp}] ${msg}" >> /var/log/ipxe/cgi.log
}



# cgi_frozen_refuse <cmd> <mac>
# ---------------------------
# A frozen state (docs/STATE.md, "The freeze") is not written. The commands of the boot manager that write what a
# node tells the boot server (the status a node sets, its configuration, its network allocation, its audit and the
# result of its init) are refused at once: 503 and the freeze line, nothing written. Returns 1 after it has answered
# the refusal, 0 when the command may go on (not frozen, or a command that only reads or whose own writes the boot
# leaves out while frozen: `init`, see ipxe_init_handler).
cgi_frozen_refuse() {
  local cmd="${1:-}" mac="${2:-}" line
  case "$cmd" in
    set_status | config_host | host_allocate_networks | host_audit | node_audit | host_init_result | boot_failed)
      if declare -F hps_freeze_line > /dev/null 2>&1 && line="$(hps_freeze_line)"; then
        hps_log warn "[$mac] $cmd refused: $line"
        cgi_auto_fail "$line" 503 "Service Unavailable"
        return 1
      fi
      ;;
  esac
  return 0
}

# Every answer of the boot manager starts here (cgi_fail and cgi_success call it too), so CGI_HEADER_SENT tells the exit
# trap of `cmd=init` (ipxe_init_unanswered) whether the request produced any answer.
cgi_header_plain() {
  # shellcheck disable=SC2034  # read by ipxe_init_unanswered (ipxe-menu-functions.sh)
  CGI_HEADER_SENT=1
  echo "Content-Type: text/plain"
  echo ""
}

cgi_success () {
  cgi_header_plain
  echo -n "$1"
}


# cgi_status <code> <text>
# ------------------------
# The one helper that prints a CGI "Status:" header line. Call it before the
# Content-Type header (cgi_header_plain); cgi_fail does so itself.
cgi_status() {
  echo "Status: ${1:?Usage: cgi_status <code> <text>} ${2:?Usage: cgi_status <code> <text>}"
}

# cgi_fail <message> [code text [level]]
# ------------------------------
# Plain-text failure with a non-2xx HTTP status (default 500 Internal Server
# Error) so `curl -f` fails on the node side. host_audit_refuse prints its own
# Status line before calling this, so no second line is added for that caller.
# The message is logged at <level> (default error); an expected absence, such
# as a held node asking for a name it does not have yet, passes info.
cgi_fail () {
  local cfmsg="$1"
  local code="${2:-500}" text="${3:-Internal Server Error}" level="${4:-error}"
  [[ -n "$level" ]] || level=error
  [[ -n "$code" ]] || code=500
  [[ -n "$text" ]] || text="Internal Server Error"
  if [[ "${FUNCNAME[1]:-}" != "host_audit_refuse" ]]; then
    cgi_status "$code" "$text"
  fi
  cgi_header_plain
  hps_log "$level" "$cfmsg"
  echo -n "$cfmsg"
}





#===============================================================================
# cgi_require_param
# -----------------
# Require a CGI parameter exists and is non-empty, returning its value.
#
# Behaviour:
#   - Checks parameter exists via cgi_param
#   - Checks parameter value is non-empty
#   - If missing or empty, calls cgi_auto_fail and exits
#   - If valid, outputs value to stdout
#
# Arguments:
#   $1: Parameter name
#
# Returns:
#   Value on stdout, or exits with failure
#
# Example usage:
#   var_name="$(cgi_require_param name)"
#   os_id="$(cgi_require_param os_id)"
#
#===============================================================================
cgi_require_param() {
  local param_name="$1"
  local param_value
  
  if ! cgi_param exists "$param_name"; then
    cgi_auto_fail "Param '$param_name' is required"
    exit 1
  fi
  
  param_value="$(cgi_param get "$param_name")"
  
  if [[ -z "$param_value" ]]; then
    cgi_auto_fail "Param '$param_name' cannot be empty"
    exit 1
  fi
  
  printf '%s' "$param_value"
}



# Internal associative map (populated once)
declare -gA CGI_PARAMS
declare -g __CGI_PARAMS_PARSED=0

cgi_param() {
  local cmd="$1"
  local key="$2"
  local value="${3:-}"

  # Internal: parse QUERY_STRING once
  if [[ $__CGI_PARAMS_PARSED -eq 0 ]]; then
    local query="${QUERY_STRING:-}"
    local pair rawkey rawval decoded_key decoded_val
    IFS='&' read -ra pairs <<< "$query"

    for pair in "${pairs[@]}"; do
      IFS='=' read -r rawkey rawval <<< "$pair"
      decoded_key=$(printf '%b' "${rawkey//+/ }" | sed 's/%/\\x/g')
      decoded_val=$(printf '%b' "$(sed 's/%/\\x/g' <<< "${rawval//+/ }")")
#      decoded_val=$(printf '%b' "${rawval//+/ }" | sed 's/%/\\x/g')

      if [[ "$decoded_key" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]]; then
        CGI_PARAMS["$decoded_key"]="$decoded_val"
      fi
    done

    __CGI_PARAMS_PARSED=1
  fi

  # Dispatch logic
  case "$cmd" in
    get)
      [[ ${CGI_PARAMS[$key]+_} ]] && printf '%s\n' "${CGI_PARAMS[$key]}"
      return
      ;;
    exists)
      [[ ${CGI_PARAMS[$key]+_} ]]
      return
      ;;
    equals)
      [[ ${CGI_PARAMS[$key]+_} && "${CGI_PARAMS[$key]}" == "$value" ]]
      return
      ;;
    *)
      echo "[x] Invalid cgi_param command: $cmd" >&2
      return 2
      ;;
  esac
}

urlencode() {
  local s="$1"
  local out=""
  for (( i=0; i<${#s}; i++ )); do
    local c="${s:i:1}"
    case "$c" in
      [a-zA-Z0-9.~_-]) out+="$c" ;;
      *) printf -v hex '%%%02X' "'$c"; out+="$hex" ;;
    esac
  done
  printf '%s\n' "$out"
}

# URL decode function 
urldecode() {
  local data="${1//+/ }"
  printf '%b' "${data//%/\\x}"
}



# cgi_resolve_caller_mac
# ----------------------
# The caller's identity is the MAC derived from the connection (hps_origin_tag).
# A MAC claimed in the JSON body or the X-HPS-MAC header is compared and logged
# but never used: when a claim differs from the connection identity a warning is
# logged and the connection identity is returned.
#
# Arguments:
#   $1 - connection identity (MAC, or "localhost" for a loopback caller)
#   $2 - MAC claimed in the request body (may be empty)
#   $3 - MAC claimed in the X-HPS-MAC header (may be empty)
#
# Output: the connection identity on stdout.
cgi_resolve_caller_mac() {
  local conn="${1-}"
  local body_claim="${2-}"
  local header_claim="${3-}"
  local conn_lc="${conn,,}"
  local source claim

  for source in body header; do
    if [[ "$source" == body ]]; then
      claim="$body_claim"
    else
      claim="$header_claim"
    fi
    if [[ -n "$claim" && "${claim,,}" != "$conn_lc" ]]; then
      hps_log warn "caller ${conn:-<none>} sent a different ${source} MAC ${claim}; ignored" >&2
    fi
  done
  printf '%s\n' "$conn"
}
