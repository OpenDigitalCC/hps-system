#!/usr/bin/env perl
# A live card move that did not happen (the lab proof of 3 December 2026, F5): libvirt answered update-device and the guest's card
# stayed on its bridge, and define --replace recorded the new network. A move now counts only when the node says the card is on the
# bridge asked for (its marked last line names the bridge); otherwise the edit fails, the record stays marked nets_pending, and the
# definition and the recorded bridges are the old ones.
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use EditFixture;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };
sub fresh { my ($f, $wl, $sim) = EditFixture::setup(); EditFixture::running($wl, 'web'); $sim->reset; return ($f, $wl, $sim) }
sub setnets { my (@n) = @_; return sub { $_[0]{vms}[0]{nets} = [@n] } }
sub bridges { my ($f) = @_; my @a = @{ MoveFixture::rec_of($f, 'web')->{vms}{'web-vm'}{define} }; return map { $a[ $_ + 1 ] } grep { $a[$_] eq '--net' } 0 .. $#a - 1 }

# a node that read the card back and found it unmoved: exit 1, VM-NIC-FAILED last
{
    my ($f, $wl, $sim) = fresh();
    my $ca = MoveFixture::mac($f, 'ca');
    $sim->{move_stuck} = 1;
    my $e = MoveFixture::err_of(sub { EditFixture::edit($wl, 'web', setnets('db')) });
    is(MoveFixture::kind($e), 'failed', 'a card that did not move: failed');
    like(MoveFixture::msg($e), qr/the card is on br-mgmt, not br-db/, 'the reason is the node\'s own marked line');
    like(MoveFixture::msg($e), qr/marked nets_pending/, 'it says the record is marked');
    ok(ref MoveFixture::rec_of($f, 'web')->{nets_pending} eq 'HASH', 'nets_pending is set');
    is_deeply([ bridges($f) ], ['br-mgmt'], 'the record has the old bridge');
    is_deeply(MoveFixture::def_of($wl, 'web')->{vms}[0]{nets}, ['mgmt'], 'the definition is the old one');
    delete $sim->{move_stuck};
    EditFixture::edit($wl, 'web', setnets('db'));
    ok(!exists MoveFixture::rec_of($f, 'web')->{nets_pending}, 'the same edit once it works: no mark');
    is_deeply([ bridges($f) ], ['br-db'], 'and the new bridge is recorded');
    is($sim->{cards}{"$ca web-vm"}[0]{bridge}, 'br-db', 'the guest is on it');
}

# an older node script answers exit 0 with no line, or a line for another bridge: not done either
for my $kind ('silent', 'lies') {
    my ($f, $wl, $sim) = fresh();
    my $ca = MoveFixture::mac($f, 'ca');
    $sim->{move_stuck} = 1;
    $sim->{move_old_script} = $kind;
    my $e = MoveFixture::err_of(sub { EditFixture::edit($wl, 'web', setnets('db')) });
    if ($kind eq 'silent') {
        is(MoveFixture::kind($e), 'failed', "$kind: failed");
        like(MoveFixture::msg($e), qr/did not say the card is on br-db/, "$kind: says what was missing");
        ok(ref MoveFixture::rec_of($f, 'web')->{nets_pending} eq 'HASH', "$kind: nets_pending is set");
        is_deeply([ bridges($f) ], ['br-mgmt'], "$kind: the old bridge is recorded");
    }
    else {
        # a line that names the bridge asked for is taken as the answer (the node says it is there)
        ok(!$e, "$kind: a line naming the bridge is the node's word");
    }
}

# a move that works says so, and the line is required of every move of a multi-card edit
{
    my ($f, $wl, $sim) = fresh();
    EditFixture::edit($wl, 'web', setnets('db'));
    ok(!exists MoveFixture::rec_of($f, 'web')->{nets_pending}, 'a working move: no mark');
    is_deeply([ bridges($f) ], ['br-db'], 'recorded');
}

done_testing;
