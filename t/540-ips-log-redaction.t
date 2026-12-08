#!/usr/bin/env perl
# The redaction of the node script bootstrap/scripts/ips-log (bash) and of bin/hps-log (HPS::Log::is_secret) is one rule: on a fixture of
# lines of every shape the rule names and of the near misses, the script shows [redacted] exactly where HPS::Log::is_secret says secret.
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use HPS::Log;

my $script = "$Bin/../bootstrap/scripts/ips-log";
plan skip_all => 'bash is needed' unless -x '/bin/bash' || -x '/usr/bin/bash';

my $hex64 = 'ab' x 32;
my @fixture = (
    'Dec  8 09:00:00 h [ips] lighttpd: started',
    'Dec  8 09:00:01 h [ips] lighttpd: -----BEGIN PRIVATE KEY-----',
    'Dec  8 09:00:01 h [ips] lighttpd: -----BEGIN CERTIFICATE-----',
    'Dec  8 09:00:01 h [ips] lighttpd: -----BEGIN-----',
    'Dec  8 09:00:02 h [ips] hps: operator hpsop_a1B2c3 called',
    'Dec  8 09:00:02 h [ips] hps: hpsop_ alone',
    "Dec  8 09:00:03 h [ips] hps: digest $hex64",
    'Dec  8 09:00:03 h [ips] hps: digest ' . ('c' x 63),
    'Dec  8 09:00:03 h [ips] hps: digest ' . ('D' x 70),
    'Dec  8 09:00:04 h [ips] hps: api_key=abc',
    'Dec  8 09:00:04 h [ips] hps: ssh_key loaded',
    'Dec  8 09:00:04 h [ips] hps: key loaded',
    'Dec  8 09:00:04 h [ips] hps: key_x loaded',
    'Dec  8 09:00:04 h [ips] hps: x_key loaded',
    'Dec  8 09:00:04 h [ips] hps: x_key_y loaded',
    'Dec  8 09:00:04 h [ips] hps: keys and monkey and xkey and keyboard',
    'Dec  8 09:00:05 h [ips] hps: Token expired',
    'Dec  8 09:00:05 h [ips] hps: my_token_value',
    'Dec  8 09:00:05 h [ips] hps: PASSWORD rejected',
    'Dec  8 09:00:05 h [ips] hps: passwd file',
    'Dec  8 09:00:05 h [ips] hps: credentials missing',
    'Dec  8 09:00:05 h [ips] hps: PSK set',
    'Dec  8 09:00:05 h [ips] hps: psks and gypsk',
    'Dec  8 09:00:05 h [ips] hps: private network',
    'Dec  8 09:00:05 h [ips] hps: privkey path',
    'Dec  8 09:00:05 h [ips] hps: secrets dir',
    'Dec  8 09:00:06 h [ips] hps: cannot open /srv/hps-resources/certs: No such file or directory',
    'Dec  8 09:00:06 h [ips] hps: (server.c.1234) opening errorlog failed',
    'Dec  8 09:00:06 h [ips] hps: ssl.pemfile = "/srv/x.pem"',
    'Dec  8 09:00:07 h [ips] hps: tab-and-punctuation: a=b, c=d; e:f',
);

my $root = tempdir('ipslog.XXXXXX', DIR => $ENV{TMPDIR} // '/tmp', CLEANUP => 1);
my $state = "$root/state";
make_path("$state/srv/hps-log/ips/p");
open(my $fh, '>', "$state/srv/hps-log/ips/p/2026-12-08.log") or die;
print {$fh} "$_\n" for @fixture;
close $fh;
mkdir "$root/persist";

local $ENV{HPS_PERSIST}              = "$root/persist";
local $ENV{HPS_IPS_DIR}              = $state;
local $ENV{HPS_IPSCMD_STATE_MOUNTED} = 1;
local $ENV{HPS_IPS_STORAGE_CONF}     = "$root/none";
my $out = qx{bash '$script' --program p --lines 500 2>&1};
is($? >> 8, 0, 'the script reads the fixture');
my @lines = split /\n/, $out;
my $i = 0;
$i++ while $i < @lines && $lines[$i] !~ /\A== ips\/p/;
ok($i < @lines, 'the section of the program is there');
shift @lines for 0 .. $i;
shift @lines if @lines && $lines[0] =~ /\A\(from the newest/;
is(scalar @lines, scalar @fixture, 'one output line for each fixture line');
my ($hit, $miss) = (0, 0);
for my $n (0 .. $#fixture) {
    my $want = HPS::Log::is_secret($fixture[$n]) ? '[redacted]' : $fixture[$n];
    $want eq '[redacted]' ? $hit++ : $miss++;
    is($lines[$n], $want, "agrees with HPS::Log::is_secret: $fixture[$n]");
}
cmp_ok($hit, '>=', 10, "the fixture has lines the rule withholds ($hit)");
cmp_ok($miss, '>=', 8, "and lines it shows ($miss)");
done_testing;
