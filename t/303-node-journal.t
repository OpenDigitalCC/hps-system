#!/usr/bin/env perl
# hps-node journal <host> <unit> [--lines N] [--json]: the node's read-only node-journal script
# through the runner. Library on the fake runner; CLI on the hps-run stand-in. The unit and --lines
# are checked on the IPS as the node script checks them (node-manager/nixos-26/scripts/node-journal);
# nothing is written to the registry.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use File::Temp qw(tempdir);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use HPS::Node;
use HPS::Keysafe;
use HPS::Log;

my $mac = $StorageFixture::MAC;

sub node {
    my (%o) = @_;
    my $f = StorageFixture::setup(ce => $o{ce});
    my $storage = $f->{mk}->();
    my $n = HPS::Node->new(host => 'sch-001', registry => $f->{reg}, storage => $storage, runner => $f->{ce},
        logger => sub { });
    return ($n, $f);
}
sub calls { my ($f) = @_; return [ map { join ' ', $_->{script}, @{ $_->{args} } } $f->{ce}->calls ] }
sub kind_of { my ($c) = @_; eval { $c->(); 1 } and return 'no error'; return ref $@ ? $@->kind : "plain: $@" }

# the node script's own limits, read from it
open(my $fh, '<', "$Bin/../node-manager/nixos-26/scripts/node-journal") or die;
my $script = do { local $/; <$fh> };
close $fh;
like($script, qr/^CAP=500$/m, 'the node script caps --lines at 500');
like($script, qr/\^\[A-Za-z0-9\@:_\.-\]\+\$/, 'and takes unit names of [A-Za-z0-9@:_.-] only');
unlike($script, qr/ALLOWED_UNITS|unit allowlist|case "\$UNIT"/i, 'and has no unit allowlist');

# --- the call: one node-journal call with the unit, nothing else
{
    my ($n, $f) = node();
    my $r = $n->journal(unit => 'libvirt-guests.service');
    is($r->{rc}, 0, 'journal: 0');
    is_deeply(calls($f), ['node-journal libvirt-guests.service'], 'one call: node-journal <unit>');
    is($r->{stdout}, "out of node-journal\n", 'the node output is kept');
    ok(!$r->{absent}, 'a node that answers is not absent');
}
{
    my ($n, $f) = node();
    $n->journal(unit => 'libvirtd', lines => 50);
    is_deeply(calls($f), ['node-journal libvirtd --lines 50'], '--lines is passed as the node script takes it');
}
{
    my ($n, $f) = node();
    $n->journal(unit => 'a@b:c_d.e-f');
    $n->journal(unit => 'x' x 64, lines => 500);
    $n->journal(unit => 'u', lines => 1);
    is(scalar(@{ calls($f) }), 3, 'the node script\'s allowed characters, 64 characters, lines 1 and 500 pass');
}

# --- what the node would refuse never leaves the IPS
for my $bad ('', '-f', '--lines', 'a b', 'a;b', 'a/b', '../x', 'a`b`', 'a$b', "a\nb", 'a|b', 'x' x 65, 'a*', 'é') {
    my ($n, $f) = node();
    is(kind_of(sub { $n->journal(unit => $bad) }), 'usage', "unit '" . ($bad =~ s/\n/\\n/gr) . "' is refused as usage");
    is(scalar(@{ calls($f) }), 0, '... and no node call is made');
}
for my $bad (0, 501, 1000, -1, 'x', '1.5', '', '5 ', '0x10') {
    my ($n, $f) = node();
    is(kind_of(sub { $n->journal(unit => 'libvirtd', lines => $bad) }), 'usage', "--lines '$bad' is refused as usage");
    is(scalar(@{ calls($f) }), 0, '... and no node call is made');
}
{
    my ($n) = node();
    is(kind_of(sub { $n->journal() }), 'usage', 'no unit is usage');
}

# --- redaction: the rule of hps-log (HPS::Log::is_secret), applied on the IPS to every line
{
    my $hex  = 'ab' x 32;
    my $raw  = join "\n", 'Started libvirt-guests.service.', "pool key $hex loaded", 'api_key=abc in env',
        'hpsop_Abcdef123456 used', '-----BEGIN OPENSSH PRIVATE KEY-----', 'Key type asymmetric registered',
        'monkeys and keys are fine', 'last line without newline';
    my ($n, $f) = node(ce => { out => { 'node-journal' => "$raw" } });
    my $r = $n->journal(unit => 'libvirtd');
    my @l = split /\n/, $r->{stdout};
    is($l[0], 'Started libvirt-guests.service.', 'a plain line is kept');
    is_deeply([ @l[1 .. 4] ], [ ('[redacted]') x 4 ], 'hex digits, a secret-named value, a token, a PEM marker are hidden');
    is($l[5], 'Key type asymmetric registered', 'prose that mentions "Key" with no value is shown (was hidden by the wide rule)');
    is($l[6], 'monkeys and keys are fine', 'words that only contain "key" are kept');
    is($l[7], 'last line without newline', 'the last line is kept');
    unlike($r->{stdout}, qr/\Q$hex\E|api_key|hpsop_|BEGIN/, 'no hidden text is in the output');
    is($r->{redacted}, 4, 'the count of hidden lines is returned');
    is($r->{stdout} =~ /\n\z/ ? 1 : 0, 0, 'a missing final newline stays missing');
}
{
    my $hex = 'cd' x 32;
    my ($n) = node(ce => { rc => { 'node-journal' => 1 }, err => { 'node-journal' => "journalctl: password $hex\nplain error\n" }, out => { 'node-journal' => '' } });
    my $r = $n->journal(unit => 'libvirtd');
    is($r->{stderr}, "[redacted]\nplain error\n", 'stderr passes the same rule');
}
{
    my $fn = \&HPS::Log::is_secret_line;
    my ($n) = node(ce => { out => { 'node-journal' => "x\n" } });
    my $called = 0;
    no warnings 'redefine';
    local *HPS::Log::is_secret_line = sub { $called++; $fn->(@_) };
    $n->journal(unit => 'libvirtd');
    ok($called, 'the rule is the function of HPS::Log, not a second copy');
}
# the rule itself: prose that names a secret word is shown; a secret-named value is withheld
{
    my @shown = (
        'bootstrap-ips-prepare: refusing to start: port 80 is held by another machine; a Tang key server is moved with key-server-setup --port N',
        '[state-key] open and mounted at /var/lib/hps-ips',
        'key server http://10.0.0.1:7500 answers',
        'the private network is up',
        'no token was needed',
        'code=123456',
    );
    for my $l (@shown) {
        is(HPS::Log::is_secret_line($l), 0, "shown: $l");
    }
    is(HPS::Log::is_secret('code=123456'), 0, 'a pairing line code=NNNNNN is not withheld by the old rule either (unchanged)');
    my @hidden = ('token=abc', 'TOKEN: abc', 'api_token = abc', '{"password": "x"}', 'psk=abcd', 'key=abcd',
        'enc_key: abcd', 'private_key=abcd', '-----BEGIN OPENSSH PRIVATE KEY-----', '-----BEGIN CERTIFICATE-----',
        'credential=abcd', 'unit started with secret=1 now', 'hpsop_Abc123', 'x ' . ('0f' x 32));
    for my $l (@hidden) {
        is(HPS::Log::is_secret_line($l), 1, "withheld: " . ($l =~ s/abcd|abc|x"/<v>/gr));
    }
    is(HPS::Log::is_secret_line(''), 0, 'an empty line is shown');
    is(HPS::Log::is_secret('key server answers'), 1, 'HPS::Log::is_secret (hps-log) is unchanged: the bare word is still withheld there');
}

# --- the node script's failure and a missing script
{
    my ($n, $f) = node(ce => { rc => { 'node-journal' => 1 }, err => { 'node-journal' => "journalctl: boom\n" }, out => { 'node-journal' => '' } });
    my $r = $n->journal(unit => 'libvirtd');
    is($r->{rc}, 1, 'the node script failing is rc 1');
    ok(!$r->{absent}, '... and is not "absent"');
}
{
    my ($n) = node(ce => { rc => { 'node-journal' => 1 }, err => { 'node-journal' => "ctrl-exec: script 'node-journal' is not allowed\n" }, out => { 'node-journal' => '' } });
    my $r = $n->journal(unit => 'libvirtd');
    ok($r->{absent}, 'a refused script is "absent": the image has no node-journal');
}

# --- nothing is written
{
    my ($n, $f) = node();
    my $before = join ',', map { "$_" } sort $f->{reg}->host_list_all;
    my @keys0 = sort { $a cmp $b } map { ref $_ ? $_->[0] : $_ } $f->{reg}->host_list($mac);
    $n->journal(unit => 'libvirtd', lines => 10);
    my @keys1 = sort { $a cmp $b } map { ref $_ ? $_->[0] : $_ } $f->{reg}->host_list($mac);
    is_deeply(\@keys1, \@keys0, 'no registry key of the host changed');
    is(join(',', map { "$_" } sort $f->{reg}->host_list_all), $before, 'no host appeared');
    ok(!(grep { /_last\z/ } @keys1), 'no *_last record');
}

# --- the CLI, on the hps-run stand-in
{
    my $f   = StorageFixture::setup();
    my $tmp = tempdir(CLEANUP => 1);
    StorageFixture::write_hps_run_shim("$tmp/hps-run");
    local $ENV{HPS_CONFIG_BASE}     = $f->{base};
    local $ENV{HPS_SYSTEM_REGISTRY} = "$f->{base}/system.db";
    local $ENV{HPS_RUN_CMD}         = "$tmp/hps-run";
    local $ENV{HPS_NODE_NO_SYSLOG}  = 1;
    local $ENV{SHIM_DIR}            = $tmp;
    my $cli = sub {
        my @cmd = ($^X, "-I$Bin/../lib/perl", "$Bin/../bin/hps-node", @_);
        my $out = qx(@cmd 2>$tmp/stderr);
        return ($? >> 8, $out);
    };
    my ($rc, $out) = $cli->('journal');
    is($rc, 2, 'CLI: no host: usage');
    ($rc) = $cli->('journal', 'sch-001');
    is($rc, 2, 'CLI: no unit: usage');
    ($rc) = $cli->('journal', 'sch-001', 'a', 'b');
    is($rc, 2, 'CLI: two units: usage');
    ($rc) = $cli->('journal', 'sch-001', '-f');
    is($rc, 2, 'CLI: a unit that looks like an option: usage');
    ($rc) = $cli->('journal', 'sch-001', 'libvirtd', '--lines', '501');
    is($rc, 2, 'CLI: --lines 501: usage');
    ($rc) = $cli->('journal', 'nosuch', 'libvirtd');
    is($rc, 4, 'CLI: unknown host: not found');
    unlink "$tmp/args";
    ($rc, $out) = $cli->('journal', 'sch-001', 'libvirt-guests.service', '--lines', '20');
    is($rc, 0, 'CLI: 0');
    is($out, "node says hi\n", 'CLI prints the node output');
    like(slurp("$tmp/args"), qr/node-journal libvirt-guests\.service --lines 20/, 'CLI made the node call');
    ($rc, $out) = $cli->('journal', 'sch-001', 'libvirtd', '--json');
    is($rc, 0, 'CLI --json: 0');
    my $j = decode_json($out);
    is($j->{unit}, 'libvirtd', 'CLI --json: unit');
    is_deeply($j->{lines}, ['node says hi'], 'CLI --json: lines');
    {
        my $hex = 'ef' x 32;
        local $ENV{FAKE_JOURNAL_OUT} = "fine line\nkey $hex here\nsecret=1";
        ($rc, $out) = $cli->('journal', 'sch-001', 'libvirtd');
        is($out, "fine line\n[redacted]\n[redacted]\n", 'CLI text: hidden lines print as [redacted]');
        ($rc, $out) = $cli->('journal', 'sch-001', 'libvirtd', '--json');
        $j = decode_json($out);
        is_deeply($j->{lines}, ['fine line', '[redacted]', '[redacted]'], 'CLI --json: hidden lines are [redacted]');
        is($j->{redacted}, 2, 'CLI --json: the count');
        unlike($out, qr/\Q$hex\E/, 'CLI --json: the digits are not in the output');
    }
    local $ENV{FAKE_NODE_EXIT} = 1;
    ($rc) = $cli->('journal', 'sch-001', 'libvirtd');
    is($rc, 1, 'CLI: the node script failing is exit 1');
    local $ENV{FAKE_RUN_RC} = 1;
    ($rc) = $cli->('journal', 'sch-001', 'libvirtd');
    is($rc, 1, 'CLI: a host that does not answer is exit 1');
    like(slurp("$tmp/stderr"), qr/no registered agent|node-journal|hps-node/, 'CLI: and says so');
}

sub slurp { open(my $fh, '<', $_[0]) or return ''; local $/; my $t = <$fh>; close $fh; return $t }

done_testing;
