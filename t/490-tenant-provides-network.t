#!/usr/bin/env perl
# A tenant declares its router: vms[N].provides_network, true or false only (docs/TENANTS.md, "Define through the tenant
# credential"). It is a STORED field, so define and define --replace take it with nothing changed on a running guest. The
# top level, a string, a number and null are refused naming the field; priority and the other operator fields stay refused.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use MoveFixture;
use TenantFixture;
use HPS::Workload;
use HPS::Workload::Tenant;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };
sub err_of { my ($code) = @_; eval { $code->(); 1 } and return undef; return $@ }
sub msg { my ($e) = @_; return !defined $e ? '' : ref $e ? $e->message : "$e" }
sub kind { my ($e) = @_; return ref $e ? $e->kind : 'plain' }

my ($f, $wl) = MoveFixture::setup(hosts => ['ca']);
TenantFixture::alloc($f, 'acme', hosts => ['ca'], disk_hosts => [ 'sch-001', 'sch-002' ], mem_mib => 8192, vcpus => 8, disk_gib => 200, workloads => 20);
local $MoveFixture::LIMIT{ca} = 100000;

# the definition text with provides_network set by hand (the text, so a string or a number stays what it is)
sub text_with {
    my ($name, $literal) = @_;
    my $t = TenantFixture::tdef($name);
    $t->{vms}[0]{provides_network} = '@@PN@@';
    my $text = MoveFixture::js($t);
    $text =~ s/"\@\@PN\@\@"/$literal/ or die 'no placeholder in the text';
    return $text;
}
sub define_with { my ($name, $literal, %o) = @_; my $p = HPS::Workload::Tenant::prepare($wl, 'acme', $name, text_with($name, $literal)); return $wl->define($name, $p, as_tenant => 'acme', %o) }

for my $bad ('"true"', '1', '0', 'null', '"false"', '[]', '{}') {
    my $e = err_of(sub { HPS::Workload::Tenant::prepare($wl, 'acme', 'r1', text_with('r1', $bad)) });
    is(kind($e), 'refused', "define: provides_network $bad is refused");
    is(msg($e), 'vms[0].provides_network must be true or false', "define: provides_network $bad names the field and the rule");
}

{
    my $e = err_of(sub { define_with('r1', 'true') });
    ok(!$e, 'define: provides_network true is accepted') or diag msg($e);
    is(MoveFixture::def_of($wl, 'r1')->{vms}[0]{provides_network}, JSON::PP::true, 'define: stored as a JSON true');
    like(scalar do { open(my $h, '<', $wl->definition_path('r1')) or die; local $/; <$h> }, qr/"provides_network" : true/, 'define: the stored text has the boolean, as the operator path stores it');
    $e = err_of(sub { define_with('r2', 'false') });
    ok(!$e, 'define: provides_network false is accepted') or diag msg($e);
    ok(JSON::PP::is_bool(MoveFixture::def_of($wl, 'r2')->{vms}[0]{provides_network}) && !MoveFixture::def_of($wl, 'r2')->{vms}[0]{provides_network}, 'define: stored as a JSON false');
}

# define --replace of a workload that exists: the field is STORED
{
    my $p = HPS::Workload::Tenant::prepare($wl, 'acme', 'r3', MoveFixture::js(TenantFixture::tdef('r3')));
    $wl->define('r3', $p, as_tenant => 'acme');
    ok(!exists MoveFixture::def_of($wl, 'r3')->{vms}[0]{provides_network}, 'replace: the first definition has none');
    my $e = err_of(sub { define_with('r3', 'true', replace => 1) });
    ok(!$e, 'replace: provides_network true is accepted') or diag msg($e);
    is(MoveFixture::def_of($wl, 'r3')->{vms}[0]{provides_network}, JSON::PP::true, 'replace: stored true');
    my $r = $wl->define('r3', HPS::Workload::Tenant::prepare($wl, 'acme', 'r3', text_with('r3', 'false')), as_tenant => 'acme', replace => 1, dry_run => 1);
    ok($r->{dry_run}, 'replace: a dry run to false is accepted');
    for my $bad ('"true"', '1', 'null') {
        $e = err_of(sub { define_with('r3', $bad, replace => 1) });
        is(msg($e), 'vms[0].provides_network must be true or false', "replace: $bad refused naming the field");
    }
    is(MoveFixture::def_of($wl, 'r3')->{vms}[0]{provides_network}, JSON::PP::true, 'replace: the refusals left the stored true');
}

# the top level is refused (the field is per machine), and nothing else of the operator fields is admitted with it
{
    my $t = TenantFixture::tdef('r4');
    $t->{provides_network} = JSON::PP::true;
    like(msg(err_of(sub { HPS::Workload::Tenant::prepare($wl, 'acme', 'r4', MoveFixture::js($t)) })), qr/\Aprovides_network is not available to a tenant\z/, 'top level: refused');
    for my $k (qw(priority compute_host boot_server boot_nic cpu_weight)) {
        $t = TenantFixture::tdef('r4');
        $t->{vms}[0]{$k} = 1;
        like(msg(err_of(sub { HPS::Workload::Tenant::prepare($wl, 'acme', 'r4', MoveFixture::js($t)) })), qr/\Avms\[0\]\.\Q$k\E is not available to a tenant\z/, "vm $k: still refused");
    }
}

done_testing;
