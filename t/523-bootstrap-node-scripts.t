#!/usr/bin/env perl
# The scripts of the bootstrap layer: the node-scripts list (bootstrap/node-scripts), the allowlist of its agent
# (bootstrap/allowlist), the node bundle's allowlist (node-manager/bundle/allowlist), the content of the LAYER BUNDLE that
# node_bundle_tar builds, the units the layer's init starts and the list in docs/BOOTSTRAP.md say the same. Nothing of
# the layer is in the image (t/520).
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";

my $tree = "$Bin/..";
sub lines { my ($f) = @_; open(my $h, '<', $f) or die "$f: $!"; my @l = grep { /\S/ && !/^\s*#/ } map { s/\s+\z//r } <$h>; close $h; return @l }
sub slurp { my ($f) = @_; open(my $h, '<', $f) or die "$f: $!"; local $/; my $t = <$h>; close $h; return $t }

my @nodes = lines("$tree/bootstrap/node-scripts");
my %node = map { $_ => 1 } @nodes;
is(scalar(keys %node), scalar @nodes, 'no node script is named twice');
my %bundle = map { my ($n, @o) = split ' '; ($n => join(' ', @o)) } lines("$tree/node-manager/bundle/allowlist");
my %allow;
for my $l (lines("$tree/bootstrap/allowlist")) { my ($n, @o) = split ' ', $l; fail("$n is in the allowlist twice") if exists $allow{$n}; $allow{$n} = join(' ', @o) }

for my $n (@nodes) {
    ok(-f "$tree/node-manager/nixos-26/scripts/$n", "$n: the node script is there");
    ok(exists $allow{$n}, "$n: the agent's allowlist names it");
    is($allow{$n} // '', $bundle{$n} // '(not in the node bundle)', "$n: with the options the node bundle's allowlist gives it");
}
# bundle-refresh is the layer's own: its script is the node bundle's, the profile is node
ok(exists $allow{'bundle-refresh'} && $allow{'bundle-refresh'} =~ /profile=node/, 'bundle-refresh is in the layer allowlist with the node profile');
ok(-f "$tree/node-manager/bundle/actions/bundle-refresh", 'and its script is the node bundle\'s');
my @bootstrap_names = grep { !$node{$_} && $_ ne 'bundle-refresh' } sort keys %allow;
for my $n (@bootstrap_names) {
    ok(-f "$tree/bootstrap/scripts/$n", "$n: an allowlisted script of the layer is a file under bootstrap/scripts");
    like($allow{$n}, qr/^profile=bootstrap\b/, "$n: with the bootstrap profile");
}
# ips-op takes no input; ips-op-input is the same with an input (input=raw, as ips-state-receive is declared)
is($allow{'ips-op'}, 'profile=bootstrap', 'ips-op is allowlisted with the bootstrap profile and no input');
is($allow{'ips-op-input'}, 'profile=bootstrap input=raw', 'ips-op-input is allowlisted with the bootstrap profile and input=raw');
ok(-x "$tree/bootstrap/scripts/ips-op-input", 'ips-op-input is an executable file of the layer\'s scripts');
is_deeply([ sort grep { $allow{$_} =~ /profile=node/ } keys %allow ], [ sort(@nodes, 'bundle-refresh') ], 'the allowlist holds exactly the node scripts of the layer, and bundle-refresh, with the node profile');

# no storage, pool, mirror or iSCSI script: the base holds no pool
my @pool = grep { (/^(?:storage|mirror|iscsi|leg|dataset|zfs)-/ && $_ ne 'storage-controller') || $_ eq 'image-fetch' } @nodes;
ok($node{'storage-controller'}, 'storage-controller is in the layer: a layer host on an HPE machine needs it');
is_deeply(\@pool, [], 'no pool, mirror or iSCSI script is in the layer (a base holds none, WORKLOADS.md "The base"); storage-controller holds none');

# ---- the bundle: built twice, the same bytes; unpacked, it holds what the allowlist names and the init starts
my $w = tempdir(CLEANUP => 1);
sub build {
    my ($out, $t) = @_;
    my $rc = system('bash', '-c', 'source "$1/lib/functions.d/node-bundle-functions.sh"; hps_log() { :; }; node_bundle_tar "$1" layer > "$2"', 'x', $t, $out);
    return $rc == 0;
}
ok(build("$w/a.tgz", $tree) && build("$w/b.tgz", $tree), 'the layer bundle is built');
is(slurp("$w/a.tgz"), slurp("$w/b.tgz"), 'twice, the same bytes (deterministic)');
mkdir "$w/x";
is(system('tar', '-xzf', "$w/a.tgz", '-C', "$w/x"), 0, 'it unpacks');
for my $n (sort keys %allow) {
    ok(-f "$w/x/actions/$n", "$n: the bundle holds the script the allowlist names") or next;
    ok(-x "$w/x/actions/$n", "$n: and it is executable");
}
for my $f (qw(init allowlist defaults bootstrap.sh rollback-on-failure adapter/debian.sh lib/init-common lib/hps-conf.sh lib/hps-log-forward lib/hps-log-send units/hps-log-forward.service)) { ok(-f "$w/x/$f", "$f is in the bundle") }
is(slurp("$w/x/allowlist"), slurp("$tree/bootstrap/allowlist"), 'the bundle\'s allowlist is the tree\'s');
# every unit the init starts or names is in the bundle
my $init = slurp("$tree/bootstrap/init");
my %started = map { $_ => 1 } $init =~ /\b(hps-[a-z-]+\.(?:service|target|timer))\b/g;
for my $u (sort keys %started) { ok(-f "$w/x/units/$u", "$u (named by init) is a unit in the bundle") }
for my $u (map { s{^.*/}{}r } glob("$w/x/units/*")) { ok($started{$u} || $u =~ m{^hps-(?:reserve-refresh.service|state-unlock.service)$} || $u eq 'hps-host-vm@.service',"$u (in the bundle) is started by init or by a unit init starts") }
# every module the guard loads is in the bundle
my %need;
my @q = ('HPS::DhcpGuard', 'HPS::Event');
while (my $m = shift @q) {
    next if $need{$m}++;
    (my $f = "$tree/lib/perl/$m.pm") =~ s{HPS::}{HPS/}g;
    $f =~ s{::}{/}g;
    push @q, slurp($f) =~ /^\s*(?:use|require)\s+(HPS::[A-Za-z:]+)/mg;
}
for my $m (sort keys %need) {
    (my $p = "$w/x/lib/perl/$m.pm") =~ s{::}{/}g;
    ok(-f $p, "$m (needed by the guard) is in the bundle");
}
# no secret in the bundle
my @sec = grep { /(?:\.key|\.pem|secret|token|password)/i } map { s{^\./}{}r } split /\n/, `tar -tzf $w/a.tgz`;
is_deeply(\@sec, [], 'no file of the bundle is named like a key, a token or a secret');

# ---- the documented list: docs/BOOTSTRAP.md, the fenced block "layer-bundle", one path per line
my $doc = slurp("$tree/docs/BOOTSTRAP.md");
my ($block) = $doc =~ /^```layer-bundle\n(.*?)^```$/ms;
ok(defined $block, 'docs/BOOTSTRAP.md has the layer-bundle list');
my @doc = grep { length } map { s/\s+.*//r } split /\n/, ($block // '');
my @real = sort map { s{^\./}{}r } grep { !m{/$} } split /\n/, `tar -tzf $w/a.tgz`;
# the Perl modules and the actions are listed by group in the doc, so the comparison is on the expanded paths
my %docset = map { $_ => 1 } @doc;
my @missing_in_doc = grep { !$docset{$_} } @real;
my %realset = map { $_ => 1 } @real;
my @missing_in_bundle = grep { !$realset{$_} } @doc;
is_deeply(\@missing_in_doc, [], 'every file of the bundle is in the docs\' list') or diag("@missing_in_doc");
is_deeply(\@missing_in_bundle, [], 'every path of the docs\' list is in the bundle') or diag("@missing_in_bundle");

done_testing;
