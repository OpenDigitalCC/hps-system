#!/usr/bin/env perl
# hps-bootstrap update: the registry and the cluster decide the arguments, the node script bootstrap-update runs the update through
# ctrl-exec (a stub of hps-run.sh here). Refusals before any call: not a BSL host, no host, no image, --rollback with --image.
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use HPS::Registry;
use HPS::Bootstrap::Deploy;

my $root = tempdir('bupdate.XXXXXX', DIR => $ENV{TMPDIR} // '/tmp', CLEANUP => 1);
$ENV{HPS_CONFIG_BASE} = "$root/cfg";
$ENV{HPS_SYSTEM_REGISTRY} = "$root/cfg/system.db";
$ENV{HPS_RESOURCES} = "$root/res";
make_path("$root/cfg/clusters/c1/cluster.db", "$root/cfg/clusters/c1/hosts", "$root/res/bootstrap/0123456789ab", "$root/res/bootstrap/ffffffffffff");
my $reg = HPS::Registry->new;
$reg->system_set('ACTIVE_CLUSTER', 'c1');
$reg->cluster_set('c1', 'network_dhcp_ip', '192.0.2.5');
$reg->host_set('525400aabb01', $_->[0], $_->[1]) for ([ TYPE => 'BSL' ], [ HOSTNAME => 'bsl1' ]);
$reg->host_set('525400aabb02', $_->[0], $_->[1]) for ([ TYPE => 'TCH' ], [ HOSTNAME => 'tch1' ]);
for my $v (qw(0123456789ab ffffffffffff)) { open(my $f, '>', "$root/res/bootstrap/$v/manifest.json") or die; print {$f} "{}\n"; close $f }
utime(1000, 1000, "$root/res/bootstrap/0123456789ab/manifest.json");
utime(2000, 2000, "$root/res/bootstrap/ffffffffffff/manifest.json");

my @calls;
{
    package FakeRunner;
    sub new { bless {}, shift }
    sub call { my ($s, %c) = @_; push @calls, \%c; return { rc => ($main::RC // 0), stdout => "UPDATE dry\n", stderr => '' } }
}
my $d = HPS::Bootstrap::Deploy->new(resources => "$root/res", registry => $reg, runner => FakeRunner->new);

my $r = $d->update(host => 'bsl1');
is($r->{mac}, '525400aabb01', 'a host is found by its name');
is($r->{version}, 'ffffffffffff', 'the newest published image is used');
is($calls[0]{script}, 'bootstrap-update', 'the node script is bootstrap-update');
is("@{ $calls[0]{args} }", '--image-url http://192.0.2.5/bootstrap/ffffffffffff', 'a dry run: the boot server URL of the image and no --apply');
ok(!defined $calls[0]{input}, 'no input');

$r = $d->update(host => '52:54:00:aa:bb:01', image => '0123456789ab', apply => 1);
is("@{ $calls[1]{args} }", '--image-url http://192.0.2.5/bootstrap/0123456789ab --apply', '--image names a published image, --apply is passed, a MAC names the host');

$r = $d->update(host => 'bsl1', rollback => 1);
is("@{ $calls[2]{args} }", '--rollback', '--rollback is a call of its own: no image, a dry run');
ok(!exists $r->{version}, 'and names no version');
$r = $d->update(host => 'bsl1', rollback => 1, apply => 1);
is("@{ $calls[3]{args} }", '--rollback --apply', '--rollback --apply');

my $n = @calls;
for my $case (
    [ { host => 'tch1' }, 3, qr/not a bootstrap layer host/ ],
    [ { host => 'nobody' }, 4, qr/no host named nobody/ ],
    [ { host => '52:54:00:aa:bb:99' }, 4, qr/no host 52:54:00:aa:bb:99 in the registry/ ],
    [ { image => 'aaaaaaaaaaaa' }, 4, qr/bootstrap\/aaaaaaaaaaaa is not published/ ],
    [ { image => 'xyz' }, 2, qr/12 hex digits/ ],
    [ { rollback => 1, image => '0123456789ab' }, 2, qr/--rollback takes no --image/ ],
    [ { apply => 1, dry_run => 1 }, 2, qr/--apply and --dry-run do not go together/ ],
    [ { host => '' }, 2, qr/--host is required/ ],
) {
    my ($o, $code, $re) = @$case;
    my $ok = eval { $d->update(host => 'bsl1', %$o); 1 };
    my $e = $@;
    ok(!$ok && ref $e eq 'HASH', "refused: $re");
    is($e->{code}, $code, "exit $code");
    like($e->{msg}, $re, 'the message names it');
}
is(scalar @calls, $n, 'no refusal reached the host');

$reg->cluster_set('c1', 'network_dhcp_ip', '');
eval { $d->update(host => 'bsl1') };
like($@->{msg}, qr/no network_dhcp_ip/, 'a cluster with no boot server address is refused for an image');
$r = $d->update(host => 'bsl1', rollback => 1);
is("@{ $calls[-1]{args} }", '--rollback', 'a rollback needs no address');
$reg->cluster_set('c1', 'network_dhcp_ip', '192.0.2.5');

# the holder rule (docs/adr/0013-the-boot-server-floats.md, piece 6): update HOST --apply refuses the host the cluster key ips_active_host
# names while another state target exists
ok($d->can('refuse_holder'), 'the refusal hook is there');
is($d->refuse_holder('525400aabb01', 'bsl1'), undef, 'no ips_active_host: no host is the holder');
$reg->host_set('525400aabb01', ctrl_exec_paired_at => 1);
$reg->cluster_set('c1', 'ips_active_host', 'bsl1');
is($d->refuse_holder('525400aabb01', 'bsl1'), undef, 'a cluster with one layer host: the holder is not refused');
$n = @calls;
$r = $d->update(host => 'bsl1', apply => 1);
is(scalar @calls, $n + 1, '... and its update --apply reaches the host');
$reg->host_set('525400aabb03', $_->[0], $_->[1]) for ([ TYPE => 'BSL' ], [ HOSTNAME => 'bsl2' ], [ ctrl_exec_paired_at => 1 ]);
is($d->refuse_holder('525400aabb01', 'bsl1'), undef, 'another state target that is not a float instance (no ips_float) does not count: not refused');
$reg->host_set('525400aabb03', ips_float => 'off');
is($d->refuse_holder('525400aabb01', 'bsl1'), undef, '... nor one with ips_float off');
$reg->host_set('525400aabb03', ips_float => 'on');
eval { $d->refuse_holder('525400aabb01', 'bsl1') };
is($@->{code}, 3, 'with another state target the holder is refused (exit 3)');
like($@->{msg}, qr/host bsl1 holds the boot server .*update the warm instance first \(bsl2: hps-bootstrap update bsl2 --apply\), then move the boot server .*\(hps-bootstrap ips-float bsl2 --move --apply\) and update bsl1 last; --force-holder overrides/,
    '... and the message gives the order: the warm ones, the move, the holder last');
is($d->refuse_holder('525400aabb03', 'bsl2'), undef, 'a host that is not the holder is not refused');
is($d->refuse_holder('525400aabb01', 'bsl1', force => 1), undef, '--force-holder overrides');
$n = @calls;
eval { $d->update(host => 'bsl1', apply => 1) };
is($@->{code}, 3, 'update HOST --apply refuses the holder');
eval { $d->update(host => 'bsl1', rollback => 1, apply => 1) };
is($@->{code}, 3, '... also with --rollback');
is(scalar @calls, $n, '... and no call reached the host');
$r = $d->update(host => 'bsl1');
is(scalar @calls, $n + 1, 'a dry run is not refused: it changes nothing');
$r = $d->update(host => 'bsl1', apply => 1, force_holder => 1);
is(scalar @calls, $n + 2, 'update --apply --force-holder goes through');
$reg->cluster_set('c1', 'ips_active_host', '525400aabb01');
eval { $d->update(host => 'bsl1', apply => 1) };
is($@->{code}, 3, 'the holder is also found by its MAC when the key names the MAC');
$reg->cluster_set('c1', 'ips_active_host', 'bsl2');
$r = $d->update(host => 'bsl1', apply => 1);
is(scalar @calls, $n + 3, 'the warm instance is updated while bsl2 holds the boot server');
$reg->cluster_set('c1', 'ips_active_host', '');
{
    no warnings 'redefine';
    my $called = 0;
    local *HPS::Bootstrap::Deploy::refuse_holder = sub { $called++; HPS::Bootstrap::Deploy::fail_with(3, 'host bsl1 holds the boot server') };
    my $before = @calls;
    eval { $d->update(host => 'bsl1', apply => 1) };
    is($@->{code}, 3, 'a refusal from the hook stops the update');
    is($called, 1, 'the hook was asked once');
    is(scalar @calls, $before, 'and no call reached the host');
}

local $main::RC = 3;
$r = $d->update(host => 'bsl1');
is($r->{rc}, 3, 'the exit code of the node script is returned');

done_testing;
