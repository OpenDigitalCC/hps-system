#!/usr/bin/env perl
# The auth hook's refusal reasons must be readable through hps-log: a reason that
# holds a secret name (credential, token, key, ...) is withheld as "[redacted]",
# and an operator then cannot see why a call was refused.
use strict;
use warnings;
use FindBin qw($RealBin);
use lib "$RealBin/../lib/perl";
use Test::More;
use HPS::Log;

my $hook = "$RealBin/../scripts/ctrl-exec-auth-hook.sh";
open my $fh, '<', $hook or die "cannot read $hook: $!";
my @reasons;
while (my $line = <$fh>) {
    next unless $line =~ /\bdeny [0-9] /;
    next if $line =~ /^\s*#/;
    my @quoted = $line =~ /"((?:[^"\\]|\\.)*)"/g;
    next unless @quoted;
    push @reasons, [ $., $quoted[-1] ];
}
close $fh;

cmp_ok(scalar @reasons, '>=', 15, 'the hook has refusal reasons to check');
for my $r (@reasons) {
    my ($n, $text) = @$r;
    (my $plain = $text) =~ s/\$\{[^}]*\}/x/g;
    ok(!HPS::Log::is_secret($plain), "line $n: reason is shown, not withheld: $plain");
}

# The fixed parts of a DENY line and of an OPERATOR line are readable too.
ok(!HPS::Log::is_secret('DENY action=run script=hps-workload hosts=ips.lab.hps source=10.0.0.2 peer_uid=none operator=a tenant=b: x'),
    'the DENY line frame is shown');
ok(!HPS::Log::is_secret('OPERATOR run operator=a tenant=b source=10.0.0.2 user=a agent=ips.lab.hps script=hps-tenant args=["b","list"]'),
    'the OPERATOR run line frame is shown');

# The check itself discriminates.
ok(HPS::Log::is_secret('unknown or revoked operator credential'), 'the old wording was withheld');

done_testing;
