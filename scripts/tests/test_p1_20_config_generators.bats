#!/usr/bin/env bats
#
# CS-1.2: dnsmasq and lighttpd config generators (lib/functions.d/create-config-*.sh).
# Registry, path lookup and range maths are stubbed; the generated files are
# inspected.

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p1-20.XXXXXX")"
  export TEST_DIR
  ROOT="${BATS_TEST_DIRNAME}/../.."
  export HPS_DHCP_IFACE_FILE="$TEST_DIR/no-dhcp-iface"
  mkdir -p "$TEST_DIR/services" "$TEST_DIR/sys" "$TEST_DIR/res" "$TEST_DIR/config/tftp"

  hps_log() { :; }
  hps_get_config() {
    case "$1" in
      cluster_services) echo "$TEST_DIR/services" ;;
      active_cluster)   echo "lab" ;;
      system_base)      echo "$TEST_DIR/sys" ;;
      resources)        echo "$TEST_DIR/res" ;;
      tftp)             echo "$TEST_DIR/config/tftp" ;;
      *) return 1 ;;
    esac
  }
  cluster_registry() {
    # cluster_registry <cluster> get <key>
    case "$3" in
      network_dhcp_ip)        echo "192.0.2.1" ;;
      network_dhcp_iface)     echo "${FAKE_IFACE-ens9}" ;;
      network_cidr)           echo "192.0.2.0/24" ;;
      network_dhcp_rangesize) echo "20" ;;
      network_dns_domain)     echo "lab.test" ;;
    esac
  }
  generate_dhcp_range_simple() { echo "192.0.2.100,192.0.2.119,12h"; }
  export -f hps_log hps_get_config cluster_registry generate_dhcp_range_simple

  source "${BATS_TEST_DIRNAME}/../../lib/functions.d/create-config-dnsmasq.sh"
  source "${BATS_TEST_DIRNAME}/../../lib/functions.d/create-config-lighttpd.sh"
}

teardown() {
  rm -rf "$TEST_DIR"
}

@test "dnsmasq splits UEFI x86-64 clients to snponly.efi" {
  run create_config_dnsmasq
  [ "$status" -eq 0 ]
  conf="$TEST_DIR/services/dnsmasq.conf"
  grep -qx 'dhcp-match=set:efi64,option:client-arch,7' "$conf"
  grep -qx 'dhcp-match=set:efi64,option:client-arch,9' "$conf"
  grep -qx 'dhcp-boot=tag:efi64,tag:!ipxe,snponly.efi' "$conf"
  grep -qx 'dhcp-boot=tag:!efi64,tag:!ipxe,undionly.kpxe' "$conf"
}

@test "dnsmasq keeps the iPXE chain to boot_manager" {
  run create_config_dnsmasq
  [ "$status" -eq 0 ]
  conf="$TEST_DIR/services/dnsmasq.conf"
  grep -qx 'dhcp-match=set:ipxe,175' "$conf"
  grep -qxF 'dhcp-boot=tag:ipxe,http://192.0.2.1/cgi-bin/boot_manager.sh?cmd=init&manufacturer=${manufacturer:uristring}' "$conf"
}

@test "dnsmasq binds to the configured interface exactly once" {
  run create_config_dnsmasq
  [ "$status" -eq 0 ]
  conf="$TEST_DIR/services/dnsmasq.conf"
  grep -qx 'interface=ens9' "$conf"
  grep -qx 'bind-interfaces' "$conf"
  run grep -c '^interface=' "$conf"
  [ "$output" -eq 1 ]
}

@test "dnsmasq binds to the interface the host gave, before the cluster key (a layer host after a cutover)" {
  export HPS_DHCP_IFACE_FILE="$TEST_DIR/dhcp-iface"
  echo br-prov > "$HPS_DHCP_IFACE_FILE"
  run create_config_dnsmasq
  [ "$status" -eq 0 ]
  conf="$TEST_DIR/services/dnsmasq.conf"
  grep -qx 'interface=br-prov' "$conf"
  run grep -c '^interface=' "$conf"
  [ "$output" -eq 1 ]
  # a value that is no interface name is not taken
  echo 'br prov; x' > "$HPS_DHCP_IFACE_FILE"
  run create_config_dnsmasq
  [ "$status" -eq 0 ]
  grep -qx 'interface=ens9' "$conf"
}

@test "the layer gives the interface, the container's start keeps it in /run, and the guard reads it by the same rule" {
  grep -q -- '--env "HPS_DHCP_IFACE=$IFACE"' "$ROOT/node-manager/nixos-26/boot/hps-ips-launch.sh"
  grep -q 'HPS_DHCP_IFACE_FILE:-/run/hps-dhcp-iface' "$ROOT/scripts/run-hps.sh"
  export HPS_DHCP_IFACE_FILE="$TEST_DIR/dhcp-iface"
  run perl -I"$ROOT/lib/perl" -MHPS::DhcpGuard -e 'print HPS::DhcpGuard::served_iface() // "none"'
  [ "$output" == none ]
  echo br-prov > "$HPS_DHCP_IFACE_FILE"
  run perl -I"$ROOT/lib/perl" -MHPS::DhcpGuard -e 'print HPS::DhcpGuard::served_iface() // "none"'
  [ "$output" == br-prov ]
  echo '../x' > "$HPS_DHCP_IFACE_FILE"
  run perl -I"$ROOT/lib/perl" -MHPS::DhcpGuard -e 'print HPS::DhcpGuard::served_iface() // "none"'
  [ "$output" == none ]
}

@test "the container's start keeps the layer host in /run for the float start that the thaw runs, by the same name rule" {
  grep -q 'HPS_LAYER_HOST_FILE:-/run/hps-layer-host' "$ROOT/scripts/run-hps.sh"
  grep -q 'HPS_LAYER_HOST:-}" =~ \^\[A-Za-z0-9\]\[A-Za-z0-9._-\]{0,63}\$' "$ROOT/scripts/run-hps.sh"
  grep -q 'A-Za-z0-9\]\[A-Za-z0-9._-\]{0,63}' "$ROOT/bin/hps-ips-float-start"
  grep -q 'HPS_LAYER_HOST_FILE' "$ROOT/bin/hps-ips-float-start"
}

@test "dnsmasq refuses to run without a configured interface" {
  export FAKE_IFACE=""
  run create_config_dnsmasq
  [ "$status" -eq 1 ]
  [ ! -f "$TEST_DIR/services/dnsmasq.conf" ]
}

@test "dnsmasq never answers the DHCP guard's probe MAC" {
  run create_config_dnsmasq
  [ "$status" -eq 0 ]
  grep -qx 'dhcp-host=02:48:50:53:00:01,ignore' "$TEST_DIR/services/dnsmasq.conf"
}

@test "dnsmasq.conf carries no guard of its own: the probe MAC line only" {
  run create_config_dnsmasq
  [ "$status" -eq 0 ]
  run grep -c 'dhcp_guard\|dhcp-ignore' "$TEST_DIR/services/dnsmasq.conf"
  [ "$output" -eq 0 ]
}

@test "dnsmasq TFTP root is the hps_get_config tftp directory" {
  run create_config_dnsmasq
  [ "$status" -eq 0 ]
  grep -qx "tftp-root=$TEST_DIR/config/tftp" "$TEST_DIR/services/dnsmasq.conf"
}

@test "lighttpd binds to the IPS address only, never 0.0.0.0 (shared host)" {
  run create_config_lighttpd
  [ "$status" -eq 0 ]
  conf="$TEST_DIR/services/lighttpd.conf"
  grep -qE '^server.bind +=+ "192.0.2.1"$' "$conf"
  grep -qE '^server.port +=+ 80$' "$conf"
  ! grep -q '0\.0\.0\.0' "$conf"
}

@test "lighttpd serves the http tree as document root with the CGI modules" {
  run create_config_lighttpd
  [ "$status" -eq 0 ]
  conf="$TEST_DIR/services/lighttpd.conf"
  grep -qF "server.document-root = \"$TEST_DIR/sys/http\"" "$conf"
  for m in mod_alias mod_cgi mod_accesslog; do
    grep -q "\"$m\"" "$conf"
  done
}

@test "lighttpd aliases every resource tree to the resources dir" {
  run create_config_lighttpd
  [ "$status" -eq 0 ]
  conf="$TEST_DIR/services/lighttpd.conf"
  for t in distros packages nixos starter nix-cache images; do
    grep -qF "\"/$t/\"" "$conf"
    grep -qF "\"$TEST_DIR/res/$t/\"" "$conf"
  done
}

@test "lighttpd serves nix-cache-info as text/plain, lists nix-cache never" {
  run create_config_lighttpd
  [ "$status" -eq 0 ]
  conf="$TEST_DIR/services/lighttpd.conf"
  grep -qF '$HTTP["url"] =~ "^/nix-cache/nix-cache-info$" {' "$conf"
  grep -qF 'mimetype.assign = ( "" => "text/plain" )' "$conf"
  run awk '/=~ "\^\/nix-cache\/" \{/{f=1;next} f&&/dir-listing.activate = "disable"/{print "ok";exit} /^\}/{f=0}' "$conf"
  [ "$output" = "ok" ]
}

@test "lighttpd serves a package repository's nix-cache-info as text/plain" {
  run create_config_lighttpd
  [ "$status" -eq 0 ]
  conf="$TEST_DIR/services/lighttpd.conf"
  grep -qF '$HTTP["url"] =~ "^/packages/[^/]+/[^/]+/nix-cache-info$" {' "$conf"
}

@test "lighttpd lists /images/ never" {
  run create_config_lighttpd
  [ "$status" -eq 0 ]
  conf="$TEST_DIR/services/lighttpd.conf"
  run awk '/=~ "\^\/images\/" \{/{f=1;next} f&&/dir-listing.activate = "disable"/{print "ok";exit} /^\}/{f=0}' "$conf"
  [ "$output" = "ok" ]
}

@test "lighttpd serves /vendor/ from hps-resources/vendor and lists it never" {
  run create_config_lighttpd
  [ "$status" -eq 0 ]
  conf="$TEST_DIR/services/lighttpd.conf"
  grep -qE '"/vendor/" +=> "[^"]*/vendor/"' "$conf"
  run awk '/=~ "\^\/vendor\/" \{/{f=1;next} f&&/dir-listing.activate = "disable"/{print "ok";exit} /^\}/{f=0}' "$conf"
  [ "$output" = "ok" ]
}

@test "lighttpd assigns .sh under /cgi-bin/ and /api/ to bash" {
  run create_config_lighttpd
  [ "$status" -eq 0 ]
  conf="$TEST_DIR/services/lighttpd.conf"
  grep -qF '$HTTP["url"] =~ "^/(cgi-bin|api)/" {' "$conf"
  grep -qF 'cgi.assign = ( ".sh" => "/bin/bash" )' "$conf"
}

@test "lighttpd enables ranges, a 256 KiB-capable request size and an upload dir" {
  run create_config_lighttpd
  [ "$status" -eq 0 ]
  conf="$TEST_DIR/services/lighttpd.conf"
  grep -qE '^server.range-requests += "enable"$' "$conf"
  size="$(sed -n 's/^server.max-request-size *= *\([0-9]*\)$/\1/p' "$conf")"
  [ "$size" -ge 256 ]
  grep -qF "server.upload-dirs   = ( \"$TEST_DIR/services/lighttpd-upload\" )" "$conf"
  [ -d "$TEST_DIR/services/lighttpd-upload" ]
  ! grep -q 'pid-file' "$conf"
}

@test "lighttpd sends access and error log to syslog only" {
  run create_config_lighttpd
  [ "$status" -eq 0 ]
  conf="$TEST_DIR/services/lighttpd.conf"
  grep -qE '^server.errorlog-use-syslog += "enable"$' "$conf"
  grep -qE '^accesslog.use-syslog +=+ "enable"$' "$conf"
  grep -qE '^accesslog.syslog-level +=+ [0-9]+$' "$conf"
  ! grep -qE '(accesslog.filename|server.errorlog) *=' "$conf"
}

@test "lighttpd generation fails clearly without network_dhcp_ip" {
  cluster_registry() { return 1; }
  export -f cluster_registry
  run create_config_lighttpd
  [ "$status" -ne 0 ]
  [ ! -e "$TEST_DIR/services/lighttpd.conf" ]
}
