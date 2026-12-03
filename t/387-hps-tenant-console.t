#!/usr/bin/env perl
# bin/hps-tenant console and images (docs/TENANTS.md): a tenant reads the serial console text of its own
# machines and the names and sizes of the images a definition may name. The refusal of a workload that is not
# the tenant's is the one of status; nothing HPS adds to the text (a heading naming the compute host, a node
# call line, a node's own words) reaches the tenant; a console that cannot be read is said without a host.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use Encode ();
use File::Temp qw(tempdir);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use DrainFixture;

sub with_tenant { my ($name, $t) = @_; my $d = DrainFixture::wdef($name, undef); $d->{tenant} = $t if defined $t; return $d }

my ($f, $wl) = DrainFixture::setup();
for my $w ([ 'acme-web', 'acme' ], [ 'beta-web', 'beta' ], [ 'loose', undef ]) {
    StorageFixture::write_def($f, with_tenant(@$w));
    $wl->run('create', $w->[0]);
    $wl->run('start', $w->[0]);
}
{
    my $d = with_tenant('acme-duo', 'acme');
    my %second = %{ $d->{vms}[0] };
    $second{name} = 'acme-duo-b';
    $second{disks} = [ { name => 'root', size => '10G', legs => [ { host => $DrainFixture::HOST, pool => 'lab' } ] } ];
    push @{ $d->{vms} }, \%second;
    StorageFixture::write_def($f, $d);
    $wl->run('create', 'acme-duo');
    $wl->run('start', 'acme-duo');
}
StorageFixture::write_def($f, with_tenant('acme-made', 'acme'));    # defined, never created: no record
my $tmp = tempdir(CLEANUP => 1);
StorageFixture::write_hps_run_shim("$tmp/hps-run");
local $ENV{HPS_CONFIG_BASE}        = $f->{base};
local $ENV{HPS_SYSTEM_REGISTRY}    = "$f->{base}/system.db";
local $ENV{HPS_RESOURCES}          = $f->{base};
local $ENV{HPS_RUN_CMD}            = "$tmp/hps-run";
local $ENV{SHIM_DIR}               = $tmp;
local $ENV{HPS_WORKLOAD_NO_SYSLOG} = 1;
local $ENV{SUDO_USER}              = 'tester';

sub run_tool {
    my ($bin, @a) = @_;
    my @cmd = map { "'$_'" } ($^X, "-I$Bin/../lib/perl", "$Bin/../bin/$bin", @a);
    my $out = qx(@cmd 2>$tmp/stderr);
    my $rc = $? >> 8;
    open(my $e, '<', "$tmp/stderr") or die;
    local $/;
    my $err = <$e>;
    return ($rc, $out, $err);
}
sub run { return run_tool('hps-tenant', @_) }
sub calls { return -e "$tmp/args" ? do { open(my $h, '<', "$tmp/args") or die; my @l = <$h>; @l } : () }
sub slurp { my ($p) = @_; open(my $h, '<', $p) or die "$p: $!"; local $/; return scalar <$h> }
sub reset_calls { unlink "$tmp/args"; return }
sub norm { my ($t, $name) = @_; $t =~ s/\Q$name\E/<NAME>/g; return $t }
# What a tenant must never see: a compute host, a MAC, the node's own words, a call line.
my $LEAK = qr/sch-001|\Q$StorageFixture::MAC\E|vm-console-log|node complains|node says hi|\+ tail|\/var\/log|hps-run|\bon sch|^== \S+ on /m;

#--- the console of an own machine
{
    local $ENV{FAKE_CONSOLE_OUT} = "boot\nlogin: ok\nPROBE s1 seq=7";
    local $ENV{FAKE_NODE_STDERR} = '+ tail -n 60 /var/log/libvirt/qemu/acme-web-vm-serial.log on sch-001';
    reset_calls();
    my ($rc, $out, $err) = run('acme', 'console', 'acme-web');
    is($rc, 0, 'console of an own workload exits 0') or diag $err;
    is($out, "boot\nlogin: ok\nPROBE s1 seq=7\n", 'the guest\'s text and nothing else');
    is($err, '', 'nothing on stderr');
    unlike($out . $err, $LEAK, 'no host, no node call line, no node word');
    # The same node answer through the operator's tool carries what HPS adds: the check above can tell.
    my ($oc, $oout, $oerr) = run_tool('hps-workload', 'console', 'acme-web');
    like($oout, qr/^== acme-web-vm on sch-001$/m, 'hps-workload console heads the text with the compute host');
    like($oout, $LEAK, 'and the leak check sees it');
    reset_calls();
    run('acme', 'console', 'acme-web');
    my @c = grep { /vm-console-log/ } calls();
    is(scalar @c, 1, 'one console read');
    like($c[0], qr/vm-console-log acme-web-vm --lines 200$/, 'the default is 200 lines, the operator\'s (the node\'s) default');
    ok(!(grep { /vm-start|vm-stop|vm-define/ } calls()), 'nothing is changed on a node');

    reset_calls();
    ($rc, $out, $err) = run('acme', 'console', 'acme-web', '--lines', '5');
    is($rc, 0, '--lines 5 exits 0');
    like((grep { /vm-console-log/ } calls())[0], qr/vm-console-log acme-web-vm --lines 5$/, '--lines 5 limits the read');
    reset_calls();
    run('acme', 'console', 'acme-web', '--lines=500', '--vm', 'acme-web-vm');
    like((grep { /vm-console-log/ } calls())[0], qr/--lines 500$/, '--lines=500 is the top');

    ($rc, $out, $err) = run('acme', 'console', 'acme-web', '--json', '--lines', '3');
    is($rc, 0, '--json exits 0');
    my $j = decode_json($out);
    is($j->{workload}, 'acme-web', 'json: the workload');
    is($j->{tenant}, 'acme', 'json: the tenant');
    is($j->{lines}, 3, 'json: the lines');
    is_deeply($j->{machines}, [ { vm => 'acme-web-vm', log => "boot\nlogin: ok\nPROBE s1 seq=7\n" } ], 'json: the machine and its text');
    unlike($out . $err, $LEAK, 'json: no host or node text');
}

#--- what the guest printed is passed through; control bytes are as hps-workload console leaves them
{
    local $ENV{FAKE_CONSOLE_OUT} = "line one\nsch-001 login: ";
    my ($rc, $out) = run('acme', 'console', 'acme-web');
    like($out, qr/^sch-001 login: $/m, 'a name the guest printed itself is not touched');
}

#--- the default and the top, against the operator's console verb; no --grep (the operator's has none)
{
    my $src = slurp("$Bin/../bin/hps-tenant");
    my ($def) = $src =~ /\$CONSOLE_DEFAULT_LINES\s*=\s*(\d+)/;
    my $node = slurp("$Bin/../node-manager/nixos-26/scripts/vm-console-log");
    my ($op) = $node =~ /^LINES_N=(\d+)/m;
    ok(defined $def && defined $op && $def >= $op, "the tenant default ($def) is no smaller than the operator's ($op)");
    my ($rc, $out, $err) = run('acme', 'console', 'acme-web', '--help');
    is($rc, 2, 'an option the operator\'s console verb has not (--help) is usage');
    ($rc, $out, $err) = run('acme', 'console', 'acme-web', '--grep', 'x');
    is($rc, 2, 'no --grep: the operator\'s console verb has none');
    like($err, qr/unknown option --grep/, 'and it is named unknown');
    ($rc, $out, $err) = run('acme', 'console', 'acme-web', '--lines', '501');
    like($err, qr/--lines is a number from 1 to 500/, 'the usage text states the top');
    unlike(slurp("$Bin/../bin/hps-workload"), qr/--grep/, 'hps-workload console has no --grep');
    ($rc, $out, $err) = run('acme', 'console');
    like($err, qr/console <workload> \[--vm NAME\] \[--lines N\] \[--json\]\s+\(N: 1 to 500, default 200\)/, 'the usage line says 1 to 500, default 200');
}

#--- UTF-8 in the guest's text: byte-exact, no warning, once
{
    my $text = "caf\xc3\xa9 \xe2\x94\x80\xe2\x95\x90 \xe2\x80\xa2 ready";    # bytes: e-acute, box drawing, bullet
    local $ENV{FAKE_CONSOLE_OUT} = $text;
    my ($rc, $out, $err) = run('acme', 'console', 'acme-web');
    is($rc, 0, 'console with UTF-8 exits 0');
    is($out, "$text\n", 'the text arrives byte for byte');
    is($err, '', 'nothing on stderr: no Wide character warning');
    ($rc, $out, $err) = run('acme', 'console', 'acme-web', '--json');
    is($err, '', 'json: nothing on stderr');
    is(decode_json($out)->{machines}[0]{log}, Encode::decode('UTF-8', "$text\n"), 'json: the characters intact');
    ($rc, $out, $err) = run('acme', 'console', 'acme-duo');
    is($out, "== acme-duo-vm\n$text\n== acme-duo-b\n$text\n", 'two machines: byte for byte too');
    is($err, '', 'two machines: nothing on stderr');
}

#--- two machines, and --vm
{
    local $ENV{FAKE_CONSOLE_OUT} = 'hello';
    reset_calls();
    my ($rc, $out, $err) = run('acme', 'console', 'acme-duo');
    is($rc, 0, 'a workload of two machines exits 0') or diag $err;
    is($out, "== acme-duo-vm\nhello\n== acme-duo-b\nhello\n", 'each under the machine\'s own name, no host');
    reset_calls();
    ($rc, $out, $err) = run('acme', 'console', 'acme-duo', '--vm', 'acme-duo-b');
    is($out, "hello\n", '--vm: that machine alone, with no heading');
    my @c = grep { /vm-console-log/ } calls();
    is(scalar @c, 1, '--vm: one read');
    like($c[0], qr/vm-console-log acme-duo-b /, '--vm: of that machine');
    ($rc, $out, $err) = run('acme', 'console', 'acme-duo', '--vm', 'ghost');
    is($rc, 3, '--vm of a machine it has not: refused (3)');
    is($err, "hps-tenant: console acme-duo: no machine ghost in it\n", 'with one line');
    is($out, '', 'and nothing on stdout');
}

#--- the refusal is status's, and the three cases are not told apart
{
    reset_calls();
    my %got;
    for my $w ([ 'another tenant\'s', 'beta-web' ], [ 'of no tenant', 'loose' ], [ 'missing', 'nothing-here' ], [ 'defined, not created', 'acme-made' ]) {
        my ($rc, $out, $err) = run('acme', 'console', $w->[1]);
        is($rc, 3, "console of a workload $w->[0]: refused (3)") if $w->[1] ne 'acme-made';
        $got{ $w->[1] } = [ $rc, $out, norm($err, $w->[1]) ];
    }
    is_deeply($got{'beta-web'}, $got{'loose'}, 'another tenant\'s and no tenant\'s: identical');
    is_deeply($got{'beta-web'}, $got{'nothing-here'}, 'another tenant\'s and a missing one: identical');
    is($got{'beta-web'}[1], '', 'nothing on stdout');
    is($got{'beta-web'}[2], "hps-tenant: no workload <NAME> of tenant acme\n", 'the line status gives');
    my ($src, $sout, $serr) = run('acme', 'status', 'beta-web');
    is_deeply([ $src, $sout, norm($serr, 'beta-web') ], $got{'beta-web'}, 'the same as status of that workload');
    ok(!(grep { /vm-console-log|vm-status/ } calls()), 'no node was asked for any of them');
    my ($rc, $out, $err) = run('acme', 'console', 'beta-web', '--vm', 'beta-web-vm', '--lines', '5');
    is_deeply([ $rc, $out, norm($err, 'beta-web') ], $got{'beta-web'}, 'with options too: the same refusal');
}

#--- usage
{
    my %case = (
        'no workload'        => [ 'acme', 'console' ],
        'two workloads'      => [ 'acme', 'console', 'acme-web', 'acme-duo' ],
        '--lines 0'          => [ 'acme', 'console', 'acme-web', '--lines', '0' ],
        '--lines 501'        => [ 'acme', 'console', 'acme-web', '--lines', '501' ],
        '--lines 10000'      => [ 'acme', 'console', 'acme-web', '--lines', '10000' ],
        '--lines text'       => [ 'acme', 'console', 'acme-web', '--lines', 'many' ],
        '--lines negative'   => [ 'acme', 'console', 'acme-web', '--lines', '-1' ],
        '--lines empty'      => [ 'acme', 'console', 'acme-web', '--lines=' ],
        '--lines no value'   => [ 'acme', 'console', 'acme-web', '--lines' ],
        '--lines twice'      => [ 'acme', 'console', 'acme-web', '--lines', '5', '--lines', '6' ],
        '--vm no value'      => [ 'acme', 'console', 'acme-web', '--vm' ],
        '--vm a bad name'    => [ 'acme', 'console', 'acme-web', '--vm', 'A_b' ],
        '--vm another option' => [ 'acme', 'console', 'acme-web', '--vm', '--json' ],
        '--lines on status'  => [ 'acme', 'status', 'acme-web', '--lines', '5' ],
        '--vm on start'      => [ 'acme', 'start', 'acme-web', '--vm', 'acme-web-vm' ],
        '--vm on images'     => [ 'acme', 'images', '--vm', 'x' ],
        'images with a name' => [ 'acme', 'images', 'debian' ],
        'images --force'     => [ 'acme', 'images', '--force' ],
    );
    reset_calls();
    for my $what (sort keys %case) {
        my ($rc, $out) = run(@{ $case{$what} });
        is($rc, 2, "usage: $what -> 2");
        is($out, '', "usage: $what -> no output");
    }
    is(scalar(() = calls()), 0, 'usage errors send nothing to a node');
}

#--- a console that cannot be read, and a machine that is not running
{
    my $msg = "hps-tenant: the console of acme-web cannot be read now; the HPS operator has the detail\n";
    my $logger = "$tmp/bin";
    mkdir $logger;
    open(my $l, '>', "$logger/logger") or die;
    print {$l} "#!/bin/bash\necho \"\$*\" >> '$tmp/syslog'\n";
    close $l;
    chmod 0755, "$logger/logger";
    local $ENV{PATH} = "$logger:$ENV{PATH}";
    local $ENV{HPS_WORKLOAD_NO_SYSLOG} = 0;
    {
        local $ENV{FAKE_NODE_EXIT_vm_console_log} = 4;
        local $ENV{FAKE_NODE_STDERR} = 'no serial log at /var/log/libvirt/qemu/acme-web-vm-serial.log on sch-001';
        my ($rc, $out, $err) = run('acme', 'console', 'acme-web');
        is($rc, 1, 'a console the node cannot read: exit 1');
        is($err, $msg, 'one plain line naming the workload');
        is($out, '', 'nothing on stdout');
        unlike($out . $err, $LEAK, 'no host');
        my $log = -e "$tmp/syslog" ? slurp("$tmp/syslog") : '';
        like($log, qr/hps-tenant: console acme-web failed for tenant acme: .*acme-web-vm/, 'the detail is in the operator\'s event log');
        ($rc, $out, $err) = run('acme', 'console', 'acme-web', '--json');
        is($rc, 1, '--json: exit 1');
        is_deeply(decode_json($out)->{machines}, [], '--json: no machine text');
        is($err, $msg, '--json: the same line');
    }
    {
        local $ENV{FAKE_VM_STATE} = 'shut off';
        reset_calls();
        my ($rc, $out, $err) = run('acme', 'console', 'acme-web');
        is($rc, 1, 'a machine that is not running: exit 1');
        is($err, $msg, 'the same plain line');
        ok(!(grep { /vm-console-log/ } calls()), 'its console is not asked for');
    }
    {
        local $ENV{FAKE_RUN_RC} = 1;
        my ($rc, $out, $err) = run('acme', 'console', 'acme-web');
        is($rc, 1, 'a node that cannot be reached: exit 1');
        is($err, $msg, 'the same plain line');
        unlike($out . $err, $LEAK, 'no host');
    }
}

#--- images
{
    my $dir = "$f->{base}/images";
    mkdir $dir;
    for my $i ([ 'debian-13-generic-amd64', 1048576 ], [ 'alpine-3', 2048 ]) {
        open(my $h, '>', "$dir/$i->[0].qcow2") or die;
        print {$h} 'x' x $i->[1];
        close $h;
        open($h, '>', "$dir/$i->[0].sha256") or die;
        print {$h} ('a' x 64) . "\n";
        close $h;
    }
    my ($rc, $out, $err) = run('acme', 'images');
    is($rc, 0, 'images exits 0') or diag $err;
    is($out, sprintf("%-32s %12d\n%-32s %12d\n", 'alpine-3', 2048, 'debian-13-generic-amd64', 1048576), 'names and sizes, sorted');
    is($err, '', 'nothing on stderr');
    unlike($out . $err, qr{/|\Q$f->{base}\E|[0-9a-f]{64}|sch-001|qcow2}, 'no path, no sum, no suffix, no host');
    ($rc, $out, $err) = run('acme', 'images', '--json');
    is_deeply(decode_json($out), { tenant => 'acme', images => [ { name => 'alpine-3', size => 2048 }, { name => 'debian-13-generic-amd64', size => 1048576 } ] }, 'images --json');
    unlike($out, qr{/|[0-9a-f]{64}|mtime|sha256|qcow2}, 'json: nothing but names and sizes');
    my ($oc, $oout) = run_tool('hps-workload', 'images');
    like($oout, qr/^alpine-3\s+2048\s/m, 'hps-workload images lists the same images');
    unlink glob("$dir/*");
    ($rc, $out) = run('acme', 'images');
    is($out, "no images in the catalogue\n", 'an empty catalogue says so');
    ($rc, $out) = run('acme', 'images', '--json');
    is_deeply(decode_json($out)->{images}, [], 'json: an empty list');
}

done_testing;
