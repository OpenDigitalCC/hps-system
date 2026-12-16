#!/usr/bin/env perl
# The launch as the HPS Console uses it (docs/CLUSTER-LAUNCH.md, "From the Console"): the definition file written from a few decisions
# (hps-cluster-launch --define, HPS::ClusterLaunch::define_file) and read back by the launch's own parser; the launch started in the
# background (--detach) that survives its parent, is not started twice, and shows its progress (--status). A fake runner stands in for the
# product; no test waits for a real launch.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::ClusterLaunch;

my $root = "$Bin/..";
my $bin  = "$root/bin/hps-cluster-launch";
my $d    = tempdir( CLEANUP => 1 );
our @LOCKS;    # the lock files of the launches this test starts: whatever still runs at the end is stopped

END {
    for my $l (@LOCKS) {
        my $p = slurp($l) =~ /\A([0-9]+)/ ? $1 : next;
        kill 'TERM', $p if kill 0, $p;
    }
}

sub slurp { my ($f) = @_; open( my $fh, '<', $f ) or return q{}; local $/; my $t = <$fh>; return defined $t ? $t : q{} }

sub spit {
    my ( $f, $t ) = @_;
    open( my $fh, '>', $f ) or die "$f: $!";
    print {$fh} $t;
    close $fh;
    return;
}

# cli(\%env, ARGS): ( exit status, output with standard error ), the command run as a person's menu runs it
sub cli {
    my ( $env, @args ) = @_;
    my $pid = open( my $o, '-|' ) // die;
    if ( !$pid ) { @ENV{ keys %{$env} } = values %{$env}; open( STDERR, '>&', \*STDOUT ); exec { $bin } $bin, @args or exit 127 }
    my $text = do { local $/; <$o> };
    close $o;
    return ( $? >> 8, $text // q{} );
}

my %cluster = ( name => 'lab', dns_domain => 'lab.test', interface => 'eth1', service_address => '192.0.2.2', dhcp_range_size => 100, storage_network => '10.31.0.0/24' );
my @machines = (
    { mac => '02:00:00:00:01:01', class => 'compute' },
    { mac => '02:00:00:00:02:01', class => 'storage', name => 'bsl-001', address => '192.0.2.154' },
    { mac => '02:00:00:00:02:02', class => 'storage', name => 'bsl-002', address => '192.0.2.153' },
);

#--- the file the form writes is a file the launch accepts ------------------------------------------------------------------------------

{
    my $p = "$d/lab.conf";
    my $n = HPS::ClusterLaunch::define_file( $p, cluster => \%cluster, pool => 'tank', machines => \@machines );
    is( $n, 3, 'define_file: gives the number of machines' );
    is( sprintf( '%04o', ( stat $p )[2] & 07777 ), '0600', '  the file has mode 0600' );
    my ( $def, $err ) = HPS::ClusterLaunch::parse_file($p);
    is_deeply( $err, [], '  the launch\'s own parser finds no fault in it' ) or diag explain $err;
    is( $def->{cluster}{name}, 'lab', '  the name' );
    is( $def->{cluster}{service_address}, '192.0.2.2', '  the service address' );
    is( $def->{cluster}{storage_network}, '10.31.0.0/24', '  the storage network' );
    is( $def->{adopt}, 'listed', '  adopt = listed' );
    is_deeply( [ map { $_->{role} } @{ $def->{hosts} } ], [qw(tch sch-layer sch-layer)], '  the roles: compute-class is tch, storage-class is sch-layer' );
    is_deeply( [ map { $_->{address} // q{} } @{ $def->{hosts} } ], [ q{}, '192.0.2.154', '192.0.2.153' ], '  the addresses of the storage-class machines' );
    is_deeply( [ map { $_->{name} // q{} } @{ $def->{hosts} } ], [ q{}, 'bsl-001', 'bsl-002' ], '  and their names' );
    is( $def->{hosts}[1]{pool}, 'tank', '  a pool that is not the cluster name is written for each storage-class machine' );
    my $text = slurp($p);
    for my $k ( @HPS::ClusterLaunch::CLUSTER_KEYS, @HPS::ClusterLaunch::LAUNCH_KEYS ) {
        like( $text, qr/^(?:# )?\Q$k\E =/m, "  the key $k is in the file, set or as a commented default" );
    }
    unlike( $text, qr/^\s*(?:launch\.wait_audit_seconds|storage_count|start_services)\s*=/m, '  a key left to its default is a comment, not a value' );
    like( $text, qr/^# launch\.wait_audit_seconds = 900$/m, '  the default stands in the comment' );
    unlike( $text, qr/one storage-class machine alone/, '  two storage-class machines need no key server note' );

    # defining again keeps the old file
    my $first = slurp($p);
    HPS::ClusterLaunch::define_file( $p, cluster => { %cluster, name => 'lab' }, machines => [ $machines[0] ] );
    is( slurp("$p.previous"), $first, 'defining again keeps the old file as FILE.previous' );
    is( scalar @{ ( HPS::ClusterLaunch::parse_file($p) )[0]{hosts} }, 1, '  and writes the new one' );

    # a fault writes nothing
    my $before = slurp($p);
    ok( !eval { HPS::ClusterLaunch::define_file( $p, cluster => { %cluster, interface => 'bad iface' }, machines => [] ); 1 }, 'a value the parser refuses is refused' );
    like( $@, qr/interface/, '  naming the key' );
    is( slurp($p), $before, '  and the file is not touched' );
    ok( !eval { HPS::ClusterLaunch::define_file( $p, cluster => \%cluster, machines => [ { mac => 'nonsense', class => 'compute' } ] ); 1 }, 'a bad MAC is refused' );
    ok( !eval { HPS::ClusterLaunch::define_file( $p, cluster => \%cluster, machines => [ { mac => '02:00:00:00:01:01', class => 'boss' } ] ); 1 }, 'a class that is none of compute, storage and ignore is refused' );
    ok( !eval { HPS::ClusterLaunch::define_file( $p, cluster => { %cluster, bogus => 1 }, machines => [] ); 1 }, 'a key that is not a key of the cluster is refused' );
    ok( !eval { HPS::ClusterLaunch::define_file( $p, cluster => { %cluster, description => "two\nlines" }, machines => [] ); 1 }, 'a value with a line break is refused' );

    # one storage-class machine alone, a pool named as the cluster
    HPS::ClusterLaunch::define_file( "$d/one.conf", cluster => \%cluster, pool => 'lab', machines => [ $machines[1] ] );
    my $one = slurp("$d/one.conf");
    like( $one, qr/one storage-class machine alone needs launch\.key_server/, 'one storage-class machine: the file says it needs a key server' );
    like( $one, qr/^# host\.1\.pool = lab$/m, '  a pool named as the cluster stays a comment' );
    # the cluster alone
    HPS::ClusterLaunch::define_file( "$d/none.conf", cluster => \%cluster, machines => [] );
    my ( $nd, $ne ) = HPS::ClusterLaunch::parse_file("$d/none.conf");
    is_deeply( [ $ne, scalar @{ $nd->{hosts} } ], [ [], 0 ], 'the cluster alone, no machine, is a file the parser accepts' );
}

#--- the command ------------------------------------------------------------------------------------------------------------------------

{
    my $p = "$d/cli.conf";
    my @set = ( '--set', 'name=lab', '--set', 'interface=eth1', '--set', 'pool=tank' );
    my ( $rc, $out ) = cli( {}, '--define', $p, @set, '--machine', '02:00:00:00:02:01=storage,name=bsl-001,address=192.0.2.154', '--machine', '02:00:00:00:01:01=compute' );
    is( $rc, 0, '--define: exit 0' ) or diag $out;
    like( $out, qr/Wrote the definition file \Q$p\E \(mode 0600\) with 2 machine\(s\)/, '  it says what it wrote' );
    my ( $def, $err ) = HPS::ClusterLaunch::parse_file($p);
    is_deeply( $err, [], '  the launch reads the file' );
    is_deeply( [ map { $_->{mac} } @{ $def->{hosts} } ], [ '02:00:00:00:02:01', '02:00:00:00:01:01' ], '  the machines in the order given' );
    my $text = slurp($p);
    ( $rc, $out ) = cli( {}, '--define', $p, '--set', 'name=other', '--set', 'interface=eth1' );
    is( $rc, 3, '--define on a file that exists: refused, exit 3' );
    like( $out, qr/--replace writes it anew and keeps the old one/, '  it says how to go on' );
    is( slurp($p), $text, '  and the file is not touched' );
    ( $rc, $out ) = cli( {}, '--define', $p, '--replace', '--set', 'name=other', '--set', 'interface=eth1' );
    is( $rc, 0, '--define --replace: exit 0' ) or diag $out;
    is( slurp("$p.previous"), $text, '  the old file is kept' );
    ( $rc, $out ) = cli( {}, '--define', "$d/bad.conf", '--set', 'name=lab', '--set', 'interface=eth1', '--set', 'bogus=1' );
    is( $rc, 2, '--define with a key that is none: exit 2' );
    ok( !-e "$d/bad.conf", '  nothing is written' );
    ( $rc, $out ) = cli( {}, '--define', "$d/bad.conf", '--machine', 'nonsense' );
    is( $rc, 2, '--define with a machine that is not MAC=CLASS: exit 2' );
    ( $rc, $out ) = cli( {}, '--define', "$d/bad.conf", "$d/cli.conf" );
    is( $rc, 2, '--define with a file to launch as well: exit 2' );
    ( $rc, $out ) = cli( {}, "$d/cli.conf", '--set', 'name=x' );
    is( $rc, 2, '--set without --define: exit 2' );
}

#--- the launch in the background ---------------------------------------------------------------------------------------------------------

{
    my $cfg = "$d/config";
    my $go  = "$d/go";
    spit( "$d/bg.conf", "name = bg\ninterface = eth1\nlaunch.move = no\n" );
    spit( "$d/runner", <<'EOS' );
#!/bin/bash
echo "$*" >> "$RUNNER_LOG"
case "$*" in
  "hps-menu-newcluster state --plain") echo unconfigured ;;
  "hps-pins list --json")
    i=0
    while [ ! -e "$GO" ] && [ "$i" -lt 300 ]; do sleep 0.1; i=$((i+1)); done
    echo '[{"pin":"p","profiles":["audit"]}]' ;;
  "hps-starter list --json") echo '[{"os":"nixos","version":"26.05"}]' ;;
  *) echo ok ;;
esac
EOS
    chmod 0755, "$d/runner";
    my %env = ( HPS_CLUSTER_LAUNCH_RUNNER => "$d/runner", RUNNER_LOG => "$d/runlog", GO => $go, HPS_CONFIG_BASE => $cfg,
        HPS_CLUSTER_LAUNCH_POLL_SECONDS => '0.2', HPS_CLUSTER_LAUNCH_NOTE_SECONDS => '100', HPS_CLUSTER_LAUNCH_VERB_TIMEOUT => '30', HPS_CLUSTER_LAUNCH_WAIT_SECONDS => '1' );
    my $lock = "$cfg/launch/bg.lock";
    $LOCKS[0] = $lock;
    my $holder = sub { my $t = slurp($lock); return $t =~ /\A([0-9]+)/ ? $1 : undef };

    my ( $rc, $out ) = cli( \%env, "$d/bg.conf", '--status' );
    is( $rc, 0, '--status before any launch: exit 0' );
    like( $out, qr/^  state     not started: no launch is recorded$/m, '  not started' );
    like( $out, qr/^   1 check       waiting$/m, '  every step waits' );
    ( $rc, $out ) = cli( \%env, "$d/bg.conf", '--detach', '--continue' );
    is( $rc, 3, '--detach --continue with nothing recorded: refused, exit 3, before anything is started' );
    ok( !-e "$cfg/launch/bg.log", '  no log is made' );

    ( $rc, $out ) = cli( \%env, "$d/bg.conf", '--detach' );
    is( $rc, 0, '--detach: exit 0 at once, while the launch waits' ) or diag $out;
    like( $out, qr/started in the background \(process [0-9]+\); its output is in \Q$cfg\E\/launch\/bg\.log/, '  it says where the output goes' );
    my $pid;
    for ( 1 .. 50 ) { $pid = $holder->(); last if $pid && -s "$cfg/launch/bg.log"; select undef, undef, undef, 0.1 }
    ok( $pid && kill( 0, $pid ), 'the launch is a process of its own that outlives the command' );
    my $sess = -r "/proc/$pid/stat" ? ( split ' ', slurp("/proc/$pid/stat") )[5] : undef;
    isnt( $sess, getpgrp(), '  in a session of its own' ) if defined $sess;
    ( $rc, $out ) = cli( \%env, "$d/bg.conf", '--status' );
    like( $out, qr/^  state     running \(process $pid\)$/m, '--status: running, with its process' );
    ( $rc, $out ) = cli( \%env, "$d/bg.conf", '--detach' );
    is( $rc, 3, 'a second --detach while it runs: refused, exit 3' );
    like( $out, qr/already running \(process $pid\)/, '  it says so' );
    ( $rc, $out ) = cli( \%env, "$d/bg.conf" );
    is( $rc, 3, 'a launch in the foreground while it runs is refused too' );
    like( $out, qr/already running/, '  with the same reason' );
    ( $rc, $out ) = cli( \%env, "$d/bg.conf", '--dry-run', '--to-step', '1' );
    is( $rc, 0, 'a dry run needs no lock and is not refused' );
    spit( $go, "go\n" );
    my $ended;
    for ( 1 .. 100 ) {
        ( $rc, $out ) = cli( \%env, "$d/bg.conf", '--status' );
        if ( $out !~ /^  state     running/m ) { $ended = 1; last }
        select undef, undef, undef, 0.2;
    }
    ok( $ended, 'the launch ends (the lock is gone with the process)' ) or diag $out;
    like( $out, qr/^  state     ended: (?:finished|stopped at step [0-9]+ \w+)$/m, '--status: ended, and says how' );
    like( $out, qr/^   1 check       ok /m, '  the step table has the first step ok' );
    like( $out, qr/^The log, the last lines$/m, '  and shows the log' );
    my $log = slurp("$cfg/launch/bg.log");
    like( $log, qr/\A=== launch started \d{4}-\d\d-\d\dT[0-9:]+Z ===\nstep 1 check \.\.\. ok /, 'the log: a header, then the step lines the launch prints' );
    my $first = $log;
    ( $rc, $out ) = cli( \%env, "$d/bg.conf", '--detach' );
    is( $rc, 0, 'a launch that ended can be started again (it resumes)' ) or diag $out;
    for ( 1 .. 100 ) { last unless defined $holder->() && kill( 0, $holder->() ); select undef, undef, undef, 0.1 }
    for ( 1 .. 100 ) { ( $rc, $out ) = cli( \%env, "$d/bg.conf", '--status' ); last if $out !~ /^  state     running/m; select undef, undef, undef, 0.2 }
    like( slurp("$cfg/launch/bg.log"), qr/\Q$first\E=== launch started .*\n/s, '  the log is appended to, not replaced' );
    ( $rc, $out ) = cli( \%env, "$d/bg.conf", '--detach', '--restart' );
    is( $rc, 0, '--detach --restart starts it anew' ) or diag $out;
    for ( 1 .. 100 ) { ( $rc, $out ) = cli( \%env, "$d/bg.conf", '--status' ); last if $out !~ /^  state     running/m; select undef, undef, undef, 0.2 }
    like( slurp("$cfg/launch/bg.log"), qr/\A=== launch restarted /, '  and the log begins again with the word restarted' );
    spit( "$d/bg.conf", "name = bg\ninterface = eth1\nlaunch.move = no\n# changed\n" );
    ( $rc, $out ) = cli( \%env, "$d/bg.conf", '--status' );
    like( $out, qr/The file has changed since the launch that is recorded: Launch refuses it\. Restart discards the record/, '--status says when the file changed since the record' );
    ( $rc, $out ) = cli( \%env, "$d/bg.conf", '--detach' );
    is( $rc, 3, 'a changed file is refused before anything is started' );
    like( $out, qr/the file has changed since the launch that is recorded/, '  with the launch\'s own words' );
    spit( "$d/faulty.conf", "name = f\ninterface = eth1\nbogus = 1\n" );
    ( $rc, $out ) = cli( \%env, "$d/faulty.conf", '--detach' );
    is( $rc, 2, '--detach on a file with faults: exit 2, not started' );
    like( $out, qr/'bogus' is not a key/, '  it names the fault' );
    ( $rc, $out ) = cli( \%env, "$d/bg.conf", '--detach', '--check' );
    is( $rc, 2, '--detach with --check: usage' );
    ( $rc, $out ) = cli( \%env, "$d/bg.conf", '--status', '--restart' );
    is( $rc, 2, '--status with another option: usage' );
}

#--- the progress of a launch that stopped, from a record and a log -------------------------------------------------------------------------

{
    my $cfg = "$d/cfg2";
    mkdir $cfg;
    mkdir "$cfg/launch";
    spit( "$d/st.conf", "name = st\ninterface = eth1\n" );
    my ($def) = HPS::ClusterLaunch::parse_file("$d/st.conf");
    my %steps = map { $_ => { name => ( $HPS::ClusterLaunch::STEPS[ $_ - 1 ][1] ), status => 'ok', detail => "detail $_", seconds => '1.5', at => 'x' } } 1 .. 4;
    $steps{5} = { name => 'audit', status => 'failed', detail => 'the machine 02:00:00:00:01:01 has no audit', seconds => '2.0', at => 'x' };
    spit( "$cfg/launch/st.json", JSON::PP->new->canonical->encode( { version => 3, name => 'st', digest => $def->{digest}, finished => 0, started => '2026-12-16T10:00:00Z', updated => '2026-12-16T10:20:00Z', steps => \%steps } ) );
    spit( "$cfg/launch/st.log", join( q{},
        "=== launch started 2026-12-16T10:00:00Z ===\n", "step 4 offered ... ok (1.0s) all listed machines are offered\n",
        "step 5 audit ... failed (2.0s) the machine 02:00:00:00:01:01 has no audit\n", "    verb: hps-onboard show 02:00:00:00:01:01\n", "    output (the last lines):\n",
        "      token = SECRET-VALUE-0001\n", "      reset the machine so that it boots the audit image\n",
        "launch stopped at step 5 audit. Put it right and run the launch again: it resumes at step 5.\n" ) );
    my $t = HPS::ClusterLaunch::status_report( $def, config_base => $cfg );
    like( $t, qr/^  state     ended: stopped at step 5 audit$/m, 'status of a launch that stopped: ended, at the step' );
    like( $t, qr/^   4 offered     ok       \(1\.5s\) detail 4$/m, '  a finished step with its detail' );
    like( $t, qr/^   5 audit       failed   \(2\.0s\) the machine 02:00:00:00:01:01 has no audit$/m, '  the failed step' );
    like( $t, qr/^   6 eligibility waiting$/m, '  the steps not reached wait' );
    like( $t, qr/^What the launch printed at step 5$/m, '  what the launch printed at the step' );
    like( $t, qr/^  step 5 audit \.\.\. failed .*\n      verb: hps-onboard show .*\n      output \(the last lines\):\n/m, '  the failure block' );
    like( $t, qr/reset the machine so that it boots the audit image/, '  with the remedy the verb gave' );
    like( $t, qr/^  launch stopped at step 5 audit\. Put it right and run the launch again: it resumes at step 5\.$/m, '  and the closing line of the launch' );
    like( $t, qr/^Launch resumes at step 5: the steps that finished are not run again\./m, '  and says that Launch resumes there' );
    unlike( $t, qr/SECRET-VALUE-0001/, 'a value that follows a word for a secret is never shown' );
    like( $t, qr/token = \*\*\*/, '  it is masked' );
    unlike( $t, qr/The file has changed/, 'an unchanged file is not reported as changed' );
    my $f = HPS::ClusterLaunch::status_report( { %{$def}, digest => 'other' }, config_base => $cfg );
    like( $f, qr/The file has changed since the launch that is recorded/, 'a changed file is reported' );
    # finished
    my %all = map { $_ => { name => $HPS::ClusterLaunch::STEPS[ $_ - 1 ][1], status => 'ok', detail => q{}, seconds => '0.1' } } 1 .. 21;
    spit( "$cfg/launch/st.json", JSON::PP->new->canonical->encode( { version => 3, name => 'st', digest => $def->{digest}, finished => 1, steps => \%all } ) );
    $t = HPS::ClusterLaunch::status_report( $def, config_base => $cfg );
    like( $t, qr/^  state     ended: finished$/m, 'a finished launch says so' );
    unlike( $t, qr/Launch resumes/, '  and has no word on resuming' );
    # interrupted
    spit( "$cfg/launch/st.json", JSON::PP->new->canonical->encode( { version => 3, name => 'st', digest => $def->{digest}, finished => 0, steps => { 1 => $all{1}, 2 => $all{2} } } ) );
    $t = HPS::ClusterLaunch::status_report( $def, config_base => $cfg );
    like( $t, qr/^  state     ended without finishing/m, 'a record with no failed step and no process: ended without finishing' );
    like( $t, qr/Launch resumes after the last step that finished/, '  and Launch resumes' );
}

#--- a launch of the cluster alone goes on with the machines now in the file ---------------------------------------------------------------

{
    my $n = 0;
    my $mk = sub { my ($t) = @_; my $p = "$d/sup" . $n++ . '.conf'; spit( $p, $t ); my ($df) = HPS::ClusterLaunch::parse_file($p); return $df };
    my $base   = "name = c1\ninterface = eth1\nservice_address = 192.0.2.2\n";
    my $host   = "host.1.mac = 02:00:00:00:01:01\nhost.1.role = tch\n";
    my $alone  = $mk->($base);
    my $listed = $mk->( $base . $host );
    my $state  = sub {
        my (%o) = @_;
        return { version => 3, name => 'c1', finished => 1, digest => $alone->{digest}, hosts => 0, cluster_digest => HPS::ClusterLaunch::cluster_digest($alone),
            steps => { 1 => { name => 'check', status => 'ok' }, 2 => { name => 'create', status => 'ok' } }, %o };
    };
    my $try = sub { my ( $def, $st, %o ) = @_; my $l = HPS::ClusterLaunch->new( def => $def, config_base => "$d/cfg3" ); my $r = $l->refusal( $st, %o ); return ( $r, $l->superseded($st) ) };

    my ( $why, $sup ) = $try->( $listed, $state->() );
    ok( !defined $why && $sup, 'the rule: a record of a file with no machine, nothing failed, the same cluster keys, a file that lists machines: not refused, the record is superseded' );
    ( $why, $sup ) = $try->( $listed, $state->( finished => 0 ) );
    ok( !defined $why && $sup, '  an unfinished record with no failed step is the same' );
    ( $why, $sup ) = $try->( $listed, $state->( hosts => 1 ) );
    like( $why, qr/the file has changed/, 'a record made from a file with machines: refused as before' );
    ( $why, $sup ) = $try->( $listed, $state->( steps => { 1 => { status => 'ok' }, 2 => { status => 'failed' } } ) );
    like( $why, qr/the file has changed/, 'a record with a failed step: refused' );
    for my $change ( 'name = c2', 'interface = eth2', 'service_address = 192.0.2.9', 'dns_domain = other.test', 'dhcp_range_size = 50' ) {
        ( my $k = $change ) =~ s/ .*//;
        ( my $t = $base . $host ) =~ s/^\Q$k\E = .*\n//m;
        my $def = $mk->( $t . "$change\n" );
        ( $why, $sup ) = $try->( $def, $state->() );
        like( $why, qr/the file has changed/, "a change of the cluster key $k: refused" );
    }
    my $same = $mk->( $base . "# a comment\n" );
    ( $why, $sup ) = $try->( $same, $state->() );
    like( $why, qr/the file has changed/, 'a changed file that still lists no machine: refused' );
    my $old = $state->();
    delete @{$old}{qw(hosts cluster_digest)};
    ( $why, $sup ) = $try->( $listed, $old );
    like( $why, qr/the file has changed/, 'an earlier record with neither field: refused (the old behaviour)' );
    $old = $state->();
    delete $old->{cluster_digest};
    ( $why, $sup ) = $try->( $listed, $old );
    like( $why, qr/the file has changed/, '  and one with only the number of machines' );
    ( $why, $sup ) = $try->( $listed, $state->(), from => 3 );
    ok( !defined $why, '--from-step still overrides' );
    ( $why, $sup ) = $try->( $listed, $state->(), continue => 1 );
    like( $why, qr/no unfinished launch is recorded/, '--continue on a finished record is still refused' );

    # through the command: the line, the record replaced, nothing recorded by a dry run
    my $cfg = "$d/cfg4";
    spit( "$d/runner2", <<'EOS' );
#!/bin/bash
case "$*" in
  "hps-menu-newcluster state --plain") echo unconfigured ;;
  "hps-pins list --json") echo '[{"pin":"p","profiles":["audit"]}]' ;;
  "hps-starter list --json") echo '[{"os":"nixos","version":"26.05"}]' ;;
  *) echo ok ;;
esac
EOS
    chmod 0755, "$d/runner2";
    my %env = ( HPS_CLUSTER_LAUNCH_RUNNER => "$d/runner2", HPS_CONFIG_BASE => $cfg, HPS_CLUSTER_LAUNCH_POLL_SECONDS => '0.2' );
    my $f = "$d/go.conf";
    spit( $f, $base );
    my ( $rc, $out ) = cli( \%env, $f, '--to-step', '1' );
    is( $rc, 0, 'a launch of the cluster alone, to step 1' ) or diag $out;
    my $rec = JSON::PP->new->decode( slurp("$cfg/launch/c1.json") );
    is_deeply( [ $rec->{hosts}, $rec->{cluster_digest} eq HPS::ClusterLaunch::cluster_digest($alone) ? 1 : 0 ], [ 0, 1 ], '  the record holds the number of machines and the digest of the cluster keys' );
    spit( $f, $base . $host );
    ( $rc, $out ) = cli( \%env, $f, '--dry-run', '--to-step', '1' );
    is( $rc, 0, 'a dry run of the file that lists machines' ) or diag $out;
    like( $out, qr/^the recorded launch defined the cluster only; this launch goes on with the machines now in the file$/m, '  says the one line' );
    is( JSON::PP->new->decode( slurp("$cfg/launch/c1.json") )->{hosts}, 0, '  and leaves the record as it was' );
    ( $rc, $out ) = cli( \%env, $f, '--to-step', '1' );
    is( $rc, 0, 'the launch of the file that lists machines is not refused' ) or diag $out;
    like( $out, qr/^the recorded launch defined the cluster only; this launch goes on with the machines now in the file$/m, '  and says the line' );
    like( $out, qr/^step 1 check \.\.\. ok/m, '  and runs from step 1' );
    is( JSON::PP->new->decode( slurp("$cfg/launch/c1.json") )->{hosts}, 1, '  the record is replaced' );
    ( $rc, $out ) = cli( \%env, $f, '--status' );
    unlike( $out, qr/has changed/, '  and the file is no longer a changed file' );
    spit( $f, $base );
    ( $rc, $out ) = cli( \%env, $f, '--status' );
    like( $out, qr/The file has changed since the launch that is recorded: Launch refuses it/, 'a file that drops the machines is a changed file' );

    # progress words
    my $st2 = $state->();
    spit( "$cfg/launch/c1.json", JSON::PP->new->canonical->encode($st2) );
    spit( $f, $base . $host );
    ( $rc, $out ) = cli( \%env, $f, '--status' );
    like( $out, qr/The recorded launch defined the cluster only\. The file now lists machines: Launch goes on with them, from step 1/, 'progress says Launch goes on when the file lists machines' );
    spit( $f, $base );
    $st2->{digest} = HPS::ClusterLaunch::parse_file($f) ? ( HPS::ClusterLaunch::parse_file($f) )[0]{digest} : q{};
    spit( "$cfg/launch/c1.json", JSON::PP->new->canonical->encode($st2) );
    ( $rc, $out ) = cli( \%env, $f, '--status' );
    like( $out, qr/This launch defined the cluster only\. Power on the machines, Define the cluster again/, 'progress of a cluster-only launch says to power on, Define again and Launch' );
}

done_testing();
