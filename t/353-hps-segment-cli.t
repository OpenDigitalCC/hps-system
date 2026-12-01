#!/usr/bin/env perl
# bin/hps-segment: usage, create (exit 0, and exit 4 "created, N host(s) not built"), list, show, remove
# (exit 3 for every refusal, exit 4 "removed, N host(s) not cleaned", a host that lacks the script),
# --json. The tool runs as a process on the hps-run stand-in (every node call has the exit status
# FAKE_NODE_EXIT and the stderr FAKE_NODE_STDERR); the node calls it makes are read from the stand-in's log.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use TenantFixture;
use SegmentFixture;

my ($f, $wl, $tmp, $env) = SegmentFixture::setup();
local @ENV{ keys %$env } = values %$env;

sub seg { my ($args, %o) = @_; return TenantFixture::run_cli($tmp, 'hps-segment', $args, %o) }
sub calls { return [ grep { /net-vxlan-(?:ensure|remove)/ } TenantFixture::calls($tmp) ] }
sub reset_calls { unlink "$tmp/args"; return }
sub layout { return $f->{reg}->cluster_get_json('lab', 'network_layout') }

#=== usage: exit 2, nothing sent ================================================================
{
    my %case = (
        'no arguments'              => [],
        'an unknown verb'           => [ 'frobnicate', 'lan' ],
        'a verb in upper case'      => [ 'CREATE', 'lan' ],
        'create without a name'     => ['create'],
        'create with two names'     => [ 'create', 'a', 'b' ],
        'remove without a name'     => ['remove'],
        'show without a name'       => ['show'],
        'list with a name'          => [ 'list', 'lan' ],
        '--over on list'            => [ 'list', '--over', 'transit' ],
        '--over on remove'          => [ 'remove', 'lan', '--over', 'transit' ],
        '--tenant on remove'        => [ 'remove', 'lan', '--tenant', 'acme' ],
        '--tenant on show'          => [ 'show', 'lan', '--tenant', 'acme' ],
        'a bad tenant name'         => [ 'create', 'lan', '--tenant', 'Acme' ],
        'an unknown option'         => [ 'list', '--all' ],
    );
    for my $what (sort keys %case) {
        my ($rc, $out, $err) = seg($case{$what});
        is($rc, 2, "usage: $what exits 2");
    }
    is_deeply(calls(), [], 'no usage error called a node');
    is_deeply([ sort keys %{ layout() } ], [qw(client db mgmt transit)], 'and none changed the layout');
}

#=== create ===========================================================================================
{
    reset_calls();
    my ($rc, $out, $err) = seg([ 'create', 'lan' ]);
    is($rc, 0, 'create exits 0 when every host is built') or diag($err);
    like($out, qr/^segment lan created: vni 10000, bridge br-s10000, over transit$/m, 'the result line');
    like($out, qr/^built on 3 of 3 transit host\(s\)$/m, 'the hosts built');
    is($err, '', 'nothing on stderr');
    my @c = @{ calls() };
    is(scalar @c, 3, 'one net-vxlan-ensure per transit host');
    like($c[0], qr/net-vxlan-ensure 10000 br-s10000 --local 10\.11\.2\.12 --peer 10\.11\.2\.13 --peer 10\.11\.2\.14 --mtu 8950/, 'the call');
    ok(layout()->{lan}{segment}, 'the layout holds it');

    ($rc, $out, $err) = seg([ 'create', 'lan' ]);
    is($rc, 3, 'an existing name: refused (3)');
    like($err, qr/^hps-segment: network 'lan' is already in the layout$/, 'in plain words');
    ($rc, $out, $err) = seg([ 'create', 'mgmt' ]);
    is($rc, 3, 'a hand-written network name: refused (3)');
    ($rc, $out, $err) = seg([ 'create', 'two', '--over', 'db' ]);
    is($rc, 3, '--over a network that is not a transit network: refused');
    ($rc, $out, $err) = seg([ 'create', 'two', '--tenant', 'acme' ]);
    is($rc, 3, 'a tenant with no allocation: refused');
    like($err, qr/tenant acme has no allocation/, 'says so');
    ok(!exists layout()->{two} && !exists layout()->{'acme-two'}, 'nothing written by a refusal');

    reset_calls();
    ($rc, $out) = seg([ 'create', 'js', '--json' ]);
    is($rc, 0, 'create --json');
    my $j = decode_json($out);
    is_deeply([ @$j{qw(name vni bridge over not_built)} ], [ 'js', 10001, 'br-s10001', 'transit', 0 ], 'the JSON');
    is(scalar @{ $j->{hosts} }, 3, 'with the hosts');
    ok($j->{hosts}[0]{ok}, 'each with its result');
}

#=== exit 4: a host that is not built =====================================================================
{
    local $ENV{FAKE_NODE_EXIT} = 1;
    local $ENV{FAKE_NODE_STDERR} = 'hps-run: no registered agent for the host';
    my ($rc, $out, $err) = seg([ 'create', 'late' ]);
    is($rc, 4, 'every host failing: exit 4');
    like($out, qr/^  host tch-001: not built: .*no registered agent/m, 'a line for each host, naming it');
    like($out, qr/^  host tch-003: not built: /m, 'all three');
    like($out, qr/^created, 3 host\(s\) not built; /m, 'created, N host(s) not built');
    ok(exists layout()->{late}, 'the segment stays created');
    ($rc, $out) = seg([ 'create', 'later', '--json' ]);
    is($rc, 4, 'the same with --json');
    my $j = decode_json($out);
    is($j->{not_built}, 3, 'not_built 3');
    ok(!$j->{hosts}[1]{ok} && length $j->{hosts}[1]{error}, 'a host with its error');
}

#=== list and show ====================================================================================
{
    TenantFixture::alloc($f, 'acme', nets => ['mgmt'], segments => 2);
    my ($rc, $out) = seg([ 'create', 'web', '--tenant', 'acme' ]);
    is($rc, 0, 'create --tenant acme: the stored name is acme-web') or diag($out);
    like($out, qr/^segment acme-web created: vni \d+, bridge br-s\d+, over transit, tenant acme$/m, 'shown by the full name');
    is_deeply(HPS::Allocation::get($f->{reg}, 'lab', 'acme')->{nets}, [ 'acme-web', 'mgmt' ], 'and listed in the allocation');
    StorageFixture::write_def($f, TenantFixture::odef('w1', undef, nets => ['acme-web']));

    ($rc, $out) = seg(['list']);
    is($rc, 0, 'list exits 0');
    my @l = split /\n/, $out;
    like($l[0], qr/^NAME\s+VNI\s+BRIDGE\s+OVER\s+MTU\s+TENANT\s+WORKLOADS$/, 'the columns');
    like($out, qr/^acme-web\s+\d+\s+br-s\d+\s+transit\s+8950\s+acme\s+1$/m, 'a tenant row with its workload count');
    like($out, qr/^lan\s+10000\s+br-s10000\s+transit\s+8950\s+-\s+0$/m, 'an operator row');
    unlike($out, qr/\bclient\b|\bmgmt\b/, 'a hand-written network is not listed');
    ($rc, $out) = seg([ 'list', '--tenant', 'acme' ]);
    like($out, qr/^acme-web /m, 'list --tenant');
    unlike($out, qr/^lan /m, 'and only that tenant');
    ($rc, $out) = seg([ 'list', '--tenant', 'nobody' ]);
    is($out, "no segments\n", 'a tenant with none');
    ($rc, $out) = seg([ 'list', '--json' ]);
    my $j = decode_json($out);
    is_deeply([ map { $_->{name} } @{ $j->{segments} } ], [ 'acme-web', 'js', 'lan', 'late', 'later' ], 'list --json: sorted names');
    ($rc, $out) = seg([ 'show', 'acme-web' ]);
    like($out, qr/^segment acme-web$/m, 'show');
    like($out, qr/^  mtu        8950$/m, 'show states the MTU: the transit 9000 less the 50 bytes of VXLAN, worked out from the layout');
    like($out, qr/^  workloads  w1$/m, 'show names the workloads');
    ($rc, $out) = seg([ 'show', 'acme-web', '--json' ]);
    is(decode_json($out)->{tenant}, 'acme', 'show --json');
    ($rc, $out, my $err) = seg([ 'show', 'client' ]);
    is($rc, 3, 'show of a hand-written network: refused');
    ($rc) = seg([ 'show', 'nosuch' ]);
    is($rc, 3, 'show of a name that is not there: refused');
}

#=== remove: the refusals, all exit 3 and nothing changed ==========================================================
{
    reset_calls();
    my $before = $f->{reg}->cluster_get('lab', 'network_layout');
    my ($rc, $out, $err) = seg([ 'remove', 'client' ]);
    is($rc, 3, 'a hand-written vxlan network: refused');
    like($err, qr/not a segment: a network written by hand is never removed/, 'in plain words');
    ($rc, $out, $err) = seg([ 'remove', 'mgmt' ]);
    is($rc, 3, 'a VLAN network: refused');
    ($rc, $out, $err) = seg([ 'remove', 'nosuch' ]);
    is($rc, 3, 'a name that is not there: refused');
    ($rc, $out, $err) = seg([ 'remove', 'acme-web' ]);
    is($rc, 3, 'a segment a stored definition names: refused');
    like($err, qr/segment acme-web is named by 1 stored definition \(w1\)/, 'the workloads are listed');
    TenantFixture::alloc($f, 'beta', nets => [ 'mgmt', 'lan' ]);
    ($rc, $out, $err) = seg([ 'remove', 'lan' ]);
    is($rc, 3, 'a segment in another tenant\'s allocation: refused');
    like($err, qr/segment lan is in the allocation of tenant beta/, 'the tenants are listed');
    is_deeply(calls(), [], 'no refusal called a node');
    is($f->{reg}->cluster_get('lab', 'network_layout'), $before, 'and none changed the layout');
    HPS::Allocation::unset($f->{reg}, 'lab', 'beta');
}

#=== remove ========================================================================================================
{
    reset_calls();
    my ($rc, $out, $err) = seg([ 'remove', 'lan' ]);
    is($rc, 0, 'remove exits 0') or diag($err);
    like($out, qr/^segment lan removed$/m, 'the result line');
    like($out, qr/^cleaned on 3 of 3 transit host\(s\)$/m, 'the hosts cleaned');
    my @c = @{ calls() };
    is(scalar @c, 3, 'one net-vxlan-remove per transit host');
    like($c[1], qr/net-vxlan-remove 10000 br-s10000$/, 'the call: vni and bridge');
    ok(!exists layout()->{lan}, 'the entry is gone');

    # a host that lacks the script (an older bundle): reported, the removal goes through, exit 4
    local $ENV{FAKE_NODE_EXIT} = 1;
    local $ENV{FAKE_NODE_STDERR} = 'script not permitted: not in scripts.conf';
    ($rc, $out, $err) = seg([ 'remove', 'late' ]);
    is($rc, 4, 'hosts that lack the script: exit 4');
    like($out, qr/^  host tch-002: not cleaned: .*older bundle/m, 'one line a host, saying why');
    like($out, qr/^removed, 3 host\(s\) not cleaned$/m, 'removed, N host(s) not cleaned');
    ok(!exists layout()->{late}, 'the segment is removed all the same');
    ($rc, $out) = seg([ 'remove', 'later', '--json' ]);
    is($rc, 4, 'the same with --json');
    is(decode_json($out)->{not_cleaned}, 3, 'not_cleaned 3');
}

#=== a tenant's segment: removed with the owner's allocation updated ===========================================
{
    unlink $f->{reg}->workload_dir('lab') . '/w1.json';
    my ($rc, $out, $err) = seg([ 'remove', 'acme-web' ]);
    is($rc, 0, 'a tenant\'s segment is removed by the operator') or diag($err);
    is_deeply(HPS::Allocation::get($f->{reg}, 'lab', 'acme')->{nets}, ['mgmt'], "and leaves the owner's allocation");
    TenantFixture::alloc($f, 'acme', nets => ['mgmt'], segments => 1);
    seg([ 'create', 'only', '--tenant', 'acme' ]);
    TenantFixture::alloc($f, 'acme', nets => ['acme-only'], segments => 1);
    ($rc, $out, $err) = seg([ 'remove', 'acme-only' ]);
    is($rc, 3, "the owner's only network: refused");
    like($err, qr/only network in the allocation of tenant acme/, 'in plain words');
}

done_testing;
