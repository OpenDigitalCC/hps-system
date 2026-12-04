#!/usr/bin/env perl
# The lab proof of 4 December 2026 (F15): the operator's output of a live add-disk did not show the node's own `VM-DISK ... added` line,
# as the card move shows its line. Both now put the node's last line in the notes of the answer ("node <host>: <line>").
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use EditFixture;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };
sub fresh { my ($f, $wl, $sim) = EditFixture::setup(); EditFixture::running($wl, 'web'); $sim->reset; return ($f, $wl, $sim) }
sub legs_of { my ($d, $name) = @_; return [ map { my %l = %$_; $l{iqn} =~ s/-root\z/-$name/ if defined $l{iqn}; \%l } @{ $d->{legs} } ] }
sub add { my ($name, $size) = @_; return sub { my $d = $_[0]{vms}[0]{disks}; push @$d, { name => $name, size => $size, legs => legs_of($d->[0], $name) } } }

{
    my ($f, $wl, $sim) = fresh();
    my $r = EditFixture::edit($wl, 'web', add(data => '5G'));
    my $notes = join "\n", @{ $r->{notes} // [] };
    like($notes, qr/^node \S+: VM-DISK web-vm \S+ added web-vm-d2$/m, 'a live add-disk: the node\'s VM-DISK line is in the notes') or diag $notes;
}

# a live card move: the node's VM-NIC line and its VM-NIC-METHOD line are in the answer; the probe's card facts too
{
    my ($f, $wl, $sim) = fresh();
    my $r = EditFixture::edit($wl, 'web', sub { $_[0]{vms}[0]{nets} = ['db'] });
    my $notes = join "\n", @{ $r->{notes} // [] };
    like($notes, qr/^node \S+: VM-NIC web-vm \S+ moved br-db$/m, 'a live card move: the node\'s VM-NIC line is in the notes') or diag $notes;
    like($notes, qr/^node \S+: VM-NIC-METHOD web-vm \S+ ip-link$/m, 'and the method that moved it') or diag $notes;
    like($notes, qr/^node \S+: VM-NIC-CARD web-vm \S+ domiflist=\S+ master=br-mgmt /m, 'and what the probe found of the card before it moved') or diag $notes;
    is_deeply($r->{node_lines}, [ grep { /^VM-NIC/ } @{ $r->{node_lines} } ], 'node_lines holds the node\'s own lines, without a host');
    ok(scalar(grep { /^VM-NIC-METHOD / } @{ $r->{node_lines} }), 'including the method');
    unlike(join("\n", @{ $r->{node_lines} }), qr/\bca\b/, 'none of them names the host');
}

# the dry run of a live card edit runs the probe and prints what it found; a node without the script refuses it
{
    my ($f, $wl, $sim) = fresh();
    my $r = EditFixture::edit($wl, 'web', sub { $_[0]{vms}[0]{nets} = ['db'] }, dry_run => 1);
    my $notes = join "\n", @{ $r->{notes} // [] };
    like($notes, qr/^node \S+: VM-NIC-CARD web-vm \S+ domiflist=\S+ master=br-mgmt xml-bridge=br-mgmt$/m, 'a dry run prints VM-NIC-CARD') or diag $notes;
    like($notes, qr/^node \S+: VM-NIC-XPATH web-vm \S+ 1 line\(s\), quotes double$/m, 'and VM-NIC-XPATH') or diag $notes;
    is(scalar(grep { $_->{script} eq 'vm-nic-set' && $_->{args}[0] ne '--probe' } $sim->calls), 0, 'and moves nothing');
    $sim->{no_nic_script} = 1;
    my $e = MoveFixture::err_of(sub { EditFixture::edit($wl, 'web', sub { $_[0]{vms}[0]{nets} = ['db'] }, dry_run => 1) });
    like(MoveFixture::msg($e), qr/has no node script vm-nic-set/, 'a node without the script: the dry run says so, as the run would');
}

# an edit with no card change calls no node in its dry run
{
    my ($f, $wl, $sim) = fresh();
    EditFixture::edit($wl, 'web', sub { $_[0]{project} = 'p2' }, dry_run => 1);
    is(scalar(() = $sim->calls), 0, 'a dry run with no card change calls no node');
}

done_testing;
