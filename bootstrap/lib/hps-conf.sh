# shellcheck shell=bash
# hps-conf.sh - the reader of bootstrap.conf for the scripts of the bootstrap layer (sourced, never run).
#
# ${HPS_PERSIST:-/hps-persist}/bootstrap.conf is parsed, never executed: each line is blank, a comment, or NAME=value
# with a plain value (letters, digits and _ . / : @ % + , - and spaces; optionally in double quotes). Any other line,
# and a name set twice, is an error (the same rule as state-key). Names a script does not use are ignored, because the
# same file carries the settings of every script (docs/BOOTSTRAP.md, "bootstrap.conf").
#
#   conf_load FILE      fills the array CONF; on a problem sets CONF_ERR and returns 1
#   conf_get NAME [DEF] the value, or DEF (empty) when the name is not set
#   conf_check_value KIND VALUE   0 when VALUE is a good KIND: ipv4 cidr bridge console mac name image sha256 yesno

declare -gA CONF=()
CONF_ERR=""

conf_load() {
  local file=$1 line n=0 name val re_q re_p
  CONF=()
  CONF_ERR=""
  re_q='^([A-Z][A-Z0-9_]*)="([A-Za-z0-9_./:@%+, -]*)"$'
  re_p='^([A-Z][A-Z0-9_]*)=([A-Za-z0-9_./:@%+, -]*)$'
  if [[ ! -f $file ]]; then
    CONF_ERR="no configuration file $file"
    return 1
  fi
  while IFS= read -r line || [[ -n $line ]]; do
    n=$((n + 1))
    [[ $line =~ ^[[:space:]]*(#.*)?$ ]] && continue
    if [[ $line =~ $re_q ]] || [[ $line =~ $re_p ]]; then
      name=${BASH_REMATCH[1]}
      val=${BASH_REMATCH[2]}
      if [[ -n ${CONF[$name]+x} ]]; then
        CONF_ERR="$file line $n: $name is set twice"
        return 1
      fi
      CONF[$name]=$val
    else
      # shellcheck disable=SC2034  # CONF_ERR is read by the script that sourced this file
      CONF_ERR="$file line $n is not NAME=value with a plain value"
      return 1
    fi
  done < "$file"
  return 0
}

conf_get() {
  if [[ -n ${CONF[$1]+x} && -n ${CONF[$1]} ]]; then
    printf '%s\n' "${CONF[$1]}"
  else
    printf '%s\n' "${2:-}"
  fi
}

# conf_set FILE NAME=value...   FILE with each NAME set to its value (the line replaced where it is, else added at the end; an
# empty value removes the line); every other line is copied byte for byte. The old file is kept as FILE.prev, and the new one
# takes its place by rename (never half written). The values are plain: the caller has checked them. Returns 1 with CONF_ERR set
# when nothing could be written; the file is then as it was.
# shellcheck disable=SC2034  # CONF_ERR is read by the script that sourced this file
conf_set() {
  local file=$1 line last=0 kv name val tmp prev
  shift
  local -A want=() placed=()
  local -a order=()
  for kv in "$@"; do
    name=${kv%%=*}
    val=${kv#*=}
    [[ $name =~ ^[A-Z][A-Z0-9_]*$ && $val =~ ^[A-Za-z0-9_./:@%+,-]*$ ]] || { CONF_ERR="conf_set: not a plain NAME=value: $kv"; return 1; }
    want[$name]=$val
    order+=("$name")
  done
  tmp=$file.new.$$
  prev=$file.prev.new.$$
  {
    while :; do
      if IFS= read -r line; then
        last=0
      elif [[ -n $line ]]; then
        last=1
      else
        break
      fi
      if [[ $line =~ ^([A-Z][A-Z0-9_]*)= && -n ${want[${BASH_REMATCH[1]}]+x} ]]; then
        name=${BASH_REMATCH[1]}
        if [[ -n ${want[$name]} ]]; then printf '%s=%s\n' "$name" "${want[$name]}"; fi
        placed[$name]=1
        continue
      fi
      if ((last)); then printf '%s' "$line"; else printf '%s\n' "$line"; fi
    done < "$file"
    ((!last)) || printf '\n'
    for name in "${order[@]}"; do
      if [[ -z ${placed[$name]+x} && -n ${want[$name]} ]]; then printf '%s=%s\n' "$name" "${want[$name]}"; fi
    done
  } > "$tmp" 2> /dev/null || { rm -f -- "$tmp"; CONF_ERR="cannot write $tmp"; return 1; }
  chmod --reference="$file" -- "$tmp" 2> /dev/null || true
  cp -p -- "$file" "$prev" 2> /dev/null || { rm -f -- "$tmp" "$prev"; CONF_ERR="cannot copy $file"; return 1; }
  if ! mv -f -- "$prev" "$file.prev"; then rm -f -- "$tmp" "$prev"; CONF_ERR="cannot keep $file.prev"; return 1; fi
  if ! mv -f -- "$tmp" "$file"; then rm -f -- "$tmp"; CONF_ERR="cannot replace $file"; return 1; fi
  return 0
}

# ---- the container store of the boot server (docs/BOOTSTRAP.md, "The boot server on a disk host") ------------------------------------
# The layer runs from a live-boot root that is an overlayfs, which podman's overlay driver cannot sit on. The store of the boot server
# container is on the state volume instead: one storage.conf, named through CONTAINERS_STORAGE_CONF (the unit sets it too), puts the
# graph root at <state>/containers/storage and the run root under /run. Every podman call of the layer's scripts runs after
# ips_storage_use. Test hooks: HPS_IPSCMD_STATE_MOUNTED (1 or 0 in place of the mount test), HPS_IPS_STORAGE_CONF, HPS_IPS_RUNROOT.

# ips_state_mounted DIR: the state volume is mounted at DIR
ips_state_mounted() {
  if [[ -n ${HPS_IPSCMD_STATE_MOUNTED:-} ]]; then
    [[ $HPS_IPSCMD_STATE_MOUNTED == 1 ]]
    return
  fi
  findmnt -n --mountpoint "$1" > /dev/null 2>&1
}

# ips_storage_use STATE: refuses (returns 1, CONF_ERR set) while the state volume is not mounted at STATE, so that the store is never
# made on the RAM root; else writes the storage.conf (by rename) and exports CONTAINERS_STORAGE_CONF.
# shellcheck disable=SC2034  # CONF_ERR is read by the script that sourced this file
ips_storage_use() {
  local state=$1 conf=${HPS_IPS_STORAGE_CONF:-/run/hps/ips-containers-storage.conf} run=${HPS_IPS_RUNROOT:-/run/hps-ips/containers}
  if ! ips_state_mounted "$state"; then
    CONF_ERR="the state volume is not mounted at $state (hps-state.target): the container store lives on it and is never put on the RAM root"
    return 1
  fi
  if ! { mkdir -p -- "${conf%/*}" "$run" "$state/containers/storage" \
    && printf '# written by the HPS layer bundle at every start of hps-ips.service\n[storage]\ndriver = "overlay"\nrunroot = "%s"\ngraphroot = "%s/containers/storage"\n' \
      "$run" "$state" > "$conf.new.$$" \
    && mv -f -- "$conf.new.$$" "$conf"; } 2> /dev/null; then
    rm -f -- "$conf.new.$$" 2> /dev/null || true
    CONF_ERR="cannot write the storage configuration $conf or make $state/containers/storage"
    return 1
  fi
  export CONTAINERS_STORAGE_CONF=$conf
}

# The mark that the container store has been used by the host's full root since the boot: bootstrap-ips-prepare (the unit's ExecStartPre) and
# bootstrap-ips-load (podman in a transient unit) write it after their first podman call of the boot. It sits beside the storage.conf, in /run,
# so it is gone at a restart like the store's runroot. A script that runs in the agent's executor (no CAP_MKNOD, no CAP_SYS_CHROOT) asks
# podman about the store only when the mark is there: the first podman call after the boot makes the runroot's cached checks (the overlay
# driver's whiteout probe among them), and made without those capabilities it records a result every later podman reads.
# Test hooks: HPS_IPS_STORE_MARKER (the file; default ips-store-used beside the storage.conf).
ips_store_marker() {
  local conf=${HPS_IPS_STORAGE_CONF:-/run/hps/ips-containers-storage.conf}
  printf '%s' "${HPS_IPS_STORE_MARKER:-${conf%/*}/ips-store-used}"
}

# ips_store_used: the mark is there, or hps-ips.service is active (the store was initialised by root since the boot). A unit that is running
# proves it: a host that started the unit under a prepare older than the mark has none, and must not lose its status reads until the unit's next
# start. The mark is then written for the next call; the write may fail (the executor may not write there) and is not needed for the answer.
# Test hook: HPS_IPS_SYSTEMCTL (the systemctl command).
ips_store_used() {
  [[ -f $(ips_store_marker) ]] && return 0
  "${HPS_IPS_SYSTEMCTL:-systemctl}" is-active --quiet hps-ips.service 2> /dev/null || return 1
  ips_store_mark 2> /dev/null || true
  return 0
}

# ips_store_mark: write the mark (failure to write it is not an error: the status reads then say the store is not known)
ips_store_mark() {
  local m
  m=$(ips_store_marker)
  { printf 'the container store was used by root at %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$m.new.$$" && mv -f -- "$m.new.$$" "$m"; } 2> /dev/null \
    || rm -f -- "$m.new.$$" 2> /dev/null || true
  return 0
}

conf_check_value() {
  local kind=$1 v=$2 o='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])' p
  case $kind in
    ipv4) [[ $v =~ ^$o\.$o\.$o\.$o$ ]] ;;
    cidr)
      [[ $v =~ ^($o\.$o\.$o\.$o)/([0-9]{1,2})$ ]] || return 1
      p=${BASH_REMATCH[6]}
      ((p >= 8 && p <= 30))
      ;;
    bridge) [[ $v =~ ^br-[a-z0-9-]{1,12}$ ]] ;;
    console) [[ $v =~ ^ttyS[0-3]$ ]] ;;
    mac) [[ $v =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ ]] ;;
    name) [[ $v =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] ;;
    image) [[ $v =~ ^[a-z0-9][a-z0-9._/:@-]{0,254}$ && $v != *..* ]] ;;
    sha256) [[ $v =~ ^[0-9a-f]{64}$ ]] ;;
    yesno) [[ $v == yes || $v == no ]] ;;
    *) return 1 ;;
  esac
}

# ---- the cluster VM of a disk host (docs/BOOTSTRAP.md, "The cluster VM") ----------------------------------------------------------------
# The record is in bootstrap.conf: CLUSTER_VM_REGISTRY_MAC, CLUSTER_VM_NIC_MAC, CLUSTER_VM_MEMORY_MIB, CLUSTER_VM_VCPUS, CLUSTER_VM_BRIDGE and
# CLUSTER_VM_DISKS (the whole disks by stable id, comma separated, in the order of the registry record). The VM has one name, because the
# names its disks have inside it (<vm>-d<N>) come from it. Test hooks: HPS_CVM_SYSTEMCTL, HPS_CVM_VIRSH, HPS_DISK_BY_ID.
CVM_NAME=cluster-vm
CVM_UNIT=hps-cluster-vm.service

# unit_diag UNIT: why a unit is in the state it is in, read only and bounded: the properties systemd keeps (ActiveState, SubState, Result and
# ExecMainStatus) and the last 15 lines of the unit's journal (journalctl -u UNIT -n 15 --no-pager, each line cut at 300
# characters). A unit that fails or is tried again says here what its start said. Test hooks: HPS_CVM_SYSTEMCTL, HPS_CVM_JOURNALCTL.
unit_diag() {
  local u=$1 sc=${HPS_CVM_SYSTEMCTL:-systemctl} jc=${HPS_CVM_JOURNALCTL:-journalctl} props=""
  if command -v "$sc" > /dev/null 2>&1; then
    props=$("$sc" show "$u" -p ActiveState -p SubState -p Result -p ExecMainStatus 2> /dev/null | tr '\n' ' ' || true)
  fi
  echo "unit result: ${props:-not known}"
  if command -v "$jc" > /dev/null 2>&1; then
    echo "journal of $u (last 15 lines):"
    { "$jc" -u "$u" -n 15 --no-pager 2> /dev/null || true; } | head -n 15 | cut -c1-300 | sed 's/^/  /' || true
  else
    echo "journal of $u: not read (no journalctl)"
  fi
}

# cluster_vm_report: what cluster-vm-status and the cluster-vm section of disk-show say, from the CONF that conf_load filled. Read only.
cluster_vm_report() {
  local nic id n=0 have=0 unit vm st present sc=${HPS_CVM_SYSTEMCTL:-systemctl} vs=${HPS_CVM_VIRSH:-virsh} byid=${HPS_DISK_BY_ID:-/dev/disk/by-id}
  local -a ids=()
  nic=$(conf_get CLUSTER_VM_NIC_MAC)
  if [[ -z $nic ]]; then
    echo "record: none in bootstrap.conf (hps-bootstrap cluster-vm HOST --mac MAC --disk ID ...)"
  else
    echo "record: yes"
    echo "name: $CVM_NAME"
    echo "registry MAC: $(conf_get CLUSTER_VM_REGISTRY_MAC)"
    echo "NIC MAC: $nic"
    echo "memory: $(conf_get CLUSTER_VM_MEMORY_MIB) MiB"
    echo "vcpus: $(conf_get CLUSTER_VM_VCPUS)"
    echo "bridge: $(conf_get CLUSTER_VM_BRIDGE "$(conf_get BOOT_BRIDGE br-prov) (the boot bridge)")"
    IFS=, read -r -a ids <<< "$(conf_get CLUSTER_VM_DISKS)"
    for id in "${ids[@]}"; do
      [[ -n $id ]] || continue
      n=$((n + 1))
      if [[ -e $byid/$id ]]; then present=yes; have=$((have + 1)); else present=no; fi
      echo "disk $n: $id present=$present"
    done
  fi
  if command -v "$sc" > /dev/null 2>&1; then
    unit=$("$sc" is-active "$CVM_UNIT" 2> /dev/null || true)
    unit=${unit:-inactive}
  else
    unit="unknown (no systemctl)"
  fi
  echo "unit $CVM_UNIT: $unit"
  if command -v "$vs" > /dev/null 2>&1; then
    st=$("$vs" domstate "$CVM_NAME" 2> /dev/null | head -n 1 || true)
    vm=${st:-not defined}
  else
    vm="unknown (no virsh)"
  fi
  echo "VM $CVM_NAME: $vm"
  cluster_vm_virtualisation "$vs" "$vm"
  unit_diag "$CVM_UNIT"
  echo "CLUSTER-VM-STATUS record=$([[ -n $nic ]] && echo yes || echo no) unit=${unit// /_} vm=${vm// /_} disks=$have/$n"
}

# ---- operator verbs in the container (docs/BOOTSTRAP.md, "Operator verbs in the container") -------------------------------------------
# ips_op_policy DIR: whether `hps-bootstrap ips-op` may run in the container of this host, from the CONF that conf_load filled and the
# seed record DIR/ips-seed.meta of the state volume. Returns 0 (allowed) or 1 (not); IPS_OP_WHY holds the reason in one line.
# IPS_OP=no in bootstrap.conf refuses in every case; IPS_OP=yes allows; with no IPS_OP the cluster must have been made by
# `ips-seed --new-cluster` (the record has a new_cluster= line; a seed from a replica does not keep it).
# shellcheck disable=SC2034  # IPS_OP_WHY is read by the script that sourced this file
ips_op_policy() {
  local dir=$1 op nc=""
  op=$(conf_get IPS_OP)
  case $op in
    no) IPS_OP_WHY="IPS_OP=no in bootstrap.conf"; return 1 ;;
    yes) IPS_OP_WHY="IPS_OP=yes in bootstrap.conf"; return 0 ;;
    "") ;;
    *) IPS_OP_WHY="IPS_OP in bootstrap.conf is yes or no: '$op'"; return 1 ;;
  esac
  if [[ -f $dir/ips-seed.meta ]]; then
    nc=$(sed -n 's/^new_cluster=\([a-z0-9-]\{1,63\}\)$/\1/p' "$dir/ips-seed.meta" | head -n 1 || true)
  fi
  if [[ -n $nc ]]; then
    IPS_OP_WHY="the cluster $nc was made by ips-seed --new-cluster"
    return 0
  fi
  IPS_OP_WHY="the cluster of the container was not made by ips-seed --new-cluster (no new_cluster in ips-seed.meta) and IPS_OP is not yes (hps-bootstrap ips-net HOST --allow-op)"
  return 1
}

# cluster_vm_virtualisation VIRSH VMSTATE: one line, `virtualisation: ...`, whether the cluster VM runs with hardware virtualisation. The
# libvirt domain says what it asks for (the type attribute of <domain> in `virsh dumpxml`: kvm or qemu), /dev/kvm says whether the layer can
# give it, and the nested setting the layer applied (KVM_NESTED, written by layer-init) is read back from /sys/module/kvm_*/parameters/nested.
#   virtualisation: kvm (nested Y on this host)         domain type kvm, /dev/kvm exists
#   virtualisation: emulated (no /dev/kvm)              domain type qemu, no /dev/kvm
#   virtualisation: emulated (domain type qemu; /dev/kvm exists)
#   virtualisation: kvm asked for, no /dev/kvm (the VM cannot start)   vm-define always writes type kvm and does not look for /dev/kvm
#   virtualisation: not known (...)                     no virsh, or the VM is not defined (its /dev/kvm and nested setting are still said)
# Test hooks: HPS_CVM_DEV_KVM (default /dev/kvm), HPS_CVM_SYS_MODULE (default /sys/module).
cluster_vm_virtualisation() {
  local vs=$1 vm=$2 vmname=${3:-$CVM_NAME} devkvm=${HPS_CVM_DEV_KVM:-/dev/kvm} sysmod=${HPS_CVM_SYS_MODULE:-/sys/module} dt="" p v nested="unknown" have=no
  [[ -e $devkvm ]] && have=yes
  for p in "$sysmod"/kvm_*/parameters/nested; do
    [[ -r $p ]] || continue
    v=$(head -n 1 "$p" 2> /dev/null || true)
    case $v in
      Y | y | 1) nested=Y ;;
      N | n | 0) nested=N ;;
    esac
    break
  done
  if command -v "$vs" > /dev/null 2>&1 && [[ $vm != "not defined" && $vm != unknown* ]]; then
    dt=$("$vs" dumpxml "$vmname" 2> /dev/null | sed -n "s/^[[:space:]]*<domain[[:space:]].*type=['\"]\([a-z]*\)['\"].*/\1/p" | head -n 1 || true)
  fi
  case $dt in
    kvm)
      if [[ $have == yes ]]; then echo "virtualisation: kvm (nested $nested on this host)"
      else echo "virtualisation: kvm asked for, no /dev/kvm (the VM cannot start)"; fi
      ;;
    qemu)
      if [[ $have == yes ]]; then echo "virtualisation: emulated (domain type qemu; /dev/kvm exists)"
      else echo "virtualisation: emulated (no /dev/kvm)"; fi
      ;;
    "") echo "virtualisation: not known (the VM is not defined, or virsh is not there; /dev/kvm $([[ $have == yes ]] && echo exists || echo missing), nested $nested on this host)" ;;
    *) echo "virtualisation: not known (domain type '$dt'; /dev/kvm $([[ $have == yes ]] && echo exists || echo missing))" ;;
  esac
}

# ---- the layer's own disks (shared by bootstrap-cluster-vm and bootstrap-host-vm) -----------------------------------------------------
# layer_own_disks: the real paths of the whole disks the layer itself holds, one per line, from the facts disk-show reports (lsblk): the
# partitions and arrays with the layer's labels, STATE_DEVICE and what hps-persist is mounted from, each followed down to its disks. Reads
# the CONF that conf_load filled (RECOVERY_LABEL, STATE_DEVICE) and $PERSIST (default HPS_PERSIST, else /hps-persist).
layer_own_disks() {
  local line seed rx label plabel rl s persist=${PERSIST:-${HPS_PERSIST:-/hps-persist}}
  local -a seeds=()
  rl=$(conf_get RECOVERY_LABEL)
  rx='^PATH="([^"]*)" TYPE="([^"]*)" LABEL="([^"]*)" PARTLABEL="([^"]*)"$'
  while IFS= read -r line; do
    [[ $line =~ $rx ]] || continue
    label=${BASH_REMATCH[3]} plabel=${BASH_REMATCH[4]}
    case $label in hps-boot | hps-boot-b | hps-persist) seeds+=("${BASH_REMATCH[1]}") ;; esac
    case $plabel in hps-bios | hps-esp | hps-boot | hps-persist | hps-state) seeds+=("${BASH_REMATCH[1]}") ;; esac
    if [[ -n $rl && $label == "$rl" ]]; then seeds+=("${BASH_REMATCH[1]}"); fi
  done < <(lsblk -P -o PATH,TYPE,LABEL,PARTLABEL 2> /dev/null || true)
  s=$(conf_get STATE_DEVICE)
  [[ -z $s ]] || seeds+=("$s")
  s=$(findmnt -n -o SOURCE --target "$persist" 2> /dev/null | head -n 1 || true)
  [[ -z $s || $s != /dev/* ]] || seeds+=("$s")
  for seed in "${seeds[@]}"; do
    [[ -e $seed ]] || continue
    while IFS= read -r line; do
      [[ $line =~ ^([^[:space:]]+)[[:space:]]+disk$ ]] && readlink -f -- "${BASH_REMATCH[1]}"
    done < <(lsblk -s -n -l -o PATH,TYPE -- "$seed" 2> /dev/null || true)
  done | sort -u
}

# ---- the host VMs of a disk host (docs/BOOTSTRAP.md, "Host VMs") -----------------------------------------------------------------------
# A host that has no cluster VM runs several named VMs above the layer. One record per VM, one file each: <persist>/host-vms/NAME.conf, in
# the format of bootstrap.conf, with HOST_VM_NAME, HOST_VM_ORDER (0 to 99; lower starts first), HOST_VM_REGISTRY_MAC, HOST_VM_NIC_MAC,
# HOST_VM_MEMORY_MIB, HOST_VM_VCPUS, HOST_VM_BRIDGES (br-NAME, comma separated; the first carries the NIC MAC and boots from the network)
# and HOST_VM_DISKS (whole disks by stable id, comma separated; absent when the VM has none). One unit instance per VM,
# hps-host-vm@NAME.service. Test hooks: HPS_HVM_DIR, HPS_HVM_UNIT_DIR (default /run/systemd/system), HPS_CVM_SYSTEMCTL, HPS_CVM_VIRSH,
# HPS_DISK_BY_ID.
hvm_unit() { printf 'hps-host-vm@%s.service' "$1"; }

hvm_dir() { printf '%s\n' "${HPS_HVM_DIR:-${HPS_PERSIST:-/hps-persist}/host-vms}"; }

# hvm_get NAME KEY [DEF]: a value of the record of NAME; read in a subshell, so the CONF of bootstrap.conf stays as it is
hvm_get() {
  local f
  f="$(hvm_dir)/$1.conf"
  ( conf_load "$f" > /dev/null 2>&1 && conf_get "$2" "${3:-}" ) || printf '%s\n' "${3:-}"
}

# hvm_names: the names that have a record, in the order they start (HOST_VM_ORDER, then the name), one per line
hvm_names() {
  local f n o d
  d=$(hvm_dir)
  for f in "$d"/*.conf; do
    [[ -f $f ]] || continue
    n=${f##*/}
    n=${n%.conf}
    o=$(hvm_get "$n" HOST_VM_ORDER 0)
    [[ $o =~ ^[0-9]{1,2}$ ]] || o=0
    printf '%02d %s\n' "$((10#$o))" "$n"
  done | LC_ALL=C sort | while read -r _ n; do printf '%s\n' "$n"; done
}

# hvm_write_dropins: for each VM, a drop-in that orders its instance after every instance of a lower order (ordering only: nothing is
# required, so a VM that fails to start holds back no other). systemd stops in the reverse order, so a host's shutdown stops the VMs of the
# highest order first. Drop-ins of VMs with no record are removed. The caller reloads systemd.
hvm_write_dropins() {
  local ud=${HPS_HVM_UNIT_DIR:-/run/systemd/system} d n m o mo dd after
  local -a names=()
  mkdir -p "$ud"
  for d in "$ud"/hps-host-vm@*.service.d; do
    [[ -d $d ]] || continue
    n=${d##*/hps-host-vm@}
    n=${n%.service.d}
    [[ -f "$(hvm_dir)/$n.conf" ]] || rm -rf -- "$d"
  done
  mapfile -t names < <(hvm_names)
  for n in "${names[@]}"; do
    o=$(hvm_get "$n" HOST_VM_ORDER 0)
    after=""
    for m in "${names[@]}"; do
      mo=$(hvm_get "$m" HOST_VM_ORDER 0)
      if ((10#$mo < 10#$o)); then after+=" $(hvm_unit "$m")"; fi
    done
    dd="$ud/$(hvm_unit "$n").d"
    if [[ -n $after ]]; then
      mkdir -p "$dd"
      printf '# written by the HPS layer: this VM starts after the VMs of a lower order\n[Unit]\nAfter=%s\n' "${after# }" > "$dd/10-order.conf.new.$$"
      mv -f -- "$dd/10-order.conf.new.$$" "$dd/10-order.conf"
    else
      rm -rf -- "$dd"
    fi
  done
}

# hvm_reason_token TEXT: libvirt's reason words as one lower-case token of a-z and 0-9 ("I/O error" and "ioerror" are both ioerror); unknown
# when there is none (the rule of vm-resume's reason_token).
hvm_reason_token() {
  local t
  t=$(printf '%s' "${1,,}" | tr -d -c 'a-z0-9' || true)
  printf '%s\n' "${t:-unknown}"
}

# hvm_vm_reason VIRSH NAME: the reason of the state of the VM, from `virsh -c qemu:///system domstate --reason NAME` ("paused (I/O error)"),
# as a token; unknown when virsh does not say.
hvm_vm_reason() {
  local out r=""
  out=$("$1" -c qemu:///system domstate --reason "$2" 2> /dev/null | head -n 1 || true)
  if [[ $out == *" ("*")"* ]]; then
    r=${out#*(}
    r=${r%%)*}
  fi
  hvm_reason_token "$r"
}

# hvm_qemu_log_tail NAME: the last 15 lines of the QEMU log of the VM (each cut at 300 characters), under a heading; a log that is missing
# or cannot be read is said in one line. Never fails. Test hook: HPS_HVM_QEMU_LOG_DIR (default /var/log/libvirt/qemu).
hvm_qemu_log_tail() {
  local f=${HPS_HVM_QEMU_LOG_DIR:-/var/log/libvirt/qemu}/$1.log
  if [[ -r $f && -f $f ]]; then
    echo "  qemu log of $1 (last 15 lines):"
    { tail -n 15 -- "$f" 2> /dev/null || true; } | cut -c1-300 | sed 's/^/    /' || true
  else
    echo "  qemu log of $1: not read ($f is missing or not readable)"
  fi
  return 0
}

# host_vm_report [NAME]: what host-vm-status says, from the records, systemctl and virsh. Read only.
host_vm_report() {
  local only=${1:-} n sc=${HPS_CVM_SYSTEMCTL:-systemctl} vs=${HPS_CVM_VIRSH:-virsh} byid=${HPS_DISK_BY_ID:-/dev/disk/by-id}
  local unit vm st id i have total count=0 up=0 run=0 ids bridges reason
  local -a names=() list=()
  mapfile -t names < <(hvm_names)
  for n in "${names[@]}"; do
    [[ -z $only || $only == "$n" ]] && list+=("$n")
  done
  if [[ -n $only && ${#list[@]} -eq 0 ]]; then
    echo "record: none for $only in $(hvm_dir) (hps-bootstrap host-vm-add HOST NAME ...)"
  fi
  if [[ -n $(conf_get CLUSTER_VM_NIC_MAC) ]]; then echo "cluster VM record: yes (a host has either a cluster VM or host VMs)"; fi
  for n in "${list[@]}"; do
    count=$((count + 1))
    echo "vm $n: record yes"
    echo "  order: $(hvm_get "$n" HOST_VM_ORDER)"
    echo "  registry MAC: $(hvm_get "$n" HOST_VM_REGISTRY_MAC)"
    echo "  NIC MAC: $(hvm_get "$n" HOST_VM_NIC_MAC)"
    echo "  memory: $(hvm_get "$n" HOST_VM_MEMORY_MIB) MiB"
    echo "  vcpus: $(hvm_get "$n" HOST_VM_VCPUS)"
    sv=$(hvm_get "$n" HOST_VM_SMBIOS_VENDOR)
    if [[ -n $sv ]]; then
      sp=$(hvm_get "$n" HOST_VM_SMBIOS_PRODUCT) ss=$(hvm_get "$n" HOST_VM_SMBIOS_SERIAL)
      echo "  smbios: vendor ${sv//%20/ }, product ${sp//%20/ }${ss:+, serial ${ss//%20/ }}"
    fi
    bridges=$(hvm_get "$n" HOST_VM_BRIDGES)
    echo "  bridges: ${bridges:-none}"
    ids=$(hvm_get "$n" HOST_VM_DISKS)
    i=0 have=0 total=0
    local -a dl=()
    IFS=, read -r -a dl <<< "$ids"
    for id in "${dl[@]}"; do
      [[ -n $id ]] || continue
      i=$((i + 1)) total=$((total + 1))
      if [[ -e $byid/$id ]]; then st=yes; have=$((have + 1)); else st=no; fi
      echo "  disk $i: $id present=$st"
    done
    ((total > 0)) || echo "  disks: none (the VM boots from the network into RAM)"
    if command -v "$sc" > /dev/null 2>&1; then
      unit=$("$sc" is-active "$(hvm_unit "$n")" 2> /dev/null || true)
      unit=${unit:-inactive}
    else
      unit="unknown (no systemctl)"
    fi
    echo "  unit $(hvm_unit "$n"): $unit"
    if command -v "$vs" > /dev/null 2>&1; then
      st=$("$vs" domstate "$n" 2> /dev/null | head -n 1 || true)
      vm=${st:-not defined}
    else
      vm="unknown (no virsh)"
    fi
    reason=""
    if [[ $vm == paused ]]; then
      reason=$(hvm_vm_reason "$vs" "$n")
      echo "  VM $n: $vm ($reason)"
    elif [[ $vm != running && $vm != "not defined" && $vm != unknown* ]]; then
      echo "  VM $n: $vm ($(hvm_vm_reason "$vs" "$n"))"
    else
      echo "  VM $n: $vm"
    fi
    echo -n "  "
    cluster_vm_virtualisation "$vs" "$vm" "$n"
    unit_diag "$(hvm_unit "$n")" | sed 's/^/  /'
    if [[ $vm == paused || ( $unit == active && ( $vm == crashed || $vm == "shut off" ) ) ]]; then
      hvm_qemu_log_tail "$n"
    fi
    [[ $unit != active ]] || up=$((up + 1))
    [[ $vm != running ]] || run=$((run + 1))
    echo "HOST-VM name=$n order=$(hvm_get "$n" HOST_VM_ORDER) unit=${unit// /_} vm=${vm// /_} disks=$have/$total${reason:+ reason=$reason}"
  done
  echo "HOST-VM-STATUS vms=$count active=$up running=$run"
}
