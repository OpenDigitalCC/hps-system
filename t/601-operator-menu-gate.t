#!/usr/bin/env perl
# Every operator verb the operator menu calls (operator-menu/README.md) is admitted by the ips-admin gate, and only
# the reading verbs are used by the Manage and status branch. The commands are read from the menu and form files
# and from the pick-list and settings helpers, each is run through the real gate (ips-admin/<tool>) with a stub
# in place of the tool, so the call that passes here is the call the menu makes.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Find;
use FindBin qw($Bin);

my $root = "$Bin/..";
my $tree = "$root/operator-menu/hps";

# The sample a field value stands for. A field with an option brings the option with it.
my %SAMPLE = (
    HOST     => 'sch-001',
    TARGET   => 'all',
    WORKLOAD => 'web-1',
    ISSUE    => '20261215-001',
    LINES    => ' --lines 50',
    SINCE    => ' --since 30m',
    GREP     => ' --grep word',
    MINLEVEL => ' --min-level warning',
    MAC      => '52:54:00:aa:00:09',
    TYPE     => ' --type TCH',
    PROFILE  => ' --profile STARTER',
    OS       => ' --os x86_64:nixos:26.05',
    PIN      => ' --pin pin-20261201',
);

# The forms that change the registry (Hosts: forget, adopt, ignore, stop ignoring; each has a check form that is a dry
# run). They ask first (confirm) and each is held to one exact verb here; every other file of the menu may call a
# reading verb only. The role form calls the helper hps-menu-hosts, which t/602-operator-menu-adopt-gate.t runs.
my %WRITE_FORMS = (
    'hps/hps.d/host-forget.form'          => qr/\Aforget \S+\z/,
    'hps/hps.d/host-forget-check.form'    => qr/\Aforget \S+ --dry-run\z/,
    'hps/hps.d/host-adopt-check.form'     => qr/\Aadopt \S+ --dry-run\z/,
    'hps/hps.d/host-ignore.form'          => qr/\Aignore \S+\z/,
    'hps/hps.d/host-ignore-check.form'    => qr/\Aignore \S+ --dry-run\z/,
    'hps/hps.d/host-unignore.form'        => qr/\Aunignore \S+\z/,
    'hps/hps.d/host-unignore-check.form'  => qr/\Aunignore \S+ --dry-run\z/,
);

sub slurp {
    my ($f) = @_;
    open( my $fh, '<', $f ) or die "$f: $!";
    local $/;
    return scalar <$fh>;
}

my @found;    # [ file, text ]
find(
    {   no_chdir => 1,
        wanted   => sub {
            return unless -f && /\.(?:item|form)\z/;

            # the management forms (hps.d/manage-*.form) write: t/603-operator-menu-manage-gate.t holds each to one verb
            return if m{/hps\.d/manage-};
            open( my $fh, '<', $_ ) or die "$_: $!";
            while ( my $l = <$fh> ) {
                next unless $l =~ /run\(argv[^)]*\):hps-menu-op (.*?)(?: \})?\s*$/;
                push @found, [ $File::Find::name, $1 ];
            }
            close $fh;
        },
    },
    $tree
);
cmp_ok( scalar @found, '>=', 25, 'the commands of the menu are found (the scan is not vacuous)' );

# run_gate(TOOL, ARGS...): (status, output)
my $work = tempdir( CLEANUP => 1 );
mkdir "$work/sys";
mkdir "$work/sys/bin";
mkdir "$work/bin";
mkdir "$work/config";
open( my $hc, '>', "$work/hps.conf" ) or die;
print {$hc} "HPS_SYSTEM_BASE=$work/sys\nHPS_CONFIG_BASE=$work/config\n";
close $hc;
for my $t (qw(hps-onboard hps-cluster-config hps-node hps-storage hps-workload hps-ips-check hps-log hps-issues hps-state hps-key-servers hps-maintenance hps-pins hps-starter hps-tenant-admin)) {
    open( my $s, '>', "$work/sys/bin/$t" ) or die;
    print {$s} "#!/bin/bash\necho \"tool=\${0##*/} args=\$*\"\n";
    close $s;
    chmod 0755, "$work/sys/bin/$t";
}
open( my $lg, '>', "$work/bin/logger" ) or die;
print {$lg} "#!/bin/bash\nexit 0\n";
close $lg;
chmod 0755, "$work/bin/logger";

sub run_gate {
    my ( $tool, @args ) = @_;
    my $pid = open( my $out, '-|' );
    die "fork: $!" unless defined $pid;
    if ( !$pid ) {
        $ENV{HPS_BASE} = $work;
        $ENV{PATH}     = "$work/bin:$ENV{PATH}";
        delete $ENV{HPS_SYSTEM_BASE};
        open( STDERR, '>&', \*STDOUT ) or exit 126;
        open( STDIN, '<', '/dev/null' ) or exit 126;
        exec { "$root/ips-admin/$tool" } "$root/ips-admin/$tool", @args or exit 127;
    }
    local $/;
    my $text = <$out>;
    close $out;
    return ( $? >> 8, $text // q{} );
}

# What the Manage and status branch may call: a table of the reading verbs.
my %READS = (
    'hps-ips-check'   => qr/\A\z/,
    'hps-log'         => qr/\A(?:attention|events|audit|ips|host \S+)\b/,
    'hps-issues'      => qr/\A(?:list(?: --all)?|show \S+)\z/,
    'hps-workload'    => qr/\A(?:capacity|volumes|list|status \S+|report \S+|console \S+(?: --lines \d+)?)\z/,
    'hps-state'       => qr/\Astatus\z/,
    'hps-key-servers' => qr/\Alist\z/,
    'hps-maintenance' => qr/\Ashow\z/,
    'hps-tenant-admin' => qr/\A(?:list|login-list)\z/,
    'hps-onboard'     => qr/\A(?:list(?: --all)?|show \S+|reservations)\z/,
    'hps-node'        => qr/\A(?:resources|disks|net-status) \S+\z/,
    'hps-storage'     => qr/\A\S+ status\z/,
);

my %seen;
for my $f (@found) {
    my ( $file, $text ) = @{$f};
    ( my $short = $file ) =~ s{.*/operator-menu/}{};
    $text =~ s/--timeout \d+ //;
    $text =~ s/%\{(\w+)\}/$SAMPLE{$1} \/\/ die "no sample for $1 in $short"/ge;
    my ( $tool, @args ) = split ' ', $text;
    my $rest = join q{ }, @args;
    if ( my $w = $WRITE_FORMS{$short} ) {
        is( $tool, 'hps-onboard', "$short: the one tool of this form" );
        like( $rest, $w, "$short: '$tool $rest' is the one verb of this form" );
        like( slurp("$tree/../$short"), qr/^action \{ run\(argv,confirm,log\):/m, "$short: it asks before it writes" )
            if $short !~ /check/;
    }
    else {
        ok( $READS{$tool}, "$short: $tool is a reading tool" ) or next;
        like( $rest, $READS{$tool}, "$short: '$tool $rest' is a reading verb" );
    }
    next if $seen{"$tool $rest"}++;
    my ( $rc, $out ) = run_gate( $tool, @args );
    is( $rc, 0, "the gate admits: $tool $rest" ) or diag $out;
    like( $out, qr/\Atool=\S+ args=\Q$rest\E\n?\z/, '  and the tool gets the arguments as given' );
}

# a control: the gate does refuse what it does not open, so the passes above mean something
{
    my ( $rc, $out ) = run_gate( 'hps-log', 'tail' );
    is( $rc, 2, 'the gate refuses a verb that is not open (hps-log tail)' );
    ( $rc, $out ) = run_gate( 'hps-onboard', 'show', 'a b' );
    is( $rc, 2, 'and an argument that is not a plain token' );
}

# the pick-lists and the settings helper call these (hps-menu-pick, hps-menu-settings)
my @helpers = (
    [ 'hps-onboard',     'reservations', '--json' ],
    [ 'hps-workload',    'list',         '--json' ],
    [ 'hps-issues',      'list',         '--json' ],
    [ 'hps-cluster-config', 'export' ],
    [ 'hps-onboard',     'list',         '--json' ],    # the held machines of the role form
    [ 'hps-pins',        'list',         '--json' ],
    [ 'hps-starter',     'list',         '--json' ],
    [ 'hps-onboard',     'offered',      '--json' ],              # the offered machines (adopt, ignore)
    [ 'hps-onboard',     'offered',      '--ignored', '--json' ],
    [ 'hps-onboard',     'roles',        '52:54:00:aa:00:09', '--json' ],
);
for my $c (@helpers) {
    my ( $rc, $out ) = run_gate( @{$c} );
    is( $rc, 0, 'the gate admits (a helper): ' . join( q{ }, @{$c} ) ) or diag $out;
}
{
    # the apply verb takes its text as input, and a dry run flag
    my ( $rc, $out ) = run_gate('hps-cluster-config-apply');
    is( $rc, 0, 'the gate admits hps-cluster-config-apply' ) or diag $out;
    ( $rc, $out ) = run_gate( 'hps-cluster-config-apply', '--dry-run' );
    is( $rc, 0, 'and hps-cluster-config-apply --dry-run' ) or diag $out;
    like( $out, qr/args=apply - --dry-run/, '  which reaches hps-cluster-config as apply - --dry-run' );
}

# the pick-list helper names the same verbs
open( my $ph, '<', "$root/operator-menu/bin/hps-menu-pick" ) or die;
my $pick = do { local $/; <$ph> };
close $ph;
for my $c (@helpers[ 0 .. 2 ]) {
    like( $pick, qr/\Qqw(@{[ join q{ }, @{$c} ]})\E/, "hps-menu-pick calls: @{$c}" );
}

done_testing();
