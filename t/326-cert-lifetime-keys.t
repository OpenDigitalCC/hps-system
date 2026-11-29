#!/usr/bin/env perl
# The ctrl-exec certificate lifetime keys (docs/LOGGING.md "ctrl-exec maintenance"):
# catalogue entry (optional, empty default), validation (whole days 1..3650) and the
# registry key table. The write to ctrl-exec.conf is tested in
# scripts/tests/test_cert_lifetime_keys.bats.
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::ClusterConfig;
use HPS::Registry::Keys;

my @keys = qw(ctrl_exec_cert_days ctrl_exec_cert_renewal_days ctrl_exec_cert_overlap_days);
my %q = map { $_->{key} => $_ } HPS::ClusterConfig::questions();

for my $k (@keys) {
    ok($q{$k}, "$k: in the catalogue");
    is($q{$k}{default}, '', "$k: no default");
    ok(!$q{$k}{required}, "$k: optional");
    my $v = sub { HPS::ClusterConfig::validate_value($q{$k}, $_[0]) };
    ok(!defined $v->('1'), "$k: 1 accepted");
    ok(!defined $v->('3650'), "$k: 3650 accepted");
    ok(!defined $v->(''), "$k: empty accepted (unset)");
    ok(defined $v->('0'), "$k: 0 refused");
    ok(defined $v->('3651'), "$k: 3651 refused");
    ok(defined $v->('ten'), "$k: text refused");
    ok(defined $v->('1.5'), "$k: fraction refused");
    is(HPS::Registry::Keys::type_of("cluster", $k), "int", "$k: in the registry key table as int");
}

done_testing;
