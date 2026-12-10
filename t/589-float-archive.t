#!/usr/bin/env perl
# The archive of a srv/ that lost a meeting or came back stale (HPS::Float::Archive; docs/adr/0013-the-boot-server-floats.md, "Two active
# instances meet"; docs/STATE.md, "After a split"): the move of srv/ to archive/<time>-gen<N> with srv/hps-resources renamed back into a fresh
# srv/, the .meta, the report of the difference (paths only, never content), the list and the retention. Fixtures in a temporary directory only.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Time::Local ();
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Float;
use HPS::Float::Archive;
use HPS::State::Receive;

my $tmp = tempdir(CLEANUP => 1);
sub spit { my ($p, $t, $m) = @_; make_path($p =~ s{/[^/]+\z}{}r); open(my $fh, '>', $p) or die "$p: $!"; print {$fh} $t; close $fh; chmod $m // 0644, $p }
sub slurp { open(my $fh, '<', $_[0]) or return ''; local $/; return scalar <$fh> }
sub names { return join ',', map { $_->{name} } @_ }

my $NOW = Time::Local::timegm(0, 15, 9, 10, 11, 2026);    # 2026-12-10T09:15:00Z

# a srv/ that held generation 12, with a resource file and files the state set leaves out
sub make_srv {
    my ($state, $gen) = @_;
    spit("$state/srv/hps-config/GENERATION", "$gen\n");
    spit("$state/srv/hps-config/system.db/ACTIVE_CLUSTER.json", "\"lab\"\n");
    spit("$state/srv/hps-config/float.key", ('a1' x 32) . "\n", 0600);
    spit("$state/srv/hps-config/clusters/lab/hosts/h1.db/HOSTNAME.json", "\"h1\"\n");
    spit("$state/srv/hps-config/clusters/lab/hosts/only-here.db/HOSTNAME.json", "\"only-here\"\n");
    spit("$state/srv/hps-config/clusters/lab/jobs/new/j1", "not in the set\n");
    spit("$state/srv/hps-config/tftp/pin", "not in the set\n");
    spit("$state/srv/hps-config/clusters/lab/hosts/h1.db/state_generation.json", "{}\n");
    spit("$state/srv/ctrl-exec/conf/c.conf", "same\n");
    spit("$state/srv/hps-resources/set-a/big.bin", "RESOURCES" x 1000);
}

# the replica of the winner: nearly the same set, one file different, one more, one fewer
sub make_replica {
    my ($state, $gen) = @_;
    my $rep = "$state/replica/gen-$gen";
    spit("$rep/hps-config/GENERATION", "$gen\n");
    spit("$rep/hps-config/system.db/ACTIVE_CLUSTER.json", "\"lab\"\n");
    spit("$rep/hps-config/float.key", ('a1' x 32) . "\n", 0600);
    spit("$rep/hps-config/clusters/lab/hosts/h1.db/HOSTNAME.json", "\"h1-renamed\"\n");
    spit("$rep/hps-config/clusters/lab/hosts/only-there.db/HOSTNAME.json", "\"only-there\"\n");
    spit("$rep/ctrl-exec/conf/c.conf", "same\n");
    my $entries = HPS::State::Receive::scan_tree($rep);
    for my $p (keys %$entries) { $entries->{$p}{sha} = HPS::State::Receive::sha_file("$rep/$p") if $entries->{$p}{kind} eq 'f' }
    spit("$rep/MANIFEST", HPS::State::Receive::manifest_text($entries, $gen, 'winner', HPS::State::Receive::utc_now()));
    symlink("gen-$gen", "$state/replica/current") or die;
}

# --- the move ------------------------------------------------------------------------------------------------------------------------
my $s = "$tmp/a";
make_srv($s, 12);
my $inode = (stat "$s/srv/hps-resources/set-a/big.bin")[1];
my $r = HPS::Float::Archive::archive_srv($s, host => 'hostA', generation => 12, winner => 'hostB', winner_generation => 15, how => 'meeting', rule => 'auto', now => $NOW);
is($r->{name}, '20261210T091500Z-gen12', 'the archive is named <UTC time>-gen<N>');
is($r->{path}, "$s/archive/20261210T091500Z-gen12", '... under <state>/archive');
ok(-f "$r->{path}/hps-config/GENERATION", 'srv/ is the archive now (a rename: its files are there)');
ok(!-e "$r->{path}/hps-resources", 'the archive holds no hps-resources');
ok(-d "$s/srv" && !-e "$s/srv/hps-config" && !-e "$s/srv/ctrl-exec", 'a fresh srv/ is there and holds no state');
is((stat "$s/srv/hps-resources/set-a/big.bin")[1], $inode, 'srv/hps-resources was renamed back (the same file, not a copy)');
is($r->{resources}, 'kept', '... and the result says so');
my $m = HPS::Float::Archive::meta_read("$s/archive/20261210T091500Z-gen12.meta");
is($m->{host}, 'hostA', 'the .meta names the host');
is($m->{generation}, 12, '... its generation');
is($m->{winner}, 'hostB', '... the winner');
is($m->{winner_generation}, 15, '... the winner\'s generation');
is($m->{how}, 'meeting', '... what it was');
is($m->{rule}, 'auto', '... the rule');
is($m->{archived}, '2026-12-10T09:15:00Z', '... the time');
cmp_ok($m->{size}, '<', 1000, '... a size that does not count the resources');
cmp_ok($m->{size}, '>', 0, '... and is not nothing');
is(slurp("$s/archive/20261210T091500Z-gen12.meta") =~ /\Qa1a1\E/ ? 1 : 0, 0, 'the .meta holds no key');

# a second archive in the same second does not overwrite the first
make_srv($s, 13);
my $r2 = HPS::Float::Archive::archive_srv($s, host => 'hostA', generation => 12, winner => 'hostB', winner_generation => 15, now => $NOW);
is($r2->{name}, '20261210T091500Z-gen12-2', 'the same second and generation: a suffix, nothing is overwritten');
ok(-f "$r->{path}/hps-config/GENERATION", '... the first archive is as it was');

# no srv/: nothing is made
my $bad = eval { HPS::Float::Archive::archive_srv("$tmp/none", host => 'x', generation => 1); 1 };
ok(!$bad && $@ =~ /there is no .*srv to archive/, 'with no srv/ it dies and says so');

# --- the report ------------------------------------------------------------------------------------------------------------------------
my $d = "$tmp/b";
make_srv($d, 12);
make_replica($d, 15);
my $ra = HPS::Float::Archive::archive_srv($d, host => 'hostA', generation => 12, winner => 'hostB', winner_generation => 15, now => $NOW);
my @pend = HPS::Float::Archive::pending_diffs($d);
is("@pend", $ra->{name}, 'an archive with no report is pending');
my $n = HPS::Float::Archive::diff_write($d, $ra->{name});
is_deeply($n, { only_archive => 1, only_replica => 1, differ => 2 }, 'the report counts what exists only in the archive, only in the replica, and what differs (two files: the counter and one host name)');
my $txt = slurp("$d/archive/$ra->{name}.diff");
like($txt, qr/^only-archive hps-config\/clusters\/lab\/hosts\/only-here\.db\/HOSTNAME\.json$/m, 'a file only in the archive is named');
like($txt, qr/^only-replica hps-config\/clusters\/lab\/hosts\/only-there\.db\/HOSTNAME\.json$/m, 'a file only in the replica is named');
like($txt, qr/^differ hps-config\/clusters\/lab\/hosts\/h1\.db\/HOSTNAME\.json$/m, 'a file that differs is named');
unlike($txt, qr/only-here"|h1-renamed|RESOURCES|a1a1/, 'no content is in the report');
like($txt, qr/^differ hps-config\/GENERATION$/m, 'the counter differs and is named');
unlike($txt, qr/jobs|tftp|state_generation|hps-resources|float\.key|c\.conf/, 'what the set leaves out and what is equal are not in it');
like($txt, qr/^# only-archive=1 only-replica=1 differ=2$/m, 'a last line counts them');
is_deeply([ HPS::Float::Archive::pending_diffs($d) ], [], 'with the report written the archive is no longer pending');
my $e = eval { HPS::Float::Archive::diff_write("$tmp/b", 'nonesuch'); 1 };
ok(!$e && $@ =~ /there is no archive/, 'a report of an archive that does not exist dies');

# equal sets
{
    my $q = "$tmp/c";
    make_srv($q, 15);
    make_replica($q, 15);
    spit("$q/srv/hps-config/clusters/lab/hosts/h1.db/HOSTNAME.json", "\"h1-renamed\"\n");
    unlink "$q/srv/hps-config/clusters/lab/hosts/only-here.db/HOSTNAME.json";
    rmdir "$q/srv/hps-config/clusters/lab/hosts/only-here.db";
    spit("$q/srv/hps-config/clusters/lab/hosts/only-there.db/HOSTNAME.json", "\"only-there\"\n");
    ok(HPS::Float::Archive::same_set("$q/srv", "$q/replica/current"), 'a srv/ and a replica with the same set are the same (what the set leaves out is not compared)');
    spit("$q/srv/hps-config/clusters/lab/hosts/only-there.db/HOSTNAME.json", "\"only-theRE\"\n");
    ok(!HPS::Float::Archive::same_set("$q/srv", "$q/replica/current"), 'one file of the same size and another content: not the same (the sha256 decides)');
}

# --- the list and the retention --------------------------------------------------------------------------------------------------------
{
    my $p = "$tmp/d";
    make_path("$p/archive/20260101T000000Z-gen3");    # made by hps-state archive: no .meta
    for my $i (1 .. 5) {
        make_srv($p, $i);
        HPS::Float::Archive::archive_srv($p, host => 'hostA', generation => $i, winner => 'hostB', winner_generation => 20, now => $NOW + 60 * $i);
    }
    spit("$p/archive/20261210T091800Z-gen3.diff", "# x\n");
    my @l = HPS::Float::Archive::list($p);
    is(names(@l), '20260101T000000Z-gen3,20261210T091600Z-gen1,20261210T091700Z-gen2,20261210T091800Z-gen3,20261210T091900Z-gen4,20261210T092000Z-gen5', 'the list is oldest first');
    is($l[0]{ours}, 0, 'an archive of hps-state archive is listed and is not this code\'s');
    is($l[0]{generation}, 3, '... its generation is read from its name');
    is($l[3]{diff}, 'yes', 'a report is said to exist');
    is($l[1]{diff}, 'no', '... and not to');
    is($l[4]{generation}, 4, 'the generation of an archive of this code');
    my @gone = HPS::Float::Archive::prune($p, keep => 3);
    is("@gone", '20261210T091600Z-gen1 20261210T091700Z-gen2', 'retention: the oldest of this code\'s archives go first');
    is(names(HPS::Float::Archive::list($p)), '20260101T000000Z-gen3,20261210T091800Z-gen3,20261210T091900Z-gen4,20261210T092000Z-gen5', '... the other kind is not counted or removed');
    ok(!-e "$p/archive/20261210T091600Z-gen1.meta", '... the .meta goes with it');
    ok(-e "$p/archive/20261210T091800Z-gen3.diff", '... a kept archive keeps its report');
    @gone = HPS::Float::Archive::prune($p, keep => 0);
    is("@gone", '20261210T091800Z-gen3 20261210T091900Z-gen4', 'keep 0 is read as 1: the newest is never removed');
    is(names(HPS::Float::Archive::list($p)), '20260101T000000Z-gen3,20261210T092000Z-gen5', '... and it is there');
    is_deeply([ HPS::Float::Archive::prune($p, keep => 5) ], [], 'fewer than the count: nothing is removed');
}

# --- the settings ---------------------------------------------------------------------------------------------------------------------------
{
    my $t = "$tmp/e";
    my $cdb = "$t/hps-config/clusters/lab/cluster.db";
    is(HPS::Float::meeting_rule($t, 'lab'), 'auto', 'ips_meeting_rule unset: auto');
    spit("$cdb/ips_meeting_rule.json", "\"person\"\n");
    is(HPS::Float::meeting_rule($t, 'lab'), 'person', 'person');
    spit("$cdb/ips_meeting_rule.json", "\"manual\"\n");
    is(HPS::Float::meeting_rule($t, 'lab'), 'auto', 'anything else: auto');
    is(HPS::Float::keep_archives($t, 'lab'), 3, 'ips_state_keep_archives unset: 3');
    spit("$cdb/ips_state_keep_archives.json", "7\n");
    is(HPS::Float::keep_archives($t, 'lab'), 7, 'a value in range is used');
    spit("$cdb/ips_state_keep_archives.json", "0\n");
    is(HPS::Float::keep_archives($t, 'lab'), 3, '0 is out of range: 3');
    spit("$cdb/ips_state_keep_archives.json", "21\n");
    is(HPS::Float::keep_archives($t, 'lab'), 3, '21 is out of range: 3');
    my $set = HPS::Float::settings($t, 'lab', 'h');
    is($set->{meeting_rule}, 'auto', 'the settings carry the rule');
    is($set->{keep_archives}, 3, '... and the count');
}

done_testing;
