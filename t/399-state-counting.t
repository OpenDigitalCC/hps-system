#!/usr/bin/env perl
# One generation has one content (docs/STATE.md, "What moves it"): every write that changes a file of the state
# set moves the counter, and a file whose writer cannot move it is not in the set. Issues (every write),
# the sysadmin keys file, the files ctrl-exec writes itself (HPS::State::count_external), and the files left out:
# tftp/, the known_hosts of a BMC console, the fingerprint and the sender's own records.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use HPS::Registry;
use HPS::Generation;
use HPS::Issues;
use HPS::SysadminKey;
use HPS::State;
use HPS::State::Receive;
use HPS::State::Sync;
use HPS::Jobs;
use StateNodes;

local $ENV{HPS_STATE_NO_SYSLOG} = 1;
my $TMP = tempdir(CLEANUP => 1);
my $NOW = 1_800_000_000;

sub spit {
    my ($p, $t) = @_;
    make_path($p =~ s{/[^/]+\z}{}r);
    open(my $fh, '>:raw', $p) or die "$p: $!";
    print {$fh} $t;
    close $fh;
    chmod 0664, $p;
}

# --- what is in the set -------------------------------------------------------------------------------------
for my $in (
    'hps-config/clusters/lab/issues/20261201-001.json', 'hps-config/sysadmin_authorized_keys', 'hps-config/clusters/lab/bmc/other.json',
    'hps-config/clusters/lab/workloads/w1.json', 'hps-config/clusters/lab/keysafe/525400000001/enc.key', 'hps-config/os.db/x.os/k.json',
    'hps-config/GENERATION', 'ctrl-exec/conf/ctrl-exec.conf', 'ctrl-exec/state/agents/a.json',
    # The operator API's certificate and key (_ce_operator_api_cert) live in ctrl-exec/conf, so they follow the boot server.
    'ctrl-exec/conf/hps-api-tls.crt', 'ctrl-exec/conf/hps-api-tls.key',
) {
    ok(HPS::State::in_set($in, 0), "in the set: $in");
}
for my $out (
    'hps-config/tftp/ipxe.efi', 'hps-config/clusters/lab/bmc/known_hosts-525400000001', 'hps-config/.ctrl-exec-fingerprint',
    'hps-config/clusters/lab/hosts/525400000001.db/state_generation.json', 'hps-config/clusters/lab/keysafe/525400000001/enc.key.pending',
    'hps-config/clusters/lab/services/dns_hosts', 'hps-config/clusters/lab/jobs/new/x.json', 'ctrl-exec/state/runs/r.json',
) {
    ok(!HPS::State::in_set($out, 0), "not in the set: $out");
}
ok(!HPS::State::in_set('hps-config/tftp', 1), 'not in the set: the tftp directory');

# --- the world ------------------------------------------------------------------------------------------------
my $src = "$TMP/srv";
my $cfg = "$src/hps-config";
make_path("$cfg/clusters/lab/cluster.db", "$cfg/clusters/lab/hosts", "$src/ctrl-exec/conf", "$src/ctrl-exec/state/agents", "$src/ctrl-exec/state/runs");
my $reg = HPS::Registry->new(config_base => $cfg, system_registry => "$cfg/system.db");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
sub gen { HPS::Generation::current($cfg) }
sub content { HPS::State::Receive::parse_manifest(HPS::State::manifest(root => $src))->{content} }

# --- issues: one generation, one content ---------------------------------------------------------------------------
my $is = HPS::Issues->new(registry => $reg, now => sub { $NOW }, logger => sub { });
{
    my ($g, $c) = (gen(), content());
    is(content(), $c, 'no write: the content is the same on a second pack');
    my ($rec) = $is->open_issue(kind => 'test', fields => { a => 'b' }, key_fields => ['a'], summary => 'x');
    is(gen(), $g + 1, 'an issue opened moves the counter');
    my $c1 = content();
    isnt($c1, $c, '... and the content of the copy differs from the generation before');
    is(content(), $c1, '... and is the same on a second pack of this generation');
    $NOW += 10;
    $is->open_issue(kind => 'test', fields => { a => 'b' }, key_fields => ['a']);
    is(gen(), $g + 2, 'a repeat sighting (it changes the file) moves it');
    isnt(content(), $c1, '... and the content differs');
    my $c2 = content();
    $is->note($rec->{id}, 'a note');
    is(gen(), $g + 3, 'a note moves it');
    isnt(content(), $c2, '... and the content differs');
    $is->resolve($rec->{id}, 'tester');
    is(gen(), $g + 4, 'a resolution moves it');
    my $at = gen();
    $is->list;
    $is->get($rec->{id});
    is(gen(), $at, 'reading issues moves nothing');
    # An issue register outside the config tree is not state.
    my $other = HPS::Issues->new(registry => $reg, dir => "$TMP/elsewhere", now => sub { $NOW }, logger => sub { });
    $other->open_issue(kind => 'test', fields => { a => 'c' }, key_fields => ['a']);
    is(gen(), $at, 'a register outside the config tree does not move the counter');
}

# --- the sysadmin keys ------------------------------------------------------------------------------------------------
{
    my $sk = HPS::SysadminKey->new(config_base => $cfg);
    my $g = gen();
    my $line = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl test@example';
    ok(eval { $sk->add($line); 1 }, 'a sysadmin key is added') or diag $@;
    is(gen(), $g + 1, '... and moves the counter');
    my ($ent) = $sk->entries;
    my $fp = $ent->{fingerprint};
    ok(eval { $sk->remove($fp, allow_empty => 1); 1 }, 'it is removed') or diag $@;
    is(gen(), $g + 2, '... and that moves it');
    ok(HPS::State::in_set('hps-config/sysadmin_authorized_keys', 0), 'the file is in the set');
}

# --- the files ctrl-exec writes ----------------------------------------------------------------------------------------
{
    is(HPS::State::count_external("$TMP/none"), 0, 'no ctrl-exec directory: nothing');
    my $g = gen();
    spit("$src/ctrl-exec/conf/ctrl-exec.conf", "a=1\n");
    spit("$src/ctrl-exec/state/agents/a.json", "{}\n");
    is(HPS::State::count_external($src), 1, 'the first look moves the counter once');
    is(gen(), $g + 1, '... by one');
    ok(-f "$cfg/.ctrl-exec-fingerprint", '... and keeps a fingerprint');
    is(HPS::State::count_external($src), 0, 'nothing changed: no move');
    utime(1, 1, "$src/ctrl-exec/conf/ctrl-exec.conf");
    is(HPS::State::count_external($src), 0, 'a file touched and not changed: no move');
    spit("$src/ctrl-exec/state/runs/r1.json", "{}\n");
    is(HPS::State::count_external($src), 0, 'a run record (not in the set): no move');
    spit("$src/ctrl-exec/conf/ctrl-exec.conf", "a=2\n");
    is(HPS::State::count_external($src), 1, 'a changed file: one move');
    spit("$src/ctrl-exec/state/agents/b.json", "{}\n");
    is(HPS::State::count_external($src), 1, 'a new file: one move');
    unlink "$src/ctrl-exec/state/agents/b.json";
    is(HPS::State::count_external($src), 1, 'a removed file: one move');
    is(HPS::State::count_external($src), 0, '... and then none');
    chmod 0600, "$src/ctrl-exec/conf/ctrl-exec.conf";
    is(HPS::State::count_external($src), 1, 'a changed mode: one move');
    my $m = HPS::State::manifest(root => $src);
    unlike($m, qr/ctrl-exec-fingerprint/, 'the fingerprint is not in the copy');
}

# --- the sender looks before it packs, and the timer looks every pass ----------------------------------------------------------
{
    my @t = ([ '525400000011', 'bsl-a' ]);
    for my $m (@t) {
        $reg->host_set($m->[0], TYPE => 'BSL');
        $reg->host_set($m->[0], HOSTNAME => $m->[1]);
        $reg->host_set($m->[0], ctrl_exec_paired_at => 1799999000);
    }
    my $nodes = StateNodes->new(base => "$TMP/nodes");
    my $res = HPS::State::push_all(registry => $reg, runner => $nodes, root => $src, sender => 't', tmpdir => $TMP);
    ok($res->{ok}, 'a push') or diag explain $res;
    is($res->{generation}, gen(), '... of the generation now');
    spit("$src/ctrl-exec/state/agents/c.json", "{\"new\":1}\n");
    my $before = gen();
    $res = HPS::State::push_all(registry => $reg, runner => $nodes, root => $src, sender => 't', tmpdir => $TMP);
    is($res->{generation}, $before + 1, 'a change ctrl-exec made since: the push moves the counter first and sends the new generation');
    is(HPS::State::Receive::status($nodes->root_of('525400000011'))->{current}{generation}, $before + 1, '... which the target holds');

    my $jobs = HPS::Jobs->new(dir => "$cfg/clusters/lab/jobs", now => sub { $NOW });
    $jobs->ensure_dirs;
    my $issues = HPS::Issues->new(registry => $reg, now => sub { $NOW }, logger => sub { });
    spit("$src/ctrl-exec/state/agents/d.json", "{\"new\":2}\n");
    my $r = HPS::State::Sync::once(registry => $reg, jobs => $jobs, issues => $issues, interval => 15, root => $src, now => sub { $NOW }, logger => sub { });
    is($r->{action}, 'queued', 'a pass of the timer sees what ctrl-exec wrote: the target is behind, a job is queued');
}

done_testing;
