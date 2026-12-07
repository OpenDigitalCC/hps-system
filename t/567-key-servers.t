#!/usr/bin/env perl
# hps-key-servers (docs/OPERATOR.md): the key servers of the cluster and whether each answers, from a temp registry, a fake
# runner for the host calls and a fake probe; then the CLI with a fake hps-run.sh and a fake curl that shadow the real ones
# (no network, no Tang, no ctrl-exec).
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Registry;
use HPS::KeyServers;

my $root = tempdir('keysrv.XXXXXX', DIR => $ENV{TMPDIR} // '/tmp', CLEANUP => 1);
$ENV{HPS_CONFIG_BASE} = "$root/cfg";
$ENV{HPS_SYSTEM_REGISTRY} = "$root/cfg/system.db";
make_path("$root/cfg/clusters/c1/cluster.db", "$root/cfg/clusters/c1/hosts");
my $reg = HPS::Registry->new;
$reg->system_set('ACTIVE_CLUSTER', 'c1');
my $A = '525400aabb01';
my $B = '525400aabb02';
my $C = '525400aabb03';
my $D = '525400aabb04';
hs($A, TYPE => 'BSL', HOSTNAME => 'bsl-001', IP => '10.100.1.11', ctrl_exec_paired_at => 1000);
hs($B, TYPE => 'BSL', HOSTNAME => 'bsl-002', IP => '10.100.1.12', ctrl_exec_paired_at => 1000);
hs($C, TYPE => 'BSL', HOSTNAME => 'bsl-003');    # not paired
hs($D, TYPE => 'TCH', HOSTNAME => 'tch-001', IP => '10.100.1.20', ctrl_exec_paired_at => 1000);

sub hs { my ($mac, %kv) = @_; $reg->host_set($mac, $_, $kv{$_}) for sort keys %kv; return }

my $RUN  = 'http://10.100.1.2:7500';
my $REC  = 'http://10.100.1.2:7501';

sub status_text {
    my (%o) = @_;
    return join '', map { "$_\n" } (
        'device:        /dev/md/hps-state (yes)', 'luks2:         yes', 'key slots:     1 in use',
        ($o{open} ? 'volume:        open as hps-state' : 'volume:        closed'),
        'mounted:       ' . ($o{open} ? 'yes' : 'no') . ' at /var/lib/hps-ips',
        'state.jwe:     present', 'state.jwe.new: absent', 'state.jwe.prev: absent',
        "policy:        threshold $o{t} of " . scalar(@{ $o{servers} }) . ' (from the jwe)',
        'recovery key:  none; add one at the console with state-key recovery-add',
        (map { "key server:    $_->[0] $_->[1]" } @{ $o{servers} }),
    );
}

my %reply;    # mac => { rc, stdout, stderr }
my @calls;
{
    package FakeRunner;
    sub new { bless {}, shift }
    sub call { my ($s, %c) = @_; push @calls, \%c; return $reply{ $c{mac} } // { rc => 1, stdout => '', stderr => "no agent\n" } }
}
my %http = ($RUN => 200, $REC => 0);
my @probed;
my $probe = sub { my ($u) = @_; push @probed, $u; return $http{$u} // 0 };
my $now = 1_800_000_000;
my $mk = sub { HPS::KeyServers->new(registry => $reg, runner => FakeRunner->new, probe => $probe, now => sub { $now }, timeout => 3) };

#--- parse_status -------------------------------------------------------------------------
my $p = HPS::KeyServers::parse_status(status_text(open => 1, t => 1, servers => [ [ $RUN, 'reachable' ], [ $REC, 'unreachable' ] ]));
is($p->{open}, 1, 'parse: volume open');
is($p->{threshold}, 1, 'parse: threshold');
is($p->{listed}, 2, 'parse: servers listed');
is($p->{policy_source}, 'jwe', 'parse: policy source');
is_deeply($p->{servers}, [ { url => $RUN, state => 'reachable' }, { url => $REC, state => 'unreachable' } ], 'parse: servers and their state, in order');
is(HPS::KeyServers::parse_status(status_text(open => 0, t => 2, servers => [ [ $RUN, 'reachable' ] ]))->{open}, 0, 'parse: volume closed');
is_deeply(HPS::KeyServers::parse_status("key server:    file:///etc/passwd reachable\nkey server:    http://user\@h:1 reachable\n")->{servers}, [], 'parse: a URL that is not a plain http Tang URL is dropped');
is_deeply(HPS::KeyServers::parse_status("garbage\n")->{servers}, [], 'parse: an answer in no known form has no servers');
is(HPS::KeyServers::norm_url('http://Tang.Local/'), 'http://tang.local', 'norm_url: lower case, no trailing slash');
is(HPS::KeyServers::norm_url('https://x'), undef, 'norm_url: https is not a Tang URL here');

#--- list: one running server, one recovery server not running ----------------------------------
$reg->cluster_set('c1', key_server_recovery => $REC);
$reply{$A} = { rc => 0, stdout => status_text(open => 1, t => 1, servers => [ [ $RUN, 'reachable' ], [ $REC, 'unreachable' ] ]), stderr => '' };
$reply{$B} = { rc => 0, stdout => status_text(open => 1, t => 1, servers => [ [ $RUN, 'reachable' ], [ $REC, 'unreachable' ] ]), stderr => '' };
my $doc = $mk->()->list;
is($doc->{schema}, 1, 'list: schema 1');
is($doc->{checked_at}, $now, 'list: when it was checked');
is($doc->{checked_at_iso}, '2027-01-15T08:00:00Z', 'list: the same as an ISO time');
is(scalar @{ $doc->{servers} }, 2, 'list: each distinct URL once, however many hosts list it');
my ($run) = grep { $_->{url} eq $RUN } @{ $doc->{servers} };
my ($rec) = grep { $_->{url} eq $REC } @{ $doc->{servers} };
ok($run->{available}, 'running server: available');
is($run->{http}, 200, 'running server: HTTP 200');
is($run->{role}, 'normal', 'running server: role normal');
ok(!$rec->{available}, 'recovery server: not available');
is($rec->{role}, 'recovery', 'recovery server: role recovery (cluster key key_server_recovery)');
is($rec->{checked_at}, $now, 'recovery server: checked at');
is_deeply([ map { $_->{host} } @{ $run->{volumes} } ], [ 'bsl-001', 'bsl-002' ], 'the hosts whose volume is wrapped for the server');
is(scalar @probed, 2, 'each URL is probed once');
is($calls[0]{script}, 'state-key-remote', 'the host call is the fixed state-key-remote');
is_deeply($calls[0]{args}, ['status'], 'the host call has the one word status');
is(scalar @calls, 2, 'only the paired disk hosts are called (not the unpaired one, not the TCH)');
my ($ha) = grep { $_->{host} eq 'bsl-001' } @{ $doc->{hosts} };
is($ha->{read}, 'ok', 'host: read ok');
ok($ha->{volume}{open}, 'host: volume open');
is($ha->{volume}{threshold}, 1, 'host: threshold 1');
is($ha->{answering_from_host}, 1, 'host: one server answers as the host sees it');
is($ha->{answering_from_boot_server}, 1, 'host: one server answers from the boot server');
ok($ha->{opens_at_next_start}, 'host: the volume opens at its next start with the recovery server down (threshold 1 of 2)');
is($ha->{opens_basis}, 'host', 'host: the basis is the host\'s own view');
my ($hc) = grep { $_->{host} eq 'bsl-003' } @{ $doc->{hosts} };
is($hc->{read}, 'not paired', 'unpaired host: named, not guessed');
ok(!defined $hc->{opens_at_next_start}, 'unpaired host: no claim that it opens');
is(scalar(grep { $_->{host} eq 'tch-001' } @{ $doc->{hosts} }), 0, 'a host that is not a disk host is not listed');

#--- a volume that could not open ------------------------------------------------------------
%http = ($RUN => 0, $REC => 0);
$reply{$B} = { rc => 0, stdout => status_text(open => 0, t => 1, servers => [ [ $RUN, 'unreachable' ], [ $REC, 'unreachable' ] ]), stderr => '' };
$doc = $mk->()->list;
my ($hb) = grep { $_->{host} eq 'bsl-002' } @{ $doc->{hosts} };
ok(!$hb->{volume}{open}, 'down: the volume is closed');
ok(defined $hb->{opens_at_next_start} && !$hb->{opens_at_next_start}, 'down: no server answers, threshold 1: the volume does not open at its next start');

# the host sees a server the boot server does not (and the reverse): the host's view decides, the other count is kept
%http = ($RUN => 200, $REC => 0);
$reply{$B} = { rc => 0, stdout => status_text(open => 1, t => 1, servers => [ [ $RUN, 'unreachable' ], [ $REC, 'unreachable' ] ]), stderr => '' };
$doc = $mk->()->list;
($hb) = grep { $_->{host} eq 'bsl-002' } @{ $doc->{hosts} };
is($hb->{answering_from_boot_server}, 1, 'views differ: the boot server sees one');
is($hb->{answering_from_host}, 0, 'views differ: the host sees none');
ok(!$hb->{opens_at_next_start}, 'views differ: the host\'s view decides');
my ($run2) = grep { $_->{url} eq $RUN } @{ $doc->{servers} };
ok($run2->{available}, 'views differ: the server is still available from the boot server');
ok(!($run2->{volumes}[1]{seen_from_host}), 'views differ: the server is marked unreachable as seen from that host');

# a host that does not answer: the boot server's view counts, and says so
$reply{$B} = { rc => 1, stdout => '', stderr => "agent   did not respond\n" };
$doc = $mk->()->list;
($hb) = grep { $_->{host} eq 'bsl-002' } @{ $doc->{hosts} };
is($hb->{read}, 'failed', 'no answer from a host: read failed');
like($hb->{error}, qr/did not respond/, 'no answer from a host: its words');
ok(!defined $hb->{opens_at_next_start}, 'no answer from a host: no threshold known, no claim');

# threshold 2 of 3
my $U3 = 'http://10.100.1.3:7500';
$http{$U3} = 200;
$reply{$B} = { rc => 0, stdout => status_text(open => 1, t => 2, servers => [ [ $RUN, 'reachable' ], [ $REC, 'unreachable' ], [ $U3, 'unreachable' ] ]), stderr => '' };
$doc = $mk->()->list;
($hb) = grep { $_->{host} eq 'bsl-002' } @{ $doc->{hosts} };
is($hb->{answering_from_host}, 1, 'threshold 2: one answers for the host');
ok(!$hb->{opens_at_next_start}, 'threshold 2: one answering is not enough');

# a recovery key server no host lists yet
$reg->cluster_set('c1', key_server_recovery => "$REC http://10.100.1.9:7501, bogus");
$doc = $mk->()->list;
my ($lone) = grep { $_->{url} eq 'http://10.100.1.9:7501' } @{ $doc->{servers} };
ok($lone && $lone->{role} eq 'recovery' && !@{ $lone->{volumes} }, 'a recovery server no host lists is shown with no volumes; a value that is not a URL is ignored');

# without the mark: plain availability, role normal
$reg->cluster_set('c1', key_server_recovery => '');
$doc = $mk->()->list;
($rec) = grep { $_->{url} eq $REC } @{ $doc->{servers} };
is($rec->{role}, 'normal', 'no key_server_recovery: the server is role normal');

# served_by
hs($A, HOSTNAME => 'bsl-001', IP => '10.100.1.2');
$doc = $mk->()->list;
($run) = grep { $_->{url} eq $RUN } @{ $doc->{servers} };
is($run->{served_by}, 'bsl-001', 'served_by: the registered host whose address the URL names');

# text and no secrets
my $text = HPS::KeyServers::render($doc);
like($text, qr/^key server \Q$RUN\E available/m, 'text: an available server');
unlike(encode_json($doc), qr/state\.jwe"|BEGIN|private|\.jwk/i, 'the document carries no key file name or key text');

#--- the CLI: fake hps-run.sh and fake curl first in PATH ----------------------------------------
my $bin = "$root/bin";
make_path($bin);
hs($A, HOSTNAME => 'bsl-001', IP => '10.100.1.11');
$reg->cluster_set('c1', key_server_recovery => $REC);
my $stdout = status_text(open => 1, t => 1, servers => [ [ $RUN, 'reachable' ], [ $REC, 'unreachable' ] ]);
{
    open(my $fh, '>', "$root/status.txt") or die; print {$fh} $stdout; close $fh;
    open($fh, '>', "$bin/fake-hps-run") or die;
    print {$fh} <<"SH";
#!/bin/bash
# fake scripts/hps-run.sh: hps-run.sh --json MAC SCRIPT ARGS...
echo "\$*" >> "$root/run.log"
if [[ "\$2" == "$A" && "\$3" == state-key-remote && "\$4" == status ]]; then
  printf '{"results":[{"exit":0,"stdout":%s,"stderr":""}]}\\n' "\$(perl -MJSON::PP -e 'local \$/; print JSON::PP->new->encode(scalar <STDIN>)' < "$root/status.txt")"
else
  printf '{"results":[{"exit":1,"stdout":"","stderr":"no such agent\\\\n"}]}\\n'
fi
SH
    close $fh;
    open($fh, '>', "$bin/curl") or die;
    print {$fh} <<"SH";
#!/bin/bash
# fake curl: the HTTP code of a probe by URL; never touches the network
echo "\$*" >> "$root/curl.log"
last="\${\@: -1}"
case "\$last" in
  "$RUN/adv") printf '200' ;;
  *) printf '000'; exit 28 ;;
esac
SH
    close $fh;
    chmod 0755, "$bin/fake-hps-run", "$bin/curl";
}
{
    local $ENV{PATH} = "$bin:$ENV{PATH}";
    local $ENV{HPS_RUN_CMD} = "$bin/fake-hps-run";
    my $cli = "$Bin/../bin/hps-key-servers";
    my $out = qx{$^X $cli list --json 2>&1};
    is($? >> 8, 0, 'cli: list --json exits 0');
    my $d = eval { decode_json($out) };
    ok($d, 'cli: the output is JSON') or diag $out;
    my ($cr) = grep { $_->{url} eq $RUN } @{ $d->{servers} || [] };
    ok($cr && $cr->{available} && $cr->{http} == 200, 'cli: the running server answered 200 to the fake curl');
    my ($cc) = grep { $_->{url} eq $REC } @{ $d->{servers} || [] };
    ok($cc && !$cc->{available} && $cc->{role} eq 'recovery', 'cli: the recovery server did not answer and is marked recovery');
    open(my $lf, '<', "$root/curl.log") or die; my $curl = do { local $/; <$lf> }; close $lf;
    like($curl, qr/--max-time 3/, 'cli: the probe has a short timeout');
    like($curl, qr{\Q$RUN\E/adv}, 'cli: the probe asks <url>/adv');
    $out = qx{$^X $cli list 2>&1};
    like($out, qr/^key server \Q$REC\E not running \(expected: recovery key server\) \[recovery\]/m, 'cli: text names a stopped recovery server as expected');
    $out = qx{$^X $cli frobnicate 2>&1};
    is($? >> 8, 2, 'cli: an unknown command is usage');
    $out = qx{$^X $cli list --apply 2>&1};
    is($? >> 8, 2, 'cli: an unknown option is usage');
}

done_testing;
