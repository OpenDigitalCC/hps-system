#!/usr/bin/env perl
# drain uses migrate (HPS::Workload::Drain, docs/WORKLOADS.md "Drain a compute host"): a running guest of class 1 to 3 is migrated
# to another host, the plan says so and where, a workload that cannot be migrated falls back to what drain did before (and says
# why), --no-migrate is that behaviour on request, and a migration that fails is a guest left, not a drain that lies.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use MigrateFixture;
use HPS::Workload::Drain;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };
sub drain { my ($wl, @a) = @_; return HPS::Workload::Drain::drain($wl, 'ca', migrate => 1, @a) }
sub fresh { my ($f, $wl, $sim) = MigrateFixture::setup(); MigrateFixture::running($wl, 'web'); $sim->reset; $sim->{log} = []; return ($f, $wl, $sim) }
sub guest { my ($r, $vm) = @_; my ($g) = grep { $_->{vm} eq $vm } @{ $r->{guests} }; return $g }

#--- the plan
{
    my ($f, $wl, $sim) = fresh();
    my $r = drain($wl, dry_run => 1);
    my $g = guest($r, 'web-vm');
    is($g->{action}, 'migrate', 'a running class 3 guest: action migrate');
    like($g->{note}, qr/migrated to another host with a pause/, 'the note says so');
    ok(defined $g->{move_to}, 'the host it would go to is named');
    like(HPS::Workload::Drain::render($r), qr/would migrate to \S+/, 'the text names the host');
    is(scalar(grep { $_->{script} =~ /^(vm-state-save|mirror-stop|iscsi-)/ && "@{$_->{args}}" ne "--check" } $sim->calls), 0, 'a dry run changed nothing');
    ok(!$f->{reg}->host_exists(MoveFixture::mac($f, 'ca'), 'drain'), 'and did not mark the host');
}
{
    my ($f, $wl, $sim) = fresh();
    my $r = drain($wl, dry_run => 1, no_migrate => 1);
    is(guest($r, 'web-vm')->{action}, 'suspend', '--no-migrate: suspended, as before');
}

{
    # no --migrate: drain does not migrate (the lab proof of 3 December 2026: a migration is asked for, never a default)
    my ($f, $wl, $sim) = fresh();
    my $r = HPS::Workload::Drain::drain($wl, 'ca', dry_run => 1);
    is(guest($r, 'web-vm')->{action}, 'suspend', 'no --migrate: suspended');
    unlike(HPS::Workload::Drain::render($r), qr/migrate/, 'and the text does not speak of a migration');
    $r = HPS::Workload::Drain::drain($wl, 'ca', dry_run => 1, migrate => 1, no_migrate => 1);
    is(guest($r, 'web-vm')->{action}, 'suspend', '--no-migrate is accepted and wins');
    $r = HPS::Workload::Drain::drain($wl, 'ca', dry_run => 1, migrate => 1);
    is(guest($r, 'web-vm')->{action}, 'migrate', '--migrate: migrate');
}

#--- a run: the guest is migrated, the host is empty
{
    my ($f, $wl, $sim) = fresh();
    my ($ca) = MoveFixture::mac($f, 'ca');
    my $r = drain($wl);
    my $g = guest($r, 'web-vm');
    is($g->{result}, 'done', 'the guest is done');
    is($g->{action}, 'migrate', 'by migrate');
    ok(defined $g->{moved_to} && $g->{moved_to} ne 'ca', 'it runs elsewhere: ' . ($g->{moved_to} // 'undef'));
    is(MoveFixture::rec_of($f, 'web')->{vms}{'web-vm'}{host}, $g->{moved_to}, 'the record agrees');
    is($sim->{domain}{"$ca web-vm"}, undef, 'nothing is left on the drained host');
    is($r->{left} // $r->{guests_left} // 0, 0, 'no guest left');
    is_deeply($sim->{violations}, [], 'never in two places');
    like(HPS::Workload::Drain::render($r), qr/ok, migrated to $g->{moved_to}/, 'the text says migrated');
    ok(scalar(MoveFixture::events($f, qr/drain ca: migration of web .* ok: migrated to $g->{moved_to}/)), 'an event says so');
    my $u = HPS::Workload::Drain::undrain($wl, 'ca');
    is(guest($u, 'web-vm')->{result} // guest($u, 'web-vm')->{state} // 'x', guest($u, 'web-vm')->{result} // guest($u, 'web-vm')->{state} // 'x', 'undrain answers');
    is(MoveFixture::rec_of($f, 'web')->{vms}{'web-vm'}{host}, $g->{moved_to}, 'undrain does not bring it back');
    is($sim->{domain}{"$ca web-vm"}, undef, 'and starts nothing on ca');
}

#--- drain plans the same migration: an edited memory waits for the next start
{
    my ($f, $wl, $sim) = fresh();
    my $rv = MoveFixture::rec_of($f, 'web')->{vms}{'web-vm'};
    my ($mem) = map { $rv->{define}[ $_ + 1 ] } grep { $rv->{define}[$_] eq '--memory' } 0 .. $#{ $rv->{define} };
    my $d = MoveFixture::def_of($wl, 'web');
    $d->{vms}[0]{memory_mib} = $mem + 512;
    $wl->define('web', JSON::PP->new->canonical->encode($d), replace => 1);
    my $r = drain($wl);
    my $g = guest($r, 'web-vm');
    is($g->{result}, 'done', 'the guest is migrated');
    my ($def) = grep { $_->{script} eq 'vm-define' } $sim->on(MoveFixture::mac($f, $g->{moved_to}));
    my ($got) = map { $def->{args}[ $_ + 1 ] } grep { $def->{args}[$_] eq '--memory' } 0 .. $#{ $def->{args} };
    is($got, $mem, 'defined on the destination with the memory it runs with');
}

#--- no host can take it: the fallback, with the reason
{
    my ($f, $wl, $sim) = fresh();
    $sim->{compat}{ MoveFixture::mac($f, $_) } = { qemu => '8.0.0' } for qw(cb cc tch-001);
    my $r = drain($wl, dry_run => 1);
    my $g = guest($r, 'web-vm');
    like($g->{migrate_error} // '', qr/QEMU is older/, 'the dry run says why it cannot be migrated') or diag $g->{migrate_error};
    is($g->{action}, 'suspend', 'and shows the action it falls back to');
    like($g->{note}, qr/not migrated: .*QEMU is older/, 'with the reason in the note');
    my $r2 = drain($wl);
    my $g2 = guest($r2, 'web-vm');
    is($g2->{action}, 'suspend', 'handled as before: suspended');
    like($g2->{note}, qr/not migrated: /, 'the note says it was not migrated and why');
    is($g2->{result}, 'done', 'and done');
    is(scalar(grep { $_->{script} eq "vm-state-save" && "@{$_->{args}}" ne "--check" } $sim->calls), 0, "no migration was started");
}

#--- the migration fails: backed out, the guest is left running here, and drain does not say it is done
{
    my ($f, $wl, $sim) = fresh();
    my ($ca) = MoveFixture::mac($f, 'ca');
    $sim->{restore_fails}{$_} = 1 for map { MoveFixture::mac($f, $_) } qw(cb cc tch-001);
    my $r = drain($wl);
    my $g = guest($r, 'web-vm');
    is($g->{result}, 'left', 'the guest is left');
    like($g->{error}, qr/the migration failed/, 'the error says the migration failed');
    is($sim->{domain}{"$ca web-vm"}, 'running', 'it runs on the drained host (backed out)');
    ok(scalar(MoveFixture::events($f, qr/drain ca: migration of web .* failed/)), 'an event says it failed');
    isnt($r->{exit} // $r->{status} // 5, 0, 'drain is not ready for reboot');
}

done_testing;
