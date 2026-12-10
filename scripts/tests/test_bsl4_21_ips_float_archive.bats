#!/usr/bin/env bats
bats_require_minimum_version 1.5.0
#
# The meeting of two active instances and the returning instance (docs/adr/0013-the-boot-server-floats.md, piece 5), the parts that need no daemon:
# `hps-bootstrap ips-float HOST` lists the archives (ips-float of the layer: name, generation, size, whether a report exists), the issue rule for
# ips-met, the cluster keys ips_meeting_rule and ips_state_keep_archives, and that the layer carries the module. The daemon itself is t/590-float-meeting.t.

load bsl2_helpers

setup() {
  bsl2_setup
  S="$ROOT/bootstrap/scripts/ips-float"
  export HPS_FLOAT_TABLE="$TEST_DIR/float.json"
  export HPS_FLOAT_SYSTEMCTL="$TEST_DIR/systemctl"
  printf '#!/bin/sh\necho active\n' > "$HPS_FLOAT_SYSTEMCTL"
  chmod +x "$HPS_FLOAT_SYSTEMCTL"
  export HPS_IPS_DIR="$TEST_DIR/state"
  mkdir -p "$HPS_IPS_DIR/archive/20261210T091500Z-gen12" "$HPS_IPS_DIR/archive/20261210T101500Z-gen15" "$HPS_IPS_DIR/archive/20260101T000000Z-gen3"
  printf 'host=bsl1\ngeneration=12\nwinner=bsl2\nwinner_generation=15\nhow=meeting\nrule=auto\narchived=2026-12-10T09:15:00Z\nsize=2048\nresources=kept\n' > "$HPS_IPS_DIR/archive/20261210T091500Z-gen12.meta"
  printf 'host=bsl1\ngeneration=15\nwinner=bsl2\nwinner_generation=16\nhow=returning\nrule=auto\narchived=2026-12-10T10:15:00Z\nsize=4096\nresources=none\n' > "$HPS_IPS_DIR/archive/20261210T101500Z-gen15.meta"
  printf '# report\n' > "$HPS_IPS_DIR/archive/20261210T091500Z-gen12.diff"
}

teardown() { bsl2_teardown; }

@test "ips-float lists the archives, oldest first, with generation, size and whether a report exists" {
  run perl "$S"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"float: archives 3"* ]]
  [[ "$output" == *"float: archive 20260101T000000Z-gen3 generation 3 size unknown diff no (made by hps-state archive)"* ]]
  [[ "$output" == *"float: archive 20261210T091500Z-gen12 generation 12 size 2048 diff yes"* ]]
  [[ "$output" == *"float: archive 20261210T101500Z-gen15 generation 15 size 4096 diff no"* ]]
  first=$(grep -n 'float: archive 2026010' <<< "$output" | cut -d: -f1)
  last=$(grep -n 'float: archive 20261210T10' <<< "$output" | cut -d: -f1)
  [ "$first" -lt "$last" ]
}

@test "ips-float --json carries the archives" {
  run perl "$S" --json
  [ "$status" -eq 0 ]
  run perl -MJSON::PP -e 'local $/; my $d = decode_json(<STDIN>); print join(",", map { "$_->{name}:$_->{generation}:$_->{diff}" } @{ $d->{archives} }), "\n"' <<< "$output"
  [ "$status" -eq 0 ]
  [ "$output" == "20260101T000000Z-gen3:3:no,20261210T091500Z-gen12:12:yes,20261210T101500Z-gen15:15:no" ]
}

@test "with no archive directory the list is empty and says so" {
  rm -rf "$HPS_IPS_DIR/archive"
  run perl "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"float: archives 0"* ]]
}

@test "the state volume is read from the table of the daemon when there is one" {
  unset HPS_IPS_DIR
  printf '{"state":"%s","role":"warm","interval":2,"updated":%s,"peers":[]}\n' "$TEST_DIR/state" "$(date +%s)" > "$HPS_FLOAT_TABLE"
  run perl "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"float: archives 3"* ]]
}

@test "the issue rule for ips-met keys it by host and archive, and a marker line of the daemon matches it" {
  run perl -I"$ROOT/lib/perl" -MHPS::IssueWatch -MHPS::Issues -e '
    my $rules = HPS::IssueWatch::load_rules("$ARGV[0]/lib/hps-issue-rules.conf");
    my $m = "[hps-ips-float] HPS-ISSUE open kind=ips-met host=bsl1 with=bsl2 how=meeting generation_own=12 generation_with=15 archive=/var/lib/hps-ips/archive/20261210T091500Z-gen12 severity=warning";
    my ($a) = HPS::IssueWatch::match($rules, { host => "bsl1", tag => "hps-ips-float", message => $m });
    print join(" ", $a->{action}, $a->{kind}, $a->{severity}, HPS::Issues::make_key($a->{kind}, $a->{fields}, @{ $a->{key_fields} })), "\n";' "$ROOT"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "${lines[0]}" == "open ips-met warning ips-met:bsl1:/var/lib/hps-ips/archive/20261210T091500Z-gen12" ]
}

@test "the daemon logs one marker line of ips-met, in the one function that archives" {
  D="$ROOT/bootstrap/scripts/hps-ips-float"
  [ "$(grep -c 'HPS-ISSUE open kind=ips-met' "$D")" -eq 1 ]
  [ "$(grep -c 'archive_and_report(' "$D")" -ge 3 ]
}

@test "the layer carries HPS::Float::Archive and the receiver holds the set rules it uses" {
  grep -qx 'HPS::Float::Archive' "$ROOT/bootstrap/perl-modules"
  [ -r "$ROOT/lib/perl/HPS/Float/Archive.pm" ]
  grep -q '^sub in_set' "$ROOT/lib/perl/HPS/State/Receive.pm"
  [ "$(grep -E '^use HPS::' "$ROOT/lib/perl/HPS/Float/Archive.pm" | grep -vc 'HPS::State::Receive' || true)" -eq 0 ]
}

@test "ips_meeting_rule and ips_state_keep_archives are catalogued, with their defaults, and documented" {
  run perl "$ROOT/bin/hps-registry-keys" --list
  [ "$status" -eq 0 ]
  [[ "$output" == *"cluster ips_meeting_rule string"* ]]
  [[ "$output" == *"cluster ips_state_keep_archives int"* ]]
  grep -q '`ips_meeting_rule`' "$ROOT/docs/CLUSTER-CONFIG.md"
  grep -q '`ips_meeting_rule`' "$ROOT/docs/REGISTRY-KEYS.md"
}
