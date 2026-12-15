package HPS::ClusterLaunch;
# The cluster launch from a definition file (docs/CLUSTER-LAUNCH.md): the parser of the file, and the sequencer that takes a
# boot server from nothing to a cluster whose compute hosts are assigned, paired and have their networks up (stage 1).
#
# The sequencer never writes the registry. Every change goes through a verb of the product (hps-onboard, hps-node, the New cluster
# script, the services script), and every verb goes through one function, run_verb, so that a test can put a fake in its place:
#   new(runner => sub { my ($argv) = @_; return { rc => 0, out => "..." } })
# The default runner starts the verb of the product tree (or, when HPS_CLUSTER_LAUNCH_RUNNER names a program, that program with the
# verb and its arguments) and gives back its exit status and its output, standard error included.
use strict;
use warnings;
use Carp qw(croak);
use Digest::SHA ();
use File::Basename qw(dirname);
use JSON::PP ();
use POSIX qw(strftime);
use Time::HiRes ();

our $VERSION = '1';

# the exit codes of bin/hps-cluster-launch
our %EXIT = ( done => 0, failed => 1, usage => 2, refused => 3 );

#--- the file -----------------------------------------------------------------------------------------------------------------

# the keys of the cluster, the answers of New cluster (operator-menu/bin/hps-menu-newcluster reads the same keys)
our @CLUSTER_KEYS = qw(name description dns_domain interface network ips_ip service_address dhcp_range_size dhcp_range
    storage_network storage_count start_services onboard_new_machines audit_max_concurrent);
our @LAUNCH_KEYS  = qw(adopt launch.wait_audit_seconds launch.wait_pair_seconds);
our @HOST_FIELDS  = qw(mac role profile os name boot_disk data_disk address);
our @STAGE2_FIELDS = qw(boot_disk data_disk address);
our %ROLE_TYPE    = ( tch => 'TCH', cnh => 'CNH', bld => 'BLD', 'sch-layer' => 'BSL' );    # the type word of each role
our %ROLE_AUDIT   = ( tch => 'tch', cnh => 'cnh', bld => 'bld', 'sch-layer' => 'bsl' );    # the role word of hps-onboard roles
our %ROLE_PROFILE = ( tch => 'STARTER', cnh => 'CONTAINER_HOST', bld => 'BUILDER' );     # the profile each role is assigned with
our @ROLES        = qw(tch sch-layer cnh bld ignore);
our @ASSIGN_ORDER = qw(tch cnh bld);                                                    # the roles stage 1 assigns, in the order of the file
our $DEFAULT_WAIT = 900;
our $MAX_FILE     = 256 * 1024;

my $IP_RE = qr/\A(?:(?:25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])\.){3}(?:25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])\z/;

sub _ip      { return defined $_[0] && $_[0] =~ $IP_RE }
sub _cidr    { return $_[0] =~ m{\A(.+)/([0-9]{1,2})\z} && _ip($1) && $2 <= 32 }
sub _is_disk { return $_[0] =~ /\A(?:largest|other|[A-Za-z0-9][A-Za-z0-9._:+-]{0,127})\z/ }

# each rule gives an error text, or undef when the value is fine
my %CLUSTER_RULE = (
    name => sub { ( $_[0] =~ /\A[a-zA-Z]([a-zA-Z0-9-]?[a-zA-Z0-9])*\z/ && length $_[0] <= 63 ) ? undef : 'a cluster name starts with a letter and has letters, digits and single hyphens (at most 63)' },
    description => sub { $_[0] =~ /["\\]/ ? 'a description has no double quote or backslash' : undef },
    dns_domain => sub { $_[0] =~ /\A[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?)*\z/ ? undef : 'a DNS domain is labels of letters, digits and hyphens, joined by dots' },
    interface => sub { $_[0] =~ /\A[A-Za-z0-9][A-Za-z0-9_.:@-]{0,14}\z/ ? undef : 'an interface name is 1 to 15 characters: letters, digits and _ . : @ -' },
    network => sub { ( _cidr( $_[0] ) && $_[0] =~ m{/(?:[89]|[12][0-9]|30)\z} ) ? undef : 'a network is A.B.C.0/N with N from 8 to 30' },
    ips_ip => sub { _ip( $_[0] ) ? undef : 'an IPv4 address' },
    service_address => sub { _ip( $_[0] ) ? undef : 'an IPv4 address' },
    dhcp_range_size => sub { $_[0] =~ /\A[1-9][0-9]{0,8}\z/ ? undef : 'a positive whole number' },
    dhcp_range => sub { ( $_[0] =~ /\A([0-9.]+)-([0-9.]+)\z/ && _ip($1) && _ip($2) ) ? undef : 'START-END, two IPv4 addresses' },
    storage_network => sub { ( lc $_[0] eq 'none' || ( _cidr( $_[0] ) && $_[0] =~ m{\A[0-9]+\.[0-9]+\.0\.0/(?:1[6-9]|2[0-8])\z} ) ) ? undef : 'none, or A.B.0.0/N with N from 16 to 28' },
    storage_count => sub { ( $_[0] =~ /\A[0-9]{1,2}\z/ && $_[0] >= 1 && $_[0] <= 10 ) ? undef : 'a whole number from 1 to 10' },
    start_services => sub { $_[0] =~ /\A(?:yes|no)\z/ ? undef : 'yes or no' },
    onboard_new_machines => sub { $_[0] =~ /\A(?:offer|audit)\z/ ? undef : 'offer or audit' },
    audit_max_concurrent => sub { ( $_[0] =~ /\A[0-9]{1,4}\z/ && $_[0] <= 1000 ) ? undef : 'a whole number from 0 to 1000' },
    adopt => sub { $_[0] =~ /\A(?:listed|all|none)\z/ ? undef : 'listed, all or none' },
    'launch.wait_audit_seconds' => sub { ( $_[0] =~ /\A[0-9]{1,5}\z/ && $_[0] >= 1 && $_[0] <= 86400 ) ? undef : 'a whole number of seconds from 1 to 86400' },
    'launch.wait_pair_seconds'  => sub { ( $_[0] =~ /\A[0-9]{1,5}\z/ && $_[0] >= 1 && $_[0] <= 86400 ) ? undef : 'a whole number of seconds from 1 to 86400' },
);

my %HOST_RULE = (
    mac => sub { $_[0] =~ /\A(?:[0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}\z|\A[0-9A-Fa-f]{12}\z/ ? undef : 'a MAC address: six pairs of hex digits joined by colons' },
    role => sub { ( grep { $_ eq $_[0] } @ROLES ) ? undef : 'a role: ' . join( ', ', @ROLES ) },
    profile => sub { $_[0] =~ /\A[A-Z][A-Z0-9_]{0,31}\z/ ? undef : 'a profile name in capitals, such as STARTER' },
    os => sub { $_[0] =~ /\A[a-z0-9_]+:[a-z0-9_-]+:[0-9][0-9A-Za-z.]*\z/ ? undef : 'ARCH:NAME:VERSION, such as x86_64:nixos:26.05' },
    name => sub { $_[0] =~ /\A[a-z][a-z0-9-]{0,62}\z/ ? undef : 'a host name: lower-case letters, digits and hyphens' },
    boot_disk => sub { _is_disk( $_[0] ) ? undef : 'a by-id disk name, or the word largest or other' },
    data_disk => sub { _is_disk( $_[0] ) ? undef : 'a by-id disk name, or the word largest or other' },
    address => sub { _ip( $_[0] ) ? undef : 'an IPv4 address' },
);

# mac_key(MAC): the MAC as 12 lower-case hex digits; mac_colon(MAC): aa:bb:cc:dd:ee:ff
sub mac_key {
    my ($m) = @_;
    $m = lc( $m // q{} );
    $m =~ s/[^0-9a-f]//g;
    return $m;
}

sub mac_colon { return join ':', unpack( '(A2)*', mac_key( $_[0] ) ) }

# parse_text(TEXT, NAME): ( \%definition, \@errors ). Every error carries NAME and its line; nothing is stopped at the first.
sub parse_text {
    my ( $text, $label ) = @_;
    $label //= 'the file';
    my ( @err, %cluster, %launch, %host, @order, %seen );
    my $n = 0;
    for my $raw ( split /\n/, $text // q{} ) {
        $n++;
        ( my $l = $raw ) =~ s/\r\z//;
        next if $l =~ /\A\s*(?:#.*)?\z/;
        unless ( $l =~ /\A\s*([A-Za-z_][A-Za-z0-9_.]*)\s*=\s*(.*?)\s*\z/ ) {
            push @err, "$label line $n: not a key = value line";
            next;
        }
        my ( $k, $v ) = ( $1, $2 );
        if ( $seen{$k}++ ) { push @err, "$label line $n: $k is given twice"; next }
        if ( $k =~ /\Ahost\.([0-9]+)\.([a-z_]+)\z/ ) {
            my ( $hn, $f ) = ( $1 + 0, $2 );
            if ( !$HOST_RULE{$f} ) { push @err, "$label line $n: $k: '$f' is not a field of a host (fields: @HOST_FIELDS)"; next }
            if ( $hn < 1 )        { push @err, "$label line $n: $k: host numbers start at 1"; next }
            if ( !exists $host{$hn} ) { $host{$hn} = { n => $hn, line => $n, lines => {} }; push @order, $hn }
            $host{$hn}{lines}{$f} = $n;
            if ( !length $v ) { $host{$hn}{empty}{$f} = 1; next }
            if ( my $e = $HOST_RULE{$f}->($v) ) { push @err, "$label line $n: $k: $e, not '$v'"; next }
            $host{$hn}{$f} = $f eq 'mac' ? mac_colon($v) : $v;
            next;
        }
        if ( $k =~ /\Ahost\./ ) { push @err, "$label line $n: $k: a host key is host.N.FIELD (fields: @HOST_FIELDS)"; next }
        if ( grep { $_ eq $k } @LAUNCH_KEYS ) {
            next unless length $v;
            if ( my $e = $CLUSTER_RULE{$k}->($v) ) { push @err, "$label line $n: $k: $e, not '$v'"; next }
            $launch{$k} = $v;
            next;
        }
        if ( grep { $_ eq $k } @CLUSTER_KEYS ) {
            next unless length $v;    # an empty value is no answer
            if ( my $e = $CLUSTER_RULE{$k}->($v) ) { push @err, "$label line $n: $k: $e, not '$v'"; next }
            $cluster{$k} = $v;
            next;
        }
        push @err, "$label line $n: '$k' is not a key of the definition file (cluster: @CLUSTER_KEYS; launch: @LAUNCH_KEYS; hosts: host.N.FIELD)";
    }
    push @err, "$label: name the cluster (name)" unless defined $cluster{name};
    if ( !defined $cluster{interface} && !( defined $cluster{network} && defined $cluster{ips_ip} ) ) {
        push @err, "$label: name the interface that faces the hardware (interface), or give network and ips_ip";
    }
    push @err, "$label: network and ips_ip go together: give both, or give the interface"
        if ( defined $cluster{network} xor defined $cluster{ips_ip} );
    my ( @hosts, %mac_at );
    for my $hn (@order) {
        my $h = $host{$hn};
        my $at = "$label line $h->{line}";
        push @err, "$at: host.$hn has no mac" unless defined $h->{mac};
        if ( $h->{empty}{role} || !defined $h->{role} ) {
            push @err, "$at: host.$hn.role is empty: choose a role (" . join( ', ', @ROLES ) . ')';
        }
        if ( defined $h->{mac} ) {
            if ( defined $mac_at{ $h->{mac} } ) { push @err, "$at: host.$hn.mac $h->{mac} is already host.$mac_at{$h->{mac}}" }
            else                                { $mac_at{ $h->{mac} } = $hn }
        }
        for my $f (@STAGE2_FIELDS) {
            next unless defined $h->{$f};
            push @err, "$label line $h->{lines}{$f}: host.$hn.$f is for the role sch-layer, and host.$hn is " . ( $h->{role} // 'without a role' )
                unless ( $h->{role} // q{} ) eq 'sch-layer';
        }
        for my $f (qw(profile os)) {
            next unless defined $h->{$f} && grep { ( $h->{role} // q{} ) eq $_ } qw(ignore);
            push @err, "$label line $h->{lines}{$f}: host.$hn.$f has no meaning for the role ignore";
        }
        push @hosts, $h;
    }
    my %def = (
        label      => $label,
        cluster    => \%cluster,
        adopt      => $launch{adopt} // 'listed',
        wait_audit => $launch{'launch.wait_audit_seconds'} // $DEFAULT_WAIT,
        wait_pair  => $launch{'launch.wait_pair_seconds'} // $DEFAULT_WAIT,
        hosts      => \@hosts,
    );
    return ( \%def, \@err );
}

# parse_file(PATH): ( \%definition, \@errors ); an unreadable file dies, as that is no answer of the person's
sub parse_file {
    my ($path) = @_;
    croak "$path is not a readable file\n" unless defined $path && -f $path && -r _;
    croak "$path is larger than $MAX_FILE bytes\n" if -s _ > $MAX_FILE;
    open( my $fh, '<', $path ) or croak "cannot read $path: $!\n";
    my $text = do { local $/; <$fh> };
    close $fh;
    my ( $def, $err ) = parse_text( $text, $path );
    $def->{path}   = $path;
    $def->{digest} = Digest::SHA::sha256_hex($text);
    return ( $def, $err );
}

#--- the sequencer ------------------------------------------------------------------------------------------------------------

our @STEPS = (
    [ 1,  'check' ],
    [ 2,  'create' ],
    [ 3,  'services' ],
    [ 4,  'offered' ],
    [ 5,  'audit' ],
    [ 6,  'eligibility' ],
    [ 7,  'assign' ],
    [ 8,  'pair' ],
    [ 9,  'networks' ],
    [ 10, 'stage2' ],
    [ 11, 'report' ],
);
my %ALWAYS_RUN = ( 1 => 1, 11 => 1 );    # the reads: they run again at every launch, whatever the record says

# new(def => \%definition, runner => CODE, ...): options dry_run, json, out (a filehandle), config_base, now, sleep, poll, waits
sub new {
    my ( $class, %o ) = @_;
    my $self = bless {
        def         => $o{def} // croak('new needs def'),
        runner      => $o{runner} // \&default_runner,
        dry_run     => $o{dry_run} ? 1 : 0,
        json        => $o{json} ? 1 : 0,
        out         => $o{out} // \*STDOUT,
        config_base => $o{config_base} // $ENV{HPS_CONFIG_BASE} // '/srv/hps-config',
        now         => $o{now} // sub { Time::HiRes::time() },
        sleep       => $o{sleep} // sub { Time::HiRes::sleep( $_[0] ) },
        poll        => $o{poll} // $ENV{HPS_CLUSTER_LAUNCH_POLL_SECONDS} // 10,
        note_every  => $o{note_every} // $ENV{HPS_CLUSTER_LAUNCH_NOTE_SECONDS} // 30,
        wait_audit  => $o{wait_audit} // $ENV{HPS_CLUSTER_LAUNCH_WAIT_SECONDS} // $o{def}{wait_audit},
        wait_pair   => $o{wait_pair} // $ENV{HPS_CLUSTER_LAUNCH_WAIT_SECONDS} // $o{def}{wait_pair},
        wait_services => $o{wait_services} // $ENV{HPS_CLUSTER_LAUNCH_WAIT_SECONDS} // 180,
        calls       => [],
        results     => [],
        ctx         => {},
    }, $class;
    return $self;
}

sub calls   { return @{ $_[0]{calls} } }
sub results { return @{ $_[0]{results} } }

# is_write(ARGV): true for a call that changes something (the dry run runs none of them)
sub is_write {
    my (@a) = @_;
    my $v = $a[0] // q{};
    return 1 if $v eq 'cluster-start-services';
    return ( $a[1] // q{} ) =~ /\A(?:adopt|ignore|assign)\z/ ? 1 : 0 if $v eq 'hps-onboard';
    return ( $a[1] // q{} ) eq 'net-up' && !grep { $_ eq '--dry-run' } @a ? 1 : 0 if $v eq 'hps-node';
    return ( $a[1] // q{} ) =~ /\Afile-create\z/ ? 1 : 0 if $v eq 'hps-menu-newcluster';
    return 0;
}

# run_verb(ARGV, %o): { rc, out } of one call of the product. The single place every call passes through.
sub run_verb {
    my ( $self, $argv, %o ) = @_;
    croak 'run_verb in a dry run: ' . join( q{ }, @{$argv} ) if $self->{dry_run} && is_write( @{$argv} ) && !$o{allow_write};
    push @{ $self->{calls} }, [ @{$argv} ];
    my $r = $self->{runner}->($argv);
    $r = { rc => 0, out => $r } unless ref $r eq 'HASH';
    $r->{out} //= q{};
    $r->{rc}  //= 0;
    return $r;
}

# json_verb(ARGV): ( DATA, RESULT ); DATA is undef when the call failed or did not print JSON
sub json_verb {
    my ( $self, $argv ) = @_;
    my $r = $self->run_verb($argv);
    return ( undef, $r ) if $r->{rc} != 0;
    my $d = eval { JSON::PP->new->decode( $r->{out} ) };
    return ( $d, $r );
}

# the default runner: the verb of the product tree, or HPS_CLUSTER_LAUNCH_RUNNER VERB ARG ...; standard error joined to the output
sub tree { return $ENV{HPS_CLUSTER_LAUNCH_TREE} // $ENV{HPS_SYSTEM_PATH} // dirname( dirname( dirname( dirname( __FILE__ ) ) ) ) }

sub verb_path {
    my ($verb) = @_;
    my $t = tree();
    return "$t/operator-menu/bin/$verb" if $verb =~ /\Ahps-menu-/;
    return "$t/scripts/cluster-start-services.sh" if $verb eq 'cluster-start-services';
    return "$t/bin/$verb";
}

sub default_runner {
    my ($argv) = @_;
    my @cmd = @{$argv};
    if ( defined $ENV{HPS_CLUSTER_LAUNCH_RUNNER} && length $ENV{HPS_CLUSTER_LAUNCH_RUNNER} ) { unshift @cmd, $ENV{HPS_CLUSTER_LAUNCH_RUNNER} }
    else                                                                                  { $cmd[0] = verb_path( $cmd[0] ) }
    my $timeout = $ENV{HPS_CLUSTER_LAUNCH_VERB_TIMEOUT} // 1800;
    pipe( my $r, my $w ) or return { rc => 127, out => "cannot make a pipe: $!\n" };
    my $pid = fork();
    return { rc => 127, out => "cannot fork: $!\n" } unless defined $pid;
    if ( !$pid ) {
        close $r;
        open( STDIN,  '<',  '/dev/null' );
        open( STDOUT, '>&', $w ) or exit 127;
        open( STDERR, '>&', $w ) or exit 127;
        exec { $cmd[0] } @cmd or do { print STDERR "cannot run $cmd[0]: $!\n"; exit 127 };
    }
    close $w;
    my $out = q{};
    my $timed_out;
    eval {
        local $SIG{ALRM} = sub { die "timeout\n" };
        alarm $timeout;
        local $/;
        $out = <$r> // q{};
        alarm 0;
    };
    if ( $@ && $@ eq "timeout\n" ) { $timed_out = 1; kill 'TERM', $pid }
    close $r;
    waitpid( $pid, 0 );
    my $st = $?;
    my $rc = $st & 127 ? 128 + ( $st & 127 ) : $st >> 8;
    $out .= "the call took longer than $timeout seconds and was stopped\n" if $timed_out;
    return { rc => $timed_out ? 124 : $rc, out => $out };
}

#--- output ---------------------------------------------------------------------------------------------------------------------

sub say_line {
    my ( $self, $text ) = @_;
    return if $self->{json};
    my $fh = $self->{out};
    print {$fh} "$text\n";
    return;
}

# tail(TEXT, N): the last N lines
sub tail {
    my ( $text, $n ) = @_;
    my @l = split /\n/, $text // q{};
    @l = @l[ -$n .. -1 ] if @l > $n;
    return join "\n", @l;
}

sub cmdline { return join q{ }, map { /\A[A-Za-z0-9_.,:=@%+\/-]+\z/ ? $_ : "'$_'" } @_ }

# fail(DETAIL, %o): ends the step that runs. verb => ARGV, out => the call's text, refused => 1 for the exit code 3
sub fail_step {
    my ( $self, $detail, %o ) = @_;
    die { failure => 1, detail => $detail, verb => $o{verb}, out => $o{out}, refused => $o{refused} ? 1 : 0, notes => $self->{notes} // [] };
}

sub note {
    my ( $self, $text ) = @_;
    push @{ $self->{notes} }, $text;
    return;
}

#--- helpers on the machines --------------------------------------------------------------------------------------------------------

# host_rows(): the registry's hosts as { mac_key => { state, init_ok } }, from hps-onboard list --all --json
sub host_states {
    my ($self) = @_;
    my ( $d, $r ) = $self->json_verb( [ 'hps-onboard', 'list', '--all', '--json' ] );
    return ( undef, $r ) unless ref $d eq 'ARRAY';
    return ( { map { mac_key( $_->{mac} ) => $_ } grep { ref $_ eq 'HASH' } @{$d} }, $r );
}

# held_rows(): the held machines { mac_key => { has_audit, ... } }, from hps-onboard list --json
sub held_rows {
    my ($self) = @_;
    my ( $d, $r ) = $self->json_verb( [ 'hps-onboard', 'list', '--json' ] );
    return ( undef, $r ) unless ref $d eq 'ARRAY';
    return ( { map { mac_key( $_->{mac} ) => $_ } grep { ref $_ eq 'HASH' } @{$d} }, $r );
}

# show_host(MAC): the hps-onboard show document, or undef
sub show_host {
    my ( $self, $mac ) = @_;
    my ( $d, $r ) = $self->json_verb( [ 'hps-onboard', 'show', $mac, '--json' ] );
    return ref $d eq 'HASH' ? $d : undef;
}

sub identity { my ($s) = @_; return ref $s->{identity} eq 'HASH' ? $s->{identity} : {} }

sub truthy { return defined $_[0] && $_[0] =~ /\A(?:1|true|yes)\z/i ? 1 : 0 }

# the host key ctrl_exec_paired holds the time of the pairing in epoch seconds (seen on pm1: 1797339152), so any
# positive number is paired
sub paired_value { return defined $_[0] && $_[0] =~ /\A(?:true|yes|[1-9][0-9]*)\z/i ? 1 : 0 }

# the starter releases the boot server holds, as ARCH:NAME:VERSION in the order of hps-starter list; newest last
sub starters {
    my ($self) = @_;
    return @{ $self->{ctx}{starters} } if $self->{ctx}{starters};
    my ( $d, $r ) = $self->json_verb( [ 'hps-starter', 'list', '--json' ] );
    return unless ref $d eq 'ARRAY';
    my @s = map { "x86_64:$_->{os}:$_->{version}" } grep { ref $_ eq 'HASH' && defined $_->{os} && defined $_->{version} } @{$d};
    $self->{ctx}{starters} = \@s;
    return @s;
}

# host_plan(HOST): the role, profile and OS the sequencer would assign the host with, and the type word
sub host_plan {
    my ( $self, $h ) = @_;
    my @s = $self->starters;
    return {
        type    => $ROLE_TYPE{ $h->{role} },
        profile => $h->{profile} // $ROLE_PROFILE{ $h->{role} } // 'STARTER',
        os      => $h->{os} // $s[-1],
    };
}

sub assigned_hosts { my ($self) = @_; return grep { my $r = $_->{role}; grep { $_ eq $r } @ASSIGN_ORDER } @{ $self->{def}{hosts} } }

sub hosts_of {
    my ( $self, @roles ) = @_;
    my %w = map { $_ => 1 } @roles;
    return grep { $w{ $_->{role} } } @{ $self->{def}{hosts} };
}

# wait_until(SECONDS, CODE): CODE returns ( done, status text ) at each poll; true when done, false at the bound
sub wait_until {
    my ( $self, $seconds, $code, $what ) = @_;
    my $start = $self->{now}->();
    my $last_note = $start;
    while (1) {
        my ( $done, $text ) = $code->();
        return 1 if $done;
        my $t = $self->{now}->();
        return 0 if $t - $start >= $seconds;
        if ( $t - $last_note >= $self->{note_every} && defined $text && length $text ) {
            $self->say_line( sprintf( '    waiting %d of %d seconds for %s: %s', $t - $start, $seconds, $what, $text ) );
            $last_note = $t;
        }
        my $left = $seconds - ( $t - $start );
        $self->{sleep}->( $left < $self->{poll} ? $left : $self->{poll} );
    }
}

#--- the steps ----------------------------------------------------------------------------------------------------------------------

# step 1: the file, the answers of New cluster (its own dry run, while no cluster exists) and the resources. Nothing is written.
sub step_check {
    my ($self) = @_;
    my $def = $self->{def};
    if ( @{ $def->{errors} // [] } ) {
        $self->note($_) for @{ $def->{errors} };
        $self->fail_step( scalar( @{ $def->{errors} } ) . ' error(s) in the file' );
    }
    my @hosts = @{ $def->{hosts} };
    my $stage1 = scalar( $self->assigned_hosts );
    my $stage2 = scalar( $self->hosts_of('sch-layer') );
    my @bad;
    # names the product will give: the type, a hyphen and a number from 1 in assignment order (a warning, never a failure)
    my %count;
    for my $h ( $self->assigned_hosts ) {
        my $guess = lc( $ROLE_TYPE{ $h->{role} } ) . sprintf( '-%03d', ++$count{ $h->{role} } );
        $self->note("host.$h->{n}.name is $h->{name}; the product names a first assignment of this order $guess (a different name is reported at step 8, never forced)")
            if defined $h->{name} && $h->{name} ne $guess;
    }
    my $state = $self->cluster_state;
    if ( !defined $state->{name} && $state->{known} ) {
        my $r = $self->run_verb( [ 'hps-menu-newcluster', 'file-check', "--file=$def->{path}" ] );
        push @bad, [ "the answers of New cluster are refused (exit $r->{rc})", [ 'hps-menu-newcluster', 'file-check', "--file=$def->{path}" ], $r->{out} ] if $r->{rc} != 0;
    }
    my @os_wanted = map { $_->{os} // () } grep { $_->{role} ne 'ignore' && $_->{role} ne 'sch-layer' } @hosts;
    if ( $stage1 || @os_wanted ) {
        my @s = $self->starters;
        if ( !defined $self->{ctx}{starters} ) { $self->note('hps-starter list could not be read: the operating systems are not verified') }
        elsif ( !@s ) { push @bad, [ 'hps-starter holds no operating system: synchronise one first (hps-starter sync)', [ 'hps-starter', 'list', '--json' ], q{} ] }
        else {
            my %have = map { $_ => 1 } @s;
            for my $h ( grep { defined $_->{os} && $_->{role} ne 'ignore' } @hosts ) {
                push @bad, [ "host.$h->{n}.os $h->{os} is not held by hps-starter (" . join( ', ', @s ) . ')', [ 'hps-starter', 'list', '--json' ], q{} ] unless $have{ $h->{os} };
            }
        }
    }
    {
        my ( $d, $r ) = $self->json_verb( [ 'hps-pins', 'list', '--json' ] );
        if ( ref $d ne 'ARRAY' ) { $self->note("hps-pins list could not be read (exit $r->{rc}): the audit image is not verified") }
        else {
            my @audit = grep { ref $_ eq 'HASH' && ref $_->{profiles} eq 'ARRAY' && grep { /audit/i } @{ $_->{profiles} } } @{$d};
            push @bad, [ 'hps-pins holds no audit image: the machines cannot be audited', [ 'hps-pins', 'list', '--json' ], q{} ] unless @audit;
        }
    }
    $self->fail_bad( \@bad ) if @bad;
    my $detail = scalar(@hosts) . " host(s): $stage1 for stage 1";
    $detail .= ", $stage2 for stage 2 (not built)" if $stage2;
    return { status => 'ok', detail => $detail };
}

sub fail_bad {
    my ( $self, $bad ) = @_;
    my ( $first, @rest ) = @{$bad};
    $self->fail_step( join( '; ', map { $_->[0] } $first, @rest ), verb => $first->[1], out => $first->[2] );
}

# cluster_state(): { known, name }: the running cluster, from hps-menu-newcluster state --plain
sub cluster_state {
    my ($self) = @_;
    return $self->{ctx}{cluster} if $self->{ctx}{cluster};
    my $r = $self->run_verb( [ 'hps-menu-newcluster', 'state', '--plain' ] );
    my %s = ( known => 0 );
    if ( $r->{rc} == 0 ) {
        $s{known} = 1;
        $s{name} = $1 if $r->{out} =~ /^configured (\S+)/m;
    }
    else { $s{error} = $r->{out} }
    $self->{ctx}{cluster} = \%s;
    return \%s;
}

# the differences between the file's answers and the running cluster (a listing only; changing a setting is the Cluster settings form's job)
sub cluster_differences {
    my ($self) = @_;
    my $c = $self->{def}{cluster};
    my ( $d, $r ) = $self->json_verb( [ 'hps-cluster-config', 'show', '--json' ] );
    return ( 'the running settings could not be read (hps-cluster-config show)' ) unless ref $d eq 'HASH';
    my %run;
    for my $part (qw(keys derived other)) {
        for my $row ( ref $d->{$part} eq 'ARRAY' ? @{ $d->{$part} } : () ) { $run{ $row->{key} } = $row->{value} if defined $row->{value} }
    }
    my %map = (
        dns_domain => 'network_dns_domain', interface => 'network_dhcp_iface', service_address => 'network_service_address',
        onboard_new_machines => 'onboard_new_machines', audit_max_concurrent => 'audit_max_concurrent', storage_count => 'network_storage_count',
        description => 'DESCRIPTION',
    );
    my @diff;
    for my $k ( sort keys %map ) {
        next unless defined $c->{$k};
        my $have = $run{ $map{$k} };
        next if defined $have && "$have" eq $c->{$k};
        push @diff, "$k: the file says $c->{$k}; the cluster has " . ( defined $have ? $have : 'nothing' );
    }
    if ( defined $c->{dhcp_range} ) {
        my $have = ( $run{network_dhcp_range_start} // q{} ) . '-' . ( $run{network_dhcp_range_end} // q{} );
        push @diff, "dhcp_range: the file says $c->{dhcp_range}; the cluster has $have" if $have ne $c->{dhcp_range};
    }
    return @diff;
}

# step 2: create the cluster when there is none; compare when it is this one; refuse when it is another
sub step_create {
    my ($self) = @_;
    my $def = $self->{def};
    my $name = $def->{cluster}{name};
    my $s = $self->cluster_state;
    if ( defined $s->{name} ) {
        $self->fail_step( "a different cluster exists: $s->{name} (the file names $name); a launch makes the cluster of its own file only", refused => 1 )
            if $s->{name} ne $name;
        my @diff = $self->cluster_differences;
        $self->note("differs: $_") for @diff;
        return { status => 'skipped', detail => "the cluster $name exists" . ( @diff ? ' (' . scalar(@diff) . ' difference(s) from the file, not changed: Cluster settings changes them)' : ', its settings match the file' ) };
    }
    if ( $self->{dry_run} ) {
        my $r = $self->run_verb( [ 'hps-menu-newcluster', 'file-check', "--file=$def->{path}" ] );
        $self->fail_step( "the answers of New cluster are refused (exit $r->{rc})", verb => [ 'hps-menu-newcluster', 'file-check', "--file=$def->{path}" ], out => $r->{out} ) if $r->{rc} != 0;
        $self->note('would run: ' . cmdline( 'hps-menu-newcluster', 'file-create', "--file=$def->{path}", '--no-start' ) );
        return { status => 'ok', detail => "would create the cluster $name" };
    }
    my @argv = ( 'hps-menu-newcluster', 'file-create', "--file=$def->{path}", '--no-start' );
    my $r = $self->run_verb( \@argv );
    $self->fail_step( "the cluster $name was not created (exit $r->{rc})", verb => \@argv, out => $r->{out} ) if $r->{rc} != 0;
    delete $self->{ctx}{cluster};
    return { status => 'ok', detail => "created the cluster $name" };
}

# step 3: the services, when they are not running. Running means the boot services are ready (DHCP, TFTP, the boot
# manager): hps-ips-check --boot-ready. A registry read is no proof: it answers as soon as a cluster exists.
sub step_services {
    my ($self) = @_;
    my @ready = ( 'hps-ips-check', '--boot-ready' );
    my $probe = sub { my $r = $self->run_verb( \@ready ); return $r };
    my $p = $probe->();
    return { status => 'skipped', detail => 'the services answer' } if $p->{rc} == 0;
    if ( $self->{dry_run} ) {
        $self->note('would run: ' . cmdline('cluster-start-services') );
        return { status => 'ok', detail => 'the services do not answer yet; would start them' };
    }
    my @argv = ('cluster-start-services');
    my $r = $self->run_verb( \@argv );
    $self->fail_step( "the services were not started (exit $r->{rc})", verb => \@argv, out => $r->{out} ) if $r->{rc} != 0;
    my $up = $self->wait_until( $self->{wait_services}, sub { my $q = $probe->(); return ( $q->{rc} == 0, tail( $q->{out}, 1 ) ) }, 'the services to answer' );
    $self->fail_step( "the services were started and do not answer after $self->{wait_services} seconds", verb => \@ready, out => $probe->()->{out} ) unless $up;
    return { status => 'ok', detail => 'started' };
}

# step 4: every listed machine is seen, then adopted (or ignored) as the file says
sub step_offered {
    my ($self) = @_;
    my $def = $self->{def};
    my @listed = @{ $def->{hosts} };
    my %want = map { mac_key( $_->{mac} ) => $_ } @listed;
    my ( $states, $r );
    my @missing;
    my $seen = sub {
        ( $states, $r ) = $self->host_states;
        return ( 0, 'the list of machines could not be read: ' . tail( $r->{out}, 1 ) ) unless $states;
        @missing = grep { !$states->{$_} } sort keys %want;
        return ( !@missing, 'not yet seen: ' . join( ', ', map { mac_colon($_) } @missing ) );
    };
    my $ok;
    if ( $self->{dry_run} ) { $seen->(); $ok = !@missing && $states }
    else { $ok = $self->wait_until( $self->{wait_audit}, $seen, 'the machines to boot from this server' ) }
    if ( !$states ) {
        if ( $self->{dry_run} ) { $self->note('the list of machines could not be read; nothing is known yet') ; @missing = sort keys %want; $states = {} }
        else { $self->fail_step( 'the list of machines could not be read', verb => [ 'hps-onboard', 'list', '--all', '--json' ], out => $r->{out} ) }
    }
    if ( !$ok && !$self->{dry_run} ) {
        $self->fail_step( 'after ' . $self->{wait_audit} . ' seconds these machines have not asked this server for a boot: ' . join( ', ', map { mac_colon($_) } @missing )
            . '. Power them on, on the hardware network, and run the launch again' );
    }
    if ( $self->{dry_run} && @missing ) {
        $self->note( 'would wait up to ' . $self->{wait_audit} . ' seconds for: ' . join( ', ', map { mac_colon($_) } @missing ) . '; power them on' );
    }
    my ( @adopt, @ignore, $adopt_all );
    my $mode = $def->{adopt};
    for my $h (@listed) {
        my $st = $states->{ mac_key( $h->{mac} ) } ? ( $states->{ mac_key( $h->{mac} ) }{state} // q{} ) : q{};
        next unless length $st;
        if ( $h->{role} eq 'ignore' ) { push @ignore, $h if $st eq 'OFFERED' || $st eq 'HELD'; next }
        push @adopt, $h if $st eq 'OFFERED' && $mode eq 'listed';
    }
    $adopt_all = $mode eq 'all' && grep { ( $_->{state} // q{} ) eq 'OFFERED' } values %{$states};
    my @done;
    for my $h (@ignore) {
        my @argv = ( 'hps-onboard', 'ignore', $h->{mac} );
        if ( $self->{dry_run} ) { $self->note( 'would run: ' . cmdline(@argv) ); push @done, "ignore $h->{mac}"; next }
        my $x = $self->run_verb( \@argv );
        $self->fail_step( "$h->{mac} was not ignored (exit $x->{rc})", verb => \@argv, out => $x->{out} ) if $x->{rc} != 0;
        push @done, "ignored $h->{mac}";
    }
    if ($adopt_all) {
        my @argv = qw(hps-onboard adopt all);
        if ( $self->{dry_run} ) { $self->note( 'would run: ' . cmdline(@argv) ); push @done, 'adopt all' }
        else {
            my $x = $self->run_verb( \@argv );
            $self->fail_step( "the machines were not adopted (exit $x->{rc})", verb => \@argv, out => $x->{out} ) if $x->{rc} != 0;
            push @done, 'adopted every offered machine';
        }
    }
    for my $h (@adopt) {
        my @argv = ( 'hps-onboard', 'adopt', $h->{mac} );
        if ( $self->{dry_run} ) { $self->note( 'would run: ' . cmdline(@argv) ); push @done, "adopt $h->{mac}"; next }
        my $x = $self->run_verb( \@argv );
        $self->fail_step( "$h->{mac} was not adopted (exit $x->{rc})", verb => \@argv, out => $x->{out} ) if $x->{rc} != 0;
        push @done, "adopted $h->{mac}";
    }
    return { status => 'ok', detail => @done ? join( '; ', @done ) : ( $mode eq 'none' ? 'adopt = none: nothing adopted' : 'nothing to adopt or ignore' ) };
}

# step 5: the audits of the machines that take a role
sub step_audit {
    my ($self) = @_;
    my @need = $self->hosts_of( @ASSIGN_ORDER, 'sch-layer' );
    return { status => 'skipped', detail => 'no machine takes a role' } unless @need;
    my @missing;
    my ( $held, $r );
    my $check = sub {
        ( $held, $r ) = $self->held_rows;
        my ( $states, $r2 ) = $self->host_states;
        return ( 0, 'the lists could not be read: ' . tail( ( $held ? $r2 : $r )->{out}, 1 ) ) unless $held && $states;
        @missing = ();
        for my $h (@need) {
            my $k = mac_key( $h->{mac} );
            my $st = $states->{$k} ? ( $states->{$k}{state} // q{} ) : q{};
            next if length $st && $st ne 'HELD' && $st ne 'OFFERED' && $st ne 'IGNORED';    # already has a role
            next if $held->{$k} && $held->{$k}{has_audit};
            push @missing, $h->{mac} . ( $st eq 'OFFERED' ? ' (still offered: adopt it)' : q{} );
        }
        return ( !@missing, 'no audit yet: ' . join( ', ', @missing ) );
    };
    my $ok;
    if ( $self->{dry_run} ) { $check->(); $ok = !@missing; $self->note( 'would wait up to ' . $self->{wait_audit} . ' seconds for the audit of: ' . join( ', ', @missing ) ) if @missing }
    else { $ok = $self->wait_until( $self->{wait_audit}, $check, 'the audits' ) }
    $self->fail_step( 'after ' . $self->{wait_audit} . ' seconds there is no audit for: ' . join( ', ', @missing )
        . '. Reset these machines: one can fail its audit boot and sit in the firmware shell; if a machine is only offered, adopt it (adopt = none leaves that to you)' ) unless $ok || $self->{dry_run};
    return { status => 'ok', detail => scalar(@need) . ( $ok ? ' audited' : ' to be audited' ) };
}

# step 6: the audit says each machine may take its role; no override here
sub step_eligibility {
    my ($self) = @_;
    my @hosts = $self->hosts_of( @ASSIGN_ORDER, 'sch-layer' );
    return { status => 'skipped', detail => 'no machine takes a role' } unless @hosts;
    my ( @bad, $first_verb, $first_out, $checked );
    my ( $states ) = $self->host_states;
    $states ||= {};
    for my $h (@hosts) {
        my $k = mac_key( $h->{mac} );
        my $st = $states->{$k} ? ( $states->{$k}{state} // q{} ) : q{};
        if ( length $st && $st ne 'HELD' && $st ne 'OFFERED' && $st ne 'IGNORED' ) { $self->note("$h->{mac}: already has a role; the audit is not asked again"); next }
        my @argv = ( 'hps-onboard', 'roles', $h->{mac}, '--json' );
        my ( $d, $r ) = $self->json_verb( \@argv );
        if ( $self->{dry_run} && ( ref $d ne 'HASH' || ref $d->{roles} ne 'ARRAY' ) ) {
            $self->note("$h->{mac}: the audit is not there yet; the eligibility for $h->{role} would be checked once it is");
            next;
        }
        if ( ref $d ne 'HASH' || ref $d->{roles} ne 'ARRAY' ) {
            push @bad, "$h->{mac}: the roles could not be read (exit $r->{rc})";
            ( $first_verb, $first_out ) = ( \@argv, $r->{out} ) unless $first_verb;
            next;
        }
        my ($row) = grep { ref $_ eq 'HASH' && ( $_->{role} // q{} ) eq $ROLE_AUDIT{ $h->{role} } } @{ $d->{roles} };
        if ( !$row || !$row->{available} ) { push @bad, "$h->{mac}: the role $h->{role} is not built"; next }
        if ( !$row->{eligible} ) { push @bad, "$h->{mac} cannot be $h->{role}: " . ( $row->{why} // 'the audit rules it out' ); next }
        $self->note("$h->{mac}: $h->{role} is allowed but " . ( $row->{why} // 'not checked' ) ) unless $row->{checked};
        $checked++;
    }
    $self->fail_step( join( '; ', @bad ) . ' (a launch has no override: fix the machine, or change its role in the file)', verb => $first_verb, out => $first_out ) if @bad;
    return { status => 'ok', detail => ( $checked // 0 ) . ' machine(s) eligible' };
}

# step 7: the network-boot roles, in the order of the file
sub step_assign {
    my ($self) = @_;
    my @hosts = $self->assigned_hosts;
    return { status => 'skipped', detail => 'no network-boot machine in the file' } unless @hosts;
    my ( @done, @kept );
    for my $h (@hosts) {
        my $type = $ROLE_TYPE{ $h->{role} };
        my $s = $self->show_host( $h->{mac} );
        my $id = $s ? identity($s) : {};
        my $state = $s ? ( $s->{state} // $id->{STATE} // q{} ) : q{};
        if ( $s && $state ne 'HELD' && $state ne 'OFFERED' && length( $id->{TYPE} // q{} ) ) {
            my @have = map { uc } split /,/, $id->{TYPE};
            $self->fail_step( "$h->{mac} is assigned the role $id->{TYPE} and the file says $h->{role} ($type): a launch does not change a role (retype or forget the host first)" )
                unless grep { $_ eq $type } @have;
            push @kept, $h->{mac};
            next;
        }
        my $plan = $self->host_plan($h);
        unless ( defined $plan->{os} ) { $self->fail_step("host.$h->{n}: no operating system: give host.$h->{n}.os, or synchronise a starter") }
        my @argv = ( 'hps-onboard', 'assign', $h->{mac}, '--type', $plan->{type}, '--profile', $plan->{profile}, '--os', $plan->{os} );
        if ( $self->{dry_run} ) { $self->note( 'would run (assign has no dry run): ' . cmdline(@argv) ); push @done, "assign $h->{mac} $type"; next }
        my $r = $self->run_verb( \@argv );
        $self->fail_step( "$h->{mac} was not assigned $type (exit $r->{rc})", verb => \@argv, out => $r->{out} ) if $r->{rc} != 0;
        push @done, "assigned $h->{mac} $type";
    }
    my $detail = join '; ', @done, ( @kept ? scalar(@kept) . ' already had the role' : () );
    return { status => ( @done ? 'ok' : 'skipped' ), detail => $detail };
}

# step 8: pairing, and the name the product gave
sub step_pair {
    my ($self) = @_;
    my @hosts = $self->assigned_hosts;
    return { status => 'skipped', detail => 'no network-boot machine in the file' } unless @hosts;
    my ( %name, @waiting, @failed );
    my $check = sub {
        @waiting = ();
        @failed  = ();
        for my $h (@hosts) {
            my $s = $self->show_host( $h->{mac} );
            my $id = $s ? identity($s) : {};
            my $init = $s ? ( $s->{init_ok} // $id->{init_ok} ) : undef;
            if ( defined $init && $init =~ /\Afalse\z/i ) { push @failed, $h->{mac}; next }
            if ( $s && paired_value( $id->{ctrl_exec_paired} ) && length( $id->{HOSTNAME} // q{} ) ) { $name{ $h->{mac} } = $id->{HOSTNAME}; next }
            push @waiting, $h->{mac} . ( $s && length( $id->{HOSTNAME} // q{} ) ? " ($id->{HOSTNAME})" : q{} );
        }
        return ( !@waiting && !@failed, 'not paired: ' . join( ', ', @waiting ) );
    };
    my $ok;
    if ( $self->{dry_run} ) { $check->(); $ok = !@waiting && !@failed; $self->note( 'would wait up to ' . $self->{wait_pair} . ' seconds for pairing of: ' . join( ', ', @waiting ) ) if @waiting }
    else {
        $ok = $self->wait_until( $self->{wait_pair}, sub { my @r = $check->(); return ( @failed ? 1 : $r[0], $r[1] ) }, 'pairing' );
    }
    $self->fail_step( 'the first boot of these machines reported a failure (init_ok false): ' . join( ', ', @failed ) . '. Read their console or hps-onboard show' ) if @failed;
    $self->fail_step( 'after ' . $self->{wait_pair} . ' seconds these machines are not paired and named: ' . join( ', ', @waiting ) . '. Check that each has power and boots from this server' ) unless $ok || $self->{dry_run};
    $self->{ctx}{names} = \%name;
    for my $h (@hosts) {
        next unless defined $h->{name} && defined $name{ $h->{mac} } && $name{ $h->{mac} } ne $h->{name};
        $self->note("host.$h->{n}.name is $h->{name}, and the product named $h->{mac} $name{$h->{mac}}: names follow the order of assignment, the name is not changed");
    }
    return { status => 'ok', detail => join( ', ', map { "$_ $name{$_}" } sort keys %name ) || ( $self->{dry_run} ? 'would wait' : 'paired' ) };
}

# step 9: the storage networks of the compute hosts
sub step_networks {
    my ($self) = @_;
    my @hosts = $self->hosts_of('tch');
    return { status => 'skipped', detail => 'no compute host in the file' } unless @hosts;
    my @did;
    for my $h (@hosts) {
        my $name = $self->{ctx}{names} ? $self->{ctx}{names}{ $h->{mac} } : undef;
        if ( !defined $name ) {
            my $s = $self->show_host( $h->{mac} );
            $name = $s ? identity($s)->{HOSTNAME} : undef;
        }
        if ( !defined $name || !length $name ) {
            if ( $self->{dry_run} ) { $self->note( "would run for $h->{mac} once it has a name: hps-node net-up HOST --dry-run, then hps-node net-up HOST, then hps-node net-status HOST" ); next }
            $self->fail_step("$h->{mac} has no host name yet: the networks need it");
        }
        my @dry = ( 'hps-node', 'net-up', $name, '--dry-run' );
        my $r = $self->run_verb( \@dry );
        $self->fail_step( "the dry run of net-up for $name failed (exit $r->{rc})", verb => \@dry, out => $r->{out} ) if $r->{rc} != 0;
        if ( $self->{dry_run} ) { $self->note( 'would run: ' . cmdline( 'hps-node', 'net-up', $name ) ) }
        else {
            my @real = ( 'hps-node', 'net-up', $name );
            my $x = $self->run_verb( \@real );
            $self->fail_step( "net-up for $name failed (exit $x->{rc})", verb => \@real, out => $x->{out} ) if $x->{rc} != 0;
        }
        my @st = ( 'hps-node', 'net-status', $name );
        my $s = $self->run_verb( \@st );
        $self->fail_step( "net-status of $name failed (exit $s->{rc})", verb => \@st, out => $s->{out} ) if $s->{rc} != 0;
        push @did, $name;
    }
    return { status => 'ok', detail => @did ? join( ', ', @did ) . ( $self->{dry_run} ? ' (dry run)' : ' up' ) : 'no compute host has a name yet' };
}

# step 10: the storage-class machines are stage 2
sub step_stage2 {
    my ($self) = @_;
    my @hosts = $self->hosts_of('sch-layer');
    return { status => 'skipped', detail => 'no storage-class machine in the file' } unless @hosts;
    for my $h (@hosts) {
        $self->note("host.$h->{n} $h->{mac}: stage 2 (layer host, storage host VM, pool): not built");
    }
    return { status => 'skipped', detail => scalar(@hosts) . ' storage-class machine(s): stage 2 (layer host, storage host VM, pool): not built' };
}

# step 11: where the cluster stands, and what is left for a person
sub step_report {
    my ($self) = @_;
    my @calls = ( [ 'hps-onboard', 'list', '--all' ], [ 'hps-issues', 'list' ] );
    my @lines;
    for my $argv (@calls) {
        my $r = $self->run_verb($argv);
        push @lines, "$argv->[0] $argv->[1]" . ( $argv->[2] ? " $argv->[2]" : q{} ) . ( $r->{rc} == 0 ? ':' : " (exit $r->{rc}):" );
        push @lines, map { "  $_" } split /\n/, $r->{out};
    }
    if ( $self->{dry_run} ) { push @lines, 'hps-ips-check: not run in a dry run (it writes its result file)' }
    else {
        my $r = $self->run_verb( ['hps-ips-check'] );
        my ($sum) = $r->{out} =~ /^(summary: .*)$/m;
        push @lines, 'hps-ips-check: ' . ( $sum // "no summary line (exit $r->{rc})" );
    }
    my $stage2 = scalar( $self->hosts_of('sch-layer') );
    push @lines, 'What is left for a person:',
        '  stage 2: the storage-class machines become layer hosts with a storage host VM and a pool' . ( $stage2 ? " ($stage2 in this file)" : q{} ) . ': not built',
        '  stage 3: the boot server moves to the layer hosts and floats between them: not built',
        '  meanwhile: look at the cluster under Manage and status, and keep this boot server running';
    $self->note($_) for @lines;
    return { status => 'ok', detail => $self->{dry_run} ? 'dry run: reads only' : 'reported' };
}

#--- the record ---------------------------------------------------------------------------------------------------------------------

# state_path(): the file of the record of this cluster's launch, in the config base (a file of the state tree, not of the registry)
sub state_path {
    my ($self) = @_;
    return "$self->{config_base}/launch/$self->{def}{cluster}{name}.json";
}

sub load_state {
    my ($self) = @_;
    my $p = $self->state_path;
    return unless -f $p;
    open( my $fh, '<', $p ) or return;
    my $t = do { local $/; <$fh> };
    close $fh;
    my $d = eval { JSON::PP->new->decode($t) };
    return ref $d eq 'HASH' ? $d : undef;
}

sub save_state {
    my ( $self, $state ) = @_;
    return if $self->{dry_run} || $self->{check_only};
    my $p   = $self->state_path;
    my $dir = dirname($p);
    unless ( -d $dir ) {
        require File::Path;
        File::Path::make_path( $dir, { mode => 0750 } );
    }
    my $tmp = "$p.tmp.$$";
    open( my $fh, '>', $tmp ) or croak "cannot write the record $tmp: $!\n";
    chmod 0600, $tmp;
    print {$fh} JSON::PP->new->canonical->pretty->encode($state);
    close $fh or croak "cannot write the record $tmp: $!\n";
    rename $tmp, $p or croak "cannot write the record $p: $!\n";
    return;
}

sub clear_state {
    my ($self) = @_;
    my $p = $self->state_path;
    unlink $p if -f $p;
    return;
}

#--- the run ------------------------------------------------------------------------------------------------------------------------

# run(%o): from, to, restart, continue; the exit code. Prints one line per step.
sub run {
    my ( $self, %o ) = @_;
    my ( $from, $to ) = ( $o{from} // 1, $o{to} // scalar @STEPS );
    my $def = $self->{def};
    my $state;
    my @out;
    $self->{check_only} = $o{check_only} ? 1 : 0;
    $self->clear_state if $o{restart} && !$self->{dry_run} && !$self->{check_only};
    unless ( $o{restart} || $self->{check_only} ) {
        $state = $self->load_state;
        if ( $o{continue} && ( !$state || $state->{finished} ) ) {
            $self->say_line( 'no unfinished launch is recorded for the cluster ' . $def->{cluster}{name} . ' (' . $self->state_path . '): run the launch without --continue' );
            return $self->finish( [], $EXIT{refused}, 'refused', undef );
        }
        if ( $state && defined $state->{digest} && defined $def->{digest} && $state->{digest} ne $def->{digest} && !defined $o{from} ) {
            $self->say_line( 'the file has changed since the launch that is recorded (' . $self->state_path . "): --restart discards the record and starts again; --from-step N runs from a step on" );
            return $self->finish( [], $EXIT{refused}, 'refused', undef );
        }
    }
    $state ||= { version => 1, name => $def->{cluster}{name}, digest => $def->{digest}, steps => {}, started => $self->stamp };
    $state->{digest} = $def->{digest};
    my $failed;
    my $code = $EXIT{done};
    my $t_all = $self->{now}->();
    for my $s (@STEPS) {
        my ( $n, $name ) = @{$s};
        next if $n > $to;
        $self->{notes} = [];
        my %res = ( n => $n, name => $name );
        my $t0 = $self->{now}->();
        my $rec = $state->{steps}{$n};
        if ( $n < $from ) {
            %res = ( %res, status => 'skipped', detail => "before --from-step $from", seconds => 0 );
        }
        elsif ( $rec && ( $rec->{status} eq 'ok' || $rec->{status} eq 'skipped' ) && !$ALWAYS_RUN{$n} && !$o{restart} && !defined $o{from} ) {
            %res = ( %res, status => 'skipped', detail => "done earlier ($rec->{status}" . ( length( $rec->{detail} // q{} ) ? ": $rec->{detail}" : q{} ) . ')', seconds => 0, earlier => 1 );
        }
        else {
            my $method = 'step_' . $name;
            my $r = eval { $self->$method() };
            if ( !$r ) {
                my $e = $@;
                if ( ref $e eq 'HASH' && $e->{failure} ) {
                    %res = ( %res, status => 'failed', detail => $e->{detail}, verb => $e->{verb}, out => $e->{out}, refused => $e->{refused} );
                }
                else { %res = ( %res, status => 'failed', detail => "internal error: $e" ) }
            }
            else { %res = ( %res, %{$r} ) }
            $res{seconds} = $self->{now}->() - $t0;
        }
        $res{notes} = $self->{notes};
        push @out, \%res;
        $self->progress( \%res );
        unless ( $res{earlier} || $n < $from ) {
            $state->{steps}{$n} = { name => $name, status => $res{status}, detail => $res{detail}, at => $self->stamp, seconds => sprintf( '%.1f', $res{seconds} ) };
        }
        $state->{updated} = $self->stamp;
        if ( $res{status} eq 'failed' ) {
            $failed = \%res;
            $code = $res{refused} ? $EXIT{refused} : $EXIT{failed};
            last;
        }
        last if $self->{check_only};
    }
    $state->{finished} = ( !$failed && !$self->{check_only} && $to >= scalar(@STEPS) ) ? 1 : 0;
    $self->save_state($state);
    return $self->finish( \@out, $code, $failed ? 'failed' : 'done', $failed, $self->{now}->() - $t_all );
}

sub stamp { return strftime( '%Y-%m-%dT%H:%M:%SZ', gmtime ) }

sub progress {
    my ( $self, $r ) = @_;
    my $line = sprintf( 'step %d %s ... %s (%.1fs)', $r->{n}, $r->{name}, $r->{status}, $r->{seconds} // 0 );
    $line .= " $r->{detail}" if defined $r->{detail} && length $r->{detail};
    $self->say_line($line);
    for my $n ( @{ $r->{notes} // [] } ) {
        $self->say_line( "    $_" ) for split /\n/, $n;
    }
    if ( $r->{status} eq 'failed' ) {
        $self->say_line( '    verb: ' . cmdline( @{ $r->{verb} } ) ) if $r->{verb};
        if ( defined $r->{out} && length $r->{out} ) {
            $self->say_line('    output (the last lines):');
            $self->say_line("      $_") for split /\n/, tail( $r->{out}, 10 );
        }
    }
    return;
}

sub finish {
    my ( $self, $steps, $code, $result, $failed, $secs ) = @_;
    $self->{results} = $steps;
    if ( $self->{json} ) {
        my $fh = $self->{out};
        my @steps = map { { n => $_->{n}, name => $_->{name}, status => $_->{status}, seconds => $_->{seconds} + 0, detail => $_->{detail}, notes => $_->{notes}, ( $_->{verb} ? ( verb => $_->{verb}, output_tail => tail( $_->{out}, 10 ) ) : () ) } } @{$steps};
        print {$fh} JSON::PP->new->canonical->pretty->encode( { result => $result, exit => $code, failed_step => $failed ? $failed->{n} : undef, steps => \@steps } );
        return $code;
    }
    if ( $result eq 'failed' ) {
        $self->say_line( "launch stopped at step $failed->{n} $failed->{name}. Put it right and run the launch again: it resumes at step $failed->{n}." );
    }
    elsif ( $result eq 'done' ) {
        my $ok = scalar grep { $_->{status} eq 'ok' } @{$steps};
        my $sk = scalar grep { $_->{status} eq 'skipped' } @{$steps};
        $self->say_line( sprintf( 'launch %s: %d step(s) ok, %d skipped (%.1fs)', $self->{dry_run} ? 'dry run finished' : ( $self->{check_only} ? 'check finished' : 'finished' ), $ok, $sk, $secs // 0 ) );
    }
    return $code;
}

#--- saving the running cluster -----------------------------------------------------------------------------------------------------

# save(PATH): the running cluster's answers and machines as a definition file, mode 0600. A held machine's role is left empty,
# with a comment of the roles its audit allows.
sub save {
    my ( $self, $path ) = @_;
    croak "$path is a directory\n" if -d $path;
    my $s = $self->cluster_state;
    croak "this boot server has no cluster to save\n" unless defined $s->{name};
    my ( $d, $r ) = $self->json_verb( [ 'hps-cluster-config', 'show', '--json' ] );
    croak "the settings of the cluster could not be read (hps-cluster-config show)\n" unless ref $d eq 'HASH';
    my %run;
    for my $part (qw(keys derived other)) {
        for my $row ( ref $d->{$part} eq 'ARRAY' ? @{ $d->{$part} } : () ) { $run{ $row->{key} } = $row->{value} if defined $row->{value} && length $row->{value} }
    }
    my @o = ( '# The running cluster, written by hps-cluster-launch --save (docs/CLUSTER-LAUNCH.md).', '# Edit it, then: hps-cluster-launch FILE --check', q{}, '# the cluster', "name = $s->{name}" );
    push @o, "description = $run{DESCRIPTION}" if defined $run{DESCRIPTION} && $run{DESCRIPTION} ne $s->{name};
    push @o, "dns_domain = $run{network_dns_domain}" if defined $run{network_dns_domain};
    push @o, "interface = $run{network_dhcp_iface}" if defined $run{network_dhcp_iface};
    push @o, "service_address = $run{network_service_address}" if defined $run{network_service_address};
    push @o, "dhcp_range = $run{network_dhcp_range_start}-$run{network_dhcp_range_end}" if defined $run{network_dhcp_range_start} && defined $run{network_dhcp_range_end};
    if ( ( $run{network_storage_count} // 0 ) > 0 && defined $run{network_storage_subnet_base} ) {
        push @o, "storage_network = $run{network_storage_subnet_base}.0.0/" . ( $run{network_storage_subnet_cidr} // 24 ), "storage_count = $run{network_storage_count}";
    }
    elsif ( defined $run{network_storage_count} ) { push @o, 'storage_network = none' }
    push @o, "onboard_new_machines = $run{onboard_new_machines}" if defined $run{onboard_new_machines};
    push @o, "audit_max_concurrent = $run{audit_max_concurrent}" if defined $run{audit_max_concurrent};
    push @o, q{}, '# the machines', 'adopt = listed';
    my ( $states ) = $self->host_states;
    my ( $ign ) = $self->json_verb( [ 'hps-onboard', 'offered', '--ignored', '--json' ] );
    my $n = 0;
    my %role_of_type = ( TCH => 'tch', CNH => 'cnh', BLD => 'bld', BSL => 'sch-layer' );
    for my $k ( sort keys %{ $states || {} } ) {
        my $st = $states->{$k}{state} // q{};
        my $mac = mac_colon($k);
        if ( $st eq 'OFFERED' ) { push @o, q{}, "# $mac is offered (it waits to be adopted or ignored); add it as a host to have the launch take it"; next }
        if ( $st eq 'IGNORED' ) { $n++; push @o, q{}, "host.$n.mac = $mac", "host.$n.role = ignore"; next }
        my $sh = $self->show_host($mac);
        my $id = $sh ? identity($sh) : {};
        if ( $st eq 'HELD' ) {
            $n++;
            my ( $rd ) = $self->json_verb( [ 'hps-onboard', 'roles', $mac, '--json' ] );
            my @ok;
            if ( ref $rd eq 'HASH' && ref $rd->{roles} eq 'ARRAY' ) {
                my %word = reverse %ROLE_AUDIT;
                @ok = map { $word{ $_->{role} } } grep { ref $_ eq 'HASH' && $_->{available} && $_->{eligible} && $word{ $_->{role} // q{} } } @{ $rd->{roles} };
            }
            push @o, q{}, "host.$n.mac = $mac", '# a held machine: choose its role', '# eligible roles: ' . ( @ok ? join( ', ', @ok, 'ignore' ) : 'none known (no audit yet?)' ), "host.$n.role = ";
            next;
        }
        my @types = map { uc } split /,/, ( $id->{TYPE} // q{} );
        my ($role) = map { $role_of_type{$_} // () } @types;
        $n++;
        if ( !$role ) { push @o, q{}, "# $mac has the type " . ( $id->{TYPE} // 'unknown' ) . ', which has no role word in this file; it is left out'; $n--; next }
        push @o, q{}, "host.$n.mac = $mac", "host.$n.role = $role";
        push @o, "host.$n.name = $id->{HOSTNAME}" if length( $id->{HOSTNAME} // q{} );
    }
    my $tmp = "$path.tmp.$$";
    open( my $fh, '>', $tmp ) or croak "cannot write $tmp: $!\n";
    chmod 0600, $tmp;
    print {$fh} join( "\n", @o ), "\n";
    close $fh or croak "cannot write $tmp: $!\n";
    rename $tmp, $path or croak "cannot write $path: $!\n";
    return $n;
}

1;
