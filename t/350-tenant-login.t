#!/usr/bin/env perl
# Tenant-bound logins through hps-tenant-admin login-issue, login-list and login-revoke
# (HPS::TenantLogin over HPS::Operator, docs/TENANTS.md "Logins for a tenant"): a login is
# always bound to a tenant that has an allocation; only tenant-bound logins are listed or
# revoked, and only by the tenant they are bound to; the login text is in no log line.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use File::Path qw(make_path);
use Digest::SHA qw(sha256_hex);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use TenantFixture;
use HPS::Keysafe;
use HPS::Operator;
use HPS::Log;
use HPS::Allocation;
use HPS::TenantLogin;

my ($f, $wl, $tmp, $env) = TenantFixture::setup();
local @ENV{ keys %$env } = values %$env;
make_path("$f->{base}/conf", "$tmp/shim");
local $ENV{CTRL_EXEC_DISPATCHER_CONF_DIR} = "$f->{base}/conf";
local $ENV{HPS_WORKLOAD_NO_SYSLOG} = 0;    # log through the shim logger below
local $ENV{ENVEXEC_CALLER_NAME} = 'alice';
local $ENV{PATH} = "$tmp/shim:$ENV{PATH}";
my $syslog = "$tmp/syslog";
open(my $lg, '>', "$tmp/shim/logger") or die;
print {$lg} "#!/bin/sh\necho \"\$*\" >> '$syslog'\n";
close $lg;
chmod 0755, "$tmp/shim/logger";

my $reg = $f->{reg};
my $ks  = HPS::Keysafe->new(registry => $reg);
my $op  = HPS::Operator->new(keysafe => $ks, export_path => "$f->{base}/conf/hps-operators");
sub admin { return TenantFixture::run_cli($tmp, 'hps-tenant-admin', [@_]) }
sub hookfile { return TenantFixture::slurp("$f->{base}/conf/hps-operators") }
sub logs { return -e $syslog ? TenantFixture::slurp($syslog) : '' }
sub has { return $ks->has_secret("operator-$_[0]") ? 1 : 0 }

# a full operator that must never be reachable through the tenant verbs
my $olga = $op->issue('olga');

#--- issue needs a tenant with an allocation
{
    my ($rc, $out, $err) = admin('login-issue', 'acme', 'tina');
    is($rc, 3, 'no allocation: refused (3)');
    like($err, qr/tenant acme has no allocation/, 'and says why');
    is($out, '', 'nothing on stdout');
    ok(!has('tina'), 'nothing stored');
}

TenantFixture::alloc($f, 'acme');
TenantFixture::alloc($f, 'beta');

#--- issue
my ($tok, $tina_out);
{
    my ($rc, $out, $err) = admin('login-issue', 'acme', 'tina');
    is($rc, 0, 'login-issue exits 0') or diag $err;
    $tina_out = $out;
    like($out, qr/^name = tina\ntenant = acme\n/m, 'the login file names the name and the tenant');
    like($out, qr/^agent = /m, 'it has the agent line, as hps-operator issue prints');
    ($tok) = $out =~ /^token = (hpsop_[0-9a-f]{64})$/m;
    ok($tok, 'it carries a token') or BAIL_OUT('no token');
    is_deeply($op->lookup($tok), { name => 'tina', tenant => 'acme' }, 'the token verifies through HPS::Operator and is bound to acme');
    my $rec = decode_json($ks->get_secret('operator-tina'));
    is($rec->{tenant}, 'acme', 'the stored record is bound to acme');
    is($rec->{by}, 'alice', 'and records who issued it (the ctrl-exec caller name)');
    is($rec->{sha256}, sha256_hex($tok), 'the record holds the digest only');
    like(hookfile(), qr/^tina [0-9a-f]{64} acme$/m, 'the hook file has the tenant as the third field');
    unlike($err, qr/hpsop_/, 'stderr holds no token');
    my ($rc2, $out2, $err2) = admin('login-issue', 'acme', 'tina');
    is($rc2, 3, 'a second login for the same name is refused');
    unlike($out2 . $err2, qr/hpsop_/, 'and prints no token');
    is($op->lookup($tok)->{tenant}, 'acme', 'the first login is unchanged');
}

#--- no login without a tenant, by any argument spelling
{
    my $before = join ',', map { $_->{name} } @{ $op->list };
    my @tries = (
        [ 'login-issue', '', 'zed' ], [ 'login-issue', '-', 'zed' ], [ 'login-issue', '--', 'zed' ], [ 'login-issue', 'none', 'zed' ],
        [ 'login-issue', 'null', 'zed' ], [ 'login-issue', ' ', 'zed' ], [ 'login-issue', '*', 'zed' ], [ 'login-issue', '0', 'zed' ],
        [ 'login-issue', 'ACME', 'zed' ], [ 'login-issue', "acme\n", 'zed' ], [ 'login-issue', 'zed' ], [ 'login-issue' ],
        [ 'login-issue', 'zed', 'acme', 'extra' ], [ 'login-issue', '--tenant', 'acme', 'zed' ], [ 'login-issue', '--tenant=', 'zed' ],
        [ 'login-issue', '--no-tenant', 'zed' ], [ 'login-issue', 'acme', '' ], [ 'login-issue', 'acme', 'Zed' ], [ 'login-issue', 'zed', 'acme' ],
        [ '--json', 'login-issue', 'acme', 'zed' ], [ 'login-issue', 'acme', 'zed', '--json' ],
    );
    for my $t (@tries) {
        my ($rc, $out, $err) = admin(@$t);
        my $label = join ' ', map { s/\n/\\n/gr } @$t;
        isnt($rc, 0, "login-issue '$label' does not succeed");
        unlike($out, qr/hpsop_|token =/, "  and prints no login");
    }
    ok(!has('zed'), 'no login named zed exists after any of them');
    is(join(',', map { $_->{name} } @{ $op->list }), $before, 'the set of credentials is unchanged');
    ok(!(grep { !defined $_->{tenant} && $_->{name} ne 'olga' } @{ $op->list }), 'no full operator appeared');
    my $e = eval { HPS::TenantLogin->new(registry => $reg, operator => $op)->issue(undef, 'zed'); 1 } ? undef : $@;
    is(ref $e && $e->kind, 'usage', 'the module itself refuses an undefined tenant');
    ok(!has('zed'), 'and stores nothing');
}

#--- list: tenant-bound only
{
    TenantFixture::alloc($f, 'acme');
    admin('login-issue', 'beta', 'bea');
    my ($rc, $out) = admin('login-list');
    is($rc, 0, 'login-list exits 0');
    like($out, qr/^tina\s+tenant acme\s+issued \d{4}-\S+ by alice$/m, 'tina is listed with her tenant and who issued');
    like($out, qr/^bea\s+tenant beta /m, 'and bea');
    unlike($out, qr/olga/, 'a full operator is not listed');
    unlike($out, qr/hpsop_|[0-9a-f]{64}/, 'no token or digest');
    ($rc, $out) = admin('login-list', 'acme');
    like($out, qr/^tina /m, 'login-list acme: tina');
    unlike($out, qr/bea|olga/, 'and only hers');
    ($rc, $out) = admin('login-list', 'gamma');
    like($out, qr/^no tenant logins$/m, 'a tenant with none: says so');
    ($rc, $out) = admin('login-list', '--json');
    my $j = decode_json($out);
    is_deeply([ map { $_->{name} } @$j ], [qw(bea tina)], 'login-list --json: the tenant-bound names, sorted');
    ok(!(grep { !defined $_->{tenant} } @$j), 'and no entry without a tenant');
    unlike($out, qr/sha256|hpsop_/, 'no digest key');
    ($rc) = admin('login-list', 'Acme');
    is($rc, 2, 'a malformed tenant is a usage error');
    ($rc) = admin('login-list', 'acme', 'beta');
    is($rc, 2, 'two tenants: usage');
}

#--- revoke: exactly the named tenant's login
{
    my ($rc, $out, $err) = admin('login-revoke', 'acme', 'olga');
    is($rc, 4, 'revoking a full operator through the tenant verb: not found (4)');
    my $full = $err =~ s/olga/NAME/gr;
    ok($op->lookup($olga->{token}), 'the full operator still works');
    like(hookfile(), qr/^olga [0-9a-f]{64}$/m, 'and is still in the hook file');

    my ($rc2, $out2, $err2) = admin('login-revoke', 'acme', 'nobody');
    is($rc2, 4, 'an unknown name: not found (4)');
    is($err2 =~ s/nobody/NAME/gr, $full, 'the same text as for the full operator');

    my ($rc3, $out3, $err3) = admin('login-revoke', 'beta', 'tina');
    is($rc3, 4, 'a login of another tenant: not found (4)');
    is($err3 =~ s/tina/NAME/r =~ s/beta/T/r, $full =~ s/acme/T/r, 'the same text again');
    is($op->lookup($tok)->{tenant}, 'acme', 'tina still works');

    my ($rc4) = admin('login-revoke', 'acme');
    is($rc4, 2, 'a missing name: usage');
    my ($rc5) = admin('login-revoke', '', 'tina');
    isnt($rc5, 0, 'an empty tenant does not revoke');
    ok($op->lookup($tok), 'tina still works');

    my ($rc6, $out6, $err6) = admin('login-revoke', 'acme', 'tina');
    is($rc6, 0, 'the named tenant revokes its login') or diag $err6;
    like($out6, qr/^revoked login tina of tenant acme$/m, 'and is told');
    ok(!defined $op->lookup($tok), 'the token no longer verifies');
    unlike(hookfile(), qr/^tina /m, 'gone from the hook file');
    my ($rc7) = admin('login-revoke', 'acme', 'tina');
    is($rc7, 4, 'again: not found');

    # a tenant login revoked even after its allocation is gone
    admin('login-issue', 'beta', 'bob');
    HPS::Allocation::unset($reg, 'lab', 'beta');
    my ($rc8) = admin('login-revoke', 'beta', 'bob');
    is($rc8, 0, 'revoke needs no allocation');
}

#--- the login text is in no log line, and the lines are readable
{
    my $log = logs();
    ok(length $log, 'the tool logged');
    unlike($log, qr/hpsop_/, 'no token in any log line');
    unlike($log, qr/\Q$tok\E/, 'not this one either');
    unlike($log, qr/[0-9a-f]{64}/, 'no 64 hex digits (digest) in any log line');
    unlike($log, qr/token =|agent =|url =|BEGIN CERTIFICATE/, 'no part of the login file');
    my @lines = split /\n/, $log;
    my ($issue) = grep { /login tina issued for tenant acme by alice/ } @lines;
    ok($issue, 'an event line says who issued the login');
    like($issue, qr/HPS-EVENT pri=notice kind=auth subject=acme state=done/, 'it is an auth event for the tenant');
    my ($rev) = grep { /login tina revoked for tenant acme by alice/ } @lines;
    ok($rev, 'an event line says who revoked it');
    ok(!HPS::Log::is_secret($_), "readable by hps-log: $_") for grep { /login/ } @lines;
    my ($no) = grep { /login olga not revoked for tenant acme/ } @lines;
    ok($no, 'a revoke of a full operator is logged as not done');
    unlike($issue, qr/\b(?:error|fail|failed|refused|denied)\b/i, 'the issue line does not read as an error');
}

#--- the hps-operator tool still prints the same file for the root path
{
    my ($rc, $out) = TenantFixture::run_cli($tmp, 'hps-operator', ['issue', 'rita', '--tenant', 'acme']);
    is($rc, 0, 'hps-operator issue --tenant is unchanged');
    like($out, qr/^name = rita\ntenant = acme\nagent = /m, 'and prints the same login file');
    my ($rc2, $out2) = TenantFixture::run_cli($tmp, 'hps-operator', ['list']);
    like($out2, qr/^rita\s+issued \d{4}-\S+\s+tenant acme$/m, 'its list is unchanged');
    ok(!exists decode_json($ks->get_secret('operator-rita'))->{by}, 'a root-issued record has no by');
}

done_testing;
