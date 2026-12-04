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

done_testing;
