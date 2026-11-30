#!/usr/bin/env perl
# Three small things of the tenant scope: hps-tenant stop and restart --force; hps-workload forget (the
# operator's way to remove a stored definition that has no workload behind it); and the log level of a
# refusal (a tenant's own mistake: notice) against a failure (error).
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use TenantFixture;
use HPS::Workload::Net;

my ($f, $wl, $tmp, $env) = TenantFixture::setup();
local @ENV{ keys %$env } = values %$env;
my $js = JSON::PP->new->canonical;
sub tenant { my ($t, @a) = @_; return TenantFixture::run_cli($tmp, 'hps-tenant', [ $t, @a ]) }
sub tdefine { my ($t, $name, $def) = @_; return TenantFixture::run_cli($tmp, 'hps-tenant', [ $t, 'define', $name ], stdin => $js->encode($def)) }
sub wlcli { return TenantFixture::run_cli($tmp, 'hps-workload', [@_]) }
sub reset_calls { unlink "$tmp/args"; return }
sub stored { return -e $wl->definition_path($_[0]) ? 1 : 0 }

TenantFixture::alloc($f, 'acme', mem_mib => 4096, vcpus => 4, disk_gib => 100, workloads => 5, nets => ['mgmt'], host => 'sch-001');

#--- stop --force and restart --force
{
    my ($rc, $out, $err) = tdefine('acme', 'web', TenantFixture::tdef('web'));
    is($rc, 0, 'a definition') or diag $err;
    ($rc) = tenant('acme', 'create', 'web');
    is($rc, 0, 'created');
    ($rc) = tenant('acme', 'start', 'web');
    is($rc, 0, 'started');
    reset_calls();
    ($rc, $out, $err) = tenant('acme', 'stop', 'web');
    is($rc, 0, 'stop') or diag $err;
    my @stop = grep { /vm-stop/ } TenantFixture::calls($tmp);
    ok(@stop && !(grep { /--force/ } @stop), 'a plain stop does not force');
    reset_calls();
    ($rc, $out, $err) = tenant('acme', 'stop', 'web', '--force');
    is($rc, 0, 'stop --force') or diag $err;
    is($out, "stop ok: workload web\n", 'one short line');
    @stop = grep { /vm-stop/ } TenantFixture::calls($tmp);
    ok(@stop && !(grep { !/--force/ } @stop), 'stop --force: every vm-stop carries --force') or diag join "\n", @stop;
    tenant('acme', 'start', 'web');
    reset_calls();
    ($rc, $out, $err) = tenant('acme', 'restart', 'web', '--force');
    is($rc, 0, 'restart --force') or diag $err;
    my @calls = grep { /vm-stop|vm-start/ } TenantFixture::calls($tmp);
    ok((grep { /vm-stop.*--force/ } @calls), 'its stop half is forced');
    ok(!(grep { /vm-start.*--force/ } @calls), 'its start half is not');
    # the ownership check is the same
    tdefine('acme-other', 'x', TenantFixture::tdef('x'));
    ($rc, $out, $err) = tenant('beta', 'stop', 'web', '--force');
    is($rc, 3, 'stop --force of another tenant\'s workload: the one refusal');
    like($err, qr/^hps-tenant: no workload web of tenant beta$/, 'the same text');
    for my $verb (qw(start status create destroy list show-definition define)) {
        my @a = $verb eq 'list' ? () : ('web');
        ($rc, $out) = tenant('acme', $verb, @a, '--force');
        is($rc, 2, "--force on $verb: usage") or diag $out;
        is($out, '', "--force on $verb: nothing on stdout");
    }
    ($rc) = tenant('acme', 'stop', 'web', '--force', '--force');
    is($rc, 2, '--force twice: usage');
    tenant('acme', 'destroy', 'web', '--forget');
}

#--- hps-workload forget
{
    StorageFixture::write_def($f, TenantFixture::odef('old1', 'acme'));
    StorageFixture::write_def($f, TenantFixture::odef('old2', undef));
    StorageFixture::write_def($f, TenantFixture::odef('live', undef));
    $wl->run('create', 'live');
    # a reservation held by the definition alone
    $f->{reg}->cluster_set('lab', HPS::Workload::Net::reserved_key('old1'), { 'old1-vm' => { mac => '52:54:00:aa:bb:01', ip => '192.0.2.77' } });
    my ($rc, $out, $err) = wlcli('forget', 'old1', '--dry-run');
    is($rc, 0, 'forget --dry-run') or diag $err;
    like($out, qr/^Dry run: forget old1; nothing is changed\.$/m, 'says so');
    like($out, qr/would release the DHCP reservations of old1/, 'names the reservation');
    ok(stored('old1'), 'nothing was removed');
    ($rc, $out, $err) = wlcli('forget', 'old1');
    is($rc, 0, 'forget') or diag $err;
    like($out, qr/^forget ok: definition of old1 removed$/m, 'one line');
    ok(!stored('old1'), 'the definition is gone');
    ok(!$f->{reg}->cluster_exists('lab', HPS::Workload::Net::reserved_key('old1')), 'and its reservations');
    ($rc, $out, $err) = wlcli('forget', 'old1');
    is($rc, 3, 'forget of a name with no definition: refused (3)');
    like($err, qr/no workload definition/, 'with the reason');
    ($rc, $out, $err) = wlcli('forget', 'live');
    is($rc, 3, 'forget of a workload that exists: refused (3)');
    like($err, qr/destroy it first; use destroy live --forget/, 'telling the operator what to run');
    ok(stored('live') && defined $wl->record('live'), 'the workload and its definition are untouched');
    ($rc, $out, $err) = wlcli('forget', 'old2', '--json');
    is($rc, 0, 'forget --json');
    is(decode_json($out)->{name}, 'old2', 'the JSON names it');
    for my $bad ([ 'forget', 'old2', 'extra' ], [ 'forget', 'old2', '--forget' ], [ 'forget', 'old2', '--vm', 'x' ], ['forget']) {
        ($rc) = wlcli(@$bad);
        is($rc, 2, 'usage: ' . join(' ', @$bad));
    }
    ($rc) = wlcli('forget', 'Bad/Name');
    is($rc, 2, 'a name that cannot be a workload: usage');
    # the event line: the first forget was a real one
    like($out . $err, qr/./, 'forget prints');
}

#--- log levels: a refusal at notice, a failure at error
{
    my $bin = "$tmp/logbin";
    mkdir $bin;
    open(my $sh, '>', "$bin/logger") or die;
    print {$sh} "#!/bin/bash\necho \"\$*\" >> \"$tmp/logger.log\"\n";
    close $sh;
    chmod 0755, "$bin/logger";
    local $ENV{PATH} = "$bin:$ENV{PATH}";
    local $ENV{HPS_WORKLOAD_NO_SYSLOG};
    delete $ENV{HPS_WORKLOAD_NO_SYSLOG};
    my $lines = sub { return -e "$tmp/logger.log" ? split(/\n/, TenantFixture::slurp("$tmp/logger.log")) : () };
    my $reset = sub { unlink "$tmp/logger.log" };
    my $tenant_lines = sub { my ($level) = @_; return grep { /local0\.$level /i && /hps-tenant: / } $lines->() };

    # five bad definitions: five notices, no error
    $reset->();
    for my $i (1 .. 5) {
        my $d = TenantFixture::tdef("bad$i");
        $d->{vms}[0]{priority} = 1;    # not available to a tenant
        my ($rc) = tdefine('acme', "bad$i", $d);
        is($rc, 3, "a refused define $i");
    }
    is(scalar($tenant_lines->('err')), 0, 'five refused defines: no error line from hps-tenant') or diag join "\n", $lines->();
    is(scalar($tenant_lines->('notice')), 5, 'five notice lines') or diag join "\n", $lines->();
    ok(!(grep { /local0\.err / } $lines->()), 'no error line at all') or diag join "\n", $lines->();

    # a define that fails (the allocation's host does not resolve): error
    $reset->();
    TenantFixture::alloc($f, 'acme', mem_mib => 4096, vcpus => 4, disk_gib => 100, workloads => 5, nets => ['mgmt'], host => 'no-such-host');
    my ($rc) = tdefine('acme', 'f1', TenantFixture::tdef('f1'));
    is($rc, 1, 'a define that cannot be placed: failed');
    is(scalar($tenant_lines->('err')), 1, 'logged at error') or diag join "\n", $lines->();
    TenantFixture::alloc($f, 'acme', mem_mib => 4096, vcpus => 4, disk_gib => 100, workloads => 5, nets => ['mgmt'], host => 'sch-001');

    # create, destroy and the power verbs: refused by the node (exit 3) is notice, failed (exit 1) is error
    tdefine('acme', 'lv', TenantFixture::tdef('lv'));
    for my $verb ([ 'create', 'lv' ]) {
        $reset->();
        local $ENV{FAKE_NODE_EXIT} = 3;
        ($rc) = tenant('acme', @$verb);
        isnt($rc, 0, "$verb->[0] refused by the node");
        ok(!(grep { /local0\.err / } $lines->()), "$verb->[0] refused: no error line") or diag join "\n", $lines->();
        ok((grep { /local0\.notice .*hps-tenant: create lv not accepted for tenant acme/ } $lines->()), 'a notice line from hps-tenant');
    }
    {
        local $ENV{HPS_WORKLOAD_NO_SYSLOG} = 1;    # what the refused create left: removed quietly
        tenant('acme', 'destroy', 'lv', '--forget');
        tdefine('acme', 'lv', TenantFixture::tdef('lv'));
    }
    $reset->();
    {
        local $ENV{FAKE_NODE_EXIT} = 1;
        ($rc) = tenant('acme', 'create', 'lv');
        is($rc, 1, 'create failed by the node');
        ok((grep { /local0\.err .*hps-tenant: create lv failed for tenant acme/ } $lines->()), 'a failure is logged at error');
    }
    # tidy up: what the failed creates left
    $ENV{HPS_WORKLOAD_NO_SYSLOG} = 1;
    tenant('acme', 'destroy', 'lv', '--forget');
    tdefine('acme', 'lv', TenantFixture::tdef('lv'));
    tenant('acme', 'create', 'lv');
    delete $ENV{HPS_WORKLOAD_NO_SYSLOG};
    $reset->();
    {
        local $ENV{FAKE_NODE_EXIT} = 3;
        ($rc) = tenant('acme', 'start', 'lv');
        isnt($rc, 0, 'start refused');
        ok(!(grep { /local0\.err / } $lines->()), 'a refused start: no error line') or diag join "\n", $lines->();
        $reset->();
        ($rc) = tenant('acme', 'stop', 'lv');
        ok(!(grep { /local0\.err / } $lines->()), 'a refused stop: no error line') or diag join "\n", $lines->();
        $reset->();
        ($rc) = tenant('acme', 'destroy', 'lv');
        ok(!(grep { /local0\.err / } $lines->()), 'a refused destroy: no error line') or diag join "\n", $lines->();
    }
    $reset->();
    {
        local $ENV{FAKE_NODE_EXIT} = 1;
        ($rc) = tenant('acme', 'start', 'lv');
        is($rc, 1, 'start failed');
        ok((grep { /local0\.err .*hps-tenant: start lv failed for tenant acme/ } $lines->()), 'a failed start: error');
    }
}

done_testing;
