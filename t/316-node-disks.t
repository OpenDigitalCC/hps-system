#!/usr/bin/env perl
# hps-node disks <host> [--json]: the disk facts of a running host (node script node-disks) rendered on the IPS by HPS::NodeDisks, which
# reuses the audit's own pieces (HPS::Onboard: by-id names, blkid and zpool-label content). Library on the fake runner; the stored audit is
# not read or changed (no registry key is written); --store does not exist.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use File::Temp qw(tempdir);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use HPS::Node;
use HPS::NodeDisks;
use HPS::Onboard;

my $doc = {
    schema => 'hps-node-disks/1', collected_at => '2026-12-09T10:00:00Z', hostname => 'sch-001',
    block => { blockdevices => [
        { name => 'sda', type => 'disk', size => '447.1G', model => 'MK000480', serial => 'S1', rota => JSON::PP::false, pttype => 'gpt',
          children => [ { name => 'sda1', type => 'part', mountpoints => ['/boot'] },
                        { name => 'sda2', type => 'part', mountpoints => [], children => [ { name => 'md0', type => 'raid1', mountpoints => ['/data'] } ] } ] },
        { name => 'sdb', type => 'disk', size => '1.8T', model => 'ST2000', serial => 'S2', rota => JSON::PP::true, pttype => undef },
        { name => 'sdc', type => 'disk', size => '3.6T', model => 'ST4000', serial => 'S3', rota => '1', pttype => 'gpt' },
        { name => 'sdd', type => 'disk', size => '931G', model => 'FREE', serial => 'S4', rota => '0' },
        { name => 'sr0', type => 'rom' },
    ] },
    disk_by_id => join('', map { "lrwxrwxrwx 1 root root 9 Dec  9 10:00 $_->[0] -> ../../$_->[1]\n" }
        ['ata-MK000480_S1', 'sda'], ['ata-ST2000_S2', 'sdb'], ['scsi-ST4000_S3', 'sdc'], ['scsi-ST4000_S3-part1', 'sdc1'], ['ata-FREE_S4', 'sdd']),
    blkid => qq{/dev/sda1: TYPE="vfat" LABEL="boot"\n/dev/sdb: TYPE="ext4"\n},
    zpool_import => "   pool: old\n  config:\n\t  sdd  ONLINE\n",
    zpool_status => "  pool: tank\n config:\n\t  /dev/disk/by-id/scsi-ST4000_S3-part1  ONLINE\n",
    mdstat => "md0 : active raid1 sda2[0]\n",
    guests => [ { domain => 'vm1', source => '/dev/sdb' } ],
};

my $f = HPS::NodeDisks::facts($doc);
is(scalar @$f, 4, 'four disks (a rom is not one)');
my %d = map { $_->{name} => $_ } @$f;
is($d{sda}{best_by_id}, 'ata-MK000480_S1', 'by-id name');
is($d{sda}{serial}, 'S1', 'serial');
ok(defined $d{sda}{rotational} && !$d{sda}{rotational}, 'sda is not rotational');
ok($d{sdb}{rotational}, 'sdb is rotational (JSON true)');
ok($d{sdc}{rotational}, 'sdc is rotational ("1")');
ok(!$d{sdd}{rotational}, 'sdd is not rotational ("0")');
is($d{sda}{pttype}, 'gpt', 'partition table');
is_deeply($d{sda}{in_use}, ['mounted at /boot (sda1)', 'mounted at /data (md0)', 'raid1 md0', 'array md0'], 'sda: mounts, the array above it');
is_deeply($d{sdb}{in_use}, ['machine vm1'], 'sdb: used by a machine');
is_deeply($d{sdc}{in_use}, ['imported pool tank'], 'sdc: an imported pool, named by its by-id partition');
is_deeply($d{sdd}{in_use}, [], 'sdd: nothing uses it');
is_deeply($d{sda}{content}, ['/dev/sda1 vfat label=boot'], 'content: the audit renderer\'s blkid reading');
is_deeply($d{sdd}{content}, ['zpool label: old'], 'content: a pool label on a free disk');

my $text = HPS::NodeDisks::render($doc);
like($text, qr{^Disks \(read now; the stored audit is not changed\)$}m, 'the heading says it is a live read');
like($text, qr{^  /dev/disk/by-id/ata-MK000480_S1\n    size 447.1G, model MK000480\n    serial S1, not rotational \(SSD or NVMe\), partition table gpt$}m, 'the audit\'s size and model lines, then serial, rotational, table');
like($text, qr{serial S2, rotational, partition table none}, 'a disk with no table says none');
like($text, qr{in use: no\n}, 'a free disk says in use: no');
like($text, qr{content: none seen}, 'a disk with no signature says none seen');
my $audit = HPS::Onboard::render_audit($doc);
like($audit, qr{^  /dev/disk/by-id/ata-MK000480_S1\n    size 447.1G, model MK000480\n}m, 'the stored audit\'s own text for the same document starts alike');
like(HPS::NodeDisks::render({ block => { blockdevices => [] } }), qr/No disks reported/, 'no disks is said');
is_deeply(HPS::NodeDisks::facts('x'), [], 'not a document gives no disks');

# --- the call through the runner
sub node {
    my (%o) = @_;
    my $fx = StorageFixture::setup(ce => $o{ce});
    my $n = HPS::Node->new(host => 'sch-001', registry => $fx->{reg}, storage => $fx->{mk}->(), runner => $fx->{ce}, logger => sub { });
    return ($n, $fx);
}
{
    my ($n, $fx) = node(ce => { out => { 'node-disks' => JSON::PP->new->encode($doc) } });
    my $r = $n->disks;
    is($r->{rc}, 0, 'disks: 0');
    is_deeply([ map { join ' ', $_->{script}, @{ $_->{args} } } $fx->{ce}->calls ], ['node-disks'], 'one call, node-disks, no argument');
    like($r->{text}, qr{ata-MK000480_S1}, 'the text is rendered');
    is($r->{doc}{hostname}, 'sch-001', 'the document is returned');
    ok(!$r->{absent}, 'not absent');
}
{
    my $d2 = { %$doc, blkid => '/dev/sda1: TYPE="ext4" LABEL="api_key=abc"' . "\n" };
    my ($n) = node(ce => { out => { 'node-disks' => JSON::PP->new->encode($d2) } });
    my $r = $n->disks;
    unlike($r->{text}, qr/api_key/, 'a line that may carry a secret is not shown');
    like($r->{text}, qr/\[redacted\]/, 'it is shown as [redacted]');
}
{
    my ($n) = node(ce => { out => { 'node-disks' => 'not json' } });
    my $r = $n->disks;
    is($r->{rc}, 1, 'an answer that is no document is a failure');
    is($r->{text}, '', 'and prints no disks');
}
{
    my ($n) = node(ce => { rc => { 'node-disks' => 1 }, out => { 'node-disks' => '' }, err => { 'node-disks' => "script node-disks is not allowed\n" } });
    my $r = $n->disks;
    ok($r->{absent}, 'an image with no node-disks is reported as absent');
}

# --- the verb: usage and what it does not have
my $bin = "$Bin/../bin/hps-node";
for my $args (['disks'], ['disks', 'h', 'x'], ['disks', 'h', '--store']) {
    my $out = qx{perl -I"$Bin/../lib/perl" "$bin" @$args 2>&1};
    is($? >> 8, 2, "hps-node @$args: usage, exit 2");
    unlike($out, qr/Traceback|Can't locate/, '... and no crash');
}
my $usage = qx{perl -I"$Bin/../lib/perl" "$bin" 2>&1};
like($usage, qr/hps-node disks <host> \[--json\]/, 'the usage lists disks');
unlike($usage, qr/--store/, 'and has no --store');

# --- no write: the library and the script never touch the registry or the stored audit
open(my $fh, '<', "$Bin/../lib/perl/HPS/NodeDisks.pm") or die;
my $src = do { local $/; <$fh> };
close $fh;
unlike($src, qr/->(?:set_key|save|put_audit|store|write)\b|node_audit|open\s*\(.*'>'/, 'HPS::NodeDisks writes nothing');

done_testing;
