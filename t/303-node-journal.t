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
