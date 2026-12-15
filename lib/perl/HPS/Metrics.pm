package HPS::Metrics;
# Read-only access to hps-monitor's results (docs/MONITORING.md), for
# hps-metrics: each host's latest result per check, and per-resource
# utilisation series bucketed in time.
#
# Sources, the first that exists:
#   <log>/metrics.log         the IPS's rsyslog view (docs/LOGGING.md), and its rotated
#                             files metrics-<date>.log[.gz] (hps-log-rotate):
#                             "<rfc3339> metric <syslog host> <tag> <msg>"; on a
#                             collector it also holds the lines forwarded from
#                             inner IPSs, which are left out (see own hosts)
#   <log>/ips/hps/<date>.log  the product file every IPS writes (hps-monitor
#                             logs with logger -t hps): RFC 3164 time, seconds
#
# Own hosts: a line counts when its host= is <label>.<this cluster's DNS domain>
# exactly (a forwarded inner cluster's hosts are in another domain). With no
# domain configured every host counts.
#
# Utilisation, in percent (0..100), from the check's perfdata (or its text):
#   cpu    = busy%                                     (check cpu)
#   mem    = 100 - available_pct                       (check mem)
#   load   = scaled_load1 (load per core) x 100, capped at 100   (check load)
#   disk   = the worst used% of disk_* (space or inodes: *used_pct, *inode_pct;
#            disk_root, a plain check_disk, gives free% in its text: 100 - free)
#   pool   = the worst <pool>_cap%                     (check zpool or zpool_cap)
#   diskio = the busiest device's <dev>_busy%          (check diskio): shown, but
#            not in the compound: busy is the share of time a request was in
#            flight, not of the device's capacity (an SSD or a pool member is
#            often 100% busy far below its throughput)
#   swap   = used_pct                                  (check swap): shown, but
#            not in the compound: swap in use is not by itself pressure (pages
#            parked there long ago); the swap check's own state carries the
#            swap-in rate. A node with no swap reports 0 (swap_total=0). Raw:
#            swap_total_bytes, swap_in_Bps, swap_out_Bps (bytes, bytes/s)
#   net    = throughput is recorded (raw net_rx_Bps, net_tx_Bps) but no link
#            capacity is known anywhere (the audit's speed is null), so net has
#            no utilisation and stays out of the compound
#   bmc    = (check bmc, the host's BMC: docs/MONITORING.md "The BMC check") no
#            utilisation and not in the compound; raw bmc_temp_max_c (the hottest
#            <name>_temp_c, Celsius), bmc_fan_max_pct and bmc_fan_max_rpm (the
#            fastest <name>_fan_pct, <name>_fan_rpm) and bmc_power_watts (power_watts)
#   sensors = (check sensors, read on the host itself: docs/MONITORING.md "The in-band sensors
#            check") no utilisation and not in the compound; raw temp_max_c, fan_max_pct,
#            fan_max_rpm and power_watts, the check's own summary labels. A host with a BMC has
#            both checks and both are recorded. What is shown as the hardware reading (`hw`)
#            is the BMC's bmc_* value, and the sensors value only where the BMC has none (its
#            check UNKNOWN or absent): hw_reading()
#   compound = the max of cpu, mem, load, disk and pool: anything high
#            makes it high.
# In a series a bucket keeps the max of each utilisation and raw value, and the
# last state of each check.
#
# Nothing here writes, and no path is built from caller text.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use POSIX qw(floor ceil strftime);
use Time::Local ();
use JSON::PP ();
use HPS::Log ();
use HPS::Registry ();
use HPS::Monitor ();
use HPS::ClusterConfig ();

use constant DEFAULT_HOURS  => 24;
use constant MAX_HOURS      => 168;
use constant DEFAULT_STEP   => 300;
use constant MIN_STEP       => 30;
use constant MAX_STEP       => 86400;
use constant MAX_BUCKETS    => 10080;              # 168 h at 60 s
use constant MAX_SCAN_BYTES => 512 * 1024 * 1024;  # per call
use constant LAST_WINDOW    => 900;                # seconds `last` looks back, at least
use constant WARN_PCT       => 70;
use constant CRIT_PCT       => 90;
use constant USAGE_HOURS    => 1;                  # `usage`: the default window, and
use constant USAGE_STEP     => 60;                 # its bucket,
use constant USAGE_BUCKETS  => 1440;               # and the most buckets it answers
use constant MAX_GUESTS     => 64;                # guests per host a series keeps (the first 64 by name in each line)

# The per-guest labels of a compute host's `vms` check: <vm>_<label>.
our @GUEST       = qw(cpu_pct rss mem vcpus rd_Bps wr_Bps rx_Bps tx_Bps);
our %GUEST_UNIT  = (cpu_pct => '%', rss => 'B', mem => 'B', vcpus => '', rd_Bps => 'B/s', wr_Bps => 'B/s', rx_Bps => 'B/s', tx_Bps => 'B/s');

our @COMPOUND   = qw(cpu mem load disk pool);            # in the compound, in this order
our @RESOURCES  = (@COMPOUND, 'diskio', 'swap');        # every utilisation; diskio and swap are not in the compound
our @RAW        = qw(cpu_busy_pct mem_available_pct load1 net_rx_Bps net_tx_Bps diskio_rd_Bps diskio_wr_Bps swap_total_bytes swap_in_Bps swap_out_Bps bmc_temp_max_c bmc_fan_max_pct bmc_fan_max_rpm bmc_power_watts temp_max_c fan_max_pct fan_max_rpm power_watts);
# The hardware reading: each name is the BMC's raw value, and the in-band one that stands in for it.
our %HW         = (temp_max_c => 'bmc_temp_max_c', fan_max_pct => 'bmc_fan_max_pct', fan_max_rpm => 'bmc_fan_max_rpm', power_watts => 'bmc_power_watts');
our %RAW_UNIT   = (temp_max_c => 'C', fan_max_pct => '%', fan_max_rpm => 'rpm', power_watts => 'W',
cpu_busy_pct => '%', mem_available_pct => '%', load1 => '', net_rx_Bps => 'B/s',
                   net_tx_Bps => 'B/s', diskio_rd_Bps => 'B/s', diskio_wr_Bps => 'B/s', swap_total_bytes => 'B', swap_in_Bps => 'B/s', swap_out_Bps => 'B/s',
                   bmc_temp_max_c => 'C', bmc_fan_max_pct => '%', bmc_fan_max_rpm => 'rpm', bmc_power_watts => 'W');

{
    package HPS::Metrics::Error;
    use feature qw(signatures);
    no warnings 'experimental::signatures';
    sub new ($class, $kind, $message) { return bless { kind => $kind, message => $message }, $class }
    sub kind ($self)    { return $self->{kind} }
    sub message ($self) { return $self->{message} }
}

sub _fail ($kind, $msg) { die HPS::Metrics::Error->new($kind, $msg) }

#--- one line --------------------------------------------------------------------

# parse_perf($text): {label => {value, uom}} from "label=value[uom][;w;c;min;max] ...".
# A token cut short (syslog truncates long lines) is left out.
sub parse_perf ($text) {
    my %p;
    for my $tok (split /\s+/, $text // '') {
        my ($l, $v, $u) = $tok =~ /\A([^=\s]+)=(-?[0-9]+(?:\.[0-9]+)?)([A-Za-z%\/]*)(?:;|\z)/ or next;
        $p{$l} = { value => $v + 0, uom => $u };
    }
    return \%p;
}

# parse_message($msg): the hps-monitor line as a record, or undef:
#   {kind => check,  host, check, state, text, perf}
#   {kind => summary, host, checks, worst}
#   {kind => unreachable | pair_failed | reachable | stopped | not_monitored, host, text}
sub parse_message ($msg) {
    return unless defined $msg;
    $msg =~ s/\AHPS-(?:EVENT|ALERT) pri=\S+ kind=\S+ subject=\S+ state=\S+ //;    # a marked host-state line (HPS::Monitor::mark): the line after the marker
    my ($host, $rest) = $msg =~ /\Ahps-monitor: host=(\S+) (.*)\z/s or return;
    if (my ($check, $state, $tail) = $rest =~ /\Acheck=(\S+) state=([A-Z_]+) ?(.*)\z/s) {
        my ($text, $perf) = split / \| /, $tail, 2;
        return { kind => 'check', host => $host, check => $check, state => $state,
                 text => $text // '', perf => parse_perf($perf) };
    }
    if (my ($n, $worst) = $rest =~ /\Achecks=([0-9]+) worst=([A-Z_]+)/) {
        return { kind => 'summary', host => $host, checks => $n + 0, worst => $worst };
    }
    if (my ($st, $text) = $rest =~ /\Astate=(UNREACHABLE|PAIR_FAILED|REACHABLE|STOPPED|NOT_MONITORED) ?(.*)\z/s) {
        return { kind => lc $st, host => $host, text => $text };
    }
    return;
}

# guest_perf(\%perf): {vm => {label => value}} from the `vms` check's perfdata
# (label values as numbers, or the {value, uom} of parse_perf), at most
# MAX_GUESTS guests (the first by name).
sub guest_perf ($p) {
    my $alt = join '|', @GUEST;
    my %g;
    for my $l (sort keys %{ $p // {} }) {
        my ($vm, $lab) = $l =~ /\A(.+)_($alt)\z/ or next;
        next if !exists $g{$vm} && keys %g >= MAX_GUESTS;
        my $v = $p->{$l};
        $g{$vm}{$lab} = ref $v ? $v->{value} : $v;
    }
    return \%g;
}

sub _max (@v) {

    my $m;
    for (@v) { $m = $_ if defined $_ && (!defined $m || $_ > $m) }
    return $m;
}

sub _pct ($v) { return unless defined $v; $v = 0 if $v < 0; $v = 100 if $v > 100; return 0 + sprintf('%.1f', $v) }

sub _pct_label ($perf, $re) {
    return _max(map { $perf->{$_}{value} } grep { $_ =~ $re && $perf->{$_}{uom} eq '%' } keys %$perf);
}

# utilisation($check_record): ({resource => pct}, {raw name => value}) of one
# check line (the formulas in the header).
sub utilisation ($r) {
    my (%u, %raw);
    my $c = $r->{check} // '';
    my $p = $r->{perf} // {};
    if ($c eq 'cpu' && $p->{busy}) {
        $u{cpu} = _pct($p->{busy}{value});
        $raw{cpu_busy_pct} = $p->{busy}{value};
    }
    elsif ($c eq 'mem' && $p->{available_pct}) {
        $u{mem} = _pct(100 - $p->{available_pct}{value});
        $raw{mem_available_pct} = $p->{available_pct}{value};
    }
    elsif ($c eq 'load' && $p->{scaled_load1}) {
        $u{load} = _pct($p->{scaled_load1}{value} * 100);
        $raw{load1} = $p->{load1}{value} if $p->{load1};
    }
    elsif ($c =~ /\Adisk_/) {
        my $used = _pct_label($p, qr/(?:\A|_)(?:used_pct|inode_pct)\z/);
        if (!defined $used && ($r->{text} // '') =~ /\(([0-9]+(?:\.[0-9]+)?)% inode=([0-9]+(?:\.[0-9]+)?)%\)/) {
            $used = 100 - ($1 < $2 ? $1 : $2);    # check_disk prints free space and free inodes
        }
        $u{disk} = _pct($used) if defined $used;
    }
    elsif ($c eq 'zpool' || $c eq 'zpool_cap') {
        my $cap = _pct_label($p, qr/_cap\z/);
        $u{pool} = _pct($cap) if defined $cap;
    }
    elsif ($c eq 'diskio') {
        my $busy = _pct_label($p, qr/_busy\z/);
        $u{diskio} = _pct($busy) if defined $busy;
        my ($rd, $wr) = (0, 0);
        for my $l (keys %$p) { $rd += $p->{$l}{value} if $l =~ /_rd_Bps\z/; $wr += $p->{$l}{value} if $l =~ /_wr_Bps\z/ }
        @raw{qw(diskio_rd_Bps diskio_wr_Bps)} = ($rd, $wr);
    }
    elsif ($c eq 'swap' && $p->{used_pct}) {
        $u{swap} = _pct($p->{used_pct}{value});
        $raw{swap_total_bytes} = $p->{swap_total}{value} if $p->{swap_total};
        $raw{$_} = $p->{$_}{value} for grep { $p->{$_} } qw(swap_in_Bps swap_out_Bps);
    }
    elsif ($c eq 'bmc') {
        my %m = (
            bmc_temp_max_c  => _max(map { $p->{$_}{value} } grep { /_temp_c\z/ } keys %$p),
            bmc_fan_max_pct => _max(map { $p->{$_}{value} } grep { /_fan_pct\z/ } keys %$p),
            bmc_fan_max_rpm => _max(map { $p->{$_}{value} } grep { /_fan_rpm\z/ } keys %$p),
            bmc_power_watts => $p->{power_watts} ? $p->{power_watts}{value} : undef,
        );
        defined $m{$_} and $raw{$_} = $m{$_} for keys %m;
    }
    elsif ($c eq 'sensors') {
        for my $n (qw(temp_max_c fan_max_pct fan_max_rpm power_watts)) {
            $raw{$n} = $p->{$n}{value} if $p->{$n};
        }
    }
    elsif ($c eq 'net') {
        # the busiest interface each way (a bridge and its port carry the same bytes)
        $raw{net_rx_Bps} = _max(0, map { $p->{$_}{value} } grep { /_rx_Bps\z/ } keys %$p);
        $raw{net_tx_Bps} = _max(0, map { $p->{$_}{value} } grep { /_tx_Bps\z/ } keys %$p);
    }
    return (\%u, \%raw);
}

# hw_reading(\%raw): ({temp_max_c, fan_max_pct, fan_max_rpm, power_watts}, {name => 'bmc'|'sensors'}):
# the hardware reading of one host. The BMC's value (bmc_*) is the one shown; the in-band value
# stands in for each the BMC has none of (its check UNKNOWN or absent). A name neither has is left out.
sub hw_reading ($raw) {
    my (%v, %src);
    for my $n (sort keys %HW) {
        if    (defined $raw->{ $HW{$n} }) { ($v{$n}, $src{$n}) = ($raw->{ $HW{$n} }, 'bmc') }
        elsif (defined $raw->{$n})        { ($v{$n}, $src{$n}) = ($raw->{$n}, 'sensors') }
    }
    return (\%v, \%src);
}

# bmc_covered(\@checks): true when the host's `bmc` check is UNKNOWN and its `sensors` check is OK: the
# in-band reading is the hardware reading then, and the BMC being out of reach is not a fault to show.
sub bmc_covered ($checks) {
    my %st = map { $_->{check} => $_->{state} } @{ $checks // [] };
    return ($st{bmc} // '') eq 'UNKNOWN' && ($st{sensors} // '') eq 'OK' ? 1 : 0;
}

# compound(\%util): the max of the resources in the compound; undef when none.
sub compound ($u) { return _max(map { $u->{$_} } @COMPOUND) }

# level($pct): ok below 70, warning below 90, critical from 90; undef for undef.
sub level ($pct) {
    return unless defined $pct;
    return $pct >= CRIT_PCT ? 'critical' : $pct >= WARN_PCT ? 'warning' : 'ok';
}

#--- options ---------------------------------------------------------------------

sub options (%raw) {
    my $max = delete $raw{max_buckets} // MAX_BUCKETS;
    my %o = (hours => DEFAULT_HOURS, step => DEFAULT_STEP);
    if (defined $raw{hours}) {
        _fail(usage => '--hours must be a whole number from 1 to ' . MAX_HOURS)
            unless $raw{hours} =~ /\A[1-9][0-9]{0,2}\z/ && $raw{hours} <= MAX_HOURS;
        $o{hours} = $raw{hours} + 0;
    }
    if (defined $raw{step}) {
        _fail(usage => '--step must be a whole number of seconds from ' . MIN_STEP . ' to ' . MAX_STEP)
            unless $raw{step} =~ /\A[1-9][0-9]{0,4}\z/ && $raw{step} >= MIN_STEP && $raw{step} <= MAX_STEP;
        $o{step} = $raw{step} + 0;
    }
    _fail(usage => "--hours / --step gives more than $max buckets")
        if ceil($o{hours} * 3600 / $o{step}) > $max;
    return \%o;
}

#--- reading ---------------------------------------------------------------------

sub new ($class, %opt) {
    return bless {
        log_dir     => $opt{log_dir} // $ENV{HPS_LOG} // '/srv/hps-log',
        registry    => $opt{registry},
        now         => $opt{now},
        last_window => $opt{last_window},
        domain      => $opt{domain},
        scanned     => 0,
    }, $class;
}

sub log_dir ($self)  { return $self->{log_dir} }
sub _now ($self)     { return $self->{now} // time }
sub registry ($self) { return $self->{registry} //= HPS::Registry->new }

sub domain ($self) {
    $self->{domain} //= eval { $self->registry->cluster_dns_domain } // '';
    return $self->{domain};
}

# own($fqdn): 1 when the host is this cluster's (its domain is exactly ours).
sub own ($self, $fqdn) {
    my $d = $self->domain;
    return 1 unless length $d;
    my ($dom) = lc($fqdn) =~ /\A[^.]+\.(.+)\z/ or return 0;
    return $dom eq $d ? 1 : 0;
}

# source(): (name, [[path, year, month], ...] newest first, parser).
sub source ($self) {
    my @m = HPS::Log::view_files($self->log_dir, 'metrics');
    if (@m) {
        return ('metrics.log', \@m, sub ($l, @x) {
            my $r = HPS::Log::parse_event($l) or return;
            return $r->{event} eq 'metric' ? $r : undef;
        });
    }
    my @files = HPS::Log::_day_files($self->log_dir . '/ips/hps');
    return ('syslog ips/hps', \@files, sub ($l, @ym) {
        my $r = HPS::Log::parse_syslog($l, @ym) or return;
        return $r->{tag} eq 'hps' ? $r : undef;
    }) if @files;
    return ('none', [], undef);
}

# _scan($since, $cb): calls $cb->($epoch, $record) for each hps-monitor host
# line of an own host, newest first, until a line is older than $since, $cb
# returns false, or the byte budget is spent. Returns the source name.
sub _scan ($self, $since, $cb) {
    my ($name, $files, $parse) = $self->source;
    my $reader = HPS::Log->new(log_dir => $self->log_dir, max_scan => MAX_SCAN_BYTES);
    my %own;
    for my $f (@$files) {
        my ($path, @ym) = @$f;
        if (@ym && $path =~ /([0-9]{4})-([0-9]{2})-([0-9]{2})\.log\z/) {
            # a day file wholly before $since (a day of margin for time zones)
            my $end = eval { Time::Local::timegm(0, 0, 0, $3, $2 - 1, $1) } // 0;
            last if $end + 2 * 86400 < $since;
        }
        my $more = $reader->_each_line_backwards($path, sub ($line) {
            return 1 if index($line, 'hps-monitor: host=') < 0;
            my $rec = $parse->($line, @ym) or return 1;
            return 0 if $rec->{epoch} < $since;
            my $m = parse_message($rec->{message}) or return 1;
            return 1 unless $own{ $m->{host} } //= $self->own($m->{host});
            return $cb->($rec->{epoch}, $m);
        });
        last unless $more;
    }
    $self->{truncated} = 1 if $reader->{budget_spent};
    return $name;
}

# The hosts: name -> {fqdn, name, mac}; 'all' -> undef (every own host).
sub _hostmap ($self) {
    return $self->{hostmap} if $self->{hostmap};
    my $reg = $self->registry;
    my %m;
    for my $mac (eval { $reg->host_list_all }) {
        my $f = eval { $reg->fqdn($mac) } // next;
        $m{ lc $f } = $mac;
    }
    return $self->{hostmap} = \%m;
}

sub ips_fqdn ($self) { my $d = $self->domain; return length $d ? "ips.$d" : 'ips' }

sub target ($self, $name) {
    _fail(usage => 'needs a MAC, a host name, ips or all') unless defined $name && length $name;
    return if $name eq 'all';
    return { fqdn => $self->ips_fqdn, name => 'ips', mac => undef, ips => 1 } if lc $name eq 'ips';
    my $mac = HPS::Log->new(registry => $self->registry)->find_host($name);    # dies notfound
    my $f = eval { $self->registry->fqdn($mac) };
    _fail(notfound => "host $name has no HOSTNAME: hps-monitor has no results for it") unless defined $f;
    return { fqdn => lc $f, name => HPS::Registry::short_name($f), mac => $mac };
}

sub _who ($self, $fqdn) {
    return { host => $fqdn, name => 'ips', mac => undef, ips => JSON::PP::true() } if $fqdn eq $self->ips_fqdn;
    return { host => $fqdn, name => HPS::Registry::short_name($fqdn), mac => $self->_hostmap->{ lc $fqdn } };
}

sub _iso ($e) { return strftime('%Y-%m-%dT%H:%M:%SZ', gmtime $e) }

# latest($name): {target, source, now, window, hosts => [{host, name, mac, ips?,
# time, epoch, worst, checks => [{check, state, text, epoch, perf}], util,
# compound, level, unreachable?, unreachable_at?, stopped?, stopped_at?, not_monitored?,
# not_monitored_at?}], in_compound,
# truncated}. A host's checks
# are those of its newest complete run (the lines before its newest summary
# line); a newer UNREACHABLE or PAIR_FAILED line is given as unreachable. A
# STOPPED line (the node is a VM of a stopped workload: not called) newer than
# both is given as stopped, worst STOPPED; the newest of the three kinds wins.
sub latest ($self, $name) {
    my $t = $self->target($name);
    my $window = $self->{last_window} // do {
        my ($iv) = HPS::Monitor::interval(scalar eval { HPS::ClusterConfig->new(logger => sub { })->get('monitor_interval_seconds') });
        _max(LAST_WINDOW, 3 * ($iv || 0));
    };
    my %h;
    my $newest;
    my $since = 0;
    my $src = $self->_scan(0, sub ($e, $m) {
        if (!defined $newest) { $newest = $e; $since = $e - $window }
        return 0 if $e < $since;
        return 1 if $t && $m->{host} ne $t->{fqdn};
        my $s = $h{ $m->{host} } //= { checks => [], seen => {}, run => 0 };
        if ($m->{kind} eq 'summary') {
            if (!$s->{run}) { @$s{qw(run epoch worst)} = (1, $e, $m->{worst}) }
            elsif ($s->{run} == 1) { $s->{run} = 2 }
        }
        elsif ($m->{kind} eq 'check') {
            if ($s->{run} == 1 && !$s->{seen}{ $m->{check} }++) {
                unshift @{ $s->{checks} }, { check => $m->{check}, state => $m->{state}, text => $m->{text},
                                             epoch => $e, perf => { map { $_ => $m->{perf}{$_}{value} } grep { $_ ne q(hps_truncated) } keys %{ $m->{perf} } },
                                             ($m->{perf}{hps_truncated} ? (truncated => $m->{perf}{hps_truncated}{value}) : ()), _r => $m };
            }
        }
        elsif ($m->{kind} eq 'unreachable' || $m->{kind} eq 'pair_failed') {
            $s->{unreachable} //= { text => ($m->{kind} eq 'pair_failed' ? 'PAIR_FAILED ' : '') . $m->{text}, epoch => $e }
                unless $s->{run} || $s->{stopped} || $s->{not_monitored};
        }
        elsif ($m->{kind} eq 'stopped') {
            $s->{stopped} //= { text => $m->{text}, epoch => $e } unless $s->{run} || $s->{unreachable} || $s->{not_monitored};
        }
        elsif ($m->{kind} eq 'not_monitored') {
            $s->{not_monitored} //= { text => $m->{text}, epoch => $e } unless $s->{run} || $s->{unreachable} || $s->{stopped};
        }
        return 1;
    });
    my @hosts;
    for my $fqdn (sort keys %h) {
        my $s = $h{$fqdn};
        my (%u, %raw);
        for my $c (@{ $s->{checks} }) {
            my ($cu, $cr) = utilisation(delete $c->{_r});
            $u{$_} = _max($u{$_}, $cu->{$_}) for keys %$cu;
            $raw{$_} = $cr->{$_} for keys %$cr;
        }
        my $epoch = _max($s->{epoch}, $s->{unreachable} ? $s->{unreachable}{epoch} : undef, $s->{stopped} ? $s->{stopped}{epoch} : undef,
            $s->{not_monitored} ? $s->{not_monitored}{epoch} : undef);
        my $cmp = compound(\%u);
        my ($hw, $hw_src) = hw_reading(\%raw);
        if (bmc_covered($s->{checks})) { $_->{covered_by} = 'sensors' for grep { $_->{check} eq 'bmc' } @{ $s->{checks} } }
        push @hosts, {
            %{ $self->_who($fqdn) },
            epoch    => $epoch,
            time     => _iso($epoch),
            worst    => $s->{unreachable} ? 'UNREACHABLE' : $s->{stopped} ? 'STOPPED' : $s->{not_monitored} ? 'NOT_MONITORED' : $s->{worst} // 'UNKNOWN',
            checks   => $s->{checks},
            util     => \%u,
            raw      => \%raw,
            hw       => $hw,
            hw_source => $hw_src,
            compound => $cmp,
            level    => scalar level($cmp),
            ($s->{unreachable} ? (unreachable => $s->{unreachable}{text}, unreachable_at => _iso($s->{unreachable}{epoch})) : ()),
            ($s->{stopped} ? (stopped => $s->{stopped}{text}, stopped_at => _iso($s->{stopped}{epoch})) : ()),
            ($s->{not_monitored} ? (not_monitored => $s->{not_monitored}{text}, not_monitored_at => _iso($s->{not_monitored}{epoch})) : ()),
        };
    }
    _fail(notfound => "no hps-monitor result for $t->{fqdn} in the newest ${window}s") if $t && !@hosts;
    return {
        target    => $t ? $t->{fqdn} : 'all',
        source    => $src,
        now       => $self->_now,
        newest    => $newest,
        window    => $window,
        hosts     => \@hosts,
        in_compound => [@COMPOUND],
        truncated => $self->{truncated} ? JSON::PP::true() : JSON::PP::false(),
    };
}

# _grid($opt): (start, n): n buckets of step seconds, the last holding now.
sub _grid ($self, $opt) {
    my $step = $opt->{step};
    my $n = ceil($opt->{hours} * 3600 / $step);
    my $end = floor($self->_now / $step) * $step;
    return ($end - ($n - 1) * $step, $n);
}

# series($name, %opt): per-bucket utilisation of one host:
#   {target, host, name, mac, source, hours, step, start, t => [bucket starts],
#    util => {resource => [pct|null]}, compound => [...], raw => {name => [...]},
#    units => {raw name => unit}, guests => [names with a `vms` sample, at most MAX_GUESTS],
#    state => {check => [state|null], _host =>
#    [worst|UNREACHABLE|null]}, current, level, lines, truncated}
# With guest => $vm: {target, host, name, mac, ..., t, guest => $vm, raw =>
#    {cpu_pct|rss|mem|vcpus|rd_Bps|wr_Bps|rx_Bps|tx_Bps => [value|null]}, units,
#    guests, lines}; notfound when the guest has no sample in the window.
# all: {target => all, ..., t, hosts => [{host, name, mac, ips?, compound,
#    current, level}]} (the compound only).
sub series ($self, $name, %raw) {
    my $guest = delete $raw{guest};
    _fail(usage => '--guest needs a VM name (letters, digits, . _ -)')
        if defined $guest && $guest !~ /\A[A-Za-z0-9][A-Za-z0-9._-]{0,62}\z/;
    my $opt = options(%raw);

    my $t = $self->target($name);
    my ($start, $n) = $self->_grid($opt);
    my $step = $opt->{step};
    my (%util, %rawv, %state, %all, $lines, %gnames, %gseries);
    my $put_max = sub ($arr, $b, $v) { $arr->[$b] = $v if defined $v && (!defined $arr->[$b] || $v > $arr->[$b]) };
    my $src = $self->_scan($start, sub ($e, $m) {
        return 1 if $t && $m->{host} ne $t->{fqdn};
        my $b = int(($e - $start) / $step);
        return 1 if $b < 0 || $b >= $n;
        if (!$t) {
            return 1 unless $m->{kind} eq 'check';
            my ($u) = utilisation($m);
            my $c = compound($u);
            $put_max->($all{ $m->{host} } //= [], $b, $c);
            return 1;
        }
        $lines++;
        if ($m->{kind} eq 'check') {
            my ($u, $r) = utilisation($m);
            $put_max->($util{$_} //= [], $b, $u->{$_}) for keys %$u;
            $put_max->($rawv{$_} //= [], $b, $r->{$_}) for keys %$r;
            if ($m->{check} eq 'vms') {
                my $g = guest_perf($m->{perf});
                $gnames{$_} = 1 for keys %$g;
                if (defined $guest && $g->{$guest}) {
                    $put_max->($gseries{$_} //= [], $b, $g->{$guest}{$_}) for keys %{ $g->{$guest} };
                }
            }
            ($state{ $m->{check} } //= [])->[$b] //= $m->{state};
    # newest first: the first seen is the last
        }
        elsif ($m->{kind} eq 'summary') { ($state{_host} //= [])->[$b] //= $m->{worst} }
        elsif ($m->{kind} eq 'unreachable') { ($state{_host} //= [])->[$b] //= 'UNREACHABLE' }
        elsif ($m->{kind} eq 'stopped') { ($state{_host} //= [])->[$b] //= 'STOPPED' }
        elsif ($m->{kind} eq 'not_monitored') { ($state{_host} //= [])->[$b] //= 'NOT_MONITORED' }
        return 1;
    });
    my $pad = sub ($a) { $#$a = $n - 1; return $a };
    my @t = map { $start + $_ * $step } 0 .. $n - 1;
    my %head = (source => $src, hours => $opt->{hours}, step => $step, start => $start, t => \@t,
                truncated => $self->{truncated} ? JSON::PP::true() : JSON::PP::false());
    my $current = sub ($a) { for (my $i = $#$a; $i >= 0; $i--) { return $a->[$i] if defined $a->[$i] } return };
    if (!$t) {
        my @hosts;
        for my $fqdn (sort keys %all) {
            my $c = $pad->($all{$fqdn});
            my $cur = $current->($c);
            push @hosts, { %{ $self->_who($fqdn) }, compound => $c, current => $cur, level => scalar level($cur) };
        }
        return { target => 'all', %head, hosts => \@hosts };
    }
    if (defined $guest) {
        _fail(notfound => "no `vms` sample of guest $guest on $t->{fqdn} in the window") unless %gseries;
        $pad->($_) for values %gseries;
        return {
            target => $t->{fqdn}, %{ $self->_who($t->{fqdn}) }, %head,
            guest  => $guest,
            raw    => \%gseries,
            units  => { map { $_ => $GUEST_UNIT{$_} } keys %gseries },
            guests => [ sort keys %gnames ],
            lines  => $lines // 0,
        };
    }
    $pad->($_) for values %util, values %rawv, values %state;
    my @cmp = map { my $i = $_; _max(map { $util{$_} ? $util{$_}[$i] : undef } @COMPOUND) } 0 .. $n - 1;
    my $cur = $current->(\@cmp);
    # the hardware reading per bucket: the BMC's value, else the in-band one
    my %hw;
    for my $name (sort keys %HW) {
        my ($bmc, $in) = ($rawv{ $HW{$name} }, $rawv{$name});
        next unless $bmc || $in;
        $hw{$name} = [ map { my $i = $_; defined $bmc && defined $bmc->[$i] ? $bmc->[$i] : $in ? $in->[$i] : undef } 0 .. $n - 1 ];
    }
    return {
        target   => $t->{fqdn},
        %{ $self->_who($t->{fqdn}) },
        %head,
        util     => \%util,
        compound => \@cmp,
        in_compound => [ grep { $util{$_} } @COMPOUND ],
        raw      => \%rawv,
        units    => { map { $_ => $RAW_UNIT{$_} } keys %rawv, keys %hw },
        hw      => \%hw,
        state    => \%state,
        current  => $cur,
        level    => scalar level($cur),
        guests   => [ sort keys %gnames ],
        lines    => $lines // 0,
    };
}

#--- usage: what is using the cluster ---------------------------------------------

# One answer for the whole active cluster (docs/MONITORING.md "Usage"): every guest of every
# compute host, and each host's own share, as figures now and per bucket. One scan of the log
# reads every host once. cpu_cores is cores in use, mem_bytes memory resident (a guest's rss;
# a host's memory in use), disk_Bps read plus write and net_Bps rx plus tx.
our @USAGE_RES = qw(cpu_cores mem_bytes disk_Bps net_Bps);
my %SIZE_UNIT = (B => 1, KB => 1024, KiB => 1024, MB => 1048576, MiB => 1048576, GB => 1073741824, GiB => 1073741824,
                 TB => 1099511627776, TiB => 1099511627776);

sub _r2 ($v) { return defined $v ? 0 + sprintf('%.2f', $v) : undef }
sub _r0 ($v) { return defined $v ? 0 + sprintf('%.0f', $v) : undef }
sub _sum_defined (@v) { my ($s, $any) = (0, 0); for (@v) { next unless defined; $s += $_; $any = 1 } return $any ? $s : undef }

# _mem_figures($check_record): (total bytes, in-use bytes) of a `mem` check, or (). The total is
# the text's "of 15.6 GiB" when it has one, else available / available_pct; in use is the total
# less the available bytes (MB read as MiB), else the total x (100 - available_pct).
sub _mem_figures ($m) {
    my $p = $m->{perf} // {};
    my ($avail, $pct);
    if ($p->{available} && defined $SIZE_UNIT{ $p->{available}{uom} || 'B' }) { $avail = $p->{available}{value} * $SIZE_UNIT{ $p->{available}{uom} || 'B' } }
    $pct = $p->{available_pct}{value} if $p->{available_pct};
    my $total;
    if (($m->{text} // '') =~ /\bof ([0-9]+(?:\.[0-9]+)?) ([KMGT]i?B)\b/ && $SIZE_UNIT{$2}) { $total = $1 * $SIZE_UNIT{$2} }
    $total //= $avail * 100 / $pct if defined $avail && defined $pct && $pct >= 1;
    return unless defined $total && $total > 0;
    my $used = defined $avail ? $total - $avail : defined $pct ? $total * (100 - $pct) / 100 : undef;
    return unless defined $used;
    $used = 0 if $used < 0;
    $used = $total if $used > $total;
    return ($total, $used);
}

# _definition_project($dir, $name): the project of a stored definition (workloads/<name>.json), or undef.
sub _definition_project ($dir, $name) {
    return unless defined $dir;
    open(my $fh, '<:raw', "$dir/$name.json") or return;
    my $text = do { local $/; <$fh> };
    close $fh;
    my $d = eval { JSON::PP->new->utf8->decode($text) };
    return ref $d eq 'HASH' && defined $d->{project} && !ref $d->{project} ? "$d->{project}" : undef;
}

# _workload_owners(): {vm name => {workload, project, tenant, fqdns => [registry hosts the VM's MACs are]}},
# from the workload records (cluster key workload_<name>) and their stored definitions. Read only.
sub _workload_owners ($self) {
    my $reg = $self->registry;
    my $recs = eval { HPS::Monitor::workload_records($reg) } // {};
    my $dir = eval { $reg->workload_dir($reg->active_cluster) };
    require HPS::Workload;
    my %vm;
    for my $w (sort keys %$recs) {
        my $rec = $recs->{$w};
        next unless ref $rec->{vms} eq 'HASH';
        my $project = _definition_project($dir, $w);
        my $tenant = HPS::Workload::tenant_of($rec);
        for my $v (sort keys %{ $rec->{vms} }) {
            next if $vm{$v};
            my $x = $rec->{vms}{$v};
            my @f;
            for my $raw (ref $x eq 'HASH' && ref $x->{macs} eq 'ARRAY' ? @{ $x->{macs} } : ()) {
                next unless defined $raw && !ref $raw;
                my $mac = eval { $reg->resolve_mac($raw) } // next;
                my $f = eval { $reg->fqdn($mac) } // next;
                push @f, lc $f;
            }
            $vm{$v} = { workload => $w, project => $project, tenant => $tenant, fqdns => \@f };
        }
    }
    return \%vm;
}

sub usage_options (%raw) {
    return options(hours => $raw{hours} // USAGE_HOURS, step => $raw{step} // USAGE_STEP, max_buckets => USAGE_BUCKETS);
}

# cluster_usage(hours => N, step => S): {cluster, generated_at, hours, step, start, t, capacity, hosts,
# consumers, totals, resources_in_host_itself, truncated, notes} (the contract is docs/MONITORING.md "Usage").
sub cluster_usage ($self, %raw) {
    my $opt = usage_options(%raw);
    my ($start, $n) = $self->_grid($opt);
    my $step = $opt->{step};
    my (%H, @notes);
    my $put = sub ($arr, $b, $v) { $arr->[$b] = $v if defined $v && (!defined $arr->[$b] || $v > $arr->[$b]) };
    $self->_scan($start, sub ($e, $m) {
        my $h = $H{ $m->{host} } //= { fqdn => $m->{host}, newest => $e, latest => {}, ser => {}, guests => {} };
        my $k = $m->{kind};
        if ($k eq 'summary') { $h->{state} //= $m->{worst}; return 1 }
        if ($k eq 'unreachable' || $k eq 'pair_failed') { $h->{state} //= 'UNREACHABLE'; return 1 }
        if ($k eq 'stopped') { $h->{state} //= 'STOPPED'; return 1 }
        if ($k eq 'not_monitored') { $h->{state} //= 'NOT_MONITORED'; return 1 }
        return 1 unless $k eq 'check';
        my $b = int(($e - $start) / $step);
        return 1 if $b < 0 || $b >= $n;
        my $c = $m->{check};
        my $p = $m->{perf} // {};
        my $lat = $h->{latest};
        if ($c eq 'cpu') {
            $h->{cpu_seen} = 1;
            if ($p->{busy} && $p->{cpus} && $p->{cpus}{value} > 0) {
                my $v = $p->{busy}{value} * $p->{cpus}{value} / 100;
                $h->{cores} //= $p->{cpus}{value};
                $lat->{cpu_cores} //= $v;
                $put->($h->{ser}{cpu_cores} //= [], $b, $v);
            }
        }
        elsif ($c eq 'mem') {
            my ($total, $used) = _mem_figures($m);
            if (defined $used) {
                $h->{mem_total} //= $total;
                $lat->{mem_bytes} //= $used;
                $put->($h->{ser}{mem_bytes} //= [], $b, $used);
            }
        }
        elsif ($c eq 'diskio') {
            my (undef, $r) = utilisation($m);
            if (defined $r->{diskio_rd_Bps}) {
                $lat->{rd_Bps} //= $r->{diskio_rd_Bps};
                $lat->{wr_Bps} //= $r->{diskio_wr_Bps};
                $put->($h->{ser}{disk_Bps} //= [], $b, $r->{diskio_rd_Bps} + $r->{diskio_wr_Bps});
            }
        }
        elsif ($c eq 'net') {
            my (undef, $r) = utilisation($m);
            if (defined $r->{net_rx_Bps}) {
                $lat->{rx_Bps} //= $r->{net_rx_Bps};
                $lat->{tx_Bps} //= $r->{net_tx_Bps};
                $put->($h->{ser}{net_Bps} //= [], $b, $r->{net_rx_Bps} + $r->{net_tx_Bps});
            }
        }
        elsif ($c eq 'vms') {
            my $g = guest_perf($p);
            $h->{vms_epoch} //= $e;
            $h->{vms_count} //= $p->{vms}{value} if $p->{vms};
            for my $vm (keys %$g) {
                my $x = $g->{$vm};
                my $G = $h->{guests}{$vm} //= { ser => {} };
                @$G{qw(now epoch)} = ({%$x}, $e) unless $G->{now};
                my $s = $G->{ser};
                $put->($s->{cpu_cores} //= [], $b, defined $x->{cpu_pct} ? $x->{cpu_pct} / 100 : undef);
                $put->($s->{mem_bytes} //= [], $b, $x->{rss});
                $put->($s->{disk_Bps} //= [], $b, _sum_defined(@$x{qw(rd_Bps wr_Bps)}));
                $put->($s->{net_Bps} //= [], $b, _sum_defined(@$x{qw(rx_Bps tx_Bps)}));
            }
        }
        return 1;
    });

    my $owners = $self->_workload_owners;
    my @t = map { $start + $_ * $step } 0 .. $n - 1;
    my %answering;
    for my $f (keys %H) {
        my $h = $H{$f};
        $h->{state} //= 'UNKNOWN';
        $answering{$f} = 1 unless $h->{state} =~ /\A(?:UNREACHABLE|STOPPED|NOT_MONITORED)\z/;
    }

    # nested machines: a guest that is itself a listed host, counted once as the guest of its outer host
    my (%nested_in, %short_of, %is_host);
    $short_of{ HPS::Registry::short_name($_) } = $_ for keys %H;
    for my $of (sort grep { $answering{$_} } keys %H) {
        for my $vm (sort keys %{ $H{$of}{guests} }) {
            my @cand = ($owners->{$vm} ? @{ $owners->{$vm}{fqdns} } : (), defined $short_of{$vm} ? $short_of{$vm} : ());
            for my $f (@cand) {
                next if $f eq $of || !$H{$f};
                $nested_in{$f} //= $of;
                $is_host{$of}{$vm} //= HPS::Registry::short_name($f);
            }
        }
    }

    my (@hosts, @consumers);
    my $pad = sub ($a) { $#$a = $n - 1; return $a };
    my $has_data = sub ($s) { return scalar grep { my $a = $_; grep { defined } @$a } values %$s };
    for my $f (sort keys %H) {
        my $h = $H{$f};
        my $who = $self->_who($f);
        my $short = $who->{name};
        my $type = eval { defined $who->{mac} && $self->registry->host_exists($who->{mac}, 'TYPE') ? $self->registry->host_get($who->{mac}, 'TYPE') : undef };
        push @hosts, { name => $short, mac => $who->{mac}, type => $type, cores => $h->{cores}, guest_cores => undef,
                       mem_total_bytes => _r0($h->{mem_total}), guest_mem_max_bytes => undef, state => $h->{state}, sampled_at => _iso($h->{newest}),
                       ($f eq $self->ips_fqdn ? (role => 'ips') : ()) };
        next unless $answering{$f};
        my $nested = $nested_in{$f} ? 1 : 0;
        my $vm_now = sub ($x) {
            return { cpu_cores => defined $x->{cpu_pct} ? $x->{cpu_pct} / 100 : undef, mem_bytes => $x->{rss}, rd_Bps => $x->{rd_Bps}, wr_Bps => $x->{wr_Bps},
                     rx_Bps => $x->{rx_Bps}, tx_Bps => $x->{tx_Bps} };
        };
        my %gsum;
        for my $vm (sort keys %{ $h->{guests} }) {
            my $G = $h->{guests}{$vm};
            # a guest the host's newest vms line no longer names has stopped: its figures now are null (its sampled_at is its last sample)
            my $is_cur = $G->{epoch} == $h->{vms_epoch} ? 1 : 0;
            my $now = $is_cur ? $vm_now->($G->{now}) : {};
            if ($is_cur) { for my $k (keys %$now) { $gsum{$k} = $gsum{$k} // 0; $gsum{$k} += $now->{$k} // 0 } }
            my $o = $owners->{$vm};
            $pad->($_) for values %{ $G->{ser} };
            my $disk = _sum_defined(@$now{qw(rd_Bps wr_Bps)});
            my $net = _sum_defined(@$now{qw(rx_Bps tx_Bps)});
            push @consumers, {
                kind => 'guest', name => $vm, host => $short,
                workload => $o ? $o->{workload} : undef, project => $o ? $o->{project} : undef, tenant => $o ? $o->{tenant} : undef,
                vcpus => $G->{now}{vcpus}, mem_bytes => _r0($G->{now}{mem}),
                now => { cpu_cores => _r2($now->{cpu_cores}), mem_bytes => _r0($now->{mem_bytes}), rd_Bps => _r0($now->{rd_Bps}), wr_Bps => _r0($now->{wr_Bps}),
                         disk_Bps => _r0($disk), rx_Bps => _r0($now->{rx_Bps}), tx_Bps => _r0($now->{tx_Bps}), net_Bps => _r0($net), sampled_at => _iso($G->{epoch}) },
                _cur => $is_cur, _nested => $nested, _ser => $G->{ser},
                ($is_host{$f}{$vm} ? (is_host => $is_host{$f}{$vm}) : ()),
            };
        }
        # the host itself: its figure less its guests, never below 0; no total for a resource is null
        my %hs;
        for my $res (@USAGE_RES) {
            my $a = $h->{ser}{$res} or next;
            $pad->($a);
            my @gs = map { $_->{ser}{$res} } values %{ $h->{guests} };
            $hs{$res} = [ map { my $i = $_; defined $a->[$i] ? do { my $v = $a->[$i] - (_sum_defined(map { $_ ? $_->[$i] : undef } @gs) // 0); $v < 0 ? 0 : $v } : undef } 0 .. $n - 1 ];
        }
        my $lat = $h->{latest};
        my $sub = sub ($k) { return defined $lat->{$k} ? do { my $v = $lat->{$k} - ($gsum{$k} // 0); $v < 0 ? 0 : $v } : undef };
        my %hn = (cpu_cores => $sub->('cpu_cores'), mem_bytes => $sub->('mem_bytes'), rd_Bps => $sub->('rd_Bps'), wr_Bps => $sub->('wr_Bps'),
                  rx_Bps => $sub->('rx_Bps'), tx_Bps => $sub->('tx_Bps'));
        $h->{host_ser} = \%hs;
        $h->{host_now} = \%hn;
        if ($has_data->(\%hs) && !($f eq $self->ips_fqdn && !$h->{cpu_seen})) {
            my $disk = _sum_defined(@hn{qw(rd_Bps wr_Bps)});
            my $net = _sum_defined(@hn{qw(rx_Bps tx_Bps)});
            push @consumers, {
                kind => 'host', name => "$short (host itself)", host => $short, workload => undef, project => undef, tenant => undef, vcpus => undef, mem_bytes => undef,
                now => { cpu_cores => _r2($hn{cpu_cores}), mem_bytes => _r0($hn{mem_bytes}), rd_Bps => _r0($hn{rd_Bps}), wr_Bps => _r0($hn{wr_Bps}), disk_Bps => _r0($disk),
                         rx_Bps => _r0($hn{rx_Bps}), tx_Bps => _r0($hn{tx_Bps}), net_Bps => _r0($net), sampled_at => _iso($h->{newest}) },
                _cur => 1, _nested => $nested, _ser => \%hs,
                ($nested ? (internal_net => JSON::PP::true()) : ()),
            };
        }
    }

    # series arrays: rounded, one value or null per bucket
    for my $c (@consumers) {
        my $s = delete $c->{_ser};
        $c->{series} = { map { my $r = $_; $r => [ map { defined $_ ? ($r eq 'cpu_cores' ? _r2($_) : _r0($_)) : undef } @{ $s->{$r} // [ (undef) x $n ] } ] } @USAGE_RES };
    }
    # a guest's series already hold one entry per bucket (padded above); a missing resource is all null
    # totals: what the outermost hosts see (nested consumers left out); leaf_totals: the things that do the work (no guest that is itself a host)
    my (%tot_now, %tot_ser, %leaf_now, %leaf_ser);
    for my $r (@USAGE_RES) { $tot_ser{$r} = [ (undef) x $n ]; $leaf_ser{$r} = [ (undef) x $n ] }
    for my $c (@consumers) {
        my @into = ((!$c->{_nested} ? (\%tot_now, \%tot_ser) : ()), (!defined $c->{is_host} ? (\%leaf_now, \%leaf_ser) : ()));
        while (my ($now, $ser) = splice @into, 0, 2) {
            for my $res (@USAGE_RES) {
                if ($c->{_cur} && defined $c->{now}{$res}) { $now->{$res} = ($now->{$res} // 0) + $c->{now}{$res} }
                for my $i (0 .. $n - 1) {
                    my $v = $c->{series}{$res}[$i];
                    $ser->{$res}[$i] = ($ser->{$res}[$i] // 0) + $v if defined $v;
                }
            }
        }
    }
    for my $c (@consumers) {
        $c->{nested} = JSON::PP::true() if $c->{_nested};
        delete @$c{qw(_cur _nested)};
    }
    @consumers = sort { $a->{host} cmp $b->{host} || ($a->{kind} eq 'host' ? 1 : 0) <=> ($b->{kind} eq 'host' ? 1 : 0) || $a->{name} cmp $b->{name} } @consumers;
    my $rnd = sub ($r, $v) { return $r eq 'cpu_cores' ? _r2($v) : _r0($v) };
    my $mk = sub ($now, $ser) { return { now => { map { $_ => $rnd->($_, $now->{$_}) } @USAGE_RES }, series => { map { my $r = $_; $r => [ map { $rnd->($r, $_) } @{ $ser->{$r} } ] } @USAGE_RES } } };
    my $totals = $mk->(\%tot_now, \%tot_ser);
    my $leaf_totals = $mk->(\%leaf_now, \%leaf_ser);

    # capacity: the hosts that are not guests of a listed host (the outermost): the sum of their cores and of their memory totals
    # an outermost host with no cpu check at all does not run workloads (the boot server `ips`: its checks are disks and the self-check): not counted
    my %no_cpu = map { $_ => 1 } grep { $answering{$_} && !$H{$_}{cpu_seen} } keys %H;
    my @outer = grep { $answering{$_} && !$nested_in{$_} && !$no_cpu{$_} } sort keys %H;
    for my $f (grep { $no_cpu{$_} && !$nested_in{$_} } sort keys %H) {
        my $name = HPS::Registry::short_name($f);
        push @notes, $f eq $self->ips_fqdn
            ? "$name is the boot server, not a machine that runs workloads (no cpu check): left out of capacity and the consumers"
            : "$name has no cpu check: left out of capacity";
    }
    my %capacity = (cpu_cores => undef, mem_bytes => undef, basis => 'outermost host totals', hosts => [ map { HPS::Registry::short_name($_) } @outer ]);
    for my $pair ([ cpu_cores => 'cores', 'cores count' ], [ mem_bytes => 'mem_total', 'memory total' ]) {
        my ($res, $key, $what) = @$pair;
        my @lack = grep { !defined $H{$_}{$key} } @outer;
        if (!@outer) { next }
        if (@lack) { push @notes, 'capacity.' . $res . ' is null: the outermost host ' . join(', ', map { HPS::Registry::short_name($_) } @lack) . " has no $what"; next }
        $capacity{$res} = $res eq 'cpu_cores' ? _r2(_sum_defined(map { $H{$_}{$key} } @outer)) : _r0(_sum_defined(map { $H{$_}{$key} } @outer));
    }
    push @notes, 'net_Bps: the host-itself rows of nested hosts (internal_net) carry traffic between nested hosts, which may never leave the outermost host; the net_Bps leaf total counts it once per end, so it exceeds what the outermost host sees'
        if grep { $_->{internal_net} } @consumers;
    push @notes, 'capacity is the outermost hosts\' totals (their cores and memory), not the guest limit of a compute host';

    # what the host itself carries: a resource every answering host has a total for
    my @answer = grep { $answering{$_} && !($no_cpu{$_} && $_ eq $self->ips_fqdn) } sort keys %H;
    my @in_host = @answer ? grep { my $r = $_; !grep { !$H{$_}{ser}{$r} } @answer } @USAGE_RES : ();

    # notes
    for my $f (@answer) {
        my $h = $H{$f};
        my $name = HPS::Registry::short_name($f);
        my @missing = grep { !$h->{ser}{$_} } @USAGE_RES;
        push @notes, "$name: the host's checks give no total for " . join(', ', @missing) . ': its own share of them is null and the totals leave it out' if @missing;
        push @notes, "$name: runs " . $h->{vms_count} . ' guests; the first ' . MAX_GUESTS . ' by name are listed, the others stay in the host itself'
            if defined $h->{vms_count} && $h->{vms_count} > scalar keys %{ $h->{guests} } && scalar keys %{ $h->{guests} } >= MAX_GUESTS;
    }
    push @notes, 'guest_cores and guest_mem_max_bytes are null: the monitor does not record the guest limits of a compute host (the RESERVE line of host-resources)';
    push @notes, 'mem_total_bytes and the memory in use of a host are read from its mem check (the total from its text, else available / available_pct; MB read as MiB)';
    for my $f (sort keys %nested_in) {
        push @notes, HPS::Registry::short_name($f) . ' is a guest of ' . HPS::Registry::short_name($nested_in{$f}) . ': its consumers carry nested and are left out of the totals';
    }
    for my $f (sort keys %H) {
        next if $answering{$f};
        push @notes, HPS::Registry::short_name($f) . " is $H{$f}{state}: it contributes no consumer";
    }
    push @notes, 'stopped early: the scan limit was reached, the figures cover only part of the window' if $self->{truncated};
    push @notes, 'no hps-monitor lines in the window' unless %H;

    my $cluster = eval { $self->registry->active_cluster } // '';
    return {
        cluster => $cluster, generated_at => _iso($self->_now), hours => $opt->{hours}, step => $step, start => $start, t => \@t,
        capacity => \%capacity,
        hosts => \@hosts, consumers => \@consumers,
        totals => $totals, leaf_totals => $leaf_totals,
        resources_in_host_itself => \@in_host,
        truncated => $self->{truncated} ? JSON::PP::true() : JSON::PP::false(),
        notes => \@notes,
    };
}

1;
