#!/usr/bin/env perl
# The generation counter (docs/STATE.md, "The generation counter"): one increment
# for each counted write (registry, keysafe, workload definition, BMC record) of
# the Perl and the Bash writers, none for the uncounted ones, none for a write
# that failed, no lost increment between processes, and a damaged GENERATION
# file refused and left as it was.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use HPS::Generation;
use HPS::Issues;
use HPS::Jobs;
use HPS::BMC;

local $ENV{HPS_STATE_NO_SYSLOG}    = 1;
local $ENV{HPS_WORKLOAD_NO_SYSLOG} = 1;
local $ENV{HPS_ISSUES_NO_SYSLOG}   = 1;

my $f    = StorageFixture::setup_workload(no_def => 1);
my $base = $f->{base};
my $reg  = $f->{reg};
my $ks   = $f->{ks};
my $ROOT = "$Bin/..";

sub gen { return HPS::Generation::current($base) }
sub slurp { open(my $fh, '<:raw', $_[0]) or return; local $/; return scalar <$fh> }

# moves($label, $n, $code): the counter rises by exactly $n over $code.
sub moves {
    my ($label, $n, $code) = @_;
    my $before = gen();
    my $ok = eval { $code->(); 1 };
    diag "$label died: $@" unless $ok;
    is(gen() - $before, $n, $label);
    return;
}

# --- the file --------------------------------------------------------------------
my $setup_gen = gen();
cmp_ok($setup_gen, '>', 0, 'the fixture writes moved the counter');
like(slurp("$base/GENERATION"), qr/\A[0-9]+\n\z/, 'GENERATION is a plain integer and a newline');
is(sprintf('%04o', (stat "$base/GENERATION")[2] & 07777), '0664', 'a new GENERATION file is 0664 (umask 002)');
is(HPS::Generation::current("$base/nowhere"), 0, 'a missing file reads as 0');

# --- Perl registry writers ---------------------------------------------------------
moves('system_set: one', 1, sub { $reg->system_set('K1', 'v') });
moves('cluster_set: one', 1, sub { $reg->cluster_set('lab', 'K1', 'v') });
moves('host_set: two (the key and UPDATED)', 2, sub { $reg->host_set($StorageFixture::MAC, 'K1', 'v') });
moves('host_unset: one', 1, sub { $reg->host_unset($StorageFixture::MAC, 'K1') });
moves('unset of a key that is not there: none', 0, sub { $reg->host_unset($StorageFixture::MAC, 'NOT_THERE') });
moves('cluster_unset: one', 1, sub { $reg->cluster_unset('lab', 'K1') });
moves('system_unset: one', 1, sub { $reg->system_unset('K1') });
moves('os_set: one', 1, sub { $reg->os_set('x86_64:test:1', 'K1', 'v') });
$reg->host_set('525400000099', 'A', 'b');
moves('host_remove: one', 1, sub { $reg->host_remove('525400000099') });
moves('a read changes nothing', 0, sub { $reg->system_get('ACTIVE_CLUSTER'); $reg->host_list($StorageFixture::MAC) });

# --- keysafe -------------------------------------------------------------------------
moves('get_or_create_key creating: one', 1, sub { $ks->get_or_create_key($StorageFixture::MAC, 'zfs-enc') });
moves('get_or_create_key of an existing key: none', 0, sub { $ks->get_or_create_key($StorageFixture::MAC, 'zfs-enc') });
moves('cluster_secret creating: one', 1, sub { $ks->cluster_secret('opensvc-cluster', 16) });
moves('cluster_secret existing: none', 0, sub { $ks->cluster_secret('opensvc-cluster', 16) });
moves('put_secret: one', 1, sub { $ks->put_secret('cred-a', 'pw') });
moves('put_secret again: one', 1, sub { $ks->put_secret('cred-a', 'pw2') });
moves('delete_secret: one', 1, sub { $ks->delete_secret('cred-a') });
moves('delete_secret of none: none', 0, sub { $ks->delete_secret('cred-a') });
moves('delete_key: one', 1, sub { $ks->delete_key($StorageFixture::MAC, 'zfs-enc') });
moves('a refused key name: none', 0, sub { eval { $ks->get_or_create_key($StorageFixture::MAC, '../x') } });

# --- workload definitions ------------------------------------------------------------
my $wl   = $f->{wl}->();
my $text = JSON::PP->new->canonical->pretty->encode($f->{def});
moves('define dry run: none', 0, sub { $wl->define('t0', $text, dry_run => 1) });
moves('define: one', 1, sub { $wl->define('t0', $text) });
moves('define refused (exists): none', 0, sub { eval { $wl->define('t0', $text) } });
moves('define --replace: one', 1, sub { $wl->define('t0', $text, replace => 1) });
moves('forget_definition dry run: none', 0, sub { $wl->forget_definition('t0', dry_run => 1) });
moves('forget_definition: one (plus the reservation release, a registry write when there was one)', 1, sub { $wl->forget_definition('t0') });

# --- BMC records ---------------------------------------------------------------------
my $bmc = HPS::BMC->new(registry => $reg, keysafe => $ks, logger => sub { });
moves('bmc device_set: one (a cluster key)', 1, sub { $bmc->device_set('pdu1', addr => '192.0.2.9', options => {}) });
moves('bmc credential_set: one (a keysafe secret)', 1, sub { $bmc->credential_set('device:pdu1', 'u', 'p') });

# --- issues: every write of an issue counts (one generation has one content) ---------------
my $is = HPS::Issues->new(registry => $reg, now => sub { 1_800_000_000 }, logger => sub { });
my $iid;
moves('an issue opened: one', 1, sub { (my $r) = $is->open_issue(kind => 'test', fields => { a => 'b' }, key_fields => ['a']); $iid = $r->{id} });
moves('a repeat sighting: one', 1, sub { $is->open_issue(kind => 'test', fields => { a => 'b' }, key_fields => ['a']) });
moves('a note: one', 1, sub { $is->note($iid, 'seen at the rack') });
moves('a state change: one', 1, sub { $is->update($iid, sub { $is->set_state($_[0], 'healing', 'trying') }) });
moves('a retry: one', 1, sub { $is->retry($iid, 'tester') });
moves('a resolution: one', 1, sub { $is->resolve($iid, 'tester') });
moves('a read of the issues: none', 0, sub { $is->list; $is->all; $is->get($iid); $is->find_open('test:b') });
# --- uncounted: jobs, generated services, lock and temporary files ----------------------------

my $jobs = HPS::Jobs->new(registry => $reg);
$jobs->ensure_dirs;
moves('a job submitted: none', 0, sub { open(my $o, '>', $jobs->sub_dir('new') . '/x.json'); close $o });
moves('the services tree written: none', 0, sub {
    make_path("$base/clusters/lab/services");
    open(my $o, '>', "$base/clusters/lab/services/dns_hosts") or die; print {$o} "x\n"; close $o });
moves('a lock file and a temporary file: none', 0, sub {
    for my $p ("$base/clusters/lab/workloads/.t0.run.lock", "$base/system.db/K.json.$$.tmp") {
        open(my $o, '>', $p) or die "$p: $!"; close $o }
});

# --- a failed write does not count ---------------------------------------------------------
{
    my $ro = "$base/clusters/lab/cluster.db";
    chmod 0555, $ro;
    my $before = gen();
    SKIP: {
        skip 'running as root: a read-only directory does not stop the write', 2 if $> == 0;
        my $ok = eval { $reg->cluster_set('lab', 'RO', 'v'); 1 };
        ok(!$ok, 'a write into a read-only registry directory fails');
        is(gen(), $before, 'a failed write does not count');
    }
    chmod 0755, $ro;
    moves('an invalid key: none', 0, sub { eval { $reg->system_set('bad key', 'v') } });
}

# --- Bash writers ------------------------------------------------------------------------
sub bash {
    my ($code, @args) = @_;
    my $pre = 'hps_get_config() { [[ $1 == config_base ]] && echo "$HPS_CONFIG_BASE"; }; '
        . 'hps_log() { echo "[$1] ${*:2}" >> "$BASH_LOG"; }; '
        . 'source "$ROOT/lib/hps-state.sh"; source "$ROOT/lib/hps-registry.sh"; ';
    local $ENV{ROOT} = $ROOT;
    local $ENV{HPS_CONFIG_BASE} = $base;
    local $ENV{HPS_SYSTEM_REGISTRY} = "$base/system.db";
    local $ENV{BASH_LOG} = "$base/bash.log";
    my $rc = system('bash', '-c', $pre . $code, 'bash', @args);
    return $rc >> 8;
}
moves('bash json_registry set: one', 1, sub { bash('json_registry "$HPS_SYSTEM_REGISTRY" set B1 "\"x\"" ') });
moves('bash json_registry set invalid JSON: none', 0, sub { bash('json_registry "$HPS_SYSTEM_REGISTRY" set B2 "not json {" 2>/dev/null') });
moves('bash json_registry delete: one', 1, sub { bash('json_registry "$HPS_SYSTEM_REGISTRY" delete B1') });
moves('bash json_registry delete of none: none', 0, sub { bash('json_registry "$HPS_SYSTEM_REGISTRY" delete B1') });
moves('bash system_registry set: one', 1, sub { bash('system_registry set B3 v') });
moves('bash cluster_registry set: one', 1, sub { bash('cluster_registry lab set B3 v') });
moves('bash os_registry set: one', 1, sub { bash('os_registry "x86_64:bash:1" set B3 v') });
moves('bash json_registry destroy: one', 1, sub { bash('json_registry "$HPS_CONFIG_BASE/os.db/x86_64_bash_1.os" destroy') });
moves('bash json_registry outside the config tree: none', 0, sub {
    my $other = tempdir(CLEANUP => 1);
    bash('json_registry "$1/elsewhere.db" set B1 "\"x\""', $other) });
{
    my $out = '';
    is(bash('hps_generation_read > "$HPS_CONFIG_BASE/read.out"'), 0, 'bash read exits 0');
    chomp($out = slurp("$base/read.out"));
    is($out + 0, gen(), 'the Bash reader and the Perl reader agree');
}

# --- no lost increment: Perl and Bash writers at once -------------------------------------------
{
    my $before = gen();
    my @pids;
    for my $w (1 .. 4) {
        my $pid = fork() // die;
        if (!$pid) {
            my $r = HPS::Registry->new(config_base => $base, system_registry => "$base/system.db");
            $r->system_set("P${w}_$_", 'v') for 1 .. 25;
            exit 0;
        }
        push @pids, $pid;
    }
    for my $w (1 .. 4) {
        my $pid = fork() // die;
        if (!$pid) {
            exit bash('for i in $(seq 1 25); do json_registry "$HPS_SYSTEM_REGISTRY" set "B${1}_$i" "\"v\"" || exit 1; done', $w);
        }
        push @pids, $pid;
    }
    waitpid($_, 0) for @pids;
    is(gen() - $before, 200, '200 increments from 8 processes, Perl and Bash mixed, end at exactly 200 more');
    ok(!-e "$base/.GENERATION.$_.tmp", 'no temporary file left') for ($$);
}

# --- a damaged file ------------------------------------------------------------------------------
for my $bad ("abc\n", "-1\n", "1.5\n", "12\n\n", "12 \n", "\n", "1\n2\n") {
    (my $shown = $bad) =~ s/\n/\\n/g;
    open(my $o, '>', "$base/GENERATION") or die; print {$o} $bad; close $o;
    my $e = eval { HPS::Generation::current($base); 1 } ? '' : $@;
    like($e, qr{\Q$base/GENERATION\E}, "Perl read of '$shown' is an error that names the file");
    my @w;
    my $r = do { local $SIG{__WARN__} = sub { push @w, @_ }; HPS::Generation::bump($base, logger => sub { push @w, "$_[0] $_[1]" }) };
    ok(!defined $r, "Perl bump of '$shown' is refused");
    like($w[0] // '', qr/^warn .*GENERATION/, '... as a warning');
    is(slurp("$base/GENERATION"), $bad, '... and the file is left as it was');
    is(bash('hps_generation_read >/dev/null 2>"$HPS_CONFIG_BASE/read.err"'), 1, "Bash read of '$shown' fails");
    like(slurp("$base/read.err"), qr{GENERATION}, '... naming the file');
    unlink "$base/bash.log";
    bash('hps_generation_bump');
    is(slurp("$base/GENERATION"), $bad, '... Bash bump leaves it as it was');
    like(slurp("$base/bash.log") // '', qr/^\[warn\] generation not incremented/, '... with a warning through the logger');
}
{
    # A write on a damaged counter still succeeds.
    my @err;
    my $ok = do { local *STDERR; open(STDERR, '>', "$base/stderr.out"); eval { $reg->system_set('AFTER', 'v'); 1 } };
    ok($ok, 'a registry write succeeds although the counter is damaged');
    like(slurp("$base/stderr.out") // '', qr/generation not incremented/, '... and warns');
    ok(-f "$base/system.db/AFTER.json", '... and the key is written');
}

done_testing;
