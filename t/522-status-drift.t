#!/usr/bin/env perl
# `status` shows drift by field: where the stored definition and the running machine differ, one line per field
# `waits for next start: <field> <running> -> <defined>`, the running value from the node where it reports it (memory and vcpus from
# virsh dominfo, the cards from the NIC lines) and from the record where it does not (disk sizes).
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use EditFixture;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };
my ($f, $wl, $sim) = EditFixture::setup();
EditFixture::running($wl, 'web');
sub drift_of { my ($st) = @_; return [ map { "$_->{field}: $_->{running} -> $_->{defined} ($_->{source})" } @{ ((grep { $_->{vm} eq 'web-vm' } @{ $st->{vms} })[0]{drift}) // [] } ] }

# no difference: no line
my $st = $wl->run('status', 'web');
is_deeply(drift_of($st), [], 'a machine as defined: no drift');
ok(!exists $st->{vms}[0]{waits_for_next_start}, 'and no waits_for_next_start');

# memory and vcpus edited: NEXT START, with the values the node reports
my $was = MoveFixture::def_of($wl, 'web')->{vms}[0];
EditFixture::edit($wl, 'web', sub { $_[0]{vms}[0]{memory_mib} = $was->{memory_mib} + 512; $_[0]{vms}[0]{vcpus} = $was->{vcpus} + 1 });
$st = $wl->run('status', 'web');
is_deeply(drift_of($st), [ 'memory: ' . $was->{memory_mib} . ' -> ' . ($was->{memory_mib} + 512) . ' (node)', 'vcpus: ' . $was->{vcpus} . ' -> ' . ($was->{vcpus} + 1) . ' (node)' ], 'memory and vcpus: running (from the node) -> defined');
is_deeply($st->{vms}[0]{waits_for_next_start}, [ 'memory', 'vcpus' ], 'the field names stay as they were');

# a node that does not report them: the record's figures, said to be from the record
$sim->{info} = {};
$st = $wl->run('status', 'web');
like(join('|', @{ drift_of($st) }), qr/memory: \d+ -> \d+ \(record\)/, 'a node that reports no memory: the record\'s, marked as such');

# a card on another segment than the definition says
my ($f2, $wl2, $sim2) = EditFixture::setup();
EditFixture::running($wl2, 'web');
$sim2->{cards}{ MoveFixture::mac($f2, 'ca') . ' web-vm' }[0]{bridge} = 'br-db';
$st = $wl2->run('status', 'web');
is_deeply(drift_of($st), [ 'card 0 segment: db -> mgmt (node)' ], 'a card on another segment: by field, by net name');

# a recorded disk size differs from the definition's
my ($f3, $wl3, $sim3) = EditFixture::setup();
EditFixture::running($wl3, 'web');
my $rec = MoveFixture::rec_of($f3, 'web');
my ($dn) = keys %{ $rec->{vms}{'web-vm'}{disks} };
$rec->{vms}{'web-vm'}{disks}{$dn}{remote}[0]{size} = '5G';
$f3->{reg}->cluster_set('lab', 'workload_web', JSON::PP->new->canonical->encode($rec));
$st = $wl3->run('status', 'web');
like(join('|', @{ drift_of($st) }), qr/disk \Q$dn\E size: 5G -> \S+ \(record\)/, 'a disk size: the record\'s, said to be the record\'s');

done_testing;
