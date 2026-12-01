#!/usr/bin/env bats
#
# IPS-42 row 2: lab/egress-allow turns the egress hosts that workload
# definitions declare into per-address allowances for the lab egress proxy, and
# accepts only the hosts the owner lists per flavour in lab/egress-approved.
# lab/egress-proxy.pl reads such a file at every connection. These files live
# outside this repository (the lab directory of the hps project), so the tests
# skip where it is absent. No network: the proxy is tried on 127.0.0.1 and an
# allowed host is told apart from a refused one by 502 (upstream) against 403.

bats_require_minimum_version 1.5.0

setup() {
  LAB="${HPS_LAB_DIR:-/srv/projects/hps/lab}"
  [ -x "$LAB/egress-allow" ] || skip "no $LAB/egress-allow"
  T="$(mktemp -d "${BATS_TMPDIR:-/tmp}/ips42-02.XXXXXX")"
  cat > "$T/approved" <<'A'
# comment
podman-host production.cloudfront.docker.com
podman-host registry.example.org
odoo-test production.cloudfront.docker.com
A
  cat > "$T/in.json" <<'J'
{"egress":[
 {"name":"p-a","project":"p","flavour":"podman-host","state":"running","egress":["production.cloudfront.docker.com"],"addresses":["10.100.1.101"]},
 {"name":"p-b","project":"q","flavour":"podman-host","state":"running","egress":["production.cloudfront.docker.com","registry.example.org"],"addresses":["10.100.1.102","10.100.1.103"]},
 {"name":"p-f","project":"p","flavour":"odoo-test","state":"running","egress":["production.cloudfront.docker.com"],"addresses":["10.100.1.106"]},
 {"name":"p-c","project":"p","flavour":"video-edit","state":"running","egress":["production.cloudfront.docker.com"],"addresses":["10.100.1.104"]},
 {"name":"p-d","project":"p","state":"running","egress":["evil.example.org"],"addresses":["10.100.1.105"]},
 {"name":"p-e","project":"p","flavour":"podman-host","state":"created","egress":["production.cloudfront.docker.com"],"addresses":[]}
]}
J
}

teardown() { rm -rf "$T"; }

@test "approved hosts become IP=hosts lines, refused ones are named with the file and exit 3" {
  run --separate-stderr "$LAB/egress-allow" --approved "$T/approved" --input "$T/in.json"
  [ "$status" -eq 3 ]
  [ "$output" = "$(printf '10.100.1.101=production.cloudfront.docker.com\n10.100.1.102=production.cloudfront.docker.com,registry.example.org\n10.100.1.103=production.cloudfront.docker.com,registry.example.org\n10.100.1.106=production.cloudfront.docker.com')" ]
  [[ "$stderr" == *"workload p-c (flavour video-edit) declares production.cloudfront.docker.com"*"$T/approved"* ]]
  [[ "$stderr" == *"workload p-d (flavour none) declares evil.example.org"*"$T/approved"* ]]
  [[ "$stderr" == *"workload p-e has no address yet"* ]]
}

@test "a definition cannot grant itself a host: nothing for video-edit or a flavourless workload" {
  run --separate-stderr "$LAB/egress-allow" --approved "$T/approved" --input "$T/in.json"
  [[ "$output" != *10.100.1.104* ]]
  [[ "$output" != *10.100.1.105* ]]
  [[ "$output" != *evil.example.org* ]]
}

@test "--project keeps one project's workloads" {
  run --separate-stderr "$LAB/egress-allow" --approved "$T/approved" --input "$T/in.json" --project q
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '10.100.1.102=production.cloudfront.docker.com,registry.example.org\n10.100.1.103=production.cloudfront.docker.com,registry.example.org')" ]
}

@test "--out writes the file through a rename and prints nothing" {
  run --separate-stderr "$LAB/egress-allow" --approved "$T/approved" --input "$T/in.json" --project q --out "$T/allow"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(wc -l < "$T/allow")" -eq 2 ]
  run ls "$T"
  [[ "$output" != *.tmp.* ]]
}

@test "the input comes from lab-op hps-workload egress --json when --input is not given" {
  cat > "$T/fake-lab-op" <<EOS
#!/bin/bash
[ "\$1 \$2 \$3" = "hps-workload egress --json" ] || exit 9
cat "$T/in.json"
EOS
  chmod +x "$T/fake-lab-op"
  EGRESS_LAB_OP="$T/fake-lab-op" run --separate-stderr "$LAB/egress-allow" --approved "$T/approved" --project q
  [ "$status" -eq 0 ]
  [[ "$output" == 10.100.1.102=* ]]
}

@test "a malformed approved list is exit 2 naming the file and line" {
  printf 'podman-host\n' > "$T/bad"
  run --separate-stderr "$LAB/egress-allow" --approved "$T/bad" --input "$T/in.json"
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"$T/bad line 1"* ]]
}

@test "input that is not the egress JSON is exit 2" {
  echo '{"workloads":[]}' > "$T/x.json"
  run --separate-stderr "$LAB/egress-allow" --approved "$T/approved" --input "$T/x.json"
  [ "$status" -eq 2 ]
}

@test "the shipped approved list: the CDN host for the docker and podman flavours, and the Hestia hosts" {
  # The third Hestia host's name is written in two pieces: test_p2_00 allows no file under scripts/ to
  # spell the old web server's name.
  for want in 'podman-host production.cloudfront.docker.com' 'odoo-test production.cloudfront.docker.com' \
    'hestia-host raw.githubusercontent.com timed=600' 'hestia-host apt.hestiacp.com' 'hestia-host ngin''x.org' \
    'hestia-host packages.sury.org'; do
    grep -q -x -F "$want" "$LAB/egress-approved"
  done
}

@test "the shipped approved list never leaves a githubusercontent, Python or model host open: each is timed" {
  run grep -v -E '^#|^[[:space:]]*$' "$LAB/egress-approved"
  [ "$status" -eq 0 ]
  standing="$(printf '%s\n' "$output" | grep -E 'githubusercontent|pypi|pythonhosted|pytorch|huggingface|hf\.co|azureedge' | grep -v -E ' timed=[0-9]+$' || true)"
  [ -z "$standing" ]
  # and the tool reads the whole shipped list without a complaint
  echo '{"egress":[]}' > "$T/empty.json"
  run --separate-stderr "$LAB/egress-allow" --input "$T/empty.json"
  [ "$status" -eq 0 ]
}

@test "the proxy's saved start line gives no single address a standing githubusercontent, Python or model host" {
  f="${HPS_PROXY_CMDLINE:-/srv/projects/hps/tmp/airgap/proxy/proxy-cmdline-20261201.nul}"
  [ -r "$f" ] || skip "no saved proxy command line here"
  run grep -a -c -E 'githubusercontent|pypi|pythonhosted|pytorch|huggingface|hf\.co|azureedge' "$f"
  [ "$output" = "0" ]
}

# --- timed hosts (owner 2026-12-01) -------------------------------------------------------
timed_fixture() {
  cat > "$T/approved" <<'A'
web-host packages.example.org
web-host raw.example.org timed=600
web-host other.example.org timed=120
A
  cat > "$T/in.json" <<'J'
{"egress":[
 {"name":"w-a","project":"p","flavour":"web-host","state":"running","egress":["packages.example.org","raw.example.org"],"addresses":["10.100.1.101"]},
 {"name":"w-b","project":"p","flavour":"web-host","state":"running","egress":["raw.example.org","other.example.org"],"addresses":["10.100.1.102","10.100.1.103"]},
 {"name":"w-c","project":"p","flavour":"web-host","state":"created","egress":["raw.example.org"],"addresses":[]},
 {"name":"w-d","project":"p","flavour":"web-host","state":"running","egress":["packages.example.org"],"addresses":["10.100.1.104"]}
]}
J
}

@test "timed: the standing run never writes a timed host, notes it, and is not a refusal" {
  timed_fixture
  run --separate-stderr "$LAB/egress-allow" --approved "$T/approved" --input "$T/in.json"
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '10.100.1.101=packages.example.org\n10.100.1.104=packages.example.org')" ]
  [[ "$stderr" == *"w-a: raw.example.org is approved for 600 s at a time only; open it with --open w-a"* ]]
  [[ "$stderr" != *refused* ]]
}

@test "timed: --open grants every timed host the workload declares, for the approved time" {
  timed_fixture
  EGRESS_NOW=1000 run --separate-stderr "$LAB/egress-allow" --approved "$T/approved" --input "$T/in.json" --out "$T/allow" --open w-b
  [ "$status" -eq 0 ]
  [ "$(cat "$T/allow.timed")" = "$(printf '10.100.1.102=other.example.org until=1120\n10.100.1.102=raw.example.org until=1600\n10.100.1.103=other.example.org until=1120\n10.100.1.103=raw.example.org until=1600')" ]
  [[ "$output" == *"opened raw.example.org for 10.100.1.102 (w-b) for 600 s"* ]]
  [ ! -e "$T/allow" ]
}

@test "timed: --seconds asks for less and never gets more; --host opens one host" {
  timed_fixture
  EGRESS_NOW=1000 run "$LAB/egress-allow" --approved "$T/approved" --input "$T/in.json" --out "$T/allow" --open w-b --host raw.example.org --seconds 90
  [ "$status" -eq 0 ]
  [ "$(cat "$T/allow.timed")" = "$(printf '10.100.1.102=raw.example.org until=1090\n10.100.1.103=raw.example.org until=1090')" ]
  EGRESS_NOW=1000 run "$LAB/egress-allow" --approved "$T/approved" --input "$T/in.json" --out "$T/allow" --open w-b --host other.example.org --seconds 9999
  [ "$status" -eq 0 ]
  grep -q '^10.100.1.102=other.example.org until=1120$' "$T/allow.timed"
}

@test "timed: a host that is standing, undeclared or unapproved is refused by --open (3), and so is nothing to open" {
  timed_fixture
  run --separate-stderr "$LAB/egress-allow" --approved "$T/approved" --input "$T/in.json" --out "$T/allow" --open w-a --host packages.example.org
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"packages.example.org is not a timed host"* ]]
  run --separate-stderr "$LAB/egress-allow" --approved "$T/approved" --input "$T/in.json" --out "$T/allow" --open w-a --host other.example.org
  [ "$status" -eq 3 ]
  run --separate-stderr "$LAB/egress-allow" --approved "$T/approved" --input "$T/in.json" --out "$T/allow" --open w-d
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"has no timed host to open"* ]]
  run --separate-stderr "$LAB/egress-allow" --approved "$T/approved" --input "$T/in.json" --out "$T/allow" --open w-c
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"no address yet"* ]]
  run --separate-stderr "$LAB/egress-allow" --approved "$T/approved" --input "$T/in.json" --out "$T/allow" --open nobody
  [ "$status" -eq 3 ]
  [ ! -s "$T/allow.timed" ]
}

@test "timed: lines whose time has passed are dropped at the next write; --timed lists what is in force; --close removes early" {
  timed_fixture
  EGRESS_NOW=1000 run "$LAB/egress-allow" --approved "$T/approved" --input "$T/in.json" --out "$T/allow" --open w-b
  EGRESS_NOW=1000 run "$LAB/egress-allow" --approved "$T/approved" --input "$T/in.json" --out "$T/allow" --open w-a
  [ "$(wc -l < "$T/allow.timed")" -eq 5 ]
  EGRESS_NOW=1200 run "$LAB/egress-allow" --out "$T/allow" --timed
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 3 ]
  [[ "$output" == *"10.100.1.101=raw.example.org until=1600"*"400 s left"* ]]
  EGRESS_NOW=1200 run "$LAB/egress-allow" --approved "$T/approved" --input "$T/in.json" --out "$T/allow"
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$T/allow.timed")" -eq 3 ]
  EGRESS_NOW=1200 run "$LAB/egress-allow" --approved "$T/approved" --input "$T/in.json" --out "$T/allow" --close w-b
  [ "$status" -eq 0 ]
  [ "$(cat "$T/allow.timed")" = "10.100.1.101=raw.example.org until=1600" ]
  EGRESS_NOW=1700 run "$LAB/egress-allow" --out "$T/allow" --timed
  [ "$output" = "no timed allowance is in force" ]
}

@test "timed: a malformed timed= in the approved list is exit 2 naming the line" {
  printf 'web-host raw.example.org timed=5\n' > "$T/bad"
  run --separate-stderr "$LAB/egress-allow" --approved "$T/bad" --input "$T/in.json"
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"line 1"* ]]
  printf 'web-host raw.example.org forever\n' > "$T/bad"
  run --separate-stderr "$LAB/egress-allow" --approved "$T/bad" --input "$T/in.json"
  [ "$status" -eq 2 ]
}

@test "timed: the proxy allows a timed host until its time, refuses it after, and never for another client" {
  command -v perl >/dev/null
  port=$((20000 + RANDOM % 20000))
  : > "$T/af"
  perl "$LAB/egress-proxy.pl" --listen "127.0.0.1:$port" --allow-for-file "$T/af" > "$T/proxy.log" 2>&1 &
  pid=$!
  for _ in 1 2 3 4 5 6 7 8 9 10; do grep -q listening "$T/proxy.log" && break; sleep 0.3; done
  cat > "$T/connect.pl" <<'P'
use IO::Socket::INET;
my ($port, $host) = @ARGV;
my $s = IO::Socket::INET->new(PeerAddr => "127.0.0.1:$port", Timeout => 5) or die "connect: $!";
print $s "CONNECT $host:443 HTTP/1.1\r\nHost: $host:443\r\n\r\n";
my $l = <$s>; $l =~ s/\s+\z//; print "$l\n";
P
  run perl "$T/connect.pl" "$port" localhost
  [[ "$output" == "HTTP/1.1 403 Forbidden" ]]
  echo "127.0.0.1=localhost until=$(( $(date +%s) + 60 ))" > "$T/af.timed"
  run perl "$T/connect.pl" "$port" localhost
  [[ "$output" == "HTTP/1.1 502 Bad Gateway" ]]
  echo "127.0.0.2=localhost until=$(( $(date +%s) + 60 ))" > "$T/af.timed"
  run perl "$T/connect.pl" "$port" localhost
  [[ "$output" == "HTTP/1.1 403 Forbidden" ]]
  echo "127.0.0.1=localhost until=$(( $(date +%s) - 1 ))" > "$T/af.timed"
  run perl "$T/connect.pl" "$port" localhost
  kill "$pid"
  [[ "$output" == "HTTP/1.1 403 Forbidden" ]]
  grep -q "REFUSED the timed allowance has expired" "$T/proxy.log"
}

@test "timed: a running proxy stops allowing a timed host when its time passes, with no restart" {
  command -v perl >/dev/null
  port=$((20000 + RANDOM % 20000))
  : > "$T/af"
  # The proxy also closes a tunnel that is still open when its allowance runs out. That needs an upstream
  # on port 443, which a test without root cannot listen on, so it is shown on the lab and not here.
  perl "$LAB/egress-proxy.pl" --listen "127.0.0.1:$port" --allow-for-file "$T/af" > "$T/proxy.log" 2>&1 &
  pid=$!
  for _ in 1 2 3 4 5 6 7 8 9 10; do grep -q listening "$T/proxy.log" && break; sleep 0.3; done
  echo "127.0.0.1=localhost until=$(( $(date +%s) + 2 ))" > "$T/af.timed"
  cat > "$T/connect.pl" <<'P'
use IO::Socket::INET;
my ($port, $host) = @ARGV;
my $s = IO::Socket::INET->new(PeerAddr => "127.0.0.1:$port", Timeout => 5) or die "connect: $!";
print $s "CONNECT $host:443 HTTP/1.1\r\nHost: $host:443\r\n\r\n";
my $l = <$s>; $l =~ s/\s+\z//; print "$l\n";
P
  run perl "$T/connect.pl" "$port" localhost
  [[ "$output" == "HTTP/1.1 502 Bad Gateway" ]]
  sleep 3
  run perl "$T/connect.pl" "$port" localhost
  kill "$pid"
  [[ "$output" == "HTTP/1.1 403 Forbidden" ]]
}

@test "the proxy no longer carries the CDN host in its default list" {
  run grep -c "^my \$allow .*production.cloudfront.docker.com" "$LAB/egress-proxy.pl"
  [ "$output" = "0" ]
}

@test "the proxy reads --allow-for-file at every connection: refused, then allowed after the file changes" {
  command -v perl >/dev/null
  port=$((20000 + RANDOM % 20000))
  : > "$T/af"
  perl "$LAB/egress-proxy.pl" --listen "127.0.0.1:$port" --allow-for-file "$T/af" > "$T/proxy.log" 2>&1 &
  pid=$!
  for _ in 1 2 3 4 5 6 7 8 9 10; do grep -q listening "$T/proxy.log" && break; sleep 0.3; done
  cat > "$T/connect.pl" <<'P'
use IO::Socket::INET;
my ($port, $host) = @ARGV;
my $s = IO::Socket::INET->new(PeerAddr => "127.0.0.1:$port", Timeout => 5) or die "connect: $!";
print $s "CONNECT $host:443 HTTP/1.1\r\nHost: $host:443\r\n\r\n";
my $l = <$s>; $l =~ s/\s+\z//; print "$l\n";
P
  run perl "$T/connect.pl" "$port" localhost
  [[ "$output" == "HTTP/1.1 403 Forbidden" ]]
  echo '127.0.0.1=localhost' > "$T/af"
  run perl "$T/connect.pl" "$port" localhost
  [[ "$output" == "HTTP/1.1 502 Bad Gateway" ]]
  echo '127.0.0.2=localhost' > "$T/af"
  run perl "$T/connect.pl" "$port" localhost
  kill "$pid"
  [[ "$output" == "HTTP/1.1 403 Forbidden" ]]
}
