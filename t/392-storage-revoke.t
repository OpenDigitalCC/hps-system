#!/usr/bin/env perl
# HPS::Storage revoke: one initiator removed from a target (iscsi-revoke), the second half of a hand-over. It is refused
# while the record of storage_exports names that initiator for the target (admit the other first), it never changes the
# record, and it checks the names.
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;

my $f = StorageFixture::setup();
my $st = $f->{mk}->();
my $mac = $StorageFixture::MAC;
my ($iqn, $a, $b) = ('iqn.2026-11.hps.lab:sch-001:web-root', 'iqn.2026-11.hps.lab:ca', 'iqn.2026-11.hps.lab:cb');
sub err_of { my $c = shift; eval { $c->(); 1 } and return; return $@ }

ok((grep { $_ eq 'revoke' } HPS::Storage->ops), 'revoke is an op');
$f->{reg}->host_set($mac, 'storage_exports', [ { zvol => 'lab/enc/vm/web-root', iqn => $iqn, initiator => $a, portal => '192.0.2.11' } ]);
my $e = err_of(sub { $st->plan('revoke', iqn => $iqn, initiator => $a) });
is($e->kind, 'refused', 'the initiator the record names: refused');
like($e->message, qr/admit the other initiator with export first, then revoke this one/, 'and the message says what to do');
my $p = $st->plan('revoke', iqn => $iqn, initiator => $b);
is_deeply([ map { $_->{script} } @$p ], ['iscsi-revoke'], 'another initiator: one step, iscsi-revoke');
is_deeply($p->[0]{args}, [ $iqn, '--initiator', $b ], 'its arguments are the target and the initiator');
$st->run('revoke', iqn => $iqn, initiator => $b);
is($f->{ce}{calls}[-1]{script}, 'iscsi-revoke', 'run calls the node script');
is($f->{reg}->host_get_json($mac, 'storage_exports')->[0]{initiator}, $a, 'the record is not changed');
is(err_of(sub { $st->plan('revoke', initiator => $b) })->kind, 'usage', 'no iqn: usage');
is(err_of(sub { $st->plan('revoke', iqn => $iqn) })->kind, 'usage', 'no initiator: usage');
is(err_of(sub { $st->plan('revoke', iqn => 'bad name', initiator => $b) })->kind, 'usage', 'a bad iqn: usage');
is(err_of(sub { $st->plan('revoke', iqn => $iqn, initiator => 'x y') })->kind, 'usage', 'a bad initiator: usage');
done_testing;
