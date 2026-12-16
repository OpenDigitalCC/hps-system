#!/usr/bin/env perl
# The management forms of the HPS Console TUI (operator-menu/hps/hps.d/manage-*.form, docs/OPERATOR-MENU.md,
# "Management actions"): power, host VMs, drain, maintenance, workloads, storage and tenants. Each form is held to one
# exact command line, built from sample field values the way ccfe builds it. A form that calls hps-menu-manage has the
# helper run against a recording stand-in for the operator client (scripts/tests/data/operator-menu/fake-hps-op), and
# every call made is run through the real ips-admin gate (ips-admin/<tool>) with a stub in place of the tool: the gate
# admits each verb form, and while the state is frozen it refuses each write with its own message and lets the reads
# through. The reads of the tenants (hps-tenant-admin) are refused by the gate while the state is frozen: that is the
# gate's rule, and the menu shows its message.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use JSON::PP;
use FindBin qw($Bin);

my $root = "$Bin/..";
my $bin  = "$root/operator-menu/bin";
my $tree = "$root/operator-menu/hps/hps.d";
my $fake = "$root/scripts/tests/data/operator-menu/fake-hps-op";

sub slurp {
    my ($f) = @_;
    open( my $fh, '<', $f ) or return q{};
    local $/;
    my $t = <$fh>;
    return defined $t ? $t : q{};
}

my $work = tempdir( CLEANUP => 1 );
mkdir "$work/$_" for qw(sys sys/bin bin config log);
open( my $hc, '>', "$work/hps.conf" ) or die;
print {$hc} "HPS_SYSTEM_BASE=$work/sys\nHPS_CONFIG_BASE=$work/config\n";
close $hc;
for my $t (qw(hps-bmc hps-node hps-storage hps-workload hps-maintenance hps-tenant-admin hps-bootstrap)) {
    open( my $s, '>', "$work/sys/bin/$t" ) or die;
    print {$s} "#!/bin/bash\necho \"tool=\${0##*/} args=\$*\"\n";
    close $s;
    chmod 0755, "$work/sys/bin/$t";
}
open( my $lg, '>', "$work/bin/logger" ) or die;
print {$lg} "#!/bin/bash\nexit 0\n";
close $lg;
chmod 0755, "$work/bin/logger";
open( my $df, '>', "$work/w.json" ) or die;
print {$df} '{"name": "batch-7", "project": "demo", "vms": []}' . "\n";
close $df;

# run(ENV, STDIN-TEXT, CMD...): ( status, stdout, stderr ); no shell
sub run {
    my ( $env, $stdin, @cmd ) = @_;
    my $tmp = tempdir( CLEANUP => 1 );
    if ( defined $stdin ) { open( my $si, '>', "$tmp/in" ) or die; print {$si} $stdin; close $si }
    my $pid = fork();
    die "fork: $!" unless defined $pid;
    if ( !$pid ) {
        @ENV{ keys %{$env} } = values %{$env};
        open( STDIN, '<', defined $stdin ? "$tmp/in" : '/dev/null' ) or exit 126;
        open( STDOUT, '>', "$tmp/out" ) or exit 126;
        open( STDERR, '>', "$tmp/err" ) or exit 126;
        exec { $cmd[0] } @cmd or exit 127;
    }
    waitpid( $pid, 0 );
    return ( $? >> 8, slurp("$tmp/out"), slurp("$tmp/err") );
}

sub run_gate {
    my ( $tool, $stdin, @args ) = @_;
    my ( $rc, $out, $err ) = run( { HPS_BASE => $work, PATH => "$work/bin:$ENV{PATH}" }, $stdin, "$root/ips-admin/$tool", @args );
    return ( $rc, $out . $err );
}

# calls_of(CMD...): the calls the helper made to the client, [ [ARGV...], ... ], in order, and what it printed
sub calls_of {
    my (@cmd) = @_;
    unlink "$work/log/argv.jsonl", "$work/log/count";
    my ( $rc, $out, $err ) = run( { HPS_MENU_MANAGE_OP => $fake, HPS_MENU_PICK_OP => $fake, FAKE_OP_LOG => "$work/log" }, undef, @cmd );
    my @calls = map { decode_json($_) } grep { length } split /\n/, slurp("$work/log/argv.jsonl");
    return ( $rc, $out, $err, @calls );
}

# the sample a field value stands for; a field with an option brings the option with it (as ccfe writes it)
my %SAMPLE = (
    HOST => 'sch-001', NAME => 'ci', TENANT => 'acme', WORKLOAD => 'web-1', POOL => 'c1', DISK => 'ata-SSD_B',
    AFTER => ' --force-after 300', ANY => ' --any-reason', NODES => ' --include-nodes', MIGRATE => ' --migrate',
    REASON => ' --reason dl360-move', SCOPE => ' --scope sch-001,sch-002', UNTIL => ' --until 2026-12-14T20:00Z', ID => ' --id 20261214-001',
    VM => ' --vm web-1-app', FORCE => ' --force', FORGET => ' --forget', REPLACE => ' --replace', WIPE => ' --wipe',
    FILE => "$work/w.json",
);
my %TENANT_SET = (
    MEM => ' --mem-mib 4096', VCPUS => ' --vcpus 2', DISK => ' --disk-gib 40', WORKLOADS => ' --workloads 3', NETS => ' --nets mgmt,prov',
    SEGMENTS => ' --segments 1', HOSTS => ' --hosts tch-001', DISKHOSTS => ' --disk-hosts sch-001,sch-002', SINGLE => '', LABELS => ' --labels gpu,rack=7',
);

# form => [ the command line, asks first, open while frozen, the first line of output names (helper forms), sample overrides ]
my @FORMS = (
    [ 'manage-power-status',        'hps-menu-op hps-bmc status sch-001',                                     0, 1 ],
    [ 'manage-power-on',            'hps-menu-op --timeout 300 hps-bmc on sch-001',                           1, 0 ],
    [ 'manage-power-off',           'hps-menu-manage hps-node power-off sch-001 --force-after 300',           1, 0, qr/\APowering off sch-001 cleanly/ ],
    [ 'manage-power-forceoff',      'hps-menu-manage hps-bmc force-off sch-001',                              1, 0, qr/\AForcing sch-001 off through its BMC/ ],
    [ 'manage-hostvm-list',         'hps-menu-op hps-bootstrap host-vm-list sch-001',                         0, 1 ],
    [ 'manage-hostvm-start-check',  'hps-menu-op --timeout 300 hps-bootstrap host-vm-start sch-001 vm-1',     0, 1, undef, { NAME => 'vm-1' } ],
    [ 'manage-hostvm-start',        'hps-menu-op --timeout 300 hps-bootstrap host-vm-start sch-001 vm-1 --apply', 1, 0, undef, { NAME => 'vm-1' } ],
    [ 'manage-hostvm-stop-check',   'hps-menu-op --timeout 300 hps-bootstrap host-vm-stop sch-001 vm-1',      0, 1, undef, { NAME => 'vm-1' } ],
    [ 'manage-hostvm-stop',         'hps-menu-manage hps-bootstrap host-vm-stop sch-001 vm-1 --apply',        1, 0, qr/\AStopping the host VM vm-1 on sch-001/, { NAME => 'vm-1' } ],
    [ 'manage-hostvm-resume-check', 'hps-menu-op --timeout 300 hps-bootstrap host-vm-resume sch-001 vm-1 --any-reason', 0, 1, undef, { NAME => 'vm-1' } ],
    [ 'manage-hostvm-resume',       'hps-menu-op --timeout 300 hps-bootstrap host-vm-resume sch-001 vm-1 --any-reason --apply', 1, 0, undef, { NAME => 'vm-1' } ],
    [ 'manage-drain-check',         'hps-menu-op --timeout 900 hps-workload drain sch-001 --include-nodes --migrate --dry-run', 0, 0 ],
    [ 'manage-drain',               'hps-menu-manage hps-workload drain sch-001 --include-nodes --migrate',   1, 0, qr/\ADraining sch-001\./ ],
    [ 'manage-undrain-check',       'hps-menu-op --timeout 900 hps-workload undrain sch-001 --dry-run',       0, 0 ],
    [ 'manage-undrain',             'hps-menu-op --timeout 900 hps-workload undrain sch-001',                 1, 0 ],
    [ 'manage-maint-open',          'hps-menu-op hps-maintenance open --reason dl360-move --scope sch-001,sch-002 --until 2026-12-14T20:00Z', 1, 0 ],
    [ 'manage-maint-close',         'hps-menu-manage hps-maintenance close --id 20261214-001',                1, 0, qr/\AClosing the maintenance window 20261214-001\./ ],
    [ 'manage-wl-start-check',      'hps-menu-op --timeout 900 hps-workload start web-1 --vm web-1-app --dry-run', 0, 0 ],
    [ 'manage-wl-start',            'hps-menu-op --timeout 900 hps-workload start web-1 --vm web-1-app',      1, 0 ],
    [ 'manage-wl-stop-check',       'hps-menu-op --timeout 900 hps-workload stop web-1 --vm web-1-app --force --dry-run', 0, 0 ],
    [ 'manage-wl-stop',             'hps-menu-manage hps-workload stop web-1 --vm web-1-app --force',         1, 0, qr/\AForcing off workload web-1:/ ],
    [ 'manage-wl-restart-check',    'hps-menu-op --timeout 900 hps-workload restart web-1 --force --dry-run', 0, 0 ],
    [ 'manage-wl-restart',          'hps-menu-manage hps-workload restart web-1 --force',                     1, 0, qr/\ARestarting workload web-1 by force/ ],
    [ 'manage-wl-create-check',     'hps-menu-op --timeout 900 hps-workload create web-1 --dry-run',          0, 0 ],
    [ 'manage-wl-create',           'hps-menu-op --timeout 900 hps-workload create web-1',                    1, 0 ],
    [ 'manage-wl-destroy-check',    'hps-menu-op --timeout 900 hps-workload destroy web-1 --forget --dry-run', 0, 0 ],
    [ 'manage-wl-destroy',          'hps-menu-manage hps-workload destroy web-1 --forget',                    1, 0, qr/\ADestroying workload web-1\./ ],
    [ 'manage-wl-define-check',     "hps-menu-manage define batch-7 $work/w.json --replace --dry-run",        0, 0, qr/\AChecking the definition of workload batch-7/, { NAME => 'batch-7' } ],
    [ 'manage-wl-define',           "hps-menu-manage define batch-7 $work/w.json --replace",                  1, 0, qr/\ADefining workload batch-7 from /, { NAME => 'batch-7' } ],
    [ 'manage-st-volumes',          'hps-menu-op hps-storage sch-001 zvol-list',                              0, 1 ],
    [ 'manage-st-up-check',         'hps-menu-op --timeout 300 hps-storage sch-001 up --dry-run',             0, 0 ],
    [ 'manage-st-up',               'hps-menu-op --timeout 300 hps-storage sch-001 up',                       1, 0 ],
    [ 'manage-st-down-check',       'hps-menu-op --timeout 300 hps-storage sch-001 down --dry-run',           0, 0 ],
    [ 'manage-st-down',             'hps-menu-manage hps-storage sch-001 down',                               1, 0, qr/\ATaking the storage of sch-001 down\./ ],
    [ 'manage-st-legout-check',     'hps-menu-op --timeout 300 hps-storage sch-001 pool-detach c1 ata-SSD_B --dry-run', 0, 0 ],
    [ 'manage-st-legout',           'hps-menu-manage hps-storage sch-001 pool-detach c1 ata-SSD_B',           1, 0, qr/\ATaking disk ata-SSD_B out of pool c1 on sch-001\./ ],
    [ 'manage-st-legback-check',    'hps-menu-op --timeout 300 hps-storage sch-001 pool-attach c1 ata-SSD_B --wipe --dry-run', 0, 0 ],
    [ 'manage-st-legback',          'hps-menu-manage hps-storage sch-001 pool-attach c1 ata-SSD_B --wipe',    1, 0, qr/\AWiping disk ata-SSD_B before it is attached to pool c1 on sch-001\./ ],
    [ 'manage-tenant-show',         'hps-menu-op hps-tenant-admin show acme',                                 0, 0 ],
    [ 'manage-tenant-set',
      'hps-menu-manage tenant-set acme --mem-mib 4096 --vcpus 2 --disk-gib 40 --workloads 3 --nets mgmt,prov --segments 1 --hosts tch-001 --disk-hosts sch-001,sch-002 --labels gpu,rack=7',
      1, 0, qr/\ASetting the allocation of tenant acme\./, \%TENANT_SET ],
    [ 'manage-tenant-unset',        'hps-menu-manage hps-tenant-admin unset acme',                            1, 0, qr/\ARemoving the allocation of tenant acme\./ ],
    [ 'manage-tenant-logins',       'hps-menu-op hps-tenant-admin login-list acme',                           0, 0 ],
    [ 'manage-tenant-revoke',       'hps-menu-manage hps-tenant-admin login-revoke acme ci',                  1, 0, qr/\ARevoking login ci of tenant acme\./ ],
    [ 'manage-tenant-issue',        'hps-menu-manage login-issue acme ci',                                    1, 0, qr/\AIssuing login ci for tenant acme\./ ],
);

# the forms on disk are exactly the forms of the table
{
    opendir( my $dh, $tree ) or die;
    my @on_disk = sort map { /\A(manage-.*)\.form\z/ ? $1 : () } readdir $dh;
    closedir $dh;
    is_deeply( \@on_disk, [ sort map { $_->[0] } @FORMS ], 'the management forms on disk are the forms of this test (' . scalar(@on_disk) . ')' );
}

my %DESTRUCTIVE = map { $_ => 1 } qw(manage-power-off manage-power-forceoff manage-hostvm-stop manage-drain manage-maint-close manage-wl-stop
    manage-wl-restart manage-wl-destroy manage-st-down manage-st-legout manage-tenant-unset manage-tenant-revoke manage-tenant-set manage-wl-define manage-tenant-issue);

for my $f (@FORMS) {
    my ( $name, $expect, $confirm, $frozen_open, $lead, $over ) = @{$f};
    my $text = slurp("$tree/$name.form");
    my ( $opts, $cmd ) = $text =~ /^action \{ run\(argv([^)]*)\):(.*) \}$/m ? ( $1, $2 ) : ( undef, undef );
    ok( defined $cmd, "$name: it has one run(argv) action" ) or next;

    # the fields of the form are the placeholders of its action, each once
    my @ids = $text =~ /^\s+id\s+=\s+(\w+)$/mg;
    my @used = $cmd =~ /%\{(\w+)\}/g;
    is_deeply( [ sort @ids ], [ sort @used ], "$name: every field is in the command and every placeholder is a field" );

    my %s = ( %SAMPLE, %{ $over // {} } );
    ( my $built = $cmd ) =~ s/%\{(\w+)\}/exists $s{$1} ? $s{$1} : die "no sample for $1 in $name"/ge;
    is( $built, $expect, "$name: the command line" );

    # it asks first when it writes, a check and a read do not; none but the login form is logged without cause
    if ($confirm) { like( $opts, qr/\A,confirm(?:,log)?\z/, "$name: it asks first" ) }
    else          { is( $opts, q{}, "$name: it does not ask (it changes nothing)" ) }
    if ( $name eq 'manage-tenant-issue' ) { unlike( $opts, qr/log/, "$name: the command log is not asked for (the output is a confidential login)" ) }
    elsif ($confirm) { like( $opts, qr/,log\z/, "$name: the command is logged" ) }

    # no field of a form is hidden: no secret is typed into any of them
    unlike( $text, qr/^\s+hidden\s+=\s+YES/mi, "$name: no hidden field" );

    # 80 columns: a label and its field fit, every line of the top text fits
    for my $block ( $text =~ /^field \{(.*?)^\}/msg ) {
        my ($label) = $block =~ /^\s+label\s+=\s+(.*)$/m;
        my ($len)   = $block =~ /^\s+len\s+=\s+(\d+)$/m;
        cmp_ok( length($label) + ( $len // 3 ), '<=', 76, "$name: the field '$label' fits 80 columns" );
    }
    # ccfe shows three lines of a form's top and cuts each at the width of the window
    my @top = split /\n/, ( $text =~ /^top \{\n(.*?)^\}/ms )[0] // q{};
    cmp_ok( scalar @top, '<=', 3, "$name: the text above the fields is at most three lines" );
    cmp_ok( ( sort { $b <=> $a } map { length } @top )[0], '<=', 80, "$name: and no line is wider than 80 columns" );

    # the calls the command makes
    my @words = split ' ', $built;
    my $prog  = shift @words;
    my @calls;
    my $stdin;
    if ( $prog eq 'hps-menu-op' ) {
        @calls = ( [@words] );
    }
    else {
        my ( $rc, $out, $err, @c ) = calls_of( "$bin/hps-menu-manage", @words );
        is( $rc, 0, "$name: the helper runs" ) or diag "$out$err";
        ok( scalar @c, "$name: it called the product" );
        @calls = @c;
        my ($first) = split /\n/, $out;
        like( $first, $lead, "$name: the first line of the output names the target" ) if $lead;
        $stdin = slurp("$work/log/stdin.1") if -e "$work/log/stdin.1";
        unlink glob("$work/log/stdin.*");
    }
    for my $call (@calls) {
        my @a = @{$call};
        splice( @a, 0, 2 ) if @a && $a[0] eq '--timeout';
        my $input = 0;
        if ( @a && $a[0] eq '--input' ) { shift @a; $input = 1 }
        my ( $tool, @args ) = @a;
        my ( $grc, $gout ) = run_gate( $tool, ( $input ? $stdin // "{}\n" : undef ), @args );
        is( $grc, 0, "$name: the gate admits: $tool @args" ) or diag $gout;
        like( $gout, qr/\Atool=\S+ args=/, "$name:   and the tool runs" );
        my $fz = "$work/config/FREEZE";
        open( my $z, '>', $fz ) or die;
        close $z;
        ( $grc, $gout ) = run_gate( $tool, ( $input ? "{}\n" : undef ), @args );
        if ($frozen_open) {
            is( $grc, 0, "$name: while frozen the read stays open" ) or diag $gout;
        }
        else {
            is( $grc, 2, "$name: while frozen the gate refuses it" );
            like( $gout, qr/\Aips-admin: refused: the state is frozen/, "$name:   with the gate's own message" );
            unlike( $gout, qr/\Atool=/, "$name:   and the tool does not run" );
        }
        unlink $fz;
    }
}

# the destructive forms all ask first and are held to a first line that names the target
for my $f (@FORMS) {
    next unless $DESTRUCTIVE{ $f->[0] };
    ok( $f->[2], "$f->[0]: a destructive form asks first" );
    ok( $f->[4] || $f->[0] eq 'manage-power-off', "$f->[0]: and its first line of output names the target" );
}

# the helper's cases that the forms' samples do not reach
my @CASES = (
    [ 'stop, clean',          [qw(hps-workload stop web-1)],                            qr/\AStopping workload web-1: its machines are shut down cleanly\./ ],
    [ 'restart, clean',       [qw(hps-workload restart web-1)],                         qr/\ARestarting workload web-1: / ],
    [ 'destroy, keep',        [qw(hps-workload destroy web-1)],                         qr/\ADestroying workload web-1\. Its machines and their disks are destroyed/ ],
    [ 'close, the open one',  [qw(hps-maintenance close)],                              qr/\AClosing the open maintenance window\./ ],
    [ 'leg back, no wipe',    [qw(hps-storage sch-001 pool-attach c1 ata-SSD_B)],       undef ],
    [ 'drain, no migrate',    [qw(hps-workload drain sch-001 --no-migrate)],            qr/\ADraining sch-001\./ ],
    [ 'host VM start, apply', [qw(hps-bootstrap host-vm-start sch-001 vm-1 --apply)],   undef ],
    [ 'power-off, restart',   [qw(hps-node power-off sch-001 --restart)],               qr/\ARestarting sch-001 cleanly: its machines are stopped/ ],
    [ 'power-off, restart, force-after', [qw(hps-node power-off sch-001 --restart --force-after 300)], qr/\ARestarting sch-001 cleanly/ ],
);
for my $c (@CASES) {
    my ( $name, $argv, $lead ) = @{$c};
    my ( $rc, $out, $err, @calls ) = calls_of( "$bin/hps-menu-manage", @{$argv} );
    is( $rc, 0, "helper, $name: it runs" ) or diag "$out$err";
    like( ( split /\n/, $out )[0], $lead, "helper, $name: the first line" ) if $lead;
    unlike( $out, qr/\AFake/, "helper, $name: ok" ) unless $lead;
    my @a = @{ $calls[0] };
    splice( @a, 0, 2 ) if $a[0] eq '--timeout';
    my ( $tool, @args ) = @a;
    my ( $grc, $gout ) = run_gate( $tool, undef, @args );
    is( $grc, 0, "helper, $name: the gate admits $tool @args" ) or diag $gout;
}
{
    # a dry run has no first line of its own: the product's output names the target
    my ( $rc, $out ) = calls_of( "$bin/hps-menu-manage", qw(hps-workload destroy web-1 --dry-run) );
    like( $out, qr/\Afake-op: /, 'a dry run prints no lead line' );
}

# the allocation: each comma list becomes a repeated option, the single copy flag passes, and the gate admits the call
{
    my ( $rc, $out, $err, @c ) = calls_of( "$bin/hps-menu-manage", split ' ', 'tenant-set acme --mem-mib 4096 --vcpus 2 --disk-gib 40 --workloads 3 --nets mgmt,prov --segments 1 --hosts tch-001 --disk-hosts sch-001,sch-002 --labels gpu,rack=7' );
    is( $rc, 0, 'tenant-set: runs' ) or diag "$out$err";
    is_deeply(
        $c[0],
        [ qw(hps-tenant-admin set acme --mem-mib 4096 --vcpus 2 --disk-gib 40 --workloads 3 --segments 1 --net mgmt --net prov --host tch-001 --disk-host sch-001 --disk-host sch-002 --label gpu --label rack=7) ],
        'tenant-set: the networks, hosts, disk hosts and labels are repeated options'
    );
    my ( $grc, $gout ) = run_gate( @{ $c[0] }[ 0, ], undef, @{ $c[0] }[ 1 .. $#{ $c[0] } ] );
    is( $grc, 0, 'tenant-set: the gate admits the set verb with its repeated options' ) or diag $gout;
    ( $rc, $out, $err, @c ) = calls_of( "$bin/hps-menu-manage", qw(tenant-set acme --mem-mib 1024 --vcpus 1 --disk-gib 10 --workloads 1 --nets mgmt --single-copy) );
    is_deeply( $c[0], [qw(hps-tenant-admin set acme --mem-mib 1024 --vcpus 1 --disk-gib 10 --workloads 1 --net mgmt --single-copy)], 'tenant-set: single copy' );
    for my $bad ( [qw(tenant-set acme --mem-mib lots --vcpus 1 --disk-gib 1 --workloads 1 --nets a)], [qw(tenant-set acme --mem-mib 1 --vcpus 1 --disk-gib 1 --workloads 1)],
        [ 'tenant-set', 'acme', qw(--mem-mib 1 --vcpus 1 --disk-gib 1 --workloads 1 --nets), 'a;b' ], [qw(tenant-set Acme --mem-mib 1)] ) {
        ( $rc, $out, $err ) = calls_of( "$bin/hps-menu-manage", @{$bad} );
        is( $rc, 2, "tenant-set: refused before any call: @{$bad}[ 0 .. 2 ]" );
    }
}

# the gate refuses what the forms must never send
{
    my ( $grc, $gout ) = run_gate( 'hps-bmc', undef, 'off', 'sch-001' );
    is( $grc, 2, 'the gate refuses hps-bmc off (closed to the operator role by design)' );
    ( $grc, $gout ) = run_gate( 'hps-bmc', undef, 'reset', 'sch-001' );
    is( $grc, 2, 'and hps-bmc reset' );
    ( $grc, $gout ) = run_gate( 'hps-node', undef, 'power-off', 'sch-001', '--restart' );
    is( $grc, 0, 'the gate admits hps-node power-off --restart (a plain option, as --force-after)' ) or diag $gout;
    ( $grc, $gout ) = run_gate( 'hps-node', undef, 'power-off', 'sch-001', '--restart;reboot' );
    is( $grc, 2, 'and still refuses an option that is not a plain token' );
    ( $grc, $gout ) = run_gate( 'hps-tenant-admin', undef, 'login-issue', 'acme', 'ci' );
    is( $grc, 2, 'and hps-tenant-admin login-issue (a login is issued with hps-tenant-login-issue)' );
    ( $grc, $gout ) = run_gate( 'hps-workload', undef, 'destroy', 'web 1' );
    is( $grc, 2, 'and a workload name that is not a plain token' );
}

# the pick-lists the forms use are read by verbs the gate admits
for my $c ( [qw(hps-tenant-admin list --json)], [qw(hps-tenant-admin login-list --json)], [qw(hps-tenant-admin login-list acme --json)], [qw(hps-workload list --defined --json)],
    [qw(hps-onboard reservations --json)] ) {
    my ( $tool, @args ) = @{$c};
    open( my $s, '>', "$work/sys/bin/hps-onboard" ) or die;
    print {$s} "#!/bin/bash\necho \"tool=\${0##*/} args=\$*\"\n";
    close $s;
    chmod 0755, "$work/sys/bin/hps-onboard";
    my ( $grc, $gout ) = run_gate( $tool, undef, @args );
    is( $grc, 0, "the gate admits (a pick-list): @{$c}" ) or diag $gout;
}

done_testing();
