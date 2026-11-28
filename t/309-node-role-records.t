#!/usr/bin/env perl
# Records that name a node-role profile (HOST_PROFILE CONVERGED or DEFAULT, and the
# pin profiles node-converged and node-base) stay readable and bootable after those
# profiles left the build (step 7 stage C): the profile modules are build-time only; a
# host record, hps-onboard show/list, hps-pins list/verify and the way back of boot-mode
# read the names as plain values. A move to a pin built without the image is refused.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Digest::SHA;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Registry;
use HPS::Onboard;
use HPS::Pins;

$ENV{HPS_ONBOARD_NETCONF_CMD} = '';
my $base = tempdir(CLEANUP => 1);
my $res  = tempdir(CLEANUP => 1);
my $tree = tempdir(CLEANUP => 1);
my $reg  = HPS::Registry->new(config_base => $base, system_registry => "$base/system.db");
make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts", "$tree/lib/starter");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
$reg->cluster_set('lab', 'network_dns_domain', 'lab.hps');
$reg->os_set('x86_64:nixos:26.05', 'name', 'nixos');

sub spit { make_path(File::Basename::dirname($_[0])); open(my $fh, '>:raw', $_[0]) or die "$_[0]: $!"; print {$fh} $_[1]; close $fh }
sub slurp { open(my $fh, '<:raw', $_[0]) or die "$_[0]: $!"; local $/; my $t = <$fh>; close $fh; $t }
sub sha { Digest::SHA::sha256_hex($_[0]) }
sub err_of { my ($code) = @_; eval { $code->(); 1 } and return; my $e = $@; return ref $e ? $e : undef }

# A pin of the shape the builder made before the retirement (every profile) and of the
# shape it makes now (audit, node-cnh, node-builder).
sub make_pin {
    my ($pin, @profiles) = @_;
    my $sums = '';
    for my $p (@profiles) {
        my %c = (bzImage => "kernel-$pin-$p", initrd => "initrd-$pin-$p");
        spit("$res/nixos/$pin/$p/$_", $c{$_}) for keys %c;
        my %b = (built_at => '2026-11-01T00:00:00Z', pin => $pin, profile => $p, init => '/x',
                 sha256 => { map { $_ => sha($c{$_}) } keys %c }, size => { map { $_ => length $c{$_} } keys %c });
        spit("$res/nixos/$pin/$p/boot.json", JSON::PP->new->canonical->encode(\%b));
        $sums .= sha($c{bzImage}) . "  $p/bzImage\n" . sha($c{initrd}) . "  $p/initrd\n";
    }
    spit("$res/nixos/$pin/SHA256SUMS", $sums);
}
my @old = qw(audit node-base node-builder node-cnh node-converged);
my @new = qw(audit node-builder node-cnh);
make_pin('pin-old',  @old);
make_pin('pin-old2', @old);
make_pin('pin-new',  @new);
spit("$res/nixos/latest", "pin-new\n");

my $ob   = HPS::Onboard->new(registry => $reg, resources => $res, logger => sub { });
my $pins = HPS::Pins->new(registry => $reg, resources => $res, logger => sub { });

# --- records shaped like today's: an s1 node on a converged pin, a DEFAULT host, a
# container host, and a host on the starter whose way back names the converged pin ----
sub host {
    my ($mac, @kv) = @_;
    $reg->host_set($mac, @$_) for @kv;
}
host('52:54:00:b3:7c:0d', [ TYPE => 'SCH' ], [ HOST_PROFILE => 'CONVERGED' ], [ PROFILE => 'CONVERGED' ],
     [ os_id => 'x86_64:nixos:26.05' ], [ system_pin => 'pin-old' ], [ STATE => 'NETWORK_BOOT' ], [ HOSTNAME => 'sch-001' ]);
host('52:54:00:00:00:02', [ TYPE => 'TCH' ], [ HOST_PROFILE => 'DEFAULT' ], [ PROFILE => 'DEFAULT' ],
     [ os_id => 'x86_64:nixos:26.05' ], [ system_pin => 'pin-old' ], [ STATE => 'NETWORK_BOOT' ], [ HOSTNAME => 'tch-009' ]);
host('52:54:00:41:28:80', [ TYPE => 'CNH' ], [ HOST_PROFILE => 'CONTAINER_HOST' ], [ PROFILE => 'CONTAINER_HOST' ],
     [ os_id => 'x86_64:nixos:26.05' ], [ system_pin => 'pin-old' ], [ STATE => 'NETWORK_BOOT' ], [ HOSTNAME => 'cnh-001' ]);
host('38:ea:a7:36:03:d8', [ TYPE => 'SCH,TCH' ], [ HOST_PROFILE => 'STARTER' ], [ PROFILE => 'STARTER' ],
     [ os_id => 'x86_64:nixos:26.05' ], [ STATE => 'NETWORK_BOOT' ], [ HOSTNAME => 'sch-002' ],
     [ boot_mode_previous => { HOST_PROFILE => 'CONVERGED', PROFILE => 'CONVERGED', os_id => 'x86_64:nixos:26.05',
                               system_pin => 'pin-old', at => '2026-11-27 10:00:00 UTC' } ]);
my ($S1, $DEF, $CNH, $DL) = qw(525400b37c0d 525400000002 525400412880 38eaa73603d8);

# --- reading the records ----------------------------------------------------------------
{
    my $s = $ob->show($S1);
    is($s->{identity}{HOST_PROFILE}, 'CONVERGED', 'show: a CONVERGED record is read');
    is($s->{identity}{system_pin}, 'pin-old', 'show: its pin');
    is($ob->show($DEF)->{identity}{HOST_PROFILE}, 'DEFAULT', 'show: a DEFAULT record is read');
    my @all = $ob->list_all;
    is(scalar @all, 4, 'list --all: every host is listed');
    ok(!(grep { !defined $_->{state} } @all), 'list --all: each has its state');
}

# --- hps-pins list and verify, with pins that hold node-converged and node-base ----------
{
    my %row = map { $_->{pin} => $_ } $pins->list;
    is_deeply($row{'pin-old'}{profiles}, \@old, 'pins list: the old pin shows its five profiles');
    is_deeply($row{'pin-new'}{profiles}, \@new, 'pins list: the new pin shows three');
    is_deeply($row{'pin-old'}{hosts}, [ $DL, $DEF, $CNH, $S1 ], 'pins list: the old pin names the hosts that hold it, the way back included')
        or diag explain $row{'pin-old'}{hosts};
    my $v = $pins->verify_pin('pin-old');
    ok($v->{ok}, 'pins verify: a pin with node-converged and node-base verifies') or diag explain $v;
    ok($pins->verify_pin('pin-new')->{ok}, 'pins verify: a pin without them verifies');
    ok(scalar(grep { /boot_mode_previous of $DL/ } @{ $row{'pin-old'}{protected} }), 'the way back protects the old pin');
    my $e = err_of(sub { $pins->delete('pin-old') });
    ok($e, 'pins delete: refuses a pin that records still name');
}

# --- the way back reads the CONVERGED record and restores it ------------------------------
{
    my $r = $ob->boot_mode($DL, { mode => 'pinned', dry_run => 1 });
    my %ch = map { $_->{key} => $_ } @{ $r->{changes} };
    is($ch{HOST_PROFILE}{new}, 'CONVERGED', 'boot-mode --pinned: the recorded CONVERGED is restored');
    is($ch{system_pin}{new}, 'pin-old', 'boot-mode --pinned: with its pin');
    $r = $ob->boot_mode($DL, { mode => 'pinned' });
    is($reg->host_get($DL, 'HOST_PROFILE'), 'CONVERGED', 'boot-mode --pinned: written');
    is($reg->host_get($DL, 'system_pin'), 'pin-old', 'boot-mode --pinned: pin written');
    ok(!$reg->host_exists($DL, 'boot_mode_previous'), 'boot-mode --pinned: the record is gone');
}

# --- a move to a pin built without the host's image is refused, writes nothing -----------
sub refused_no_image {
    my ($what, $img, $code, $mac) = @_;
    my $pin_before = $reg->host_get($mac, 'system_pin');
    my $e = err_of($code);
    is($e && $e->kind, 'refused', "$what: refused");
    like($e && $e->message, qr/has no \Q$img\E image/, "$what: names the missing image");
    is($reg->host_get($mac, 'system_pin'), $pin_before, "$what: nothing written");
}
refused_no_image('repin of a CONVERGED host to a new pin', 'node-converged',
    sub { $ob->repin($S1, { pin => 'pin-new' }) }, $S1);
refused_no_image('repin of a DEFAULT host to a new pin', 'node-base',
    sub { $ob->repin($DEF, { pin => 'pin-new' }) }, $DEF);
{
    my $r = $ob->repin($S1, { pin => 'pin-old2' });
    is($r->{to}, 'pin-old2', 'repin of a CONVERGED host to an older pin that holds the image: allowed');
    $r = $ob->repin($CNH, { pin => 'pin-new' });
    is($r->{to}, 'pin-new', 'repin of a container host to a new pin: allowed');
}

# the way back with a record that names a pin without the image
{
    $reg->host_set($DEF, 'HOST_PROFILE', 'STARTER');
    $reg->host_set($DEF, 'PROFILE', 'STARTER');
    $reg->host_unset($DEF, 'system_pin');
    $reg->host_set($DEF, 'boot_mode_previous', { HOST_PROFILE => 'DEFAULT', PROFILE => 'DEFAULT', os_id => 'x86_64:nixos:26.05',
                                                  system_pin => 'pin-new', at => '2026-11-27 10:00:00 UTC' });
    my $e = err_of(sub { $ob->boot_mode($DEF, { mode => 'pinned' }) });
    is($e && $e->kind, 'refused', 'boot-mode --pinned to a pin without node-base: refused');
    like($e && $e->message, qr/unusable.*no node-base image/, '... and says why');
    is($reg->host_get($DEF, 'HOST_PROFILE'), 'STARTER', '... nothing written');
    # a host with no record and --pin: it boots CONVERGED, so the pin must hold that image
    $reg->host_unset($DEF, 'boot_mode_previous');
    $e = err_of(sub { $ob->boot_mode($DEF, { mode => 'pinned', pin => 'pin-new' }) });
    is($e && $e->kind, 'refused', 'boot-mode --pinned --pin of a new pin for a host with no record: refused');
    like($e && $e->message, qr/no node-converged image/, '... CONVERGED is the default there');
    my $r = $ob->boot_mode($DEF, { mode => 'pinned', pin => 'pin-old' });
    is($r->{to}, 'pinned', '... and a pin that holds it is accepted');
}

# --- the map of host profile to image: Perl and the boot function agree --------------------
{
    my %want = (CONVERGED => 'node-converged', CONTAINER_HOST => 'node-cnh', BUILDER => 'node-builder', DEFAULT => 'node-base');
    for my $p (sort keys %want) {
        is(HPS::Onboard->image_for_profile($p), $want{$p}, "image_for_profile $p");
        my $out = qx(bash -c 'source "$Bin/../lib/functions.d/nixos-boot-functions.sh" 2>/dev/null; nixos_image_profile $p');
        chomp $out;
        is($out, $want{$p}, "nixos_image_profile $p agrees");
    }
    ok(!defined HPS::Onboard->image_for_profile('STARTER'), 'STARTER has no image');
    ok(!defined HPS::Onboard->image_for_profile('ODD'), 'an unknown profile has none');
}

done_testing;
