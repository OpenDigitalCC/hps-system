package HPS::BMCSensors;
# The BMC sensors check (docs/MONITORING.md "The BMC check"): turns the sensors
# document of `hps-bmc sensors` (HPS::BMC::normalise_sensors) into a nagios-style
# result {state, summary, perf}, and reads a plugin's output back into the form
# hps-monitor logs. Pure: no I/O here. bin/check_bmc runs the BMC call and prints
# what result() returns; hps-monitor runs bin/check_bmc.
#
# Perfdata labels (lower-case [a-z0-9_-]; the sensor's name comes first, as in the
# other usage checks; a second sensor of the same name gets _2, _3, ...):
#   <name>_fan_pct=23%        a fan read as a percent of its speed
#   <name>_fan_rpm=3600       a fan read in rpm
#   <name>_temp_c=22;38;42    a temperature in Celsius; warn and crit are the BMC's
#                             upper non-critical and critical thresholds (empty when
#                             it gives none)
#   power_watts=210           the consumed power
#   <name>_psu_watts=105      a power supply's output, when the BMC gives it
#   fans=6 temps=14 psus=2    how many of each the BMC reported
# State: the worst of every sensor. A temperature at or over its upper critical
# threshold is CRITICAL, at or over its upper warning threshold WARNING; a fan,
# temperature or power supply the BMC itself calls critical is CRITICAL, warning is
# WARNING; a health the BMC does not give counts for nothing.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

my %RANK = (OK => 0, WARNING => 1, UNKNOWN => 2, CRITICAL => 3);
my %CODE = (OK => 0, WARNING => 1, CRITICAL => 2, UNKNOWN => 3);
my %STATE_OF_CODE = reverse %CODE;
my $MAX_REASONS = 4;

# slug($name): the name as a perfdata label part.
sub slug ($name) {
    my $s = lc($name // '');
    $s =~ s/[^a-z0-9_-]+/_/g;
    $s =~ s/_+/_/g;
    $s =~ s/\A_|_\z//g;
    return length $s ? $s : 'x';
}

sub code ($state) { return $CODE{$state} // 3 }

sub _num ($v) { return 0 + $v }

# result(\%sensors): {state, summary, perf, code}.
sub result ($s) {
    my (@perf, @reasons, %seen);
    my $worst = 'OK';
    my $bad = sub ($state, $why) {
        push @reasons, [ $state, $why ];
        $worst = $state if $RANK{$state} > $RANK{$worst};
    };
    my $label = sub ($name, $suffix) {
        my $base = slug($name);
        my $n = ++$seen{"$base\_$suffix"};
        return $n == 1 ? "${base}_$suffix" : "${base}_${n}_$suffix";
    };
    my $by_health = sub ($kind, $item) {
        $bad->('CRITICAL', "$kind $item->{name} is critical") if $item->{health} eq 'critical';
        $bad->('WARNING',  "$kind $item->{name} is warning")  if $item->{health} eq 'warning';
    };

    my @fans  = @{ $s->{fans} // [] };
    my @temps = @{ $s->{temperatures} // [] };
    my $p     = $s->{power} // {};
    my @psus  = @{ $p->{supplies} // [] };

    my ($fan_max_pct, $fan_max_rpm);
    for my $f (@fans) {
        if (defined $f->{percent}) {
            push @perf, $label->($f->{name}, 'fan_pct') . '=' . _num($f->{percent}) . '%';
            $fan_max_pct = $f->{percent} if !defined $fan_max_pct || $f->{percent} > $fan_max_pct;
        }
        elsif (defined $f->{rpm}) {
            push @perf, $label->($f->{name}, 'fan_rpm') . '=' . _num($f->{rpm});
            $fan_max_rpm = $f->{rpm} if !defined $fan_max_rpm || $f->{rpm} > $fan_max_rpm;
        }
        $by_health->('fan', $f);
    }

    my ($temp_max, $temp_max_name);
    for my $t (@temps) {
        my ($w, $c) = @$t{qw(upper_warning upper_critical)};
        # An iLO gives 0 for a threshold a sensor does not have (the power supply sensors
        # of a DL360 Gen9): 0 is no threshold, never one that every reading is over.
        for ($w, $c) { undef $_ if defined $_ && $_ <= 0 }
        push @perf, $label->($t->{name}, 'temp_c') . '=' . _num($t->{celsius}) . ';' . (defined $w ? _num($w) : '') . ';' . (defined $c ? _num($c) : '');
        if (!defined $temp_max || $t->{celsius} > $temp_max) { ($temp_max, $temp_max_name) = ($t->{celsius}, $t->{name}) }
        if (defined $c && $t->{celsius} >= $c) { $bad->('CRITICAL', "temperature $t->{name} $t->{celsius} C at or over critical $c") }
        elsif (defined $w && $t->{celsius} >= $w) { $bad->('WARNING', "temperature $t->{name} $t->{celsius} C at or over warning $w") }
        $by_health->('temperature', $t);
    }

    push @perf, 'power_watts=' . _num($p->{consumed_watts}) if defined $p->{consumed_watts};
    for my $u (@psus) {
        push @perf, $label->($u->{name}, 'psu_watts') . '=' . _num($u->{watts}) if defined $u->{watts};
        $by_health->('power supply', $u);
    }
    unshift @perf, 'fans=' . scalar(@fans), 'temps=' . scalar(@temps), 'psus=' . scalar(@psus);

    # Text: what is wrong, worst first, else the counts and the maxima.
    my $text;
    if (@reasons) {
        my @sorted = sort { $RANK{ $b->[0] } <=> $RANK{ $a->[0] } } @reasons;
        my @shown = map { $_->[1] } @sorted[ 0 .. ($#sorted < $MAX_REASONS - 1 ? $#sorted : $MAX_REASONS - 1) ];
        $text = join('; ', @shown) . (@sorted > $MAX_REASONS ? '; and ' . (@sorted - $MAX_REASONS) . ' more' : '');
    }
    else {
        my @parts;
        push @parts, @fans . ' fan' . (@fans == 1 ? '' : 's')
            . (defined $fan_max_pct ? " (max $fan_max_pct%)" : defined $fan_max_rpm ? " (max $fan_max_rpm rpm)" : '') if @fans;
        push @parts, @temps . ' temperature' . (@temps == 1 ? '' : 's') . " (max $temp_max C, $temp_max_name)" if @temps;
        push @parts, _num($p->{consumed_watts}) . ' W' if defined $p->{consumed_watts};
        push @parts, @psus . ' power suppl' . (@psus == 1 ? 'y' : 'ies') if @psus;
        $text = @parts ? join(', ', @parts) : 'the BMC reported no sensor';
        $worst = 'UNKNOWN' unless @parts;
    }
    return { state => $worst, code => code($worst), summary => "BMC $worst - $text", perf => join(' ', @perf) };
}

# unknown($why): the result when the BMC could not be read.
sub unknown ($why) {
    $why =~ s/[\x00-\x1f\x7f]+/ /g;
    $why =~ s/\s+/ /g;
    $why =~ s/\A | \z//g;
    $why = substr($why, 0, 160) if length $why > 160;
    return { state => 'UNKNOWN', code => 3, summary => "BMC UNKNOWN - $why", perf => '' };
}

# line($result): the plugin's one output line.
sub line ($r) { return $r->{summary} . (length $r->{perf} ? " | $r->{perf}" : '') }

# parse_plugin($rc, $stdout): the check result hps-monitor logs, from the
# plugin's exit status and output. Anything that is not a plugin line is UNKNOWN.
sub parse_plugin ($rc, $out) {
    my ($first) = split /\n/, $out // '', 2;
    $first //= '';
    if ($rc == 124 || $rc == 137) { return { name => 'bmc', state => 'UNKNOWN', summary => 'BMC UNKNOWN - the check timed out', perf => '', pcts => [] } }
    my ($sum, $perf) = split / \| /, $first, 2;
    if ($rc >= 0 && $rc <= 3 && defined $sum && $sum =~ /\ABMC (OK|WARNING|CRITICAL|UNKNOWN) - /) {
        my $state = $STATE_OF_CODE{$rc} // 'UNKNOWN';
        $sum =~ s/\ABMC \S+ -/BMC $state -/ if $1 ne $state;
        return { name => 'bmc', state => $state, summary => $sum, perf => $perf // '', pcts => [] };
    }
    my $r = unknown("the check gave no reading (exit $rc)");
    return { name => 'bmc', state => 'UNKNOWN', summary => $r->{summary}, perf => '', pcts => [] };
}

1;
