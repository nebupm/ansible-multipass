# Ansible Lab on Multipass

A single script, `ansible-lab.sh`, builds and manages Ansible labs out of [Multipass](https://multipass.run) Ubuntu VMs. The lab is declared in a JSON config file. The script reconciles the real VMs against that file, so repeated runs change only what differs.

A default lab has one control node and two worker (managed) nodes:

| VM | Role |
|---|---|
| `control` | Ansible control node |
| `node1`, `node2`, ... | Managed (worker) nodes |

Every VM gets an `ansible` user with passwordless sudo. SSH keys are wired up so that `ansible@control` can log in to every managed node, and the key named in the config can log in to every VM from the workstation without the `multipass` command.

## Prerequisites

- macOS or Linux with [Multipass](https://multipass.run) (`brew install --cask multipass` on macOS).
- [`jq`](https://jqlang.github.io/jq/) (`brew install jq`).
- An SSH key pair, referenced in the config under `ssh`.
- Enough host capacity for the requested lab. The script checks this before launching anything (see [Capacity check](#capacity-check)).

The script runs on the bash 3.2 that ships with macOS.

## Quick start

```bash
./ansible-lab.sh create --config configs/ansible-lab.json
```

`--config` is mandatory. Without it, creation fails immediately. The repository's `configs/ansible-lab.json` describes the default lab (1 control, 2 workers).

## Config file

JSON was chosen because it is unambiguous, schema-friendly and easy for both people and automated agents to read and generate.

```json
{
  "lab_name": "ansible-lab",
  "image": "24.04",
  "ssh": { "public_key_file": "~/.ssh/id_ed25519.pub", "private_key_file": "~/.ssh/id_ed25519" },
  "host_reserve": { "cpus": 2, "memory_percent": 25, "disk": "10G" },
  "timeouts": { "exec_seconds": 20, "wait_attempts": 12, "cloud_init_seconds": 900, "launch_seconds": 900 },
  "control": { "name": "control", "cpus": 2, "memory": "2G", "disk": "10G" },
  "nodes": [
    { "name": "node1", "cpus": 1, "memory": "1G", "disk": "5G" },
    { "name": "node2", "cpus": 1, "memory": "1G", "disk": "5G" }
  ]
}
```

| Key | Meaning |
|---|---|
| `lab_name` | Names the lab folder and prefixes every VM (`<lab_name>-<name>`), so labs never collide. |
| `image` | Ubuntu release to launch. |
| `ssh.public_key_file` / `ssh.private_key_file` | **Required.** The key pair used to log in to every VM from the workstation. The public key is installed for the `ansible` user on each VM; the private key path is written into the generated `<lab_name>_ssh_config`. A leading `~` is expanded. |
| `host_reserve` | Capacity kept free for the host: CPUs, percent of RAM, and disk. |
| `timeouts` | Probe and wait limits for slow VMs. |
| `control`, `nodes[]` | VM specs: `name` (lowercase letters, digits, hyphens, starting with a letter), `cpus` (integer), `memory` and `disk` (for example `512M`, `2G`). Names must be unique. |

The config is validated before anything runs, and all problems are reported together. The key files must exist and the public key must be a valid SSH public key, otherwise the run fails before any VM is touched.

## Commands

| Command | What it does |
|---|---|
| `create --config F` | Build the lab. If the lab already exists and matches the config, nothing changes. If it differs, the script refuses and points to `update`. |
| `update --config F [-y]` | Reconcile the lab with the config: add missing VMs, recreate VMs whose specs changed, delete VMs removed from the config. |
| `add-node --config F NAME [--cpus N] [--memory M] [--disk D] [-y]` | Add a node to the config and apply it. Unspecified specs are copied from the first existing node. |
| `modify-node --config F NAME [--cpus N] [--memory M] [--disk D] [-y]` | Change a node's specs and apply it. |
| `remove-node --config F NAME [-y]` | Remove a node from the config and delete its VM. The control node cannot be removed. |
| `destroy (--config F \| --lab NAME) [-y]` | Delete every VM of the lab and its folder. Requires typing `destroy` unless `-y` is given. |
| `status (--config F \| --lab NAME)` | Print the lab report. |

`create` and `update` accept `--dry-run`, which prints the plan and the capacity check and changes nothing. The node commands (`add-node`, `modify-node`, `remove-node`) edit the `--config` file in place and then apply it, so the file always matches the lab. If the apply is rejected or aborted before any change (invalid config, capacity check failure, declined confirmation, `--dry-run`), the file is restored.

```bash
./ansible-lab.sh create      --config configs/ansible-lab.json
./ansible-lab.sh add-node    --config configs/ansible-lab.json node3 --memory 2G
./ansible-lab.sh modify-node --config configs/ansible-lab.json node3 --cpus 2     # prompts: node3 is recreated
./ansible-lab.sh remove-node --config configs/ansible-lab.json node3
./ansible-lab.sh update      --config configs/ansible-lab.json --dry-run
./ansible-lab.sh destroy     --config configs/ansible-lab.json
```

## Idempotence and immutability

- Each run compares the config with `labs/<lab_name>/state.json`, which records what is deployed. VMs that already match are left alone.
- A VM recorded in state but missing from Multipass is recreated. A Multipass VM with a lab's name that the lab does not track is never adopted; the run fails.
- **Immutable:** `lab_name`, `image` and the control node's name cannot change on an existing lab. Destroy and recreate the lab to change them.
- **Modifiable:** only node specs (`cpus`, `memory`, `disk`). Multipass cannot resize a VM in place, so a spec change **deletes and recreates that VM**. Everything stored only inside it is lost. The script lists the VMs affected and asks for confirmation (`-y` skips the prompt).
- Recreating the control node regenerates its SSH key; the new key is installed on all nodes automatically.

## Capacity check

Before any VM is created or recreated, the script compares the request with the host:

- **CPU:** total CPUs requested by the lab, against host CPUs minus `host_reserve.cpus`.
- **Memory:** total memory requested, against host RAM minus `host_reserve.memory_percent`.
- **Disk:** disk for VMs about to be created or recreated, against free disk minus `host_reserve.disk`.

Other labs under `labs/` count against CPU and memory. If anything does not fit, the run fails before touching any VM. Disk is a conservative estimate, because Multipass disks are allocated lazily.

## Lab folder

Each lab gets its own folder under `labs/` (ignored by git):

```
labs/<lab_name>/
  state.json            # what is deployed (source of truth for reconciliation)
  config.applied.json   # copy of the last config applied
  inventory.ini         # generated: [controllers], [managed], [all:vars]
  ansible.cfg           # generated: points at inventory.ini and your private key
  <lab_name>_ssh_config # generated: one Host entry per VM, for login without multipass
```

`inventory.ini` and `<lab_name>_ssh_config` are regenerated on every run. The inventory is also pushed to `/home/ansible/ansible-lab/` on the control node. The inventory is self-contained: it carries the private key path and the SSH options (including disabled host-key checking), so it works from any directory. Use it from the workstation with:

```bash
ansible all -i labs/ansible-lab/inventory.ini -m ping
```

## SSH access without Multipass

`labs/<lab_name>/<lab_name>_ssh_config` has one entry per VM, named `<lab_name>-<name>`, with the VM's IP, the `ansible` user, and the private key from the config (`IdentitiesOnly yes`). Host-key checking is disabled so a recreated VM that reuses an IP does not trigger mismatch errors, which is acceptable for throwaway labs only.

```bash
ssh -F labs/ansible-lab/ansible-lab_ssh_config ansible-lab-control
```

After every `create`/`update` the script also installs the file into `~/.ssh` for you:

1. Copies it to `~/.ssh/<lab_name>_ssh_config` (mode 600). `~/.ssh` is created with mode 700 if missing.
2. Makes sure `~/.ssh/ansible_lab_config` contains `Include ~/.ssh/<lab_name>_ssh_config`. The file is created if missing. The line is appended only if absent, and no other line is touched, so re-runs never duplicate it and other labs' lines are kept.

`~/.ssh/config` is never modified. It must start with this line (the script warns if it does not):

```
Include ~/.ssh/ansible_lab_config
```

Then `ssh ansible-lab-node1` works from anywhere. `destroy` removes that lab's copy and its Include line. `--dry-run` and failed validations never write to `~/.ssh`. IPs can change after a VM restart; run `update` to refresh the copy.

### Changing the key

Change `ssh.public_key_file` (and the private key path) in the config and run `update`. The new key replaces the old one on every VM: each `authorized_keys` is rewritten to hold only the control node's key and the configured key (the control node trusts its own key too, so it can manage itself over SSH), so the old key stops working. No VM is recreated.

## Report

Every `create`, `update` and node command ends with a report: one row per VM (name, role, VM name, state, IP, CPU, memory, disk), the lab folder, inventory and state paths, what this run created, recreated, deleted or left unchanged, and next-step commands. `status` prints the same report on demand.

## Notes and limitations

- **IPs can change.** Multipass uses DHCP. Run `update --config F` to refresh the inventory and the control node's `/etc/hosts`.
- **Ansible version.** `control` installs `ansible` from the Ubuntu repositories, which may be older than the latest ansible-core.
- **Host keys.** The generated `ansible.cfg` and `<lab_name>_ssh_config` files disable host-key checking, which is appropriate for disposable labs only.
- **Passphrases.** The private key is only referenced, never read by the script. A passphrase-protected key works if it is loaded in `ssh-agent`.
- **Script guards only.** Running `multipass delete` by hand bypasses every guard here, and the next run reports or heals the drift.

## Troubleshooting

| Symptom | Things to check |
|---|---|
| `no config file given` | Pass `--config <file.json>`. |
| `invalid config` | Fix every listed problem; the file is validated as a whole. |
| `requested lab does not fit this host` | Reduce VM specs, or lower `host_reserve`. The check prints requested versus available. |
| `did not answer 'multipass exec'` | Run `multipass exec <vm> -- echo hi`, then `multipass restart <vm>`. Check for a VPN or firewall, restart the Multipass daemon, then re-run `update`. |
| Launch times out | The control node installs packages on first boot. Check `multipass exec <lab>-control -- cloud-init status --long`, then re-run `update`. |
| `ansible all -m ping` fails | Re-run `update --config F` to refresh IPs and the inventory. |
| `ssh` asks for a password or says permission denied | Check `ssh.private_key_file` matches `ssh.public_key_file`, and that the private key has mode `600`. Run `update` to reinstall the key. |
| `ssh.public_key_file not found` | Fix the path in the config; `~` is expanded, other relative paths are resolved from the current directory. |
