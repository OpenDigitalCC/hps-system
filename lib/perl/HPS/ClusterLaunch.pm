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
use Fcntl qw(O_WRONLY O_RDWR O_CREAT O_EXCL :flock);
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
our @LAUNCH_KEYS  = qw(adopt launch.wait_audit_seconds launch.wait_pair_seconds launch.wait_deploy_boot launch.wait_disk_boot launch.wait_vm launch.key_server launch.key_server_port
    launch.wait_services launch.move launch.operator_credential launch.boot_bridge launch.ips_image_archive launch.wait_warm launch.wait_takeover);
our @HOST_FIELDS  = qw(mac role profile os name boot_disk data_disk address vm_name vm_mac vm_memory vm_vcpus reserve pool);
our @STAGE2_FIELDS = qw(boot_disk data_disk address vm_name vm_mac vm_memory vm_vcpus reserve pool);
our %ROLE_TYPE    = ( tch => 'TCH', cnh => 'CNH', bld => 'BLD', 'sch-layer' => 'BSL' );    # the type word of each role
our %ROLE_AUDIT   = ( tch => 'tch', cnh => 'cnh', bld => 'bld', 'sch-layer' => 'bsl' );    # the role word of hps-onboard roles
our %ROLE_PROFILE = ( tch => 'STARTER', cnh => 'CONTAINER_HOST', bld => 'BUILDER' );     # the profile each role is assigned with
our @ROLES        = qw(tch sch-layer cnh bld ignore);
our @ASSIGN_ORDER = qw(tch cnh bld);                                                    # the roles stage 1 assigns, in the order of the file
our $DEFAULT_WAIT = 900;
our $PAIR_WINDOW_SECONDS = 600;    # the length step 11 opens a pairing window with: the longest hps-onboard pair-open allows ($PAIR_MAX of HPS::Onboard; the job runner and the dispatcher stop at 600 s). The limit of one window is not lengthened: step 11 opens another one.
our $DEFAULT_WAIT_VM = 2700;   # a storage host VM fetches its audit image and its starter on a nested test machine: over ten minutes
our $DEFAULT_WAIT_WARM = 3600;       # stage 3: a layer host receives the image, the code and the resources of the boot server
our $DEFAULT_WAIT_TAKEOVER = 600;    # stage 3: the layer hosts start the boot server after the stand-down
# The smallest storage VM that network-boots the audit image WITHOUT the firmware layer (a virtual machine is not given it).
# While the EFI stub loads the images the firmware holds the downloaded copy and the stub allocates a second one, so the boot
# needs twice the bytes of the bzImage and the initrd; $VM_BOOT_WORKING_MIB is added for the kernel, the unpacked audit root
# and its tools (a boot of the same image with the 862 MB layer added, which unpacks too, worked in 4,096 MiB). The sizes are
# the ones boot.json records, read from `hps-pins list --json` (audit_bytes of the latest pin). When they cannot be read the
# constant $VM_BOOT_FLOOR_MIB stands: 3,072 MiB, the audit image's two copies (about 1.8 to 2.2 GiB for an initrd of 0.9 to
# 1.1 GiB, the size the 3,584 MiB and 4,096 MiB boots of 17 December 2026 imply) with the same working allowance, rounded to
# the 512 MiB steps of the sizes. The floor is rounded up to those steps.
our $VM_BOOT_WORKING_MIB = 1024;
our $VM_BOOT_FLOOR_MIB   = 3072;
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
    'launch.wait_deploy_boot'   => sub { ( $_[0] =~ /\A[0-9]{1,5}\z/ && $_[0] >= 1 && $_[0] <= 86400 ) ? undef : 'a whole number of seconds from 1 to 86400' },
    'launch.wait_disk_boot'     => sub { ( $_[0] =~ /\A[0-9]{1,5}\z/ && $_[0] >= 1 && $_[0] <= 86400 ) ? undef : 'a whole number of seconds from 1 to 86400' },
    'launch.key_server' => sub {
        my @bad = grep { !m{\Ahttp://[A-Za-z0-9][A-Za-z0-9.-]*(?::[0-9]{1,5})?\z} } split ' ', $_[0];
        return @bad ? 'http://NAME or http://ADDRESS with an optional :PORT, separated by spaces (not ' . join( ' ', @bad ) . ')' : undef;
    },
    'launch.key_server_port' => sub { ( $_[0] =~ /\A[0-9]{4,5}\z/ && $_[0] >= 1024 && $_[0] <= 65535 ) ? undef : 'a port from 1024 to 65535' },
    'launch.wait_vm'            => sub { ( $_[0] =~ /\A[0-9]{1,5}\z/ && $_[0] >= 1 && $_[0] <= 86400 ) ? undef : 'a whole number of seconds from 1 to 86400' },
    'launch.wait_services'      => sub { ( $_[0] =~ /\A[0-9]{1,5}\z/ && $_[0] >= 1 && $_[0] <= 86400 ) ? undef : 'a whole number of seconds from 1 to 86400' },
    'launch.wait_warm'          => sub { ( $_[0] =~ /\A[0-9]{1,5}\z/ && $_[0] >= 1 && $_[0] <= 86400 ) ? undef : 'a whole number of seconds from 1 to 86400' },
    'launch.wait_takeover'      => sub { ( $_[0] =~ /\A[0-9]{1,5}\z/ && $_[0] >= 1 && $_[0] <= 86400 ) ? undef : 'a whole number of seconds from 1 to 86400' },
    'launch.move'               => sub { $_[0] =~ /\A(?:yes|no)\z/ ? undef : 'yes or no' },
    'launch.operator_credential' => sub { ( $_[0] =~ m{\A/[A-Za-z0-9_./-]{1,200}\z} && $_[0] !~ m{\.\.|/\z} ) ? undef : 'an absolute path of letters, digits and _ . / -, naming a file' },
    'launch.boot_bridge'        => sub { $_[0] =~ /\Abr-[A-Za-z0-9_.-]{1,11}\z/ ? undef : 'a bridge name br-NAME (at most 15 characters)' },
    'launch.ips_image_archive'  => sub { $_[0] =~ /\A[0-9a-fA-F]{6,64}\z/ ? undef : 'the hexadecimal id of a boot server image archive' },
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
    vm_name => sub { $_[0] =~ /\A[a-z0-9-]{1,17}\z/ ? undef : 'a VM name: 1 to 17 characters of a-z, 0-9 and -' },
    vm_mac => sub { $_[0] =~ /\A(?:[0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}\z|\A[0-9A-Fa-f]{12}\z/ ? undef : 'a MAC address: six pairs of hex digits joined by colons' },
    vm_memory => sub { ( $_[0] =~ /\A[0-9]{3,8}\z/ && $_[0] >= 512 ) ? undef : 'a whole number of MiB, 512 or more' },
    vm_vcpus => sub { ( $_[0] =~ /\A[0-9]{1,3}\z/ && $_[0] >= 1 ) ? undef : 'a whole number of CPUs, 1 or more' },
    reserve => sub { ( $_[0] =~ /\A[0-9]{3,8}\z/ && $_[0] >= 512 ) ? undef : 'a whole number of MiB, 512 or more' },
    pool => sub { ( $_[0] =~ /\A[a-z][a-z0-9_.-]*\z/ && length $_[0] <= 63 ) ? undef : 'a pool name: lower-case letters, digits and _ . -, starting with a letter' },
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
        if ( $seen{$k}++ && $k ne 'launch.key_server' ) { push @err, "$label line $n: $k is given twice"; next }
        if ( $k =~ /\Ahost\.([0-9]+)\.([a-z_]+)\z/ ) {
            my ( $hn, $f ) = ( $1 + 0, $2 );
            if ( !$HOST_RULE{$f} ) { push @err, "$label line $n: $k: '$f' is not a field of a host (fields: @HOST_FIELDS)"; next }
            if ( $hn < 1 )        { push @err, "$label line $n: $k: host numbers start at 1"; next }
            if ( !exists $host{$hn} ) { $host{$hn} = { n => $hn, line => $n, lines => {} }; push @order, $hn }
            $host{$hn}{lines}{$f} = $n;
            if ( !length $v ) { $host{$hn}{empty}{$f} = 1; next }
            if ( my $e = $HOST_RULE{$f}->($v) ) { push @err, "$label line $n: $k: $e, not '$v'"; next }
            $host{$hn}{$f} = ( $f eq 'mac' || $f eq 'vm_mac' ) ? mac_colon($v) : $v;
            next;
        }
        if ( $k =~ /\Ahost\./ ) { push @err, "$label line $n: $k: a host key is host.N.FIELD (fields: @HOST_FIELDS)"; next }
        if ( grep { $_ eq $k } @LAUNCH_KEYS ) {
            next unless length $v;
            if ( my $e = $CLUSTER_RULE{$k}->($v) ) { push @err, "$label line $n: $k: $e, not '$v'"; next }
            $launch{$k} = $k eq 'launch.key_server' && defined $launch{$k} ? "$launch{$k} $v" : $v;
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
    my ( @hosts, %mac_at, %addr_at, %vmmac_at );
    for my $hn (@order) {
        my $h = $host{$hn};
        my $at = "$label line $h->{line}";
        if ( defined $h->{address} ) {
            if ( defined $addr_at{ $h->{address} } ) { push @err, "$at: host.$hn.address $h->{address} is already host.$addr_at{$h->{address}}" }
            else                                     { $addr_at{ $h->{address} } = $hn }
        }
        if ( defined $h->{vm_mac} ) {
            if ( defined $vmmac_at{ $h->{vm_mac} } ) { push @err, "$at: host.$hn.vm_mac $h->{vm_mac} is already host.$vmmac_at{$h->{vm_mac}}" }
            else                                     { $vmmac_at{ $h->{vm_mac} } = $hn }
        }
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
        wait_deploy_boot => $launch{'launch.wait_deploy_boot'} // $DEFAULT_WAIT,
        wait_disk_boot   => $launch{'launch.wait_disk_boot'} // $DEFAULT_WAIT,
        wait_vm          => $launch{'launch.wait_vm'} // $DEFAULT_WAIT_VM,
        key_servers      => [ split ' ', $launch{'launch.key_server'} // q{} ],
        key_server_port  => $launch{'launch.key_server_port'} // 7500,
        wait_services    => $launch{'launch.wait_services'},
        move             => ( $launch{'launch.move'} // 'yes' ) eq 'yes' ? 1 : 0,
        operator_credential => $launch{'launch.operator_credential'},
        boot_bridge      => $launch{'launch.boot_bridge'} // 'br-prov',
        ips_image_archive => lc( $launch{'launch.ips_image_archive'} // q{} ) || undef,
        wait_warm        => $launch{'launch.wait_warm'} // $DEFAULT_WAIT_WARM,
        wait_takeover    => $launch{'launch.wait_takeover'} // $DEFAULT_WAIT_TAKEOVER,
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
    [ 10, 'layer' ],
    [ 11, 'deploy' ],
    [ 12, 'diskboot' ],
    [ 13, 'statevol' ],
    [ 14, 'hostvm' ],
    [ 15, 'storagevm' ],
    [ 16, 'pool' ],
    [ 17, 'operator' ],
    [ 18, 'warm' ],
    [ 19, 'cutover' ],
    [ 20, 'float' ],
    [ 21, 'report' ],
);
my %ALWAYS_RUN = ( 1 => 1, 21 => 1 );    # the reads: they run again at every launch, whatever the record says

# step_number(NUMBER|NAME): the number of a step, from its number or its name; undef when it is neither
sub step_number {
    my ($x) = @_;
    return unless defined $x && length $x;
    return $x + 0 if $x =~ /\A[0-9]+\z/ && $x >= 1 && $x <= scalar @STEPS;
    for my $s (@STEPS) { return $s->[0] if $s->[1] eq lc $x }
    return;
}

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
        wait_services => $o{wait_services} // $ENV{HPS_CLUSTER_LAUNCH_WAIT_SECONDS} // $o{def}{wait_services} // 180,
        wait_warm     => $o{wait_warm} // $ENV{HPS_CLUSTER_LAUNCH_WAIT_SECONDS} // $o{def}{wait_warm} // $DEFAULT_WAIT_WARM,
        wait_takeover => $o{wait_takeover} // $ENV{HPS_CLUSTER_LAUNCH_WAIT_SECONDS} // $o{def}{wait_takeover} // $DEFAULT_WAIT_TAKEOVER,
        wait_deploy_boot => $o{wait_deploy_boot} // $ENV{HPS_CLUSTER_LAUNCH_WAIT_SECONDS} // $o{def}{wait_deploy_boot} // $DEFAULT_WAIT,
        wait_disk_boot   => $o{wait_disk_boot} // $ENV{HPS_CLUSTER_LAUNCH_WAIT_SECONDS} // $o{def}{wait_disk_boot} // $DEFAULT_WAIT,
        wait_vm          => $o{wait_vm} // $ENV{HPS_CLUSTER_LAUNCH_WAIT_SECONDS} // $o{def}{wait_vm} // $DEFAULT_WAIT_VM,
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
    return ( $a[1] // q{} ) =~ /\A(?:adopt|ignore|assign|forget|add|deploy-boot|pair-open)\z/ ? 1 : 0 if $v eq 'hps-onboard';
    return grep( { $_ eq '--apply' } @a ) ? 1 : 0 if $v eq 'hps-bootstrap' && ( $a[1] // q{} ) =~ /\A(?:deploy|host-vm-add|host-vm-stop|host-vm-start|ips-net|ips-image|ips-float|ips-standdown)\z/;
    return is_write( op_inner(@a) ) if $v eq 'hps-op';
    return ( $a[1] // q{} ) eq 'set' ? 1 : 0 if $v eq 'hps-cluster-config';
    return ( $a[1] // q{} ) =~ /\A(?:issue|revoke)\z/ ? 1 : 0 if $v eq 'hps-operator';
    return 1 if $v eq 'hps-operator-api-apply';
    return ( $a[1] // q{} ) =~ /\A(?:freeze|push|thaw)\z/ ? 1 : 0 if $v eq 'hps-state';
    return ( $a[1] // q{} ) eq 'bundle-refresh' ? 1 : 0 if $v eq 'hps-node' && ( $a[1] // q{} ) eq 'bundle-refresh';
    return ( ( $a[1] // q{} ) eq 'key-server' && ( $a[3] // q{} ) eq 'setup' ) || ( ( $a[1] // q{} ) eq 'state-key' && ( $a[3] // q{} ) =~ /\A(?:servers|init)\z/ ) ? 1 : 0
        if $v eq 'hps-bootstrap' && ( $a[1] // q{} ) =~ /\A(?:key-server|state-key)\z/;
    return ( $a[2] // q{} ) eq 'create' && !grep( { $_ eq '--dry-run' } @a ) ? 1 : 0 if $v eq 'hps-storage';
    return ( $a[1] // q{} ) eq 'reset' ? 1 : 0 if $v eq 'hps-bmc';
    return ( ( $a[1] // q{} ) eq 'net-up' && !grep { $_ eq '--dry-run' } @a ) || ( $a[1] // q{} ) eq 'power-off' ? 1 : 0 if $v eq 'hps-node';
    return ( $a[1] // q{} ) =~ /\Afile-create\z/ ? 1 : 0 if $v eq 'hps-menu-newcluster';
    return 0;
}

# op_inner(hps-op ARGV): the tool and its arguments of a call through the operator API (the options of hps-op taken off)
sub op_inner {
    my @a = @_;
    shift @a;
    while (@a) {
        if ( $a[0] =~ /\A--(?:cred|timeout|ips|ca)\z/ ) { splice @a, 0, 2; next }
        if ( $a[0] =~ /\A--(?:json|input)\z/ )          { shift @a;          next }
        last;
    }
    return @a;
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

# run_to_file(ARGV, FILE): the standard output of a call that prints a secret goes straight into FILE (mode 0600, made by a rename of a
# file that was made with that mode), and is not held, printed, logged or recorded. { rc, out } where out is the call's standard error
# (a runner that gives the standard output as `out` and the error as `err` is written to the file here, and `out` is dropped).
sub run_to_file {
    my ( $self, $argv, $file ) = @_;
    croak 'run_to_file in a dry run: ' . join( q{ }, @{$argv} ) if $self->{dry_run};
    push @{ $self->{calls} }, [ @{$argv} ];
    my $dir = dirname($file);
    unless ( -d $dir ) {
        require File::Path;
        File::Path::make_path( $dir, { mode => 0700 } );
    }
    my $tmp = "$file.tmp.$$";
    unlink $tmp;
    sysopen( my $fh, $tmp, O_WRONLY | O_CREAT | O_EXCL, 0600 ) or return { rc => 126, out => "cannot write $file: $!\n" };
    close $fh;
    my $r = $self->{runner}->( $argv, stdout_file => $tmp );
    $r = { rc => 0, out => $r } unless ref $r eq 'HASH';
    $r->{rc} //= 0;
    my $err = $r->{wrote} ? ( $r->{out} // q{} ) : ( $r->{err} // q{} );
    if ( !$r->{wrote} && length( $r->{out} // q{} ) ) {
        if ( open( my $o, '>', $tmp ) ) { print {$o} $r->{out}; close $o }
    }
    delete $r->{out};
    if ( $r->{rc} == 0 && -s $tmp ) {
        chmod 0600, $tmp;
        rename $tmp, $file or do { unlink $tmp; return { rc => 126, out => "cannot write $file: $!\n" } };
    }
    else {
        unlink $tmp;
        $r->{rc} = 1 if $r->{rc} == 0;
        $err .= "the call printed nothing\n" unless length $err;
    }
    return { rc => $r->{rc}, out => $err };
}

sub default_runner {
    my ( $argv, %o ) = @_;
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
        if ( defined $o{stdout_file} ) { open( STDOUT, '>>', $o{stdout_file} ) or exit 127 }    # a secret: it goes to its file and nowhere else
        else                           { open( STDOUT, '>&', $w ) or exit 127 }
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
    return { rc => $timed_out ? 124 : $rc, out => $out, ( defined $o{stdout_file} ? ( wrote => 1 ) : () ) };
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

# stamp_epoch(VALUE): epoch seconds of an epoch number or of a stamp 'YYYY-MM-DD HH:MM:SS UTC' (the form of assigned_at), else undef
sub stamp_epoch {
    my ($v) = @_;
    return unless defined $v;
    return $v + 0 if $v =~ /\A[0-9]+(?:\.[0-9]+)?\z/;
    return unless $v =~ /\A(\d{4})-(\d\d)-(\d\d)[ T](\d\d):(\d\d):(\d\d)/;
    require Time::Local;
    my $t = eval { Time::Local::timegm( $6, $5, $4, $3, $2 - 1, $1 ) };
    return $t;
}

# age_text(SECONDS): '45 s', '12 min', '3 h'
sub age_text {
    my ($s) = @_;
    $s = 0 if $s < 0;
    return int($s) . ' s' if $s < 120;
    return int( $s / 60 ) . ' min' if $s < 7200;
    return int( $s / 3600 ) . ' h';
}

# boot_seen(SHOW): what the boot server last saw of a machine, for the person who has to act: the state, the last boot request (host key
# last_boot_at) against the assignment (assigned_at), and the pairing keys (pair_fetch_at, pair_window_at, pair_failed_at, pair_reboots).
# A machine that has not asked to boot since the assignment is one to reset; one that boots and asks is one whose pairing is refused.
sub boot_seen {
    my ( $self, $s ) = @_;
    return 'not in the registry' unless $s;
    my $id    = identity($s);
    my $now   = $self->{now}->();
    my $state = $s->{state} // $id->{STATE} // q{};
    my $lb    = stamp_epoch( $id->{last_boot_at} );
    my $as    = stamp_epoch( $id->{assigned_at} );
    my @w     = ( 'state ' . ( length $state ? $state : 'none' ) );
    if ( !defined $lb ) { push @w, 'no boot request recorded: it has not booted from this server since the assignment, reset it' }
    elsif ( defined $as && $lb < $as ) { push @w, 'last boot request ' . age_text( $now - $lb ) . ' ago, before the assignment: it has not booted since, reset it' }
    else { push @w, 'last boot request ' . age_text( $now - $lb ) . ' ago' }
    my $pw = stamp_epoch( $id->{pair_window_at} );
    if ( defined $id->{pair_failed_at} && length $id->{pair_failed_at} ) {
        push @w, 'pairing refused: the boot server gave up after ' . ( $id->{pair_reboots} // 0 ) . ' reboot(s) that missed the pairing window (pair_failed_at); reboot it by hand once the cause is fixed';
    }
    elsif ( defined $pw ) { push @w, 'pairing window started ' . age_text( $now - $pw ) . ' ago' }
    elsif ( defined $id->{pair_fetch_at} && length $id->{pair_fetch_at} ) { push @w, 'was handed its boot script and has not finished fetching the boot image, so no pairing window has started' }
    elsif ( defined $lb && ( !defined $as || $lb >= $as ) ) { push @w, 'no pairing window has started' }
    return join( '; ', @w );
}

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
    for my $h ( $self->hosts_of('sch-layer') ) {
        push @bad, [ "host.$h->{n}.address is required for the role sch-layer: the layer host needs its address on the cluster network (a storage-class machine is registered with it, and the address is reserved when the cluster is created)", undef, q{} ]
            unless defined $h->{address};
        # the storage VM must be big enough to boot the audit image: the size of the file, else half the layer host's memory
        my $mib = $h->{vm_memory};
        my $from;
        if ( !defined $mib ) {
            $from = $self->layer_memory_mib($h);
            if ( defined $from && $from =~ /\A[0-9]+\z/ ) { $mib = int( $from / 2 / 512 ) * 512; $mib = 1024 if $mib < 1024 }
            else { $from = undef }
        }
        if ( defined $mib ) {
            my $why = $self->vm_memory_problem( $h, $mib, $from );
            push @bad, [ $why, undef, q{} ] if $why;
        }
    }
    {
        my @lay = $self->layer_hosts;
        push @bad, [ 'one storage-class machine cannot have its state volume made: a host is never its own key server, and the layer hosts are each other\'s. Add a second sch-layer host, or name a key server that is not a layer host (launch.key_server = http://ADDRESS:PORT)', undef, q{} ]
            if @lay == 1 && !@{ $def->{key_servers} // [] };
        my $n = @lay ? scalar( () = $self->key_servers_for( $lay[0] ) ) : 0;
        push @bad, [ "a state volume takes at most 8 key servers: $n are named", undef, q{} ] if $n > 8;
    }
    my $state = $self->cluster_state;
    if ( !defined $state->{name} && $state->{known} ) {
        my @chk = ( 'hps-menu-newcluster', 'file-check', "--file=$def->{path}", $self->reserve_args );
        my $r = $self->run_verb( \@chk );
        push @bad, [ "the answers of New cluster are refused (exit $r->{rc})", \@chk, $r->{out} ] if $r->{rc} != 0;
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
    if ($stage2) {
        my $p = $self->stage3_plan;
        $self->note( $p->{skip}
            ? "stage 3 is skipped: $p->{skip}"
            : 'stage 3: the boot server moves to ' . join( ', ', map { $self->layer_name($_) } @{ $p->{hosts} } ) . " and answers on the service address $p->{address}" );
    }
    $self->fail_bad( \@bad ) if @bad;
    my $detail = scalar(@hosts) . " host(s): $stage1 for stage 1";
    $detail .= ", $stage2 for stage 2" if $stage2;
    return { status => 'ok', detail => $detail };
}

sub fail_bad {
    my ( $self, $bad ) = @_;
    my ( $first, @rest ) = @{$bad};
    $self->fail_step( join( '; ', map { $_->[0] } $first, @rest ), verb => $first->[1], out => $first->[2] );
}

# reserved_addresses(): the addresses of the storage-class machines, in the order of the file; the allocator must never give them away
sub reserved_addresses {
    my ($self) = @_;
    my %seen;
    return grep { !$seen{$_}++ } map { $_->{address} // () } $self->hosts_of('sch-layer');
}

# reserve_args(): the argument that has New cluster reserve those addresses (cluster-bootstrap.sh --reserve), or nothing
sub reserve_args {
    my ($self) = @_;
    my @r = $self->reserved_addresses;
    return @r ? ( '--reserve=' . join( ',', @r ) ) : ();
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
    my $run = $self->running_settings;
    return ( 'the running settings could not be read (hps-cluster-config show)' ) unless $run;
    my %run = %{$run};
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
    my @want = $self->reserved_addresses;
    if (@want) {
        my %have = map { $_ => 1 } split /[\s,]+/, $run{network_reserved} // q{};
        my @miss = grep { !$have{$_} } @want;
        push @diff, 'network_reserved: the addresses of the storage-class machines (' . join( ', ', @miss ) . ') are not reserved: the allocator can give one to another host' if @miss;
    }
    return @diff;
}

# running_settings(): { key => value } of hps-cluster-config show --json (keys, derived, other), or undef when it cannot be read
sub running_settings {
    my ($self) = @_;
    return $self->{ctx}{running} if $self->{ctx}{running};
    my ( $d, $r ) = $self->json_verb( [ 'hps-cluster-config', 'show', '--json' ] );
    return unless ref $d eq 'HASH';
    my %run;
    for my $part (qw(keys derived other)) {
        for my $row ( ref $d->{$part} eq 'ARRAY' ? @{ $d->{$part} } : () ) { $run{ $row->{key} } = $row->{value} if defined $row->{value} }
    }
    $self->{ctx}{running} = \%run;
    return \%run;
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
    my @reserve = $self->reserve_args;
    if ( $self->{dry_run} ) {
        my @chk = ( 'hps-menu-newcluster', 'file-check', "--file=$def->{path}", @reserve );
        my $r = $self->run_verb( \@chk );
        $self->fail_step( "the answers of New cluster are refused (exit $r->{rc})", verb => \@chk, out => $r->{out} ) if $r->{rc} != 0;
        $self->note('would run: ' . cmdline( 'hps-menu-newcluster', 'file-create', "--file=$def->{path}", '--no-start', @reserve ) );
        return { status => 'ok', detail => "would create the cluster $name" };
    }
    my @argv = ( 'hps-menu-newcluster', 'file-create', "--file=$def->{path}", '--no-start', @reserve );
    my $r = $self->run_verb( \@argv );
    $self->fail_step( "the cluster $name was not created (exit $r->{rc})", verb => \@argv, out => $r->{out} ) if $r->{rc} != 0;
    delete $self->{ctx}{cluster};
    delete $self->{ctx}{running};
    return { status => 'ok', detail => "created the cluster $name" . ( @reserve ? ', with the addresses of the storage-class machines reserved' : q{} ) };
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

# services_still_answer(): undef when the services answer (after a bounded wait, in a real run), else the failure { detail, verb, out }.
# Used when step 3 is skipped as done earlier, before any later step runs. A dry run looks once and says what it would wait for.
sub services_still_answer {
    my ($self) = @_;
    my @ready = ( 'hps-ips-check', '--boot-ready' );
    my $probe = sub { return $self->run_verb( \@ready ) };
    my $p = $probe->();
    return if $p->{rc} == 0;
    if ( $self->{dry_run} ) {
        $self->note("the record says the services were started and they do not answer now: the launch would wait up to $self->{wait_services} seconds for them (hps-ips-check --boot-ready)");
        return;
    }
    $self->note("the record says the services were started and they do not answer now (a restart of the container leaves a window): waiting up to $self->{wait_services} seconds");
    my $up = $self->wait_until( $self->{wait_services}, sub { my $q = $probe->(); return ( $q->{rc} == 0, tail( $q->{out}, 1 ) ) }, 'the services to answer' );
    return if $up;
    my $last = $probe->();
    return { detail => "the services were started earlier and do not answer after $self->{wait_services} seconds", verb => \@ready, out => $last->{out} };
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
    if ( $self->{dry_run} ) {
        # what this dry run says it would adopt is, for the later steps, a machine that step 4 brings to HELD (step 5 then audits it)
        my %adopting = map { mac_key( $_->{mac} ) => 1 } @adopt;
        if ($adopt_all) { $adopting{ mac_key( $_->{mac} ) } = 1 for grep { ( ( $states->{ mac_key( $_->{mac} ) } // {} )->{state} // q{} ) eq 'OFFERED' && $_->{role} ne 'ignore' } @listed }
        $self->{ctx}{would_adopt}{$_} = 4 for keys %adopting;
    }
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
    my $read = 0;    # the lists were read at the last look: only then is "nothing missing" an answer
    my %pending;     # key => state of each machine the wait is for
    my $check = sub {
        %pending = ();
        ( $held, $r ) = $self->held_rows;
        my ( $states, $r2 ) = $self->host_states;
        $read = $held && $states ? 1 : 0;
        unless ($read) {
            @missing = map { $_->{mac} } @need;
            return ( 0, 'the lists could not be read: ' . tail( ( $held ? $r2 : $r )->{out}, 1 ) );
        }
        @missing = ();
        for my $h (@need) {
            my $k = mac_key( $h->{mac} );
            my $st = $states->{$k} ? ( $states->{$k}{state} // q{} ) : q{};
            next if length $st && $st ne 'HELD' && $st ne 'OFFERED' && $st ne 'IGNORED';    # already has a role
            next if $held->{$k} && $held->{$k}{has_audit};
            push @missing, $h->{mac} . ( $st eq 'OFFERED' ? ' (still offered: adopt it)' : q{} );
            $pending{$k} = $st;
        }
        return ( !@missing, 'no audit yet: ' . join( ', ', @missing ) );
    };
    my $ok;
    if ( $self->{dry_run} ) {
        $check->();
        $ok = $read && !@missing;
        # a machine this dry run says it would wait for the audit of (and, when it is only offered, would adopt at step 4) is HELD and audited
        # once step 5 has run: the later steps that need that report it as "would be checked once step 5 has run"
        for my $k ( keys %pending ) {
            $self->{ctx}{would_audit}{$k} = 5 if $read && ( $pending{$k} ne 'OFFERED' || $self->{ctx}{would_adopt}{$k} );
        }
        if (@missing) {
            $self->note( 'would wait up to ' . $self->{wait_audit} . ' seconds for the audit of: ' . join( ', ', @missing ) );
            return { status => 'ok', detail => scalar(@need) . ' machine(s): would wait up to ' . $self->{wait_audit} . ' seconds for the audit of ' . scalar(@missing) };
        }
    }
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
    my ( %name, @waiting, @failed, %seen );
    my $check = sub {
        @waiting = ();
        @failed  = ();
        %seen    = ();
        for my $h (@hosts) {
            my $s = $self->show_host( $h->{mac} );
            my $id = $s ? identity($s) : {};
            my $init = $s ? ( $s->{init_ok} // $id->{init_ok} ) : undef;
            if ( defined $init && $init =~ /\Afalse\z/i ) { push @failed, $h->{mac}; next }
            if ( $s && paired_value( $id->{ctrl_exec_paired} ) && length( $id->{HOSTNAME} // q{} ) ) { $name{ $h->{mac} } = $id->{HOSTNAME}; next }
            my $w = $h->{mac} . ( $s && length( $id->{HOSTNAME} // q{} ) ? " ($id->{HOSTNAME})" : q{} );
            push @waiting, $w;
            $seen{$w} = $self->boot_seen($s);
        }
        return ( !@waiting && !@failed, 'not paired: ' . join( '; ', map { "$_: $seen{$_}" } @waiting ) );
    };
    my $ok;
    if ( $self->{dry_run} ) { $check->(); $ok = !@waiting && !@failed; $self->note( 'would wait up to ' . $self->{wait_pair} . ' seconds for pairing of: ' . join( ', ', @waiting ) ) if @waiting }
    else {
        $ok = $self->wait_until( $self->{wait_pair}, sub { my @r = $check->(); return ( @failed ? 1 : $r[0], $r[1] ) }, 'pairing' );
    }
    $self->fail_step( 'the first boot of these machines reported a failure (init_ok false): ' . join( ', ', @failed ) . '. Read their console or hps-onboard show' ) if @failed;
    $self->fail_step( 'after ' . $self->{wait_pair} . ' seconds these machines are not paired and named: ' . join( ', ', @waiting )
            . '. What this boot server last saw of each: ' . join( '; ', map { "$_: $seen{$_}" } @waiting )
            . '. Check that each has power and boots from this server' ) unless $ok || $self->{dry_run};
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

#--- stage 2: layer host, storage host VM, pool -----------------------------------------------------------------------------------------

sub layer_hosts { my ($self) = @_; return $self->hosts_of('sch-layer') }

# layer_index(HOST): 1 for the first storage-class machine of the file, 2 for the second, and so on
sub layer_index {
    my ( $self, $h ) = @_;
    my $i = 0;
    for my $x ( $self->layer_hosts ) { $i++; return $i if $x == $h }
    return $i;
}

# the names the file does not give: bsl-001 for the layer host, sch-1 for its storage host VM, the cluster name for the pool
sub layer_name { my ( $self, $h ) = @_; return $h->{name} // sprintf( 'bsl-%03d', $self->layer_index($h) ) }
sub vm_name_of { my ( $self, $h ) = @_; return $h->{vm_name} // 'sch-' . $self->layer_index($h) }
sub pool_of    { my ( $self, $h ) = @_; return $h->{pool} // $self->{def}{cluster}{name} }

# vm_mac_of(HOST): vm_mac of the file, else 52:54:00 and three bytes of the SHA-256 of the layer host's MAC: the same at every run
sub vm_mac_of {
    my ( $self, $h ) = @_;
    return $h->{vm_mac} if defined $h->{vm_mac};
    my $hex = Digest::SHA::sha256_hex( 'hps-cluster-launch:vm-mac:' . mac_key( $h->{mac} ) );
    my @b = unpack( '(A2)*', substr( $hex, 0, 6 ) );
    my $m = join ':', '52', '54', '00', @b;
    $m = join ':', '52', '54', '00', @b[ 0, 1 ], sprintf( '%02x', hex( $b[2] ) ^ 1 ) if $m eq mac_colon( $h->{mac} );
    return $m;
}

sub host_types { my ($id) = @_; return map { uc } grep { length } split /,/, $id->{TYPE} // q{} }

# is_layer(HOST): true when the registry holds the machine as a layer host (TYPE BSL, no longer HELD)
sub is_layer {
    my ( $self, $h ) = @_;
    my $s = $self->show_host( $h->{mac} ) or return 0;
    my $id = identity($s);
    my $state = $s->{state} // $id->{STATE} // q{};
    return ( $state ne 'HELD' && $state ne 'OFFERED' && grep { $_ eq 'BSL' } host_types($id) ) ? 1 : 0;
}

# audit_plan(HOST): the facts of the audit that stage 2 needs { memory_mib, cpus, disks => [ { name, by_id, size_bytes } ] }. They are read
# from the audit while the machine is HELD and kept in the record, because `hps-onboard forget` takes the audit away.
sub audit_plan {
    my ( $self, $h ) = @_;
    my $k = mac_key( $h->{mac} );
    return $self->{ctx}{plan}{$k} if $self->{ctx}{plan}{$k};
    my $st = $self->{state};
    if ( $st && ref $st->{stage2} eq 'HASH' && ref $st->{stage2}{$k} eq 'HASH' && ref $st->{stage2}{$k}{disks} eq 'ARRAY' ) {
        return $self->{ctx}{plan}{$k} = $st->{stage2}{$k};
    }
    my ( $d, $r ) = $self->json_verb( [ 'hps-onboard', 'roles', $h->{mac}, '--json' ] );
    return unless ref $d eq 'HASH' && ref $d->{facts} eq 'HASH';
    my $f = $d->{facts};
    my %plan = (
        memory_mib => $f->{memory_mib},
        cpus       => ref $f->{cpu} eq 'HASH' ? $f->{cpu}{logical} : undef,
        disks      => [ map { { name => $_->{name}, by_id => $_->{by_id}, size_bytes => $_->{size_bytes} } } grep { ref $_ eq 'HASH' && $_->{data_candidate} } @{ ref $f->{disks} eq 'ARRAY' ? $f->{disks} : [] } ],
    );
    $self->{ctx}{plan}{$k} = \%plan;
    if ( $st && !$self->{dry_run} ) {
        $st->{stage2} ||= {};
        $st->{stage2}{$k} = { %{ $st->{stage2}{$k} // {} }, %plan };
        $self->save_state($st);
    }
    return \%plan;
}

# mark_forgotten(HOST): the record says the machine was forgotten, so that a launch that stopped before `add` goes on with `add`
sub mark_forgotten {
    my ( $self, $h ) = @_;
    my $st = $self->{state} or return;
    $st->{stage2} ||= {};
    $st->{stage2}{ mac_key( $h->{mac} ) }{forgotten} = 1;
    $self->save_state($st);
    return;
}

sub was_forgotten {
    my ( $self, $h ) = @_;
    my $st = $self->{state} or return 0;
    return ( ref $st->{stage2} eq 'HASH' && ref $st->{stage2}{ mac_key( $h->{mac} ) } eq 'HASH' && $st->{stage2}{ mac_key( $h->{mac} ) }{forgotten} ) ? 1 : 0;
}

# resolve_disks(HOST, PLAN): ( boot by-id name, [ data by-id names ] ). The names of the file win. largest and other are the words of the
# file; with none the boot disk is the largest disk and the data disks are the rest. A disk whose by-id name is not known is never guessed.
sub resolve_disks {
    my ( $self, $h, $plan ) = @_;
    my $who = "host.$h->{n} ($h->{mac})";
    my ( $bd, $dd ) = ( $h->{boot_disk} // 'largest', $h->{data_disk} // 'other' );
    my $word = sub { $_[0] eq 'largest' || $_[0] eq 'other' };
    my @disks = sort { ( $b->{size_bytes} // 0 ) <=> ( $a->{size_bytes} // 0 ) || ( $a->{by_id} // $a->{name} // q{} ) cmp( $b->{by_id} // $b->{name} // q{} ) }
        @{ $plan && ref $plan->{disks} eq 'ARRAY' ? $plan->{disks} : [] };
    my ( $boot, @data );
    $boot = $bd unless $word->($bd);
    @data = ($dd) unless $word->($dd);
    my %explicit = map { $_ => 1 } grep { defined } ( $boot, @data );
    my @avail = grep { !defined $_->{by_id} || !$explicit{ $_->{by_id} } } @disks;
    if ( $word->($bd) || $word->($dd) ) {
        $self->fail_step("$who: boot_disk and data_disk are both '$bd': name at least one of them by its by-id name") if $bd eq $dd;
        $self->fail_step("$who: the audit holds no disk list, and it is not recorded: name boot_disk and data_disk by their by-id names (virtio-SERIAL, ata-...)") unless @disks;
        my @nameless = grep { !defined $_->{by_id} } @avail;
        $self->fail_step( "$who: the by-id name of the disk " . join( ', ', map { $_->{name} // '?' } @nameless )
                . ' cannot be derived (a disk with no serial has none): name boot_disk and data_disk by their by-id names in the file' ) if @nameless;
    }
    if ( $bd eq 'largest' ) { my $d = shift @avail or $self->fail_step("$who: no disk is left for the boot disk"); $boot = $d->{by_id} }
    if ( $dd eq 'largest' ) { my $d = shift @avail or $self->fail_step("$who: no disk is left for the data disk"); @data = ( $d->{by_id} ) }
    if ( $dd eq 'other' ) {
        @data = map { $_->{by_id} } @avail;
        @avail = ();
        $self->fail_step("$who: no disk is left for the data disk: the machine needs a boot disk and at least one data disk") unless @data;
    }
    if ( $bd eq 'other' ) {
        $self->fail_step( "$who: boot_disk = other matches " . scalar(@avail) . ' disks: name the boot disk by its by-id name' ) unless @avail == 1;
        $boot = $avail[0]{by_id};
    }
    $self->fail_step("$who: the boot disk $boot is also a data disk") if grep { $_ eq $boot } @data;
    my %seen;
    my @twice = grep { $seen{$_}++ } @data;
    $self->fail_step( "$who: a disk is named twice: " . join( ', ', @twice ) ) if @twice;
    $self->fail_step( "$who: a pool is made of 1 to 4 whole disks and " . scalar(@data) . ' data disks are chosen: name the data disk in the file' ) if @data > 4;
    return ( $boot, \@data );
}

# vm_boot_floor(): ( MIB, HOW ): the smallest storage VM that boots the audit image (see $VM_BOOT_WORKING_MIB). HOW says where the number
# comes from, for the message. Read once per launch.
sub vm_boot_floor {
    my ($self) = @_;
    return @{ $self->{ctx}{vm_floor} } if $self->{ctx}{vm_floor};
    my @f = ( $VM_BOOT_FLOOR_MIB, "the fixed floor; the sizes of the audit image could not be read from hps-pins" );
    my ( $d, $r ) = $self->json_verb( [ 'hps-pins', 'list', '--json' ] );
    if ( ref $d eq 'ARRAY' ) {
        my ($row) = ( ( grep { ref $_ eq 'HASH' && $_->{latest} } @{$d} ), ( grep { ref $_ eq 'HASH' } @{$d} ) );
        my $bytes = ref $row eq 'HASH' ? $row->{audit_bytes} : undef;
        if ( defined $bytes && !ref $bytes && $bytes =~ /\A[0-9]+\z/ && $bytes > 0 ) {
            my $images = $bytes / 1048576;
            my $mib = int( ( 2 * $images + $VM_BOOT_WORKING_MIB ) / 512 + 0.999999 ) * 512;
            @f = ( $mib, sprintf( 'the audit image of pin %s is %d MiB, held twice while it loads, and %d MiB for the kernel and the unpacked image', $row->{pin} // '?', $images + 0.5, $VM_BOOT_WORKING_MIB ) );
        }
    }
    $self->{ctx}{vm_floor} = \@f;
    return @f;
}

# vm_memory_problem(HOST, MIB, DEFAULT_FROM): the text of the refusal when a storage VM of MIB cannot boot the audit image, else undef.
# DEFAULT_FROM is the memory of the layer host the size was derived from (undef when the file gave it).
sub vm_memory_problem {
    my ( $self, $h, $mib, $from ) = @_;
    my ( $floor, $how ) = $self->vm_boot_floor;
    return if $mib >= $floor;
    my $who = "host.$h->{n} ($h->{mac})";
    return defined $from
        ? "$who: its storage VM would get $mib MiB (half of the $from MiB of the layer host) and the audit image cannot boot in less than $floor MiB ($how). Give host.$h->{n}.vm_memory = $floor or more, or use a layer host with more memory"
        : "$who: host.$h->{n}.vm_memory = $mib is too small for the storage VM: the audit image cannot boot in less than $floor MiB ($how). Give host.$h->{n}.vm_memory = $floor or more, or use a layer host with more memory";
}

# layer_memory_mib(HOST): the memory of the layer host from its audit, read without keeping anything, or undef
sub layer_memory_mib {
    my ( $self, $h ) = @_;
    my $k  = mac_key( $h->{mac} );
    my $st = $self->{state};
    return $self->{ctx}{plan}{$k}{memory_mib} if $self->{ctx}{plan}{$k};
    return $st->{stage2}{$k}{memory_mib} if $st && ref $st->{stage2} eq 'HASH' && ref $st->{stage2}{$k} eq 'HASH';
    my ($d) = $self->json_verb( [ 'hps-onboard', 'roles', $h->{mac}, '--json' ] );
    return unless ref $d eq 'HASH' && ref $d->{facts} eq 'HASH';
    return $d->{facts}{memory_mib};
}

# vm_spec(HOST): everything the layer host, the host VM and the pool need, with the defaults of the file's keys. Fails the step with a
# clear message when something cannot be derived.
sub vm_spec {
    my ( $self, $h ) = @_;
    my $k = mac_key( $h->{mac} );
    return $self->{ctx}{spec}{$k} if $self->{ctx}{spec}{$k};
    my $who  = "host.$h->{n} ($h->{mac})";
    my $plan = $self->audit_plan($h);
    my ( $boot, $data ) = $self->resolve_disks( $h, $plan );
    my ( $mem, $cpus ) = $plan ? ( $plan->{memory_mib}, $plan->{cpus} ) : ();
    my $vm_mem = $h->{vm_memory};
    my $derived_from;
    if ( !defined $vm_mem ) {
        $self->fail_step("$who: the audit holds no memory size: give host.$h->{n}.vm_memory") unless defined $mem;
        $vm_mem = int( $mem / 2 / 512 ) * 512;
        $vm_mem = 1024 if $vm_mem < 1024;
        $derived_from = $mem;
    }
    if ( my $why = $self->vm_memory_problem( $h, $vm_mem, $derived_from ) ) { $self->fail_step($why) }
    my $vm_cpus = $h->{vm_vcpus};
    if ( !defined $vm_cpus ) {
        $self->fail_step("$who: the audit holds no CPU count: give host.$h->{n}.vm_vcpus") unless defined $cpus;
        $vm_cpus = int( $cpus / 2 );
        $vm_cpus = 1 if $vm_cpus < 1;
    }
    my $reserve = $h->{reserve};
    if ( !defined $reserve ) {
        $self->fail_step("$who: the audit holds no memory size: give host.$h->{n}.reserve") unless defined $mem;
        $reserve = $mem - $vm_mem - 1024;
        $reserve = 1024 if $reserve < 1024;
    }
    my $addr = $h->{address};
    $self->fail_step("$who: host.$h->{n}.address is required for the role sch-layer") unless defined $addr;
    return $self->{ctx}{spec}{$k} = {
        name => $self->layer_name($h), mac => $h->{mac}, address => $addr, boot => $boot, data => $data,
        vm_name => $self->vm_name_of($h), vm_mac => $self->vm_mac_of($h), memory => $vm_mem, vcpus => $vm_cpus, reserve => $reserve,
        pool => $self->pool_of($h),
    };
}

# try_spec(HOST): vm_spec; in a dry run a fault is a note (the audit may not be there yet) and the answer is undef
sub try_spec {
    my ( $self, $h ) = @_;
    my $s = eval { $self->vm_spec($h) };
    return $s if $s;
    my $e = $@;
    die $e unless $self->{dry_run} && ref $e eq 'HASH' && $e->{failure};
    $self->note( "dry run: $e->{detail}" );
    return;
}

# host_prefix(): the prefix length of the cluster network (the key network_cidr, else the file's network), or undef
sub host_prefix {
    my ($self) = @_;
    my $run = $self->running_settings;
    my $c = $run ? $run->{network_cidr} : undef;
    return $1 if defined $c && $c =~ m{/([0-9]{1,2})\z};
    my $n = $self->{def}{cluster}{network};
    return $1 if defined $n && $n =~ m{/([0-9]{1,2})\z};
    return;
}

sub disk_show { my ( $self, $name ) = @_; return $self->run_verb( [ 'hps-bootstrap', 'disk-show', $name ] ) }
sub running_slot { my ($r) = @_; return ( $r->{rc} == 0 && $r->{out} =~ /^running: slot[0-9]/m ) ? 1 : 0 }

# the person's instruction (printed at once, not at the end of the step) and, in a json run, also a note
sub tell {
    my ( $self, $text ) = @_;
    $self->say_line("    $text");
    $self->note($text) if $self->{json};
    return;
}

# forget_and_add(HOST, NAME, \@FORGET, \@ADD, FORGET_FIRST): forget the machine (when it is in the registry), then add it. A machine that sits at
# iPXE asks the boot server every 30 s, and a request that arrives between the forget and the add registers it again (the add says "already
# in the registry"). When that entry has no TYPE, the machine is forgotten and added again, at most $FORGET_ADD_TRIES times in all, with a
# pause of $FORGET_ADD_PAUSE seconds on the sequencer's clock. An entry that has a TYPE, or is another MAC of another host, is not touched.
our $FORGET_ADD_TRIES = 3;
our $FORGET_ADD_PAUSE = 2;

sub forget_and_add {
    my ( $self, $h, $name, $forget, $add, $forget_first ) = @_;
    my ( $r, $exhausted );
    for my $try ( 1 .. $FORGET_ADD_TRIES ) {
        if ( $forget_first || $try > 1 ) {
            my $f = $self->run_verb($forget);
            $self->fail_step( "$h->{mac} was not forgotten (exit $f->{rc})", verb => $forget, out => $f->{out}, refused => $f->{rc} == 3 ) if $f->{rc} != 0;
        }
        $r = $self->run_verb($add);
        return if $r->{rc} == 0;
        last unless $r->{out} =~ /already in the registry(?! \(as another MAC)/;
        my $s = $self->show_host( $h->{mac} );
        last if $s && length( identity($s)->{TYPE} // q{} );
        if ( $try < $FORGET_ADD_TRIES ) {
            $self->note("$h->{mac}: a boot request of the machine registered it again between the forget and the add (try $try of $FORGET_ADD_TRIES); forgetting it again");
            $self->{sleep}->($FORGET_ADD_PAUSE);
        }
        else { $exhausted = 1 }
    }
    $self->fail_step(
        $exhausted
        ? "$h->{mac} was not added as $name (exit $r->{rc}): after each of $FORGET_ADD_TRIES forgets a boot request of the machine registered it again, so it is in the registry with no state and no type. Run the launch again, it goes on with forget and add"
        : "$h->{mac} was not added as $name (exit $r->{rc}); it is out of the registry now: put the cause right and run the launch again, it goes on with add",
        verb => $add, out => $r->{out}, refused => $r->{rc} == 3
    );
    return;
}

# step 10: each storage-class machine becomes a layer host (TYPE BSL, state UNMANAGED, with its address)
sub step_layer {
    my ($self) = @_;
    my @hosts = $self->layer_hosts;
    return { status => 'skipped', detail => 'no storage-class machine in the file' } unless @hosts;
    my ( @done, @kept );
    for my $h (@hosts) {
        my $name = $self->layer_name($h);
        $self->fail_step("host.$h->{n}.address is required for the role sch-layer") unless defined $h->{address};
        my $s = $self->show_host( $h->{mac} );
        if ( !$s ) {
            if ( $self->was_forgotten($h) ) { $self->note("$h->{mac}: forgotten by an earlier run; it is added again") }
            elsif ( $self->{dry_run} ) { $self->note("$h->{mac}: not in the registry yet (stage 1 adopts and audits it first); $name would be added with $h->{address}"); next }
            else { $self->fail_step("$h->{mac} is not in the registry: stage 1 adopts and audits the machine first (run the launch from step 4)") }
        }
        my $id = $s ? identity($s) : {};
        my $state = $s ? ( $s->{state} // $id->{STATE} // q{} ) : q{};
        if ( $s && $state ne 'HELD' && $state ne 'OFFERED' && length( $id->{TYPE} // q{} ) ) {
            $self->fail_step("$h->{mac} is assigned the role $id->{TYPE} and the file says sch-layer (BSL): a launch does not change a role (retype or forget the host first)")
                unless grep { $_ eq 'BSL' } host_types($id);
            $self->note("$h->{mac}: is $id->{HOSTNAME}, the file names it $name") if length( $id->{HOSTNAME} // q{} ) && $id->{HOSTNAME} ne $name;
            push @kept, $h->{mac};
            next;
        }
        # an entry with no state and no type, in a launch that forgot the machine: a boot request of the machine registered it again
        # while the forget ran (the machine at iPXE asks every 30 s). It is the same machine, forgotten again below.
        # The boot request path registers such a machine as new, so the entry may also be OFFERED (or HELD with no audit yet).
        my $bare = ( $s && ( !length($state) || $state eq 'OFFERED' ) && !length( $id->{TYPE} // q{} ) && $self->was_forgotten($h) ) ? 1 : 0;
        $self->note( "$h->{mac}: " . ( length($state) ? "$state again, registered as new by a boot request after this launch forgot it" : 'an entry with no state and no type, left by a boot request while it was forgotten' ) . '; it is forgotten and added again' ) if $bare;
        if ( $s && $state ne 'HELD' && !$bare && $self->{dry_run} && ( my $n = $self->{ctx}{would_audit}{ mac_key( $h->{mac} ) } ) ) {
            # this dry run said it would adopt and audit the machine: the check is made in the real launch, once that step has run
            $self->note("$h->{mac}: is " . ( length($state) ? $state : 'in the registry with no state' ) . "; a storage-class machine must be adopted and audited (HELD) first, which step $n would do: would be checked once step $n has run");
            $state = 'HELD';
        }
        if ( $s && $state ne 'HELD' && !$bare ) {
            $self->fail_step( "$h->{mac} is " . ( length($state) ? $state : 'in the registry with no state' ) . ': a storage-class machine must be adopted and audited (HELD) first' );
        }
        my $spec = $self->try_spec($h);
        $self->mark_forgotten($h) if !$self->{dry_run} && $s;
        my @forget = ( 'hps-onboard', 'forget', $h->{mac} );
        my @add    = ( 'hps-onboard', 'add', $h->{mac}, '--type', 'BSL', '--hostname', $name, '--ip', $h->{address} );
        if ( $self->{dry_run} ) {
            $self->note( 'would run: ' . cmdline(@forget) ) if $s;
            $self->note( 'would run: ' . cmdline(@add) );
            push @done, "$name $h->{address}";
            next;
        }
        $self->forget_and_add( $h, $name, \@forget, \@add, $s ? 1 : 0 );
        push @done, "$name $h->{address}";
    }
    return { status => ( @done ? 'ok' : 'skipped' ), detail => join( '; ', ( @done ? 'added ' . join( ', ', @done ) : () ), ( @kept ? scalar(@kept) . ' already a layer host' : () ) ) };
}

# reopen_after(): the seconds after which step 11 opens the pairing window again: before the last one ends, with room for two polls
sub reopen_after {
    my ($self) = @_;
    my $room = 2 * ( $self->{poll} // 10 );
    $room = 60 if $room < 60;
    my $s = $PAIR_WINDOW_SECONDS - $room;
    return $s < 30 ? 30 : $s;
}

# step 11: the deploy image boots from the network, pairs, and lays out the disks (hps-bootstrap deploy)
sub step_deploy {
    my ($self) = @_;
    my @hosts = $self->layer_hosts;
    return { status => 'skipped', detail => 'no storage-class machine in the file' } unless @hosts;
    my ( @done, @kept );
    for my $h (@hosts) {
        my $name = $self->layer_name($h);
        if ( !$self->is_layer($h) ) {
            if ( $self->{dry_run} ) { $self->note("$name: not registered as a layer host yet; deploy-boot, pair-open, the wait for the deploy image and the deploy would follow"); push @done, $name; next }
            $self->fail_step("$h->{mac} is not registered as a layer host (TYPE BSL): run step layer first");
        }
        if ( running_slot( $self->disk_show($name) ) ) { push @kept, $name; next }
        my $spec = $self->try_spec($h) or next;
        my $prefix = $self->host_prefix;
        if ( !defined $prefix ) {
            $self->fail_step('the prefix of the cluster network is not known (hps-cluster-config network_cidr, or the key network in the file)') unless $self->{dry_run};
            $self->note('dry run: the prefix of the cluster network is not known; the address would be given with it');
        }
        my @deploy = (
            'hps-bootstrap', 'deploy', '--host', $name, '--boot-disk', $spec->{boot}, ( map { ( '--data-disk', $_ ) } @{ $spec->{data} } ),
            '--host-address', "$spec->{address}/" . ( $prefix // 'PREFIX' ), '--boot-nic-mac', mac_colon( $h->{mac} ), '--first-deployment',
        );
        my $was_paired = 0;
        my $ready = sub {
            my $s = $self->show_host($name);
            my $paired = $s && paired_value( identity($s)->{ctrl_exec_paired} );
            $was_paired = $paired ? 1 : 0;
            my $d = $self->disk_show($name);
            return ( ( $paired && $d->{rc} == 0 ) ? 1 : 0, ( $paired ? 'paired' : 'not paired' ) . ', disk-show ' . ( $d->{rc} == 0 ? 'answers' : 'does not answer yet' ) );
        };
        my @boot = ( 'hps-onboard', 'deploy-boot', $name );
        my @open = ( 'hps-onboard', 'pair-open', $name, '--seconds', $PAIR_WINDOW_SECONDS );
        if ( $self->{dry_run} ) {
            if ( $ready->() ) {
                my $r = $self->run_verb( \@deploy );
                $self->fail_step( "the dry run of the deploy of $name failed (exit $r->{rc})", verb => \@deploy, out => $r->{out}, refused => $r->{rc} == 3 ) if $r->{rc} != 0;
                $self->note( 'would run: ' . cmdline( @deploy, '--apply' ) );
            }
            else {
                $self->note( 'would run: ' . cmdline( @{$_} ) ) for \@boot, \@open;
                $self->note( "would wait up to $self->{wait_deploy_boot} seconds for $name to boot the deploy image and pair (opening the pairing window again every " . $self->reopen_after . " seconds while it has not paired), then run: " . cmdline( @deploy, '--apply' ) );
            }
            push @done, $name;
            next;
        }
        if ( !( $ready->() )[0] ) {
            for my $argv ( \@boot, \@open ) {
                my $r = $self->run_verb($argv);
                $self->fail_step( "$name: $argv->[1] failed (exit $r->{rc})", verb => $argv, out => $r->{out}, refused => $r->{rc} == 3 ) if $r->{rc} != 0;
            }
            # A single window lasts at most $PAIR_WINDOW_SECONDS (a limit of hps-onboard pair-open that stays); a slow machine boots the
            # deploy image after it, and the pairing of the image is refused (no_window). While the host has not paired, another window
            # is opened before the last one ends, until it pairs or the wait ends.
            my $opened_at = $self->{now}->();
            my $opens     = 1;
            my $ok = $self->wait_until( $self->{wait_deploy_boot}, sub {
                my @r = $ready->();
                return @r if $r[0] || $was_paired;
                my $t = $self->{now}->();
                if ( $t - $opened_at >= $self->reopen_after ) {
                    $opened_at = $t;
                    $opens++;
                    my $x = $self->run_verb( \@open );
                    $self->say_line( $x->{rc} == 0
                        ? "    opened the pairing window of $name again ($PAIR_WINDOW_SECONDS seconds, open number $opens): it has not paired yet"
                        : "    the pairing window of $name could not be opened again (exit $x->{rc}): " . tail( $x->{out}, 1 ) );
                }
                return @r;
            }, "$name to boot the deploy image and pair" );
            $self->fail_step( "after $self->{wait_deploy_boot} seconds $name has not booted the deploy image and paired. Open the window again (hps-onboard pair-open $name) and reset the machine, then run the launch again" ) unless $ok;
        }
        my @apply = ( @deploy, '--apply' );
        my $r = $self->run_verb( \@apply );
        $self->fail_step( "the deploy of $name failed (exit $r->{rc})", verb => \@apply, out => $r->{out}, refused => $r->{rc} == 3 ) if $r->{rc} != 0;
        $self->fail_step( "the deploy of $name did not say 'DEPLOY done: restart this host from its disk'", verb => \@apply, out => $r->{out} )
            unless $r->{out} =~ /^DEPLOY done: restart this host from its disk/m;
        push @done, $name;
    }
    return { status => ( @done ? 'ok' : 'skipped' ), detail => join( '; ', ( @done ? 'deployed ' . join( ', ', @done ) : () ), ( @kept ? join( ', ', @kept ) . ' already run from disk' : () ) ) };
}

# step 12: the layer host restarts from its disk and shows a running slot
sub step_diskboot {
    my ($self) = @_;
    my @hosts = $self->layer_hosts;
    return { status => 'skipped', detail => 'no storage-class machine in the file' } unless @hosts;
    my ( @done, @kept );
    for my $h (@hosts) {
        my $name = $self->layer_name($h);
        if ( !$self->is_layer($h) ) {
            if ( $self->{dry_run} ) { $self->note("$name: not registered as a layer host yet; it would be restarted from its disk after the deploy"); push @done, $name; next }
            $self->fail_step("$h->{mac} is not registered as a layer host (TYPE BSL): run step layer first");
        }
        if ( running_slot( $self->disk_show($name) ) ) { push @kept, $name; next }
        my @off     = ( 'hps-onboard', 'deploy-boot', $name, '--off' );
        my @restart = ( 'hps-node', 'power-off', $name, '--restart' );
        my $bmc = $self->run_verb( [ 'hps-bmc', 'status', $name ] );
        if ( $self->{dry_run} ) {
            $self->note( 'would run: ' . cmdline(@off) );
            $self->note( 'would restart ' . $name . ' (it runs from RAM now) once it is set to boot from its disk: ' . cmdline( $bmc->{rc} == 0 ? ( 'hps-bmc', 'reset', $name ) : @restart ) );
            $self->note("would wait up to $self->{wait_disk_boot} seconds for $name to run from its disk");
            push @done, $name;
            next;
        }
        my $r = $self->run_verb( \@off );
        $self->fail_step( "$name: deploy-boot --off failed (exit $r->{rc})", verb => \@off, out => $r->{out}, refused => $r->{rc} == 3 ) if $r->{rc} != 0;
        # Now that the boot manager sends the host to its disk (deploy-boot --off above), the host that still runs from RAM is restarted: through
        # its BMC when it has one, else by an orderly shutdown and reboot (hps-node power-off --restart, which returns before the host goes down).
        # A host that answers disk-show with a running slot is up from its disk and is left alone (a launch that is resumed), and one that does not
        # answer is on its way down or up: it is waited for, not restarted again.
        my $now = $self->disk_show($name);
        if ( running_slot($now) ) { $self->say_line("    $name already runs from its disk: not restarted") }
        elsif ( $now->{rc} != 0 ) { $self->say_line("    $name does not answer disk-show (exit $now->{rc}): taken to be restarting already; not restarted") }
        elsif ( $bmc->{rc} == 0 ) {
            my @reset = ( 'hps-bmc', 'reset', $name );
            my $x = $self->run_verb( \@reset );
            $self->fail_step( "the reset of $name through its BMC failed (exit $x->{rc})", verb => \@reset, out => $x->{out} ) if $x->{rc} != 0;
        }
        else {
            $self->say_line("    restarting $name ($h->{mac}): it runs from RAM, and now boots from its disk");
            my $x = $self->run_verb( \@restart );
            $self->fail_step( "the restart of $name failed (exit $x->{rc}): " . tail( $x->{out}, 1 ) . ". Restart $name ($h->{mac}) by hand now (it boots from its disk), look at its console, and run the launch again",
                verb => \@restart, out => $x->{out}, refused => $x->{rc} == 3 ) if $x->{rc} != 0;
        }
        my $ok = $self->wait_until( $self->{wait_disk_boot}, sub { my $d = $self->disk_show($name); return ( running_slot($d), 'disk-show exit ' . $d->{rc} . ': ' . tail( $d->{out}, 1 ) ) }, "$name to run from its disk" );
        $self->fail_step( "after $self->{wait_disk_boot} seconds $name does not run from its disk (disk-show shows no running slot). Restart $name ($h->{mac}), look at its console, and run the launch again", verb => [ 'hps-bootstrap', 'disk-show', $name ] ) unless $ok;
        push @done, $name;
    }
    return { status => ( @done ? 'ok' : 'skipped' ), detail => join( '; ', ( @done ? join( ', ', @done ) . ' run from disk' : () ), ( @kept ? join( ', ', @kept ) . ' already ran from disk' : () ) ) };
}

# key_servers_for(HOST): the URLs of the key servers of the state volume of a layer host: every OTHER layer host (by address, on the
# key server port), then the key servers the file names (launch.key_server)
sub key_servers_for {
    my ( $self, $h ) = @_;
    my $port = $self->{def}{key_server_port} // 7500;
    return ( ( map { "http://$_->{address}:$port" } grep { $_ != $h && defined $_->{address} } $self->layer_hosts ), @{ $self->{def}{key_servers} // [] } );
}

# step 13 (statevol): the state volume of each layer host, which the pool needs (its key is confirmed on the host): the layer hosts become key
# servers for each other, are told their key servers, and make the volume. All hosts take each phase together.
sub step_statevol {
    my ($self) = @_;
    my @hosts = $self->layer_hosts;
    return { status => 'skipped', detail => 'no storage-class machine in the file' } unless @hosts;
    my $port = $self->{def}{key_server_port} // 7500;
    my ( @todo, @kept, @made );
    for my $h (@hosts) {
        my $name = $self->layer_name($h);
        if ( !$self->is_layer($h) ) {
            if ( $self->{dry_run} ) { $self->note("$name: not registered as a layer host yet; its key server, key servers and state volume would follow"); push @made, $name; next }
            $self->fail_step("$h->{mac} is not registered as a layer host (TYPE BSL): run step layer first");
        }
        if ( !running_slot( $self->disk_show($name) ) ) {
            if ( $self->{dry_run} ) { $self->note("$name does not run from its disk yet; its key server, key servers and state volume would follow"); push @made, $name; next }
            $self->fail_step("$name does not run from its disk (disk-show shows no running slot): run step diskboot first");
        }
        my $st = $self->run_verb( [ 'hps-bootstrap', 'state-key', $name, 'status' ] );
        if ( $st->{rc} == 0 && $st->{out} =~ /^luks2:\s+yes\b/m ) { push @kept, $name; next }
        push @todo, $h;
    }
    my @multi = scalar(@hosts) >= 2 ? @todo : ();
    for my $h (@multi) {
        my $name = $self->layer_name($h);
        my $ks = $self->run_verb( [ 'hps-bootstrap', 'key-server', $name, 'status' ] );
        next if $ks->{rc} == 0 && $ks->{out} =~ /^tangd\.socket:\s+\S+,\s*active\b/m && $ks->{out} =~ /^port:\s+\Q$port\E\s*$/m;
        my @setup = ( 'hps-bootstrap', 'key-server', $name, 'setup', '--port', $port );
        if ( $self->{dry_run} ) { $self->note( 'would run: ' . cmdline(@setup) ); next }
        my $r = $self->run_verb( \@setup );
        $self->fail_step( "$name was not made a key server on port $port (exit $r->{rc})", verb => \@setup, out => $r->{out}, refused => $r->{rc} == 3 ) if $r->{rc} != 0;
    }
    for my $h (@todo) {
        my $name = $self->layer_name($h);
        my @servers = ( 'hps-bootstrap', 'state-key', $name, 'servers', $self->key_servers_for($h) );
        if ( $self->{dry_run} ) { $self->note( 'would run: ' . cmdline(@servers) ); next }
        my $r = $self->run_verb( \@servers );
        $self->fail_step( "the key servers of $name were not set (exit $r->{rc})", verb => \@servers, out => $r->{out}, refused => $r->{rc} == 3 ) if $r->{rc} != 0;
    }
    for my $h (@todo) {
        my $name = $self->layer_name($h);
        my @init = ( 'hps-bootstrap', 'state-key', $name, 'init' );
        if ( $self->{dry_run} ) { $self->note( 'would run: ' . cmdline(@init) ); push @made, $name; next }
        my $r = $self->run_verb( \@init );
        $self->fail_step( "the state volume of $name was not made (exit $r->{rc})", verb => \@init, out => $r->{out}, refused => $r->{rc} == 3 ) if $r->{rc} != 0;
        push @made, $name;
    }
    return { status => ( @made ? 'ok' : 'skipped' ), detail => join( '; ', ( @made ? 'state volume ' . join( ', ', @made ) : () ), ( @kept ? join( ', ', @kept ) . ' already have it' : () ) ) };
}

# step 14: the storage host VM on the layer host: the data disks whole, started with the layer host
sub step_hostvm {
    my ($self) = @_;
    my @hosts = $self->layer_hosts;
    return { status => 'skipped', detail => 'no storage-class machine in the file' } unless @hosts;
    my ( @done, @kept );
    for my $h (@hosts) {
        my $name = $self->layer_name($h);
        my $vm   = $self->vm_name_of($h);
        if ( !$self->is_layer($h) ) {
            if ( $self->{dry_run} ) { $self->note("$name: not registered as a layer host yet; the host VM $vm would be added after the deploy"); push @done, "$name $vm"; next }
            $self->fail_step("$h->{mac} is not registered as a layer host (TYPE BSL): run step layer first");
        }
        my $disk = $self->disk_show($name);
        if ( $self->{dry_run} && !running_slot($disk) ) { $self->note("$name does not run from its disk yet; the host VM $vm would be added once it does"); push @done, "$name $vm"; next }
        my $list = $self->run_verb( [ 'hps-bootstrap', 'host-vm-list', $name ] );
        my ($line) = $list->{rc} == 0 ? $list->{out} =~ /^(HOST-VM name=\Q$vm\E\b.*)$/m : ();
        if ( defined $line && $line =~ /\bvm=running\b/ ) { push @kept, "$name $vm"; next }
        my $spec = $self->try_spec($h) or next;
        if ( !defined $line ) {
            my ($states) = $self->host_states;
            $self->fail_step( "the MAC $spec->{vm_mac} of the host VM $vm is held by a host of the registry: give host.$h->{n}.vm_mac another address" )
                if $states && $states->{ mac_key( $spec->{vm_mac} ) };
            $self->fail_step("the MAC $spec->{vm_mac} of the host VM $vm is the MAC of a machine of the file: give host.$h->{n}.vm_mac another address")
                if grep { $_->{mac} eq $spec->{vm_mac} } @{ $self->{def}{hosts} };
        }
        my @add = ( 'hps-bootstrap', 'host-vm-add', $name, $vm, '--mac', $spec->{vm_mac}, '--memory', $spec->{memory}, '--vcpus', $spec->{vcpus}, '--order', 10,
            ( map { ( '--disk', $_ ) } @{ $spec->{data} } ), '--reserve', $spec->{reserve} );
        if ( $self->{dry_run} ) {
            my $r = $self->run_verb( \@add );
            $self->fail_step( "the dry run of host-vm-add for $vm on $name failed (exit $r->{rc})", verb => \@add, out => $r->{out}, refused => $r->{rc} == 3 ) if $r->{rc} != 0;
            $self->note( 'would run: ' . cmdline( @add, '--apply' ) );
            push @done, "$name $vm";
            next;
        }
        my @apply = ( @add, '--apply' );
        my $r = $self->run_verb( \@apply );
        $self->fail_step( "host-vm-add for $vm on $name failed (exit $r->{rc})", verb => \@apply, out => $r->{out}, refused => $r->{rc} == 3 ) if $r->{rc} != 0;
        push @done, "$name $vm";
    }
    return { status => ( @done ? 'ok' : 'skipped' ), detail => join( '; ', ( @done ? 'added ' . join( ', ', @done ) : () ), ( @kept ? join( ', ', @kept ) . ' already running' : () ) ) };
}

# boot_failed_reason(TEXT): the serial console of a VM in, the reason its boot failed out, or undef. The boot has failed when the last
# line is the firmware shell prompt (Shell>), or when a 'Could not boot' line is followed by no new download (a line with '...', a
# percentage or an address) and no kernel output: a later attempt that is downloading or running is not a failed boot.
sub boot_failed_reason {
    my ($text) = @_;
    return undef unless defined $text && length $text;
    $text =~ s/\e\[[0-9;?]*[A-Za-z]//g;
    $text =~ s/\[[0-9;]+m//g;    # the same sequences once the escape character has been lost
    $text =~ s/\r//g;
    my @l = grep { length } map { my $x = $_; $x =~ s/\A\s+|\s+\z//g; $x } split /\n/, $text;
    return undef unless @l;
    return "the console ends at the firmware shell prompt '$l[-1]'" if $l[-1] =~ /\AShell>/;
    my $at;
    for my $i ( reverse 0 .. $#l ) { if ( $l[$i] =~ /Could not boot/ ) { $at = $i; last } }
    return undef unless defined $at;
    for my $i ( $at + 1 .. $#l ) {
        return undef if $l[$i] =~ /\.\.\.|\b\d{1,3}%|https?:\/\/|\A\[\s*\d+\.\d+\]|Linux version|\AEFI stub: (?!ERROR)/;
    }
    return "the console shows '$l[$at]' and no download after it";
}

# console_lines(HOST, VM): the last 15 lines of the console of the host VM, or undef when they cannot be read
sub console_lines {
    my ( $self, $lname, $vm ) = @_;
    my $r = $self->run_verb( [ 'hps-bootstrap', 'host-vm-console', $lname, $vm, '--lines', 15 ] );
    return $r->{rc} == 0 && length( $r->{out} // q{} ) ? $r->{out} : undef;
}

# console_text(HOST, VM): the text a failure of step 15 appends: the last 15 lines of the serial console of the host VM (hps-bootstrap
# host-vm-console, a read verb), or the plain statement that it could not be read
sub console_text {
    my ( $self, $lname, $vm ) = @_;
    my @v = ( 'hps-bootstrap', 'host-vm-console', $lname, $vm, '--lines', 15 );
    my $r = $self->run_verb( \@v );
    my $t = $r->{rc} == 0 ? tail( $r->{out}, 15 ) : q{};
    return "\nThe console of $vm could not be read (hps-bootstrap host-vm-console $lname $vm)." unless $r->{rc} == 0 && length $t;
    return "\nThe last 15 lines of the console of $vm (hps-bootstrap host-vm-console $lname $vm):\n$t";
}

# step 15: the host VM network-boots, is offered, adopted, audited, assigned SCH and paired
sub step_storagevm {
    my ($self) = @_;
    my @hosts = $self->layer_hosts;
    return { status => 'skipped', detail => 'no storage-class machine in the file' } unless @hosts;
    my ( @done, @kept );
    my $wait = $self->{wait_vm};
    for my $h (@hosts) {
        my $vm = $self->vm_name_of($h);
        my $mac = $self->vm_mac_of($h);
        my $k = mac_key($mac);
        my ($states) = $self->host_states;
        $states ||= {};
        my $st = $states->{$k} ? ( $states->{$k}{state} // q{} ) : q{};
        my $s = length $st ? $self->show_host($mac) : undef;
        my $id = $s ? identity($s) : {};
        if ( length $st && $st ne 'HELD' && $st ne 'OFFERED' && $st ne 'IGNORED' ) {
            $self->fail_step("the VM $vm ($mac) has the role $id->{TYPE} and a storage host is SCH: a launch does not change a role (retype or forget the host first)")
                unless grep { $_ eq 'SCH' } host_types($id);
        }
        $self->fail_step("the VM $vm ($mac) is ignored: unignore it, or forget it") if $st eq 'IGNORED';
        my $assigned = length $st && $st ne 'HELD' && $st ne 'OFFERED';
        if ( $self->{dry_run} ) {
            if ($assigned) { push @kept, $vm; $self->note("the VM $vm ($mac) is assigned SCH; its pairing would be waited for") }
            elsif ( $st eq 'HELD' ) { $self->note("the VM $vm ($mac) is adopted; the wait for its audit and 'hps-onboard assign $mac --type SCH --profile STARTER' would follow"); push @done, $vm }
            elsif ( $st eq 'OFFERED' ) { $self->note( 'would run: ' . cmdline( 'hps-onboard', 'adopt', $mac ) ); push @done, $vm }
            else { $self->note("would wait up to $wait seconds for the VM $vm ($mac) to be offered, then adopt it, wait for its audit, assign it SCH and wait for its pairing"); push @done, $vm }
            my $lname = $self->layer_name($h);
            my $first = int( $wait / 3 );
            $first = 120 if $first < 120;
            $first = $wait if $first > $wait;
            $self->note( "if the VM $vm has no audit after $first seconds, would restart it once: " . cmdline( 'hps-bootstrap', 'host-vm-stop', $lname, $vm, '--apply' ) . ', then ' . cmdline( 'hps-bootstrap', 'host-vm-start', $lname, $vm, '--apply' ) )
                unless $assigned;
            next;
        }
        if ( !length $st ) {
            my $seen = sub {
                my ( $d, $r ) = $self->json_verb( [ 'hps-onboard', 'offered', '--json' ] );
                my @m = ref $d eq 'HASH' && ref $d->{machines} eq 'ARRAY' ? map { mac_key( $_->{mac} ) } grep { ref $_ eq 'HASH' } @{ $d->{machines} } : ();
                return ( ( grep { $_ eq $k } @m ) ? 1 : 0, 'offered: ' . ( @m ? join( ', ', map { mac_colon($_) } @m ) : 'none' ) );
            };
            my $ok = $self->wait_until( $wait, $seen, "the VM $vm ($mac) to be offered" );
            $self->fail_step( "after $wait seconds the VM $vm ($mac) has not asked this server for a boot. Look at it on its layer host: hps-bootstrap host-vm-list " . $self->layer_name($h) . ' and hps-bootstrap host-vm-console ' . $self->layer_name($h) . " $vm." . $self->console_text( $self->layer_name($h), $vm ) ) unless $ok;
            $st = 'OFFERED';
        }
        if ( $st eq 'OFFERED' ) {
            my @argv = ( 'hps-onboard', 'adopt', $mac );
            my $r = $self->run_verb( \@argv );
            $self->fail_step( "the VM $vm ($mac) was not adopted (exit $r->{rc})", verb => \@argv, out => $r->{out}, refused => $r->{rc} == 3 ) if $r->{rc} != 0;
            $st = 'HELD';
        }
        if ( $st eq 'HELD' ) {
            my $audited = sub {
                my ( $held, $r ) = $self->held_rows;
                return ( 0, 'the list could not be read: ' . tail( $r->{out}, 1 ) ) unless $held;
                return ( ( $held->{$k} && $held->{$k}{has_audit} ) ? 1 : 0, 'no audit yet' );
            };
            # A VM that network-booted while it was offered can sit in the firmware shell (an image older than the boot server's
            # waiting answer): after a third of the wait (at least 120 s) the launch restarts it once through its layer host.
            my $first = int( $wait / 3 );
            $first = 120 if $first < 120;
            $first = $wait if $first > $wait;
            my $ok = $self->wait_until( $first, $audited, "the audit of the VM $vm ($mac)" );
            my ( $restarted, $by_console ) = ( 0, 0 );
            my $lname = $self->layer_name($h);
            my $restart = sub {
                my ( $why, $label ) = @_;
                my @stop  = ( 'hps-bootstrap', 'host-vm-stop',  $lname, $vm, '--apply' );
                my @start = ( 'hps-bootstrap', 'host-vm-start', $lname, $vm, '--apply' );
                $self->note($why);
                my $rs = $self->run_verb( \@stop );
                $self->note("host-vm-stop of $vm on $lname exited $rs->{rc}: starting it anyway") if $rs->{rc} != 0;
                my $rt = $self->run_verb( \@start );
                $self->fail_step( "host-vm-start of $vm on $lname failed (exit $rt->{rc}) when the launch restarted it $label", verb => \@start, out => $rt->{out}, refused => $rt->{rc} == 3 ) if $rt->{rc} != 0;
            };
            # A VM that asked for its audit boot since it was adopted is loading or running the audit image (a slow network
            # makes that long): a restart would only throw the download away. Only a VM that has not asked is restarted,
            # unless its console shows that the boot failed (the firmware shell, or 'Could not boot' with no download after
            # it): then it is restarted too, at most twice. The console is read at the decision point and then once a minute.
            my $busy;
            unless ($ok) {
                my $x  = $self->show_host($mac);
                my $xi = $x ? identity($x) : {};
                my $au = stamp_epoch( $xi->{audit_started_at} );
                my $ad = stamp_epoch( $xi->{adopted_at} );
                $busy = defined $au && ( !defined $ad || $au >= $ad ) ? $self->{now}->() - $au : undef;
            }
            if ( !$ok && defined $busy ) {
                my $until = $self->{now}->() + ( $wait - $first );
                my $noted = 0;
                while (1) {
                    my $left = $until - $self->{now}->();
                    last if $left <= 0;
                    my $why = $restarted < 2 ? boot_failed_reason( $self->console_lines( $lname, $vm ) ) : undef;
                    if ( defined $why ) {
                        $restarted++;
                        $by_console++;
                        $restart->( "the VM $vm ($mac) asked for its audit boot but has no audit and its boot has failed ($why): restarting it through its layer host $lname (host-vm-stop, then host-vm-start), restart $restarted of 2", 'because its boot had failed' );
                    }
                    elsif ( !$noted ) {
                        $noted = 1;
                        $self->note( "the VM $vm ($mac) has no audit after $first seconds, and it asked for its audit boot " . age_text($busy) . ' ago: it is loading or running the audit image, so it is not restarted' );
                    }
                    $ok = $self->wait_until( $left < 60 ? $left : 60, $audited, "the audit of the VM $vm ($mac)" . ( $restarted ? ' after its restart' : q{} ) );
                    last if $ok;
                }
            }
            elsif ( !$ok ) {
                $restarted = 1;
                $restart->( "the VM $vm ($mac) has no audit after $first seconds: restarting it once through its layer host $lname (host-vm-stop, then host-vm-start)", 'for want of an audit' );
                $ok = $self->wait_until( $wait - $first, $audited, "the audit of the VM $vm ($mac) after its restart" );
            }
            $self->fail_step("after $wait seconds there is no audit for the VM $vm ($mac), " . ( $restarted ? 'although the launch restarted it ' . ( $restarted == 1 ? 'once' : 'twice' ) . ( $by_console ? ' because its console showed a failed boot' : q{} ) : 'although it asked for its audit boot (a slow download needs a longer launch.wait_vm)' ) . ". Read its console with hps-bootstrap host-vm-console " . $self->layer_name($h) . " $vm, reset it (hps-bootstrap host-vm-stop, then host-vm-start on its layer host) and run the launch again." . $self->console_text( $self->layer_name($h), $vm ) ) unless $ok;
            my @os = $self->starters;
            $self->fail_step('no operating system: synchronise a starter (hps-starter sync)') unless @os;
            my @argv = ( 'hps-onboard', 'assign', $mac, '--type', 'SCH', '--profile', 'STARTER', '--os', $os[-1] );
            my $r = $self->run_verb( \@argv );
            $self->fail_step( "the VM $vm ($mac) was not assigned SCH (exit $r->{rc})", verb => \@argv, out => $r->{out}, refused => $r->{rc} == 3 ) if $r->{rc} != 0;
        }
        my ( $name, @failed );
        my $paired = sub {
            my $x = $self->show_host($mac);
            my $xi = $x ? identity($x) : {};
            my $init = $x ? ( $x->{init_ok} // $xi->{init_ok} ) : undef;
            if ( defined $init && $init =~ /\Afalse\z/i ) { @failed = ($mac); return ( 1, 'init failed' ) }
            if ( $x && paired_value( $xi->{ctrl_exec_paired} ) && length( $xi->{HOSTNAME} // q{} ) ) { $name = $xi->{HOSTNAME}; return ( 1, 'paired' ) }
            return ( 0, 'not paired' . ( $x && length( $xi->{HOSTNAME} // q{} ) ? " ($xi->{HOSTNAME})" : q{} ) );
        };
        # A VM whose restart after the audit met a boot server that was away (a restart, a takeover) sits in the firmware
        # shell and never asks again. After a third of the wait a VM that has made no boot request since its assignment is
        # restarted once through its layer host; one that asked is loading its system and is left alone.
        my $pfirst = int( $wait / 3 );
        $pfirst = 120 if $pfirst < 120;
        $pfirst = $wait if $pfirst > $wait;
        my $ok = $self->wait_until( $pfirst, $paired, "the VM $vm ($mac) to pair" );
        if ( !$ok && !@failed ) {
            my $x  = $self->show_host($mac);
            my $xi = $x ? identity($x) : {};
            my $lb = stamp_epoch( $xi->{last_boot_at} );
            my $as = stamp_epoch( $xi->{assigned_at} );
            if ( defined $as && ( !defined $lb || $lb < $as ) ) {
                my $lname = $self->layer_name($h);
                my @stop  = ( 'hps-bootstrap', 'host-vm-stop',  $lname, $vm, '--apply' );
                my @start = ( 'hps-bootstrap', 'host-vm-start', $lname, $vm, '--apply' );
                $self->note("the VM $vm ($mac) has made no boot request since it was assigned, $pfirst seconds ago or more: restarting it once through its layer host $lname (host-vm-stop, then host-vm-start)");
                my $rs = $self->run_verb( \@stop );
                $self->note("host-vm-stop of $vm on $lname exited $rs->{rc}: starting it anyway") if $rs->{rc} != 0;
                my $rt = $self->run_verb( \@start );
                $self->fail_step( "host-vm-start of $vm on $lname failed (exit $rt->{rc}) when the launch restarted it for want of a boot request", verb => \@start, out => $rt->{out}, refused => $rt->{rc} == 3 ) if $rt->{rc} != 0;
            }
            $ok = $self->wait_until( $wait - $pfirst, $paired, "the VM $vm ($mac) to pair" ) if $wait > $pfirst;
        }
        $self->fail_step("the first boot of the VM $vm ($mac) reported a failure (init_ok false). Read its console or hps-onboard show $mac") if @failed;
        $self->fail_step("after $wait seconds the VM $vm ($mac) is not paired and named. Check that it runs and boots from this server; its console is read with hps-bootstrap host-vm-console " . $self->layer_name($h) . " $vm." . $self->console_text( $self->layer_name($h), $vm ) ) unless $ok;
        $self->{ctx}{vmnames}{$k} = $name;
        push @done, "$vm $name";
    }
    return { status => ( @done ? 'ok' : 'skipped' ), detail => join( '; ', ( @done ? 'storage host ' . join( ', ', @done ) : () ), ( @kept ? join( ', ', @kept ) . ' already assigned' : () ) ) };
}

# vm_hostname(HOST): the registry name the product gave the storage host VM, or undef
sub vm_hostname {
    my ( $self, $h ) = @_;
    my $k = mac_key( $self->vm_mac_of($h) );
    return $self->{ctx}{vmnames}{$k} if defined $self->{ctx}{vmnames}{$k};
    my $s = $self->show_host( $self->vm_mac_of($h) ) or return;
    my $n = identity($s)->{HOSTNAME};
    return ( defined $n && length $n ) ? $n : undef;
}

# step 16: the pool on the storage host VM, on its whole data disks (their serials are VMNAME-d1, -d2, ...)
sub step_pool {
    my ($self) = @_;
    my @hosts = $self->layer_hosts;
    return { status => 'skipped', detail => 'no storage-class machine in the file' } unless @hosts;
    my ( @done, @kept );
    my $cluster = $self->{def}{cluster}{name};
    for my $h (@hosts) {
        my $vm   = $self->vm_name_of($h);
        my $pool = $self->pool_of($h);
        my $host = $self->vm_hostname($h);
        if ( !defined $host ) {
            if ( $self->{dry_run} ) { $self->note("the VM $vm has no name in the registry yet; the pool $pool would be created on it"); push @done, "$vm $pool"; next }
            $self->fail_step("the storage host VM $vm of $h->{mac} has no name in the registry: run step storagevm first");
        }
        my $spec = $self->try_spec($h) or next;
        my @disks = map { "virtio-$vm-d$_" } 1 .. scalar @{ $spec->{data} };
        my ( $d, $r ) = $self->json_verb( [ 'hps-storage', $host, 'status', '--json' ] );
        my $has = ( ref $d eq 'HASH' && $d->{ok} && defined $d->{pool} && $d->{pool} eq $pool )
            || ( $r->{rc} == 0 && ref $d ne 'HASH' && $r->{out} =~ /\bpool \Q$pool\E\b/ );
        if ($has) { push @kept, "$host $pool"; next }
        my @create = ( 'hps-storage', $host, 'create', $pool, ( map { ( '--disk', $_ ) } @disks ), ( $pool ne $cluster ? ('--allow-any-pool-name') : () ) );
        if ( $self->{dry_run} ) {
            my $x = $self->run_verb( [ @create, '--dry-run' ] );
            $self->fail_step( "the dry run of the pool $pool on $host failed (exit $x->{rc})", verb => [ @create, '--dry-run' ], out => $x->{out}, refused => $x->{rc} == 3 ) if $x->{rc} != 0;
            $self->note( 'would run: ' . cmdline(@create) );
            push @done, "$host $pool";
            next;
        }
        my $x = $self->run_verb( \@create );
        $self->fail_step( "the pool $pool was not created on $host (exit $x->{rc})", verb => \@create, out => $x->{out}, refused => $x->{rc} == 3 ) if $x->{rc} != 0;
        push @done, "$host $pool";
    }
    return { status => ( @done ? 'ok' : 'skipped' ), detail => join( '; ', ( @done ? 'created ' . join( ', ', @done ) : () ), ( @kept ? join( ', ', @kept ) . ' exists' : () ) ) };
}

#--- stage 3: the boot server moves to the layer hosts and floats between them ------------------------------------------------------------

# stage3_plan(): { skip => WHY } when stage 3 is not run, else { address, prefix, hosts => [ layer hosts ] }
sub stage3_plan {
    my ($self) = @_;
    my $def  = $self->{def};
    my @lay  = $self->layer_hosts;
    my $addr = $def->{cluster}{service_address};
    if ( !defined $addr || !length $addr ) {
        my $run = $self->running_settings;
        $addr = $run->{network_service_address} if $run && defined $run->{network_service_address} && length $run->{network_service_address};
    }
    my %p;
    if ( !$def->{move} ) { $p{skip} = 'launch.move = no: the boot server stays on this machine' }
    elsif ( !defined $addr || !length $addr ) {
        $p{skip} = 'the cluster has no service address (service_address): the boot server answers on the address of its interface and cannot move';
    }
    elsif ( @lay < 2 ) {
        $p{skip} = 'fewer than two storage-class machines in the file (' . scalar(@lay) . '): the boot server floats between at least two layer hosts';
    }
    else { %p = ( address => $addr, hosts => \@lay ) }
    return \%p;
}

sub stage3_skipped { my ( $self, $p ) = @_; return { status => 'skipped', detail => "stage 3 is skipped: $p->{skip}" } }

# the file of the operator credential of the launch, and a call of a tool through the operator API with it
sub cred_file { my ($self) = @_; return $self->{def}{operator_credential} // "/srv/operator/$self->{def}{cluster}{name}-launch.cred" }
sub op_cmd    { my ( $self, @rest ) = @_; return ( 'hps-op', '--cred', $self->cred_file, @rest ) }

# op_check(): the result of hps-op --cred FILE hps-ips-check (exit 0: the operator API answers and the credential is good)
sub op_check { my ($self) = @_; return $self->run_verb( [ $self->op_cmd( '--timeout', 20, 'hps-ips-check' ) ] ) }

# float_read(NAME, %o): hps-bootstrap ips-float NAME (through the operator API with op => 1), as { rc, out, role, switch, unit, ready, missing => [lines] }
sub float_read {
    my ( $self, $name, %o ) = @_;
    my $r = $self->run_verb( [ ( $o{op} ? $self->op_cmd() : () ), 'hps-bootstrap', 'ips-float', $name ] );
    my %f = ( rc => $r->{rc}, out => $r->{out}, missing => [], role => q{}, switch => q{}, unit => q{}, ready => 0 );
    return \%f if $r->{rc} != 0;
    ( $f{role} )   = $r->{out} =~ /^(?:float: )?role (\S+)/m;
    ( $f{switch} ) = $r->{out} =~ /^(?:float: )?switch (on|off)\b/m;
    ( $f{unit} )   = $r->{out} =~ /^(?:float: )?unit hps-ips-float\.service (\S+)/m;
    $f{ready}   = $r->{out} =~ /^(?:float: )?warm ready\b/m ? 1 : 0;
    $f{missing} = [ $r->{out} =~ /^(?:float: )?(missing (?:code|image|resources)\b.*)$/mg ];
    $f{role}   //= q{};
    $f{switch} //= q{};
    $f{unit}   //= q{};
    return \%f;
}

# step 17 (operator): the moved boot server is reached through the operator API only. The API listens on the service address, and a first
# credential, made on this boot server, is kept in a file of mode 0600 that is never printed, logged or recorded.
sub step_operator {
    my ($self) = @_;
    my $p = $self->stage3_plan;
    return $self->stage3_skipped($p) if $p->{skip};
    my ( $addr, $file ) = ( $p->{address}, $self->cred_file );
    if ( -f $file && $self->op_check->{rc} == 0 ) { return { status => 'skipped', detail => "the operator credential $file works" } }
    my $dry = $self->{dry_run};
    my @did;
    # (a) the address the API listens on is the service address, the one that moves with the boot server
    my $g = $self->run_verb( [ 'hps-cluster-config', 'get', 'operator_api_listen' ] );
    my ($first) = $g->{rc} == 0 ? split( /\n/, $g->{out} ) : ();
    my ($word) = defined $first && $first =~ /\A\s*(\S+)\s*\z/ ? ($1) : ();
    my $have = ( defined $word && $word =~ $IP_RE ) ? $word : undef;
    my $changed = 0;
    if ( !defined $have ) {
        my @set = ( 'hps-cluster-config', 'set', 'operator_api_listen', $addr );
        if ($dry) { $self->note( 'would run: ' . cmdline(@set) ) }
        else {
            my $r = $self->run_verb( \@set );
            $self->fail_step( "operator_api_listen was not set (exit $r->{rc})", verb => \@set, out => $r->{out} ) if $r->{rc} != 0;
        }
        $changed = 1;
        push @did, "operator_api_listen $addr";
    }
    elsif ( $have ne $addr ) {
        $self->fail_step( "operator_api_listen is $have and the service address is $addr: the moved boot server is not on $have, so the operator API would not answer there. Set it: hps-cluster-config set operator_api_listen $addr" );
    }
    # (b) the API listens on it once ctrl-exec-api restarts: hps-operator-api-apply does that without restarting the container
    my $ca = $self->run_verb( [ 'hps-operator', 'ca' ] );
    if ( $changed || $ca->{rc} != 0 ) {
        my @apply = ('hps-operator-api-apply');
        if ($dry) { $self->note( 'would run: ' . cmdline(@apply) ) }
        else {
            my $r = $self->run_verb( \@apply );
            $self->fail_step( "the operator API was not started on $addr (exit $r->{rc}). If only a restart of the services starts it, restart the boot server container now, then run the launch again", verb => \@apply, out => $r->{out} )
                if $r->{rc} != 0;
        }
        push @did, "operator API on $addr";
    }
    # (c) the credential: the output of hps-operator issue goes straight into the file
    my $list = $self->run_verb( [ 'hps-operator', 'list' ] );
    my $has = $list->{out} =~ /^launch\s/m ? 1 : 0;
    my @revoke = ( 'hps-operator', 'revoke', 'launch' );
    my @issue  = ( 'hps-operator', 'issue', 'launch' );
    if ($dry) {
        $self->note( 'would run: ' . cmdline(@revoke) . ' (a credential named launch exists and does not work)' ) if $has;
        $self->note( 'would run: ' . cmdline(@issue) . " and keep its output in $file (mode 0600, never printed)" );
        return { status => 'ok', detail => 'dry run: ' . join( '; ', @did, "would issue the credential $file" ) };
    }
    if ($has) {
        my $r = $self->run_verb( \@revoke );
        $self->fail_step( "the credential launch was not revoked (exit $r->{rc})", verb => \@revoke, out => $r->{out} ) if $r->{rc} != 0;
    }
    my $r = $self->run_to_file( \@issue, $file );
    $self->fail_step( "the credential was not issued (exit $r->{rc})", verb => \@issue, out => $r->{out} ) if $r->{rc} != 0;
    if ( $r->{out} =~ /no API certificate yet/ ) {
        unlink $file;
        $self->run_verb( \@revoke );
        $self->fail_step( "the operator API has no certificate yet, so a credential would lack it: the API is not listening on $addr. Restart the boot server container now, then run the launch again", verb => \@issue );
    }
    push @did, "credential $file";
    my $last;
    my $up = $self->wait_until( $self->{wait_services}, sub { $last = $self->op_check; return ( $last->{rc} == 0, 'hps-op exit ' . $last->{rc} . ': ' . tail( $last->{out}, 1 ) ) }, "the operator API on $addr to answer" );
    $self->fail_step( "hps-op --cred $file hps-ips-check does not answer after $self->{wait_services} seconds. The API listens on $addr only after the services restart: restart the boot server container now, then run the launch again",
        verb => [ $self->op_cmd( '--timeout', 20, 'hps-ips-check' ) ], out => $last->{out} ) unless $up;
    return { status => 'ok', detail => join( '; ', @did ) . '; hps-op answers' };
}

# the layer hosts, by name
sub stage3_names { my ( $self, $p ) = @_; return map { $self->layer_name($_) } @{ $p->{hosts} } }

# step 18 (warm): each layer host is made a warm instance of the boot server, with the service address on the boot bridge, the image, the
# float switch on; then the launch waits until every layer host reports it warm and ready
sub step_warm {
    my ($self) = @_;
    my $p = $self->stage3_plan;
    return $self->stage3_skipped($p) if $p->{skip};
    my $def    = $self->{def};
    my $dry    = $self->{dry_run};
    my $bridge = $def->{boot_bridge};
    my $prefix = $self->host_prefix;
    if ( !defined $prefix ) {
        $self->fail_step('the prefix of the cluster network is not known (hps-cluster-config network_cidr, or the key network in the file)') unless $dry;
        $self->note('dry run: the prefix of the cluster network is not known; the address would be given with it');
    }
    my $cidr = "$p->{address}/" . ( $prefix // 'PREFIX' );
    my ( @done, @kept );
    for my $h ( @{ $p->{hosts} } ) {
        my $name = $self->layer_name($h);
        my $f = $self->float_read($name);
        if ( $f->{role} eq 'active' ) { push @kept, "$name (active)"; next }
        my $ready = $f->{switch} eq 'on' && $f->{ready};
        if ( $f->{switch} eq 'on' ) {
            push @kept, $ready ? "$name (warm ready)" : "$name (enabled)";
            if ( $f->{unit} ne 'active' && length $f->{unit} ) {
                my @refresh = ( 'hps-node', 'bundle-refresh', $name );
                if ($dry) { $self->note( 'would run: ' . cmdline(@refresh) . " (the float daemon of $name is $f->{unit})" ) }
                else {
                    my $r = $self->run_verb( \@refresh );
                    $self->fail_step( "the refresh of $name failed (exit $r->{rc})", verb => \@refresh, out => $r->{out} ) if $r->{rc} != 0;
                }
            }
            next;
        }
        my @net   = ( 'hps-bootstrap', 'ips-net', $name, '--bridge', $bridge, '--address', $cidr, '--service-address' );
        my @image = ( 'hps-bootstrap', 'ips-image', $name, ( defined $def->{ips_image_archive} ? ( '--archive', $def->{ips_image_archive} ) : () ) );
        my @float = ( 'hps-bootstrap', 'ips-float', $name, '--enable' );
        my @refresh = ( 'hps-node', 'bundle-refresh', $name );
        if ($dry) {
            if ( !$self->is_layer($h) || !running_slot( $self->disk_show($name) ) ) {
                $self->note("$name does not run from its disk yet; the refresh, the service address, the image and the float switch would follow");
                push @done, $name;
                next;
            }
            $self->note( 'would run: ' . cmdline(@refresh) );
            for my $v ( \@net, \@image ) {    # the float switch has no dry run that holds before the two before it are applied
                my $r = $self->run_verb($v);
                $self->fail_step( "the dry run of $v->[2] $v->[1] failed (exit $r->{rc})" . ( $r->{rc} == 4 ? ': the boot server image archive must be in packages/cnh (hps-bootstrap image-import)' : q{} ),
                    verb => $v, out => $r->{out}, refused => $r->{rc} == 3 ) if $r->{rc} != 0;
            }
            $self->note( 'would run: ' . cmdline( @{$_}, '--apply' ) ) for \@net, \@image, \@float;
            $self->note( 'would run: ' . cmdline(@refresh) . ' (again)' );
            push @done, $name;
            next;
        }
        my $r = $self->run_verb( \@refresh );
        $self->fail_step( "the refresh of $name failed (exit $r->{rc})", verb => \@refresh, out => $r->{out} ) if $r->{rc} != 0;
        for my $c ( [ \@net, 'IPS-NET', 'the bridge and the service address were not set' ], [ \@image, 'IPS-IMAGE', 'the boot server image was not named' ], [ \@float, 'IPS-FLOAT', 'the float switch was not turned on' ] ) {
            my ( $v, $word, $what ) = @{$c};
            my @apply = ( @{$v}, '--apply' );
            my $x = $self->run_verb( \@apply );
            my $why = $x->{rc} == 4 && $word eq 'IPS-IMAGE' ? ': no boot server image archive is published; it must be in packages/cnh (put it there with hps-bootstrap image-import)' : q{};
            $self->fail_step( "$name: $what (exit $x->{rc})$why", verb => \@apply, out => $x->{out}, refused => $x->{rc} == 3 ) if $x->{rc} != 0;
            $self->fail_step( "$name: $v->[1] did not say '$word done:'", verb => \@apply, out => $x->{out} ) unless $x->{out} =~ /^\Q$word\E done:/m;
        }
        $r = $self->run_verb( \@refresh );
        $self->fail_step( "the second refresh of $name failed (exit $r->{rc})", verb => \@refresh, out => $r->{out} ) if $r->{rc} != 0;
        push @done, $name;
    }
    # the wait: every layer host reports warm and ready (or active)
    my ( %ok, @last );
    my $check = sub {
        @last = ();
        for my $h ( @{ $p->{hosts} } ) {
            my $name = $self->layer_name($h);
            next if $ok{$name};
            my $f = $self->float_read($name);
            if ( $f->{role} eq 'active' || ( $f->{switch} eq 'on' && $f->{ready} ) ) { $ok{$name} = 1; next }
            push @last, "$name: " . ( $f->{rc} != 0 ? "ips-float exit $f->{rc}" : @{ $f->{missing} } ? join( '; ', @{ $f->{missing} } ) : "role $f->{role}, switch " . ( $f->{switch} || '?' ) . ', not ready' );
        }
        return ( !@last, join( ' | ', @last ) );
    };
    if ($dry) {
        $check->();
        $self->note( "would wait up to $self->{wait_warm} seconds for warm ready: " . join( ', ', map { s/:.*//sr } @last ) ) if @last;
        return { status => 'ok', detail => 'dry run: ' . join( '; ', ( @done ? 'would prepare ' . join( ', ', @done ) : () ), ( @kept ? join( ', ', @kept ) . ' already' : () ), ( @last ? 'would wait for warm ready' : () ) ) };
    }
    my $up = $self->wait_until( $self->{wait_warm}, $check, 'the layer hosts to be warm and ready' );
    $self->fail_step( "after $self->{wait_warm} seconds these layer hosts are not warm and ready: " . join( ' | ', @last )
        . '. The boot server sends the image, the code and the resources itself, one at a time: see hps-bootstrap ips-float HOST, and run the launch again', out => join( "\n", @last ) ) unless $up;
    return { status => ( @done ? 'ok' : 'skipped' ), detail => join( '; ', ( @done ? 'prepared ' . join( ', ', @done ) : () ), ( @kept ? join( ', ', @kept ) . ' already' : () ), 'warm and ready' ) };
}

# standdown_marked(): this boot server is stood down (the mark STANDDOWN), from the dry run of the verb
sub standdown_marked {
    my ($self) = @_;
    my $r = $self->run_verb( [ 'hps-bootstrap', 'ips-standdown', '--unfrozen-ok' ] );
    return ( $r->{rc} == 0 && $r->{out} =~ /^IPS-STANDDOWN already marked:/m ) ? 1 : 0;
}

# step 19 (cutover): freeze, push, stand this boot server down, wait for the layer hosts to answer on the service address, thaw there
sub step_cutover {
    my ($self) = @_;
    my $p = $self->stage3_plan;
    return $self->stage3_skipped($p) if $p->{skip};
    my ( $addr, $file ) = ( $p->{address}, $self->cred_file );
    my @names = $self->stage3_names($p);
    my $dry   = $self->{dry_run};
    my $marked = $self->standdown_marked;
    if ( !$marked && -f $file ) {
        # no freeze, and a layer host is active: the move was made
        my $st = $self->run_verb( [ $self->op_cmd( '--timeout', 20, 'hps-state', 'status' ) ] );
        if ( $st->{rc} == 0 && $st->{out} !~ /^\s*(?:hps-state: )?frozen(?::| since)/m ) {
            for my $n (@names) {
                my $f = $self->float_read( $n, op => 1 );
                return { status => 'skipped', detail => "the boot server already runs on $n and the state is not frozen" } if $f->{role} eq 'active';
            }
        }
    }
    my @standdown = ( 'hps-bootstrap', 'ips-standdown' );
    if ($dry) {
        $self->note( 'would run: ' . cmdline( @{$_} ) ) for [ 'hps-state', 'freeze', '--reason', 'cutover' ], [ 'hps-state', 'push' ], [ 'hps-state', 'status' ];
        $self->note( $marked ? 'this boot server is stood down already: the launch would go straight to the wait' : 'would run: ' . cmdline( @standdown, '--apply' ) );
        $self->note( "would wait up to $self->{wait_takeover} seconds for " . cmdline( $self->op_cmd( '--timeout', 20, 'hps-ips-check' ) ) . " to answer on $addr, then run: " . cmdline( $self->op_cmd( 'hps-state', 'thaw' ) ) );
        return { status => 'ok', detail => $marked ? 'dry run: already stood down; would wait for the layer hosts, then thaw' : 'dry run: would freeze, push, stand down, wait and thaw' };
    }
    my @did;
    if ( !$marked ) {
        my @freeze = ( 'hps-state', 'freeze', '--reason', 'cutover' );
        my $r = $self->run_verb( \@freeze );
        $self->fail_step( "the freeze failed (exit $r->{rc})", verb => \@freeze, out => $r->{out} ) if $r->{rc} != 0;
        $self->fail_step( 'hps-state freeze did not say that the state is frozen', verb => \@freeze, out => $r->{out} ) unless $r->{out} =~ /^hps-state: (?:already )?frozen since/m;
        my @push = ( 'hps-state', 'push' );
        $r = $self->run_verb( \@push );
        $self->fail_step( "the push of the frozen state failed (exit $r->{rc}). The state is frozen: hps-state thaw undoes that", verb => \@push, out => $r->{out} ) if $r->{rc} != 0;
        $self->fail_step( 'hps-state push did not say that every target holds the generation. The state is frozen: hps-state thaw undoes that', verb => \@push, out => $r->{out} )
            unless $r->{out} =~ /^hps-state: every target holds the generation/m;
        my @status = ( 'hps-state', 'status' );
        $r = $self->run_verb( \@status );
        $self->fail_step( 'a target does not hold the frozen generation: this boot server is not stood down. The state is frozen: hps-state thaw undoes that', verb => \@status, out => $r->{out} )
            unless $r->{rc} == 0 && $r->{out} =~ /every target holds the frozen generation/;
        my @apply = ( @standdown, '--apply' );
        $r = $self->run_verb( \@apply );
        $self->fail_step( "the stand-down failed (exit $r->{rc}). hps-bootstrap ips-standdown --resume --apply is the way back, then hps-state thaw", verb => \@apply, out => $r->{out}, refused => $r->{rc} == 3 ) if $r->{rc} != 0;
        $self->fail_step( "the stand-down did not say 'IPS-STANDDOWN done:'", verb => \@apply, out => $r->{out} ) unless $r->{out} =~ /^IPS-STANDDOWN done:/m;
        push @did, 'frozen, pushed, stood down';
    }
    else { push @did, 'already stood down' }
    $self->{ctx}{moved} = 1;
    # from here every verb goes through the operator API, to the service address
    my @probe = $self->op_cmd( '--timeout', 20, 'hps-ips-check' );
    my $last;
    my $up = $self->wait_until( $self->{wait_takeover}, sub { $last = $self->run_verb( \@probe ); return ( $last->{rc} == 0, 'hps-op exit ' . $last->{rc} . ': ' . tail( $last->{out}, 1 ) ) },
        "a layer host to answer on $addr" );
    $self->fail_step( "after $self->{wait_takeover} seconds no boot server answers on $addr through the operator API. This boot server is stood down and the state is frozen. "
        . 'The way back, in this container: hps-bootstrap ips-standdown --resume --apply, then hps-state thaw. The launch does not run them. '
        . 'First look at the layer hosts: hps-bootstrap ips-float HOST and hps-bootstrap ips-status HOST', verb => \@probe, out => $last->{out} ) unless $up;
    my @thaw = $self->op_cmd( 'hps-state', 'thaw' );
    my $r = $self->run_verb( \@thaw );
    $self->fail_step( "the thaw of the new boot server failed (exit $r->{rc}). Run it again: " . cmdline( 'hps-op', '--cred', $file, 'hps-state', 'thaw' ), verb => \@thaw, out => $r->{out} ) if $r->{rc} != 0;
    $self->fail_step( 'hps-state thaw did not say that the state is thawed', verb => \@thaw, out => $r->{out} ) unless $r->{out} =~ /^hps-state: (?:thawed;|not frozen)/m;
    push @did, "the boot server answers on $addr", 'thawed';
    return { status => 'ok', detail => join( '; ', @did ) };
}

# step 20 (float): through the operator API: exactly one layer host is active, the others are warm and ready
sub step_float {
    my ($self) = @_;
    my $p = $self->stage3_plan;
    return $self->stage3_skipped($p) if $p->{skip};
    my @names = $self->stage3_names($p);
    if ( $self->{dry_run} ) {
        $self->note( 'would run: ' . cmdline( $self->op_cmd( 'hps-bootstrap', 'ips-float', $_ ) ) . ' and ' . cmdline( $self->op_cmd( 'hps-bootstrap', 'ips-status', $_ ) ) ) for @names;
        return { status => 'ok', detail => 'dry run: reads through the operator API only after the move' };
    }
    my ( %f, @bad );
    my $check = sub {
        %f  = ();
        @bad = ();
        my @active;
        for my $n (@names) {
            my $x = $self->float_read( $n, op => 1 );
            $f{$n} = $x;
            if ( $x->{rc} != 0 ) { push @bad, "$n: ips-float exit $x->{rc}"; next }
            if ( $x->{role} eq 'active' ) { push @active, $n; next }
            push @bad, "$n: role " . ( $x->{role} || '?' ) . ( $x->{role} eq 'warm' ? ', ' . ( $x->{ready} ? 'ready' : join( '; ', @{ $x->{missing} } ) || 'not ready' ) : q{} ) unless $x->{role} eq 'warm' && $x->{ready};
        }
        unshift @bad, ( @active ? 'more than one boot server is active: ' . join( ', ', @active ) : 'no layer host is active' ) if @active != 1;
        $f{_active} = \@active;
        return ( !@bad, join( ' | ', @bad ) );
    };
    my $ok = $self->wait_until( $self->{wait_warm}, $check, 'one active and the others warm and ready' );
    $self->fail_step( "after $self->{wait_warm} seconds the float is not as it should be: " . join( ' | ', @bad ) . '. Read hps-op --cred ' . $self->cred_file . ' hps-bootstrap ips-float HOST', out => join( "\n", @bad ) ) unless $ok;
    my ($active) = @{ $f{_active} };
    my @warm = grep { $_ ne $active } @names;
    # a host that lost the election can be warm while its unit retries: it is a warning, with its remedy
    for my $n (@warm) {
        my $s = $self->run_verb( [ $self->op_cmd( 'hps-bootstrap', 'ips-status', $n ) ] );
        my ( $st, $restarts ) = $s->{out} =~ /^unit: hps-ips\.service (\S+)(?: restarts (\d+))?/m;
        next unless defined $st && $st eq 'activating';
        $self->tell( "warning: $n is role warm and its unit hps-ips.service is activating" . ( defined $restarts ? " (restarts $restarts)" : q{} ) . ": it lost the election and retries. Remedy: restart $n (an old layer bundle has this fault; the float daemon of this release stops the unit)" );
    }
    $self->{ctx}{float} = { active => $active, warm => \@warm };
    return { status => 'ok', detail => "active $active; warm " . join( ', ', @warm ) };
}

# step 21: where the cluster stands, and what is left for a person
sub step_report {
    my ($self) = @_;
    my $p     = $self->stage3_plan;
    my $moved = !$p->{skip} && ( $self->{ctx}{moved} || ( ref $self->{state} eq 'HASH' && ref $self->{state}{steps}{19} eq 'HASH' && $self->{state}{steps}{19}{status} eq 'ok' ) ) ? 1 : 0;
    my $file  = $self->cred_file;
    $moved = 0 if $moved && !-f $file && !$self->{dry_run};
    my @calls = ( [ 'hps-onboard', 'list', '--all' ], [ 'hps-issues', 'list' ] );
    my @lines;
    for my $argv (@calls) {
        my $r = $self->run_verb( $moved ? [ $self->op_cmd( @{$argv} ) ] : $argv );
        push @lines, "$argv->[0] $argv->[1]" . ( $argv->[2] ? " $argv->[2]" : q{} ) . ( $r->{rc} == 0 ? ':' : " (exit $r->{rc}):" );
        push @lines, map { "  $_" } split /\n/, $r->{out};
    }
    if ( $self->{dry_run} ) { push @lines, 'hps-ips-check: not run in a dry run (it writes its result file)' }
    else {
        my $r = $self->run_verb( $moved ? [ $self->op_cmd('hps-ips-check') ] : ['hps-ips-check'] );
        my ($sum) = $r->{out} =~ /^(summary: .*)$/m;
        push @lines, 'hps-ips-check: ' . ( $sum // "no summary line (exit $r->{rc})" );
    }
    my @layers = $self->layer_hosts;
    if (@layers) {
        push @lines, 'Storage-class machines (stage 2):';
        for my $h (@layers) {
            my $vmhost = $moved ? undef : $self->vm_hostname($h);    # a moved launch reads the registry through the operator API only
            push @lines, sprintf( '  layer host %s (%s, %s): storage host VM %s%s, pool %s',
                $self->layer_name($h), $h->{mac}, $h->{address} // 'no address', $self->vm_name_of($h), defined $vmhost ? " ($vmhost)" : ( $moved ? q{} : ' (not named yet)' ), $self->pool_of($h) );
        }
    }
    if ($moved) {
        my @names = $self->stage3_names($p);
        my ( %role, @act );
        for my $n (@names) {
            my $f = $self->{dry_run} ? { role => '?' } : $self->float_read( $n, op => 1 );
            $role{$n} = $f->{role} || '?';
            push @act, $n if $role{$n} eq 'active';
        }
        push @lines, 'The boot server (stage 3):',
            '  active: ' . ( @act ? join( ', ', @act ) : 'none read' ),
            '  warm: ' . ( join( ', ', grep { $role{$_} eq 'warm' } @names ) || 'none read' ),
            "  service address: $p->{address}",
            "  operator credential file: $file",
            "  reach the boot server from this machine: hps-op --cred $file TOOL [ARGUMENT ...]; this container stays stood down as that place",
            "  HPS Console in a browser: https://$p->{address}:8017, account hpsconsole; the password is the one of this boot server (its hash moved with the state); a new one: hps-op --cred $file hps-console-password-reset";
    }
    push @lines, 'What is left for a person:';
    if ($moved) {
        push @lines,
            '  a fallback key server for the state volumes: a machine that is not a layer host (launch.key_server, hps-key-servers), so that the volumes open when both layer hosts start together',
            '  the takeover test: power off the active layer host and check that another answers on the service address (hps-op --cred ' . $file . ' hps-ips-check)';
    }
    else {
        push @lines, $p->{skip} ? "  stage 3: skipped ($p->{skip})" : '  stage 3: the boot server has not been moved yet: run the launch again (steps operator, warm, cutover, float)',
            '  meanwhile: look at the cluster under Manage and status, and keep this boot server running';
    }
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

# migrate_state(STATE): the record of an earlier launch (version 1: 11 steps, the tenth `stage2`; version 2: 17 steps, the seventeenth `report`)
# holds steps whose number now names another step. Those records are dropped, so that the steps run, and a launch that was finished is not
# finished any more.
sub migrate_state {
    my ( $self, $state ) = @_;
    my %name = map { $_->[0] => $_->[1] } @STEPS;
    my @stale = sort { $a <=> $b } grep { my $r = $state->{steps}{$_}; ref $r eq 'HASH' && defined $r->{name} && ( $name{$_} // q{} ) ne $r->{name} } keys %{ $state->{steps} };
    return unless @stale;
    my $old = join ', ', map { "step $_ $state->{steps}{$_}{name}" } @stale;
    delete @{ $state->{steps} }{@stale};
    $state->{finished} = 0;
    $self->say_line("the record is of an earlier launch with other steps ($old): those steps are run again, the steps of the record that are still the same are not");
    return;
}

sub clear_state {
    my ($self) = @_;
    my $p = $self->state_path;
    unlink $p if -f $p;
    return;
}

#--- the run ------------------------------------------------------------------------------------------------------------------------

# cluster_digest(DEF): the digest of the keys of the cluster of a file (not its machines, not its launch keys)
sub cluster_digest {
    my ($def) = @_;
    my $c = $def->{cluster} // {};
    return Digest::SHA::sha256_hex( join( "\n", map { "$_=$c->{$_}" } sort keys %{$c} ) );
}

# cluster_key_digests(DEF): { KEY => digest of its value }, kept in the record so that a refusal can name the keys that changed (no value is kept)
sub cluster_key_digests {
    my ($def) = @_;
    my $c = $def->{cluster} // {};
    return { map { $_ => Digest::SHA::sha256_hex( $c->{$_} ) } keys %{$c} };
}

# changed_cluster_keys(STATE): the keys of the cluster whose value differs from the record's (empty when the record does not hold them)
sub changed_cluster_keys {
    my ( $self, $state ) = @_;
    my $was = $state->{cluster_keys};
    return unless ref $was eq 'HASH';
    my $now = cluster_key_digests( $self->{def} );
    my %all = map { $_ => 1 } keys %{$was}, keys %{$now};
    return sort grep { ( $was->{$_} // q{} ) ne ( $now->{$_} // q{} ) } keys %all;
}

# superseded(STATE): true when the changed file may replace the record. The record was made from a file that listed no machine (the
# cluster alone was defined), nothing failed in it, its cluster keys are those of this file, and this file lists machines. A record
# that does not hold the number of machines or the digest of the cluster keys (an earlier record) is never superseded.
sub superseded {
    my ( $self, $state ) = @_;
    my $def = $self->{def};
    return 0 unless $state && ref $state->{steps} eq 'HASH';
    return 0 unless defined $state->{hosts} && $state->{hosts} == 0 && defined $state->{cluster_digest};
    return 0 unless $state->{cluster_digest} eq cluster_digest($def);
    return 0 if grep { ( $_->{status} // q{} ) eq 'failed' } values %{ $state->{steps} };
    return scalar @{ $def->{hosts} } > 0 ? 1 : 0;
}

# _changed_keys_text(KEYS): ' (the cluster key changed: KEY)' for the refusal and for Progress, or '' when no key is known
sub _changed_keys_text {
    my @keys = @_;
    return q{} unless @keys;
    return ' (the cluster ' . ( @keys == 1 ? 'key' : 'keys' ) . ' changed: ' . join( ', ', @keys ) . ')';
}

# refusal(STATE, %o): the text of the reason a launch is not started (nothing to continue, the file changed since the record), or undef
sub refusal {
    my ( $self, $state, %o ) = @_;
    my $def = $self->{def};
    return if $o{restart} || $o{check_only};
    if ( $o{continue} && ( !$state || $state->{finished} ) ) {
        return 'no unfinished launch is recorded for the cluster ' . $def->{cluster}{name} . ' (' . $self->state_path . '): run the launch without --continue';
    }
    if ( $state && defined $state->{digest} && defined $def->{digest} && $state->{digest} ne $def->{digest} && !defined $o{from} && !$self->superseded($state) ) {
        my $named = _changed_keys_text( $self->changed_cluster_keys($state) );
        return 'the file has changed since the launch that is recorded (' . $self->state_path . ")$named: --restart discards the record and starts again; --from-step N runs from a step on";
    }
    return;
}

# run(%o): from, to, restart, continue; the exit code. Prints one line per step. One launch of a cluster runs at a time: a launch that
# writes holds the lock file LAUNCH_DIR/NAME.lock until it ends (the system drops it when the process ends, however it ends).
sub run {
    my ( $self, %o ) = @_;
    my $took = 0;
    unless ( $self->{dry_run} || $o{check_only} || $self->{lock_fh} ) {
        if ( !$self->acquire_lock ) {
            my ($pid) = $self->lock_holder;
            $self->say_line( 'a launch of the cluster ' . $self->{def}{cluster}{name} . ' is already running' . ( $pid ? " (process $pid)" : q{} ) . ': two launches of one cluster are never run together; its progress is in ' . $self->log_path );
            return $self->finish( [], $EXIT{refused}, 'refused', undef );
        }
        $took = 1;
    }
    my $rc = eval { $self->_run(%o) };
    my $err = $@;
    $self->release_lock if $took;
    die $err if $err;
    return $rc;
}

sub _run {
    my ( $self, %o ) = @_;
    my ( $from, $to ) = ( $o{from} // 1, $o{to} // scalar @STEPS );
    for my $x ( \$from, \$to ) {
        my $n = ${$x} =~ /\A0\z/ ? 0 : step_number( ${$x} );    # --to 0: no step (the tests use it to make the record's directory)
        croak "not a step: ${$x}\n" unless defined $n;
        ${$x} = $n;
    }
    my $def = $self->{def};
    my $state;
    my @out;
    $self->{check_only} = $o{check_only} ? 1 : 0;
    $self->clear_state if $o{restart} && !$self->{dry_run} && !$self->{check_only};
    unless ( $o{restart} || $self->{check_only} ) {
        $state = $self->load_state;
        $self->migrate_state($state) if $state;
        if ( my $why = $self->refusal( $state, %o ) ) {
            $self->say_line($why);
            return $self->finish( [], $EXIT{refused}, 'refused', undef );
        }
        if ( $state && !defined $o{from} && ( $state->{digest} // q{} ) ne ( $def->{digest} // q{} ) && $self->superseded($state) ) {
            $self->say_line('the recorded launch defined the cluster only; this launch goes on with the machines now in the file');
            $state = undef;
            $self->clear_state unless $self->{dry_run};
        }
    }
    $state ||= { version => 3, name => $def->{cluster}{name}, digest => $def->{digest}, steps => {}, started => $self->stamp };
    delete $state->{running};
    $state->{digest} = $def->{digest};
    $state->{hosts} = scalar @{ $def->{hosts} };
    $state->{cluster_digest} = cluster_digest($def);
    $state->{cluster_keys}   = cluster_key_digests($def);
    $state->{version} = 3;
    $self->{state} = $state;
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
            # a container that was restarted since leaves a window in which the record says the services were started and nothing answers
            # (not once the cutover was begun: this boot server is stood down and does not answer then)
            if ( $n == 3 && $to > 3 && !$self->{check_only} && !$state->{steps}{19} ) {
                my $f = $self->services_still_answer;
                %res = ( %res, status => 'failed', detail => $f->{detail}, verb => $f->{verb}, out => $f->{out}, refused => 0 ) if $f;
                $res{seconds} = $self->{now}->() - $t0;
            }
        }
        else {
            # the step that runs now is in the record, so that Progress shows it while the launch runs
            $state->{running} = { n => $n, name => $name, since => $self->stamp };
            $self->save_state($state);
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
        delete $state->{running};
        # the record is written after every step (temp file and rename), not only at the end: Progress reads it while the launch runs
        $self->save_state($state);
        if ( $res{status} eq 'failed' ) {
            $failed = \%res;
            $code = $res{refused} ? $EXIT{refused} : $EXIT{failed};
            last;
        }
        last if $self->{check_only};
    }
    delete $state->{running};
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
    write_definition_file( $path, @o );
    return $n;
}

# write_definition_file(PATH, LINES): the one writer of a definition file, for save and define: mode 0600, a temporary file and a rename
sub write_definition_file {
    my ( $path, @o ) = @_;
    my $tmp = "$path.tmp.$$";
    open( my $fh, '>', $tmp ) or croak "cannot write $tmp: $!\n";
    chmod 0600, $tmp;
    print {$fh} join( "\n", @o ), "\n";
    close $fh or croak "cannot write $tmp: $!\n";
    rename $tmp, $path or croak "cannot write $path: $!\n";
    return;
}

#--- defining a cluster from a few decisions ----------------------------------------------------------------------------------------

our %CLASS_ROLE = ( compute => 'tch', storage => 'sch-layer', ignore => 'ignore' );    # the class a person chooses, the role it becomes
# the defaults of the launch keys, written as commented lines the person can take up
my @LAUNCH_DEFAULTS = (
    [ 'launch.wait_audit_seconds', $DEFAULT_WAIT,      'seconds to wait for the listed machines to appear and be audited (1 to 86400)' ],
    [ 'launch.wait_pair_seconds',  $DEFAULT_WAIT,      'seconds to wait for the assigned machines to pair' ],
    [ 'launch.wait_deploy_boot',   $DEFAULT_WAIT,      'seconds to wait for a storage-class machine to boot the deploy image and pair' ],
    [ 'launch.wait_disk_boot',     $DEFAULT_WAIT,      'seconds to wait for a storage-class machine to run from its disk' ],
    [ 'launch.wait_vm',            $DEFAULT_WAIT_VM,   'seconds to wait for each storage host VM to be offered, audited and paired' ],
    [ 'launch.move',               'yes',              'yes: the boot server moves to the storage-class machines (needs two of them and the service address); no: it stays here' ],
    [ 'launch.operator_credential', '/srv/operator/NAME-launch.cred', 'the file the launch keeps its operator credential in (never printed or recorded)' ],
    [ 'launch.boot_bridge',        'br-prov',          'the bridge the boot server runs on at the storage-class machines' ],
    [ 'launch.ips_image_archive',  q{},                'the id (hexadecimal) of the boot server image archive sent to the storage-class machines; default the newest' ],
    [ 'launch.wait_services',      180,                'seconds to wait for the services to answer when the record says they were started' ],
    [ 'launch.wait_warm',          $DEFAULT_WAIT_WARM, 'seconds to wait for every storage-class machine to be warm and ready' ],
    [ 'launch.wait_takeover',      $DEFAULT_WAIT_TAKEOVER, 'seconds to wait for a storage-class machine to answer on the service address after the stand-down' ],
    [ 'launch.key_server_port',    7500,               'the port the storage-class machines are key servers on (1024 to 65535)' ],
);

# render_definition(%spec): the lines of a definition file from the decisions of a person.
#   cluster  => { KEY => VALUE }   keys of @CLUSTER_KEYS; a key that is given is written, the others stay as commented defaults
#   pool     => NAME               written for each storage-class machine when it is not the cluster name
#   machines => [ { mac, class (compute|storage|ignore), name, address } ]
sub render_definition {
    my (%s) = @_;
    my %c = %{ $s{cluster} // {} };
    for my $k ( keys %c ) { croak "not a key of the cluster: $k\n" unless grep { $_ eq $k } @CLUSTER_KEYS }
    my @m = @{ $s{machines} // [] };
    my @o = (
        '# A cluster definition file for hps-cluster-launch (docs/CLUSTER-LAUNCH.md), written by the HPS Console: Define and launch a cluster.',
        '#',
        '# One key = value per line, no quoting. A line that starts with # is a comment; an empty value is no answer.',
        '# Edit it with any editor, then run Check the plan. A line that starts with # shows the product\'s default: remove the # to change it.',
        '# Defining again writes this file anew and keeps the old one as NAME.conf.previous. The settings of the old file that the form does not ask (the launch.* lines, the other cluster keys, the lines of a machine that is still listed) are carried over as they were.',
        q{},
        '# ---- the cluster ----------------------------------------------------------------------------------',
    );
    my %say = (
        name => 'the cluster name: letters, digits and single hyphens',
        description => 'what the cluster is called in text; empty: the name',
        dns_domain => 'the DNS domain of the cluster',
        interface => 'the interface of this machine that faces the hardware; the boot server address and the network are read from it',
        service_address => 'the address the boot server answers on. It moves with the boot server to the storage-class machines. It is free, inside the network, not the interface\'s own address and outside the DHCP range. Empty: the interface\'s own address, which cannot move',
        dhcp_range_size => 'the number of DHCP addresses: the last addresses of the network',
        dhcp_range => 'an explicit range START-END, in place of the size',
        storage_network => 'the storage network A.B.0.0/N, or none',
        storage_count => 'how many storage networks, 1 to 10',
        start_services => 'yes or no: start the services after creating the cluster (the launch always starts them)',
        onboard_new_machines => 'offer: an unknown machine waits to be adopted or ignored; audit: it is audited at once',
        audit_max_concurrent => 'how many audits run at once, 0 to 1000 (0: no limit)',
    );
    my %default = ( dns_domain => 'cluster.local', dhcp_range_size => 100, storage_network => '10.31.0.0/24', storage_count => 1, start_services => 'yes',
        onboard_new_machines => 'offer', audit_max_concurrent => 5, description => q{} );
    $say{network} = 'the network A.B.C.0/N, in place of reading it from the interface (with ips_ip)';
    $say{ips_ip}  = 'the interface\'s own address, with network';
    for my $k (qw(name description dns_domain interface network ips_ip service_address dhcp_range_size dhcp_range storage_network storage_count start_services onboard_new_machines audit_max_concurrent)) {
        push @o, "# $say{$k}";
        if ( defined $c{$k} && length $c{$k} ) {
            croak "the value of $k has a line break\n" if $c{$k} =~ /[\r\n]/;
            push @o, "$k = $c{$k}";
        }
        else { push @o, "# $k = " . ( $default{$k} // q{} ) }
    }
    my %l = %{ $s{launch} // {} };    # carried launch lines: KEY => [ VALUE, ... ]
    push @o, q{}, '# ---- the launch ----------------------------------------------------------------------------------', '# which offered machines the launch adopts: listed (those below), all or none; default listed', 'adopt = ' . ( $l{adopt} ? $l{adopt}[-1] : 'listed' );
    for my $d (@LAUNCH_DEFAULTS) {
        push @o, "# $d->[2]";
        push @o, $l{ $d->[0] } ? ( map { "$d->[0] = $_" } @{ $l{ $d->[0] } } ) : "# $d->[0] = $d->[1]";
    }
    push @o, '# a key server for the state volumes that is not a storage-class machine: http://ADDRESS:PORT, several separated by spaces';
    push @o, $l{'launch.key_server'} ? ( map { "launch.key_server = $_" } @{ $l{'launch.key_server'} } ) : '# launch.key_server = http://ADDRESS:7500';
    push @o, q{}, '# ---- the machines ----------------------------------------------------------------------------------',
        '# roles: tch (compute-class), sch-layer (storage-class: a boot disk and data disks, a storage host VM and a pool), ignore (the cluster sends it to its own disk)',
        '# a machine that is not listed here is left alone by the launch (adopt = listed)';
    my $stor = scalar grep { $_->{class} eq 'storage' } @m;
    push @o, '# one storage-class machine alone needs launch.key_server above: a machine is never its own key server' if $stor == 1;
    my $n = 0;
    for my $h (@m) {
        my $role = $h->{role_keep} // $CLASS_ROLE{ $h->{class} // q{} } // croak "not a class of machine (compute, storage, ignore): " . ( $h->{class} // q{} ) . "\n";
        $n++;
        push @o, q{}, "host.$n.mac = " . mac_colon( $h->{mac} ), "host.$n.role = $role";
        my %keep;    # the fields a person set by hand and the file still holds: they win over what is derived here
        my @keep_order;
        for my $kv ( @{ $h->{keep} // [] } ) { push @keep_order, $kv->[0] unless exists $keep{ $kv->[0] }; $keep{ $kv->[0] } = $kv->[1] }
        my %done;
        if ( $role eq 'sch-layer' ) {
            my $name = $keep{name} // $h->{name};
            push @o, "host.$n.name = $name" if defined $name && length $name;
            my $addr = $keep{address} // $h->{address};
            push @o, defined $addr && length $addr ? "host.$n.address = $addr" : "# host.$n.address = (required: an address of the cluster network that no other machine holds)";
            push @o, '# disks: by-id names, or the words largest and other; default: the boot disk is the largest disk and the data disks are the rest';
            push @o, defined $keep{boot_disk} ? "host.$n.boot_disk = $keep{boot_disk}" : "# host.$n.boot_disk = other";
            push @o, defined $keep{data_disk} ? "host.$n.data_disk = $keep{data_disk}" : "# host.$n.data_disk = largest";
            my $pool = $keep{pool} // $s{pool};
            push @o, defined $pool && length $pool && $pool ne ( $c{name} // q{} ) ? "host.$n.pool = $pool" : '# host.' . $n . '.pool = ' . ( $c{name} // 'NAME' );
            $done{$_} = 1 for qw(name address boot_disk data_disk pool);
        }
        for my $f (@keep_order) { push @o, "host.$n.$f = $keep{$f}" unless $done{$f} }
    }
    return map { ( my $l = $_ ) =~ s/\s+\z//; $l } @o;
}

# define_file(PATH, %spec): writes the definition file of the decisions in %spec (render_definition), or dies without writing when the text is not a file
# parse_text accepts. An existing file is kept as PATH.previous. Gives the number of machines.
sub define_file {
    my ( $path, %s ) = @_;
    croak "$path is a directory\n" if -d $path;
    my @notes;
    @notes = carry_over( $path, \%s ) if -f $path;
    my @o = render_definition(%s);
    my ( undef, $err ) = parse_text( join( "\n", @o ) . "\n", $path );
    croak join( "\n", @{$err} ) . "\n" if @{$err};
    if ( -e $path ) {
        require File::Copy;
        File::Copy::copy( $path, "$path.previous" ) or croak "cannot keep the old file as $path.previous: $!\n";
        chmod 0600, "$path.previous";
    }
    write_definition_file( $path, @o );
    return wantarray ? ( scalar @{ $s{machines} // [] }, \@notes ) : scalar @{ $s{machines} // [] };
}

# the keys of the cluster the Define form itself asks: a value the form gives takes the place of the file's, and one it leaves empty is dropped
my %FORM_CLUSTER = map { $_ => 1 } qw(name dns_domain interface service_address dhcp_range_size storage_network);

# read_kept(PATH): what an existing file holds uncommented: { cluster => {K=>V}, launch => [[K,V]...], hosts => {MAC => {n, role, fields => [[F,V]...]}}, bad => [TEXT] }
sub read_kept {
    my ($path) = @_;
    croak "$path is larger than $MAX_FILE bytes\n" if -s $path > $MAX_FILE;
    open( my $fh, '<', $path ) or croak "cannot read $path: $!\n";
    my $text = do { local $/; <$fh> };
    close $fh;
    my %k = ( cluster => {}, launch => [], hosts => {}, bad => [] );
    my ( %grp, @order );
    my $n = 0;
    for my $raw ( split /\n/, $text // q{} ) {
        $n++;
        ( my $l = $raw ) =~ s/\r\z//;
        next if $l =~ /\A\s*(?:#.*)?\z/;
        unless ( $l =~ /\A\s*([A-Za-z_][A-Za-z0-9_.]*)\s*=\s*(.*?)\s*\z/ ) { push @{ $k{bad} }, "line $n (not a key = value line)"; next }
        my ( $key, $v ) = ( $1, $2 );
        next unless length $v;    # an empty value is no answer: nothing to keep
        if ( $key =~ /\Ahost\.([0-9]+)\.([a-z_]+)\z/ ) {
            my ( $hn, $f ) = ( $1 + 0, $2 );
            unless ( $HOST_RULE{$f} && $hn >= 1 ) { push @{ $k{bad} }, "line $n ($key is not a field of a host)"; next }
            push @order, $hn unless $grp{$hn};
            $grp{$hn} ||= { n => $hn, fields => [] };
            if    ( $f eq 'mac' )  { $grp{$hn}{mac} = mac_key($v) }
            elsif ( $f eq 'role' ) { $grp{$hn}{role} = $v }
            else                   { push @{ $grp{$hn}{fields} }, [ $f, $v ] }
        }
        elsif ( grep { $_ eq $key } @LAUNCH_KEYS ) { push @{ $k{launch} }, [ $key, $v ] }
        elsif ( grep { $_ eq $key } @CLUSTER_KEYS ) { $k{cluster}{$key} = $v }
        else { push @{ $k{bad} }, "line $n ($key is not a key of the definition file)" }
    }
    $k{hosts}{ $grp{$_}{mac} } = $grp{$_} for grep { defined $grp{$_}{mac} && length $grp{$_}{mac} } @order;
    return \%k;
}

# carry_over(PATH, \%SPEC): the settings an existing file holds that the Define form does not ask are put into the spec, so that the new file
# has them as they were; gives the lines that say what was kept and what was dropped. A key of the cluster the form asks takes the form's value.
sub carry_over {
    my ( $path, $s ) = @_;
    my $old = read_kept($path);
    my @notes;
    my %c = %{ $s->{cluster} // {} };
    for my $k (@CLUSTER_KEYS) {
        next unless defined $old->{cluster}{$k};
        if ( $FORM_CLUSTER{$k} ) {
            push @notes, "dropped from the file: $k = $old->{cluster}{$k} (the form gives no value for it)" unless defined $c{$k} && length $c{$k};
            next;
        }
        next if defined $c{$k} && length $c{$k};
        $c{$k} = $old->{cluster}{$k};
        push @notes, "kept from the file: $k = $c{$k}";
    }
    $s->{cluster} = \%c;
    my %l;
    for my $kv ( @{ $old->{launch} } ) {
        push @{ $l{ $kv->[0] } }, $kv->[1];
        push @notes, "kept from the file: $kv->[0] = $kv->[1]" unless $kv->[0] eq 'adopt' && $kv->[1] eq 'listed';
    }
    $s->{launch} = \%l;
    my ($old_pool) = map { $_->[1] } grep { $_->[0] eq 'pool' } map { @{ $_->{fields} } } sort { $a->{n} <=> $b->{n} } grep { ( $_->{role} // q{} ) eq 'sch-layer' } values %{ $old->{hosts} };
    my $pool_changed = defined $s->{pool} && length $s->{pool} && defined $old_pool && $s->{pool} ne $old_pool;
    my %listed;
    my $n = 0;
    for my $h ( @{ $s->{machines} // [] } ) {
        $n++;
        my $mac = mac_key( $h->{mac} );
        $listed{$mac} = 1;
        my $o = $old->{hosts}{$mac} or next;
        my $role = $CLASS_ROLE{ $h->{class} // q{} } // next;
        if ( $h->{class} eq 'compute' && ( $o->{role} // q{} ) =~ /\A(?:cnh|bld)\z/ ) {
            $h->{role_keep} = $o->{role};
            $role = $o->{role};
            push @notes, "kept from the file: host.$n.role = $role (machine " . mac_colon($mac) . ')';
        }
        my @keep;
        for my $kv ( @{ $o->{fields} } ) {
            my ( $f, $v ) = @{$kv};
            my $where = "host.$n.$f = $v (machine " . mac_colon($mac) . ')';
            if ( ( grep { $_ eq $f } @STAGE2_FIELDS ) && $role ne 'sch-layer' ) { push @notes, "dropped from the file: $where: the machine is not storage-class now"; next }
            if ( ( $f eq 'profile' || $f eq 'os' ) && $role eq 'ignore' ) { push @notes, "dropped from the file: $where: an ignored machine has none"; next }
            if ( $f eq 'pool' && $pool_changed ) { push @notes, "dropped from the file: $where: the form's Pool answer changed, so the form's value is used"; next }
            push @keep, $kv;
            my $derived = $f eq 'name' ? $h->{name} : $f eq 'address' ? $h->{address} : $f eq 'pool' ? ( $s->{pool} // $c{name} ) : undef;
            push @notes, "kept from the file: $where" unless defined $derived && $derived eq $v;
        }
        $h->{keep} = \@keep;
    }
    for my $mac ( sort { $old->{hosts}{$a}{n} <=> $old->{hosts}{$b}{n} } keys %{ $old->{hosts} } ) {
        next if $listed{$mac};
        my $o = $old->{hosts}{$mac};
        my $what = join ', ', map { "host.$o->{n}.$_->[0] = $_->[1]" } ( [ role => $o->{role} // q{} ], @{ $o->{fields} } );
        push @notes, 'dropped from the file: host.' . $o->{n} . ' (machine ' . mac_colon($mac) . ') is no longer listed: ' . $what;
    }
    push @notes, map { "dropped from the file: $_" } @{ $old->{bad} };
    return @notes;
}

#--- one launch at a time, in the background, and its progress ------------------------------------------------------------------------

sub record_file { my ( $base, $name, $ext ) = @_; return "$base/launch/$name.$ext" }
sub lock_path   { my ($self) = @_; return record_file( $self->{config_base}, $self->{def}{cluster}{name}, 'lock' ) }
sub log_path    { my ($self) = @_; return record_file( $self->{config_base}, $self->{def}{cluster}{name}, 'log' ) }

# acquire_lock(): true when this process now holds the lock of the cluster's launch; false when another process does
sub acquire_lock {
    my ($self) = @_;
    return 1 if $self->{lock_fh};
    my $p   = $self->lock_path;
    my $dir = dirname($p);
    unless ( -d $dir ) {
        require File::Path;
        File::Path::make_path( $dir, { mode => 0750 } );
    }
    sysopen( my $fh, $p, O_RDWR | O_CREAT, 0600 ) or croak "cannot open the lock $p: $!\n";
    unless ( flock( $fh, LOCK_EX | LOCK_NB ) ) { close $fh; return 0 }
    $self->{lock_fh} = $fh;
    $self->write_lock_pid;
    return 1;
}

sub write_lock_pid {
    my ($self) = @_;
    my $fh = $self->{lock_fh} or return;
    truncate $fh, 0;
    seek $fh, 0, 0;
    my $old = select $fh;
    local $| = 1;
    print {$fh} "$$\n";
    select $old;
    return;
}

# release_lock(): closes this process's handle (the lock is the open file; it is never unlocked, as a forked child shares it)
sub release_lock {
    my ($self) = @_;
    close delete $self->{lock_fh} if $self->{lock_fh};
    return;
}

# lock_holder(): ( PID or '?' ) when another process holds the lock of this cluster's launch, else the empty list
sub lock_holder { my ($self) = @_; return lock_held( $self->{config_base}, $self->{def}{cluster}{name} ) }

sub lock_held {
    my ( $base, $name ) = @_;
    my $p = record_file( $base, $name, 'lock' );
    return unless -f $p;
    open( my $fh, '<', $p ) or return;
    if ( flock( $fh, LOCK_SH | LOCK_NB ) ) { close $fh; return }
    my $pid = <$fh>;
    close $fh;
    $pid = defined $pid && $pid =~ /\A([0-9]+)\s*\z/ ? $1 : '?';
    return ($pid);
}

# detach(%o): starts the launch (run with %o) as a process of its own, in a session of its own, with its output in the log of the cluster
# (LAUNCH_DIR/NAME.log), and gives back at once: 0 started, 3 refused (a launch is running, or run would refuse it)
sub detach {
    my ( $self, %o ) = @_;
    my $name = $self->{def}{cluster}{name};
    my $recorded = $self->load_state;
    if ( my $why = $self->refusal( $recorded, %o ) ) { $self->say_line($why); return $EXIT{refused} }
    unless ( $self->acquire_lock ) {
        my ($pid) = $self->lock_holder;
        $self->say_line( "a launch of the cluster $name is already running" . ( $pid ? " (process $pid)" : q{} ) . ': it is not started a second time. Progress shows where it is.' );
        return $EXIT{refused};
    }
    my $log = $self->log_path;
    open( my $lf, $o{restart} ? '>' : '>>', $log ) or do { $self->release_lock; croak "cannot write the log $log: $!\n" };
    chmod 0600, $log;
    my $old = select $lf;
    $| = 1;
    select $old;
    print {$lf} '=== launch ', ( $o{restart} ? 'restarted' : 'started' ), ' ', $self->stamp, ' ===', "\n";
    my $pid = fork;
    unless ( defined $pid ) { my $e = $!; $self->release_lock; croak "cannot start the launch: $e\n" }
    if ($pid) {
        close $lf;
        $self->say_line("launch of the cluster $name started in the background (process $pid); its output is in $log");
        return $EXIT{done};
    }
    require POSIX;
    POSIX::setsid();
    $SIG{HUP}  = 'IGNORE';
    $SIG{PIPE} = 'IGNORE';
    open( STDIN, '<', '/dev/null' ) or POSIX::_exit(70);
    open( STDOUT, '>&', $lf ) or POSIX::_exit(70);
    open( STDERR, '>&', $lf ) or POSIX::_exit(70);
    close $lf;
    $| = 1;
    $self->{out} = \*STDOUT;
    $self->write_lock_pid;
    my $rc = eval { $self->run(%o) };
    print STDOUT "internal error: $@" unless defined $rc;
    POSIX::_exit( defined $rc ? $rc : 1 );
}

# redact(TEXT): a value that follows a word that names a secret is not shown
sub redact {
    my ($t) = @_;
    $t =~ s/\b((?:pass(?:word|wd)?|token|secret|credential|cred)\w*\s*[=:]\s*)\S+/$1***/gi;
    return $t;
}

sub tail_lines {
    my ( $path, $n, $bytes ) = @_;
    return unless -f $path;
    open( my $fh, '<', $path ) or return;
    my $size = -s $fh;
    seek $fh, ( $size > $bytes ? $size - $bytes : 0 ), 0;
    my @l = <$fh>;
    close $fh;
    shift @l if $size > $bytes && @l;
    chomp @l;
    return @l > $n ? @l[ -$n .. -1 ] : @l;
}

# status_report(DEF, %o): the text of the progress of the launch of the cluster of DEF: running or ended, the steps of the record, the last
# lines of the log, and, when it stopped at a step, what the launch printed about it. Reads only. o: config_base.
sub status_report {
    my ( $def, %o ) = @_;
    my $base = $o{config_base} // $ENV{HPS_CONFIG_BASE} // '/srv/hps-config';
    my $name = $def->{cluster}{name};
    my ( $rec, $log ) = ( record_file( $base, $name, 'json' ), record_file( $base, $name, 'log' ) );
    my ($pid) = lock_held( $base, $name );
    my $running = defined $pid;
    my $state;
    if ( -f $rec && open( my $fh, '<', $rec ) ) {
        my $t = do { local $/; <$fh> };
        close $fh;
        my $d = eval { JSON::PP->new->decode($t) };
        $state = $d if ref $d eq 'HASH';
    }
    my %rows = ref $state && ref $state->{steps} eq 'HASH' ? %{ $state->{steps} } : ();
    my ($failed) = sort { $a <=> $b } grep { ( $rows{$_}{status} // q{} ) eq 'failed' } keys %rows;
    my @o = ("Launch of the cluster $name");
    my $what;
    if    ($running)                   { $what = "running (process $pid)" }
    elsif ( !$state )                  { $what = 'not started: no launch is recorded' }
    elsif ( $state->{finished} )       { $what = 'ended: finished' }
    elsif ( defined $failed )          { $what = "ended: stopped at step $failed $rows{$failed}{name}" }
    else                               { $what = 'ended without finishing (the process was stopped, or the container restarted)' }
    push @o, "  state     $what";
    push @o, "  started   $state->{started}" if $state && $state->{started};
    push @o, "  updated   $state->{updated}" if $state && $state->{updated};
    push @o, "  file      $def->{path}";
    push @o, "  record    $rec", "  log       $log";
    if ( $state && defined $state->{digest} && defined $def->{digest} && $state->{digest} ne $def->{digest} ) {
        my $obj = bless { def => $def }, __PACKAGE__;
        if ( $obj->superseded($state) ) {
            push @o, '  The recorded launch defined the cluster only. The file now lists machines: Launch goes on with them, from step 1, and replaces the record.';
        }
        else {
            my @keys = $obj->changed_cluster_keys($state);
            push @o, '  The file has changed since the launch that is recorded' . _changed_keys_text(@keys) . ': Launch refuses it. Restart discards the record and starts again.';
        }
    }
    my $run = $running && ref $state && ref $state->{running} eq 'HASH' ? $state->{running} : undef;
    push @o, q{}, 'Steps';
    for my $s (@STEPS) {
        my $r = $rows{ $s->[0] };
        if ( $run && $run->{n} == $s->[0] ) {
            my $since = stamp_epoch( $run->{since} );
            my $line  = sprintf( '  %2d %-11s %-8s', $s->[0], $s->[1], 'running' );
            $line .= ' (for ' . age_text( ( $o{now} // time ) - $since ) . ')' if defined $since;
            push @o, $line;
            next;
        }
        my $line = $r ? sprintf( '  %2d %-11s %-8s', $s->[0], $s->[1], $r->{status} // '?' ) : sprintf( '  %2d %-11s %-8s', $s->[0], $s->[1], 'waiting' );
        if ($r) {
            $line .= " ($r->{seconds}s)" if defined $r->{seconds};
            my $d = $r->{detail} // q{};
            $d = substr( $d, 0, 200 ) . '...' if length $d > 203;
            $line .= " $d" if length $d;
        }
        $line =~ s/\s+\z//;
        push @o, redact($line);
    }
    my @tail = tail_lines( $log, 15, 8192 );
    if (@tail) {
        push @o, q{}, 'The log, the last lines', map { redact("  $_") } @tail;
    }
    elsif ( !-f $log ) { push @o, q{}, 'No log yet.' }
    if ( !$running && defined $failed ) {
        my @all = tail_lines( $log, 400, 65536 );
        my ($at) = grep { $all[$_] =~ /\Astep \Q$failed\E \S+ \.\.\. failed/ } reverse 0 .. $#all;
        if ( defined $at ) {
            my @block = ( $all[$at] );
            for my $l ( @all[ $at + 1 .. $#all ] ) { last unless $l =~ /\A\s/; push @block, $l }
            push @block, grep { /\Alaunch stopped at step / } @all[ $at + 1 .. $#all ];
            push @o, q{}, "What the launch printed at step $failed", map { redact("  $_") } @block;
        }
        else {
            push @o, q{}, "What the record says of step $failed", '  ' . redact( $rows{$failed}{detail} // 'no detail' );
        }
        push @o, q{}, "Launch resumes at step $failed: the steps that finished are not run again. Put the cause right first. Restart discards the record and begins at step 1.";
    }
    elsif ( !$running && $state && defined $state->{hosts} && $state->{hosts} == 0 && $state->{finished} ) {
        push @o, q{}, 'This launch defined the cluster only. Power on the machines, Define the cluster again (it lists them), then Launch: it goes on with the machines from step 1, with no Restart.';
    }
    elsif ( !$running && $state && !$state->{finished} ) {
        push @o, q{}, 'Launch resumes after the last step that finished. Restart discards the record and begins at step 1.';
    }
    return join( "\n", @o ) . "\n";
}

1;
