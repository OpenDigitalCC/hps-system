#!/usr/bin/env perl
# bin/hps-tenant: the verbs on a tenant's own workloads, and the refusals. The
# refusals are tested harder than the successes: another tenant's workload, a
# workload of no tenant and a workload that does not exist give the same refusal
# text and exit status, and nothing is sent to a node.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use File::Temp qw(tempdir);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use DrainFixture;

sub with_tenant { my ($name, $t) = @_; my $d = DrainFixture::wdef($name, undef); $d->{tenant} = $t if defined $t; return $d }

my ($f, $wl) = DrainFixture::setup();
for my $w ([ 'acme-web', 'acme' ], [ 'acme-db', 'acme' ], [ 'evil-web', 'acme-evil' ], [ 'beta-web', 'beta' ], [ 'loose', undef ]) {
    StorageFixture::write_def($f, with_tenant(@$w));
    $wl->run('create', $w->[0]);
    $wl->run('start', $w->[0]);
}
my $tmp = tempdir(CLEANUP => 1);
StorageFixture::write_hps_run_shim("$tmp/hps-run");
local $ENV{HPS_CONFIG_BASE}        = $f->{base};
local $ENV{HPS_SYSTEM_REGISTRY}    = "$f->{base}/system.db";
local $ENV{HPS_RESOURCES}          = $f->{base};
local $ENV{HPS_RUN_CMD}            = "$tmp/hps-run";
local $ENV{SHIM_DIR}               = $tmp;
local $ENV{HPS_WORKLOAD_NO_SYSLOG} = 1;
local $ENV{SUDO_USER}              = 'tester';

# run(@args): ($exit, stdout, stderr)
sub run {
    my @cmd = map { "'$_'" } ($^X, "-I$Bin/../lib/perl", "$Bin/../bin/hps-tenant", @_);
    my $out = qx(@cmd 2>$tmp/stderr);
    my $rc = $? >> 8;
    open(my $e, '<', "$tmp/stderr") or die;
    local $/;
    my $err = <$e>;
    return ($rc, $out, $err);
}
sub calls { return -e "$tmp/args" ? do { open(my $h, '<', "$tmp/args") or die; my @l = <$h>; @l } : () }
sub reset_calls { unlink "$tmp/args"; return }
sub node_state { return DrainFixture::state($f, $_[0]) }
sub norm { my ($t, $name) = @_; $t =~ s/\Q$name\E/<NAME>/g; return $t }

#--- usage: exit 2, nothing sent
{
    my %case = (
        'no arguments'                 => [],
        'a tenant alone'               => ['acme'],
        'a bad tenant'                 => [ 'Acme', 'list' ],
        'an empty tenant'              => [ '', 'list' ],
        'a tenant with a newline'      => [ "acme\n", 'list' ],
        'an unknown verb'              => [ 'acme', 'frobnicate', 'acme-web' ],
        'set'                          => [ 'acme', 'set', 'acme-web', '--tenant', 'beta' ],
        'undefine'                     => [ 'acme', 'undefine', 'acme-web' ],
        'grow-disk'                    => [ 'acme', 'grow-disk', 'acme-web' ],
        'a verb that takes a name, with none' => [ 'acme', 'destroy' ],
        '--forget on stop'             => [ 'acme', 'stop', 'acme-web', '--forget' ],
        '--replace on list'            => [ 'acme', 'list', '--replace' ],
        'set-class'                    => [ 'acme', 'set-class', 'acme-web', '1' ],
        'console without a workload'   => [ 'acme', 'console' ],
        'suspend'                      => [ 'acme', 'suspend', 'acme-web' ],
        'drain'                        => [ 'acme', 'drain', 'sch-001' ],
        'an empty verb'                => [ 'acme', '' ],
        'the verb in upper case'       => [ 'acme', 'LIST' ],
        'list with a workload'         => [ 'acme', 'list', 'acme-web' ],
        'status without a workload'    => [ 'acme', 'status' ],
        'start without a workload'     => [ 'acme', 'start' ],
        'stop with two workloads'      => [ 'acme', 'stop', 'acme-web', 'acme-db' ],
        'restart with two workloads'   => [ 'acme', 'restart', 'acme-web', 'acme-db' ],
        'an unknown option'            => [ 'acme', 'list', '--all' ],
        'a hps-workload option'        => [ 'acme', 'start', 'acme-web', '--vm', 'acme-web-vm' ],
        '--dry-run'                    => [ 'acme', 'start', 'acme-web', '--dry-run' ],
        '--force on start'             => [ 'acme', 'start', 'acme-web', '--force' ],
        '--no-boot-wait'               => [ 'acme', 'start', 'acme-web', '--no-boot-wait' ],
        '--json twice'                 => [ 'acme', 'list', '--json', '--json' ],
        'a bare dash'                  => [ 'acme', 'list', '-' ],
        'a leading option'             => [ '--tenant', 'acme', 'list' ],
    );
    for my $what (sort keys %case) {
        my ($rc, $out, $err) = run(@{ $case{$what} });
        is($rc, 2, "usage: $what -> 2");
        is($out, '', "usage: $what -> no output on stdout");
    }
    is(scalar(() = calls()), 0, 'usage errors send nothing to a node');
    is(node_state('acme-web'), 'running', 'and change nothing');
}

#--- list: the tenant's own workloads and nothing else
{
    my ($rc, $out, $err) = run('acme', 'list');
    is($rc, 0, 'list exits 0');
    like($out, qr/^NAME\s+STATE\s+CLASS\s+VMS\s+ADDRESS\s+CREATED$/m, 'list: header');
    like($out, qr/^acme-web\s+running\s/m, 'list: an own workload');
    like($out, qr/^acme-db\s+running\s/m, 'list: the other own workload');
    unlike($out, qr/evil-web|beta-web|loose|acme-evil|beta/, 'list: nothing of another tenant or of no tenant');
    unlike($out . $err, qr/sch-001|\Q$StorageFixture::MAC\E|PROJECT|HOST/, 'list: no host, no project');
    is($err, '', 'list: nothing on stderr');
    ($rc, $out) = run('acme', 'list', '--json');
    my $j = decode_json($out);
    is_deeply([ map { $_->{name} } @{ $j->{workloads} } ], [qw(acme-db acme-web)], 'list --json: the own workloads, sorted');
    is($j->{tenant}, 'acme', 'list --json: the tenant');
    is_deeply([ map { $_->{tenant} } @{ $j->{workloads} } ], [qw(acme acme)], 'list --json: every row is the tenant\'s');
    unlike($out, qr/sch-001|evil|beta|loose|"hosts"|"project"/, 'list --json: no host, no project, nothing of another');
    ($rc, $out) = run('acme-evil', 'list');
    like($out, qr/^evil-web\s/m, 'the tenant acme-evil sees its own');
    unlike($out, qr/acme-web|acme-db/, 'and none of acme\'s: a prefix is no match');
    ($rc, $out) = run('beta', 'list', '--json');
    is_deeply([ map { $_->{name} } @{ decode_json($out)->{workloads} } ], ['beta-web'], 'beta: its own only');
    ($rc, $out, $err) = run('nobody', 'list');
    is($rc, 0, 'a tenant with no workloads: exit 0');
    is($out, "no workloads\n", 'and says none');
    ($rc, $out) = run('nobody', 'list', '--json');
    is_deeply(decode_json($out)->{workloads}, [], 'json: an empty list');
    ($rc, $out) = run('ac', 'list');
    like($out, qr/^no workloads$/, 'a prefix of a tenant name lists nothing');
    is(scalar(() = calls()), 0, 'list sends nothing to a node');
}

#--- status of an own workload: its machines, not the hosts
{
    my ($rc, $out, $err) = run('acme', 'status', 'acme-web');
    is($rc, 0, 'status exits 0') or diag $err;
    like($out, qr/^Workload acme-web: running \(class 3, tenant acme\)$/m, 'status: header with the tenant');
    like($out, qr/^\s+acme-web-vm\s+recorded running\s+node running$/m, 'status: the VM, recorded and node state');
    unlike($out . $err, qr/sch-001|\Q$StorageFixture::MAC\E|mirror|MIRROR|md\/|zvol|iqn|nas\b|storage/i, 'status: no host, no storage, no mirror');
    ($rc, $out) = run('acme', 'status', 'acme-web', '--json');
    my $j = decode_json($out);
    is($j->{tenant}, 'acme', 'status --json: tenant');
    is($j->{vms}[0]{vm}, 'acme-web-vm', 'status --json: the VM');
    is($j->{vms}[0]{state}, 'running', 'status --json: the node state');
    ok(!exists $j->{vms}[0]{host}, 'status --json: no host key');
    ok(!exists $j->{vms}[0]{mirrors}, 'status --json: no mirrors key');
    unlike($out, qr/sch-001|\Q$StorageFixture::MAC\E|mirror|"host"|iqn|zvol/i, 'status --json: no host or storage anywhere');
}

#--- start, stop, restart on an own workload
{
    reset_calls();
    my ($rc, $out, $err) = run('acme', 'stop', 'acme-web');
    is($rc, 0, 'stop exits 0') or diag "$out$err";
    is($out, "stop ok: workload acme-web\n", 'stop: the one line');
    is($err, '', 'stop: hps-workload\'s own text is not passed on');
    is(node_state('acme-web'), 'stopped', 'stop: the record says stopped');
    my @c = calls();
    ok((grep { /vm-stop acme-web-vm/ } @c), 'stop: vm-stop was sent for its VM');
    ok(!(grep { /vm-start/ } @c), 'stop: no vm-start');
    is(node_state('acme-db'), 'running', 'stop: its other workload is untouched');
    is(node_state('evil-web'), 'running', 'stop: another tenant\'s workload is untouched');

    reset_calls();
    ($rc, $out, $err) = run('acme', 'start', 'acme-web', '--json');
    is($rc, 0, 'start --json exits 0') or diag "$out$err";
    is_deeply(decode_json($out), { workload => 'acme-web', tenant => 'acme', verb => 'start', ok => JSON::PP::true }, 'start --json: the result');
    is(node_state('acme-web'), 'running', 'start: the record says running');
    ok((grep { /vm-start acme-web-vm/ } calls()), 'start: vm-start was sent');

    reset_calls();
    ($rc, $out, $err) = run('acme', 'restart', 'acme-web');
    is($rc, 0, 'restart exits 0') or diag "$out$err";
    is($out, "restart ok: workload acme-web\n", 'restart: the one line');
    my @verbs = map { /\b(vm-stop|vm-start)\b/ ? $1 : () } calls();
    is_deeply(\@verbs, [qw(vm-stop vm-start)], 'restart: stop, then start, in that order');
    is(node_state('acme-web'), 'running', 'restart: running again');
    is_deeply(\@{ [ map { /\b(vm-stop|vm-start)\b/ ? $1 : () } grep { /evil|beta|loose/ } calls() ] }, [], 'restart: nothing sent for another workload');
}

#--- failures of the node side are told in one generic line
{
    reset_calls();
    local $ENV{FAKE_RUN_RC} = 1;
    my ($rc, $out, $err) = run('acme', 'stop', 'acme-web');
    is($rc, 1, 'stop that fails: exit 1 (3 is for the refusal of a workload)');
    like($err, qr/^hps-tenant: stop acme-web: stop failed; the HPS operator has the detail$/m, 'one generic line');
    unlike($out . $err, qr/no registered agent|hps-run|sch-001|\Q$StorageFixture::MAC\E/, 'no node text, no host');
    ($rc, $out, $err) = run('acme', 'restart', 'acme-web');
    is($rc, 1, 'restart whose stop fails: exit 1');
    ok(!(grep { /vm-start/ } calls()), 'restart: no start after a failed stop');
    ($rc, $out, $err) = run('acme', 'status', 'acme-web');
    is($rc, 1, 'status with a failing node call: exit 1');
    like($out, qr/\(a node call failed\)/, 'status: says so');
    unlike($out . $err, qr/no registered agent|hps-run|sch-001|node complains/, 'status: no node text, no host');
    ($rc, $out, $err) = run('acme', 'restart', 'acme-web', '--json');
    is($rc, 1, 'restart --json that fails: exit 1');
    is(decode_json($out)->{ok}, JSON::PP::false, 'and the JSON says ok false');
}

#--- the refusals
{
    reset_calls();
    my %before = map { $_ => node_state($_) } qw(acme-web acme-db evil-web beta-web loose);
    my %refused;
    # Each verb, the same typed name, three kinds of "not the tenant's": another tenant's, none, and missing.
    for my $verb (qw(status start stop restart)) {
        my %ans;
        for my $case ([ 'another tenant', 'beta-web' ], [ 'no tenant', 'loose' ], [ 'a prefix tenant', 'evil-web' ], [ 'missing', 'ghost' ],
            [ 'an invalid name', 'Bad Name' ], [ 'a path', '../acme-web' ], [ 'a name with a newline', "acme-web\n" ], [ 'too long', 'a' . ('b' x 40) ],
            [ 'the empty name', '' ]) {
            my ($what, $name) = @$case;
            my @args = ('acme', $verb, $name);
            push @args, '--json' if $verb eq 'status' && $what eq 'another tenant';
            my ($rc, $out, $err) = run(@args);
            is($rc, 3, "$verb of $what: exit 3");
            is($out, '', "$verb of $what: nothing on stdout");
            like($err, qr/\Ahps-tenant: no workload \S* of tenant acme\n\z/, "$verb of $what: the one refusal line");
            $ans{$what} = [$rc];
        }
        # the three kinds that name a well-formed workload give identical text and status
        my @kinds = ('another tenant', 'no tenant', 'a prefix tenant', 'missing');
        is_deeply([ map { $ans{$_}[0] } @kinds ], [ (3) x 4 ], "$verb: the same exit status for all four");
        my %names = ('another tenant' => 'beta-web', 'no tenant' => 'loose', 'a prefix tenant' => 'evil-web', 'missing' => 'ghost');
        my %text = map { $_ => norm((run('acme', $verb, $names{$_}))[2], $names{$_}) } @kinds;
        is_deeply([ map { $text{$_} } @kinds ], [ ($text{missing}) x 4 ], "$verb: byte-identical refusal text once the typed name is masked");
    }
    is(scalar(() = calls()), 0, 'no refusal sent anything to a node');
    is_deeply({ map { $_ => node_state($_) } keys %before }, \%before, 'and no workload changed state');

    # the other direction: acme-evil cannot reach acme's, and acme cannot reach acme-evil's
    my ($rc, $out, $err) = run('acme-evil', 'stop', 'acme-web');
    is($rc, 3, 'acme-evil stopping acme-web: refused');
    ($rc, $out, $err) = run('acme', 'stop', 'evil-web');
    is($rc, 3, 'acme stopping evil-web: refused');
    ($rc, $out, $err) = run('ac', 'status', 'acme-web');
    is($rc, 3, 'a tenant that is a prefix of the owner: refused');
    ($rc, $out, $err) = run('acme-web', 'status', 'acme-web');
    is($rc, 3, 'a tenant named like the workload: refused (the label is the tenant, not the name)');
    is(scalar(() = calls()), 0, 'still nothing sent');

    # a malformed label in the record belongs to no tenant at all
    for my $bad ('Acme', 'acme ', '', 5, [ 'acme' ], JSON::PP::true) {
        DrainFixture::set_rec($f, 'loose', sub { $_[0]{tenant} = $bad });
        for my $t (qw(acme beta loose)) {
            ($rc) = run($t, 'status', 'loose');
            is($rc, 3, "a record label " . (ref $bad ? ref $bad : "'$bad'") . ": refused for tenant $t");
        }
        ($rc, $out) = run('acme', 'list');
        unlike($out, qr/loose/, 'and not listed');
        ($rc, $out) = run('Acme', 'list');
        is($rc, 2, 'the tenant Acme is not a tenant name (usage)');
    }
    DrainFixture::set_rec($f, 'loose', sub { delete $_[0]{tenant} });
    is(scalar(() = calls()), 0, 'still nothing sent');

    # a destroyed workload (no record) is a missing one
    $wl->run('stop', 'acme-db');
    $wl->run('destroy', 'acme-db');
    reset_calls();
    ($rc, $out, $err) = run('acme', 'start', 'acme-db');
    is($rc, 3, 'a destroyed workload (definition kept, no record): refused like a missing one');
    is(scalar(() = calls()), 0, 'nothing sent');
}

#--- the label changing hands moves the access with it
{
    $wl->set_tenant('beta-web', 'acme');
    my ($rc, $out) = run('acme', 'status', 'beta-web');
    is($rc, 0, 'set --tenant acme: acme reaches the workload');
    ($rc) = run('beta', 'status', 'beta-web');
    is($rc, 3, 'and beta no longer does');
    $wl->set_tenant('beta-web', undef);
    ($rc) = run('acme', 'status', 'beta-web');
    is($rc, 3, 'the label removed: nobody reaches it');
}

#--- a guest that does not answer the shutdown: the unforced stop says why, --force forces it
{
    my $why = '[vm-stop] acme-web-vm did not shut off within 60 s; not forcing (use --force)';
    my ($rc, $out, $err);
    {
        local $ENV{FAKE_NODE_EXIT_vm_stop} = 1;
        local $ENV{FAKE_NODE_STDERR}       = $why;
        reset_calls();
        ($rc, $out, $err) = run('acme', 'stop', 'acme-web');
        is($rc, 1, 'stop of a guest that will not shut off: exit 1');
        is($err, "hps-tenant: stop acme-web: the machine did not shut off within 60 s; stop acme-web --force powers it off\n", 'the line says so and names --force');
        is($out, '', 'nothing on stdout');
        unlike($err, qr/operator has the detail|acme-web-vm|vm-stop|sch-001/, 'no generic line, no node word, no machine name of the node');
        ok(!(grep { /vm-stop.* --force/ } calls()), 'the unforced stop did not force');
        reset_calls();
        ($rc, $out, $err) = run('acme', 'restart', 'acme-web');
        is($rc, 1, 'restart whose stop times out: exit 1');
        is($err, "hps-tenant: restart acme-web: the machine did not shut off within 60 s; restart acme-web --force powers it off\n", 'restart names its own --force');
        ok(!(grep { /vm-start/ } calls()), 'restart: no start after it');
        ($rc, $out, $err) = run('acme', 'stop', 'acme-web', '--json');
        is(decode_json($out)->{ok}, JSON::PP::false, '--json: ok false');
        # another failure of the same stop keeps today's wording
        local $ENV{FAKE_NODE_STDERR} = '[vm-stop] libvirt said no';
        ($rc, $out, $err) = run('acme', 'stop', 'acme-web');
        is($err, "hps-tenant: stop acme-web: stop failed; the HPS operator has the detail\n", 'any other failure: the generic line');
        # --force that still fails keeps it too: the hint is for the unforced stop
        reset_calls();
        local $ENV{FAKE_NODE_STDERR} = $why;
        ($rc, $out, $err) = run('acme', 'stop', 'acme-web', '--force');
        is($rc, 1, '--force that still fails: exit 1');
        is($err, "hps-tenant: stop acme-web: stop failed; the HPS operator has the detail\n", 'with the generic line, not the --force hint');
        ok((grep { /vm-stop acme-web-vm --force/ } calls()), 'and the forced stop was asked for');
    }
    reset_calls();
    ($rc, $out, $err) = run('acme', 'stop', 'acme-web', '--force');
    is($rc, 0, 'stop --force of its own workload: exit 0') or diag "$out$err";
    is($out, "stop ok: workload acme-web\n", 'the one line');
    ok((grep { /vm-stop acme-web-vm --force/ } calls()), 'the forced operator stop was run for the machine');
    is(node_state('acme-web'), 'stopped', 'the record says stopped');
    $wl->run('start', 'acme-web');
    reset_calls();
    ($rc, $out, $err) = run('acme', 'restart', 'acme-web', '--force');
    is($rc, 0, 'restart --force: exit 0');
    my @vm = grep { /vm-stop|vm-start/ } calls();
    like($vm[0], qr/vm-stop acme-web-vm --force/, 'restart --force: the stop half is forced');
    unlike($vm[1], qr/--force/, 'the start half is not');
    # the same ownership checks: another tenant's, none's and a missing one are refused, nothing is sent
    reset_calls();
    my %seen;
    for my $n (qw(beta-web loose evil-web ghost)) {
        ($rc, $out, $err) = run('acme', 'stop', $n, '--force');
        is($rc, 3, "stop --force of $n: refused (3)");
        $seen{ norm($err, $n) }++;
    }
    is_deeply([ keys %seen ], ["hps-tenant: no workload <NAME> of tenant acme\n"], 'one refusal text for all of them');
    ($rc) = run('acme-evil', 'stop', 'acme-web', '--force');
    is($rc, 3, 'stop --force of acme\'s workload by acme-evil: refused');
    ($rc) = run('acme', 'restart', 'beta-web', '--force');
    is($rc, 3, 'restart --force of beta\'s workload: refused');
    is(scalar(() = calls()), 0, 'nothing was sent to a node');
    # no other new option: --force is for stop and restart only, and the node's own options are not the tenant's
    for my $c ([ 'start', '--force' ], [ 'destroy', '--force' ], [ 'create', '--force' ], [ 'status', '--force' ], [ 'console', '--force' ],
        [ 'stop', '--timeout', '5' ], [ 'stop', '--no-wait' ], [ 'stop', '--now' ], [ 'stop', '--vm', 'acme-web-vm' ], [ 'stop', '--dry-run' ],
        [ 'stop', '--force=1' ], [ 'stop', '--force', '--force' ]) {
        my ($v, @o) = @$c;
        ($rc, $out) = run('acme', $v, 'acme-web', @o);
        is($rc, 2, "usage: $v @o") or diag $out;
    }
    is(scalar(() = calls()), 0, 'none of them sent anything');
}

#--- destroy of a running guest: hps-workload destroy forces the stop itself after the graceful wait; no hole to close
{
    local $ENV{FAKE_NODE_STDERR} = '[vm-stop] acme-web-vm did not shut off within 60 s; not forcing (use --force)';
    reset_calls();
    my ($rc, $out, $err) = run('acme', 'destroy', 'acme-web');
    is($rc, 0, 'destroy of a running own guest: exit 0') or diag "$out$err";
    ok((grep { /vm-stop acme-web-vm --force/ } calls()), 'its stop is forced by destroy itself');
}

done_testing;
