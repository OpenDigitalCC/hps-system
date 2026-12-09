#!/usr/bin/env perl
# Every writer of a stored definition holds the define lock (<definitions dir>/.define.lock) from its read to its
# write, as define does (t/362): hps-workload set-class, set --tenant and set (the network fields and the per-VM
# and per-disk fields, HPS::Workload::Net::set_net). A caller that already holds the lock passes it and it is not
# taken twice; a dry run writes nothing and takes none.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use POSIX qw(WNOHANG);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use TenantFixture;
use HPS::Workload::Net;

my ($f, $wl, $tmp, $env) = TenantFixture::setup();
local @ENV{ keys %$env } = values %$env;
my $js = JSON::PP->new->canonical;

$wl->define('w1', $js->encode(TenantFixture::odef('w1', undef)));

sub stored { my $raw = $js->decode(TenantFixture::slurp($wl->definition_path($_[0]))); return $raw }

# spawn(\@args, $prefix): hps-workload in the background
sub spawn {
    my ($args, $prefix) = @_;
    my $pid = fork() // die "fork: $!";
    if (!$pid) {
        open(STDIN, '<', '/dev/null') or exit 99;
        open(STDOUT, '>', "$prefix.out") or exit 99;
        open(STDERR, '>', "$prefix.err") or exit 99;
        exec($^X, "-I$Bin/../lib/perl", "$Bin/../bin/hps-workload", @$args) or exit 99;
    }
    return $pid;
}

# held($label, \@args, sub { the change is in the stored definition }): the verb waits for the lock, writes nothing
# meanwhile, completes when it is released.
sub waits {
    my ($label, $args, $changed, $prefix) = @_;
    my $lock = $wl->_define_lock;
    my $pid = spawn($args, "$tmp/$prefix");
    select(undef, undef, undef, 1.5);
    is(waitpid($pid, WNOHANG), 0, "$label waits while the define lock is held");
    ok(!$changed->(), "$label has written nothing meanwhile");
    undef $lock;
    waitpid($pid, 0);
    is($? >> 8, 0, "$label completes once the lock is released") or diag TenantFixture::slurp("$tmp/$prefix.err");
    ok($changed->(), "$label writes after");
}

waits('set-class', [ 'set-class', 'w1', '3' ], sub { (stored('w1')->{class} // '') eq '3' }, 'c');
waits('set --tenant', [ 'set', 'w1', '--tenant', 'acme' ], sub { (stored('w1')->{tenant} // '') eq 'acme' }, 't');
waits('set --flavour', [ 'set', 'w1', '--flavour', 'plain' ], sub { (stored('w1')->{flavour} // '') eq 'plain' }, 'n');
waits('set --priority', [ 'set', 'w1', '--priority', '2' ], sub { (stored("w1")->{vms}[0]{priority} // "") eq "2" }, 'p');

#--- a dry run takes no lock
{
    my $lock = $wl->_define_lock;
    for my $args ([ 'set-class', 'w1', '4', '--dry-run' ], [ 'set', 'w1', '--tenant', 'other', '--dry-run' ], [ 'set', 'w1', '--flavour', 'x', '--dry-run' ]) {
        my $pid = spawn($args, "$tmp/dry");
        my $done = 0;
        # 30 s: a dry run that waited for the lock would never end here; 5 s was too short on a loaded gate machine
        for (1 .. 120) { select(undef, undef, undef, 0.25); if (waitpid($pid, WNOHANG) == $pid) { $done = 1; last } }
        ok($done, "a dry run '@$args[0,2]' is not held up by the lock");
    }
    is(stored('w1')->{class}, 3, 'and changed nothing');
    undef $lock;
}

#--- a caller that holds the lock passes it: not taken a second time
{
    my $lock = $wl->_define_lock;
    my $ok = eval {
        local $SIG{ALRM} = sub { die "deadlock\n" };
        alarm 10;
        $wl->set_class('w1', 2, lock => $lock);
        $wl->set_tenant('w1', 'acme2', lock => $lock);
        HPS::Workload::Net::set_net($wl, 'w1', priority => '4', lock => $lock);
        alarm 0;
        1;
    };
    ok($ok, 'set_class, set_tenant and set_net with lock => handle complete while the caller holds it') or diag $@;
    is(stored('w1')->{class}, 2, 'and write');
    undef $lock;
}

#--- an unlocked call takes and releases its own
{
    $wl->set_class('w1', 1);
    my $lock = $wl->_define_lock;
    ok($lock, 'the lock is free after set_class');
    undef $lock;
    HPS::Workload::Net::set_net($wl, 'w1', priority => '5');
    $lock = $wl->_define_lock;
    ok($lock, 'and after set_net');
}

done_testing;
