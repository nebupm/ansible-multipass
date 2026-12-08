#!/usr/bin/env bash
#
# ansible-lab.sh - declarative Ansible lab on Multipass (Ubuntu), driven by a JSON config.
#
# Usage:
#   ansible-lab.sh create      --config configs/lab1.json [--dry-run]   build the lab (no-op if already matching)
#   ansible-lab.sh update      --config configs/lab1.json [-y] [--dry-run]   reconcile lab with the config
#   ansible-lab.sh add-node    --config configs/lab1.json NAME [--cpus N] [--memory 2G] [--disk 10G] [-y]
#   ansible-lab.sh modify-node --config configs/lab1.json NAME [--cpus N] [--memory 2G] [--disk 10G] [-y]
#   ansible-lab.sh remove-node --config configs/lab1.json NAME [-y]
#   ansible-lab.sh destroy     (--config configs/lab1.json | --lab NAME) [-y]
#   ansible-lab.sh status      (--config configs/lab1.json | --lab NAME)
#
# Rules:
#   * --config is mandatory for anything that builds or changes a lab.
#   * Lab identity is immutable: lab_name, image and the control node's name cannot change
#     on an existing lab. Only VM specs (cpus/memory/disk) may change.
#   * Multipass cannot resize a VM in place, so a spec change DELETES and RECREATES that VM
#     (after confirmation, or -y).
#   * Requested resources are checked against this host (minus host_reserve) before any VM
#     is touched. Other labs under labs/ count against capacity too.
#   * Everything per lab lives in labs/<lab_name>/ : state.json (what is deployed),
#     config.applied.json, inventory.ini, ansible.cfg, <lab_name>_ssh_config.
#   * VMs are named <lab_name>-<name> so labs never collide.
#
# Needs: multipass, jq. Written for the bash 3.2 that ships with macOS.

set -euo pipefail

SCRIPT_NAME="$(basename "$0")"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LABS_DIR="${LABS_DIR:-$SCRIPT_DIR/labs}"
ANSIBLE_HOME="/home/ansible"
PROJECT_DIR="${ANSIBLE_HOME}/ansible-lab"
TMP="$(mktemp -d)"
RESTORE_CONFIG=""   # set while a node command has edited --config but not yet applied it

log()  { printf '\n==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
restore_config() {
  if [[ -n "$RESTORE_CONFIG" && -f "$TMP/config.orig" ]]; then
    cp "$TMP/config.orig" "$RESTORE_CONFIG"
    echo "Config file left unchanged: $RESTORE_CONFIG" >&2
  fi
  RESTORE_CONFIG=""
}
die()  { printf 'ERROR: %s\n' "$*" >&2; restore_config; exit 1; }
trap 'rm -rf "$TMP"' EXIT

usage() {  # print the leading comment block (from line 3) up to the first non-comment line
  awk 'NR>=3 { if ($0 !~ /^#/) exit; sub(/^# ?/, ""); print }' "$0"
  exit "${1:-1}"
}

# ------------------------------------------------------------------ helpers
vm_exists()  { multipass info "$1" </dev/null >/dev/null 2>&1; }
mp_exec()    { multipass exec "$@" </dev/null; }   # never inherit the terminal's stdin
vm_ip()      { multipass info "$1" 2>/dev/null </dev/null | awk '/^IPv4/ {print $2; exit}'; }
vm_state()   { multipass info "$1" 2>/dev/null </dev/null | awk '/^State:/ {print $2; exit}'; }
in_list()    { local w="$1" x; for x in $2; do [[ "$x" == "$w" ]] && return 0; done; return 1; }
valid_name() { [[ "$1" =~ ^[a-z][a-z0-9-]{0,30}$ ]]; }

# "2G" / "512M" -> MB
to_mb() {
  case "$1" in
    *G) echo $(( ${1%G} * 1024 )) ;;
    *M) echo "${1%M}" ;;
    *)  die "bad size '$1' (use e.g. 512M or 2G)" ;;
  esac
}

# Run a command with stdin closed and a time limit (macOS has no timeout(1)).
# Output goes to $TMP/limited.out. Returns 124 if the limit was hit.
run_limited() {
  local secs="$1" i=0 pid; shift
  "$@" </dev/null >"$TMP/limited.out" 2>&1 &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    if (( i >= secs * 10 )); then
      kill "$pid" 2>/dev/null || true; sleep 0.3; kill -9 "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      return 124
    fi
    sleep 0.1; i=$((i + 1))
  done
  wait "$pid"
}

confirm() {  # confirm <prompt>; honours -y
  local ans
  (( ASSUME_YES )) && return 0
  read -r -p "$1 [y/N] " ans || return 1
  [[ "$ans" =~ ^[Yy]$ ]]
}

# --------------------------------------------------------------- config
cfg() { jq -r "$1" "$CONFIG"; }

abs_path() {  # expand a leading ~ and make the path absolute
  local p="${1/#\~/$HOME}"
  [[ "$p" == /* ]] || p="$PWD/$p"
  echo "$p"
}

tilde() {  # show a path under $HOME as ~/..., so generated files do not embed the home directory
  case "$1" in "$HOME"/*) echo "~/${1#"$HOME"/}" ;; *) echo "$1" ;; esac
}

check_ssh_keys() {  # fail fast: the configured key must be usable before any VM is touched
  command -v ssh-keygen >/dev/null || die "ssh-keygen not found"
  [[ -f "$SSH_PUB" ]]  || die "ssh.public_key_file not found: $SSH_PUB"
  ssh-keygen -l -f "$SSH_PUB" >/dev/null 2>&1 || die "ssh.public_key_file is not a valid SSH public key: $SSH_PUB"
  [[ -f "$SSH_PRIV" ]] || die "ssh.private_key_file not found: $SSH_PRIV"
  SSH_FP="$(ssh-keygen -l -f "$SSH_PUB" | awk '{print $2}')"
}

validate_config() {
  local errs
  errs="$(jq -r '
    def chk(n): [
      (if ((.name|type)!="string") or ((.name//"")|test("^[a-z][a-z0-9-]{0,30}$")|not)
         then "\(n): name must be lowercase letters/digits/hyphens, starting with a letter" else empty end),
      (if ((.cpus|type)!="number") or .cpus<1 or (.cpus|floor)!=.cpus
         then "\(n): cpus must be a positive integer" else empty end),
      (if ((.memory|type)!="string") or ((.memory//"")|test("^[1-9][0-9]*[MG]$")|not)
         then "\(n): memory must look like 512M or 2G" else empty end),
      (if ((.disk|type)!="string") or ((.disk//"")|test("^[1-9][0-9]*[MG]$")|not)
         then "\(n): disk must look like 5G or 10240M" else empty end)
    ][];
    try ([
      (if ((.lab_name|type)!="string") or ((.lab_name//"")|test("^[a-z][a-z0-9-]{0,30}$")|not)
         then "lab_name must be lowercase letters/digits/hyphens, starting with a letter" else empty end),
      (if ((.image|type)!="string") or (.image=="") then "image is required (e.g. \"24.04\")" else empty end),
      (if ((.ssh.public_key_file|type)!="string") or (.ssh.public_key_file=="")
         then "ssh.public_key_file is required (path to your SSH public key)" else empty end),
      (if ((.ssh.private_key_file|type)!="string") or (.ssh.private_key_file=="")
         then "ssh.private_key_file is required (path to the matching private key)" else empty end),
      (if (.control|type)!="object" then "control object is required" else (.control|chk("control")) end),
      (if (.nodes|type)!="array" then "nodes must be an array" else (.nodes[]|chk("node \(.name // "?")")) end),
      (if ((.control|type)=="object") and ((.nodes|type)=="array") then
         ([.control.name]+[.nodes[].name]|group_by(.)|map(select(length>1)|.[0])[]|"duplicate VM name: \(.)")
       else empty end)
    ][]) catch "config does not match the expected schema (see configs/lab1.json)"
  ' "$CONFIG")"
  if [[ -n "$errs" ]]; then
    printf 'ERROR: invalid config %s:\n' "$CONFIG" >&2
    printf '%s\n' "$errs" | sed 's/^/  - /' >&2
    exit 1
  fi
}

load_config() {
  [[ -n "$CONFIG" ]] || die "no config file given: pass --config <file.json>"
  [[ -f "$CONFIG" ]] || die "config file not found: $CONFIG"
  jq -e . "$CONFIG" >/dev/null 2>&1 || die "config is not valid JSON: $CONFIG"
  validate_config
  LAB="$(cfg .lab_name)"
  IMAGE="$(cfg .image)"
  CONTROL_NAME="$(cfg .control.name)"
  SSH_PUB="$(abs_path "$(cfg .ssh.public_key_file)")"
  SSH_PRIV="$(abs_path "$(cfg .ssh.private_key_file)")"
  check_ssh_keys
  RESERVE_CPUS="$(cfg '.host_reserve.cpus // 2')"
  RESERVE_MEM_PCT="$(cfg '.host_reserve.memory_percent // 25')"
  RESERVE_DISK="$(cfg '.host_reserve.disk // "10G"')"
  EXEC_TIMEOUT="$(cfg '.timeouts.exec_seconds // 20')"
  WAIT_ATTEMPTS="$(cfg '.timeouts.wait_attempts // 12')"
  CLOUD_INIT_TIMEOUT="$(cfg '.timeouts.cloud_init_seconds // 900')"
  LAUNCH_TIMEOUT="$(cfg '.timeouts.launch_seconds // 900')"
  set_lab_paths
}

set_lab_paths() {
  LAB_DIR="$LABS_DIR/$LAB"
  STATE="$LAB_DIR/state.json"
  SSH_CONFIG_FILE="$LAB_DIR/${LAB}_ssh_config"
  USER_SSH_DIR="${USER_SSH_DIR:-$HOME/.ssh}"
  USER_LAB_CONFIG="$USER_SSH_DIR/ansible_lab_config"   # umbrella file that Includes each lab's config
  USER_SSH_COPY="$USER_SSH_DIR/${LAB}_ssh_config"
}

desired_lines() {  # role name cpus memory disk (tab separated)
  jq -r '(["control",.control.name,.control.cpus,.control.memory,.control.disk]|@tsv),
         (.nodes[]|["node",.name,.cpus,.memory,.disk]|@tsv)' "$CONFIG"
}
desired_names() { desired_lines | cut -f2 | tr '\n' ' '; }

# --------------------------------------------------------------- state
state_names() {
  [[ -f "$STATE" ]] || return 0
  jq -r '.vms|keys[]' "$STATE" | tr '\n' ' '
}
state_spec() {  # name -> "cpus<TAB>memory<TAB>disk" (empty if untracked)
  [[ -f "$STATE" ]] || return 0
  jq -r --arg n "$1" '.vms[$n] // empty | [.cpus,.memory,.disk]|@tsv' "$STATE"
}
state_write() {  # state_write <jq args...> <filter>; atomic
  jq "$@" "$STATE" > "$STATE.tmp" && mv "$STATE.tmp" "$STATE"
}
state_init() {
  mkdir -p "$LAB_DIR"
  [[ -f "$STATE" ]] || jq -n --arg lab "$LAB" --arg img "$IMAGE" --arg c "$CONTROL_NAME" \
    '{lab:$lab,image:$img,control:$c,ssh_fp:"",vms:{}}' > "$STATE"
}
state_set_vm() {  # role name cpus mem disk
  state_write --arg n "$2" --arg r "$1" --arg vm "${LAB}-$2" --argjson c "$3" --arg m "$4" --arg d "$5" \
    '.vms[$n]={role:$r,vm:$vm,cpus:$c,memory:$m,disk:$d}'
}
state_del_vm() { state_write --arg n "$1" 'del(.vms[$n])'; }

check_identity() {  # lab identity is immutable once the lab exists
  [[ -f "$STATE" ]] || return 0
  local s_img s_ctl
  s_img="$(jq -r .image "$STATE")"; s_ctl="$(jq -r .control "$STATE")"
  [[ "$s_img" == "$IMAGE" ]] || die "image is immutable for an existing lab ('$s_img' -> '$IMAGE'). Destroy and recreate the lab to change it."
  [[ "$s_ctl" == "$CONTROL_NAME" ]] || die "control node name is immutable ('$s_ctl' -> '$CONTROL_NAME'). Destroy and recreate the lab to change it."
}

# ------------------------------------------------------------ capacity
host_cpus()   { sysctl -n hw.ncpu 2>/dev/null || nproc; }
host_mem_mb() {
  local b
  if b="$(sysctl -n hw.memsize 2>/dev/null)"; then echo $(( b / 1048576 ))
  else awk '/^MemTotal:/ {print int($2/1024)}' /proc/meminfo; fi
}
host_free_disk_mb() { mkdir -p "$LABS_DIR"; df -Pk "$LABS_DIR" | awk 'NR==2 {print int($4/1024)}'; }

check_capacity() {
  local role name cpus mem disk
  local want_cpus=0 want_mem=0 new_disk=0 oth_cpus=0 oth_mem=0 f c m
  while IFS=$'\t' read -r role name cpus mem disk; do
    want_cpus=$((want_cpus + cpus)); want_mem=$((want_mem + $(to_mb "$mem")))
    if in_list "$name" "$P_CREATE $P_RECREATE"; then new_disk=$((new_disk + $(to_mb "$disk"))); fi
  done < <(desired_lines)

  for f in "$LABS_DIR"/*/state.json; do   # other labs already consume host capacity
    [[ -f "$f" && "$f" != "$STATE" ]] || continue
    while IFS=$'\t' read -r c m; do
      oth_cpus=$((oth_cpus + c)); oth_mem=$((oth_mem + $(to_mb "$m")))
    done < <(jq -r '.vms[]|[.cpus,.memory]|@tsv' "$f")
  done

  local h_cpus h_mem h_disk avail_cpus avail_mem avail_disk fail=0
  h_cpus="$(host_cpus)"; h_mem="$(host_mem_mb)"; h_disk="$(host_free_disk_mb)"
  avail_cpus=$(( h_cpus - RESERVE_CPUS - oth_cpus ))
  avail_mem=$(( h_mem * (100 - RESERVE_MEM_PCT) / 100 - oth_mem ))
  avail_disk=$(( h_disk - $(to_mb "$RESERVE_DISK") ))

  echo "Capacity check (host: ${h_cpus} CPU, ${h_mem} MB RAM, ${h_disk} MB free disk;" \
       "reserved: ${RESERVE_CPUS} CPU, ${RESERVE_MEM_PCT}% RAM, ${RESERVE_DISK} disk; other labs: ${oth_cpus} CPU, ${oth_mem} MB)"
  printf '  %-6s requested %-8s available %-8s\n' CPU "$want_cpus" "$avail_cpus"
  printf '  %-6s requested %-8s available %-8s (MB)\n' RAM "$want_mem" "$avail_mem"
  printf '  %-6s requested %-8s available %-8s (MB, new disks only)\n' DISK "$new_disk" "$avail_disk"
  (( want_cpus <= avail_cpus )) || { warn "not enough CPUs"; fail=1; }
  (( want_mem  <= avail_mem  )) || { warn "not enough memory"; fail=1; }
  (( new_disk  <= avail_disk )) || { warn "not enough free disk"; fail=1; }
  (( fail == 0 )) || die "requested lab does not fit this host. Reduce the config or host_reserve."
}

# ------------------------------------------------------------- VM plumbing
wait_for_vm() {
  local vm="$1" attempt=1
  while (( attempt <= WAIT_ATTEMPTS )); do
    if run_limited "$EXEC_TIMEOUT" multipass exec "$vm" -- echo ok && grep -q ok "$TMP/limited.out"; then
      return 0
    fi
    echo "  waiting for $vm to answer (${attempt}/${WAIT_ATTEMPTS})"
    attempt=$((attempt + 1)); sleep 3
  done
  warn "$vm did not answer 'multipass exec'. Try: multipass restart $vm"
  return 1
}

wait_cloud_init() {
  local vm="$1" waited=0 out
  log "Waiting for cloud-init on $vm (up to ${CLOUD_INIT_TIMEOUT}s)"
  while (( waited < CLOUD_INIT_TIMEOUT )); do
    run_limited "$EXEC_TIMEOUT" multipass exec "$vm" -- cloud-init status || true
    out="$(cat "$TMP/limited.out" 2>/dev/null || true)"
    case "$out" in
      *"status: error"*) warn "cloud-init error on $vm: multipass exec $vm -- cloud-init status --long"; return 1 ;;
      *"status: done"*)  return 0 ;;
    esac
    sleep 5; waited=$((waited + 5))
  done
  warn "timed out waiting for cloud-init on $vm"
  return 1
}

write_cloud_init() {  # role out
  {
    echo "#cloud-config"
    echo "users:"
    echo "  - default"
    echo "  - name: ansible"
    echo "    gecos: Ansible automation user"
    echo "    shell: /bin/bash"
    echo "    sudo: ALL=(ALL) NOPASSWD:ALL"
    echo "    lock_passwd: true"
    if [[ "$1" == "control" ]]; then
      echo "package_update: true"
      echo "packages:"
      echo "  - ansible"
      echo "  - git"
    fi
  } > "$2"
}

launch_vm() {  # role name cpus mem disk
  local role="$1" name="$2" cpus="$3" mem="$4" disk="$5" vm="${LAB}-$2"
  log "Launching $vm (Ubuntu $IMAGE, ${cpus} CPU, ${mem} RAM, ${disk} disk)"
  write_cloud_init "$role" "$TMP/$name.yaml"
  multipass launch "$IMAGE" --name "$vm" --cpus "$cpus" --memory "$mem" --disk "$disk" \
    --cloud-init "$TMP/$name.yaml" --timeout "$LAUNCH_TIMEOUT"
  state_set_vm "$role" "$name" "$cpus" "$mem" "$disk"   # record as soon as the VM exists
  wait_for_vm "$vm"        || die "$vm launched but is not answering 'multipass exec'"
  wait_cloud_init "$vm"    || die "cloud-init did not finish cleanly on $vm"
}

ensure_running() {  # start any stopped lab VM
  local n vm
  for n in $(state_names); do
    vm="${LAB}-$n"
    [[ "$(vm_state "$vm")" == "Running" ]] || multipass start "$vm" >/dev/null 2>&1 || true
    wait_for_vm "$vm" || die "cannot talk to $vm"
  done
}

# ---------------------------------------------------------------- SSH keys
prepare_host_pubkey() { cat "$SSH_PUB" > "$TMP/host.pub"; }

ensure_control_key() {
  local vm="${LAB}-${CONTROL_NAME}"
  mp_exec "$vm" -- sudo bash -c "
    install -d -m 700 -o ansible -g ansible ${ANSIBLE_HOME}/.ssh
    [ -f ${ANSIBLE_HOME}/.ssh/id_ed25519 ] || sudo -u ansible ssh-keygen -q -t ed25519 -N '' \
      -C ansible@${vm} -f ${ANSIBLE_HOME}/.ssh/id_ed25519"
  mp_exec "$vm" -- sudo cat "${ANSIBLE_HOME}/.ssh/id_ed25519.pub" > "$TMP/control.pub"
}

set_authorized_keys() {  # vm file : authorized_keys becomes EXACTLY the keys in <file>
  local vm="$1" file="$2"
  multipass transfer "$file" "$vm:/tmp/ansible-lab.pub"
  mp_exec "$vm" -- sudo bash -c "
    install -d -m 700 -o ansible -g ansible ${ANSIBLE_HOME}/.ssh
    install -m 600 -o ansible -g ansible /tmp/ansible-lab.pub ${ANSIBLE_HOME}/.ssh/authorized_keys
    rm -f /tmp/ansible-lab.pub"
}

install_all_keys() {
  local n
  log "Installing SSH keys"
  ensure_control_key
  awk 1 "$TMP/control.pub" "$TMP/host.pub" > "$TMP/node_keys.pub"
  for n in $(state_names); do
    # every VM, control included, trusts the control key (control manages itself over ssh too)
    set_authorized_keys "${LAB}-$n" "$TMP/node_keys.pub"
  done
  state_write --arg fp "$SSH_FP" '.ssh_fp=$fp|.keys_layout=2'   # remember what is installed
}

# ------------------------------------------------- inventory (per-lab folder)
write_inventory() {
  local n ip priv="private_key_file = $(tilde "$SSH_PRIV")"
  : > "$TMP/ips"
  for n in $(state_names); do
    ip="$(vm_ip "${LAB}-$n")"; [[ -n "$ip" ]] || die "could not determine IP for ${LAB}-$n"
    printf '%s %s\n' "$n" "$ip" >> "$TMP/ips"
  done
  {
    echo "# Generated by $SCRIPT_NAME for lab '$LAB' - overwritten on every run, do not edit."
    echo "[controllers]"
    awk -v c="$CONTROL_NAME" '$1==c {printf "%s ansible_host=%s\n", $1, $2}' "$TMP/ips"
    echo; echo "[managed]"
    awk -v c="$CONTROL_NAME" '$1!=c {printf "%s ansible_host=%s\n", $1, $2}' "$TMP/ips"
    echo; echo "[all:vars]"
    echo "ansible_user=ansible"
    echo "ansible_python_interpreter=/usr/bin/python3"
    # self-contained: works with plain '-i' from any directory (ansible.cfg is only read from the cwd)
    echo "ansible_ssh_private_key_file=$(tilde "$SSH_PRIV")"
    echo "ansible_ssh_common_args='-o IdentitiesOnly=yes -o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no'"
  } > "$LAB_DIR/inventory.ini"

  cat > "$LAB_DIR/ansible.cfg" <<EOF
[defaults]
inventory = ./inventory.ini
interpreter_python = auto_silent
host_key_checking = False
${priv}

[ssh_connection]
pipelining = True
ssh_args = -o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no
EOF
}

write_ssh_config() {  # ssh_config usable without multipass; the user installs/Includes it
  local n ip
  {
    echo "# Generated by $SCRIPT_NAME for lab '$LAB' - overwritten on every run, do not edit."
    echo "# Use:  ssh -F $(tilde "$SSH_CONFIG_FILE") <host>"
    echo "# or add 'Include $(tilde "$SSH_CONFIG_FILE")' at the top of ~/.ssh/config (or copy this file into ~/.ssh/)."
    while read -r n ip; do
      echo
      echo "Host ${LAB}-${n}"
      echo "  HostName ${ip}"
      echo "  User ansible"
      echo "  IdentityFile $(tilde "$SSH_PRIV")"
      echo "  IdentitiesOnly yes"
      echo "  UserKnownHostsFile /dev/null"
      echo "  StrictHostKeyChecking no"
      echo "  LogLevel ERROR"
    done < "$TMP/ips"
  } > "$SSH_CONFIG_FILE"
  chmod 600 "$SSH_CONFIG_FILE"
  rm -f "$LAB_DIR/ssh_config" "$LAB_DIR/${LAB}-ssh_config"   # legacy names from earlier versions
}

# The Include line, written with ~ so the files stay portable (ssh expands it).
include_line() { echo "Include ~/.ssh/${LAB}_ssh_config"; }

install_user_ssh_config() {  # copy to ~/.ssh and register it in ~/.ssh/ansible_lab_config (append-only)
  local line; line="$(include_line)"
  log "Installing SSH config into $USER_SSH_DIR"
  mkdir -p "$USER_SSH_DIR" && chmod 700 "$USER_SSH_DIR"
  cp "$SSH_CONFIG_FILE" "$USER_SSH_COPY" && chmod 600 "$USER_SSH_COPY"
  [[ -f "$USER_LAB_CONFIG" ]] || { : > "$USER_LAB_CONFIG"; chmod 600 "$USER_LAB_CONFIG"; }
  if ! grep -qxF "$line" "$USER_LAB_CONFIG"; then
    # keep the file newline-terminated before appending
    [[ ! -s "$USER_LAB_CONFIG" || -z "$(tail -c1 "$USER_LAB_CONFIG")" ]] || echo >> "$USER_LAB_CONFIG"
    echo "$line" >> "$USER_LAB_CONFIG"
    echo "  added '$line' to $USER_LAB_CONFIG"
  else
    echo "  $USER_LAB_CONFIG already includes this lab"
  fi
  if ! grep -qE '^[[:space:]]*Include[[:space:]]+(~/\.ssh|'"${USER_SSH_DIR}"')/ansible_lab_config[[:space:]]*$' "$USER_SSH_DIR/config" 2>/dev/null; then
    warn "$USER_SSH_DIR/config does not include ansible_lab_config. Add this line at the very top of it:"
    warn "  Include ~/.ssh/ansible_lab_config"
  fi
}

remove_user_ssh_config() {  # destroy: undo exactly what install_user_ssh_config added for this lab
  local line; line="$(include_line)"
  rm -f "$USER_SSH_COPY"
  if [[ -f "$USER_LAB_CONFIG" ]] && grep -qxF "$line" "$USER_LAB_CONFIG"; then
    grep -vxF "$line" "$USER_LAB_CONFIG" > "$TMP/lab_config.new" || true
    cat "$TMP/lab_config.new" > "$USER_LAB_CONFIG"   # keep mode/ownership of the user's file
    echo "  removed '$line' from $USER_LAB_CONFIG"
  fi
}

sync_control() {  # push inventory to the control node and refresh its /etc/hosts
  local vm="${LAB}-${CONTROL_NAME}" n ip entries=""
  log "Syncing inventory to $vm"
  cat > "$TMP/ansible.cfg" <<'EOF'
[defaults]
inventory = ./inventory.ini
interpreter_python = auto_silent
host_key_checking = False

[ssh_connection]
pipelining = True
EOF
  multipass transfer "$LAB_DIR/inventory.ini" "$vm:/tmp/inventory.ini"
  multipass transfer "$TMP/ansible.cfg" "$vm:/tmp/ansible.cfg"
  while read -r n ip; do entries="${entries}'${ip} ${n} # ansible-lab' "; done < "$TMP/ips"
  mp_exec "$vm" -- sudo bash -c "
    install -d -o ansible -g ansible ${PROJECT_DIR}
    install -o ansible -g ansible -m 644 /tmp/inventory.ini ${PROJECT_DIR}/inventory.ini
    install -o ansible -g ansible -m 644 /tmp/ansible.cfg ${PROJECT_DIR}/ansible.cfg
    rm -f /tmp/inventory.ini /tmp/ansible.cfg
    sed -i '/# ansible-lab/d' /etc/hosts
    printf '%s\n' ${entries} >> /etc/hosts"
}

ping_all() {
  log "Verifying: ansible ping from ${LAB}-${CONTROL_NAME}"
  mp_exec "${LAB}-${CONTROL_NAME}" -- sudo -u ansible bash -c \
    "cd ${PROJECT_DIR} && ansible --version | head -1 && ansible all -m ping" \
    || warn "ansible ping reported problems (nodes may still be settling): re-run '$SCRIPT_NAME update --config ...'"
}

# ----------------------------------------------------------------- report
report() {
  local n role vm cpus mem disk st ip
  echo
  echo "=================== LAB REPORT: $LAB ==================="
  printf '%-10s %-8s %-24s %-9s %-15s %4s %7s %7s\n' NAME ROLE VM STATE IP CPU MEM DISK
  while IFS=$'\t' read -r n role vm cpus mem disk; do
    st="$(vm_state "$vm")"; ip="$(vm_ip "$vm")"
    printf '%-10s %-8s %-24s %-9s %-15s %4s %7s %7s\n' "$n" "$role" "$vm" "${st:-missing}" "${ip:--}" "$cpus" "$mem" "$disk"
  done < <(jq -r '.vms|to_entries|sort_by(.value.role!="control")|.[]|[.key,.value.role,.value.vm,.value.cpus,.value.memory,.value.disk]|@tsv' "$STATE")
  echo
  echo "Image:       Ubuntu $(jq -r .image "$STATE")"
  echo "Lab folder:  $LAB_DIR"
  echo "Inventory:   $LAB_DIR/inventory.ini"
  echo "State:       $STATE"
  echo "SSH config:  $SSH_CONFIG_FILE"
  if [[ -n "${ACTIONS:-}" ]]; then echo "This run:    ${ACTIONS}"; fi
  local ctl; ctl="${LAB}-$(jq -r .control "$STATE")"
  echo
  echo "SSH without multipass:"
  echo "  ssh -F $SSH_CONFIG_FILE $ctl"
  echo "  Plain 'ssh <vm-name>' works: copied to $USER_SSH_COPY and listed in $USER_LAB_CONFIG"
  echo "  (your ~/.ssh/config must start with 'Include ~/.ssh/ansible_lab_config'). Refreshed on every create/update."
  echo
  echo "Next steps:"
  echo "  ssh -F $SSH_CONFIG_FILE $ctl     # then: cd ansible-lab && ansible all -m ping"
  echo "  ANSIBLE_CONFIG=$LAB_DIR/ansible.cfg ansible all -m ping   # from this machine"
  return 0
}

# ------------------------------------------------------------- reconcile
compute_plan() {
  P_CREATE=""; P_RECREATE=""; P_DELETE=""; P_KEEP=""
  local role name cpus mem disk cur c_cpus c_mem c_disk n vm
  while IFS=$'\t' read -r role name cpus mem disk; do
    vm="${LAB}-${name}"
    cur="$(state_spec "$name")"
    if [[ -z "$cur" ]]; then
      if vm_exists "$vm"; then die "a Multipass VM named '$vm' already exists but is not tracked by lab '$LAB'"; fi
      P_CREATE="$P_CREATE$name "
    elif ! vm_exists "$vm"; then
      warn "$vm is recorded in state but missing in Multipass: it will be recreated"
      P_CREATE="$P_CREATE$name "
    else
      IFS=$'\t' read -r c_cpus c_mem c_disk <<< "$cur"
      if [[ "$c_cpus" != "$cpus" || "$(to_mb "$c_mem")" != "$(to_mb "$mem")" || "$(to_mb "$c_disk")" != "$(to_mb "$disk")" ]]; then
        P_RECREATE="$P_RECREATE$name "
      else
        P_KEEP="$P_KEEP$name "
      fi
    fi
  done < <(desired_lines)
  local want; want="$(desired_names)"
  for n in $(state_names); do in_list "$n" "$want" || P_DELETE="$P_DELETE$n "; done
  KEY_ROTATE=0   # configured key (or key layout) differs from what is installed in the existing lab
  if [[ -n "$(state_names)" ]] && \
     [[ "$(jq -r '.ssh_fp // ""' "$STATE")" != "$SSH_FP" || "$(jq -r '.keys_layout // 1' "$STATE")" != "2" ]]; then KEY_ROTATE=1; fi
}

show_plan() {
  local n s
  echo "Plan for lab '$LAB':"
  for n in $P_CREATE;   do echo "  + create    $n   ($(desired_lines | awk -F'\t' -v n="$n" '$2==n {print $3" CPU, "$4" RAM, "$5" disk"}'))"; done
  for n in $P_RECREATE; do
    s="$(state_spec "$n" | tr '\t' ' ')"
    echo "  ~ recreate  $n   (specs change: [$s] -> [$(desired_lines | awk -F'\t' -v n="$n" '$2==n {print $3" "$4" "$5}')]; VM is deleted and rebuilt)"
  done
  for n in $P_DELETE;   do echo "  - delete    $n"; done
  for n in $P_KEEP;     do echo "  = unchanged $n"; done
  if (( KEY_ROTATE )); then echo "  ~ refresh   ssh keys (authorized_keys on every VM is rewritten; keys not in the config stop working)"; fi
  return 0
}

reconcile() {  # reconcile <create|update>
  local mode="$1" n role cpus mem disk
  command -v multipass >/dev/null || die "multipass not found (brew install --cask multipass)"
  command -v jq >/dev/null || die "jq not found (brew install jq)"
  load_config
  check_identity
  compute_plan

  local changes="${P_CREATE}${P_RECREATE}${P_DELETE}"
  if (( KEY_ROTATE )); then changes="${changes}rotate-key"; fi

  if [[ "$mode" == "create" && -f "$STATE" && -n "$changes" ]]; then
    show_plan
    die "lab '$LAB' already exists and differs from the config. Use '$SCRIPT_NAME update --config $CONFIG'."
  fi
  show_plan

  if [[ -n "${P_CREATE}${P_RECREATE}" ]]; then echo; check_capacity; fi
  if (( DRY_RUN )); then echo; echo "Dry run: nothing changed."; restore_config; return 0; fi

  if [[ -n "${P_RECREATE}${P_DELETE}" ]]; then
    echo
    confirm "This DELETES: ${P_DELETE}${P_RECREATE}(recreated nodes lose all data inside the VM). Continue?" \
      || { echo "Aborted."; restore_config; return 0; }
  fi

  RESTORE_CONFIG=""   # point of no return: config now matches what is being applied
  prepare_host_pubkey
  state_init
  ACTIONS=""

  for n in $P_DELETE $P_RECREATE; do
    log "Deleting ${LAB}-$n"
    multipass delete --purge "${LAB}-$n" 2>/dev/null || true
    state_del_vm "$n"
  done
  # control first, so managed nodes can be wired to it
  local order=""
  in_list "$CONTROL_NAME" "$P_CREATE $P_RECREATE" && order="$CONTROL_NAME "
  for n in $P_CREATE $P_RECREATE; do [[ "$n" == "$CONTROL_NAME" ]] || order="$order$n "; done
  for n in $order; do
    IFS=$'\t' read -r role _ cpus mem disk < <(desired_lines | awk -F'\t' -v n="$n" '$2==n')
    launch_vm "$role" "$n" "$cpus" "$mem" "$disk"
  done

  [[ -z "$P_CREATE"   ]] || ACTIONS="${ACTIONS}created: ${P_CREATE}; "
  [[ -z "$P_RECREATE" ]] || ACTIONS="${ACTIONS}recreated: ${P_RECREATE}; "
  [[ -z "$P_DELETE"   ]] || ACTIONS="${ACTIONS}deleted: ${P_DELETE}; "
  if (( KEY_ROTATE )); then ACTIONS="${ACTIONS}ssh keys refreshed; "; fi
  [[ -z "$P_KEEP"     ]] || ACTIONS="${ACTIONS}unchanged: ${P_KEEP}"

  ensure_running
  if [[ -n "$changes" ]]; then install_all_keys; fi
  write_inventory
  write_ssh_config
  install_user_ssh_config
  sync_control
  if [[ -n "$changes" ]]; then ping_all; fi
  cp "$CONFIG" "$LAB_DIR/config.applied.json"
  report
}

# ------------------------------------------------------------ node commands
node_spec_json() {  # build {cpus,memory,disk} object from the flags that were given
  jq -n --arg c "$ARG_CPUS" --arg m "$ARG_MEM" --arg d "$ARG_DISK" '
    (if $c!="" then {cpus:($c|tonumber)} else {} end) +
    (if $m!="" then {memory:$m} else {} end) +
    (if $d!="" then {disk:$d} else {} end)'
}

edit_config() {  # edit_config <jq-args...> <filter>: edit --config in place, keep a backup for rollback
  cp "$CONFIG" "$TMP/config.orig"; RESTORE_CONFIG="$CONFIG"
  jq "$@" "$CONFIG" > "$TMP/config.new" && cp "$TMP/config.new" "$CONFIG"
}

need_config_for_node_cmd() {
  [[ -n "$CONFIG" ]] || die "no config file given: pass --config <file.json>"
  [[ -f "$CONFIG" ]] || die "config file not found: $CONFIG"
  jq -e . "$CONFIG" >/dev/null 2>&1 || die "config is not valid JSON: $CONFIG"
  [[ -n "$NAME" ]] || die "usage: $SCRIPT_NAME $CMD --config <file> NAME ..."
  valid_name "$NAME" || die "invalid node name '$NAME'"
}

cmd_add_node() {
  need_config_for_node_cmd
  [[ -z "$ARG_CPUS" || "$ARG_CPUS" =~ ^[1-9][0-9]*$ ]] || die "--cpus must be a positive integer"
  validate_config
  jq -e --arg n "$NAME" '[.control.name]+[.nodes[].name]|index($n)' "$CONFIG" >/dev/null 2>&1 \
    && die "'$NAME' already exists in the config (use modify-node)"
  # defaults: copy the first existing node's spec, else the control's
  edit_config --arg n "$NAME" --argjson s "$(node_spec_json)" \
    '.nodes += [ ((.nodes[0] // .control) | {name:$n,cpus,memory,disk}) + $s ]'
  reconcile update
}

cmd_modify_node() {
  need_config_for_node_cmd
  [[ -n "$ARG_CPUS$ARG_MEM$ARG_DISK" ]] || die "modify-node needs at least one of --cpus/--memory/--disk (only specs can be modified)"
  [[ -z "$ARG_CPUS" || "$ARG_CPUS" =~ ^[1-9][0-9]*$ ]] || die "--cpus must be a positive integer"
  validate_config
  jq -e --arg n "$NAME" '[.control.name]+[.nodes[].name]|index($n)' "$CONFIG" >/dev/null 2>&1 \
    || die "'$NAME' is not in the config"
  edit_config --arg n "$NAME" --argjson s "$(node_spec_json)" \
    'if .control.name==$n then .control += $s else .nodes |= map(if .name==$n then . + $s else . end) end'
  reconcile update
}

cmd_remove_node() {
  need_config_for_node_cmd
  validate_config
  [[ "$NAME" != "$(cfg .control.name)" ]] || die "the control node cannot be removed (use destroy to remove the whole lab)"
  jq -e --arg n "$NAME" '.nodes|map(.name)|index($n)' "$CONFIG" >/dev/null 2>&1 || die "'$NAME' is not a node in the config"
  edit_config --arg n "$NAME" '.nodes |= map(select(.name != $n))'
  reconcile update
}

# -------------------------------------------------------- destroy / status
resolve_lab() {  # destroy/status accept --lab NAME as an alternative to --config
  if [[ -n "$LAB_OVERRIDE" ]]; then
    valid_name "$LAB_OVERRIDE" || die "invalid lab name '$LAB_OVERRIDE'"
    LAB="$LAB_OVERRIDE"
  elif [[ -n "$CONFIG" ]]; then
    [[ -f "$CONFIG" ]] || die "config file not found: $CONFIG"
    LAB="$(jq -r '.lab_name // empty' "$CONFIG" 2>/dev/null)"
    [[ -n "$LAB" ]] && valid_name "$LAB" || die "config has no valid lab_name"
  else
    die "pass --config <file.json> or --lab <name>"
  fi
  set_lab_paths
  [[ -f "$STATE" ]] || die "no lab '$LAB' found under $LABS_DIR"
}

cmd_destroy() {
  command -v multipass >/dev/null || die "multipass not found"
  resolve_lab
  local n vms=""
  echo "This will PERMANENTLY DELETE lab '$LAB' and its folder $LAB_DIR:"
  for n in $(state_names); do echo "  - ${LAB}-$n ($(jq -r --arg n "$n" '.vms[$n].role' "$STATE"))"; vms="$vms${LAB}-$n "; done
  if (( ! ASSUME_YES )); then
    local ans; read -r -p "Type 'destroy' to confirm: " ans
    [[ "$ans" == "destroy" ]] || { echo "Aborted."; return 0; }
  fi
  for n in $vms; do
    if vm_exists "$n"; then multipass delete --purge "$n"; else warn "$n already gone"; fi
  done
  remove_user_ssh_config
  rm -rf "${LAB_DIR:?}"
  echo; echo "Lab '$LAB' destroyed."
}

cmd_status() {
  command -v multipass >/dev/null || die "multipass not found"
  resolve_lab
  ACTIONS=""
  report
}

# -------------------------------------------------------------- arg parsing
CMD="${1:-}"
[[ -n "$CMD" ]] || usage 1
case "$CMD" in -h|--help|help) usage 0 ;; esac
shift
CONFIG=""; LAB_OVERRIDE=""; ASSUME_YES=0; DRY_RUN=0; NAME=""
ARG_CPUS=""; ARG_MEM=""; ARG_DISK=""
while (( $# )); do
  case "$1" in
    -c|--config)  [[ $# -ge 2 ]] || die "--config needs a value"; CONFIG="$2"; shift 2 ;;
    --lab)        [[ $# -ge 2 ]] || die "--lab needs a value"; LAB_OVERRIDE="$2"; shift 2 ;;
    --cpus)       [[ $# -ge 2 ]] || die "--cpus needs a value"; ARG_CPUS="$2"; shift 2 ;;
    --memory)     [[ $# -ge 2 ]] || die "--memory needs a value"; ARG_MEM="$2"; shift 2 ;;
    --disk)       [[ $# -ge 2 ]] || die "--disk needs a value"; ARG_DISK="$2"; shift 2 ;;
    -y|--yes)     ASSUME_YES=1; shift ;;
    --dry-run)    DRY_RUN=1; shift ;;
    -h|--help)    usage 0 ;;
    -*)           die "unknown option '$1'" ;;
    *)            [[ -z "$NAME" ]] || die "unexpected argument '$1'"; NAME="$1"; shift ;;
  esac
done

case "$CMD" in
  create)      reconcile create ;;
  update)      reconcile update ;;
  add-node)    cmd_add_node ;;
  modify-node) cmd_modify_node ;;
  remove-node) cmd_remove_node ;;
  destroy)     cmd_destroy ;;
  status)      cmd_status ;;
  *)           usage 1 ;;
esac
