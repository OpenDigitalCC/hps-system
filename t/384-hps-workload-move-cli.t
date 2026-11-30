#!/usr/bin/env perl
# bin/hps-workload move as the command line shows it: usage, the exits (3 for every refusal, with nothing changed),
# the old host that does not answer (the node dispatcher fails: refused in the words of the fenced case), the plan
# of a dry run as text and as JSON with no node script called but the read-only host-resources, the define lock,
# and that hps-tenant has no such verb. The nodes are the hps-run shim of the fixtures (every vm-status says
# running), so a move that goes through is covered in process (t/381, t/382).
use strict;
use warnings;
use Test::More;
use JSON::PP;
use POSIX qw(WNOHANG);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use MoveFixture;

my ($f, $wl, $sim) = MoveFixture::setup();
my ($tmp, $env) = @$f{qw(tmp env)};
local @ENV{ keys %$env } = values %$env;
MoveFixture::stopped($wl, 'web');
my $js = JSON::PP->new->canonical;
sub cli { return TenantFixture::run_cli($tmp, 'hps-workload', [@_]) }
sub shim_calls { return -e "$tmp/args" ? map { (grep { !/^--/ } split ' ', $_)[1] } split(/\n/, TenantFixture::slurp("$tmp/args")) : () }
sub state { return $js->encode([ MoveFixture::def_of($wl, 'web'), MoveFixture::rec_of($f, 'web'), MoveFixture::exports_of($f, 'sch-001') ]) }
my $before = state();

#--- usage
for my $c ([ ['move'], 'no name' ], [ [ 'move', 'web', 'extra' ], 'an extra argument' ], [ [ 'move', 'web', '--to' ], '--to with no host' ],
    [ [ 'move', 'web', '--force' ], '--force' ], [ [ 'move', 'web', '--vm', 'web-vm' ], '--vm' ], [ [ 'move', 'web', '--replace' ], '--replace' ],
    [ [ 'move', 'web', '--flavour', 'x' ], '--flavour' ], [ [ 'start', 'web', '--to', 'cb' ], '--to on start' ], [ [ 'stop', 'web', '--to', 'cb' ], '--to on stop' ]) {
    my ($args, $what) = @$c;
    my ($rc, $out, $err) = cli(@$args);
    is($rc, 2, "usage (2): $what") or diag $err;
}
my ($rc, $out, $err) = cli('start', 'web', '--to', 'cb');
like($err, qr/--to is only for move/, 'and --to elsewhere says where it belongs');
($rc, $out, $err) = cli('--help');
like($err, qr/hps-workload move\s+<name> \[--to <host>\] \[--dry-run\] \[--json\]/, 'the usage lists move');
like($err, qr/move takes a STOPPED workload whose disks are all on storage hosts to another compute host/, 'and the help says what it is');
like($err, qr/a host that does not answer is the fenced case, which\s+move does not handle, and there is no way to force it/, 'and what it is not');

#--- refusals: exit 3, nothing on stdout, nothing changed
($rc, $out, $err) = cli('move', 'ghost', '--to', 'cb');
is($rc, 3, 'no record: exit 3');
like($err, qr/workload 'ghost' has not been created/, 'says why');
($rc, $out, $err) = cli('move', 'web', '--to', 'nohost');
is($rc, 3, '--to a host not in the registry: 3');
($rc, $out, $err) = cli('move', 'web', '--to', 'ca');
is($rc, 3, '--to the current host: 3');
unlink "$tmp/args";
($rc, $out, $err) = cli('move', 'web', '--to', 'cb');
is($rc, 3, 'the old host says the guest is running: exit 3') or diag $err;
like($err, qr/the old compute host ca says VM web-vm is 'running', not shut off; nothing was changed/, 'says what it said');
is($out, '', 'nothing on stdout');
is(state(), $before, 'nothing changed');
is_deeply([ shim_calls() ], [ 'host-resources', 'vm-status' ], 'the node calls were the memory limit of cb and the one ask, nothing after');
unlink "$tmp/args";
($rc, $out, $err) = cli('move', 'web');
is($rc, 3, 'a tenant workload with no --to is placed, then the old host is asked: exit 3');
like($err, qr/says VM web-vm is 'running'/, 'by the same ask');
unlink "$tmp/args";
{
    local $ENV{FAKE_NODE_EXIT_vm_status} = 1;    # the old host's answer is an exit 1
    ($rc, $out, $err) = cli('move', 'web', '--to', 'cb');
    is($rc, 3, 'an old host whose answer is a failure: exit 3, not 1');
    like($err, qr/did not answer vm-status web-vm on ca usably \(exit 1: node complains\)/, 'it did not answer');
    like($err, qr/A host that does not answer is the fenced case \(the guests of a dead host\), which this verb does not handle\./, 'and says that is the fenced case');
    is(state(), $before, 'nothing changed');
}

#--- the dry run
unlink "$tmp/args";
($rc, $out, $err) = cli('move', 'web', '--to', 'cb', '--dry-run');
is($rc, 0, 'dry run: exit 0') or diag $err;
like($out, qr/^Dry run: move web from ca to cb; nothing is changed\.$/m, 'says so');
like($out, qr/^  1\. on ca: vm-status web-vm /m, 'the ask comes first');
like($out, qr/^  \d\. on sch-001: iscsi-unexport iqn\.2026-11\.hps\.lab:sch-001:web-web-vm-root/m, 'then the exports');
is_deeply([ grep { $_ ne 'host-resources' } shim_calls() ], [], 'no node script ran but the read-only memory limit');
is(state(), $before, 'nothing changed');
($rc, $out, $err) = cli('move', 'web', '--to', 'cb', '--dry-run', '--json');
is($rc, 0, 'dry run --json: exit 0');
my $j = eval { decode_json($out) };
ok($j, 'it is JSON') or diag $out;
is($j->{dry_run}, 1, 'dry_run');
is($j->{from}, 'ca', 'from');
is($j->{to}, 'cb', 'to');
is(scalar(@{ $j->{plan} }), 8, 'eight node calls planned');
is($j->{plan}[0]{script}, 'vm-status', 'the first is the ask');

#--- the define lock: the move waits for it
{
    my $lock = $wl->_define_lock;
    open(my $o, '>', "$tmp/mv.out") or die;
    close $o;
    my $pid = fork() // die "fork: $!";
    if (!$pid) {
        open(STDIN, '<', '/dev/null') or exit 99;
        open(STDOUT, '>', "$tmp/mv.out") or exit 99;
        open(STDERR, '>', "$tmp/mv.err") or exit 99;
        exec($^X, "-I$Bin/../lib/perl", "$Bin/../bin/hps-workload", 'move', 'web', '--to', 'cb') or exit 99;
    }
    select(undef, undef, undef, 1.5);
    is(waitpid($pid, WNOHANG), 0, 'a move waits while the define lock is held');
    undef $lock;
    waitpid($pid, 0);
    is($? >> 8, 3, 'and goes on when it is released (to the refusal of the old host here)') or diag TenantFixture::slurp("$tmp/mv.err");
    # a dry run takes none
    $lock = $wl->_define_lock;
    $pid = fork() // die "fork: $!";
    if (!$pid) {
        open(STDIN, '<', '/dev/null') or exit 99;
        open(STDOUT, '>', "$tmp/mv.out") or exit 99;
        open(STDERR, '>', "$tmp/mv.err") or exit 99;
        exec($^X, "-I$Bin/../lib/perl", "$Bin/../bin/hps-workload", 'move', 'web', '--to', 'cb', '--dry-run') or exit 99;
    }
    my $done = 0;
    for (1 .. 20) { select(undef, undef, undef, 0.25); if (waitpid($pid, WNOHANG) == $pid) { $done = 1; last } }
    ok($done, 'a dry run is not held up by it');
    undef $lock;
}

#--- a tenant has no such verb
{
    my ($rc, $out, $err) = TenantFixture::run_cli($tmp, 'hps-tenant', [ 'acme', 'move', 'web' ]);
    is($rc, 2, 'hps-tenant acme move: unknown verb (2)');
    like($err, qr/unknown verb move; one of list, status, start, stop, restart, create, destroy, show-definition, define, segment, labels/, 'and it does not list move');
    unlike($out . $err, qr/\bca\b|\bcb\b|sch-00|iqn\./, 'and names no host');
    is(state(), $before, 'nothing changed');
}

done_testing;
