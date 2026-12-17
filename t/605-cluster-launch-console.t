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

#--- the progress while the launch runs: the steps that ended, and the one that runs now ------------------------------------------------------

{
    my $cfg = "$d/cfghold";
    my $go  = "$d/gohold";
    spit( "$d/hold.conf", "name = hold\ninterface = eth1\nlaunch.move = no\n" );
    spit( "$d/runnerhold", <<'EOS' );
#!/bin/bash
case "$*" in
  "hps-menu-newcluster state --plain") echo unconfigured ;;
  "hps-ips-check --boot-ready")
    i=0
    while [ ! -e "$GO" ] && [ "$i" -lt 300 ]; do sleep 0.1; i=$((i+1)); done
    exit 1 ;;
  "hps-pins list --json") echo '[{"pin":"p","profiles":["audit"]}]' ;;
  "hps-starter list --json") echo '[{"os":"nixos","version":"26.05"}]' ;;
  *) echo ok ;;
esac
EOS
    chmod 0755, "$d/runnerhold";
    my %env = ( HPS_CLUSTER_LAUNCH_RUNNER => "$d/runnerhold", GO => $go, HPS_CONFIG_BASE => $cfg, HPS_CLUSTER_LAUNCH_POLL_SECONDS => '0.2',
        HPS_CLUSTER_LAUNCH_NOTE_SECONDS => '100', HPS_CLUSTER_LAUNCH_VERB_TIMEOUT => '30', HPS_CLUSTER_LAUNCH_WAIT_SECONDS => '1' );
    $LOCKS[1] = "$cfg/launch/hold.lock";
    my ( $rc, $out ) = cli( \%env, "$d/hold.conf", '--detach' );
    is( $rc, 0, 'a launch that holds at step 3 is started in the background' ) or diag $out;
    my $rec = "$cfg/launch/hold.json";
    for ( 1 .. 100 ) { last if slurp($rec) =~ /"running"/; select undef, undef, undef, 0.1 }
    ( $rc, $out ) = cli( \%env, "$d/hold.conf", '--status' );
    like( $out, qr/^  state     running \(process [0-9]+\)$/m, 'while it runs: Progress says running' );
    like( $out, qr/^   1 check       ok       \(/m, '  step 1 shows as ok' );
    like( $out, qr/^   2 create      ok       \(.*created the cluster hold/m, '  step 2 shows as ok with its detail' );
    like( $out, qr/^   3 services    running  \(for [0-9]+ s\)$/m, '  step 3 is marked running, with how long' );
    like( $out, qr/^   4 offered     waiting$/m, '  the steps after it wait' );
    unlike( $out, qr/^   1 check       waiting/m, '  no ended step is shown as waiting' );
    my $json = JSON::PP->new->decode( slurp($rec) );
    is( $json->{running}{n}, 3, 'the record holds the step that runs' );
    spit( $go, "go\n" );
    my $ended;
    for ( 1 .. 100 ) {
        ( $rc, $out ) = cli( \%env, "$d/hold.conf", '--status' );
        if ( $out !~ /^  state     running/m ) { $ended = 1; last }
        select undef, undef, undef, 0.2;
    }
    ok( $ended, 'the held launch ends' ) or diag $out;
    unlike( $out, qr/ running  /, '  and no step is marked running' );
    ok( !exists JSON::PP->new->decode( slurp($rec) )->{running}, '  the record holds no running step' );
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
    {
        my %k = %{ HPS::ClusterLaunch::cluster_key_digests($def) };
        spit( "$cfg/launch/st.json", JSON::PP->new->canonical->encode( { version => 3, name => 'st', digest => $def->{digest}, cluster_keys => \%k, finished => 0, steps => {} } ) );
        spit( "$d/st2.conf", "name = st\ninterface = eth2\n" );
        my ($def2) = HPS::ClusterLaunch::parse_file("$d/st2.conf");
        my $named = HPS::ClusterLaunch::status_report( $def2, config_base => $cfg );
        like( $named, qr/recorded \(the cluster key changed: interface\): Launch refuses it\./, 'Progress names the cluster key that changed' );
        my $l = HPS::ClusterLaunch->new( def => $def2, config_base => $cfg );
        my $why = $l->refusal( $l->load_state );
        like( $why, qr/\(the cluster key changed: interface\)/, '  as the refusal of Launch does' );
        spit( "$d/st3.conf", "name = st\ninterface = eth2\ndescription = x\n" );
        my ($def3) = HPS::ClusterLaunch::parse_file("$d/st3.conf");
        like( HPS::ClusterLaunch::status_report( $def3, config_base => $cfg ), qr/\(the cluster keys changed: description, interface\)/, '  several keys are listed, sorted' );
    }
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

#--- Define again keeps what a person set by hand ----------------------------------------------------------------------------------------

{
    my $p = "$d/keep.conf";
    my %cl = ( name => 'k1', interface => 'eth1', service_address => '192.0.2.2', dns_domain => 'k.test' );
    my ( $n, $notes ) = HPS::ClusterLaunch::define_file( $p, cluster => {%cl}, machines => [] );
    is_deeply( $notes, [], 'a first Define of a new file has nothing to keep or drop' );
    my $first = slurp($p);
    ( my $hand = $first ) =~ s/^adopt = listed$/adopt = all/m;
    spit( $p, $hand . "launch.wait_vm = 5400\nlaunch.ips_image_archive = EC0D1425A193\nlaunch.wait_audit_seconds = 900\nlaunch.key_server = http://192.0.2.9:7500\nlaunch.key_server = http://192.0.2.10:7500\n"
        . "description = The lab\naudit_max_concurrent = 7\n" );
    my ( $a1, $e1 ) = HPS::ClusterLaunch::parse_file($p);
    is_deeply( $e1, [], 'the hand-edited file parses' );
    my @m = ( { mac => '02:00:00:00:01:01', class => 'compute' }, { mac => '02:00:00:00:02:01', class => 'storage', name => 'bsl-001', address => '192.0.2.154' } );
    ( $n, $notes ) = HPS::ClusterLaunch::define_file( $p, cluster => {%cl}, machines => \@m );
    is( $n, 2, 'define again: the machines' );
    my ( $b1, $e2 ) = HPS::ClusterLaunch::parse_file($p);
    is_deeply( $e2, [], '  the new file parses' ) or diag explain $e2;
    is( $b1->{wait_vm}, 5400, '  launch.wait_vm is kept' );
    is( $b1->{ips_image_archive}, 'ec0d1425a193', '  launch.ips_image_archive is kept' );
    is( $b1->{wait_audit}, 900, '  launch.wait_audit_seconds is kept' );
    is_deeply( $b1->{key_servers}, [ 'http://192.0.2.9:7500', 'http://192.0.2.10:7500' ], '  every launch.key_server line is kept' );
    is( $b1->{cluster}{description}, 'The lab', '  description is kept' );
    is( $b1->{cluster}{audit_max_concurrent}, 7, '  audit_max_concurrent is kept' );
    is( $b1->{adopt}, 'all', '  adopt is kept' );
    my $text = slurp($p);
    unlike( $text, qr/^# (?:launch\.wait_vm|launch\.wait_audit_seconds|launch\.ips_image_archive|launch\.key_server|description|audit_max_concurrent) =/m, '  no commented default stands beside a kept key' );
    like( $text, qr/^# launch\.wait_pair_seconds = 900$/m, '  a key the file did not set stays a commented default' );
    for my $l ( 'launch.wait_vm = 5400', 'launch.ips_image_archive = EC0D1425A193', 'launch.wait_audit_seconds = 900', 'launch.key_server = http://192.0.2.9:7500',
        'launch.key_server = http://192.0.2.10:7500', 'description = The lab', 'audit_max_concurrent = 7', 'adopt = all' ) {
        ok( ( grep { $_ eq "kept from the file: $l" } @{$notes} ), "  says: kept from the file: $l" );
    }
    is_deeply( [ grep { !/^kept from the file: / } @{$notes} ], [], '  and nothing else' );
    like( $b1->{hosts}[0]{role} . q{,} . $b1->{hosts}[1]{role}, qr/\Atch,sch-layer\z/, '  the machines are the new ones' );

    # the form's own keys take the form's value; one it leaves empty is dropped and said
    ( $n, $notes ) = HPS::ClusterLaunch::define_file( $p, cluster => { name => 'k1', interface => 'eth1', dns_domain => 'other.test' }, machines => [] );
    my ($c2) = HPS::ClusterLaunch::parse_file($p);
    is( $c2->{cluster}{dns_domain}, 'other.test', 'a key the form asks takes the form\'s value' );
    ok( !defined $c2->{cluster}{service_address}, '  a key the form asks and leaves empty is not carried' );
    ok( ( grep { /^dropped from the file: service_address = 192\.0\.2\.2 / } @{$notes} ), '  and it is said' );
    is( $c2->{cluster}{audit_max_concurrent}, 7, '  while a key the form does not ask stays' );
    my %set = ( name => 'k1', interface => 'eth1', description => 'by --set' );
    HPS::ClusterLaunch::define_file( $p, cluster => \%set, machines => [] );
    is( ( HPS::ClusterLaunch::parse_file($p) )[0]{cluster}{description}, 'by --set', 'a key given with --set takes that value, not the file\'s' );

    # a carried line the parser refuses fails the Define and writes nothing
    spit( $p, "name = k1\ninterface = eth1\nlaunch.wait_vm = soon\n" );
    my $before = slurp($p);
    ok( !eval { HPS::ClusterLaunch::define_file( $p, cluster => { name => 'k1', interface => 'eth1' }, machines => [] ); 1 }, 'a carried line the parser refuses fails the Define' );
    like( $@, qr/launch\.wait_vm/, '  with the parser\'s message' );
    is( slurp($p), $before, '  and the file is as it was' );
    ok( !-e "$p.previous" || slurp("$p.previous") ne $before, '  and no .previous is made of it' );
}

{
    my $p = "$d/keepm.conf";
    my %cl = ( name => 'k2', interface => 'eth1' );
    my @m1 = ( { mac => '02:00:00:00:01:01', class => 'compute' }, { mac => '02:00:00:00:02:01', class => 'storage', name => 'bsl-001', address => '192.0.2.154' } );
    HPS::ClusterLaunch::define_file( $p, cluster => {%cl}, pool => 'tank', machines => \@m1 );
    my $t = slurp($p);
    $t =~ s/^host\.2\.name = .*$/host.2.name = store-a/m;
    $t =~ s/^host\.2\.address = .*$/host.2.address = 192.0.2.140/m;
    $t =~ s/^host\.2\.pool = .*$/host.2.pool = fast/m;
    spit( $p, $t . "host.2.boot_disk = sdb\nhost.2.reserve = 4096\nhost.1.name = web\nhost.1.profile = STARTER\n" );
    my ( $d0, $e0 ) = HPS::ClusterLaunch::parse_file($p);
    is_deeply( $e0, [], 'a file with hand-set lines on its machines parses' ) or diag explain $e0;
    # the storage-class machine is now the third, behind two compute-class machines
    my @m2 = ( { mac => '02:00:00:00:01:01', class => 'compute' }, { mac => '02:00:00:00:01:02', class => 'compute' },
        { mac => '02:00:00:00:02:01', class => 'storage', name => 'bsl-001', address => '192.0.2.154' } );
    my ( $n, $notes ) = HPS::ClusterLaunch::define_file( $p, cluster => {%cl}, pool => 'fast', machines => \@m2 );    # the form re-opens with the pool of the file
    my ( $def, $err ) = HPS::ClusterLaunch::parse_file($p);
    is_deeply( $err, [], 'a machine renumbered: the new file parses' ) or diag explain $err;
    my ($stor) = grep { $_->{role} eq 'sch-layer' } @{ $def->{hosts} };
    is( $stor->{n}, 3, '  the storage-class machine is host 3' );
    is_deeply( [ @{$stor}{qw(name address boot_disk reserve)} ], [ 'store-a', '192.0.2.140', 'sdb', 4096 ], '  its name, address, disk and reserve set by hand win over the derived ones' );
    is( $stor->{pool}, 'fast', '  and its pool set by hand wins while the form\'s pool is unchanged' );
    is( $def->{hosts}[0]{name}, 'web', '  a compute-class machine keeps its name' );
    is( $def->{hosts}[0]{profile}, 'STARTER', '  and its profile' );
    ok( !defined $def->{hosts}[1]{name}, '  the new machine has none' );
    ok( ( grep { $_ eq 'kept from the file: host.3.name = store-a (machine 02:00:00:00:02:01)' } @{$notes} ), '  says the line, renumbered, with the machine' );
    ok( ( grep { $_ eq 'kept from the file: host.3.boot_disk = sdb (machine 02:00:00:00:02:01)' } @{$notes} ), '  and the disk' );
    ok( !( grep { /host\.3\.reserve|host\.1\.profile/ && !/^kept/ } @{$notes} ), '  nothing is dropped' );

    # the form's pool changes: the form wins
    ( $n, $notes ) = HPS::ClusterLaunch::define_file( $p, cluster => {%cl}, pool => 'slow', machines => \@m2 );
    ( $def, $err ) = HPS::ClusterLaunch::parse_file($p);
    is( ( grep { $_->{role} eq 'sch-layer' } @{ $def->{hosts} } )[0]{pool}, 'slow', 'a changed Pool answer takes the place of the pool set by hand' );
    ok( ( grep { /^dropped from the file: host\.3\.pool = fast .*Pool answer changed/ } @{$notes} ), '  and it is said' );

    # the class changes to compute: the storage-class lines go, and it is said
    ( $n, $notes ) = HPS::ClusterLaunch::define_file( $p, cluster => {%cl}, machines => [ map { +{ %{$_}, class => 'compute' } } @m2 ] );
    ( $def, $err ) = HPS::ClusterLaunch::parse_file($p);
    is_deeply( $err, [], 'a machine now compute-class: the new file parses' ) or diag explain $err;
    ok( ( grep { /^dropped from the file: host\.3\.address = .*not storage-class now/ } @{$notes} ), '  the storage-class lines are dropped and said' );

    # a machine no longer listed is dropped and said
    ( $n, $notes ) = HPS::ClusterLaunch::define_file( $p, cluster => {%cl}, machines => [ $m2[1] ] );
    ok( ( grep { /^dropped from the file: host\.1 \(machine 02:00:00:00:01:01\) is no longer listed: host\.1\.role = tch, host\.1\.name = web/ } @{$notes} ), 'a machine no longer listed is dropped and said, with its lines' );
    ok( ( grep { /^dropped from the file: host\.3 \(machine 02:00:00:00:02:01\) is no longer listed/ } @{$notes} ), '  each one' );
    is( scalar @{ ( HPS::ClusterLaunch::parse_file($p) )[0]{hosts} }, 1, '  and the file lists the one machine' );
    unlike( slurp($p), qr/store-a|web/, '  and its lines are not in the file' );

    # a role the form cannot give, set by hand on a compute-class machine
    spit( $p, "name = k2\ninterface = eth1\nhost.1.mac = 02:00:00:00:01:01\nhost.1.role = cnh\n" );
    ( $n, $notes ) = HPS::ClusterLaunch::define_file( $p, cluster => {%cl}, machines => [ $m1[0] ] );
    is( ( HPS::ClusterLaunch::parse_file($p) )[0]{hosts}[0]{role}, 'cnh', 'a role cnh set by hand on a compute-class machine is kept' );
    # the command prints the notes
    my ( $rc, $out ) = cli( {}, '--define', $p, '--replace', '--set', 'name=k2', '--set', 'interface=eth1', '--machine', '02:00:00:00:01:01=compute' );
    is( $rc, 0, '--define --replace on a file with lines to keep' ) or diag $out;
    like( $out, qr/^kept from the file: host\.1\.role = cnh \(machine 02:00:00:00:01:01\)$/m, '  prints what it kept, one line each' );
}

#--- the rule of a cluster-only record still holds when the second file carries the hand edits -------------------------------------------

{
    my $p  = "$d/keepr.conf";
    my %cl = ( name => 'k3', interface => 'eth1', service_address => '192.0.2.2' );
    HPS::ClusterLaunch::define_file( $p, cluster => {%cl}, machines => [] );
    spit( $p, slurp($p) . "description = The lab\naudit_max_concurrent = 7\nnetwork = 192.0.2.0/24\nips_ip = 192.0.2.1\nlaunch.wait_vm = 5400\n" );
    my ($alone) = HPS::ClusterLaunch::parse_file($p);
    my $st = { version => 3, name => 'k3', finished => 1, digest => $alone->{digest}, hosts => 0, cluster_digest => HPS::ClusterLaunch::cluster_digest($alone),
        cluster_keys => HPS::ClusterLaunch::cluster_key_digests($alone), steps => { 1 => { status => 'ok' }, 2 => { status => 'ok' } } };
    my $try = sub { my ( $def, %o ) = @_; my $l = HPS::ClusterLaunch->new( def => $def, config_base => "$d/cfg5" ); my $r = $l->refusal( $st, %o ); return ( $r, $l->superseded($st) ) };

    my @m = ( { mac => '02:00:00:00:01:01', class => 'compute' } );
    HPS::ClusterLaunch::define_file( $p, cluster => {%cl}, machines => \@m );
    my ($again) = HPS::ClusterLaunch::parse_file($p);
    is( HPS::ClusterLaunch::cluster_digest($again), HPS::ClusterLaunch::cluster_digest($alone), 'the cluster digest covers the cluster keys the form does not ask; carrying them leaves it as it was' );
    my ( $why, $sup ) = $try->($again);
    ok( !defined $why && $sup, '  so a second file with machines and the same hand edits goes on with no Restart' );

    # a launch.* line added by hand between the two Defines is not a cluster key
    spit( $p, slurp($p) . "launch.wait_pair_seconds = 1200\n" );
    HPS::ClusterLaunch::define_file( $p, cluster => {%cl}, machines => \@m );
    ( $why, $sup ) = $try->( ( HPS::ClusterLaunch::parse_file($p) )[0] );
    ok( !defined $why && $sup, 'a launch.* line added between the two Defines does not change the digest: it goes on' );

    # a cluster key changed by hand between them is a real change
    my $t = slurp($p);
    $t =~ s/^audit_max_concurrent = 7$/audit_max_concurrent = 3/m;
    spit( $p, $t );
    HPS::ClusterLaunch::define_file( $p, cluster => {%cl}, machines => \@m );
    my ($edited) = HPS::ClusterLaunch::parse_file($p);
    is( $edited->{cluster}{audit_max_concurrent}, 3, 'a cluster key changed by hand is carried as it was' );
    ( $why, $sup ) = $try->($edited);
    like( $why, qr/the file has changed/, '  and Launch refuses it' );
    like( $why, qr/\(the cluster key changed: audit_max_concurrent\)/, '  naming the key' );
    unlike( $why, qr/The lab/, '  and no value' );
    spit( $p, slurp($p) . "dns_domain = other.test\n" );
    ( $why, $sup ) = $try->( ( HPS::ClusterLaunch::parse_file($p) )[0] );
    like( $why, qr/the cluster keys changed: audit_max_concurrent, dns_domain/, 'several keys are named, sorted' );
    my $old = {%{$st}};
    delete $old->{cluster_keys};
    $st = $old;
    ( $why, $sup ) = $try->($edited);
    like( $why, qr/the file has changed/, 'an earlier record without the keys is refused as before' );
    unlike( $why, qr/the cluster key/, '  with no key named' );
}

done_testing();
