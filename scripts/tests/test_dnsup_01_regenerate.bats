#!/usr/bin/env bats
#
# IPS-64: the cluster as DNS upstream of its routers, the bash side. dns_regenerate (the one path that
# regenerates DHCP and DNS) runs hps-dns-upstream generate, so a change of a segment, of its router or
# of the router's address reaches dnsmasq with it; create_config_dnsmasq includes the generated servers
# file and listens on the extra addresses of network_dns_listen only; the nft file of permitted
# sources is loaded when the resolver answers beyond the provisioning address.
#
# The registry, the supervisor, the generator program and nft are stubbed; the files are read.

bats_require_minimum_version 1.5.0

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/dnsup-01.XXXXXX")"
  export TEST_DIR
  export CFG="$TEST_DIR/cfg"
  export CALLS="$TEST_DIR/calls.log"
  export LOGS="$TEST_DIR/logs.log"
  export HPS_RESOLV_CONF="$TEST_DIR/resolv.conf"
  export REG="$TEST_DIR/reg"
  mkdir -p "$CFG/clusters/lab/services" "$TEST_DIR/tftp"
  : > "$CALLS"
  : > "$LOGS"
  printf 'aabbccddee01|HOSTNAME=sch-001\naabbccddee01|IP=10.100.1.10\n' > "$REG"

  # the generator program: records its arguments, exits with FAKE_GEN_RC
  cat > "$TEST_DIR/gen" <<'G'
#!/bin/bash
echo "gen $*" >> "$CALLS"
exit "${FAKE_GEN_RC:-0}"
G
  chmod +x "$TEST_DIR/gen"
  export HPS_DNS_UPSTREAM_CMD="$TEST_DIR/gen"
  cat > "$TEST_DIR/nft" <<'N'
#!/bin/bash
echo "nft $*" >> "$CALLS"
exit "${FAKE_NFT_RC:-0}"
N
  chmod +x "$TEST_DIR/nft"
  export HPS_NFT="$TEST_DIR/nft"

  hps_log() { echo "$*" >> "$LOGS"; }
  hps_get_config() {
    case "$1" in
      active_cluster) echo "${FAKE_ACTIVE-lab}" ;;
      config_base) echo "$CFG" ;;
      cluster_services) echo "$CFG/clusters/lab/services" ;;
      tftp) echo "$TEST_DIR/tftp" ;;
      *) return 1 ;;
    esac
  }
  cluster_registry() {
    case "$3" in
      network_dns_domain) echo "lab.hps" ;;
      network_dhcp_ip) echo "10.100.1.1" ;;
      network_dhcp_iface) echo "br-prov" ;;
      network_cidr) echo "10.100.1.0/24" ;;
      network_dns_listen) echo "${FAKE_LISTEN-}" ;;
    esac
  }
  generate_dhcp_range_simple() { echo "10.100.1.100,10.100.1.150,1h"; }
  list_cluster_hosts() { cut -d'|' -f1 "$REG" | sort -u; }
  host_registry() {
    local line
    line=$(grep -F "${1}|${3}=" "$REG" | tail -n1) || return 1
    printf '%s\n' "${line#*=}"
  }
  supervisor_reload_services() { echo "reload $*" >> "$CALLS"; return 0; }
  supervisor_restart_service() { echo "restart $*" >> "$CALLS"; return 0; }
  export -f hps_log hps_get_config cluster_registry generate_dhcp_range_simple list_cluster_hosts host_registry supervisor_reload_services supervisor_restart_service
  # shellcheck disable=SC1091
  source "$ROOT/lib/functions.d/network-functions.sh"
  # shellcheck disable=SC1091
  source "$ROOT/lib/functions.d/host-functions.sh"
  # shellcheck disable=SC1091
  source "$ROOT/lib/functions.d/dns-dhcp-functions.sh"
  # shellcheck disable=SC1091
  source "$ROOT/lib/functions.d/create-config-dnsmasq.sh"
  CONF="$CFG/clusters/lab/services/dnsmasq.conf"
}

teardown() {
  rm -rf "$TEST_DIR"
}

@test "dns_regenerate runs hps-dns-upstream generate for the cluster, before the one reload" {
  run dns_regenerate lab
  [ "$status" -eq 0 ]
  [ "$(cat "$CALLS")" = "$(printf 'gen generate --cluster lab\nreload dnsmasq')" ]
}

@test "the generator exiting 10 (files changed) is the normal case: still one reload, no restart" {
  FAKE_GEN_RC=10 run dns_regenerate lab
  [ "$status" -eq 0 ]
  [ "$(grep -c '^reload' "$CALLS")" -eq 1 ]
  ! grep -q '^restart' "$CALLS"
}

@test "a failing generator is logged as an error and does not fail the DHCP and DNS files" {
  FAKE_GEN_RC=1 run dns_regenerate lab
  [ "$status" -eq 0 ]
  grep -q 'hps-dns-upstream generate failed (exit 1)' "$LOGS"
  grep -q 'DNS upstream files not regenerated; the previous ones stand' "$LOGS"
  grep -qx '10.100.1.10 sch-001.lab.hps sch-001' "$CFG/clusters/lab/services/dns_hosts"
}

@test "an inactive cluster still has its upstream files generated, and nothing is reloaded" {
  FAKE_ACTIVE=other run dns_regenerate lab true
  [ "$status" -eq 0 ]
  [ "$(cat "$CALLS")" = "gen generate --cluster lab" ]
}

@test "nft is not run while the resolver answers on the provisioning address only" {
  run dns_regenerate lab
  ! grep -q '^nft' "$CALLS"
}

@test "with network_dns_listen set the permitted-sources file is loaded with nft" {
  FAKE_LISTEN="203.0.113.5" run dns_regenerate lab
  [ "$status" -eq 0 ]
  grep -qx "nft -f $CFG/clusters/lab/services/dns_permit.nft" "$CALLS"
}

@test "an nft that fails to load is an error line naming the address that is then open" {
  FAKE_LISTEN="203.0.113.5" FAKE_NFT_RC=1 run dns_regenerate lab
  [ "$status" -eq 0 ]
  grep -q 'dns_permit.nft was not loaded.*answers on 203.0.113.5 to every source' "$LOGS"
}

@test "dnsmasq.conf includes the servers file and keeps the file in existence" {
  run create_config_dnsmasq
  [ "$status" -eq 0 ]
  grep -qx "servers-file=$CFG/clusters/lab/services/dns_servers" "$CONF"
  [ -f "$CFG/clusters/lab/services/dns_servers" ]
}

@test "dnsmasq.conf listens on the provisioning address only when network_dns_listen is empty" {
  run create_config_dnsmasq
  [ "$(grep -c '^listen-address=' "$CONF")" -eq 1 ]
  grep -qx 'listen-address=10.100.1.1' "$CONF"
}

@test "dnsmasq.conf adds one listen-address per network_dns_listen entry" {
  FAKE_LISTEN='203.0.113.5, 198.51.100.9' run create_config_dnsmasq
  [ "$status" -eq 0 ]
  grep -qx 'listen-address=203.0.113.5' "$CONF"
  grep -qx 'listen-address=198.51.100.9' "$CONF"
  [ "$(grep -c '^listen-address=' "$CONF")" -eq 3 ]
}

@test "a network_dns_listen entry that is not an address is left out and logged" {
  FAKE_LISTEN='dns.example.org' run create_config_dnsmasq
  [ "$(grep -c '^listen-address=' "$CONF")" -eq 1 ]
  grep -q "network_dns_listen entry 'dns.example.org' is not an IPv4 address" "$LOGS"
}
