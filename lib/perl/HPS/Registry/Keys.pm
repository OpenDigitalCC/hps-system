package HPS::Registry::Keys;
# The registry key catalogue: one table, one row per key (or key pattern) the
# code writes. docs/REGISTRY-KEYS.md is generated from it (bin/hps-registry-keys
# --markdown); t/83-registry-keys.t fails when code writes a key that is not
# here, or the document is out of date.
#
# A name with <placeholders> is a pattern: every <...> stands for one or more
# characters of the key (<n> a number, <name> a workload name, ...).
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

# type => what a value of that type is (the registry file is plain JSON; a
# boolean-looking name never holds anything but these forms).
my @TYPES = (
    [ bool    => 'true or false (JSON booleans or the strings true/false), or 1/0' ],
    [ epoch   => 'Unix time in whole seconds, digits only (e.g. 1794321826)' ],
    [ iso8601 => 'ISO 8601 date-time with offset (date -Iseconds)' ],
    [ stamp   => 'UTC date-time text, "YYYY-MM-DD HH:MM:SS UTC"' ],
    [ number  => 'a non-negative decimal number, digits with an optional fraction (e.g. 0.42)' ],
    [ string  => 'free text; the meaning column lists the values where they are a fixed set' ],
    [ json    => 'a JSON object or array' ],
    [ pin     => 'a NixOS system pin: a store path or name chosen by hps-onboard, never empty' ],
    [ mac     => 'a MAC address, 12 lower-case hex digits' ],
    [ int     => 'a whole number' ],
    [ ip      => 'an IPv4 address' ],
    [ cidr    => 'IPv4 address or network with prefix length, a.b.c.d/n' ],
);

# [ name, scope, type, writer, meaning ] (a sixth element, when present, marks
# the key as kept for compatibility and says what replaces it)
my @KEYS = (
    # --- system
    [ 'ACTIVE_CLUSTER', 'system', 'string', 'set_active_cluster (cluster-bootstrap, cluster-configure)', 'Name of the cluster every host and cluster command acts on.' ],

    # --- host
    [ 'STATE', 'host', 'string', 'boot_manager, ipxe menu, host initialisation, hps-onboard', 'Provisioning state: UNCONFIGURED, CONFIGURED, INSTALLING, NETWORK_BOOT, REINSTALL, UNMANAGED, HELD.' ],
    [ 'UPDATED', 'host', 'stamp', 'every host write (host_registry, HPS::Registry::host_set)', 'When any key of this host last changed.' ],
    [ 'TYPE', 'host', 'string', 'host initialisation, ipxe menu, hps-onboard', 'Node type (for example TCH, SCH, NIXOS): a comma list of the role words SCH, TCH, DRH, CNH, BLD, BSL and BASE (BASE: the base, the machine that runs the machines of the cluster itself; it holds no pool, takes no tenant machine and is the only word of its TYPE. BSL: the bootstrap layer of a disk host; the boot server sends the copy of its state to a paired host that has it, docs/STATE.md).' ],
    [ 'HOST_PROFILE', 'host', 'string', 'ipxe menu, hps-onboard', 'Profile chosen for the node.' ],
    [ 'PROFILE', 'host', 'string', 'hps-onboard', 'Same profile name as HOST_PROFILE, written alongside it.' ],
    [ 'os_id', 'host', 'string', 'ipxe menu, hps-onboard', 'Operating system id arch:name:version the node boots.' ],
    [ 'RESCUE', 'host', 'bool', 'ipxe menu, hps-onboard', 'true: the boot server answers the next network boot of this host with the boot function of its os_id (a disk host with the bootstrap layer: the published bootstrap image) instead of booting from disk; hps-onboard deploy-boot sets and clears it.' ],
    [ 'FORCE_INSTALL', 'host', 'string', 'ipxe menu', 'YES or NO: reinstall at next boot. Upper-case words, not a bool.' ],
    [ 'HOSTNAME', 'host', 'string', 'host initialisation', 'Host name allocated to the node.' ],
    [ 'IP', 'host', 'ip', 'host initialisation', 'Address allocated to the node.' ],
    [ 'NETMASK', 'host', 'ip', 'host initialisation', 'Netmask allocated to the node.' ],
    [ 'arch', 'host', 'string', 'host initialisation', 'CPU architecture the node reported at first boot.' ],
    [ 'initialised_at', 'host', 'iso8601', 'host initialisation', 'When the host registry entry was created.' ],
    [ 'assigned_at', 'host', 'stamp', 'hps-onboard', 'When the node was assigned its profile and pin.' ],
    [ 'last_boot_at', 'host', 'epoch', 'ipxe menu', 'When the node was last issued a boot script (ADR 0002 check 3).' ],
    [ 'powered_off_at', 'host', 'epoch', 'hps-node power-off (HPS::Node::power_off); removed by the boot script handler (next network boot) and by the pairing approver', 'When hps-node power-off switched the node off on purpose. Present means the monitor does not call the node and reports it as off on purpose (state=STOPPED), so the unreachable issue is not opened and an open one is resolved. Removed when the node next network-boots or pairs, and when the power-off fails.' ],
    [ 'ctrl_exec_paired_at', 'host', 'epoch', 'ce_approve_pair_request (ctrl-exec pairing approver)', 'When the node paired with ctrl-exec. Present means paired; removed when the pairing window is reopened for a boot.' ],
    [ 'state_generation', 'host', 'json', 'HPS::State push_all (hps-state push, the state-push job); written without moving the generation counter', 'On the record of a target of the copy of the IPS state (a paired host of type BSL): the last copy it confirmed, as an object of generation, content_sha256 and confirmed_at (epoch), after a failed push last_error (one line) and failed_at (epoch), behind_since (epoch, written by hps-state-sync: when it first saw the target behind) and, after a target answered and then refused, refusals (consecutive refusals for the same reason), refusal_reason and next_try_at (epoch: a pass skips the target until then, one interval after the first refusal, doubling to 300 s); a confirmation removes all of these. hps-state status shows it; the state-push timer (hps-state-sync) and the creation of a key read it. It is not part of the copy that is sent (docs/STATE.md).' ],
    [ 'ctrl_exec_paired', 'host', 'epoch', 'ce_approve_pair_request', 'Compatibility copy of ctrl_exec_paired_at (same epoch value; the name reads as a boolean, it is not one). Kept one release; read ctrl_exec_paired_at.', 'ctrl_exec_paired_at' ],
    [ 'pair_reboots', 'host', 'int', 'ce_approve_pair_request (cleared at pairing)', 'How many times the node was told to reboot into netboot because it asked to pair after its pairing window (at most CTRL_EXEC_PAIR_MAX_REBOOTS, default 3). Removed when the node pairs.' ],
    [ 'bmc_power_on_at', 'host', 'epoch', 'HPS::BMC (on, reset; removed by off, force-off)', 'When the IPS last powered the node on or reset it through its BMC. The boot-stalled watch (HPS::BootWatch) compares it with last_boot_at: a node that never netboots after it is boot-stalled.' ],
    [ 'bmc_off_at', 'host', 'epoch', 'HPS::BMC (off, force-off; removed by on, reset)', 'When the IPS last issued a power-off or force-off to the node through its BMC. hps-bmc on within bmc_power_settle_seconds of it (or of powered_off_at) waits for the BMC state to settle before it answers already on.' ],
    [ 'boot_watch', 'host', 'json', 'HPS::BootWatch (hps-issue-watch)', 'The boot-stalled watch of a metal node: tries (resets done), last_try_at, expect (the bmc_power_on_at it belongs to), gave_up, stalled. Removed when the node netboots again.' ],
    [ 'pair_failed_at', 'host', 'epoch', 'ce_approve_pair_request (cleared at pairing)', 'When the IPS gave up on the node pairing: it missed its window again after the last allowed reboot. hps-monitor and hps-ips-check report it; removed when the node pairs.' ],
    [ 'system_pin', 'host', 'pin', 'hps-onboard (assign, repin)', 'The NixOS system the node boots.' ],
    [ 'system_pin_previous', 'host', 'pin', 'hps-onboard repin (removed by accept-move)', 'The pin before the last repin, for rollback. The pin it names is protected from hps-pins delete. hps-onboard accept-move removes it once the host has booted and paired since the repin.' ],
    [ 'boot_mode_previous', 'host', 'json', 'hps-onboard boot-mode (set by --starter, removed by --pinned), hps-onboard accept-move (removes it)', 'What a host booted before it was switched to the stock starter: an object of the old HOST_PROFILE, PROFILE, os_id and system_pin (those that were set; all strings) and at. hps-onboard boot-mode --pinned restores them exactly; the pin it names is protected from hps-pins delete. hps-onboard accept-move removes it once the host has booted and paired on the starter since the date in at; after that there is no way back to restore.' ],
    [ 'repinned_at', 'host', 'stamp', 'hps-onboard repin', 'When the pin last changed.' ],
    [ 'added_by', 'host', 'string', 'hps-onboard add', 'Who registered the host by hand (hps-onboard add): the operator or caller name. Present only on a host HPS does not boot (STATE UNMANAGED, role BSL).' ],
    [ 'added_at', 'host', 'stamp', 'hps-onboard add', 'When the host was registered by hand (hps-onboard add).' ],
    [ 'pair_open_at', 'host', 'epoch', 'hps-onboard pair-open', 'When an operator opened the host\'s pairing window. It stands for the boot event (last_boot_at) of a host HPS does not boot: ce_approve_pair_request approves an UNMANAGED host only while it is open (pair_open_seconds) and unused (ADR 0002, amendment 2026-12-01). last_boot_at is not written for it.' ],
    [ 'pair_open_seconds', 'host', 'int', 'hps-onboard pair-open', 'The length of the hand-opened pairing window in seconds, 60 to 600.' ],
    [ 'pair_open_by', 'host', 'string', 'hps-onboard pair-open', 'Who opened the hand-opened pairing window (a record, never authorisation).' ],
    [ 'pair_open_used_at', 'host', 'epoch', 'ce_approve_pair_request (set at approval; removed by hps-onboard pair-open)', 'When a pairing used the hand-opened window. A used window approves nothing more: an operator opens another.' ],
    [ 'nets', 'host', 'json', 'hps-onboard, HPS::Workload', 'Array of network names the node attaches to.' ],
    [ 'audit', 'host', 'json', 'node_audit CGI (host_audit_store)', 'The hps-audit/1 document the node uploaded, with the list of drives a controller holds and does not present to the OS (its key hidden_drives, added by hps-audit-hidden when the audit is stored; docs/IPXE.md "Drives behind a controller that the OS does not see").' ],
    [ 'labels_audit', 'host', 'json', 'hps-audit-labels (HPS::Labels store_audit, run by host_audit_intake after the audit is stored)', 'Array of the labels the stored audit gives the host (docs/TENANTS.md "Labels"), for example gpu=nvidia-a100-pcie-40gb (one for each GPU model, never the bare gpu; a host audited before holds gpu until its next audit or until hps-audit-labels is run for it), derived from the audit\'s PCI list and nothing else; absent when it gives none. Written by the audit path only and derived again at every audit; hps-onboard cannot remove one. The host\'s labels are these and the key labels.' ],
    [ 'labels', 'host', 'json', 'hps-onboard (label-add, label-remove)', 'Array of the labels the operator set on the host (docs/TENANTS.md "Labels"): name or name=value, for example location=rack-a; absent when none. hps-onboard takes the host as a MAC or a host name. A tenant\'s workload that names labels in needs is placed only on a host whose labels (these and labels_audit) meet them, checked at define; a change here moves and stops nothing.' ],
    [ 'init_result', 'host', 'json', 'host_init_intake (boot_manager cmd=host_init_result)', 'The node\'s last init sequence: boot_id, pin, times, steps with rc, seconds and message (IPS-02).' ],
    [ 'init_result_prev', 'host', 'json', 'host_init_intake', 'The init result of the boot before the last one.' ],
    [ 'init_ok', 'host', 'bool', 'host_init_intake', 'True when every step of the last init sequence exited 0.' ],
    [ 'bmc_driver', 'host', 'string', 'HPS::BMC (hps-bmc select from the audit, hps-bmc set)', 'Name of the out-of-band power driver under lib/bmc/drivers: hpe-ilo, dell-idrac, redfish-generic, ipmi, external or manual.' ],
    [ 'bmc_driver_source', 'host', 'string', 'HPS::BMC', 'audit (chosen from the audit by lib/bmc/drivers.map) or operator (set by hps-bmc set; an audit never replaces it).' ],
    [ 'bmc_addr', 'host', 'string', 'HPS::BMC (audit selection: the address ipmitool lan print reported; hps-bmc set --addr)', 'Address of the BMC; unset when the audit found none.' ],
    [ 'bmc_options', 'host', 'json', 'HPS::BMC (hps-bmc set --option)', 'Object of driver options, for example {"outlet":"pdu1:7"} for the external driver; passed to the driver as BMC_OPT_<name>.' ],
    [ 'bmc_evidence', 'host', 'json', 'HPS::BMC (audit selection)', 'The BMC facts the driver was chosen from: vendor, product, mc_manufacturer_id, bmc_ip, redfish_host_if, ipmi and the drivers.map rule line.' ],
    [ 'bmc_last', 'host', 'json', 'HPS::BMC (every hps-bmc call)', 'The last call: action, rc (the driver exit code), at, and power for a status call.' ],
    [ 'audit_at', 'host', 'stamp', 'node_audit CGI', 'When the audit was stored.' ],
    [ 'audit_started_at', 'host', 'epoch', 'ipxe_audit_admit (IPS-16; cleared by the node_audit CGI)', 'When the IPS admitted the host to an audit and served it the audit image. Until an audit is stored (the key is then deleted) the host counts as auditing against cluster key audit_max_concurrent, for audit_timeout_seconds at most.' ],
    [ 'audit_stale', 'host', 'bool', 'hps-onboard reaudit (cleared by the node_audit CGI)', 'True when the stored audit is to be redone: a held host with it boots the audit image instead of waiting at iPXE. Absent when the audit is current.' ],
    [ 'zfs_hostid', 'host', 'string', 'nixos_boot_lines (nixos-boot-functions.sh)', 'The node\'s ZFS hostid: 8 hex digits, the first 8 of the sha256 of the host key MAC (12 lower-case hex digits). Derived, so stable and never needed back; recorded so an operator can see which id a pool was imported under. Passed to the node as spl.spl_hostid=0x<id> on the kernel command line.' ],
    [ 'macs', 'host', 'json', 'node_audit CGI (host_audit_intake)', 'Array of the node\'s physical NIC MACs from its audit: {mac, ifname, driver, speed}, the host key MAC first. The MAC index is computed from these, so a boot from any listed port reaches this host. A MAC another host holds refuses the audit.' ],
    [ 'bootstrap_version', 'host', 'string', 'hps-onboard deploy-boot --version, debian_bootstrap_version', 'The bootstrap image the host is served for its deployment: 12 hex digits, the directory under bootstrap/ in the resources. Without it the newest published image is served.' ],
    [ 'boot_mac_last', 'host', 'mac', 'ipxe_init_handler', 'The MAC the node last booted from (which port), as the host may boot from any of its macs. Written only for a MAC the registry records for the host. It is the MAC that holds the DHCP reservation of the host\'s address (`host_reserved_mac`; the host key while unset).' ],
    [ 'storage_note', 'host', 'string', 'hps-onboard', 'Operator note about the node storage plan.' ],
    [ 'boot_console', 'host', 'string', 'hps-onboard (assign --host-key, set-key, unset-key)', 'Serial port that carries the console (/dev/console, where init writes) of a netboot: ttyS0, ttyS1, ttyS2 or ttyS3, read when the IPS issues the boot script, so a change needs a reboot. Unset: the order the image has, ttyS1 last (the DL360 iLO port). A VM with one serial port needs ttyS0. Any other value is ignored and logged (docs/STARTER.md "Seeing a starter boot").' ],
    [ 'boot_bridge', 'host', 'string', 'hps-onboard (assign --host-key, set-key, unset-key)', 'Name of the bridge hps-net builds on the node\'s boot NIC (br-NAME, 1 to 12 of a-z 0-9 -), read at boot, so a change needs a reboot. A VM on the cluster provisioning network (a network_layout entry with uplink boot) needs it; the usual value is br-prov (docs/VM-LIFECYCLE.md).' ],
    [ 'poweroff_last', 'host', 'json', 'HPS::Node', 'Outcome of the last hps-node power-off: result (off, forced, no-bmc, failed), at, detail.' ],
    [ 'storage_last', 'host', 'json', 'HPS::Storage', 'Outcome of the last storage operation: op, ok, at.' ],
    [ 'storage_pool', 'host', 'string', 'HPS::Storage', 'Name of the pool created on the node.' ],
    [ 'storage_created_at', 'host', 'stamp', 'HPS::Storage', 'When the pool was created.' ],
    [ 'storage_exports', 'host', 'json', 'HPS::Storage', 'Array of iSCSI exports: zvol, iqn, initiator, portal.' ],
    [ 'storage_redundancy', 'host', 'json', 'HPS::Storage (hps-storage pool-detach sets it; pool-attach and destroy remove it)', 'Present while a pool that was a mirror runs on one disk: {state: none, pool, detached (the by-id name of the disk taken out), by (who), at (when)}. hps-storage status shows it; the issue pool-no-redundancy (warning) stays open while it is set. A pool that always had one disk has none.' ],
    [ 'storage_state', 'host', 'string', 'HPS::Storage', 'up or down.' ],
    [ 'storage_up_at', 'host', 'stamp', 'HPS::Storage', 'When storage last came up.' ],
    [ 'storage_down_at', 'host', 'stamp', 'HPS::Storage', 'When storage last went down.' ],
    [ 'storage_trim_at', 'host', 'stamp', 'HPS::Storage', 'When the TRIM check last ran.' ],
    [ 'storage_trim_verdict', 'host', 'string', 'HPS::Storage', 'Text verdict of the TRIM check (TRIM OK or the failure).' ],
    [ 'storage_trim_ok', 'host', 'bool', 'HPS::Storage', '1 when the TRIM check passed, else 0.' ],
    [ 'storage_read_mbps', 'host', 'int', 'HPS::Storage (create, measure)', 'Sequential read speed of the pool disks in MiB/s (256 MiB, iflag=direct, 4 MiB blocks); the lowest of the pool\'s disks. Measured at create and by hps-storage measure; storage_measured_at dates it.' ],
    [ 'storage_write_mbps', 'host', 'int', 'HPS::Storage (create)', 'Sequential raw write speed of the pool disks in MiB/s (256 MiB incompressible, oflag=direct, 4 MiB blocks), measured at create before the disks were given to the pool; the lowest of the disks. Absent on a host created before the measurement existed.' ],
    [ 'storage_fsync_ms', 'host', 'number', 'HPS::Storage (create, measure)', 'Median latency in ms of a 4 KiB write with oflag=direct,dsync (20 samples): the raw disk at create (the slowest disk); on a host without that figure, the test zvol at hps-storage measure.' ],
    [ 'storage_fsync_max_ms', 'host', 'number', 'HPS::Storage (create, measure)', 'Largest latency in ms of those 20 synchronous writes, from the same test as storage_fsync_ms.' ],
    [ 'storage_pool_write_mbps', 'host', 'int', 'HPS::Storage (create, measure)', 'Sequential write speed in MiB/s of a temporary zvol on the pool (256 MiB of incompressible random data prepared in RAM beforehand, oflag=direct, 4 MiB blocks, flushed before the clock stops), with the cluster\'s sync and logbias. The host\'s I/O budget: image_write_fraction and tenant_write_fraction (docs/CLUSTER-CONFIG.md "I/O budget") are fractions of it. storage_pool_write_method says how it was made.' ],
    [ 'storage_pool_write_method', 'host', 'string', 'HPS::Storage (create, measure)', 'How storage_pool_write_mbps was measured: random-fsync (random data, direct writes, flushed to the pool before the clock stops; a figure from 28 November 2026 on) or random-direct (the same without the flush, which times ZFS\'s memory buffer as much as the pool: a figure from a node script of before that day, and lower when measured again).' ],
    [ 'drain', 'host', 'json', 'HPS::Workload::Drain (hps-workload drain; removed by undrain)', 'Present: the host is being drained and is not placeable (hps-workload create, start and resume refuse it). Also the record of what drain did, which undrain reverses: state (draining, drained, guests-left, undrain-incomplete), started_at, finished_at, by, guests [{workload, vm, class, action (stop or suspend), node, seq, result (attempting, done, left), at, error}].' ],
    [ 'storage_measured_at', 'host', 'iso8601', 'HPS::Storage (create, measure)', 'When the storage_*_mbps and storage_fsync_* figures were last measured (UTC, YYYY-MM-DDTHH:MM:SSZ).' ],
    [ 'storage<n>_vlan', 'host', 'int', 'network-functions (storage address allocation)', 'VLAN id of storage network n on this node.' ],
    [ 'storage<n>_ip', 'host', 'ip', 'network-functions', 'Address of the node on storage network n.' ],
    [ '<prefix>_timestamp', 'host', 'epoch', 'process_host_audit (host data collection)', 'When the data collection named by the prefix last ran.' ],
    [ '<prefix>_count', 'host', 'int', 'process_host_audit', 'Number of fields that collection stored.' ],

    # --- cluster
    [ 'CLUSTER_NAME', 'cluster', 'string', 'cluster initialisation', 'The cluster name.' ],
    [ 'CREATED', 'cluster', 'iso8601', 'cluster initialisation', 'When the cluster was created.' ],
    [ 'STATUS', 'cluster', 'string', 'cluster initialisation', 'Cluster status (initialized).' ],
    [ 'DESCRIPTION', 'cluster', 'string', 'hps-cluster-config', 'Descriptive name of the cluster.' ],
    [ 'network_dns_domain', 'cluster', 'string', 'hps-cluster-config', 'DNS domain of the cluster.' ],
    [ 'network_dhcp_enabled', 'cluster', 'bool', 'hps-cluster-config', 'Whether the IPS serves DHCP.' ],
    [ 'network_dhcp_iface', 'cluster', 'string', 'hps-cluster-config', 'Interface the IPS listens on for boot requests.' ],
    [ 'network_dhcp_cidr', 'cluster', 'cidr', 'hps-cluster-config', 'Address of the DHCP interface with prefix; network_dhcp_ip and network_cidr derive from it.' ],
    [ 'network_dhcp_ip', 'cluster', 'ip', 'hps-cluster-config (derived)', 'The IPS address.' ],
    [ 'network_cidr', 'cluster', 'cidr', 'hps-cluster-config (derived)', 'The network of the DHCP interface.' ],
    [ 'network_dhcp_rangesize', 'cluster', 'int', 'hps-cluster-config', 'Number of addresses in the DHCP range.' ],
    [ 'network_dhcp_range_start', 'cluster', 'ip', 'hps-cluster-config', 'First DHCP address; empty means derived from the range size.' ],
    [ 'network_dhcp_range_end', 'cluster', 'ip', 'hps-cluster-config', 'Last DHCP address; empty means derived from the range size.' ],
    [ 'network_static_start', 'cluster', 'ip', 'hps-cluster-config', 'First address of the static range.' ],
    [ 'network_static_end', 'cluster', 'ip', 'hps-cluster-config', 'Last address of the static range.' ],
    [ 'network_reserved', 'cluster', 'string', 'hps-cluster-config', 'Reserved IPv4 addresses, comma or space separated; may be empty.' ],
    [ 'network_storage_count', 'cluster', 'int', 'hps-cluster-config, cluster-interactive-functions', 'Number of storage networks (0 to 10).' ],
    [ 'network_storage_base_vlan', 'cluster', 'int', 'hps-cluster-config, cluster-interactive-functions', 'VLAN id of the first storage network.' ],
    [ 'network_storage_subnet_base', 'cluster', 'string', 'hps-cluster-config, cluster-interactive-functions', 'Subnet base (leading octets) the storage subnets are cut from.' ],
    [ 'network_storage_subnet_cidr', 'cluster', 'int', 'hps-cluster-config, cluster-interactive-functions', 'Prefix length of each storage subnet.' ],
    [ 'network_storage_mtu', 'cluster', 'int', 'hps-cluster-config, cluster-interactive-functions', 'MTU of the storage networks: 1500 or 9000.' ],
    [ 'network_storage_vlan<n>_subnet', 'cluster', 'string', 'hps-cluster-config, cluster-interactive-functions', 'Subnet of storage network n.' ],
    [ 'network_storage_vlan<n>_gateway', 'cluster', 'ip', 'hps-cluster-config, cluster-interactive-functions', 'Gateway of storage network n.' ],
    [ 'network_storage_vlan<n>_netmask', 'cluster', 'ip', 'hps-cluster-config, cluster-interactive-functions', 'Netmask of storage network n.' ],
    [ 'network_storage_vlan<n>_domain', 'cluster', 'string', 'hps-cluster-config, cluster-interactive-functions', 'DNS domain of storage network n.' ],
    [ 'network_storage_vlan<n>_allocated', 'cluster', 'bool', 'hps-cluster-config, cluster-interactive-functions, host storage allocation', 'Whether storage network n has been handed out.' ],
    [ 'network_syslog_server', 'cluster', 'ip', 'hps-cluster-config', 'Syslog server address.' ],
    [ 'network_name_server', 'cluster', 'ip', 'hps-cluster-config', 'DNS server address.' ],
    [ 'network_time_server', 'cluster', 'string', 'hps-cluster-config', 'NTP server address or name the nodes use.' ],
    [ 'network_time_upstream', 'cluster', 'string', 'hps-cluster-config', 'Upstream time servers for the IPS, comma or space separated; may be empty.' ],
    [ 'network_dns_mode', 'cluster', 'string', 'hps-cluster-config', 'DNS mode of the cluster resolver (IPS-64), read by hps-dns-upstream: root (the default: answers the cluster domain itself, forwards each segment domain to the router of that segment and everything else to network_dns_upstream when it is set) or forward (the same, and everything else must go to the one address of network_dns_upstream). Refused: forward without exactly one upstream address.' ],
    [ 'network_dns_upstream', 'cluster', 'string', 'hps-cluster-config', 'DNS servers the cluster resolver asks for names that are not its own: IPv4 addresses, comma or space separated, at most four, none loopback, 0.0.0.0 or broadcast. Empty (the default): the cluster answers its own names only.' ],
    [ 'network_dns_permit', 'cluster', 'string', 'hps-cluster-config', 'Networks allowed to resolve through the cluster resolver besides the cluster\'s own networks (the provisioning network: network_cidr; a workload network such as ext is not assumed to be the cluster\'s own, IPS-63 G9) and the outside address of each router (a machine that declares provides_network): a.b.c.d/n entries, comma or space separated, at most 32, none shorter than /8, no host bits. Empty (the default): the cluster\'s own networks and routers only. dnsmasq has no source list of its own; the list is written as the nftables file services/dns_permit.nft (docs/NETWORKING-DNS.md).' ],
    [ 'network_dns_listen', 'cluster', 'string', 'hps-cluster-config', 'Addresses of the boot server\'s host, besides the provisioning address network_dhcp_ip, that its resolver also answers on: IPv4 addresses, comma or space separated, at most four. Empty (the default): the provisioning address only. Read when dnsmasq.conf is written (at the start of the boot services, and by dns_regenerate when what dnsmasq may listen on changes, which restarts dnsmasq). An address is listed in dnsmasq.conf only while services/dns_permit.nft is loaded with nft (which the boot server needs installed): otherwise dnsmasq listens on the provisioning address only and an error names the cause (fails closed).' ],
    [ 'network_layout', 'cluster', 'json', 'hps-cluster-config, cluster-bootstrap', 'Workload network layout, one JSON object.' ],
    [ 'hold_retry_seconds', 'cluster', 'int', 'hps-cluster-config; read by the iPXE menu', 'Seconds a held node with its audit stored waits at iPXE before asking the IPS again; an integer 5..3600, default 30 (a value outside the range is logged and 30 used).' ],
    [ 'audit_max_concurrent', 'cluster', 'int', 'hps-cluster-config; read by the iPXE menu', 'How many audit boots the IPS serves at once (IPS-16); an integer 0..1000, default 2, 0 means no limit (a value outside the range is logged and 2 used). A held host over the limit gets the hold script and is admitted, first seen first, when a slot frees. Assigned hosts are never limited.' ],
    [ 'audit_timeout_seconds', 'cluster', 'int', 'hps-cluster-config; read by the iPXE menu', 'Seconds after the IPS served the audit image that a host with no stored audit stops counting as auditing and frees its slot (IPS-16); an integer 30..86400, default 900 (a value outside the range is logged and 900 used).' ],
    [ 'monitor_interval_seconds', 'cluster', 'int', 'hps-cluster-config; read by hps-monitor loop', 'Seconds between resource checks (ctrl-exec nagios-check) of the paired nodes, logged to syslog; 0 disables, otherwise an integer 10..86400, default 60 (a value outside the range is logged and 60 used). Read afresh every tick.' ],
    [ 'dhcp_guard', 'cluster', 'string', 'hps-cluster-config; read by hps-dhcp-guard', 'What the IPS does when its DHCP guard hears another DHCP server on the provisioning network, which can answer a node\'s boot request before the IPS does (docs/DHCP-GUARD.md): report (the default; the guard probes and opens an issue naming the stray server, and changes nothing in dnsmasq) or off (no probe). A value that is neither is logged and report used. Read afresh every tick.' ],
    [ 'dhcp_guard_interval_seconds', 'cluster', 'int', 'hps-cluster-config; read by hps-dhcp-guard loop', 'Seconds between DHCP guard probes; 0 idles the loop (no probe), otherwise an integer 10..86400, default 60 (a value outside the range is logged and 60 used). Read afresh every tick.' ],
    [ 'dhcp_guard_allow', 'cluster', 'string', 'hps-cluster-config; read by hps-dhcp-guard', 'DHCP servers expected on the provisioning network besides the IPS itself: IPv4 addresses separated by commas and/or spaces, default empty. An offer from one of them is not foreign. Read afresh every tick.' ],
    [ 'bmc_power_settle_seconds', 'cluster', 'int', 'hps-cluster-config; read by hps-node power-off and hps-bmc on', 'Seconds a BMC is given to carry out a power-off it accepted: hps-node power-off polls the BMC this long after a force-off before it reports the BMC did not carry it out, and hps-bmc on waits up to this long after a power-off or force-off was issued for the state to settle before it trusts a read of on. An integer 0..600, default 60, 0 reads once (a value outside the range is warned about and 60 used).' ],
    [ 'power_off_wait_seconds', 'cluster', 'int', 'hps-cluster-config; read by hps-node power-off', 'Seconds hps-node power-off waits for the host to read off before it forces the power off, with no machine running on the host; with machines power_off_guest_stop_seconds is added once per stop group. An integer 0..1800, default 120 (a value outside the range is warned about and 120 used). An explicit --force-after replaces the whole limit.' ],
    [ 'power_off_guest_stop_seconds', 'cluster', 'int', 'hps-cluster-config; read by hps-node power-off', 'Seconds one group of machines (the same priority and storage role) may need to stop on a node at power-off: the node stops a group at the same time, groups one after the other, and bounds one machine at 120 (60 clean, then forced). hps-node power-off adds this once per group of the running machines (the workload records give priority and role) to power_off_wait_seconds. An integer 1..1800, default 120 (a value outside the range is warned about and 120 used).' ],
    [ 'power_off_wait_max_seconds', 'cluster', 'int', 'hps-cluster-config; read by hps-node power-off', 'Upper bound of the wait before hps-node power-off forces the power off, however many machines the host carries. An integer 60..7200, default 1800 (a value outside the range is warned about and 1800 used). An explicit --force-after is not capped.' ],
    [ 'boot_ready_wait_seconds', 'cluster', 'int', 'hps-cluster-config; read by hps-workload start and hps-bmc (on, pxe-once)', 'Seconds the start of a network-boot VM, and hps-bmc on and pxe-once, wait for this IPS\'s DHCP, TFTP and HTTP boot services to answer before refusing (docs/BOOT-RELIABILITY.md); an integer 0..600, default 60, 0 checks once (a value outside the range is warned about and 60 used). --no-boot-wait skips the check.' ],
    [ 'boot_stall_window_seconds', 'cluster', 'int', 'hps-cluster-config; read by hps-issue-watch (HPS::BootWatch)', 'Seconds after a network-boot VM was started, or a node powered on through its BMC, with no iPXE init recorded (host key last_boot_at) before it is boot-stalled; also the pause between resets. 0 turns the watch off and is the default: it is enabled per cluster, on purpose, after a trial on one VM (docs/BOOT-RELIABILITY.md); otherwise 30..86400 (a value outside the range is warned about and 0 used). Read at the start of every scan and before every action, so setting 0 stops a scan in progress.' ],
    [ 'boot_stall_max_resets', 'cluster', 'int', 'hps-cluster-config; read by hps-issue-watch (HPS::BootWatch)', 'How many times the IPS resets a boot-stalled VM (stop --force, start) or metal node (BMC reset) before it stops and opens a boot-stalled issue. 0..20, default 3; 0 only reports. A VM that was stopped on purpose is never reset.' ],
    [ 'boot_stall_max_nodes', 'cluster', 'int', 'hps-cluster-config; read by hps-issue-watch (HPS::BootWatch)', 'Circuit breaker: when more than this many distinct nodes are judged boot-stalled in the same scan, none of them is reset and one boot-watch-many issue says so (a fault in the watch or the boot service is more likely than that many broken nodes). 1..100, default 1. At most one node is reset per scan in any case.' ],
    [ 'boot_stall_metal_reset', 'cluster', 'bool', 'hps-cluster-config; read by hps-issue-watch (HPS::BootWatch)', 'Whether the IPS may power-cycle a boot-stalled metal node through its BMC. Default false: the stall is detected and a boot-stalled issue is opened, the node is left alone. VMs are always reset (boot_stall_max_resets).' ],
    [ 'monitor_disk_warn_pct', 'cluster', 'int', 'hps-cluster-config; read by hps-monitor and hps-ips-check', 'Percent used (space or inodes) of a persistent filesystem or pool that is a WARNING: node disk_* and zpool_cap checks graded again on the IPS, the IPS disk_resources and disk_log, hps-ips-check disk. 1..100 and below monitor_disk_crit_pct, default 80 (otherwise both defaults are used, with a warning). Read afresh every tick.' ],
    [ 'monitor_disk_crit_pct', 'cluster', 'int', 'hps-cluster-config; read by hps-monitor and hps-ips-check', 'Percent used (space or inodes) of a persistent filesystem or pool that is CRITICAL (hps-ips-check: FAIL); the same checks as monitor_disk_warn_pct. 1..100, default 90. Read afresh every tick.' ],
    [ 'log_retention_days', 'cluster', 'int', 'hps-cluster-config; read by hps-log-rotate', 'Days the per-host and per-service day files (<ip>/<date>.log, ips/<program>/<date>.log, ips/<date>.log) are kept: hps-log-rotate deletes a file whose date is more than this many days before today. 1..3650, default 7.' ],
    [ 'log_events_retention_days', 'cluster', 'int', 'hps-cluster-config; read by hps-log-rotate', 'Days events.log and its rotated files (events-<date>.log.gz) are kept, by the date in the file name. 1..3650, default 365.' ],
    [ 'log_metrics_retention_days', 'cluster', 'int', 'hps-cluster-config; read by hps-log-rotate', 'Days metrics.log and its rotated files are kept. 1..3650, default 30 (hps-metrics reads at most 7 days).' ],
    [ 'log_audit_retention_days', 'cluster', 'int', 'hps-cluster-config; read by hps-log-rotate', 'Days audit.log and its rotated files are kept. 1..3650, default 14.' ],
    [ 'run_records_keep_days', 'cluster', 'int', 'hps-cluster-config; read by hps-log-rotate', 'Days the ctrl-exec dispatcher\'s run records (<state>/runs/<id>.json, one per node call) are kept: hps-log-rotate deletes a record whose modification time is older, once per day. 1..3650, or 0 to keep them for ever; default 7 (a value outside that is reported and 7 used).' ],
    [ 'ips_state_sync_seconds', 'cluster', 'int', 'hps-cluster-config; read by hps-state-sync loop', 'Seconds between the passes of hps-state-sync, which queues a state-push job when a disk host (a paired host of type BSL) does not hold the generation of the IPS state, and opens the issue state-lag for one that has been behind for more than three of these (docs/STATE.md). An integer 5..3600, default 15 (a value outside the range is logged and 15 used). Read afresh at every pass.' ],
    [ 'ips_state_keep_archives', 'cluster', 'int', 'hps-cluster-config; read by hps-state archive --keep (a later step)', 'How many archived states a disk host keeps (docs/STATE.md). An integer 1..20, default 3. Catalogued now; nothing reads it yet.' ],
    [ 'operator_api_listen', 'cluster', 'ip', 'hps-cluster-config; read by ce_api_bring_up at IPS start', 'The address of this IPS on which the ctrl-exec API listens with TLS (port 7445) for remote operators (docs/OPERATOR.md). Empty or unset: no TCP listener, no remote operator. Must be one address of the IPS, not loopback or a wildcard.' ],
    [ 'ips_admin_read_timeout', 'cluster', 'int', 'hps-cluster-config; read by ce_ips_agent_bring_up (ips_admin_read_timeout)', 'Seconds the dispatcher waits for the IPS\'s own ips-admin agent to answer (set on its registry record with ctrl-exec 0.14.7 --read-timeout; node agents keep the global read_timeout); an integer 60..3600, default 900 (a value outside the range is logged and 900 used). Applied at the next IPS start.' ],
    [ 'ctrl_exec_cert_days', 'cluster', 'int', 'hps-cluster-config; read by ce_cert_lifetimes_apply at IPS start', 'Optional: days a renewed ctrl-exec agent certificate and the dispatcher\'s rotated certificate last (ctrl-exec.conf cert_days); an agent certificate is renewed when less than half remains. Whole days 1..3650. Unset: nothing is written and ctrl-exec\'s own default applies. Applied at the next IPS start.' ],
    [ 'ctrl_exec_cert_renewal_days', 'cluster', 'int', 'hps-cluster-config; read by ce_cert_lifetimes_apply at IPS start', 'Optional: days before expiry the dispatcher rotates its own certificate (ctrl-exec.conf cert_renewal_days). Whole days 1..3650. Unset: nothing is written and ctrl-exec\'s own default applies. Applied at the next IPS start.' ],
    [ 'ctrl_exec_cert_overlap_days', 'cluster', 'int', 'hps-cluster-config; read by ce_cert_lifetimes_apply at IPS start', 'Optional: days after a rotation that unreachable agents are kept before they are marked stale (ctrl-exec.conf cert_overlap_days). Whole days 1..3650. Unset: nothing is written and ctrl-exec\'s own default applies. Applied at the next IPS start.' ],
    [ 'syslog_forward_host', 'cluster', 'ip', 'ips-syslog-forward (ips_syslog_forward), hps-cluster-config', 'Optional: collector every syslog message of this IPS is forwarded to (TCP 514). Unset: no forwarding.' ],
    [ 'syslog_forward_prefix', 'cluster', 'string', 'ips-syslog-forward (ips_syslog_forward), hps-cluster-config', 'Host name prefix for the forwarded messages (<prefix>.<hostname>); 1-32 of a-z 0-9 -. Set with syslog_forward_host.' ],
    [ 'syslog_tenant_forwarders', 'cluster', 'string', 'hps-cluster-config; read by create_config_rsyslog and hps-log tenant', 'Optional: the machines whose syslog is a tenant\'s,<address>=<tenant> entries separated by commas or spaces (at most 16; the tenant 1-32 of a-z 0-9 -). Lines from such an address are filed under tenant/<tenant>/<host>/<date>.log and never reach events.log, audit.log or metrics.log. Unset: none. Applied when rsyslog.conf is generated, at a boot server start.' ],
    [ 'held_reboot_after_audit', 'cluster', 'bool', 'hps-cluster-config; read by the iPXE menu', 'Whether the audit image reboots after the IPS accepts its audit (true, the default) or stays up for inspection over ctrl-exec (false); passed to the image as hps.audit_reboot=0.' ],
    [ 'egress_proxy', 'cluster', 'string', 'hps-cluster-config; read by the iPXE menu', 'HTTP proxy the image builder (node-builder) reaches the internet through, http://<host>:<port>; passed to that image only as hps.proxy= (docs/BUILDER.md). Unset: no proxy on the command line.' ],
    [ 'bootstrap_debian_mirror', 'cluster', 'string', 'hps-cluster-config; read by hps-bootstrap sync', 'The Debian archive the held package set of the bootstrap image is filled from, http(s)://host/path, fetched through egress_proxy only (docs/BOOTSTRAP.md). Unset: https://deb.debian.org/debian.' ],
    [ 'bootstrap_debian_security_mirror', 'cluster', 'string', 'hps-cluster-config; read by hps-bootstrap sync', 'The Debian security archive for the same sync. Unset: https://security.debian.org/debian-security.' ],
    [ 'bootstrap_debian_release', 'cluster', 'string', 'hps-cluster-config; read by hps-bootstrap sync', 'The Debian suite of the bootstrap image; the -updates suite on the mirror and the -security suite on the security mirror are read with it. Unset: trixie.' ],
    [ 'bootstrap_extra_packages', 'cluster', 'string', 'hps-cluster-config; read by hps-bootstrap sync', 'Optional packages for the bootstrap image that are not Debian\'s (the HPE tool ssacli), NAME=DIRECTORY entries separated by commas or spaces; the directory is under the resources and holds the .deb with its checksum, or is vendor/VENDOR (the hps-vendor directory, for example ssacli=vendor/hpe). Taken from there, never from the network, and added to the image\'s package list. Unset: none.' ],
    [ 'key_server_recovery', 'cluster', 'string', 'hps-cluster-config; read by hps-key-servers', 'Optional: the Tang key servers that are recovery key servers (docs/STATE-KEYS.md), http://name or http://a.b.c.d[:port] separated by spaces or commas. A recovery key server is normally not running: hps-key-servers marks it as such and the browser words its not answering as expected, not as a fault. It marks only; the wrapping of a volume is set with hps-bootstrap deploy --key-server. Unset: no server is marked.' ],
    [ 'repo_host', 'cluster', 'string', 'hps-cluster-config; read by hps-repo', 'The host that holds the site repository (docs/REPOSITORY.md), a registry HOSTNAME or MAC; hps-repo runs the repo-* node scripts there. Unset: hps-repo refuses.' ],
    [ 'repo_nix_pubkey', 'cluster', 'string', 'hps-repo status (when unset); hps-cluster-config', 'The site repository\'s Nix binary cache public key, <name>:<base64> (the secret never leaves the repository node). A key on the node that differs from this one makes hps-repo status refuse.' ],
    [ 'repo_upstream', 'cluster', 'bool', 'hps-cluster-config; read by hps-repo build', 'Whether repo build may also substitute from the upstream caches through egress_proxy (true) or uses the site repository alone (false, the default).' ],
    [ 'host_reserve_cpus', 'cluster', 'int', 'hps-cluster-config; read by host-reserve-apply at node boot', 'Logical CPUs every node keeps from its guests (the first N online CPUs leave machine.slice); 0 none; empty: 1, or 2 on a host with 16 or more.' ],
    [ 'host_memory_max_ratio', 'cluster', 'string', 'hps-cluster-config; read by HPS::Capacity (check_room, max_refusal) and HPS::Placement', 'How many times a compute host\'s guest memory the sum of its machines\' memory maximums may be; default 2.0 (a default the owner may change), 0 = no ceiling.' ],
    [ 'host_reserve_mem_mib', 'cluster', 'int', 'hps-cluster-config; read by host-reserve-apply at node boot', 'MiB of RAM every node keeps from its guests (machine.slice MemoryMax = RAM less this and the ARC cap); empty: 10% of RAM, at least 2048.' ],
    [ 'zfs_arc_max_pct', 'cluster', 'int', 'hps-cluster-config; read by host-reserve-apply at node boot', 'ZFS ARC cap on storage nodes (role SCH), percent of RAM, at least 1024 MiB; default 25.' ],
    [ 'storage_zvol_sync', 'cluster', 'string', 'hps-cluster-config; read by HPS::Storage zvol-create and create', 'ZFS sync of new zvols: standard (default) or disabled (acknowledged at once, flushed per transaction group; for a cluster whose durability is the cross-host mirror). Passed to the node as --sync when not standard (docs/CLUSTER-CONFIG.md "Zvol write properties").' ],
    [ 'storage_zvol_logbias', 'cluster', 'string', 'hps-cluster-config; read by HPS::Storage zvol-create and create', 'ZFS logbias of new zvols: latency (default) or throughput. Passed to the node as --logbias when not latency.' ],
    [ 'image_write_fraction', 'cluster', 'string', 'hps-cluster-config; read by HPS::Workload create', 'Fraction (above 0, below 1; default 0.5) of the lowest storage_pool_write_mbps of the boot disk\'s storage hosts that vm-image-write may use (passed as --mbps-max). A host with no measurement: no pacing.' ],
    [ 'boot_server_wait_seconds', 'cluster', 'int', 'hps-cluster-config; read by hps-workload autostart and start (HPS::Workload::BootServer)', 'Seconds an autostart, and hps-workload start, wait for the boot server guest of a network-boot VM (VM field boot_server) to be ready before the VM is not started (docs/WORKLOADS.md "Guests after a host restart"); an integer 0..3600, default 600, 0 checks once (a value outside the range is warned about and 600 used). --no-boot-wait skips the wait in start.' ],
    [ 'boot_server_settle_seconds', 'cluster', 'int', 'hps-cluster-config; read by hps-workload autostart and start (HPS::Workload::BootServer)', 'Seconds after a boot server guest was started that it is taken as ready when the node cannot report its boot services (a node image without the node script cnh-ips-status, or a boot server that is not a registered host); an integer 0..600, default 90 (a value outside the range is warned about and 90 used).' ],
    [ 'workload_autostart', 'cluster', 'string', 'hps-cluster-config; read by hps-workload autostart (HPS::Workload::Autostart)', 'Whether the IPS starts the guests recorded as running on a compute host when the host returns after a restart (docs/WORKLOADS.md "Guests after a host restart"): on (the default; after the host paired and its storage is up, each guest recorded running whose node state is not running is started, nodes and storage providers first, then class 1 to 4) or off (nothing is started; a guest recorded running but found shut off is still reported as an issue). A value that is neither is logged and on used. Read afresh at every run.' ],
    [ 'tenant_write_fraction', 'cluster', 'string', 'hps-cluster-config; read by HPS::Workload define', 'Fraction (above 0, below 1; default 0.25) of the lowest storage_pool_write_mbps of a disk\'s storage hosts that hps-workload define fills into a disk\'s mbps_max when the definition sets none.' ],
    [ 'network_min_link_mbps', 'cluster', 'int', 'hps-cluster-config; read by HPS::Node net-up', 'Lowest audited boot-NIC link speed (Mb/s) net-up accepts for a storage or transit network; default 1000, 0 turns the check off, an unknown speed is accepted.' ],
    [ 'vm_disk_error_policy', 'cluster', 'string', 'hps-cluster-config; read by HPS::Workload (passed to vm-define)', 'What QEMU does with an I/O error of a guest disk: stop (default; the guest is paused, never sees EIO, and is resumed when the storage is back) or report. Passed as --disk-error-policy only when report (docs/STORAGE-FAULTS.md).' ],
    [ 'iscsi_max_sectors_kb', 'cluster', 'int', 'hps-cluster-config; read by leg-resolve', 'Largest command, in KiB, of an iSCSI leg\'s block device on a compute node: queue/max_sectors_kb is lowered to it after login (never raised); default 256, 0 keeps the kernel\'s limit.' ],
    [ 'iscsi_replacement_timeout', 'cluster', 'int', 'hps-cluster-config; read by leg-resolve', 'Seconds (5-600) an iSCSI leg queues I/O while its session is re-established, written to the node record before each login; default 15 (owner ruling 2026-11-12).' ],
    [ 'storage_min_free_pct', 'cluster', 'int', 'hps-cluster-config; read by host-reserve-apply at node boot', 'vm.min_free_kbytes of a storage host (role SCH) as a percent of RAM, at least 128 and at most 2048 MiB, raised only; default 2, 0 leaves the kernel\'s value.' ],
    [ 'nixos_default_pin', 'cluster', 'pin', 'operator (hps-cluster-config or the API); read by the iPXE menu', 'The pin a NixOS node boots when it has no pin of its own.' ],
    [ 'power_devices', 'cluster', 'json', 'HPS::BMC (hps-bmc device set)', 'Object of power devices (PDU, smart plug) keyed by name: addr and options (cmd template). Hosts using the external driver refer to one as outlet=<name>:<n>. Credentials are in the keysafe, never here.' ],
    [ 'workload_<name>', 'cluster', 'json', 'HPS::Workload (create, start, stop, suspend, resume, set-class, set-tenant; removed by destroy), HPS::Workload::Move (hps-workload move), HPS::Workload::Rename (hps-workload rename: writes the record under the new name and removes the old), HPS::Workload::Migrate (hps-workload migrate), HPS::Workload::Edit (define --replace of a workload that exists)', 'Instance record of a workload: state, class (1 to 4; absent in a record made before the key existed, read as 3), tenant (the owner label, a name; absent for a workload that has none), VMs (host, the compute host; state, started_at, stopped_at, last_owner, the host that last started it, kept as history; moved_from and moved_at, the host a move took it from and when, the last move only; macs, boot_watch: the boot-stalled watch\'s tries, last_try_at, expect, gave_up, stalled), disks, macs, define (the vm-define arguments of create), seed_sha256 (a VM with a guest seed: the seed create wrote), rename_pending ({to, at, by}: on the OLD record while a rename (hps-workload rename) that stopped part way is unfinished; the old record is still the workload; start and the other verbs but status and console refuse it until rename is run again, or put back with the names the other way round), renamed_from ({workload, at, by, pending}: on the NEW record, where it came from; pending is true until the rename is finished), move_pending ({from, to, at, by}: present while a move that stopped part way is unfinished; start and the other verbs refuse the workload until hps-workload move is run again, to the host in the mark or back to the one it came from), nets_pending ({vm, at, by, from, to, macs}: present while an edit of the networks of a machine (define --replace) that stopped part way is unfinished, vm the machines it was changing; start and the other verbs but status, console, stop and destroy refuse the workload until the same define --replace is run again, or with the networks it had), HPS::Workload::Edit also writes it, disks_pending ({at, by, vms: {<vm>: [{disk, position, serial, device, mirror, attach, legs: [{host, dataset, iqn}]}]}}: present while an edit (define --replace) that adds disks to a machine that exists stopped part way is unfinished; the volumes of those disks may be part made and the machine is not described by its record until the same define --replace is run again, which finishes it, or a define --replace without the disks, which backs it out; start and the other verbs but status, console, stop and destroy refuse the workload), migrate_pending ({from, to, at, by, phase, order, scratch, paused_at, window_seconds}: present while a warm migration is unfinished; phase is begun, prepared, saving, saved, stopped, assembled, restoring or restored (the guests run on the destination: the point of no return; handed is read from a mark of an older run, which has no order), order 2 on a mark of the order that admits the destination before the save, window_seconds the pause once the restore is done, scratch the scratch volume holding the saved memory of each VM {host, portal, dataset, size, iqn}, paused_at the epoch the pause began; the VMs are recorded migrating while their guests are off; every other verb refuses the workload until hps-workload migrate is run again, forward, or with --to the old host to put it back), migrate_pause_seconds (the pause of the last migration), moved_from, moved_at and migrated_at on each VM after one, create_failed ({step, of, script, key, error, at}: present while a create that stopped part way is unfinished, the step it stopped at; cleared when create is run again), created_at, by.' ],
    [ 'workload_<name>_destroyed', 'cluster', 'json', 'HPS::Workload destroy (removed by the next create)', 'Audit record of a destroyed workload: at (when), by (who). The definition file workloads/<name>.json is kept.' ],
    [ 'workloadkept_<name>', 'cluster', 'json', 'HPS::Workload (create writes an entry when a kept disk\'s volumes are made, grow-disk updates it, destroy writes one for a machine made before the record; drop-disk removes it); read by create, define, destroy, forget, status and list --kept', 'The disks of a workload that outlive their machine (a disk of the definition with "keep": true; docs/WORKLOADS.md "A disk that outlives its machine"): workload (its name), tenant (its owner label when it had one, a name; create refuses volumes kept for another) and disks, a list of {vm, disk, size (as made), grown_to (after a grow-disk; growing_to while a grow of a mirror is part way, until its array has the size), mirror (the mirror name, for a disk of two legs), dataset (the local zvol), device, legs ({host, pool, dataset} for a local zvol, {host, iqn, dataset, portal, managed} for an iSCSI leg), kept_at, by}. It stays through destroy (the machine record goes, this does not) and is removed by drop-disk, leg by leg, when the volumes are. Its prefix is not workload_, so nothing that scans the workload records reads it as one. The stored definition counts a kept disk against the tenant\'s allocation and the pools as long as this record has it.' ],
    [ 'workloadsnap_<name>', 'cluster', 'json', 'HPS::Workload::Snapshot (hps-workload snapshot writes an entry before the first leg is taken and completes it after the last, snapshots refreshes what each holds, snapshot-delete and put-back remove entries, destroy --with-snapshots and drop-disk --with-snapshots remove them with the snapshots, rename carries the record to the new name); read by status, snapshots, destroy, drop-disk, forget and the allocation (HPS::Capacity)', 'The snapshots of a workload\'s disks (docs/WORKLOADS.md "Snapshots of a stopped machine\'s disk"): workload (its name), tenant (its owner label when it had one) and snapshots, a list of {name, vm, disk, size_mib (the disk\'s size when it was taken), taken_at, taken_seq, by, state (complete, or partial: not taken on every leg, unusable), note (why a partial one is), held_mib (what the snapshot holds on its legs together, whole MiB, as last read from the nodes; the tenant\'s allocation counts it), legs ({host, dataset, used_bytes, state})}. The entry is self-contained: destroy, drop-disk and rename use it without the definition. It stays through destroy of a machine with a kept disk (the kept disk keeps its snapshots) and is removed with the last snapshot.' ],
    [ 'workloadstorage_<name>', 'cluster', 'json', 'HPS::Workload::Rename (hps-workload rename writes it; destroy and drop-disk remove it with the last of the volumes)', 'The volume names of a renamed workload (docs/WORKLOADS.md "Renaming a workload"): workload (the new name), from (the name it had), at, by, and vms, an object by machine name of the prefix its volumes are named by: <prefix>-<disk> is the zvol, <pool>/enc/vm/<prefix>-<disk>. A workload that was never renamed has no such key and its prefix is <workload>-<machine>. Nothing is renamed on a storage host: the volumes keep the names they were made with and this says which. define and create refuse a workload whose volumes would be named by a prefix in here (two workloads would hold one volume). It is removed when the last volume (machine or kept disk) of the workload is.' ],
    [ 'workloadnet_<name>', 'cluster', 'json', 'HPS::Workload::Net (hps-workload reserve, status, create, destroy --forget)', 'DHCP reservations of a workload\'s NICs (IPS-42): an object by VM name, each a list of {nic (index), net, mac, ip, since}. Made from the NIC\'s lease when first recorded, moved to the new MAC when the VM is re-created, kept by a plain destroy, removed by destroy --forget. Published as services/workload_hosts for the dnsmasq generators.' ],
    [ 'tenant_allocation_<tenant>', 'cluster', 'json', 'hps-tenant-admin (HPS::Allocation set, unset); read by hps-workload define and set --tenant, hps-tenant define, hps-workload capacity', 'The allocation of a tenant (docs/TENANTS.md), plain JSON: mem_mib (MiB of guest memory), vcpus, disk_gib (GiB, every leg of every disk counted), workloads (how many), segments (how many VXLAN segments the tenant may make itself, hps-tenant segment create; 0 or absent: none), nets (the layout networks the tenant may attach to; a segment it makes is added), host (the compute host the workloads the tenant defines through its credential go to; absent when none), disk_hosts (one or two storage hosts that hold the copies of every disk the tenant defines through its credential; needs host; two are a mirror, one needs single_copy; a disk host equal to host is a local leg there) and single_copy (1: the operator chose one copy; never with two disk_hosts; an allocation with neither was stored before the choice existed and refuses a tenant define), labels (the labels the tenant may ask for in the needs of a definition: name or name=value, each once; absent when none; a bare name stands for every value of it) and set_at, set_by. Absent: the tenant has no allocation, so an operator\'s define for it is not held and a tenant cannot define through its credential. One that is stored and not well formed refuses every check that needs it.' ],
);

# Writers whose key is chosen at run time by the caller, so no row can name it.
# They carry the keys above; a key written only through one of these is not
# catalogued and must not be relied on.
my @FREE_FORM = (
    [ 'http/api/api.sh', 'host and cluster registry set and unset through the API: the caller names the key.' ],
    [ 'http/cgi-bin/boot_manager.sh', 'host_variable set and unset (refused with 403 over CGI; kept for the legacy node-manager protocol).' ],
    [ 'lib/functions.d/host-functions.sh', 'host data collection: <prefix>_<field> for each field of the collection.' ],
    [ 'lib/functions.d/os-functions.sh', 'OS registry keys (os.db) are configured by the OS tooling, not catalogued here.' ],
);

sub types () { return map { { name => $_->[0], meaning => $_->[1] } } @TYPES }

sub keys_table () {
    return map {
        { name => $_->[0], scope => $_->[1], type => $_->[2], writer => $_->[3],
          meaning => $_->[4], (defined $_->[5] ? (replaced_by => $_->[5]) : ()) }
    } @KEYS;
}

sub free_form () { return map { { file => $_->[0], meaning => $_->[1] } } @FREE_FORM }

# Shape of a name for matching: every <placeholder> becomes <>.
sub shape ($name) { (my $s = $name) =~ s/<[^<>]*>/<>/g; return $s }

# lookup($scope, $key): the row for a concrete key name (or a pattern as
# written in code), or undef. An exact name wins over a pattern.
sub lookup ($scope, $key) {
    my @rows = grep { $_->{scope} eq $scope } keys_table();
    for my $r (@rows) { return $r if $r->{name} eq $key }
    my $shape = shape($key);
    for my $r (@rows) { return $r if shape($r->{name}) eq $shape }
    for my $r (grep { $_->{name} =~ /</ } @rows) {
        (my $re = quotemeta($r->{name})) =~ s/\\<[^>]*?\\>/.+/g;
        return $r if $key =~ /\A$re\z/;
    }
    return;
}

sub type_of ($scope, $key) {
    my $r = lookup($scope, $key);
    return $r ? $r->{type} : undef;
}

# The type check shared by the typed accessors: value ok for type?
my %CHECK = (
    bool  => sub { $_[0] =~ /\A(?:true|false|1|0)\z/ },
    epoch => sub { $_[0] =~ /\A[0-9]{1,12}\z/ },
    int   => sub { $_[0] =~ /\A-?[0-9]+\z/ },
    number => sub { $_[0] =~ /\A[0-9]+(?:\.[0-9]+)?\z/ },
    mac   => sub { $_[0] =~ /\A[0-9a-f]{12}\z/ },
);

sub valid ($type, $value) {
    my $c = $CHECK{$type} or return 1;
    return defined $value && $c->($value) ? 1 : 0;
}

sub render_markdown () {
    my @t = types();
    my $o = "# Registry keys\n\n"
        . "Generated from `lib/perl/HPS/Registry/Keys.pm` by `bin/hps-registry-keys --markdown`; do not edit by hand.\n"
        . "A name in angle brackets is a pattern: `<n>` stands for a number, `<name>` for a workload name.\n\n"
        . "## Types\n\n| Type | A value of this type is |\n|---|---|\n"
        . join('', map { "| `$_->{name}` | $_->{meaning} |\n" } @t) . "\n";
    for my $scope (qw(system host cluster)) {
        $o .= "## " . ucfirst($scope) . " keys\n\n| Key | Type | Written by | Meaning |\n|---|---|---|---|\n";
        for my $r (grep { $_->{scope} eq $scope } keys_table()) {
            my $m = $r->{meaning};
            $m = "Deprecated, replaced by `$r->{replaced_by}`. $m" if $r->{replaced_by};
            $o .= "| `$r->{name}` | `$r->{type}` | $r->{writer} | $m |\n";
        }
        $o .= "\n";
    }
    $o .= "## Free-form writers\n\nThese write keys chosen by the caller at run time, so no row above can name them.\n\n"
        . "| File | What it writes |\n|---|---|\n"
        . join('', map { "| `$_->{file}` | $_->{meaning} |\n" } free_form()) . "\n";
    $o .= "## Rules\n\n"
        . "- A key holds one type, the one in this table. A boolean-looking name never holds a timestamp.\n"
        . "- Readers use the typed accessors (`host_get_bool`, `host_get_epoch`), which refuse a value of the wrong type and name the key.\n"
        . "- A key is renamed only with a compatibility window: the old key keeps being written for one release and is marked deprecated here.\n"
        . "- Adding a key means adding its row; `t/83-registry-keys.t` fails when code writes a key that has none.\n";
    return $o;
}

1;
