#!/usr/bin/env perl
# The host key boot_console: settable through hps-onboard (assign --host-key, set-key)
# with a strict pattern, and in the registry key catalogue.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Registry;
use HPS::Registry::Keys;
use HPS::Onboard;

my $base = tempdir(CLEANUP => 1);
local $ENV{HPS_CONFIG_BASE}         = $base;
local $ENV{HPS_SYSTEM_REGISTRY}     = "$base/system.db";
local $ENV{HPS_ONBOARD_NETCONF_CMD} = '';
my $reg = HPS::Registry->new;
make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts");
$reg->system_set('ACTIVE_CLUSTER', 'lab');

my ($h1, $h2) = map { sprintf '52:54:00:00:02:%02x', $_ } 1 .. 2;
$reg->host_set($_, 'STATE', 'INSTALLED') for ($h1, $h2);
my $ob = HPS::Onboard->new(registry => $reg);
sub err_of { my ($code) = @_; eval { $code->(); 1 } and return; return ref $@ ? $@ : undef }

for my $good (qw(ttyS0 ttyS1 ttyS2 ttyS3)) {
    $ob->set_key($h1, ["boot_console=$good"]);
    is($reg->host_get($h1, 'boot_console'), $good, "set-key accepts $good");
}
like($ob->set_key($h1, ['boot_console=ttyS0'])->{notes}[0], qr/reboot the node/, 'the note says a reboot is needed');

# nothing that could carry a second kernel argument, a quote, a baud suffix or another device
for my $bad ('ttyS4', 'ttyS', 'ttyS10', 'tty0', 'ttyS0,115200', 'ttyS0 quiet', 'ttyS0 ', ' ttyS0', "ttyS0\n", "ttyS0\nconsole=tty0",
             'ttyS0"', "ttyS0'", 'TTYS0', '/dev/ttyS0', 'ttyS0;x', 'ttyS0%20x', '') {
    my $e = err_of(sub { $ob->set_key($h2, ["boot_console=$bad"]) });
    is($e && $e->kind, 'usage', "refused: " . ($bad =~ s/\n/\\n/gr));
    like($e && $e->message, qr/boot_console: value .* must be ttyS0, ttyS1, ttyS2 or ttyS3/s, '  specific message');
}
ok(!$reg->host_exists($h2, 'boot_console'), 'a refused value writes nothing');

my $e = err_of(sub { $ob->set_key($h2, ['bogus=1']) });
like($e && $e->message, qr/allowed: boot_bridge, boot_console/, 'the allowlist names the key');

my $row = HPS::Registry::Keys::lookup('host', 'boot_console');
is($row && $row->{type}, 'string', 'the key is in the catalogue as a host key');
my $md = do { local $/; open my $fh, '<', "$Bin/../docs/REGISTRY-KEYS.md" or die $!; <$fh> };
like($md, qr/^\| `boot_console` \| `string` \| hps-onboard/m, 'docs/REGISTRY-KEYS.md lists the key');

done_testing;
