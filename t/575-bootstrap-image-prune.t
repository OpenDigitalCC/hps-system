#!/usr/bin/env perl
# hps-bootstrap image-list and image-prune: a fixture bootstrap directory with several image ids, two package sets, the debs link and
# two failed-build logs, and a registry with layer hosts. Checks what is kept and why, the dry run, the removal, --keep, the
# refusals (a layer host with no slot record, no published image, a bad --keep, an id that is not 12 hex digits), that no package set is
# removed, and that disk-show records the slots while an applied deploy or update takes the record away.
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP;
use HPS::Registry;
use HPS::Bootstrap::Deploy;
use HPS::Bootstrap::Prune;

my $root = tempdir('bprune.XXXXXX', DIR => $ENV{TMPDIR} // '/tmp', CLEANUP => 1);
$ENV{HPS_CONFIG_BASE} = "$root/cfg";
$ENV{HPS_SYSTEM_REGISTRY} = "$root/cfg/system.db";
$ENV{HPS_RESOURCES} = "$root/res";
$ENV{HPS_BOOTSTRAP_NO_SYSLOG} = 1;
my $bs = "$root/res/bootstrap";
make_path("$root/cfg/clusters/c1/cluster.db", "$root/cfg/clusters/c1/hosts", $bs);

sub spew { my ($f, $t) = @_; make_path($f =~ m{^(.*)/[^/]+$}); open(my $h, '>', $f) or die "$f: $!"; print {$h} $t; close $h }
my $t0 = time;
my %built = (aaaaaaaaaaaa => 1000, 111111111111 => 500, bbbbbbbbbbbb => 2000, cccccccccccc => 3000, dddddddddddd => 4000, eeeeeeeeeeee => 5000);
for my $id (sort keys %built) {
    spew("$bs/$id/manifest.json", "{}\n");
    spew("$bs/$id/rootfs.squashfs", 'x' x 1000);
    utime($built{$id}, $built{$id}, "$bs/$id/manifest.json");
}
spew("$bs/notanid/keep", "x\n");
spew("$bs/.work-1/keep", "x\n");
spew("$bs/sets/20260101T000000Z/a.deb", 'd' x 300);
spew("$bs/sets/20260201T000000Z/a.deb", 'd' x 400);
symlink('sets/20260201T000000Z', "$bs/debs") or die;
spew("$bs/failed-old.log", 'l' x 50);
spew("$bs/failed-new.log", 'l' x 60);
utime($t0 - 20 * 86400, $t0 - 20 * 86400, "$bs/failed-old.log");
utime($t0 - 86400, $t0 - 86400, "$bs/failed-new.log");

my $reg = HPS::Registry->new;
$reg->system_set('ACTIVE_CLUSTER', 'c1');
$reg->cluster_set('c1', 'network_dhcp_ip', '192.0.2.5');
$reg->host_set('525400aabb01', $_->[0], $_->[1]) for ([ TYPE => 'BSL' ], [ HOSTNAME => 'bsl1' ]);
$reg->host_set('525400aabb02', $_->[0], $_->[1]) for ([ TYPE => 'BSL,BASE' ], [ HOSTNAME => 'bsl2' ]);
$reg->host_set('525400aabb03', $_->[0], $_->[1]) for ([ TYPE => 'TCH' ], [ HOSTNAME => 'tch1' ], [ bootstrap_version => '111111111111' ]);
$reg->host_set('525400aabb01', 'bootstrap_slots', { read_at => 1, slots => { 1 => ['bbbbbbbbbbbb'], 2 => ['eeeeeeeeeeee'] } });
$reg->host_set('525400aabb02', 'bootstrap_slots', { read_at => 1, slots => { 1 => ['eeeeeeeeeeee'], 2 => [] } });

sub cli {
    my @a = @_;
    my $rc = system("$^X $Bin/../bin/hps-bootstrap @a > $root/out 2> $root/err < /dev/null");
    local $/;
    open(my $o, '<', "$root/out") or die; my $out = <$o>; close $o;
    open(my $e, '<', "$root/err") or die; my $err = <$e>; close $e;
    return ($rc >> 8, $out, $err);
}
sub left { return join ' ', grep { /\A[0-9a-f]{12}\z/ } map { s{.*/}{}r } glob("$bs/*") }

# image-list
my ($rc, $out, $err) = cli('image-list', '--json');
is($rc, 0, 'image-list --json exits 0') or diag $err;
my $l = decode_json($out);
my %why = map { $_->{id} => join(', ', @{ $_->{why} }) } @{ $l->{images} };
is($l->{current}, 'eeeeeeeeeeee', 'current is the newest published image (the rule of deploy)');
is($why{eeeeeeeeeeee}, 'current, host bsl1 slot 2, host bsl2 slot 1', 'the current image says every reason');
is($why{bbbbbbbbbbbb}, 'host bsl1 slot 1', 'a slot of a layer host keeps its image');
is($why{111111111111}, 'host tch1 bootstrap_version', 'a host that is served an image keeps it');
is($why{dddddddddddd}, 'newest', 'the newest unreferenced image is kept as newest');
is($why{cccccccccccc}, 'unreferenced', 'an older unreferenced image');
is($why{aaaaaaaaaaaa}, 'unreferenced', 'the oldest unreferenced image');
is(scalar @{ $l->{images} }, 6, 'a directory that is not 12 hex digits is not an image');
ok($l->{images}[0]{size} >= 1000, 'sizes are of the files under the image');
is_deeply([ map { "$_->{name}:$_->{linked}" } @{ $l->{sets} } ], [ '20260101T000000Z:0', '20260201T000000Z:1' ], 'sets, the one debs links marked');
is($l->{debs}, 'sets/20260201T000000Z', 'the debs link');
is_deeply([ map { "$_->{name}:$_->{age_days}" } @{ $l->{failed} } ], [ 'failed-new.log:1', 'failed-old.log:20' ], 'failed logs with their age');
($rc, $out, $err) = cli('image-list');
is($rc, 0, 'image-list exits 0');
like($out, qr/^eeeeeeeeeeee .* current, host bsl1 slot 2, host bsl2 slot 1$/m, 'the text form names the reasons');
like($out, qr/^sets\/20260201T000000Z .* linked by debs$/m, 'the text form marks the linked set');

# a dry run removes nothing
my $before = left();
($rc, $out, $err) = cli('image-prune');
is($rc, 0, 'a dry run exits 0') or diag $err;
like($out, qr/^would delete cccccccccccc \(unreferenced and older than the newest 1 unreferenced image\) /m, 'dry run: would delete an older unreferenced image');
like($out, qr/^would delete aaaaaaaaaaaa /m, 'dry run: would delete the oldest');
like($out, qr/^would delete failed-old\.log \(build log older than 14 days/m, 'dry run: would delete the old build log');
unlike($out, qr/would delete (?:bbbbbbbbbbbb|eeeeeeeeeeee|111111111111|dddddddddddd|sets|failed-new)/, 'dry run: nothing that is referenced, newest, a set or a recent log');
like($out, qr/^would free 20\d\d B$/m, 'dry run: the total (two images and the log)') or diag $out;
is(left(), $before, 'a dry run removed nothing');
ok(-e "$bs/failed-old.log", 'a dry run kept the old log');

# --keep 0 would also remove the newest unreferenced image
($rc, $out) = cli('image-prune', '--keep', '0');
like($out, qr/^would delete dddddddddddd \(unreferenced and older than the newest 0 unreferenced images\)/m, '--keep 0 leaves no unreferenced image');

# --apply
($rc, $out, $err) = cli('image-prune', '--apply');
is($rc, 0, '--apply exits 0') or diag $err;
like($out, qr/^deleted      cccccccccccc /m, 'applied: deleted');
like($out, qr/^freed /m, 'applied: the total freed');
is(left(), '111111111111 bbbbbbbbbbbb dddddddddddd eeeeeeeeeeee', 'only the older unreferenced images are gone');
ok(!-e "$bs/failed-old.log" && -e "$bs/failed-new.log", 'the log older than 14 days is gone, the recent one kept');
ok(-d "$bs/sets/20260101T000000Z" && -d "$bs/sets/20260201T000000Z" && -l "$bs/debs", 'no package set was removed, the debs link is intact');
ok(-d "$bs/notanid" && -d "$bs/.work-1", 'names that are not images are left alone');
like($err, qr/HPS-EVENT pri=notice kind=boot subject=bootstrap-image state=done image-prune removed 2 image\(s\) and 1 failed-build log\(s\)/, 'one event line');

# the second run has nothing to remove
($rc, $out) = cli('image-prune', '--apply');
like($out, qr/^freed 0 B$/m, 'a second run frees nothing');

# refusals
$reg->host_set('525400aabb04', $_->[0], $_->[1]) for ([ TYPE => 'BSL' ], [ HOSTNAME => 'bsl3' ]);
($rc, $out, $err) = cli('image-prune', '--keep', '0', '--apply');
is($rc, 3, 'a layer host with no slot record: refused, exit 3');
like($err, qr/layer host bsl3 has no slot record.*hps-bootstrap disk-show bsl3/, 'the host is named with the disk-show to run');
is(left(), '111111111111 bbbbbbbbbbbb dddddddddddd eeeeeeeeeeee', 'nothing was removed');
($rc) = cli('image-list');
is($rc, 0, 'image-list still works and names it');
like((cli('image-list'))[1], qr/layer host with no slot record: bsl3/, 'image-list names the host with no record');
$reg->host_unset('525400aabb04', 'TYPE');
$reg->host_set('525400aabb04', 'TYPE', 'TCH');
($rc, $out, $err) = cli('image-prune', '--keep', 'x');
is($rc, 2, 'a --keep that is not a number: exit 2');
($rc) = cli('image-prune', 'extra');
is($rc, 2, 'an argument: usage');

# the removal helper refuses what is not an image id or a plain directory
my $p = HPS::Bootstrap::Prune->new(resources => "$root/res", registry => $reg, logger => sub { });
for my $bad ('../res', 'notanid', 'AAAAAAAAAAAA', 'eeeeeeeeeeee/..', '*', '') {
    eval { $p->_remove_image($bad) };
    is(ref $@ eq 'HASH' ? $@->{code} : 'no error', 2, "an id '$bad' is refused");
}
ok(-d "$bs/eeeeeeeeeeee" && -d "$bs/notanid", 'and nothing was removed');
symlink("$bs/eeeeeeeeeeee", "$bs/ffffffffffff") or die;
eval { $p->_remove_image('ffffffffffff') };
is(ref $@ eq 'HASH' ? $@->{code} : 'no error', 3, 'a link named like an id is refused');
ok(-d "$bs/eeeeeeeeeeee", 'and what it points to is intact');
unlink "$bs/ffffffffffff";
eval { $p->_remove_log('../x.log') };
is(ref $@ eq 'HASH' ? $@->{code} : 'no error', 2, 'a log name with a path is refused');

# no published image: refused
{
    my $empty = tempdir('bprune2.XXXXXX', DIR => $ENV{TMPDIR} // '/tmp', CLEANUP => 1);
    make_path("$empty/bootstrap/abcdefabcdef");
    my $q = HPS::Bootstrap::Prune->new(resources => $empty, registry => $reg, logger => sub { });
    eval { $q->prune(apply => 1) };
    is(ref $@ eq 'HASH' ? $@->{code} : 'no error', 3, 'no published image: refused');
    ok(-d "$empty/bootstrap/abcdefabcdef", 'and nothing was removed');
}

# disk-show records the slots; an applied deploy or update takes the record away; a rollback does not
my $show = "== host ==\nfirmware: efi\n\n== slots ==\nrunning: slot2 (the kernel line's live-media-path)\n/dev/vda2: default slot2; on trial none; one-shot entry waiting none; previous none\n"
    . "  slot 1: image bbbbbbbbbbbb\n  slot 2: image eeeeeeeeeeee (running, default)\n/dev/vdb2: default slot2; on trial none; one-shot entry waiting none; previous none\n"
    . "  slot 1: image aaaaaaaaaaaa\n  slot 2: image none\n\n== keyserver ==\nkey server: no\n";
my @calls;
{
    package FakeRunner;
    sub new { bless {}, shift }
    sub call { my ($s, %c) = @_; push @calls, \%c; return { rc => 0, stdout => ($c{script} eq 'disk-show' ? $main::SHOW : "OK\n"), stderr => '' } }
}
our $SHOW = $show;
my $d = HPS::Bootstrap::Deploy->new(resources => "$root/res", registry => $reg, runner => FakeRunner->new);
$reg->host_unset('525400aabb01', 'bootstrap_slots');
my $r = $d->disk_show('bsl1');
my $rec = $reg->host_get_json('525400aabb01', 'bootstrap_slots');
is_deeply($rec->{slots}, { 1 => [ 'bbbbbbbbbbbb', 'aaaaaaaaaaaa' ], 2 => [ 'eeeeeeeeeeee' ] }, 'disk-show records every image the boot partitions hold, per slot');
ok($rec->{read_at} >= $t0, 'and when it was read');
like(join("\n", @{ $r->{lines} }), qr/slot 1 bbbbbbbbbbbb,aaaaaaaaaaaa; slot 2 eeeeeeeeeeee recorded as bootstrap_slots/, 'the verb says it');

$SHOW = "== slots ==\nrunning: none\nno boot partition could be read\n";
$reg->host_unset('525400aabb01', 'bootstrap_slots');
$d->disk_show('bsl1');
ok(!defined $reg->host_get_json('525400aabb01', 'bootstrap_slots'), 'no boot partition read: nothing is recorded (unknown stays unknown)');

$SHOW = $show;
$d->disk_show('bsl1');
$d->update(host => 'bsl1', rollback => 1, apply => 1);
ok(defined $reg->host_get_json('525400aabb01', 'bootstrap_slots'), 'an applied rollback keeps the record: it writes no image');
$d->update(host => 'bsl1', apply => 1);
ok(!defined $reg->host_get_json('525400aabb01', 'bootstrap_slots'), 'an applied update takes the record away');
$d->disk_show('bsl1');
$d->update(host => 'bsl1');
ok(defined $reg->host_get_json('525400aabb01', 'bootstrap_slots'), 'a dry run keeps the record');
$d->run(host => 'bsl1', boot_disks => ['ata-A'], host_address => '192.0.2.10/24', boot_nic_mac => 'AA:BB:CC:DD:EE:01', apply => 1);
ok(!defined $reg->host_get_json('525400aabb01', 'bootstrap_slots'), 'an applied deploy takes the record away');

done_testing;
