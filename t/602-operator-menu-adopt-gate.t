#!/usr/bin/env perl
# The Hosts items of the HPS Console TUI that adopt or ignore a machine, show its audit and give it a role
# (docs/OPERATOR-MENU.md, "New machines, adopt, ignore and the role"). The forms that call hps-menu-op are
# checked by t/601-operator-menu-gate.t. The ones here call the helpers hps-menu-hosts and hps-menu-pick, which
# call the product through hps-menu-op: each helper is run with a recording stand-in for the operator client
# (scripts/tests/data/operator-menu/fake-hps-op), and every call it recorded is run through the real ips-admin
# gate (ips-admin/hps-onboard) with a stub in place of the tool, unfrozen and frozen. The gate admits every verb
# form the helpers use; while the state is frozen the reads (offered, roles, list) stay open and the writes are
# refused, so the menu shows the state of a frozen cluster and changes none.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use JSON::PP;
use FindBin qw($Bin);

my $root = "$Bin/..";
my $bin  = "$root/operator-menu/bin";
my $fake = "$root/scripts/tests/data/operator-menu/fake-hps-op";

sub slurp {
    my ($f) = @_;
    open( my $fh, '<', $f ) or return q{};
    local $/;
    my $t = <$fh>;
    return defined $t ? $t : q{};
}

my $work = tempdir( CLEANUP => 1 );
mkdir "$work/$_" for qw(sys sys/bin bin hps-config log);
open( my $hc, '>', "$work/hps.conf" ) or die;
print {$hc} "HPS_SYSTEM_BASE=$work/sys\n";
close $hc;
open( my $s, '>', "$work/sys/bin/hps-onboard" ) or die;
print {$s} "#!/bin/bash\necho \"tool=\${0##*/} args=\$*\"\n";
close $s;
chmod 0755, "$work/sys/bin/hps-onboard";
open( my $lg, '>', "$work/bin/logger" ) or die;
print {$lg} "#!/bin/bash\nexit 0\n";
close $lg;
chmod 0755, "$work/bin/logger";

# run(ENV, CMD...): ( status, stdout, stderr ); no shell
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

sub run_gate {
    my ( $tool, @args ) = @_;
    my ( $rc, $out, $err ) = run( { HPS_BASE => $work, PATH => "$work/bin:$ENV{PATH}" }, "$root/ips-admin/$tool", @args );
    return ( $rc, $out . $err );
}

# calls_of(CMD...): the calls the helper made to the client, [ [tool, args...], ... ], in order
sub calls_of {
    my (@cmd) = @_;
    unlink "$work/log/argv.jsonl", "$work/log/count";
    my ( $rc, $out, $err ) = run( { HPS_MENU_HOSTS_OP => $fake, HPS_MENU_PICK_OP => $fake, FAKE_OP_LOG => "$work/log" }, @cmd );
    my @calls = map { decode_json($_) } grep { length } split /\n/, slurp("$work/log/argv.jsonl");
    return ( $rc, $out, $err, @calls );
}

my @CASES = (
    [ 'offered',                  "$bin/hps-menu-hosts", 'offered' ],
    [ 'ignored',                  "$bin/hps-menu-hosts", 'offered', '--ignored' ],
    [ 'adopt one',                "$bin/hps-menu-hosts", 'adopt', '52:54:00:aa:01:01' ],
    [ 'adopt all',                "$bin/hps-menu-hosts", 'adopt', 'all' ],
    [ 'roles',                    "$bin/hps-menu-hosts", 'roles', '52:54:00:aa:00:09' ],
    [ 'assign',                   "$bin/hps-menu-hosts", 'assign', '52:54:00:aa:00:09', '--type', 'SCH', '--profile', 'STARTER', '--os', 'x86_64:nixos:26.05', '--override', 'no' ],
    [ 'assign with a pin',        "$bin/hps-menu-hosts", 'assign', '52:54:00:aa:00:09', '--type', 'CNH', '--profile', 'CONTAINER_HOST', '--os', 'x86_64:nixos:26.05', '--pin', 'pin-20261201', '--override', 'no' ],
    [ 'assign over the audit',    "$bin/hps-menu-hosts", 'assign', '52:54:00:aa:00:09', '--type', 'TCH', '--profile', 'STARTER', '--os', 'x86_64:nixos:26.05', '--override', 'yes' ],
    [ 'held',                     "$bin/hps-menu-hosts", 'held' ],
    [ 'pick offered',             "$bin/hps-menu-pick", 'offered' ],
    [ 'pick adoptable',           "$bin/hps-menu-pick", 'adoptable' ],
    [ 'pick ignored',             "$bin/hps-menu-pick", 'ignored' ],
    [ 'pick ignorable',           "$bin/hps-menu-pick", 'ignorable' ],
    [ 'pick roles',               "$bin/hps-menu-pick", 'roles', '52:54:00:aa:00:09' ],
    [ 'pick profiles',            "$bin/hps-menu-pick", 'profiles', '52:54:00:aa:00:09', 'CNH' ],
);

my %READ = ( offered => 1, roles => 1, list => 1 );
my %seen;
my $total = 0;
for my $c (@CASES) {
    my ( $name, @cmd ) = @{$c};
    my ( $rc, $out, $err, @calls ) = calls_of(@cmd);
    is( $rc, 0, "$name: the helper runs" ) or diag "$out$err";
    ok( scalar @calls, "$name: it called the product" );
    for my $call (@calls) {
        my ( $tool, @args ) = @{$call};
        $total++;
        is( $tool, 'hps-onboard', "$name: the one tool is hps-onboard" );
        next if $seen{"@{$call}"}++;
        my ( $grc, $gout ) = run_gate( $tool, @args );
        is( $grc, 0, "the gate admits: $tool @args" ) or diag $gout;
        like( $gout, qr/\Atool=hps-onboard args=\Q@args\E\n?\z/, '  and the tool gets the arguments as given' );
        if ( $READ{ $args[0] } ) {
            my $f = "$work/hps-config/FREEZE";
            open( my $fz, '>', $f ) or die;
            close $fz;
            ( $grc, $gout ) = run_gate( $tool, @args );
            is( $grc, 0, "while frozen the read stays open: $tool @args" ) or diag $gout;
            unlink $f;
        }
        else {
            my $f = "$work/hps-config/FREEZE";
            open( my $fz, '>', $f ) or die;
            close $fz;
            ( $grc, $gout ) = run_gate( $tool, @args );
            isnt( $grc, 0, "while frozen the write is refused: $tool @args" );
            unlike( $gout, qr/\Atool=/, '  and the tool does not run' );
            unlink $f;
        }
    }
}
cmp_ok( $total, '>=', 15,'the calls the helpers make are found (the scan is not vacuous)' );

# the assign helper puts --override-eligibility on the command only for yes, and each verb has the shape the forms promise
{
    my ( undef, undef, undef, @c ) = calls_of( "$bin/hps-menu-hosts", 'assign', '52:54:00:aa:00:09', '--type', 'SCH', '--profile', 'STARTER', '--os', 'x86_64:nixos:26.05', '--override', 'no' );
    is_deeply( \@c, [ [qw(hps-onboard assign 52:54:00:aa:00:09 --type SCH --profile STARTER --os x86_64:nixos:26.05)] ], 'override no: the plain assign' );
    ( undef, undef, undef, @c ) = calls_of( "$bin/hps-menu-hosts", 'assign', '52:54:00:aa:00:09', '--type', 'TCH', '--profile', 'STARTER', '--os', 'x86_64:nixos:26.05', '--override', 'yes' );
    is_deeply(
        \@c,
        [ [qw(hps-onboard roles 52:54:00:aa:00:09 --json)], [qw(hps-onboard assign 52:54:00:aa:00:09 --type TCH --profile STARTER --os x86_64:nixos:26.05 --override-eligibility)] ],
        'override yes: the roles are read to name the requirement, then assign carries --override-eligibility'
    );
}

# the gate refuses what is not a plain token, so a value typed into a field cannot add an argument or a command
{
    my ( $grc, $gout ) = run_gate( 'hps-onboard', 'adopt', 'all; reboot' );
    is( $grc, 2, 'the gate refuses an adopt target that is not a plain token' );
    ( $grc, $gout ) = run_gate( 'hps-onboard', 'roles', 'a b', '--json' );
    is( $grc, 2, 'and a host name with a space' );
}

done_testing();
