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
  local vs=$1 vm=$2 devkvm=${HPS_CVM_DEV_KVM:-/dev/kvm} sysmod=${HPS_CVM_SYS_MODULE:-/sys/module} dt="" p v nested="unknown" have=no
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
    dt=$("$vs" dumpxml "$CVM_NAME" 2> /dev/null | sed -n "s/^[[:space:]]*<domain[[:space:]].*type=['\"]\([a-z]*\)['\"].*/\1/p" | head -n 1 || true)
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
