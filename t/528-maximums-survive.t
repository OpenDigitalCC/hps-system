#!/usr/bin/env perl
# IPS-50: a machine's maximums (memory_max_mib, vcpus_max) and the recorded vm-define that carries them survive the verbs that rewrite a
# definition or a record: migrate (the destination is defined with the figures the guest has now AND the maximums, so the saved state
# restores into it), rename, grow-disk and a snapshot. One block each. A drain migrates through the same code as migrate.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use MigrateFixture;
use EditFixture;
use GrowFixture;
use SnapFixture;
use HPS::Workload::Migrate;
use HPS::Workload::Rename;
use HPS::Workload::Snapshot;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };
my $js = JSON::PP->new->canonical;

# add_max($wl, $name, %now): the machine has maximums 4096 MiB and 4 CPUs in its definition and in the recorded vm-define, and the figures now
sub add_max {
    my ($wl, $name, %now) = @_;
    my $d = MoveFixture::def_of($wl, $name);
    @{ $d->{vms}[0] }{qw(memory_max_mib vcpus_max)} = (4096, 4);
    @{ $d->{vms}[0] }{qw(memory_mib vcpus)} = @now{qw(mem cpu)} if %now;
    $wl->define($name, $js->encode($d), replace => 1);
    $wl->_rec_update($name, sub { my ($r) = @_;
        my $rv = $r->{vms}{ $d->{vms}[0]{name} };
        my %set = ('--memory-max' => 4096, '--vcpus-max' => 4, (%now ? ('--memory' => $now{mem}, '--vcpus' => $now{cpu}) : ()));
        for my $i (0 .. $#{ $rv->{define} } - 1) { $rv->{define}[ $i + 1 ] = delete $set{ $rv->{define}[$i] } if exists $set{ $rv->{define}[$i] } }
        push @{ $rv->{define} }, map { ($_, $set{$_}) } sort keys %set;
    });
    return;
}
sub define_pairs { my ($args) = @_; return { map { $args->[$_] => $args->[ $_ + 1 ] } grep { $args->[$_] =~ /\A--(?:memory|vcpus)(?:-max)?\z/ } 0 .. $#$args } }
sub has_max { my ($wl, $f, $name, $vm) = @_; my $d = MoveFixture::def_of($wl, $name)->{vms}[0];
    return [ @$d{qw(memory_max_mib vcpus_max)}, define_pairs(MoveFixture::rec_of($f, $name)->{vms}{$vm}{define})->{'--memory-max'} ] }

# migrate: the destination's vm-define carries the maximums and the figures now (a live change took memory to 2048 and the CPUs to 3)
{
    my ($f, $wl, $sim) = MigrateFixture::setup();
    MigrateFixture::running($wl, 'web');
    add_max($wl, 'web', mem => 2048, cpu => 3);
    $sim->reset;
    my $r = HPS::Workload::Migrate::migrate($wl, 'web', to => 'cb');
    ok($r->{migrated}, 'migrated');
    my ($def) = grep { $_->{script} eq 'vm-define' } $sim->on(MoveFixture::mac($f, 'cb'));
    is_deeply(define_pairs($def->{args}), { '--memory' => 2048, '--vcpus' => 3, '--memory-max' => 4096, '--vcpus-max' => 4 }, 'the destination is defined with the figures now and the maximums');
    ok(!scalar(grep { $_->{script} eq 'vm-start' } $sim->calls), 'restored from the saved state, not started cold');
    is_deeply(has_max($wl, $f, 'web', 'web-vm'), [ 4096, 4, 4096 ], 'the definition and the record still carry the maximums');
    my $dry = HPS::Workload::Migrate::migrate($wl, 'web', to => 'ca', dry_run => 1);
    my ($pd) = grep { $_->{script} eq 'vm-define' } @{ $dry->{plan} };
    like(join(' ', @{ $pd->{args} }), qr/--memory-max 4096/, 'and a plan back says it too');
}

# rename
{
    my ($f, $wl, $sim) = EditFixture::setup();
    MoveFixture::stopped($wl, 'web');
    add_max($wl, 'web');
    HPS::Workload::Rename::rename($wl, 'web', 'shop');
    is_deeply(has_max($wl, $f, 'shop', 'shop-vm'), [ 4096, 4, 4096 ], 'rename: the definition and the recorded vm-define carry the maximums');
}

# grow-disk
{
    my ($f, $wl, $sim) = GrowFixture::setup();
    GrowFixture::up($f, $wl, 'web', stopped => 1);
    add_max($wl, 'web');
    $wl->run('grow-disk', 'web', vm => 'web-vm', disk => 'root', size => '12G');
    is_deeply(has_max($wl, $f, 'web', 'web-vm'), [ 4096, 4, 4096 ], 'grow-disk: the definition and the recorded vm-define carry the maximums');
}

# snapshots
{
    my ($f, $wl, $sim) = SnapFixture::setup();
    GrowFixture::up($f, $wl, 'web', stopped => 1);
    add_max($wl, 'web');
    HPS::Workload::Snapshot::take($wl, 'web', 'web-vm', 'root', 'before');
    is_deeply(has_max($wl, $f, 'web', 'web-vm'), [ 4096, 4, 4096 ], 'a snapshot: the definition and the recorded vm-define carry the maximums');
}

done_testing;
