#!/usr/bin/env perl
# The lab proof of 4 December 2026 (F15): after drop-disk the machine is gone and the stored definition stays; `destroy --forget` answered
# "has not been created" and said nothing of what to do. A destroy of a name that has a definition and no record now says that the
# definition remains and that `forget <name>` removes it. Without a definition the message is the old one.
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;

sub err_of { my ($code) = @_; eval { $code->(); 1 } and return undef; return $@ }

{
    my $g = StorageFixture::setup_workload();    # defined, never created
    my $e = err_of(sub { $g->{wl}->()->run('destroy', 't0') });
    is($e->kind, 'notfound', 'destroy of a defined, never created name: notfound (exit 4)');
    like($e->message, qr/workload 't0' has not been created \(no registry record\); its stored definition remains: remove it with hps-workload forget t0/, 'it says the definition remains and names forget');
    $e = err_of(sub { $g->{wl}->()->run('start', 't0') });
    unlike($e->message, qr/forget/, 'a start of the same name does not talk of forget');
}
{
    my $g = StorageFixture::setup_workload(no_def => 1);
    my $e = err_of(sub { $g->{wl}->()->run('destroy', 't0') });
    is($e->kind, 'notfound', 'no definition: notfound');
    unlike($e->message, qr/forget/, 'and no word of forget');
}

done_testing;
