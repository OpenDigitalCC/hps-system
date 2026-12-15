#!/usr/bin/env perl
# The cluster-settings forms of the operator menu (operator-menu/README.md): the generator
# operator-menu/bin/hps-menu-gen-settings reads the question catalogue and writes the forms; the forms in the tree
# are generated, and this test fails when they drift from the catalogue (a fixture of it, and the live one the tool
# gives with no boot server). The helper hps-menu-settings is run against a temporary registry through
# a local client, so the Check refusals and the file Save write are the real tool's.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Registry;

my $root = "$Bin/..";
my $gen  = "$root/operator-menu/bin/hps-menu-gen-settings";
my $set  = "$root/operator-menu/bin/hps-menu-settings";
my $fix  = "$root/operator-menu/fixtures/questions.json";
my $dir  = "$root/operator-menu/hps/hps.d";

sub slurp {
    my ($f) = @_;
    open( my $fh, '<', $f ) or die "$f: $!";
    local $/;
    my $t = <$fh>;
    return defined $t ? $t : q{};
}

# run(ENV HASH, CMD ...): (status, stdout, stderr); the command is run with an argument list, no shell
sub run {
    my ( $env, @cmd ) = @_;
    my $tmp = tempdir( CLEANUP => 1 );
    my $pid = fork();
    die "fork: $!" unless defined $pid;
    if ( !$pid ) {
        @ENV{ keys %{$env} } = values %{$env};
        open( STDIN,  '<', '/dev/null' ) or exit 126;
        open( STDOUT, '>', "$tmp/out" )  or exit 126;
        open( STDERR, '>', "$tmp/err" )  or exit 126;
        exec { $cmd[0] } @cmd or exit 127;
    }
    waitpid( $pid, 0 );
    return ( $? >> 8, slurp("$tmp/out"), slurp("$tmp/err") );
}

# The fields of a form file: [ { id, label, required, default, option, enabled, type, list_cmd } ... ], and its action.
sub parse_form {
    my ($text) = @_;
    my @fields;
    while ( $text =~ /^field \{\n(.*?)^\}\n/msg ) {
        my %f = $1 =~ /^\s+(\w+)\s*=\s*(.*?)\s*$/mg;
        push @fields, \%f;
    }
    my ($action) = $text =~ /^action \{ (.*) \}$/m;
    return ( \@fields, $action );
}

my @catalogue = @{ decode_json( slurp($fix) ) };
my %q         = map { $_->{key} => $_ } @catalogue;

my @BASIC = qw(DESCRIPTION network_dns_domain network_dhcp_iface network_dhcp_cidr network_dhcp_rangesize network_storage_count
    network_storage_base_vlan network_storage_subnet_base network_storage_subnet_cidr network_storage_mtu network_syslog_server
    network_name_server network_time_server);

# --- the generator on the fixture
my $out = tempdir( CLEANUP => 1 );
my ( $rc, $so, $se ) = run( {}, $gen, '--questions', $fix, '--out', $out );
is( $rc, 0, 'the generator writes the forms from the fixture' ) or diag $se;
my @written = sort map { s{.*/}{}r } glob("$out/*.form");
is_deeply(
    \@written,
    [ map { "$_.form" } qw(settings-apply settings-check settings-more-apply settings-more-check settings-more-save settings-save) ],
    'six forms: check, apply and save of the questions and of the more settings'
);

my ( $f_check, $a_check ) = parse_form( slurp("$out/settings-check.form") );
is_deeply( [ map { $_->{id} } @{$f_check} ], \@BASIC, 'the first form asks the questions of the original script, in its order' );

# the original script's questions are the catalogue entries it asks (menu = true), in the catalogue's order
my @menu_keys = map { $_->{key} } grep { $_->{menu} } @catalogue;
my @in_form   = grep { my $k = $_; grep { $_ eq $k } @menu_keys } map { $_->{id} } @{$f_check};
is_deeply( \@in_form, \@menu_keys, 'every question the catalogue marks as a menu question is in the form, in catalogue order' );
ok( !( grep { $_->{id} eq 'name' || $_->{id} eq 'CLUSTER_NAME' } @{$f_check} ), 'the cluster name is not a field here' );

for my $f ( @{$f_check} ) {
    my $c = $q{ $f->{id} };
    is( $f->{label} =~ /\A\Q$c->{prompt}\E/ ? 1 : 0, 1, "$f->{id}: the label is the catalogue prompt" );
    is( ( $f->{required} // q{} ) eq 'YES' ? 1 : 0, $c->{required} ? 1 : 0, "$f->{id}: required as in the catalogue" );
    if ( defined $c->{default} && length $c->{default} ) {
        is( $f->{default}, "const:$c->{default}", "$f->{id}: default from the catalogue" );
    }
    else { ok( !exists $f->{default}, "$f->{id}: no default when the catalogue has none" ) }
    is( $f->{option}, "$f->{id}=", "$f->{id}: one key = value argument" );
}
is( $q{network_dns_domain}{default}, 'cluster.local', 'the fixture holds the documented default of the DNS domain' );
is( $q{network_storage_count}{default}, '2', 'and of the storage network count' );
like( ( grep { $_->{id} eq 'network_storage_mtu' } @{$f_check} )[0]{list_cmd}, qr/"1500","9000"/, 'a two-value enum is a pick-list' );
like( ( grep { $_->{id} eq 'network_dhcp_rangesize' } @{$f_check} )[0]{type}, qr/\AINTEGER\z/, 'an int rule is an INTEGER field' );

# the actions
like( $a_check, qr/\Arun\(argv\):hps-menu-settings check%\{DESCRIPTION\}%\{network_dns_domain\}/, 'Check is a dry run through the helper' );
my ( undef, $a_apply ) = parse_form( slurp("$out/settings-apply.form") );
like( $a_apply, qr/\Arun\(argv,confirm,log\):hps-menu-settings apply%\{DESCRIPTION\}/, 'Apply asks first' );
my ( $f_save, $a_save ) = parse_form( slurp("$out/settings-save.form") );
is( $f_save->[-1]{id}, 'HPS_FILE', 'Save to file has a file field' );
is( $f_save->[-1]{default}, 'const:~/hps-cluster.conf', 'whose default is ~/hps-cluster.conf' );
like( $a_save, qr/\Arun\(argv\):hps-menu-settings save%\{HPS_FILE\}%\{DESCRIPTION\}/, 'and Save passes it' );

# the more settings: the decisions of docs/IMPLEMENTOR.md; the JSON key is shown, not edited
my ( $f_more, $a_more ) = parse_form( slurp("$out/settings-more-check.form") );
my %more = map { $_->{id} => $_ } @{$f_more};
for my $k (qw(network_static_start network_min_link_mbps operator_api_listen repo_host egress_proxy repo_upstream dhcp_guard
    dhcp_guard_allow monitor_disk_warn_pct monitor_disk_crit_pct log_retention_days storage_zvol_sync boot_stall_window_seconds
    boot_stall_metal_reset network_time_upstream onboard_new_machines audit_max_concurrent)) {
    ok( $more{$k}, "More settings has $k" );
}
like( $more{onboard_new_machines}{list_cmd}, qr/"offer","audit"/, 'New machines is an offer or audit pick-list' );
is( $more{onboard_new_machines}{default}, 'const:audit', 'whose default is what an unset key means, audit' );
is( $more{audit_max_concurrent}{type}, 'INTEGER', 'Audits at once is a number' );
like( $a_more, qr/%\{onboard_new_machines\}%\{audit_max_concurrent\}\z/, 'and both are sent by the action' );
ok( $more{RO_network_layout}, 'the JSON-valued network_layout is in the form' );
is( $more{RO_network_layout}{enabled}, 'NO', 'but only to read' );
ok( !exists $more{RO_network_layout}{option}, 'and sends nothing' );
unlike( $a_more, qr/network_layout/, 'the action does not name it' );
is( $more{dhcp_guard}{default}, 'const:report', 'a default of the more settings' );
like( $more{repo_upstream}{list_cmd}, qr/"true","false"/, 'a bool is a true or false pick-list' );

# --- drift: the forms in the tree are what the generator writes, from the fixture and from the live catalogue
( $rc, $so, $se ) = run( {}, $gen, '--questions', $fix, '--check', $dir );
is( $rc, 0, 'the forms in the tree are what the generator writes from the fixture' ) or diag $se;
my ( $qrc, $live ) = run( {}, $^X, "-I$root/lib/perl", "$root/bin/hps-cluster-config", 'questions', '--json' );
is( $qrc, 0, 'the catalogue is read locally with no boot server' );
open( my $lf, '>', "$out/live.json" ) or die;
print {$lf} $live;
close $lf;
( $rc, $so, $se ) = run( {}, $gen, '--questions', "$out/live.json", '--check', $dir );
is( $rc, 0, 'and from the live catalogue: no drift' ) or diag $se;

# a form that was edited by hand, or a catalogue that changed, is named
open( my $ef, '>>', "$out/settings-check.form" ) or die;
print {$ef} "# edited\n";
close $ef;
( $rc, $so, $se ) = run( {}, $gen, '--questions', $fix, '--check', $out );
is( $rc, 1, 'a changed form is a failure' );
like( $se, qr/settings-check\.form differs from the catalogue/, 'which names the form' );

my @short = grep { $_->{key} ne 'network_syslog_server' } @catalogue;
open( my $sf, '>', "$out/short.json" ) or die;
print {$sf} encode_json( \@short );
close $sf;
( $rc, $so, $se ) = run( {}, $gen, '--questions', "$out/short.json", '--out', $out );
isnt( $rc, 0, 'a key the catalogue no longer has stops the generator' );
like( $se, qr/no key network_syslog_server/, 'and is named' );

# --- hps-menu-settings against a temporary registry, through a local client
my $base = tempdir( CLEANUP => 1 );
make_path("$base/clusters/lab/cluster.db");
{
    local $ENV{HPS_CONFIG_BASE}     = $base;
    local $ENV{HPS_SYSTEM_REGISTRY} = "$base/system.db";
    HPS::Registry->new->system_set( 'ACTIVE_CLUSTER', 'lab' );
}
my %env = (
    HPS_CONFIG_BASE         => $base,
    HPS_SYSTEM_REGISTRY     => "$base/system.db",
    HPS_MENU_OP             => "$root/scripts/tests/data/operator-menu/local-cluster-config-op",
    HPS_MENU_CONF           => "$base/none.conf",
    HOME                    => $base,
);
my @good = ( 'DESCRIPTION=Lab cluster', 'network_dns_domain=lab.example', 'network_dhcp_iface=eth0', 'network_dhcp_cidr=10.99.1.1/24',
    'network_dhcp_rangesize=50', 'network_storage_count=2', 'network_storage_base_vlan=31', 'network_storage_subnet_cidr=24',
    'network_syslog_server=10.99.1.1', 'network_name_server=' );

( $rc, $so, $se ) = run( \%env, $set, 'check', @good );
is( $rc, 0, 'Check of good values passes' ) or diag "$so$se";
like( $so, qr/Check: a dry run of 9 key\(s\); nothing is written/, 'an empty value is left out' );
( $rc, $so, $se ) = run( \%env, $set, 'init' );
unlike( $so, qr/DESCRIPTION=/, 'a check wrote nothing: the registry holds no description' );

( $rc, $so, $se ) = run( \%env, $set, 'check', @good, 'network_storage_count=99' );
isnt( $rc, 0, 'a refused value fails the check' );
like( "$so$se", qr/network_storage_count/, 'and the refusal names the key' );

( $rc, $so, $se ) = run( \%env, $set, 'apply', @good );
is( $rc, 0, 'Apply writes' ) or diag "$so$se";
( $rc, $so, $se ) = run( \%env, $set, 'init' );
is( $rc, 0, 'init reads the cluster back' );
like( $so, qr/^DESCRIPTION=Lab cluster$/m,        'init gives the description as ID=value' );
like( $so, qr/^network_dns_domain=lab\.example$/m, 'and the domain' );
unlike( $so, qr/^#/m, 'and no comment line' );

# Save to file: mode 0600, a file apply --dry-run accepts, a key = value file
my $file = "$base/saved.conf";
( $rc, $so, $se ) = run( \%env, $set, 'save', "--file=$file", @good );
is( $rc, 0, 'Save to file works' ) or diag "$so$se";
is( sprintf( '%04o', ( stat $file )[2] & 07777 ), '0600', 'the file is mode 0600' );
my $saved = slurp($file);
like( $saved, qr/^DESCRIPTION = Lab cluster$/m, 'it holds key = value lines' );
unlike( $saved, qr/network_name_server/, 'an empty value is not written' );
my ( $drc, $dout, $derr ) = run( \%env, $^X, "-I$root/lib/perl", "$root/bin/hps-cluster-config", 'apply', $file, '--dry-run' );
is( $drc, 0, 'hps-cluster-config apply --dry-run accepts the saved file' ) or diag $derr;
( $rc, $so, $se ) = run( \%env, $set, 'save', "--file=$file", 'DESCRIPTION=Second' );
is( $rc, 0, 'a second save replaces the first' );
like( slurp($file), qr/^DESCRIPTION = Second$/m, 'with the new content' );
is( sprintf( '%04o', ( stat $file )[2] & 07777 ), '0600', 'still mode 0600' );
is_deeply( [ glob("$file.tmp.*") ], [], 'no temporary file is left' );
( $rc, $so, $se ) = run( \%env, $set, 'save', "--file=$base/nodir/x.conf", 'DESCRIPTION=x' );
isnt( $rc, 0, 'a path that cannot be written is an error' );

# Load a file
( $rc, $so, $se ) = run( \%env, $set, 'file-check', "--file=$file" );
is( $rc, 0, 'Load a file and check: the file is accepted' ) or diag "$so$se";
open( my $bf, '>', "$base/bad.conf" ) or die;
print {$bf} "network_storage_count = 99\n";
close $bf;
( $rc, $so, $se ) = run( \%env, $set, 'file-check', "--file=$base/bad.conf" );
isnt( $rc, 0, 'a file with a refused value fails the check' );
( $rc, $so, $se ) = run( \%env, $set, 'file-apply', "--file=$base/missing.conf" );
isnt( $rc, 0, 'a file that is not there is an error' );

# arguments that are not KEY=VALUE, and a value with a line break, are refused
( $rc, $so, $se ) = run( \%env, $set, 'check', 'not a pair' );
isnt( $rc, 0, 'an argument that is not KEY=VALUE is refused' );
( $rc, $so, $se ) = run( \%env, $set, 'check', "DESCRIPTION=a\nb=c" );
isnt( $rc, 0, 'a value with a line break is refused' );

done_testing();
