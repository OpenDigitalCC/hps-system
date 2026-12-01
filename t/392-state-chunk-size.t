#!/usr/bin/env perl
# The chunk of the copy of the IPS state (docs/STATE.md, "Pack"): ctrl-exec refuses a run whose
# input is over 1,048,576 bytes, a chunk is sent as base64, so the default chunk is 512 KiB raw
# (about 700 KiB of base64), make_pack refuses a chunk_size over 700,000, and a full-size chunk of a
# stream bigger than one chunk goes through in-process receivers whole.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Digest::SHA qw(sha256);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::State;
use HPS::State::Receive;

local $ENV{HPS_STATE_NO_SYSLOG} = 1;
my $TMP = tempdir(CLEANUP => 1);
my $CE_LIMIT = 1_048_576;

sub spit {
    my ($p, $t) = @_;
    make_path($p =~ s{/[^/]+\z}{}r);
    open(my $fh, '>:raw', $p) or die "$p: $!";
    print {$fh} $t;
    close $fh;
    chmod 0664, $p;
}

# Bytes that do not compress: a chain of digests.
sub noise {
    my ($n) = @_;
    my ($out, $d) = ('', 'seed');
    while (length $out < $n) { $d = sha256($d); $out .= $d }
    return substr($out, 0, $n);
}

my $src = "$TMP/src";
spit("$src/hps-config/GENERATION", "5\n");
spit("$src/hps-config/system.db/ACTIVE_CLUSTER.json", "\"lab\"\n");
spit("$src/hps-config/big.bin", noise(3 * 1024 * 1024 + 123));

is(HPS::State::CHUNK_SIZE, 512 * 1024, 'the default chunk is 512 KiB');

# --- the limit ----------------------------------------------------------------------------
for my $bad (700_001, 1024 * 1024, 786_433, 0, 'x') {
    my $r = eval { HPS::State::make_pack(root => $src, chunk_size => $bad, tmpdir => $TMP); 1 };
    ok(!$r && $@ =~ /chunk_size must be 1 to 700000 bytes/, "chunk_size $bad is refused");
}
{
    my $p = eval { HPS::State::make_pack(root => $src, chunk_size => 700_000, tmpdir => $TMP) };
    ok($p, 'chunk_size 700000 is accepted');
    $p->{cleanup}->() if $p;
}

# --- what goes over the channel --------------------------------------------------------------
my $recv = "$TMP/recv";
my ($largest, $chunks_sent) = (0, 0);
my $send = sub {
    my ($action, $args, $input) = @_;
    if ($action eq 'chunk') {
        $chunks_sent++;
        $largest = length $input if length $input > $largest;
    }
    my $r = HPS::State::Receive::receive($recv, $action, $args, $input);
    return { ok => $r->{ok}, text => $r->{text} };
};
my $res = HPS::State::push(root => $src, sender => 'ips-a', send => $send, tmpdir => $TMP);
ok($res->{ok}, 'a push with the default chunk size is accepted') or diag $res->{text};
cmp_ok($chunks_sent, '>=', 6, 'a stream of over 3 MiB is cut into several chunks');
cmp_ok($largest, '<=', 700_000, 'the largest input sent is under 700,000 bytes of base64');
cmp_ok($largest, '<', $CE_LIMIT, 'the largest input sent is under the 1,048,576 bytes ctrl-exec accepts');
cmp_ok($largest, '>', 600_000, '... and a full chunk is near 700,000: the test exercised the largest size');

# The biggest chunk make_pack allows is under the limit too.
my $big = HPS::State::make_pack(root => $src, chunk_size => 700_000, tmpdir => $TMP);
my $enc = length MIME::Base64::encode_base64('x' x 700_000, '');
cmp_ok($enc, '<', $CE_LIMIT, '700,000 raw bytes are under 1,048,576 as base64');
$big->{cleanup}->();

# The receiver still takes a chunk of up to 1 MiB decoded.
{
    my $r2 = "$TMP/recv2";
    my $b = HPS::State::Receive::receive($r2, 'begin', [ 9, 1, 'a' x 64, 'b' x 64 ], '');
    ok($b->{ok}, 'begin');
    my $c = HPS::State::Receive::receive($r2, 'chunk', [ 9, 0 ], MIME::Base64::encode_base64('y' x (1024 * 1024), ''));
    ok($c->{ok}, 'the receiver accepts a chunk of 1 MiB decoded') or diag $c->{text};
}

done_testing;
