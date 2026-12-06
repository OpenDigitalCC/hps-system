# shellcheck shell=bash
# hps-conf.sh - the reader of bootstrap.conf for the scripts of the bootstrap layer (sourced, never run).
#
# ${HPS_PERSIST:-/hps-persist}/bootstrap.conf is parsed, never executed: each line is blank, a comment, or NAME=value
# with a plain value (letters, digits and _ . / : @ % + , - and spaces; optionally in double quotes). Any other line,
# and a name set twice, is an error (the same rule as state-key). Names a script does not use are ignored, because the
# same file carries the settings of every script (docs/BOOTSTRAP.md, "bootstrap.conf").
#
#   conf_load FILE      fills the array CONF; on a problem sets CONF_ERR and returns 1
#   conf_get NAME [DEF] the value, or DEF (empty) when the name is not set
#   conf_check_value KIND VALUE   0 when VALUE is a good KIND: ipv4 cidr bridge console mac name image sha256 yesno

declare -gA CONF=()
CONF_ERR=""

conf_load() {
  local file=$1 line n=0 name val re_q re_p
  CONF=()
  CONF_ERR=""
  re_q='^([A-Z][A-Z0-9_]*)="([A-Za-z0-9_./:@%+, -]*)"$'
  re_p='^([A-Z][A-Z0-9_]*)=([A-Za-z0-9_./:@%+, -]*)$'
  if [[ ! -f $file ]]; then
    CONF_ERR="no configuration file $file"
    return 1
  fi
  while IFS= read -r line || [[ -n $line ]]; do
    n=$((n + 1))
    [[ $line =~ ^[[:space:]]*(#.*)?$ ]] && continue
    if [[ $line =~ $re_q ]] || [[ $line =~ $re_p ]]; then
      name=${BASH_REMATCH[1]}
      val=${BASH_REMATCH[2]}
      if [[ -n ${CONF[$name]+x} ]]; then
        CONF_ERR="$file line $n: $name is set twice"
        return 1
      fi
      CONF[$name]=$val
    else
      # shellcheck disable=SC2034  # CONF_ERR is read by the script that sourced this file
      CONF_ERR="$file line $n is not NAME=value with a plain value"
      return 1
    fi
  done < "$file"
  return 0
}

conf_get() {
  if [[ -n ${CONF[$1]+x} && -n ${CONF[$1]} ]]; then
    printf '%s\n' "${CONF[$1]}"
  else
    printf '%s\n' "${2:-}"
  fi
}

conf_check_value() {
  local kind=$1 v=$2 o='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])' p
  case $kind in
    ipv4) [[ $v =~ ^$o\.$o\.$o\.$o$ ]] ;;
    cidr)
      [[ $v =~ ^($o\.$o\.$o\.$o)/([0-9]{1,2})$ ]] || return 1
      p=${BASH_REMATCH[6]}
      ((p >= 8 && p <= 30))
      ;;
    bridge) [[ $v =~ ^br-[a-z0-9-]{1,12}$ ]] ;;
    console) [[ $v =~ ^ttyS[0-3]$ ]] ;;
    mac) [[ $v =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ ]] ;;
    name) [[ $v =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] ;;
    image) [[ $v =~ ^[a-z0-9][a-z0-9._/:@-]{0,254}$ && $v != *..* ]] ;;
    sha256) [[ $v =~ ^[0-9a-f]{64}$ ]] ;;
    yesno) [[ $v == yes || $v == no ]] ;;
    *) return 1 ;;
  esac
}
