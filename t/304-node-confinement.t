#!/usr/bin/env perl
# hps-node confinement <host> [--json]: the host's vm-confinement-report, parsed, as a check that no
# running guest is unconfined. Library on the fake runner; CLI on an hps-run stand-in that prints a
# fixture. The fixtures are DERIVED, not captured: they follow the lines the script prints
# (node-manager/nixos-26/scripts/vm-confinement-report, scripts/tests/test_p3_25_vm_confinement_report.bats);
# no operator route could run the script before this verb.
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

my $TAIL = "CHECK4 apparmor kernel enabled: Y\nCHECK4 apparmor profiles: total=4 libvirtd=1 guest=2\n"
    . "CHECK5 qemu.conf: seccomp_sandbox = 1\n";
sub last_line { "CONFINEMENT model=apparmor qemu_user=qemu-libvirtd seccomp=2 apparmor_kernel=Y label=$_[0]\n" }
sub guest {
    my ($vm, $pid, $label, $model) = @_;
    return "CHECK1 dominfo $vm: Security model: " . ($model // 'apparmor') . "\n"
        . "CHECK2 $vm: pid=$pid user=qemu-libvirtd CapEff=0000000000000000 CapPrm=0000000000000000 NoNewPrivs=1 Seccomp=2\n"
        . "CHECK3 $vm: label=$label\n";
}
my $HEAD = "CHECK1 libvirt secmodels: apparmor,dac\n";
my %FIX = (
    all     => $HEAD . guest('vm1', 4242, 'libvirt-aaaa (enforce)') . guest('vm2', 4243, 'libvirt-bbbb (enforce)') . $TAIL . last_line('libvirt-aaaa'),
    one_bad => $HEAD . guest('vm1', 4242, 'libvirt-aaaa (enforce)') . guest('vm2', 4243, 'unconfined', 'dac') . $TAIL . last_line('libvirt-aaaa'),
    unknown => $HEAD . guest('vm1', 4242, 'libvirt-aaaa (enforce)') . guest('vm2', 4243, 'unreadable') . $TAIL . last_line('libvirt-aaaa'),
    complain => $HEAD . guest('vm1', 4242, 'libvirt-aaaa (complain)') . $TAIL . last_line('libvirt-aaaa'),
    noproc  => $HEAD . "CHECK1 dominfo vm1: Security model: apparmor\nCHECK2 vm1: no guest running\nCHECK3 vm1: no guest running\n" . $TAIL . last_line('-'),
    none    => $HEAD . "CHECK1 dominfo: no guest running\nCHECK2: no guest running\nCHECK3: no guest running\n" . $TAIL . last_line('-'),
    torn    => $HEAD . guest('vm1', 4242, 'libvirt-aaaa (enforce)'),
    garbage => "hello\n",
);

sub node {
    my ($out, %o) = @_;
    my $f = StorageFixture::setup(ce => { out => { 'vm-confinement-report' => $out }, rc => $o{rc} ? { 'vm-confinement-report' => $o{rc} } : {},
        err => { 'vm-confinement-report' => $o{err} // '' } });
    my $n = HPS::Node->new(host => 'sch-001', registry => $f->{reg}, storage => $f->{mk}->(), runner => $f->{ce}, logger => sub { });
    return ($n, $f);
}
sub calls { my ($f) = @_; return [ map { join ' ', $_->{script}, @{ $_->{args} } } $f->{ce}->calls ] }

# --- the parser
{
    my $p = HPS::Node::parse_confinement($FIX{all});
    is(scalar @{ $p->{guests} }, 2, 'all confined: two guests');
    is_deeply([ map { $_->{state} } @{ $p->{guests} } ], [qw(confined confined)], 'both confined');
    is($p->{guests}[0]{profile}, 'libvirt-aaaa', 'the profile');
    is($p->{guests}[0]{mode}, 'enforce', 'the mode');
    is($p->{guests}[0]{model}, 'apparmor', 'the libvirt security model');
    is($p->{guests}[0]{user}, 'qemu-libvirtd', 'the qemu user');
    is($p->{guests}[0]{seccomp}, 2, 'seccomp');
    is($p->{guests}[0]{pid}, 4242, 'pid');
    $p = HPS::Node::parse_confinement($FIX{one_bad});
    is_deeply([ map { $_->{state} } @{ $p->{guests} } ], [qw(confined unconfined)], 'one unconfined');
    is($p->{guests}[1]{model}, 'dac', 'its model is dac');
    $p = HPS::Node::parse_confinement($FIX{unknown});
    is($p->{guests}[1]{state}, 'unknown', 'an unreadable label is unknown');
    ok(!$p->{guests}[1]{confined}, '... and not confined');
    $p = HPS::Node::parse_confinement($FIX{complain});
    is($p->{guests}[0]{state}, 'unknown', 'mode complain is not enforce: unknown');
    $p = HPS::Node::parse_confinement($FIX{noproc});
    is($p->{guests}[0]{state}, 'unknown', 'a guest virsh lists but with no process found is unknown');
    $p = HPS::Node::parse_confinement($FIX{none});
    is(scalar @{ $p->{guests} }, 0, 'no guest: no rows');
    ok($p->{no_guest}, '... said so');
    ok(!defined HPS::Node::parse_confinement($FIX{torn}), 'output cut before the CONFINEMENT line is not a report');
    ok(!defined HPS::Node::parse_confinement($FIX{garbage}), 'garbage is not a report');
    ok(!defined HPS::Node::parse_confinement(undef), 'undef is not a report');
}

# --- the library call: one call, no arguments, nothing written
{
    my ($n, $f) = node($FIX{all});
    my @k0 = sort { $a cmp $b } $f->{reg}->host_list($mac);
    my $r = $n->confinement;
    is_deeply(calls($f), ['vm-confinement-report'], 'one call, no arguments');
    ok($r->{report}, 'parsed');
    is_deeply([ sort { $a cmp $b } $f->{reg}->host_list($mac) ], \@k0, 'no registry key changed');
}
{
    my ($n) = node('', rc => 1, err => "ctrl-exec: script 'vm-confinement-report' is not allowed\n");
    ok($n->confinement->{absent}, 'a refused script is absent');
}

# --- the CLI
{
    my $f   = StorageFixture::setup();
    my $tmp = tempdir(CLEANUP => 1);
    open(my $sh, '>', "$tmp/hps-run") or die;
    print {$sh} <<'SHIM';
#!/usr/bin/env bash
echo "$*" >> "$SHIM_DIR/args"
if [[ "${FAKE_RUN_RC:-0}" -ne 0 ]]; then echo "hps-run: no registered agent for $3" >&2; exit "$FAKE_RUN_RC"; fi
jq -n --argjson e "${FAKE_NODE_EXIT:-0}" --rawfile o "$SHIM_DIR/fixture" --arg s "${FAKE_NODE_STDERR-}" '{ok:1,results:[{host:"h",exit:$e,stdout:$o,stderr:$s}]}'
echo "hps-run: x -> agent h, script y" >&2
exit 0
SHIM
    close $sh;
    chmod 0755, "$tmp/hps-run";
    local $ENV{HPS_CONFIG_BASE}     = $f->{base};
    local $ENV{HPS_SYSTEM_REGISTRY} = "$f->{base}/system.db";
    local $ENV{HPS_RUN_CMD}         = "$tmp/hps-run";
    local $ENV{HPS_NODE_NO_SYSLOG}  = 1;
    local $ENV{SHIM_DIR}            = $tmp;
    my $cli = sub {
        my ($fix, @a) = @_;
        open(my $o, '>', "$tmp/fixture") or die; print {$o} $fix; close $o;
        my @cmd = ($^X, "-I$Bin/../lib/perl", "$Bin/../bin/hps-node", @a);
        my $out = qx(@cmd 2>$tmp/stderr);
        return ($? >> 8, $out, slurp("$tmp/stderr"));
    };
    my ($rc, $out, $err) = $cli->($FIX{all}, 'confinement');
    is($rc, 2, 'CLI: no host: usage');
    ($rc) = $cli->($FIX{all}, 'confinement', 'sch-001', 'extra');
    is($rc, 2, 'CLI: two hosts: usage');
    ($rc) = $cli->($FIX{all}, 'confinement', 'nosuch');
    is($rc, 4, 'CLI: unknown host: 4');

    ($rc, $out) = $cli->($FIX{all}, 'confinement', 'sch-001');
    is($rc, 0, 'CLI all confined: 0');
    like($out, qr/^vm1: confined \(libvirt-aaaa enforce; model apparmor, user qemu-libvirtd, seccomp 2\)$/m, 'a line per guest');
    like($out, qr/^sch-001: 2 guest\(s\) running, all confined$/m, 'and the summary');

    ($rc, $out) = $cli->($FIX{one_bad}, 'confinement', 'sch-001');
    is($rc, 3, 'CLI one unconfined: 3');
    like($out, qr/^vm2: NOT CONFINED: unconfined /m, 'the guest is named');
    like($out, qr/^sch-001: 1 of 2 guest\(s\) NOT confined: vm2 \(unconfined\)$/m, 'in the summary');

    ($rc, $out) = $cli->($FIX{unknown}, 'confinement', 'sch-001');
    is($rc, 3, 'CLI unknown label: 3');
    like($out, qr/vm2: NOT CONFINED: unknown \(label 'unreadable'\)/, '... said as unknown');

    ($rc, $out) = $cli->($FIX{none}, 'confinement', 'sch-001');
    is($rc, 0, 'CLI no guest: 0');
    like($out, qr/^sch-001: no guest running$/m, '... said');

    ($rc, $out, $err) = $cli->($FIX{torn}, 'confinement', 'sch-001');
    is($rc, 1, 'CLI unparsable output: 1');
    like($err, qr/could not be read.*not taken as confined/, '... never read as confined');
    is($out, '', '... and prints no guest line');
    ($rc) = $cli->($FIX{garbage}, 'confinement', 'sch-001');
    is($rc, 1, 'CLI garbage: 1');

    {
        local $ENV{FAKE_NODE_EXIT} = 1;
        local $ENV{FAKE_NODE_STDERR} = "virsh: boom\n";
        ($rc, $out, $err) = $cli->($FIX{all}, 'confinement', 'sch-001');
        is($rc, 1, 'CLI node script exit 1: 1 (the fixture is NOT trusted)');
        like($err, qr/the node call failed \(exit 1\)/, '... said');
    }
    {
        local $ENV{FAKE_RUN_RC} = 1;
        ($rc) = $cli->($FIX{all}, 'confinement', 'sch-001');
        is($rc, 1, 'CLI host that does not answer: 1');
    }

    ($rc, $out) = $cli->($FIX{one_bad}, 'confinement', 'sch-001', '--json');
    is($rc, 3, 'CLI --json one unconfined: still 3');
    my $j = decode_json($out);
    ok(!$j->{all_confined}, 'JSON all_confined false');
    ok(!$j->{no_guest_running}, 'no_guest_running false');
    is($j->{host}, 'sch-001', 'host');
    is(scalar @{ $j->{guests} }, 2, 'two guests');
    is_deeply([ map { $_->{name} } @{ $j->{guests} } ], [qw(vm1 vm2)], 'names');
    ok($j->{guests}[0]{confined}, 'vm1 confined true');
    ok(!$j->{guests}[1]{confined}, 'vm2 confined false');
    is($j->{guests}[1]{state}, 'unconfined', 'vm2 state');
    is($j->{guests}[0]{profile}, 'libvirt-aaaa', 'profile');
    is($j->{guests}[0]{mode}, 'enforce', 'mode');
    is($j->{guests}[1]{model}, 'dac', 'model');
    ok(exists $j->{guests}[0]{seccomp} && exists $j->{guests}[0]{user} && exists $j->{guests}[0]{cap_eff}, 'evidence fields');
    like($j->{summary}, qr/NOT confined: vm2/, 'summary');
    ($rc, $out) = $cli->($FIX{none}, 'confinement', 'sch-001', '--json');
    is($rc, 0, 'CLI --json no guest: 0');
    $j = decode_json($out);
    ok($j->{all_confined} && $j->{no_guest_running}, 'all_confined true and no_guest_running true');
    is_deeply($j->{guests}, [], 'no guests');
}

sub slurp { open(my $fh, '<', $_[0]) or return ''; local $/; my $t = <$fh>; close $fh; return $t }

done_testing;
