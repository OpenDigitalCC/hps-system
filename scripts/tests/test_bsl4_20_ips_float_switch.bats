#!/usr/bin/env bats
bats_require_minimum_version 1.5.0
#
# The switch, the rank and the hold of the floating boot server (docs/adr/0013-the-boot-server-floats.md, piece 3): the layer script
# bootstrap-ips-float (a dry run unless --apply, one option at a time, bootstrap.conf kept as bootstrap.conf.prev), init that leaves the start
# of hps-ips.service to the float daemon when IPS_FLOAT=on, the allowlist, and the issue rules for ips-takeover and ips-lone-no-router.

load bsl2_helpers

setup() {
  bsl2_setup
  S="$ROOT/bootstrap/scripts/bootstrap-ips-float"
  export HPS_IPSCMD_NO_ROOT_CHECK=1 HPS_IPSCMD_STATE_MOUNTED=1 HPS_IPS_DIR="$TEST_DIR/state"
  mkdir -p "$HPS_IPS_DIR"
  printf '%s\n' '# the host' 'IPS_ADDRESS=192.0.2.5' 'HOST_NAME=bsl1' 'IPS_IMAGE=hps-ips:1' 'STATE_MOUNT=/var/lib/hps-ips' > "$TEST_DIR/persist/bootstrap.conf"
  cp "$TEST_DIR/persist/bootstrap.conf" "$TEST_DIR/conf.orig"
}

teardown() { bsl2_teardown; }

@test "the script is executable and is in the allowlist of the layer" {
  [ -x "$S" ]
  grep -qx 'bootstrap-ips-float profile=bootstrap' "$ROOT/bootstrap/allowlist"
}

@test "--enable is a dry run unless --apply: it says what it would set and writes nothing" {
  run bash "$S" --enable
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"IPS-FLOAT switch=on was-switch=off dry-run"* ]]
  [[ "$output" == *"DRY-RUN nothing was changed"* ]]
  cmp "$TEST_DIR/persist/bootstrap.conf" "$TEST_DIR/conf.orig"
  [ ! -e "$TEST_DIR/persist/bootstrap.conf.prev" ]
}

@test "--enable --apply sets IPS_FLOAT=on, keeps the old file and every other line; --disable --apply sets it off again" {
  run bash "$S" --enable --apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"IPS-FLOAT switch=on was-switch=off"* ]]
  [[ "$output" == *"init no longer starts hps-ips.service"* ]]
  grep -qx 'IPS_FLOAT=on' "$TEST_DIR/persist/bootstrap.conf"
  cmp "$TEST_DIR/persist/bootstrap.conf.prev" "$TEST_DIR/conf.orig"
  grep -qx '# the host' "$TEST_DIR/persist/bootstrap.conf"
  grep -qx 'IPS_IMAGE=hps-ips:1' "$TEST_DIR/persist/bootstrap.conf"
  run bash "$S" --disable --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"IPS-FLOAT switch=off was-switch=on"* ]]
  grep -qx 'IPS_FLOAT=off' "$TEST_DIR/persist/bootstrap.conf"
  [ "$(grep -c '^IPS_FLOAT=' "$TEST_DIR/persist/bootstrap.conf")" -eq 1 ]
}

@test "--rank N sets IPS_FLOAT_RANK for 1 to 999 and refuses the rest before writing" {
  run bash "$S" --rank 7
  [ "$status" -eq 0 ]
  [[ "$output" == *"IPS-FLOAT rank=7 was-rank=100 dry-run"* ]]
  cmp "$TEST_DIR/persist/bootstrap.conf" "$TEST_DIR/conf.orig"
  run bash "$S" --rank 7 --apply
  [ "$status" -eq 0 ]
  grep -qx 'IPS_FLOAT_RANK=7' "$TEST_DIR/persist/bootstrap.conf"
  run bash "$S" --rank 999 --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"rank=999 was-rank=7"* ]]
  run bash "$S" --rank 1 --apply
  [ "$status" -eq 0 ]
  grep -qx 'IPS_FLOAT_RANK=1' "$TEST_DIR/persist/bootstrap.conf"
  cp "$TEST_DIR/persist/bootstrap.conf" "$TEST_DIR/conf.before"
  for bad in 0 1000 -1 abc 07 ''; do
    run bash "$S" --rank "$bad" --apply
    [ "$status" -eq 3 ] || { echo "rank '$bad' exit $status: $output"; return 1; }
    [[ "$output" == *"--rank is a whole number from 1 to 999"* ]]
  done
  cmp "$TEST_DIR/persist/bootstrap.conf" "$TEST_DIR/conf.before"
}

@test "--hold makes the mark on the state volume, --release removes it; each a dry run unless --apply" {
  run bash "$S" --hold
  [ "$status" -eq 0 ]
  [[ "$output" == *"IPS-FLOAT hold=yes was-hold=no dry-run"* ]]
  [ ! -e "$HPS_IPS_DIR/float.hold" ]
  run bash "$S" --hold --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"IPS-FLOAT hold=yes was-hold=no"* ]]
  [[ "$output" == *"a container that runs is not stopped"* ]]
  [ -f "$HPS_IPS_DIR/float.hold" ]
  [ -z "$(ls -A "$HPS_IPS_DIR" | grep 'float.hold.new' || true)" ]
  run bash "$S" --release
  [[ "$output" == *"IPS-FLOAT hold=no was-hold=yes dry-run"* ]]
  [ -f "$HPS_IPS_DIR/float.hold" ]
  run bash "$S" --release --apply
  [ "$status" -eq 0 ]
  [ ! -e "$HPS_IPS_DIR/float.hold" ]
  # nothing of bootstrap.conf is touched by the mark
  cmp "$TEST_DIR/persist/bootstrap.conf" "$TEST_DIR/conf.orig"
  run bash "$S" --release --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"hold=no was-hold=no"* ]]
}

@test "refusals: the state volume not mounted for the mark, no deployment, no boot server image" {
  HPS_IPSCMD_STATE_MOUNTED=0 run bash "$S" --hold --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"the state volume is not mounted"* ]]
  [ ! -e "$HPS_IPS_DIR/float.hold" ]
  rm -f "$TEST_DIR/persist/bootstrap.conf"
  run bash "$S" --enable --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"no bootstrap.conf"* ]]
  printf '%s\n' 'IPS_ADDRESS=192.0.2.5' 'HOST_NAME=bsl1' > "$TEST_DIR/persist/bootstrap.conf"
  run bash "$S" --enable --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"names no boot server image"* ]]
  run ! grep -q IPS_FLOAT "$TEST_DIR/persist/bootstrap.conf"
}

@test "usage: one option at a time, and one is needed (exit 2, nothing written)" {
  run bash "$S" --apply
  [ "$status" -eq 2 ]
  run bash "$S" --enable --disable
  [ "$status" -eq 2 ]
  run bash "$S" --hold --rank 5
  [ "$status" -eq 2 ]
  run bash "$S" --bogus
  [ "$status" -eq 2 ]
  run bash "$S" --rank
  [ "$status" -eq 2 ]
  cmp "$TEST_DIR/persist/bootstrap.conf" "$TEST_DIR/conf.orig"
}

@test "init leaves the start of hps-ips.service to the float daemon when bootstrap.conf says IPS_FLOAT=on, and only then" {
  awk '/^conf_float_on\(\)/' "$ROOT/bootstrap/init" > "$TEST_DIR/fn.sh"
  [ -s "$TEST_DIR/fn.sh" ]
  source "$TEST_DIR/fn.sh"
  export HPS_PERSIST="$TEST_DIR/persist"
  run ! conf_float_on
  printf 'IPS_FLOAT=on\n' > "$HPS_PERSIST/bootstrap.conf"
  conf_float_on
  printf 'IPS_FLOAT="on"\n' > "$HPS_PERSIST/bootstrap.conf"
  conf_float_on
  printf 'IPS_FLOAT=off\n' > "$HPS_PERSIST/bootstrap.conf"
  run ! conf_float_on
  printf 'IPS_FLOAT=onward\n' > "$HPS_PERSIST/bootstrap.conf"
  run ! conf_float_on
  printf 'IPS_FLOAT_RANK=on\n' > "$HPS_PERSIST/bootstrap.conf"
  run ! conf_float_on
  # step_services: the unit is in the list only in the branch where the switch is not on; the float daemon is started in both
  awk '/^step_services\(\)/,/^}/' "$ROOT/bootstrap/init" > "$TEST_DIR/step_services"
  grep -A6 'if conf_float_on; then' "$TEST_DIR/step_services" | grep -q 'hps-ips.service is started by the float daemon'
  [ "$(grep -c 'units+=(hps-ips.service)' "$TEST_DIR/step_services")" -eq 1 ]
  grep -B1 'units+=(hps-ips.service)' "$TEST_DIR/step_services" | grep -q 'else'
  grep -q 'run systemctl start --no-block hps-ips-float.service' "$TEST_DIR/step_services"
}

@test "the float daemon is followed by the layer's log forward and its lines are matched by the issue rules" {
  grep -q "hps-ips hps-ips-float hps-bridges" "$ROOT/bootstrap/lib/hps-log-forward"
  run perl -I"$ROOT/lib/perl" -MHPS::IssueWatch -MHPS::Issues -e '
    my $rules = HPS::IssueWatch::load_rules("$ARGV[0]/lib/hps-issue-rules.conf");
    my @tests = (
      "[hps-ips-float] HPS-ISSUE open kind=ips-takeover host=bsl2 from=bsl1 generation_from=40 generation_to=40 seconds=22 severity=warning",
      "[hps-ips-float] HPS-ISSUE open kind=ips-lone-no-router host=bsl2 severity=warning",
      "[hps-ips-float] HPS-ISSUE resolve kind=ips-lone-no-router host=bsl2",
    );
    for my $m (@tests) {
      my ($a) = HPS::IssueWatch::match($rules, { host => "bsl2", tag => "hps-ips-float", message => $m });
      print join(" ", $a->{action}, $a->{kind}, $a->{severity}, HPS::Issues::make_key($a->{kind}, $a->{fields}, @{ $a->{key_fields} })), "\n";
    }' "$ROOT"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "${lines[0]}" == "open ips-takeover warning ips-takeover:bsl2:bsl1" ]
  [ "${lines[1]}" == "open ips-lone-no-router warning ips-lone-no-router:bsl2" ]
  [ "${lines[2]}" == "resolve ips-lone-no-router warning ips-lone-no-router:bsl2" ]
}

@test "hps-bootstrap ips-float --enable --apply records the host key ips_float on after the layer script succeeded, --disable --apply off; a dry run and a failure write nothing" {
  cat > "$TEST_DIR/enable.pl" <<'PERL'
use strict; use warnings;
use File::Path qw(make_path);
use HPS::Registry; use HPS::Bootstrap::Deploy;
{ package R; sub new { bless { rc => $_[1], n => 0 }, $_[0] } sub call { my ($s, %a) = @_; $s->{n}++; return { rc => $s->{rc}, stdout => '', stderr => '' } } }
my ($base) = @ARGV;
make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts");
my $reg = HPS::Registry->new(config_base => $base, system_registry => "$base/system.db");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
my $m = '525400000021';
$reg->host_set($m, TYPE => 'BSL'); $reg->host_set($m, HOSTNAME => 'bsl9');
my $val = sub { my $v = eval { $reg->host_get($m, 'ips_float') }; defined $v ? $v : 'unset' };
my $d = HPS::Bootstrap::Deploy->new(registry => $reg, runner => R->new(0), resources => "$base/none");
$d->ips_float(host => 'bsl9', enable => 1);
print "dry-run: ", $val->(), "\n";
$d->ips_float(host => 'bsl9', enable => 1, apply => 1);
print "enable: ", $val->(), "\n";
$d->ips_float(host => 'bsl9', disable => 1, apply => 1);
print "disable: ", $val->(), "\n";
my $f = HPS::Bootstrap::Deploy->new(registry => $reg, runner => R->new(1), resources => "$base/none");
my $r = $f->ips_float(host => 'bsl9', enable => 1, apply => 1);
print "failed script: rc=$r->{rc} ", $val->(), "\n";
PERL
  run perl -I"$ROOT/lib/perl" "$TEST_DIR/enable.pl" "$TEST_DIR/cfg"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "${lines[0]}" == "dry-run: unset" ]
  [ "${lines[1]}" == "enable: on" ]
  [ "${lines[2]}" == "disable: off" ]
  [ "${lines[3]}" == "failed script: rc=1 off" ]
}

@test "ips-op takes the daemon's direct form for the one command hps-state thaw and nothing else, and its policy otherwise" {
  grep -q 'HPS_IPSOP_FLOAT_THAW' "$ROOT/bootstrap/scripts/ips-op"
  grep -q 'HPS_IPSOP_FLOAT_THAW=1' "$ROOT/bootstrap/scripts/hps-ips-float"
  printf '%s\n' 'HOST_NAME=bsl1' 'STATE_MOUNT=/var/lib/hps-ips' 'IPS_OP=no' > "$TEST_DIR/persist/bootstrap.conf"
  export HPS_PERSIST="$TEST_DIR/persist"
  run env HPS_IPSOP_FLOAT_THAW=1 bash "$ROOT/bootstrap/scripts/ips-op" hps-issues list
  [ "$status" -eq 3 ]
  [[ "$output" == *"allows the command 'hps-state thaw' only"* ]]
  run env HPS_IPSOP_FLOAT_THAW=1 bash "$ROOT/bootstrap/scripts/ips-op" hps-state thaw extra
  [ "$status" -eq 3 ]
  run bash "$ROOT/bootstrap/scripts/ips-op" hps-state thaw
  [ "$status" -eq 3 ]
  [[ "$output" == *"operator verbs are not allowed on this host"* ]]
}

@test "the marker ips-move-frozen opens an issue keyed by host" {
  run perl -I"$ROOT/lib/perl" -MHPS::IssueWatch -MHPS::Issues -e '
    my $rules = HPS::IssueWatch::load_rules("$ARGV[0]/lib/hps-issue-rules.conf");
    my ($a) = HPS::IssueWatch::match($rules, { host => "bsl2", tag => "hps-ips-float", message => "[hps-ips-float] HPS-ISSUE open kind=ips-move-frozen host=bsl2 generation=41 tries=10 severity=warning" });
    print join(" ", $a->{action}, $a->{kind}, $a->{severity}, HPS::Issues::make_key($a->{kind}, $a->{fields}, @{ $a->{key_fields} })), "\n";' "$ROOT"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "${lines[0]}" == "open ips-move-frozen warning ips-move-frozen:bsl2" ]
}

@test "the daemon logs one marker line for each event: the takeover and the lone host with no router" {
  D="$ROOT/bootstrap/scripts/hps-ips-float"
  [ "$(grep -c 'HPS-ISSUE open kind=ips-takeover' "$D")" -eq 1 ]
  [ "$(grep -c 'HPS-ISSUE open kind=ips-lone-no-router' "$D")" -eq 1 ]
  [ "$(grep -c 'HPS-ISSUE resolve kind=ips-lone-no-router' "$D")" -eq 1 ]
}
