#!/usr/bin/env perl
# hps-workload set <name> --vm <vm> --provides-network on|off --priority 1-5: one
# field of one VM of the stored definition, checked as define checks it, the record
# kept in step for provides_network, no node touched; autostart then orders the
# marked VM as a network provider.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use File::Temp qw(tempdir);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use DrainFixture;
use HPS::Workload::Net;
use HPS::Workload::Autostart;

my ($f, $wl) = DrainFixture::setup();
sub two_vm {
    my ($name) = @_;
    my $d = DrainFixture::wdef($name, 3);
    my %second = %{ $d->{vms}[0] };
    $second{name} = "$name-b";
    $second{disks} = [ { name => 'root', size => '10G', legs => [ { host => $DrainFixture::HOST, pool => 'lab' } ] } ];
    push @{ $d->{vms} }, \%second;
    return $d;
}
DrainFixture::make($f, $wl, 'aplain', 3);
DrainFixture::make($f, $wl, 'zr', 3);
StorageFixture::write_def($f, two_vm('duo'));
$wl->run('create', 'duo');
$wl->run('start', 'duo');
DrainFixture::reset_calls($f);
sub stored { my ($n) = @_; return JSON::PP->new->decode(do { open(my $fh, '<', $f->{reg}->workload_dir('lab') . "/$n.json") or die "$n: $!"; local $/; <$fh> }) }
sub set { my ($n, @a) = @_; return HPS::Workload::Net::set_net($wl, $n, @a) }
sub refused { my ($re, $what, $n, @a) = @_; my $r = eval { set($n, @a); 1 }; ok(!$r && ref $@ && $@->message =~ $re, $what) or diag($r ? 'accepted' : (ref $@ ? $@->message : $@)) }
sub order { my %s; return [ grep { !$s{$_}++ } map { $_->{workload} } @{ HPS::Workload::Autostart::autostart($wl, $DrainFixture::HOST, dry_run => 1)->{guests} } ] }

is_deeply(order(), [qw(aplain duo zr)], 'fixture: by name, no router');
my $before = JSON::PP->new->canonical->encode(do { my $s = stored('zr'); delete $s->{vms}[0]{provides_network}; $s });

#--- provides_network on, a single-VM workload: no --vm needed
my $r = set('zr', provides_network => 'on');
is_deeply([ map { $_->{field} } @{ $r->{changes} } ], ['provides_network of VM zr-vm'], 'one change, naming the VM');
ok(stored('zr')->{vms}[0]{provides_network}, 'stored in the definition');
is(JSON::PP->new->canonical->encode(do { my $s = stored('zr'); delete $s->{vms}[0]{provides_network}; $s }), $before, 'nothing else of the definition changed');
ok(DrainFixture::rec($f, 'zr')->{vms}{'zr-vm'}{provides_network}, 'the record is kept in step');
ok(eval { $wl->load('zr'); 1 }, 'the definition validates afterwards');
is($wl->load('zr')->{vms}[0]{provides_network}, 1, 'and reads as a network provider');
like(join("\n", @{ $r->{notes} }), qr/provides_network takes effect at the next autostart/, 'note: when it takes effect');
is_deeply(order(), [qw(zr aplain duo)], 'autostart now orders it first, as a network provider');
like(HPS::Workload::Autostart::render(HPS::Workload::Autostart::autostart($wl, $DrainFixture::HOST, dry_run => 1)), qr/zr\/zr-vm\s+class 3  network provider,/, 'text says network provider');
is(scalar(() = $f->{ce}->calls), 0, 'no node call');
is(scalar @{ set('zr', provides_network => 'on')->{changes} }, 0, 'the same value is no change');

#--- off
$r = set('zr', provides_network => 'off');
is(scalar @{ $r->{changes} }, 1, 'off is a change');
ok(!exists stored('zr')->{vms}[0]{provides_network}, 'the key is removed from the definition');
ok(!exists DrainFixture::rec($f, 'zr')->{vms}{'zr-vm'}{provides_network}, 'and from the record');
is_deeply(order(), [qw(aplain duo zr)], 'autostart: ordinary again');

#--- priority
$r = set('zr', priority => 1);
is($r->{changes}[0]{field}, 'priority of VM zr-vm', 'priority change');
is(stored('zr')->{vms}[0]{priority}, 1, 'stored as a number');
ok(!exists DrainFixture::rec($f, 'zr')->{vms}{'zr-vm'}{priority}, 'the record has no priority and gets none');
like(join("\n", @{ $r->{notes} }), qr/priority reaches the node when the VM is next started.*vm-start --priority/s, 'note: when it takes effect');
$wl->run('start', 'zr', vm => 'zr-vm');
my ($vs) = grep { $_->{script} eq 'vm-start' } reverse $f->{ce}->calls;
is_deeply($vs->{args}, [ 'zr-vm', '--priority', 1 ], 'the next start passes the new priority to the node');

#--- a multi-VM workload needs --vm; only the named VM changes
refused(qr/has 2 VMs: --vm <vm> says which/, 'two VMs and no --vm: refused', 'duo', provides_network => 'on');
$r = set('duo', vm => 'duo-b', provides_network => 'on', priority => 2);
is_deeply([ map { $_->{field} } @{ $r->{changes} } ], [ 'provides_network of VM duo-b', 'priority of VM duo-b' ], 'both fields of the named VM');
my $s = stored('duo');
ok(!exists $s->{vms}[0]{provides_network} && !exists $s->{vms}[0]{priority}, 'the other VM is untouched');
ok($s->{vms}[1]{provides_network} && $s->{vms}[1]{priority} == 2, 'the named VM has both');

#--- dry run
my $snap = JSON::PP->new->canonical->encode(stored('duo'));
my $rec = JSON::PP->new->canonical->encode(DrainFixture::rec($f, 'duo'));
$r = set('duo', vm => 'duo', provides_network => 'on', priority => 5, dry_run => 1) if 0;
$r = set('duo', vm => 'duo-b', provides_network => 'off', priority => 5, dry_run => 1);
is(scalar @{ $r->{changes} }, 2, 'dry run reports the changes');
is(JSON::PP->new->canonical->encode(stored('duo')), $snap, 'and writes no definition');
is(JSON::PP->new->canonical->encode(DrainFixture::rec($f, 'duo')), $rec, 'and no record');
like(HPS::Workload::Net::render_set($r), qr/^Dry run: set duo; nothing is changed\.\n  provides_network of VM duo-b: true -> none\n  priority of VM duo-b: 2 -> 5$/m, 'text form');

#--- refusals
refused(qr/has no VM 'nope'/, 'an unknown VM', 'duo', vm => 'nope', priority => 2);
refused(qr/--priority is a number 1 to 5/, 'priority 0', 'zr', priority => 0);
refused(qr/--priority is a number 1 to 5/, 'priority 6', 'zr', priority => 6);
refused(qr/--priority is a number 1 to 5/, 'priority x', 'zr', priority => 'x');
refused(qr/--provides-network is on or off/, 'maybe', 'zr', provides_network => 'maybe');
refused(qr/--provides-network is on or off/, 'true', 'zr', provides_network => 'true');
refused(qr/--vm needs --provides-network, --priority, --boot-server or --boot-nic/, '--vm alone', 'zr', vm => 'zr-vm', flavour => 'x');
refused(qr/set needs at least one of/, 'nothing at all', 'zr');
is(JSON::PP->new->canonical->encode(stored('duo')), $snap, 'refusals changed nothing');

#--- the command line
my $tmp = tempdir(CLEANUP => 1);
StorageFixture::write_hps_run_shim("$tmp/hps-run");
local $ENV{HPS_RUN_CMD} = "$tmp/hps-run";
local $ENV{HPS_WORKLOAD_NO_SYSLOG} = 1;
local $ENV{HPS_STORAGE_NO_SYSLOG}  = 1;
local $ENV{SHIM_DIR} = $tmp;
local $ENV{SUDO_USER} = 'tester';
sub cli {
    my @args = @_;
    local $ENV{HPS_CONFIG_BASE}     = $f->{base};
    local $ENV{HPS_SYSTEM_REGISTRY} = "$f->{base}/system.db";
    local $ENV{HPS_RESOURCES}       = $f->{base};
    my $q = join ' ', map {"'$_'"} ($^X, "-I$Bin/../lib/perl", "$Bin/../bin/hps-workload", @args);
    my $out = qx($q 2>$tmp/stderr);
    return ($? >> 8, $out);
}
my ($rc, $out) = cli('set', 'zr', '--provides-network', 'on', '--dry-run');
is($rc, 0, 'cli dry run: 0');
like($out, qr/provides_network of VM zr-vm: none -> true/, 'text');
ok(!exists stored('zr')->{vms}[0]{provides_network}, 'nothing written');
($rc, $out) = cli('set', 'zr', '--provides-network', 'on', '--json');
is($rc, 0, 'cli: 0');
is(decode_json($out)->{changes}[0]{vm}, 'zr-vm', '--json names the VM');
ok(stored('zr')->{vms}[0]{provides_network}, 'written');
is((cli('set', 'zr', '--priority', '9'))[0], 2, 'priority 9: usage (2)');
is((cli('set', 'zr', '--provides-network', 'yes'))[0], 2, 'yes: usage (2)');
is((cli('set', 'duo', '--provides-network', 'on'))[0], 2, 'two VMs without --vm: usage (2)');
is((cli('set', 'duo', '--vm', 'nope', '--priority', '2'))[0], 3, 'unknown VM: refused (3)');
is((cli('set', 'zr', '--vm', 'zr-vm'))[0], 2, '--vm alone: usage (2)');
is((cli('set', 'nope', '--priority', '2'))[0], 4, 'unknown workload: not found (4)');
is((cli('start', 'zr', '--provides-network', 'on'))[0], 2, 'on another verb: usage (2)');
is((cli('set', 'zr', '--vm', 'zr-vm', '--priority', '3'))[0], 0, '--vm with a single-VM workload: fine');

done_testing;
