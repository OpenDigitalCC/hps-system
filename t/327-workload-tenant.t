#!/usr/bin/env perl
# The tenant label on a workload (docs/TENANTS.md): the definition key and its
# validation, the record, set --tenant, list and status, against the workload
# fixture and, for the CLI, a shim hps-run.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use File::Temp qw(tempdir);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use DrainFixture;
use HPS::Workload::List;

sub slurp { my ($p) = @_; open(my $h, '<', $p) or die "$p: $!"; local $/; return scalar <$h> }
sub refusal { my ($def) = @_; return eval { HPS::Workload::validate($def); 1 } ? undef : $@ }
sub with_tenant { my ($name, $t) = @_; my $d = DrainFixture::wdef($name, undef); $d->{tenant} = $t; return $d }

#--- the definition key
{
    ok(!exists HPS::Workload::validate(DrainFixture::wdef('a', undef))->{tenant}, 'no tenant key: the workload belongs to no tenant');
    for my $t ('acme', 'a', 'a1', 'acme-two', 'a' . ('b' x 31)) {
        is(HPS::Workload::validate(with_tenant('a', $t))->{tenant}, $t, "tenant '$t' is accepted");
    }
    my %bad = ('empty' => '', 'upper case' => 'Acme', 'leading digit' => '1acme', 'leading dash' => '-acme', 'a space' => 'ac me',
        'trailing space' => 'acme ', 'leading space' => ' acme', 'a newline' => "acme\n", 'a slash' => 'a/b', 'an underscore' => 'a_b',
        'a dot' => 'a.b', 'a semicolon' => 'a;b', '33 characters' => 'a' . ('b' x 32), 'a number' => 5, 'a numeric string' => '5',
        'true' => JSON::PP::true, 'false' => JSON::PP::false, 'a list' => ['acme'], 'an object' => { tenant => 'acme' }, 'unicode' => "acm\x{e9}");
    for my $what (sort keys %bad) {
        my $e = refusal(with_tenant('a', $bad{$what}));
        is($e && $e->kind, 'refused', "tenant $what is refused");
        like($e && $e->message, qr/^workload: tenant must be a JSON string of 1-32 of a-z 0-9 -, starting with a letter/, "tenant $what: the refusal names the rule");
    }
    my $null = with_tenant('a', 'x');
    $null->{tenant} = undef;
    is((refusal($null) // die)->kind, 'refused', 'tenant null is refused (to have none, leave the key out)');
}

#--- tenant_of: a record is never trusted to be well formed
{
    is(HPS::Workload::tenant_of({ tenant => 'acme' }), 'acme', 'a record with a tenant');
    ok(!defined HPS::Workload::tenant_of({}), 'a record without one: none');
    ok(!defined HPS::Workload::tenant_of(undef), 'no record: none');
    for my $bad ('', 'Acme', 'acme ', "acme\n", 5, [], {}, JSON::PP::true) {
        ok(!defined HPS::Workload::tenant_of({ tenant => $bad }), 'a malformed label in a record is no tenant: ' . (ref $bad || "'$bad'"));
    }
}

#--- define stores it; create records it
{
    my ($f, $wl) = DrainFixture::setup();
    my $js = JSON::PP->new->canonical;
    my $e = eval { $wl->define('a', $js->encode(with_tenant('a', 'Bad Name'))); 1 } ? undef : $@;
    is($e && $e->kind, 'refused', 'define: a bad tenant is refused');
    ok(!-e $wl->definition_path('a'), 'and nothing is written');
    $wl->define('a', $js->encode(with_tenant('a', 'acme')));
    is(decode_json(slurp($wl->definition_path('a')))->{tenant}, 'acme', 'define: the tenant is in the stored definition');
    is($wl->load('a')->{tenant}, 'acme', 'and loads');
    $wl->run('create', 'a');
    is(DrainFixture::rec($f, 'a')->{tenant}, 'acme', 'create: the record carries the tenant');
    StorageFixture::write_def($f, DrainFixture::wdef('plain', undef));
    $wl->run('create', 'plain');
    ok(!exists DrainFixture::rec($f, 'plain')->{tenant}, 'a workload without the key: the record has none');
}

#--- set_tenant
{
    my ($f, $wl) = DrainFixture::setup();
    DrainFixture::make($f, $wl, 'job', undef);
    my $r = $wl->set_tenant('job', 'acme', dry_run => 1);
    is_deeply([ @$r{qw(tenant was definition record dry_run)} ], [ 'acme', undef, 1, 1, 1 ], 'dry run: says none -> acme');
    ok(!exists DrainFixture::rec($f, 'job')->{tenant}, 'dry run: record unchanged');
    ok(!exists decode_json(slurp($wl->definition_path('job')))->{tenant}, 'dry run: definition unchanged');

    DrainFixture::reset_calls($f);
    $r = $wl->set_tenant('job', 'acme');
    is_deeply([ @$r{qw(tenant was definition record)} ], [ 'acme', undef, 1, 1 ], 'set: definition and record');
    is(DrainFixture::rec($f, 'job')->{tenant}, 'acme', 'the record has it');
    is(decode_json(slurp($wl->definition_path('job')))->{tenant}, 'acme', 'the definition has it');
    is($wl->load('job')->{tenant}, 'acme', 'and still loads');
    is(scalar(() = $f->{ce}->calls), 0, 'no node call');
    is(scalar(grep { /set-tenant job: tenant none -> acme by tester \(definition, record\)/ } @{ $f->{log} }), 1, 'logged as one event');
    is(DrainFixture::state($f, 'job'), 'running', 'the guest is untouched');
    is(DrainFixture::rec($f, 'job')->{class}, 3, 'the rest of the record is untouched');

    $r = $wl->set_tenant('job', 'other');
    is($r->{was}, 'acme', 'a change reports the old label');
    is(DrainFixture::rec($f, 'job')->{tenant}, 'other', 'and writes the new one');

    $r = $wl->set_tenant('job', undef);
    is_deeply([ @$r{qw(tenant was)} ], [ undef, 'other' ], 'removal');
    ok(!exists DrainFixture::rec($f, 'job')->{tenant}, 'the record has none');
    ok(!exists decode_json(slurp($wl->definition_path('job')))->{tenant}, 'the definition has none');

    for my $bad ('', 'Acme', 'a b', 'a;b', ('a' x 33), "acme\n", [ 'x' ]) {
        my $e = eval { $wl->set_tenant('job', $bad); 1 } ? undef : $@;
        is($e && $e->kind, 'usage', 'set_tenant refuses ' . (ref $bad || "'" . ($bad =~ s/\n/\\n/r) . "'"));
    }
    ok(!exists DrainFixture::rec($f, 'job')->{tenant}, 'refusals changed nothing');
    my $e = eval { $wl->set_tenant('ghost', 'acme'); 1 } ? undef : $@;
    is($e && $e->kind, 'notfound', 'no definition and no record: not found');

    StorageFixture::write_def($f, DrainFixture::wdef('later', undef));
    $r = $wl->set_tenant('later', 'acme');
    is_deeply([ @$r{qw(definition record)} ], [ 1, 0 ], 'defined, not created: the definition alone');
    ok(!defined DrainFixture::rec($f, 'later'), 'no record is made');
    $wl->run('create', 'later');
    is(DrainFixture::rec($f, 'later')->{tenant}, 'acme', 'a later create records it');

    unlink $wl->definition_path('job');
    $r = $wl->set_tenant('job', 'acme');
    is_deeply([ @$r{qw(definition record)} ], [ 0, 1 ], 'definition gone: the record alone');
    is(DrainFixture::rec($f, 'job')->{tenant}, 'acme', 'the record has it');
}

#--- list and the filter
{
    my ($f, $wl) = DrainFixture::setup();
    for my $w ([ 'aa', 'acme' ], [ 'bb', 'acme-evil' ], [ 'cc', 'beta' ], [ 'dd', undef ]) {
        StorageFixture::write_def($f, with_tenant($w->[0], $w->[1])) if defined $w->[1];
        StorageFixture::write_def($f, DrainFixture::wdef($w->[0], undef)) unless defined $w->[1];
        $wl->run('create', $w->[0]);
    }
    my $rows = HPS::Workload::List::list($wl);
    is_deeply([ map { $_->{tenant} } @$rows ], [ 'acme', 'acme-evil', 'beta', undef ], 'list: each row carries its tenant, null for none');
    is_deeply([ map { $_->{name} } @{ HPS::Workload::List::list($wl, tenant => 'acme') } ], ['aa'], 'the filter is exact: acme is not acme-evil');
    is_deeply([ map { $_->{name} } @{ HPS::Workload::List::list($wl, tenant => 'beta') } ], ['cc'], 'the filter keeps the other tenant apart');
    is_deeply(HPS::Workload::List::list($wl, tenant => 'nobody'), [], 'no match: empty');
    is_deeply(HPS::Workload::List::list($wl, tenant => 'acm'), [], 'a prefix of a tenant matches nothing');
    is_deeply(HPS::Workload::List::list($wl, tenant => ''), [], 'the empty tenant matches nothing (not "no tenant")');
    my $text = HPS::Workload::List::render_list($rows);
    like($text, qr/^NAME\s.*\sCREATED\s+TENANT$/m, 'text header ends with TENANT');
    like($text, qr/^aa\s.*\sacme$/m, 'text: aa is acme');
    like($text, qr/^dd\s.*\s-$/m, 'text: no tenant is a dash');

    # a record whose label is malformed is listed as none and is not matched by any filter
    DrainFixture::set_rec($f, 'dd', sub { $_[0]{tenant} = 'Not A Tenant' });
    is_deeply([ map { $_->{name} } @{ HPS::Workload::List::list($wl, tenant => 'Not A Tenant') } ], [], 'a malformed record label matches no filter');
    ok(!defined((grep { $_->{name} eq 'dd' } @{ HPS::Workload::List::list($wl) })[0]{tenant}), 'and lists as none');

    # status
    my $s = $wl->run('status', 'aa');
    is($s->{tenant}, 'acme', 'status: the tenant');
    is($wl->run('status', 'cc')->{tenant}, 'beta', 'status: another workload, its own tenant');
    ok(!defined $wl->run('status', 'dd')->{tenant}, 'status: none for a malformed label');
}

#--- the CLI
{
    my ($f, $wl) = DrainFixture::setup();
    StorageFixture::write_def($f, with_tenant('web', 'acme'));
    $wl->run('create', 'web');
    StorageFixture::write_def($f, DrainFixture::wdef('db', undef));
    $wl->run('create', 'db');
    my $tmp = tempdir(CLEANUP => 1);
    StorageFixture::write_hps_run_shim("$tmp/hps-run");
    local $ENV{HPS_CONFIG_BASE}        = $f->{base};
    local $ENV{HPS_SYSTEM_REGISTRY}    = "$f->{base}/system.db";
    local $ENV{HPS_RESOURCES}          = $f->{base};
    local $ENV{HPS_RUN_CMD}            = "$tmp/hps-run";
    local $ENV{SHIM_DIR}               = $tmp;
    local $ENV{HPS_WORKLOAD_NO_SYSLOG} = 1;
    local $ENV{SUDO_USER}              = 'tester';
    my $run = sub {
        my $q = join ' ', map { "'$_'" } ($^X, "-I$Bin/../lib/perl", "$Bin/../bin/hps-workload", @_);
        my $out = qx($q 2>&1);
        return ($? >> 8, $out);
    };
    my ($rc, $out) = $run->('list');
    like($out, qr/^web\s.*\sacme$/m, 'cli list: the TENANT column');
    like($out, qr/^db\s.*\s-$/m, 'cli list: none is a dash');
    my $runj = sub {    # stdout only: the JSON
        my $q = join ' ', map { "'$_'" } ($^X, "-I$Bin/../lib/perl", "$Bin/../bin/hps-workload", @_);
        my $o = qx($q 2>/dev/null);
        return ($? >> 8, $o);
    };
    ($rc, $out) = $runj->('list', '--json');
    is_deeply([ map { $_->{tenant} } @{ decode_json($out)->{workloads} } ], [ undef, 'acme' ], 'cli list --json: tenant, null for none');
    ($rc, $out) = $runj->('list', '--json', '--tenant', 'acme');
    is_deeply([ map { $_->{name} } @{ decode_json($out)->{workloads} } ], ['web'], 'cli list --tenant filters');
    ($rc, $out) = $run->('list', '--tenant', 'acm');
    is($rc, 0, 'cli list --tenant with no match exits 0');
    like($out, qr/^no workloads$/m, 'and says none');
    ($rc, $out) = $run->('list', '--tenant', '');
    is($rc, 2, 'cli list --tenant empty: usage');
    ($rc, $out) = $run->('list', '--tenant', 'Bad Name');
    is($rc, 2, 'cli list --tenant bad: usage');
    ($rc, $out) = $run->('start', 'web', '--tenant', 'acme');
    is($rc, 2, 'cli start --tenant: usage (only list and set)');

    ($rc, $out) = $run->('status', 'web');
    is($rc, 0, 'cli status exits 0') or diag $out;
    like($out, qr/^Workload web: \S+ \(class 3, tenant acme\)$/m, 'cli status: the tenant in the header');
    ($rc, $out) = $run->('status', 'db');
    like($out, qr/^Workload db: \S+ \(class 3\)$/m, 'cli status: no tenant, the header as before');
    ($rc, $out) = $runj->('status', 'web', '--json');
    my $j = decode_json($out);
    is($j->{tenant}, 'acme', 'cli status --json: tenant');
    ($rc, $out) = $runj->('status', 'db', '--json');
    ok(exists decode_json($out)->{tenant} && !defined decode_json($out)->{tenant}, 'cli status --json: null for none');

    ($rc, $out) = $run->('set', 'db', '--tenant', 'beta');
    is($rc, 0, 'cli set --tenant: exit 0') or diag $out;
    like($out, qr/set tenant ok: workload db tenant none -> beta in the definition and the record/, 'says what changed');
    is(DrainFixture::rec($f, 'db')->{tenant}, 'beta', 'recorded');
    ($rc, $out) = $runj->('set', 'db', '--tenant', 'gamma', '--dry-run', '--json');
    is($rc, 0, 'cli set --tenant --dry-run --json');
    is(decode_json($out)->{dry_run}, 1, 'dry run reported');
    is(DrainFixture::rec($f, 'db')->{tenant}, 'beta', 'dry run changes nothing');
    ($rc, $out) = $run->('set', 'db', '--tenant', '');
    is($rc, 0, "cli set --tenant '': exit 0") or diag $out;
    like($out, qr/tenant beta -> none/, 'removal said');
    ok(!exists DrainFixture::rec($f, 'db')->{tenant}, 'removed from the record');
    ok(!exists decode_json(slurp($wl->definition_path('db')))->{tenant}, 'removed from the definition');
    ($rc, $out) = $run->('set', 'db', '--tenant', 'Bad Name');
    is($rc, 2, 'cli set --tenant bad: usage');
    ($rc, $out) = $run->('set', 'db', '--tenant', 'acme', '--flavour', 'x');
    is($rc, 2, 'cli set --tenant with another field: usage (it stands alone)');
    ($rc, $out) = $run->('set', 'db', '--tenant', 'acme', '--priority', '2', '--vm', 'db-vm');
    is($rc, 2, 'cli set --tenant with --priority and --vm: usage');
    ok(!exists DrainFixture::rec($f, 'db')->{tenant}, 'the refusals changed nothing');
    ($rc, $out) = $run->('set', 'ghost', '--tenant', 'acme');
    is($rc, 4, 'cli set --tenant of an unknown workload: not found (4)');
    my $bad = JSON::PP->new->encode(with_tenant('nope', 'Bad Name'));
    open(my $p, '|-', "'$^X' '-I$Bin/../lib/perl' '$Bin/../bin/hps-workload' define nope > '$f->{base}/define.out' 2>&1") or die;
    print {$p} $bad;
    close $p;
    is($? >> 8, 3, 'cli define with a bad tenant: refused (3)');
    like(slurp("$f->{base}/define.out"), qr/workload: tenant must be a JSON string/, 'with the reason');
}

done_testing;
