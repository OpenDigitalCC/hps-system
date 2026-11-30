#!/usr/bin/env perl
# Every define that writes holds the define lock (<definitions dir>/.define.lock) from its first check to
# the write, the operator's (hps-workload define, a workload with no tenant) as well as the tenant's, so
# HPS::Segment->remove, which checks under that lock that no stored definition names a segment, cannot
# interleave with it. A caller that already holds the lock passes it and it is not taken twice; a dry run
# writes nothing and takes none.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use POSIX qw(WNOHANG);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use TenantFixture;

my ($f, $wl, $tmp, $env) = TenantFixture::setup();
local @ENV{ keys %$env } = values %$env;
my $js = JSON::PP->new->canonical;

sub stored { return -e $wl->definition_path($_[0]) ? 1 : 0 }

# spawn($cmd, \@args, $name, \%def, $prefix): a command line tool in the background reading the definition on stdin
sub spawn {
    my ($bin, $args, $def, $prefix) = @_;
    open(my $in, '>', "$prefix.in") or die;
    print {$in} $js->encode($def);
    close $in;
    my $pid = fork() // die "fork: $!";
    if (!$pid) {
        open(STDIN, '<', "$prefix.in") or exit 99;
        open(STDOUT, '>', "$prefix.out") or exit 99;
        open(STDERR, '>', "$prefix.err") or exit 99;
        exec($^X, "-I$Bin/../lib/perl", "$Bin/../bin/$bin", @$args) or exit 99;
    }
    return $pid;
}

#--- the operator's define of a workload with no tenant waits for the lock
{
    my $def = TenantFixture::odef('op1', undef);
    ok(!exists $def->{tenant}, 'the definition has no tenant');
    my $lock = $wl->_define_lock;
    my $pid = spawn('hps-workload', [ 'define', 'op1' ], $def, "$tmp/op1");
    select(undef, undef, undef, 1.5);
    is(waitpid($pid, WNOHANG), 0, 'an operator define waits while the define lock is held');
    ok(!stored('op1'), 'and has stored nothing');
    undef $lock;
    waitpid($pid, 0);
    is($? >> 8, 0, 'once the lock is released it completes') or diag TenantFixture::slurp("$tmp/op1.err");
    ok(stored('op1'), 'and stores');
}

#--- the lock is held across the write: a segment removal that holds it sees the define wait, never half of it
{
    my $def = TenantFixture::odef('op2', undef);
    my $lock = $wl->_define_lock;    # what HPS::Segment->remove holds while it checks and writes the layout
    my $pid = spawn('hps-workload', [ 'define', 'op2' ], $def, "$tmp/op2");
    select(undef, undef, undef, 1.0);
    ok(!stored('op2'), 'while the lock is held nothing is stored, so the check of the remover cannot miss it');
    undef $lock;
    waitpid($pid, 0);
    ok(stored('op2'), 'it is stored after');
}

#--- a dry run writes nothing and takes no lock
{
    my $def = TenantFixture::odef('op3', undef);
    my $lock = $wl->_define_lock;
    my $pid = spawn('hps-workload', [ 'define', 'op3', '--dry-run' ], $def, "$tmp/op3");
    my $done = 0;
    for (1 .. 20) { select(undef, undef, undef, 0.25); if (waitpid($pid, WNOHANG) == $pid) { $done = 1; last } }
    ok($done, 'a dry run is not held up by the lock');
    ok(!stored('op3'), 'and writes nothing');
    undef $lock;
}

#--- a caller that holds the lock passes it: not taken a second time (a second flock on another handle would wait for itself)
{
    my $def = TenantFixture::odef('op4', undef);
    my $lock = $wl->_define_lock;
    my $r = eval {
        local $SIG{ALRM} = sub { die "deadlock\n" };
        alarm 10;
        my $x = $wl->define('op4', $js->encode($def), lock => $lock);
        alarm 0;
        $x;
    };
    ok($r && $r->{written}, 'define with lock => handle completes while the caller holds it') or diag $@;
    ok(stored('op4'), 'and stores');
    undef $lock;
}

#--- the tenant's own define still takes the lock through hps-tenant, once
{
    TenantFixture::alloc($f, 'acme', @{[]});
    my $lock = $wl->_define_lock;
    my $pid = spawn('hps-tenant', [ 'acme', 'define', 'web' ], TenantFixture::tdef('web'), "$tmp/web");
    select(undef, undef, undef, 1.5);
    is(waitpid($pid, WNOHANG), 0, 'a tenant define waits for the lock too');
    undef $lock;
    waitpid($pid, 0);
    is($? >> 8, 0, 'and completes once it is free') or diag TenantFixture::slurp("$tmp/web.err");
    ok(stored('web'), 'and stores');
}

#--- an unlocked define leaves the lock free for the next
{
    my $r = $wl->define('op5', $js->encode(TenantFixture::odef('op5', undef)));
    ok($r->{written}, 'a define with no caller lock takes and releases its own');
    my $lock = $wl->_define_lock;
    ok($lock, 'the lock is free afterwards');
}

done_testing;
