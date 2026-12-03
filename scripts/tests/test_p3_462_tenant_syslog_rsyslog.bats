#!/usr/bin/env bats
#
# The generated rsyslog configuration, two rules of docs/LOGGING.md:
#   "Whose lines": the views take a line only from a sender in a network the cluster's nodes live
#   in, and then only when its host name is as the cluster names its hosts;
#   "A tenant's forwarded lines": a named forwarder's lines are filed under
#   tenant/<tenant>/<host>/<date>.log and nowhere else.
# rsyslogd itself is not run here unless it is installed (the last test): the text is inspected,
# and the regular expressions the file carries are applied to sample lines with Perl.

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-462.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  mkdir -p "$TEST_DIR/services" "$TEST_DIR/log"
  WARNINGS="$TEST_DIR/warnings"
  export WARNINGS
  : > "$WARNINGS"
  hps_log() { [[ "$1" == warn ]] && echo "$*" >> "$WARNINGS"; return 0; }
  hps_get_config() {
    case "$1" in
      log) echo "$TEST_DIR/log" ;;
      active_cluster) echo lab ;;
      *) return 1 ;;
    esac
  }
  get_path_cluster_services_dir() { echo "$TEST_DIR/services"; }
  # the cluster as the lab has it: a provisioning network, two storage networks, a layout
  NETS_CIDR="10.100.1.0/24"
  STORAGE_COUNT=2
  STORAGE_BASE=31
  STORAGE_31="10.31.0.0/24"
  STORAGE_32="10.32.0.0/20"
  LAYOUT='{"prov":{"cidr":"10.100.8.0/22","vlan":5,"bridge":"br-p","purpose":"provisioning"},"wl":{"cidr":"10.200.0.0/24","bridge":"br-w","purpose":"workload"}}'
  TENANTS=""
  DOMAIN="lab.example"
  cluster_registry() {
    [[ "$2" == get ]] || return 1
    case "$3" in
      network_dns_domain) [[ -n "$DOMAIN" ]] && echo "\"$DOMAIN\"" || return 1 ;;
      network_cidr) [[ -n "$NETS_CIDR" ]] && echo "$NETS_CIDR" || return 1 ;;
      network_storage_count) echo "$STORAGE_COUNT" ;;
      network_storage_base_vlan) echo "$STORAGE_BASE" ;;
      network_storage_vlan31_subnet) [[ -n "$STORAGE_31" ]] && echo "$STORAGE_31" || return 1 ;;
      network_storage_vlan32_subnet) [[ -n "$STORAGE_32" ]] && echo "$STORAGE_32" || return 1 ;;
      network_layout) [[ -n "$LAYOUT" ]] && echo "$LAYOUT" || return 1 ;;
      syslog_tenant_forwarders) [[ -n "$TENANTS" ]] && echo "\"$TENANTS\"" || return 1 ;;
      *) return 1 ;;
    esac
  }
  export -f hps_log hps_get_config get_path_cluster_services_dir cluster_registry
  source "$ROOT/lib/functions.d/create-config-rsyslog.sh"
  CONF="$TEST_DIR/services/rsyslog.conf"
}

teardown() {
  rm -rf "$TEST_DIR"
}

gen() { create_config_rsyslog; }

# refuse <command>: succeeds when the command fails (a bare "! cmd" before the last line of a test never fails it)
refuse() { if "$@"; then echo "should have failed: $*"; return 1; fi; return 0; }

# net_regex: the regular expression of the sender test in the generated file, as a Perl pattern
net_regex() {
  grep -o 're_match($fromhost-ip, "[^"]*")' "$CONF" | head -1 | sed -e 's/^re_match(\$fromhost-ip, "//' -e 's/")$//' -e 's/\\\$$/$/' -e 's/\\\\/\\/g'
}

# host_regex: the regular expression of the host name test
host_regex() {
  grep -o 're_match($hostname, "[^"]*")' "$CONF" | head -1 | sed -e 's/^re_match(\$hostname, "//' -e 's/")$//' -e 's/\\\$$/$/' -e 's/\\\\/\\/g'
}

# in_net <ip>: 0 when the sender test of the file accepts the address
in_net() { perl -e 'exit($ARGV[1] =~ qr/$ARGV[0]/ ? 0 : 1)' "$(net_regex)" "$1"; }

# host_ok <hostname>: 0 when the host name test accepts the name
host_ok() { perl -e 'exit($ARGV[1] =~ qr/$ARGV[0]/ ? 0 : 1)' "$(host_regex)" "$1"; }

# in_views <ip> <hostname>: the whole condition of a view, as rsyslog reads it
in_views() {
  [[ "$1" == 127.0.0.1 ]] && return 0
  in_net "$1" && host_ok "$2"
}

# --- L1: the sender ---

@test "the cidr regex agrees with the network for every address near it, for prefixes from 8 to 32" {
  for cidr in 10.0.0.0/8 10.64.0.0/10 10.100.0.0/16 10.32.0.0/20 10.100.8.0/22 10.100.1.0/24 10.9.9.128/25 10.9.9.16/28 10.9.9.7/32 172.16.0.0/12; do
    re="$(_rsyslog_cidr_regex "$cidr")"
    [ -n "$re" ]
    run perl -e '
      my ($cidr, $re) = @ARGV; $re =~ s/\\\\/\\/g;
      my ($ip, $p) = split m{/}, $cidr; my $n = unpack("N", pack("C4", split /\./, $ip));
      my $mask = $p ? (0xFFFFFFFF << (32 - $p)) & 0xFFFFFFFF : 0; my $net = $n & $mask; my $last = $net | (~$mask & 0xFFFFFFFF);
      my @probe = map { $net + $_, $last + $_ } (-300 .. 300); push @probe, $net, $last, $n;
      push @probe, map { ($n & 0xFFFF0000) | ($_ << 8) } 0 .. 255 if $p <= 24;
      my $bad = 0;
      for my $x (@probe) {
        next if $x < 0 || $x > 0xFFFFFFFF;
        my $s = join ".", unpack("C4", pack("N", $x));
        my $in = ($x & $mask) == $net ? 1 : 0;
        my $got = $s =~ qr/^($re)$/ ? 1 : 0;
        if ($in != $got) { print "$cidr: $s in=$in regex=$got\n"; $bad++ }
      }
      exit($bad ? 1 : 0)' "$cidr" "$re"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  done
}

@test "the cidr regex refuses what is not a network of 8 to 32 bits" {
  run _rsyslog_cidr_regex "10.0.0.0/7"
  [ "$status" -ne 0 ]
  run _rsyslog_cidr_regex "10.0.0.0/0"
  [ "$status" -ne 0 ]
  run _rsyslog_cidr_regex "10.0.0.300/24"
  [ "$status" -ne 0 ]
  run _rsyslog_cidr_regex "10.0.0/24"
  [ "$status" -ne 0 ]
  run _rsyslog_cidr_regex "not-an-address"
  [ "$status" -ne 0 ]
}

@test "a foreign sender with a single-label host name is not the cluster's: the fault of IPS-59 (today's rule took it)" {
  gen
  # today's rule is the host name test alone: it accepts this line
  host_ok ai-dev
  # the sender test refuses it, so the views do not
  refuse in_net 172.31.199.1
  refuse in_views 172.31.199.1 ai-dev
  # and a line with the derived table's tags from a foreign sender is no more the cluster's
  refuse in_views 172.31.199.1 hps-node
  refuse in_views 192.168.1.9 sch-001
}

@test "the senders the cluster knows: the provisioning network, the storage networks and a provisioning network of the layout" {
  gen
  in_net 10.100.1.1
  in_net 10.100.1.254
  in_net 10.31.0.5
  in_net 10.32.0.5
  in_net 10.32.15.200
  in_net 10.100.8.1
  in_net 10.100.11.250
  # not neighbours: a network is its prefix and no more
  refuse in_net 10.100.2.5
  refuse in_net 10.100.0.255
  refuse in_net 10.32.16.1
  refuse in_net 10.31.1.1
  refuse in_net 10.100.12.1
  refuse in_net 10.100.7.255
  # a workload network of the layout is not a node network
  refuse in_net 10.200.0.5
  # the text is matched whole: no address that only contains one of these
  refuse in_net 110.100.1.1
  refuse in_net 10.100.1.1.5
  refuse in_net 10.100.1.
}

@test "the gate of each view is the loopback sender, or a known sender AND a host name of the cluster, and is the same text three times" {
  gen
  [ "$(grep -c '^if (($fromhost-ip == "127.0.0.1" or (re_match($fromhost-ip, "' "$CONF")" -eq 3 ]
  [ "$(grep '^if (($fromhost-ip == "127.0.0.1" or (re_match($fromhost-ip, "' "$CONF" | sort -u | wc -l)" -eq 1 ]
  grep -q '^if (($fromhost-ip == "127.0.0.1" or (re_match($fromhost-ip, "[^"]*") and re_match($hostname, "[^"]*")))) then {$' "$CONF"
}

@test "the boot server's own lines (loopback) are in the views whatever the host name" {
  gen
  grep -qF '$fromhost-ip == "127.0.0.1" or (' "$CONF"
  in_views 127.0.0.1 anything.at.all
  in_views 127.0.0.1 ips
}

@test "a node of the cluster is in the views by its name: a label, or label.domain; a foreign name from a node address is not" {
  gen
  in_views 10.100.1.20 sch-001
  in_views 10.100.1.20 sch-001.lab.example
  in_views 10.31.0.7 tch-004
  in_views 10.100.9.4 ips
  refuse in_views 10.100.1.20 sch-001.other.example
  refuse in_views 10.100.1.20 lab.example
}

@test "the nested clusters' forward is unchanged: <prefix>.<hostname> from the nested IPS, an address on the nodes' network, is still no line of the cluster" {
  gen
  in_net 10.100.1.99
  refuse in_views 10.100.1.99 s1.ips
  refuse in_views 10.100.1.99 s3.tch-001
  refuse in_views 10.100.1.99 s1.sch-001.lab.example
  # the host name rule is the text it was
  [ "$(host_regex)" = '^[a-z0-9_-]+(\.lab\.example)?$' ]
}

@test "no domain: the same, with single labels only" {
  DOMAIN=""
  gen
  [ "$(host_regex)" = '^[a-z0-9_-]+$' ]
  in_views 10.100.1.20 sch-001
  refuse in_views 10.100.1.20 sch-001.lab.example
  refuse in_views 172.31.199.1 ai-dev
}

@test "no network can be read: the host name rule alone, as before, and one warning says so" {
  NETS_CIDR=""
  STORAGE_COUNT=0
  LAYOUT=""
  gen
  [ -z "$(net_regex)" ]
  grep -qF 'if (($fromhost-ip == "127.0.0.1" or re_match($hostname, "' "$CONF"
  grep -q 'no node network could be read' "$WARNINGS"
}

@test "a network of the layout that is not usable is left out with a warning, the others stay" {
  LAYOUT='{"wide":{"cidr":"10.0.0.0/4","bridge":"br-w","purpose":"provisioning"}}'
  gen
  grep -q "network '10.0.0.0/4' not usable" "$WARNINGS"
  in_net 10.100.1.1
  refuse in_net 10.0.0.1
}

@test "a layout network of another purpose is not a sender network; a layout that is not JSON is ignored" {
  LAYOUT='{"x":{"cidr":"10.77.0.0/24","bridge":"br-x","purpose":"transit"}}'
  gen
  refuse in_net 10.77.0.5
  LAYOUT='this is not json'
  gen
  in_net 10.100.1.1
}

@test "the forward of the views is not widened by the tenant block: no forwarder, no tenant text in the file" {
  gen
  refuse grep -q 'tenant' "$CONF"
  refuse grep -q 'tenanthost' "$CONF"
}

# --- L2: a named forwarder ---

@test "a forwarder's lines are filed under tenant/<tenant>/<host>/<date>.log by a rule that stops them" {
  TENANTS="172.31.199.1=acme"
  gen
  grep -qF 'template(name="HPSTenantFile_acme" type="string" string="'"$TEST_DIR"'/log/tenant/acme/%$.tenanthost%/%$YEAR%-%$MONTH%-%$DAY%.log")' "$CONF"
  grep -qF 'if ($fromhost-ip == "172.31.199.1") then {' "$CONF"
  rule="$(awk '/^if \(\$fromhost-ip == "172.31.199.1"\) then \{/{f=1} f{print} f&&/^}/{exit}' "$CONF")"
  [[ "$rule" == *'action(type="omfile" dynaFile="HPSTenantFile_acme" template="HPSLogFormat")'* ]]
  [[ "$rule" == *'  stop'* ]]
}

@test "the forwarder's rule is before the views, the service rules and the per-address catch-all, so its line is in no other file" {
  TENANTS="172.31.199.1=acme"
  gen
  t=$(grep -n '^if (\$fromhost-ip == "172.31.199.1") then {' "$CONF" | cut -d: -f1)
  views=$(grep -n '^## # Whose lines' "$CONF" | cut -d: -f1)
  audit=$(grep -n 'template="HPSAuditFormat")' "$CONF" | head -1 | cut -d: -f1)
  metrics=$(grep -n 'metrics.log' "$CONF" | head -1 | cut -d: -f1)
  events=$(grep -n 'events.log' "$CONF" | head -1 | cut -d: -f1)
  routing=$(grep -n '^## # Log message routing' "$CONF" | cut -d: -f1)
  rem=$(grep -n 'dynaFile="RemoteLogFile"' "$CONF" | head -1 | cut -d: -f1)
  [ "$t" -lt "$views" ]
  [ "$t" -lt "$audit" ]
  [ "$t" -lt "$metrics" ]
  [ "$t" -lt "$events" ]
  [ "$t" -lt "$routing" ]
  [ "$t" -lt "$rem" ]
  # the rule has exactly one action, to the tenant file
  rule="$(awk '/^if \(\$fromhost-ip == "172.31.199.1"\) then \{/{f=1} f{print} f&&/^}/{exit}' "$CONF")"
  [ "$(printf '%s\n' "$rule" | grep -c 'action(')" -eq 1 ]
  [[ "$rule" != *RemoteLogFile* && "$rule" != *audit.log* && "$rule" != *events.log* && "$rule" != *metrics.log* ]]
}

@test "several forwarders: each address its own rule; two addresses of one tenant share a template" {
  TENANTS="172.31.199.1=acme, 172.31.199.2=acme 10.5.5.5=beta-2"
  gen
  [ "$(grep -c '^if ($fromhost-ip == "' "$CONF" | head -1)" -ge 3 ]
  grep -qF 'if ($fromhost-ip == "172.31.199.2") then {' "$CONF"
  grep -qF 'if ($fromhost-ip == "10.5.5.5") then {' "$CONF"
  [ "$(grep -c '^template(name="HPSTenantFile_acme"' "$CONF")" -eq 1 ]
  grep -q '^template(name="HPSTenantFile_beta_2" type="string" string="[^"]*/tenant/beta-2/' "$CONF"
  [ "$(grep -c 'dynaFile="HPSTenantFile_acme"' "$CONF")" -eq 2 ]
}

@test "the path of a tenant file never uses the host name as sent: only the sanitised variable" {
  TENANTS="172.31.199.1=acme"
  gen
  line="$(grep '^template(name="HPSTenantFile_acme"' "$CONF")"
  [[ "$line" != *'%hostname%'* && "$line" != *'%HOSTNAME%'* && "$line" != *'%fromhost'* && "$line" != *'%msg%'* && "$line" != *'%syslogtag%'* ]]
  [[ "$line" == *'%$.tenanthost%'* ]]
}

# tenant_host_of <name>: what the generated rule files a host name under: the file's own
# re_extract on the lower-cased name, in Perl (the pattern has no newline flag, so $ is \z)
tenant_host_of() {
  local re
  re="$(grep -o 're_extract(tolower($hostname), "[^"]*"' "$CONF" | head -1 | sed -e 's/^re_extract(tolower(\$hostname), "//' -e 's/"$//' -e 's/\\\$$/$/')"
  perl -e 'my ($re, $n) = @ARGV; $re =~ s/\$\z/\\z/; my $h = lc $n; print(($h =~ qr/$re/) ? $h : "unsafe")' "$re" "$1"
}

@test "the host name of a tenant's line is hostile text: plain names are kept, everything else is filed under unsafe" {
  TENANTS="172.31.199.1=acme"
  gen
  grep -qF 'set $.tenanthost = re_extract(tolower($hostname), "^[a-z0-9_][a-z0-9_.-]{0,62}\$", 0, 0, "unsafe");' "$CONF"
  [ "$(tenant_host_of web01)" = web01 ]
  [ "$(tenant_host_of Web01.Lab.Example)" = web01.lab.example ]
  [ "$(tenant_host_of my_host-2)" = my_host-2 ]
  for bad in '..' '.' '.hidden' '../../etc/cron.d' 'a/b' '/etc/passwd' 'a b' '-rf' '' 'a;b' 'a$(id)' 'a`id`' "$(printf 'a\nb')" "$(printf 'caf\303\251')" "$(printf 'x%.0s' $(seq 1 64))"; do
    [ "$(tenant_host_of "$bad")" = unsafe ] || { echo "not unsafe: [$bad]"; return 1; }
  done
  [ "$(tenant_host_of "$(printf 'x%.0s' $(seq 1 63))")" = "$(printf 'x%.0s' $(seq 1 63))" ]
}

@test "the writer and the reader agree on the directory name of a host" {
  TENANTS="172.31.199.1=acme"
  gen
  for n in web01 Web01 web01.lab.example '..' 'a/b' '-x' '.x' 'a b' 'ok_name-1' "$(printf 'x%.0s' $(seq 1 64))"; do
    w="$(tenant_host_of "$n")"
    r="$(perl -I"$ROOT/lib/perl" -MHPS::Log -e 'print HPS::Log::tenant_host($ARGV[0])' -- "$n")"
    [ "$w" = "$r" ] || { echo "[$n]: rsyslog $w, hps-log $r"; return 1; }
  done
}

@test "a key that is not valid sets up no tenant forwarder and says so once" {
  for bad in "172.31.199.1" "172.31.199.1=Acme" "127.0.0.1=acme" "172.31.199.1=../x" "172.31.199.1=acme,172.31.199.1=beta" "172.31.199.999=acme" "x=acme" "172.31.199.1=a=b"; do
    : > "$WARNINGS"
    TENANTS="$bad"
    gen
    refuse grep -q 'HPSTenantFile' "$CONF"
    [ "$(grep -c 'syslog_tenant_forwarders entry' "$WARNINGS")" -eq 1 ] || { echo "no warning for [$bad]"; return 1; }
  done
}

@test "17 forwarders are too many: none is set up" {
  TENANTS="$(for i in $(seq 1 17); do printf '10.9.9.%s=t%s ' "$i" "$i"; done)"
  gen
  refuse grep -q 'HPSTenantFile' "$CONF"
  grep -q 'syslog_tenant_forwarders entry' "$WARNINGS"
}

@test "with forwarders the file still balances, defines every template it names, and only the one new construct (set of the host variable) appears" {
  TENANTS="172.31.199.1=acme 172.31.199.2=beta"
  gen
  perl -e 'my $t = do { local $/; <> }; $t =~ s/"[^"\n]*"//g; $t =~ s/^\s*#.*$//mg;
    my ($b, $p) = (0, 0); for my $c (split //, $t) { $b++ if $c eq "{"; $b-- if $c eq "}"; $p++ if $c eq "("; $p-- if $c eq ")" }
    exit(($b == 0 && $p == 0) ? 0 : 1)' "$CONF"
  for t in $(grep -o 'template="[A-Za-z_]*"' "$CONF" | sort -u | cut -d'"' -f2) $(grep -o 'dynaFile="[A-Za-z_]*"' "$CONF" | sort -u | cut -d'"' -f2); do
    grep -q "^template(name=\"$t\"" "$CONF"
  done
  [ "$(grep -cE '^ *set ' "$CONF")" -eq 2 ]
  [ "$(grep -E '^ *set ' "$CONF" | grep -vc 'set \$.tenanthost = re_extract(')" -eq 0 ]
  run grep -E 'omprog|ommail|omjournal|ruleset\(|^ *call |reload' "$CONF"
  [ "$status" -eq 1 ]
}

@test "a forwarder whose address lies inside a node network is the tenant's: its rule comes first and stops, so the views and the per-address day file never see its lines" {
  TENANTS="10.100.1.2=aidev"
  gen
  # the address passes the sender test of the views: only the order keeps the line out
  in_net 10.100.1.2
  in_views 10.100.1.2 ai-dev
  rule_line=$(grep -n '^if (\$fromhost-ip == "10.100.1.2") then {' "$CONF" | cut -d: -f1)
  first_view=$(grep -n 're_match(\$fromhost-ip' "$CONF" | head -1 | cut -d: -f1)
  remote=$(grep -n 'dynaFile="RemoteLogFile"' "$CONF" | head -1 | cut -d: -f1)
  [ -n "$rule_line" ] && [ -n "$first_view" ]
  [ "$rule_line" -lt "$first_view" ]
  [ "$rule_line" -lt "$remote" ]
  rule="$(awk '/^if \(\$fromhost-ip == "10.100.1.2"\) then \{/{f=1} f{print} f&&/^}/{exit}' "$CONF")"
  [[ "$rule" == *'  stop'* ]]
  [ "$(printf '%s\n' "$rule" | grep -c 'action(')" -eq 1 ]
  [[ "$rule" == *'HPSTenantFile_aidev'* ]]
  # a node of the same network is still the cluster's
  in_views 10.100.1.20 sch-001
}

@test "the forward to a collector, the views and the routing keep their order with forwarders set" {
  TENANTS="172.31.199.1=acme"
  gen
  views=$(grep -n '^## # Whose lines' "$CONF" | cut -d: -f1)
  routing=$(grep -n '^## # Log message routing' "$CONF" | cut -d: -f1)
  [ "$views" -lt "$routing" ]
  stops=$(sed -n "${views},${routing}p" "$CONF" | grep -c '^  stop$')
  [ "$stops" -eq 1 ]
}

@test "rsyslogd -N1 accepts the generated file (only where rsyslogd is installed)" {
  command -v rsyslogd > /dev/null || skip "rsyslogd is not installed on this host"
  TENANTS="172.31.199.1=acme"
  gen
  run rsyslogd -N1 -f "$CONF"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}
