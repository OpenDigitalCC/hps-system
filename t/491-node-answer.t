#!/usr/bin/env perl
# HPS::NodeAnswer: the one reading of a node's answer for a script it does not have. The real wording of the dispatcher (seen on
# the lab, 3 December 2026) is fed to the shared matcher and to the three subs that used to carry their own copy.
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::NodeAnswer;
use HPS::Workload;
use HPS::Workload::Migrate;
use HPS::CarryIn;

my $REAL = 'script not permitted: not in scripts.conf';
my %subs = (
    'HPS::NodeAnswer::script_absent' => \&HPS::NodeAnswer::script_absent,
    'HPS::Workload::_script_absent'  => \&HPS::Workload::_script_absent,
    'HPS::Workload::Migrate::_absent' => \&HPS::Workload::Migrate::_absent,
    'HPS::CarryIn::_absent'          => \&HPS::CarryIn::_absent,
);
for my $name (sort keys %subs) {
    my $f = $subs{$name};
    is($f->({ rc => 1, stdout => '', stderr => "$REAL\n" }), 1, "$name: the dispatcher's wording on stderr, exit 1");
    is($f->({ rc => 1, stdout => "$REAL\n", stderr => '' }), 1, "$name: the same wording on stdout");
    is($f->({ rc => 1, stdout => '', stderr => "+ set -x\n$REAL\n" }), 1, "$name: after a trace line");
    is($f->({ rc => 0, stdout => '', stderr => "$REAL\n" }), 0, "$name: exit 0 is never absent");
    is($f->({ rc => 1, stdout => '', stderr => "[mirror-grow] refused: not enough room\n" }), 0, "$name: a script's own refusal is not absent");
    is($f->({ rc => 3, stdout => "VM-NIC x\n", stderr => "not found\n" }), 0, "$name: a script that printed something is not absent on 'not found'");
    is($f->({ rc => 1, stdout => '', stderr => "ctrl-exec: script 'x' is not allowed on this agent\n" }), 1, "$name: the older runners' wording still counts");
}

done_testing;
