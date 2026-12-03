#!/usr/bin/env perl
# The caller name (ctrl-exec 0.14.9, ENVEXEC_CALLER_NAME): HPS::Event::caller_name and
# acting_user answer "who is acting" for a record, and the tools use it where they record a
# person today: workload by, hps-issues opened/resolved by, hps-onboard accept-move, the job
# queue. It is never authorisation. A value that is not a plain token falls back to the old
# chain (SUDO_USER, USER, a fixed word).
use strict;
use warnings;
use Test::More;
use JSON::PP;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Time::Local ();
use FindBin qw($Bin);
use lib "$Bin/lib", "$Bin/../lib/perl";
use IssuesCli;
use HPS::Event;
use HPS::Jobs;
use HPS::Workload;
use HPS::Registry;
use HPS::Onboard;

delete $ENV{ENVEXEC_CALLER_NAME};
$ENV{HPS_ONBOARD_NETCONF_CMD} = '';
$ENV{HPS_ONBOARD_NO_SYSLOG}   = 1;

#--- the function ---------------------------------------------------------------------------
{
    local $ENV{SUDO_USER} = 'sudoer';
    local $ENV{USER}      = 'shelluser';
    for my $ok ('alice', 'a', 'x' x 64, 'Al.ice_b@example-host', 'ops-2') {
        local $ENV{ENVEXEC_CALLER_NAME} = $ok;
        is(HPS::Event::caller_name(), $ok, "caller_name: '$ok' is taken");
        is(HPS::Event::acting_user('fixed'), $ok, "acting_user: '$ok' comes first");
    }
    {
        delete local $ENV{ENVEXEC_CALLER_NAME};
        is(HPS::Event::caller_name(), undef, 'caller_name: absent is undef');
        is(HPS::Event::acting_user('fixed'), 'sudoer', 'acting_user: absent, SUDO_USER');
        delete local $ENV{SUDO_USER};
        is(HPS::Event::acting_user('fixed'), 'shelluser', 'acting_user: absent, no SUDO_USER, USER');
        delete local $ENV{USER};
        is(HPS::Event::acting_user('fixed'), 'fixed', 'acting_user: nothing set, the fixed word');
        is(HPS::Event::acting_user(), undef, 'acting_user: nothing set and no word, undef');
    }
    for my $bad ('', 'x' x 65, "alice\n", "a b", 'a;b', 'a/b', '../x', 'a$(id)', "al\0ice", "ali\x{e7}e", '-', 'a:b', 'a,b') {
        local $ENV{ENVEXEC_CALLER_NAME} = $bad;
        (my $shown = $bad) =~ s/([^\x20-\x7e])/sprintf('\\x%02x', ord $1)/ge;
        $shown = substr($shown, 0, 20);
        if ($bad eq '-') {
            is(HPS::Event::caller_name(), '-', "caller_name: '-' is a valid one-character name");
            next;
        }
        is(HPS::Event::caller_name(), undef, "caller_name: '$shown' is not a plain token");
        is(HPS::Event::acting_user('fixed'), 'sudoer', "acting_user: '$shown' falls back to the old chain");
    }
}

#--- workload: by ----------------------------------------------------------------------------
{
    my $stub = bless {}, 'Stub';
    my %new = (registry => $stub, keysafe => $stub, runner => $stub, storage => sub { $stub });
    local $ENV{SUDO_USER} = 'sudoer';
    {
        local $ENV{ENVEXEC_CALLER_NAME} = 'carol';
        is(HPS::Workload->new(%new)->{by}, 'carol', 'workload: by is the caller name');
        is(HPS::Workload->new(%new, by => 'explicit')->{by}, 'explicit', 'workload: an explicit by still wins');
    }
    {
        local $ENV{ENVEXEC_CALLER_NAME} = 'evil name';
        is(HPS::Workload->new(%new)->{by}, 'sudoer', 'workload: a hostile value falls back to SUDO_USER');
    }
    delete local $ENV{ENVEXEC_CALLER_NAME};
    is(HPS::Workload->new(%new)->{by}, 'sudoer', 'workload: no caller name, SUDO_USER as before');
}

#--- jobs: caller ----------------------------------------------------------------------------
{
    my $dir = tempdir(CLEANUP => 1) . '/jobs';
    my $j = HPS::Jobs->new(dir => $dir, now => sub { 1_800_000_000 });
    $j->ensure_dirs;
    my $read = sub {
        my ($id) = @_;
        opendir(my $dh, $j->sub_dir('new')) or die;
        my ($f) = grep { /-\Q$id\E\.json\z/ } readdir $dh;
        open(my $fh, '<:raw', $j->sub_dir('new') . "/$f") or die; local $/; my $t = <$fh>; close $fh;
        return decode_json($t);
    };
    {
        local $ENV{ENVEXEC_CALLER_NAME} = 'dave';
        my $job = $read->($j->submit('pairing-list'));
        is($job->{caller}, 'dave', 'jobs: the caller name is recorded');
        like($job->{requested_by}, qr{\A\d+/\S+\z}, 'jobs: requested_by is unchanged');
    }
    {
        local $ENV{ENVEXEC_CALLER_NAME} = "x\ny";
        ok(!exists $read->($j->submit('pairing-list'))->{caller}, 'jobs: a hostile value is not recorded');
    }
    delete local $ENV{ENVEXEC_CALLER_NAME};
    ok(!exists $read->($j->submit('pairing-list'))->{caller}, 'jobs: no caller name, no field');
}

#--- hps-issues: filed and resolved by -------------------------------------------------------
{
    IssuesCli::setup();    # USER=tester, no SUDO_USER
    my $show = sub { my (undef, $o) = IssuesCli::cli(undef, 'show', $_[0], '--json'); return decode_json($o) };
    my $open = sub { my ($rc, $o) = IssuesCli::cli(undef, 'open', '--kind', 'peer-beat', '--key-field', "host=$_[0]", '--key-field', 'peer=p1'); my ($id) = $o =~ /^opened (\S+)/m; return $id };

    local $ENV{ENVEXEC_CALLER_NAME} = 'erin';
    my $id = $open->('c1');
    my ($rc, $out) = IssuesCli::cli(undef, 'resolve', $id, '--by', 'checked');
    is($rc, 0, 'issues: resolve works') or diag $out;
    my $r = $show->($id);
    is($r->{resolution}{by}, 'operator erin', 'issues: resolved by the caller name');
    like(join(' ', map { $_->{detail} // '' } @{ $r->{trail} }), qr/filed by erin/, 'issues: filed by the caller name');

    local $ENV{ENVEXEC_CALLER_NAME} = 'bad name';
    $id = $open->('c2');
    ($rc, $out) = IssuesCli::cli(undef, 'resolve', $id, '--by', 'checked');
    is($show->($id)->{resolution}{by}, 'operator tester', 'issues: a hostile value falls back to USER');
}

#--- hps-onboard accept-move: operator -------------------------------------------------------
{
    my $base = tempdir(CLEANUP => 1);
    my $res  = tempdir(CLEANUP => 1);
    my $reg  = HPS::Registry->new(config_base => $base, system_registry => "$base/system.db");
    make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts", "$res/nixos/pin-now", "$res/nixos/pin-old");
    $reg->system_set('ACTIVE_CLUSTER', 'lab');
    $reg->cluster_set('lab', 'network_dns_domain', 'lab.hps');
    my $switch = Time::Local::timegm(0, 0, 10, 20, 10, 2026);
    my $m = '525400000b01';
    $reg->host_set($m, $_->[0], $_->[1]) for
        [ TYPE => 'TCH' ], [ STATE => 'NETWORK_BOOT' ], [ HOSTNAME => 'h1' ], [ HOST_PROFILE => 'STARTER' ],
        [ PROFILE => 'STARTER' ], [ os_id => 'x86_64:nixos:26.05' ];
    $reg->host_set($m, boot_mode_previous => { HOST_PROFILE => 'CONVERGED', PROFILE => 'CONVERGED', system_pin => 'pin-now',
        os_id => 'x86_64:nixos:26.05', at => '2026-11-20 10:00:00 UTC' });
    $reg->host_set($m, system_pin_previous => 'pin-old');
    $reg->host_set($m, repinned_at => '2026-11-10 09:00:00 UTC');
    $reg->host_set($m, last_boot_at => $switch + 600);
    $reg->host_set($m, ctrl_exec_paired_at => $switch + 660);
    $reg->host_set($m, init_ok => 'true');
    $reg->host_set($m, init_result => { received_at => '2026-11-20T10:12:00Z', finished_at => '2026-11-20T10:11:00Z', steps => [] });
    my $ob = HPS::Onboard->new(registry => $reg, resources => $res, logger => sub { });
    local $ENV{SUDO_USER} = 'sudoer';
    {
        local $ENV{ENVEXEC_CALLER_NAME} = 'frank';
        is($ob->accept_move($m, dry_run => 1)->{operator}, 'frank', 'onboard: accept-move names the caller');
    }
    {
        local $ENV{ENVEXEC_CALLER_NAME} = 'a b';
        is($ob->accept_move($m, dry_run => 1)->{operator}, 'sudoer', 'onboard: a hostile value falls back to SUDO_USER');
    }
    delete local $ENV{ENVEXEC_CALLER_NAME};
    is($ob->accept_move($m, dry_run => 1)->{operator}, 'sudoer', 'onboard: no caller name, SUDO_USER as before');
}

#--- ips-admin-exec: the variable reaches the tool, and only the agent's value does ------------
{
    my $root = tempdir(CLEANUP => 1);
    make_path("$root/bin", "$root/nobin");
    open(my $lg, '>', "$root/nobin/logger") or die;
    print {$lg} "#!/bin/sh\necho \"\$*\" >> \"$root/logger.log\"\n";
    close $lg;
    chmod 0755, "$root/nobin/logger";
    open(my $fh, '>', "$root/bin/hps-issues") or die;
    print {$fh} "#!/bin/sh\necho \"caller=\${ENVEXEC_CALLER_NAME:-none}\"\n";
    close $fh;
    chmod 0755, "$root/bin/hps-issues";
    my $run = sub {
        my @a = @_;
        local $ENV{HPS_BASE} = $root;
        local $ENV{HPS_SYSTEM_BASE} = $root;
        local $ENV{PATH} = "$root/nobin:$ENV{PATH}";
        open(my $p, '-|', "$Bin/../ips-admin/ips-admin-exec", @a) or die;
        local $/; my $o = <$p>; close $p;
        return $o // '';
    };
    {
        local $ENV{ENVEXEC_CALLER_NAME} = 'gina';
        like($run->('hps-issues', 'list'), qr/^caller=gina$/m, 'ips-admin-exec: the tool gets ENVEXEC_CALLER_NAME');
        open(my $lf, '<', "$root/logger.log") or die;
        local $/; my $log = <$lf>; close $lf;
        like($log, qr/run tool=hps-issues args=list caller=gina/, 'ips-admin-exec: the syslog line names the caller');
    }
    {
        local $ENV{ENVEXEC_CALLER_NAME} = 'not valid';
        like($run->('hps-issues', 'list'), qr/^caller=none$/m, 'ips-admin-exec: a value that is not a plain token is dropped');
    }
    delete local $ENV{ENVEXEC_CALLER_NAME};
    like($run->('hps-issues', 'list'), qr/^caller=none$/m, 'ips-admin-exec: nothing is set when ctrl-exec gave none');
    # an argument cannot set it: a token with "=" is an argument, never an environment entry
    like($run->('hps-issues', 'list', 'ENVEXEC_CALLER_NAME=mallory'), qr/^caller=none$/m, 'ips-admin-exec: an argument NAME=value does not set it');
}

done_testing;
