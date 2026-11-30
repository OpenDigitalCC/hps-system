#!/usr/bin/env perl
# bin/hps-tenant under an allocation with several compute hosts (docs/TENANTS.md, "Placement"): the
# choice at define as the command line shows it, the one uniform refusal for an apart_from name that is not
# the tenant's workload, the two refusal texts, show-definition and the key, that no verb names a host, and
# the define lock around the choice and the write.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use POSIX qw(WNOHANG);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use TenantFixture;

my ($f, $wl, $tmp, $env) = TenantFixture::setup();
local @ENV{ keys %$env } = values %$env;
TenantFixture::add_compute($f, 'ca', 'cb');
$f->{reg}->host_set($StorageFixture::MAC, 'IP', '192.0.2.11');
$f->{reg}->host_set($TenantFixture::MAC2, 'IP', '192.0.2.12');
my $js = JSON::PP->new->canonical;
my @DISK = (disk_hosts => [ 'sch-001', 'sch-002' ]);
my @ALLOC = (mem_mib => 8192, vcpus => 8, disk_gib => 500, workloads => 20);

sub tenant { my ($t, @a) = @_; return TenantFixture::run_cli($tmp, 'hps-tenant', [ $t, @a ]) }
sub tdefine {
    my ($t, $name, $def, @flags) = @_;
    return TenantFixture::run_cli($tmp, 'hps-tenant', [ $t, 'define', $name, @flags ], stdin => ref $def ? $js->encode($def) : $def);
}
sub def_of { return decode_json(TenantFixture::slurp($wl->definition_path($_[0]))) }
sub stored { return -e $wl->definition_path($_[0]) ? 1 : 0 }
sub norm { my ($t, $name) = @_; $t =~ s/\Q$name\E/<NAME>/g; return $t }
# a host name, MAC, address, pool or iqn of this cluster (the field name compute_host in the refusal of a field is the tenant's own word)
my $LEAK = qr/(?<![A-Za-z0-9-])(?:ca|cb|sch-00\d|tch-001)(?![A-Za-z0-9-])|5254000000|192\.0\.2\.|iqn\.|"pool"|\blab\b|portal|managed/;
my $SEEN = '';    # everything every verb printed

sub seen { my (@t) = @_; $SEEN .= join('', map { $_ // '' } @t); return }

TenantFixture::alloc($f, 'acme', hosts => [ 'ca', 'cb' ], @ALLOC, @DISK);
TenantFixture::alloc($f, 'beta', hosts => [ 'ca', 'cb' ], @ALLOC, @DISK);

#--- define: the host is chosen, stored, and not shown
{
    my ($rc, $out, $err) = tdefine('acme', 'web', TenantFixture::tdef('web'));
    is($rc, 0, 'define exits 0') or diag $err;
    is($out, "define ok: workload web defined (VMs: web-vm)\n", 'the same one short line');
    is($err, '', 'nothing on stderr');
    seen($out, $err);
    my $d = def_of('web');
    is($d->{vms}[0]{compute_host}, 'ca', 'the stored definition holds the chosen host');
    is_deeply([ map { $_->{host} } @{ $d->{vms}[0]{disks}[0]{legs} } ], [ 'sch-001', 'sch-002' ], 'and both copies on the storage hosts');
    ($rc, $out, $err) = tdefine('acme', 'api', TenantFixture::tdef('api'));
    is(def_of('api')->{vms}[0]{compute_host}, 'cb', 'the next one goes to the other host');
    seen($out, $err);

    ($rc, $out, $err) = tdefine('acme', 'web', TenantFixture::tdef('web'), '--replace', '--dry-run');
    is($rc, 0, '--dry-run exits 0');
    like($out, qr/^Dry run: define web; the definition is valid \(VMs: web-vm\); nothing is changed\.$/m, 'and says so');
    is(def_of('web')->{vms}[0]{compute_host}, 'ca', 'a dry run changes nothing');
    seen($out, $err);
    ($rc, $out, $err) = tdefine('acme', 'web', TenantFixture::tdef('web', mem => 512), '--replace', '--json');
    my $j = decode_json($out);
    is_deeply([ @$j{qw(workload tenant verb)} ], [ 'web', 'acme', 'define' ], 'define --json: the identity');
    is_deeply($j->{vms}, ['web-vm'], 'define --json: the VMs');
    seen($out, $err);
    unlike($out, $LEAK, 'define --json names no host');

    ($rc, $out, $err) = tenant('acme', 'show-definition', 'web');
    is($rc, 0, 'show-definition exits 0');
    unlike($out, $LEAK, 'show-definition: no host, pool or address');
    unlike($out, qr/compute_host|legs/, 'show-definition: no compute_host, no legs');
    ok(!exists decode_json($out)->{apart_from}, 'and no apart_from when there is none');
    seen($out, $err);
    ($rc, $out, $err) = tenant('acme', 'list');
    unlike($out . $err, $LEAK, 'list: no host');
    seen($out, $err);
}

#--- apart_from: honoured, kept, shown; refused when it cannot be kept
{
    my $d = TenantFixture::tdef('cache');
    $d->{apart_from} = ['web'];
    my ($rc, $out, $err) = tdefine('acme', 'cache', $d);
    is($rc, 0, 'a define with apart_from exits 0') or diag $err;
    isnt(def_of('cache')->{vms}[0]{compute_host}, def_of('web')->{vms}[0]{compute_host}, 'and is on another host than web');
    is_deeply(def_of('cache')->{apart_from}, ['web'], 'the stored definition keeps the key');
    seen($out, $err);
    ($rc, $out, $err) = tenant('acme', 'show-definition', 'cache');
    is_deeply(decode_json($out)->{apart_from}, ['web'], 'show-definition shows it');
    my ($round) = tdefine('acme', 'cache', $out, '--replace', '--dry-run');
    is($round, 0, 'what show-definition shows can be sent back');
    seen($out, $err);

    # an apart_from that cannot be kept: both hosts carry a named workload
    my $x = TenantFixture::tdef('app');
    $x->{apart_from} = [ 'web', 'api' ];
    ($rc, $out, $err) = tdefine('acme', 'app', $x);
    is($rc, 3, 'when every host carries a named workload: refused (3)');
    is($err, "hps-tenant: define app: the machine cannot be kept apart from web, api now; the HPS operator has the detail\n", 'the tenant is told, with its own workload names');
    is($out, '', 'nothing on stdout');
    ok(!stored('app'), 'nothing is stored');
    seen($out, $err);

    # the one refusal for a name that is not the tenant's workload
    StorageFixture::write_def($f, TenantFixture::odef('beta-web', 'beta'));
    StorageFixture::write_def($f, TenantFixture::odef('loose', undef));
    my %r;
    for my $n ('beta-web', 'loose', 'ghost') {
        my $y = TenantFixture::tdef('app');
        $y->{apart_from} = [ 'web', $n ];
        ($rc, $out, $err) = tdefine('acme', 'app', $y);
        is($rc, 3, "apart_from naming $n: refused (3)");
        like($err, qr/\Ahps-tenant: no workload \Q$n\E of tenant acme\n\z/, "apart_from naming $n: the one refusal line");
        is($out, '', 'nothing on stdout');
        $r{$n} = norm($err, $n);
        ok(!stored('app'), 'nothing is stored');
        seen($out, $err);
    }
    is_deeply([ @r{qw(beta-web loose)} ], [ ($r{ghost}) x 2 ], 'the same text for another tenant\'s, nobody\'s and a missing workload');
    # the same line a verb on a workload that is not the tenant's gives
    ($rc, $out, $err) = tenant('acme', 'status', 'ghost');
    is(norm($err, 'ghost'), $r{ghost}, 'the same line as status of a workload that is not there');

    # the shape of the key
    for my $case ([ 'an empty list', [] ], [ 'itself', ['app'] ], [ 'a duplicate', [ 'web', 'web' ] ], [ 'a bad name', ['Web'] ], [ 'a string', 'web' ]) {
        my $y = TenantFixture::tdef('app');
        $y->{apart_from} = $case->[1];
        ($rc, $out, $err) = tdefine('acme', 'app', $y);
        is($rc, 3, "apart_from $case->[0]: refused (3)");
        like($err, qr/^hps-tenant: define app: apart_from /, "apart_from $case->[0]: says so");
        seen($out, $err);
    }
}

#--- no room: the one text, no host and no figure
{
    local $ENV{FAKE_HOST_RESOURCES} = "RESERVE guest_mem_max_mib=1200 cpus=4 guest_cpus=-\n";
    my ($rc, $out, $err) = tdefine('acme', 'big', TenantFixture::tdef('big', mem => 1100));
    is($rc, 3, 'no host has the room: refused (3)');
    is($err, "hps-tenant: define big: no room for the machine now; the HPS operator has the detail\n", 'the tenant is told only that');
    ok(!stored('big'), 'nothing is stored');
    seen($out, $err);
    local $ENV{FAKE_HOST_RESOURCES} = "node says hi\n";
    ($rc, $out, $err) = tdefine('acme', 'big', TenantFixture::tdef('big', mem => 256));
    is($rc, 1, 'no limit can be read: failed (1)');
    is($err, "hps-tenant: define big: failed; the HPS operator has the detail\n", 'the one generic line');
    seen($out, $err);
}

#--- the other verbs name no host
{
    my ($rc, $out, $err) = tenant('acme', 'create', 'web');
    is($rc, 0, 'create of a placed workload') or diag $err;
    is($out, "create ok: workload web\n", 'one short line');
    seen($out, $err);
    ($rc, $out, $err) = tenant('acme', 'status', 'web');
    seen($out, $err);
    ($rc, $out, $err) = tenant('acme', 'status', 'web', '--json');
    seen($out, $err);
    ($rc, $out, $err) = tenant('acme', 'start', 'web');
    seen($out, $err);
    ($rc, $out, $err) = tenant('acme', 'stop', 'web');
    seen($out, $err);
    ($rc, $out, $err) = tenant('acme', 'destroy', 'web');
    is($rc, 0, 'destroy') or diag $err;
    seen($out, $err);
    {
        local $ENV{FAKE_RUN_RC} = 1;
        ($rc, $out, $err) = tenant('acme', 'create', 'api');
        is($rc, 1, 'a create the node fails: failed');
        seen($out, $err);
        ($rc, $out, $err) = tenant('acme', 'start', 'api');
        seen($out, $err);
    }
    ($rc, $out, $err) = tenant('acme', 'destroy', 'api', '--forget');
    seen($out, $err);
    ($rc, $out, $err) = tenant('acme', 'destroy', 'api', '--forget');
    seen($out, $err);
    ($rc, $out, $err) = tdefine('acme', 'zzz', { name => 'zzz', vms => [ { name => 'z', memory_mib => 512, vcpus => 1, image => 'debian-13-generic-amd64', nets => ['mgmt'],
        compute_host => 'ca', disks => [ { name => 'root', size => '1G' } ] } ] });
    is($rc, 3, 'a tenant that names a compute host: refused');
    like($err, qr/vms\[0\]\.compute_host is not available to a tenant/, 'by the field, not the value');
    unlike($err, qr/\bca\b/, 'and the value it typed is not echoed');
    seen($out, $err);
    unlike($SEEN, $LEAK, 'in everything every verb printed, no host, MAC, address, pool or iqn');
    like($SEEN, qr/web/, 'and the output was not empty');
}

#--- the define lock: the choice and the write are one step
{
    TenantFixture::alloc($f, 'race', hosts => [ 'ca', 'cb' ], @ALLOC, @DISK);
    my $lock = $wl->_define_lock;
    my $pid = spawn_define('race', 'held', TenantFixture::tdef('held'), "$tmp/held");
    select(undef, undef, undef, 1.5);
    is(waitpid($pid, WNOHANG), 0, 'a define waits while another holds the lock');
    ok(!stored('held'), 'and has stored nothing');
    # what changes while it waits is seen by the choice: the choice is made after the lock is taken, not before
    $f->{reg}->host_set(TenantFixture::mac_of($f, 'ca'), 'drain', '{}');
    undef $lock;
    waitpid($pid, 0);
    is($? >> 8, 0, 'once the lock is released it completes') or diag TenantFixture::slurp("$tmp/held.err");
    ok(stored('held'), 'and stores');
    is(def_of('held')->{vms}[0]{compute_host}, 'cb', 'on the host that was usable when it got the lock (ca began draining while it waited)');
    $f->{reg}->host_unset(TenantFixture::mac_of($f, 'ca'), 'drain');

    # three defines at once, room for two: one on each host, the third finds none
    local $ENV{FAKE_HOST_RESOURCES} = "RESERVE guest_mem_max_mib=1500 cpus=4 guest_cpus=-\n";
    unlink $wl->definition_path($_) for qw(held web api cache);
    my @pid = map { spawn_define('race', "r$_", TenantFixture::tdef("r$_", mem => 1000), "$tmp/r$_") } 1 .. 3;
    my @rc = map { waitpid($_, 0); $? >> 8 } @pid;
    is_deeply([ sort @rc ], [ 0, 0, 3 ], 'two defines take the room there is, the third is refused: they cannot both take the last room');
    my @on = sort map { def_of("r$_")->{vms}[0]{compute_host} } grep { stored("r$_") } 1 .. 3;
    is_deeply(\@on, [ 'ca', 'cb' ], 'one on each host');
    my ($refused) = grep { !stored("r$_") } 1 .. 3;
    is(TenantFixture::slurp("$tmp/r$refused.err"), "hps-tenant: define r$refused: no room for the machine now; the HPS operator has the detail\n", 'with the room text');
}

done_testing;

# spawn_define($tenant, $name, \%def, $prefix): the pid of a hps-tenant define in the background, its output in $prefix.out and .err
sub spawn_define {
    my ($t, $name, $def, $prefix) = @_;
    open(my $in, '>', "$prefix.in") or die;
    print {$in} $js->encode($def);
    close $in;
    my $pid = fork() // die "fork: $!";
    if (!$pid) {
        open(STDIN, '<', "$prefix.in") or exit 99;
        open(STDOUT, '>', "$prefix.out") or exit 99;
        open(STDERR, '>', "$prefix.err") or exit 99;
        exec($^X, "-I$Bin/../lib/perl", "$Bin/../bin/hps-tenant", $t, 'define', $name) or exit 99;
    }
    return $pid;
}
