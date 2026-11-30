#!/usr/bin/env perl
# Labels on hosts (docs/TENANTS.md, "Labels"): the label syntax, the matching rule, the labels the audit derives
# from what it already records (the PCI list: gpu), the operator verbs (hps-onboard label-add, label-remove,
# labels) in process and on the command line, that an audit label cannot be removed, the events, and the audit
# path (bin/hps-audit-labels).
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Registry;
use HPS::Onboard;
use HPS::Labels;
use HPS::Log;

#--- the syntax
{
    my @good = ('gpu', 'nvme', 'location=rack-a', 'a', 'a-b-c', 'gpu=a100', 'zone=1', 'x=0.5_y-z', 'a' . ('b' x 31), 'a=' . ('1' x 32));
    ok(HPS::Labels::valid($_), "valid: $_") for @good;
    my @bad = ('', 'GPU', '1gpu', '-gpu', 'gpu=', '=a', 'gpu==a', 'gpu=A', 'gpu=-a', 'gpu=.a', 'gpu=a b', 'gp u', 'gpu=a=b', "gpu\n", "gpu=a\n", 'a' . ('b' x 32), 'a=' . ('1' x 33),
        'gpu;id', 'gpu$x', 'gpu/x', '../gpu', 'gpu_x', 'gpu:a');
    ok(!HPS::Labels::valid($_), 'not valid: ' . ($_ =~ s/\n/\\n/gr)) for @bad;
    ok(!HPS::Labels::valid(undef), 'not valid: undef');
    ok(!HPS::Labels::valid(['gpu']), 'not valid: a list');
    ok(!HPS::Labels::valid({}), 'not valid: an object');
    is(HPS::Labels::name('location=rack-a'), 'location', 'name of a name=value label');
    is(HPS::Labels::name('gpu'), 'gpu', 'name of a name label');
}

#--- the matching rule
{
    my @have = ('gpu=a100', 'location=rack-a', 'nvme');
    ok(HPS::Labels::matches('gpu', \@have), 'name matches name=value');
    ok(HPS::Labels::matches('nvme', \@have), 'name matches name');
    ok(HPS::Labels::matches('gpu=a100', \@have), 'name=value matches exactly that');
    ok(!HPS::Labels::matches('gpu=h100', \@have), 'name=value does not match another value');
    ok(!HPS::Labels::matches('nvme=x', \@have), 'name=value does not match the bare name');
    ok(!HPS::Labels::matches('location=rack-b', \@have), 'another place');
    ok(!HPS::Labels::matches('gp', \@have), 'a prefix of a name is not a match');
    ok(!HPS::Labels::matches('gpu-big', \@have), 'a longer name is not a match');
    ok(!HPS::Labels::matches('ssd', \@have), 'a label the set does not have');
    ok(!HPS::Labels::matches('gpu', []), 'nothing in the set');
    ok(!HPS::Labels::matches('Gpu', \@have), 'not a label at all');
    ok(HPS::Labels::matches('gpu', ['gpu']), 'name matches itself');
    ok(!HPS::Labels::matches('gpu=a100', ['gpu']), 'name=value is not met by a bare name');
    is_deeply([ HPS::Labels::missing([ 'gpu', 'ssd', 'nvme', 'zone=1' ], \@have) ], [ 'ssd', 'zone=1' ], 'missing: the needs not met, in order');
    is_deeply([ HPS::Labels::union([ 'b', 'a' ], ['b', 'c']) ], [ 'a', 'b', 'c' ], 'union: each once, sorted');
}

#--- derivation from the audit: only what the audit already records
my $NVIDIA = qq{04:00.0 "VGA compatible controller" "NVIDIA Corporation" "GA102 [GeForce RTX 3090]" -ra1 "ASUSTeK Computer Inc." "Device 87b3"} . qq{\n};
my $NVIDIA_K = qq{04:00.0 "VGA compatible controller" "NVIDIA Corporation" "GA102 [GeForce RTX 3090]" -ra1 "ASUSTeK Computer Inc." "Device 87b3" "nouveau"} . qq{\n};
my $COMPUTE = qq{41:00.0 "3D controller" "NVIDIA Corporation" "GH100 [H100 PCIe]" -ra1 "NVIDIA Corporation" "Device 1234"\n};
my $AMD = qq{0a:00.0 "Display controller" "Advanced Micro Devices, Inc. [AMD/ATI]" "Aldebaran/MI200 [Instinct MI250X]" -r02 "Advanced Micro Devices, Inc. [AMD/ATI]" "Device 0b0c"\n};
my $AMDVGA = qq{0b:00.0 "VGA compatible controller" "Advanced Micro Devices, Inc. [AMD/ATI]" "Navi 21 [Radeon RX 6900 XT]" -rc1 "Sapphire" "Device e438"\n};
my $ILO = qq{01:00.1 "VGA compatible controller" "Hewlett-Packard Company" "Integrated Lights-Out Standard Embedded Video" -r01 "Hewlett-Packard Company" "iLO4"\n};
my $MATROX = qq{0d:00.0 "VGA compatible controller" "Matrox Electronics Systems Ltd." "MGA G200eH" -r00 "Hewlett-Packard Company" "iLO4"\n};
my $ASPEED = qq{03:00.0 "VGA compatible controller" "ASPEED Technology, Inc." "ASPEED Graphics Family" -r41 "ASPEED Technology, Inc." "ASPEED Graphics Family"\n};
my $INTEL = qq{00:02.0 "VGA compatible controller" "Intel Corporation" "UHD Graphics 630" -r02 "Dell" "Device 0b1c"\n};
my $NVAUDIO = qq{04:00.1 "Audio device" "NVIDIA Corporation" "GA102 High Definition Audio Controller" -ra1 "ASUSTeK Computer Inc." "Device 87b3"\n};
my $NVBRIDGE = qq{00:01.0 "PCI bridge" "NVIDIA Corporation" "Bridge" -ra1\n};
my $HOSTBR = qq{00:00.0 "Host bridge" "Intel Corporation" "Xeon E7 v4 DMI2" -r01 "Dell" "Device 0000"\n};
{
    my $d = sub { return [ HPS::Labels::derive({ schema => 'hps-audit/1', pci => $_[0] }) ] };
    is_deeply($d->($NVIDIA), ['gpu'], 'an NVIDIA display device gives gpu');
    is_deeply($d->($NVIDIA_K), ['gpu'], 'lspci -k adds the driver column: still gpu');
    is_deeply($d->($COMPUTE), ['gpu'], 'a 3D controller of a GPU vendor gives gpu');
    is_deeply($d->($AMD), ['gpu'], 'an AMD/ATI display controller gives gpu');
    is_deeply($d->($AMDVGA), ['gpu'], 'an AMD/ATI VGA device gives gpu');
    is_deeply($d->($HOSTBR . $ILO), [], 'the iLO\'s own video gives nothing');
    is_deeply($d->($MATROX), [], 'the Matrox video of a BMC gives nothing');
    is_deeply($d->($ASPEED), [], 'the ASPEED video of a BMC gives nothing');
    is_deeply($d->($INTEL), [], 'an Intel display device is not decided on: nothing');
    is_deeply($d->($NVAUDIO . $NVBRIDGE), [], 'a device of the vendor that is not display class gives nothing');
    is_deeply($d->($HOSTBR . $ILO . $NVIDIA . $MATROX), ['gpu'], 'a BMC video and a GPU: gpu, once');
    is_deeply($d->($NVIDIA . $COMPUTE . $AMD), ['gpu'], 'several GPUs: gpu once');
    is_deeply($d->(''), [], 'an empty PCI list');
    is_deeply($d->("garbage\nnot a pci line\n"), [], 'text that is not an lspci list');
    is_deeply([ HPS::Labels::derive({ schema => 'hps-audit/1' }) ], [], 'an audit without a PCI list gives nothing (no guess)');
    is_deeply([ HPS::Labels::derive({ pci => { x => 1 } }) ], [], 'a PCI value that is not text gives nothing');
    is_deeply([ HPS::Labels::derive(undef) ], [], 'no audit gives nothing');
    is_deeply([ HPS::Labels::derive('x') ], [], 'a document that is not an object gives nothing');
    is(scalar(@HPS::Labels::AUDIT_RULES), 1, 'one rule: gpu (the hook takes more, each from a recorded fact)');
}

#--- the registry, the operator verbs
my $base = tempdir(CLEANUP => 1);
local $ENV{HPS_CONFIG_BASE}         = $base;
local $ENV{HPS_SYSTEM_REGISTRY}     = "$base/system.db";
local $ENV{HPS_ONBOARD_NETCONF_CMD} = '';
local $ENV{HPS_ONBOARD_NO_SYSLOG}   = 1;
local $ENV{ENVEXEC_CALLER_NAME}     = 'alice';
my $reg = HPS::Registry->new;
make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
my ($ga, $gb, $gc) = ('52:54:00:00:00:01', '52:54:00:00:00:02', '52:54:00:00:00:03');
my @LOG;
my $ob = HPS::Onboard->new(registry => $reg, logger => sub { push @LOG, "$_[0] $_[1]" });
for my $m ($ga, $gb, $gc) { $reg->host_set($m, 'STATE', 'NETWORK_BOOT') }
$reg->host_set($ga, 'HOSTNAME', 'node-a');
sub err_of { my ($code) = @_; eval { $code->(); 1 } and return; return ref $@ ? $@ : undef }

# the audit path: store_audit writes labels_audit and nothing else
{
    $reg->host_set($ga, 'audit', { schema => 'hps-audit/1', pci => $HOSTBR . $NVIDIA });
    is_deeply([ HPS::Labels::store_audit($reg, $ga) ], ['gpu'], 'store_audit returns the labels');
    is_deeply($reg->host_get_json($ga, 'labels_audit'), ['gpu'], 'and writes them as the host key labels_audit');
    ok(!$reg->host_exists($ga, 'labels'), 'the operator\'s key is not written');
    $reg->host_set($gb, 'audit', { schema => 'hps-audit/1', pci => $HOSTBR . $MATROX });
    is_deeply([ HPS::Labels::store_audit($reg, $gb) ], [], 'a host with no GPU: nothing');
    ok(!$reg->host_exists($gb, 'labels_audit'), 'and no key');
    is_deeply([ HPS::Labels::store_audit($reg, $gc) ], [], 'a host with no audit: nothing');
    ok(!$reg->host_exists($gc, 'labels_audit'), 'and no key');
    # a new audit derives again: the GPU is gone
    $reg->host_set($ga, 'audit', { schema => 'hps-audit/1', pci => $HOSTBR });
    HPS::Labels::store_audit($reg, $ga);
    ok(!$reg->host_exists($ga, 'labels_audit'), 'a new audit without the GPU removes the audit label');
    $reg->host_set($ga, 'audit', { schema => 'hps-audit/1', pci => $HOSTBR . $NVIDIA });
    HPS::Labels::store_audit($reg, $ga);
}

# list
{
    my $r = $ob->host_labels($ga);
    is_deeply([ @$r{qw(audit operator labels)} ], [ ['gpu'], [], ['gpu'] ], 'labels: the audit set shown apart');
    is($r->{mac}, '525400000001', 'with the normalised MAC');
    $r = $ob->host_labels($gb);
    is_deeply([ @$r{qw(audit operator labels)} ], [ [], [], [] ], 'a host with none');
    is($ob->host_labels('525400000001')->{mac}, '525400000001', 'a MAC without colons finds the host');
}

# add
{
    my $r = $ob->label_add($ga, 'location=rack-a');
    is_deeply([ @$r{qw(label changed audit)} ], [ 'location=rack-a', 1, 0 ], 'add: changed');
    is_deeply($reg->host_get_json($ga, 'labels'), ['location=rack-a'], 'stored as the host key labels');
    is_deeply($reg->host_get_json($ga, 'labels_audit'), ['gpu'], 'the audit key is not touched');
    $r = $ob->label_add($ga, 'location=rack-a');
    is($r->{changed}, 0, 'add again: nothing changed');
    $r = $ob->label_add($ga, 'gpu');
    is_deeply([ @$r{qw(changed audit)} ], [ 1, 1 ], 'the operator can add a label the audit gives too (and is told)');
    is_deeply($reg->host_get_json($ga, 'labels'), [ 'gpu', 'location=rack-a' ], 'the operator set is sorted');
    $ob->label_add($gb, 'nvme');
    is_deeply($ob->host_labels($ga)->{labels}, [ 'gpu', 'location=rack-a' ], 'the union holds each once');
    is_deeply($ob->host_labels($gb)->{labels}, ['nvme'], 'the other host has its own');
    # invalid labels and hosts
    for my $bad ('GPU', 'gpu=', '', 'a b', 'x' x 40) {
        my $e = err_of(sub { $ob->label_add($ga, $bad) });
        is($e && $e->kind, 'usage', "add '$bad': usage");
    }
    like(err_of(sub { $ob->label_add($ga, 'Bad;id') })->message, qr/Bad\?id/, 'a refusal shows the label with plain characters only');
    is(err_of(sub { $ob->label_add('52:54:00:99:99:99', 'gpu') })->kind, 'notfound', 'add to an unknown host: not found');
    is(err_of(sub { $ob->label_add('zz', 'gpu') })->kind, 'usage', 'add to a bad MAC: usage');
    is_deeply($reg->host_get_json($ga, 'labels'), [ 'gpu', 'location=rack-a' ], 'a refused add changes nothing');
}

# remove
{
    my $r = $ob->label_remove($ga, 'location=rack-a');
    is_deeply([ @$r{qw(changed audit)} ], [ 1, 0 ], 'remove: changed');
    is_deeply($reg->host_get_json($ga, 'labels'), ['gpu'], 'the operator set no longer holds it');
    $r = $ob->label_remove($ga, 'gpu');
    is_deeply([ @$r{qw(changed audit)} ], [ 1, 1 ], 'removing the operator\'s copy of an audit label: done, and the audit still gives it');
    ok(!$reg->host_exists($ga, 'labels'), 'an empty operator set removes the key');
    is_deeply($ob->host_labels($ga)->{labels}, ['gpu'], 'the label is still there, from the audit');
    my $e = err_of(sub { $ob->label_remove($ga, 'gpu') });
    is($e && $e->kind, 'refused', 'removing an audit label the operator did not set: refused');
    like($e->message, qr/comes from the audit/, 'the refusal says so');
    is_deeply($reg->host_get_json($ga, 'labels_audit'), ['gpu'], 'and the audit key is intact');
    $r = $ob->label_remove($ga, 'ssd');
    is($r->{changed}, 0, 'removing a label the host does not have: nothing to do, not an error');
    is(err_of(sub { $ob->label_remove($ga, 'Gpu') })->kind, 'usage', 'a label that is not valid: usage');
    is(err_of(sub { $ob->label_remove('52:54:00:99:99:99', 'gpu') })->kind, 'notfound', 'unknown host: not found');
}

# every host
{
    $ob->label_add($gc, 'zone=2');
    my $all = $ob->all_labels;
    is_deeply([ map { $_->{mac} } @$all ], [qw(525400000001 525400000002 525400000003)], 'every host, by MAC');
    is_deeply([ map { $_->{labels} } @$all ], [ ['gpu'], ['nvme'], ['zone=2'] ], 'with its labels');
    is($all->[0]{hostname}, 'node-a', 'and the host name when there is one');
}

# a stored value that is not a label is never read as one
{
    $reg->host_set($gc, 'labels', [ 'zone=2', 'BAD', 'x y', { a => 1 } ]);
    is_deeply($ob->host_labels($gc)->{operator}, ['zone=2'], 'a stored value that is not a label is ignored');
    $reg->host_set($gc, 'labels', 'gpu');
    is_deeply($ob->host_labels($gc)->{operator}, [], 'a stored value that is not a list is ignored');
    $reg->host_set($gc, 'labels', ['zone=2']);
}

# the events name the acting user and are not withheld by the log viewer
{
    my @ev = grep { /HPS-EVENT/ } @LOG;
    ok(scalar(@ev) >= 4, 'each change is an event') or diag join "\n", @LOG;
    like($ev[0], qr/pri=notice kind=node subject=node-a state=done label location=rack-a added of host 525400000001 by alice/, 'the first: label, host, acting user');
    ok((grep { /label location=rack-a removed of host 525400000001 by alice/ } @ev), 'a removal is logged');
    ok(!(grep { /label gpu added.*by/ && !/by alice/ } @ev), 'every line names the user');
    ok(!HPS::Log::is_secret($_), 'not withheld by hps-log: ' . ($_ =~ s/^\S+ //r)) for @ev;
    unlike($_, qr/\b(?:refused|failed|denied|error)\b/i, 'and carries no severity word') for @ev;
    my $n = scalar @ev;
    $ob->label_add($ga, 'gpu');
    $ob->label_add($ga, 'gpu');
    is(scalar(grep { /HPS-EVENT/ } @LOG), $n + 1, 'an add that changes nothing logs nothing');
}

#--- the command line
sub run_cli {
    my ($bin, @a) = @_;
    my $out = qx('$^X' '-I$Bin/../lib/perl' '$Bin/../bin/$bin' @{[ map {"'$_'"} @a ]} 2>&1);
    return ($? >> 8, $out);
}
{
    my ($rc, $out) = run_cli('hps-onboard', 'label-add', $gc, 'gpu=a100');
    is($rc, 0, 'label-add exits 0') or diag $out;
    like($out, qr/^Added label gpu=a100 to host 525400000003$/m, 'and says what it did');
    like($out, qr/needs are checked when a workload is defined/, 'and that nothing already defined moves');
    ($rc, $out) = run_cli('hps-onboard', 'label-add', $gc, 'gpu=a100');
    is($rc, 0, 'a second add exits 0');
    like($out, qr/^Label gpu=a100 is already set on host 525400000003$/m, 'and says it was there');
    ($rc, $out) = run_cli('hps-onboard', 'labels', $gc);
    is($rc, 0, 'labels <mac> exits 0');
    is($out, "Host 525400000003: gpu=a100 (set), zone=2 (set)\n", 'the host\'s labels, each marked');
    ($rc, $out) = run_cli('hps-onboard', 'labels', $ga);
    is($out, "Host 525400000001: gpu (audit, set)\n", 'an audit label the operator also set: both marks');
    $reg->host_unset($ga, 'labels');
    ($rc, $out) = run_cli('hps-onboard', 'labels', $ga);
    is($out, "Host 525400000001: gpu (audit)\n", 'an audit label: audit');
    ($rc, $out) = run_cli('hps-onboard', 'labels', $gb, '--json');
    my $j = decode_json($out);
    is_deeply([ @$j{qw(mac audit operator labels)} ], [ '525400000002', [], ['nvme'], ['nvme'] ], 'labels --json');
    ($rc, $out) = run_cli('hps-onboard', 'labels');
    is($rc, 0, 'labels with no MAC exits 0');
    like($out, qr/^525400000001 +node-a +gpu \(audit\)$/m, 'every host: the first');
    like($out, qr/^525400000002 +- +nvme \(set\)$/m, 'and the second');
    ($rc, $out) = run_cli('hps-onboard', 'labels', '--json');
    is(scalar(@{ decode_json($out) }), 3, 'labels --json: every host');
    ($rc, $out) = run_cli('hps-onboard', 'label-remove', $ga, 'gpu');
    is($rc, 3, 'label-remove of an audit label: refused (3)');
    like($out, qr/comes from the audit of host 525400000001 and cannot be removed here/, 'and says why');
    ($rc, $out) = run_cli('hps-onboard', 'label-remove', $gc, 'zone=2');
    is($rc, 0, 'label-remove of an operator label exits 0');
    like($out, qr/^Removed label zone=2 from host 525400000003$/m, 'and says what it did');
    ($rc, $out) = run_cli('hps-onboard', 'label-remove', $gc, 'zone=2');
    is($rc, 0, 'again: not an error');
    like($out, qr/not set by the operator/, 'and says so');
    ($rc, $out) = run_cli('hps-onboard', 'label-add', $gc, 'No');
    is($rc, 2, 'a label that is not valid: usage (2)');
    ($rc, $out) = run_cli('hps-onboard', 'label-add', '52:54:00:99:99:99', 'gpu');
    is($rc, 4, 'an unknown host: not found (4)');
    ($rc, $out) = run_cli('hps-onboard', 'label-add', $gc);
    is($rc, 2, 'label-add without a label: usage');
    ($rc, $out) = run_cli('hps-onboard', 'label-add', $gc, 'gpu', 'nvme');
    is($rc, 2, 'label-add with two labels: usage');
    ($rc, $out) = run_cli('hps-onboard', 'label-add', $gc, 'gpu', '--dry-run');
    is($rc, 2, 'an option the verb does not take is refused');
    ($rc, $out) = run_cli('hps-onboard', 'labels', $ga, $gb);
    is($rc, 2, 'labels with two MACs: usage');
    ($rc, $out) = run_cli('hps-onboard', 'show', $ga);
    like($out, qr/^Labels: gpu \(audit\)$/m, 'show lists the labels');
    unlike($out, qr/^\s+labels(?:_audit)?:/m, 'and does not dump the keys as identity');
    ($rc, $out) = run_cli('hps-onboard', 'show', $gb, '--json');
    is_deeply(decode_json($out)->{labels}, { audit => [], operator => ['nvme'] }, 'show --json carries both sets');
}

#--- the audit path: bin/hps-audit-labels
{
    $reg->host_set($gb, 'audit', { schema => 'hps-audit/1', pci => $NVIDIA . $ILO });
    my ($rc, $out) = run_cli('hps-audit-labels', $gb);
    is($rc, 0, 'hps-audit-labels exits 0');
    is($out, "gpu\n", 'and prints the labels');
    is_deeply($reg->host_get_json($gb, 'labels_audit'), ['gpu'], 'the audit key is written');
    is_deeply($reg->host_get_json($gb, 'labels'), ['nvme'], 'the operator\'s set is not touched');
    ($rc, $out) = run_cli('hps-audit-labels', '52:54:00:99:99:99');
    is($rc, 4, 'an unknown host: not found');
    ($rc, $out) = run_cli('hps-audit-labels');
    is($rc, 2, 'no MAC: usage');
    ($rc, $out) = run_cli('hps-audit-labels', 'zz');
    is($rc, 2, 'a bad MAC: usage');
    ok(!-e "$Bin/../ips-admin/hps-audit-labels", 'it is not an ips-admin script: the operator API cannot run it');
    my $list = do { local (@ARGV, $/) = ("$Bin/../lib/functions.d/ips-admin-functions.sh"); <> };
    unlike($list, qr/hps-audit-labels/, 'and is in no ips-admin list');
}

done_testing;
