# ludus-unmanaged-static-dhcp

![Ludus](https://img.shields.io/badge/Ludus-2.3.11-blue)
![Proxmox VE](https://img.shields.io/badge/Proxmox%20VE-supported-orange)
![Ansible](https://img.shields.io/badge/Ansible-task%20patch-red)
![License](https://img.shields.io/badge/License-MIT-green)

Automated static **`dnsmasq` DHCP reservations** on [Ludus](https://ludus.cloud/) range routers for **`unmanaged: true`** VMs (such as VulnHub OVAs, boot2root images, or appliances without `qemu-guest-agent`).

This repository provides a standalone Ansible task block inserted into `deploy-vm.yml`. It reads each unmanaged VM's `net0` MAC address from the Proxmox API and writes an isolated `dhcp-host` reservation on the range router **before** the VM boots.

## Table of Contents

- [Why This Is Needed](#why-this-is-needed)
- [How It Works](#how-it-works)
- [Repository Structure](#repository-structure)
- [Prerequisites](#prerequisites)
- [Installation](#installation)
- [Configuration Example](#configuration-example)
- [Verification](#verification)
- [Tips for VulnHub OVAs](#tips-for-vulnhub-ovas)
- [Troubleshooting](#troubleshooting)
- [Rollback & Maintenance](#rollback--maintenance)
- [Security Notes & Limitations](#security-notes--limitations)
- [License](#license)

## Why This Is Needed

In a standard [Ludus](https://ludus.cloud/) deployment, the range router's `dnsmasq` config (`router-dnsmasq.conf.j2`) only serves dynamic leases starting at `.100`:

```text
dhcp-range=10.<range_second_octet>.<vlan>.100,10.<range_second_octet>.<vlan>.253,255.255.255.0,12h
```

* **Managed VMs** boot with a dynamic lease (`.100`–`.253`) and Ansible later sets `ip_last_octet` inside the guest OS.
* **Unmanaged VMs (`unmanaged: true`)** skip guest configuration, so they remain stuck on a random dynamic IP (e.g., `.113` instead of `.10`).
* **`force_ip: true` does not change the VM's IP.** Per `range-config.jsonschema`, it only tells Ansible's dynamic inventory to fall back to the configured IP when no IP is reported by `qemu-guest-agent`.

## How It Works

The contents of `patches/unmanaged-dhcp.yml` are inserted into `/opt/ludus/ansible/range-management/tasks/proxmox/deploy-vm.yml` right between `register: network_change` and `- name: Start the VM`:

```text
Clone template -> Configure net0 (bridge, VLAN, NIC model)
                           |
                           v
   [PATCH] if unmanaged: true AND vlan + ip_last_octet are set:
     1. Validate ip_last_octet (1..253)
     2. Read net0 MAC via Proxmox API (no_log: true)
     3. Write /etc/dnsmasq.d/99-ludus-static-<vm_name>.conf on router
     4. If changed:
          - Test syntax (`dnsmasq --test`), remove conflicting leases, restart `dnsmasq`
          - Rescue block deletes invalid config and restarts `dnsmasq` on error
          - Stop VM if already running (runs outside rescue)
                           |
                           v
            Start the VM -> boots directly with target IP
```

* **No collision with the `>= 100` wait loop:** In `deploy-vm.yml`, the IP wait check only runs when `clone_vm is changed and not unmanaged`.
* **Per-VM config files:** Each VM gets its own `/etc/dnsmasq.d/99-ludus-static-<vm_name>.conf`, avoiding overwrites across multiple unmanaged VMs.
* **Scoped rollback:** A failure during `dnsmasq` validation or restart cleans up the broken config and brings `dnsmasq` back up, while a later Proxmox VM-state check never falsely deletes a valid reservation.

## Repository Structure

```text
ludus-unmanaged-static-dhcp/
├── README.md
├── LICENSE
├── patches/
│   └── unmanaged-dhcp.yml
├── scripts/
│   ├── install.sh
│   └── uninstall.sh
└── examples/
    └── range-config.yml
```

> Ludus does **not** load `patches/unmanaged-dhcp.yml` directly. The file stays in this repo as a version-controlled copy so you can reapply its contents cleanly after Ludus upgrades.

## Prerequisites

* Proxmox VE host running **[Ludus](https://ludus.cloud/)** (tested with `ludus-client/2.3.11`)
* `root` shell access (or owner permissions for `deploy-vm.yml`, typically `ludus:ludus`, `0644`)
* `python3` with `PyYAML` (`apt install python3-yaml` if missing)
* Standard [Ludus](https://ludus.cloud/) range router running `dnsmasq`

```bash
python3 -c "import yaml; print('PyYAML OK')"
ls -l /opt/ludus/ansible/range-management/tasks/proxmox/deploy-vm.yml
```

## Installation

### Option A: Automated Install (Recommended)

```bash
git clone https://github.com/Flous235/ludus-unmanaged-static-dhcp.git
cd ludus-unmanaged-static-dhcp
chmod +x scripts/install.sh scripts/uninstall.sh

# 1. Verify anchor and YAML without writing changes
./scripts/install.sh --dry-run

# 2. Back up deploy-vm.yml, apply patch atomically, keep ludus:ludus (0644)
./scripts/install.sh

# 3. Inspect permissions and diff
ls -l /opt/ludus/ansible/range-management/tasks/proxmox/deploy-vm.yml*
diff -u /opt/ludus/ansible/range-management/tasks/proxmox/deploy-vm.yml.bak \
        /opt/ludus/ansible/range-management/tasks/proxmox/deploy-vm.yml | head -n 40
```

| Flag | Description |
| :--- | :--- |
| `--dry-run` | Validate anchor, patch, and resulting YAML without writing |
| `--target <path>` | Override path to `deploy-vm.yml` |
| `--patch <path>` | Override path to `patches/unmanaged-dhcp.yml` |
| `--backup <path>` | Override backup path (default: `<target>.bak`) |
| `--force-backup` | Overwrite an existing `.bak` (use after Ludus upgrades) |
| `-h`, `--help` | Show usage information |

### Option B: Manual Install

1. Back up `deploy-vm.yml` preserving owner and mode:

```bash
cp -p /opt/ludus/ansible/range-management/tasks/proxmox/deploy-vm.yml \
      /opt/ludus/ansible/range-management/tasks/proxmox/deploy-vm.yml.bak
```

2. Insert `patches/unmanaged-dhcp.yml` between `register: network_change` and `- name: Start the VM`:

```bash
python3 - <<'PY'
from pathlib import Path
import os, shutil, tempfile, yaml

target = Path("/opt/ludus/ansible/range-management/tasks/proxmox/deploy-vm.yml")
snippet = Path("patches/unmanaged-dhcp.yml").read_text(encoding="utf-8").rstrip()
content = target.read_text(encoding="utf-8")

anchor = "  register: network_change\n\n- name: Start the VM\n"
assert content.count(anchor) == 1, f"Expected anchor once, found {content.count(anchor)}x"
assert "Configure static DHCP reservation on router for unmanaged VMs" not in content, "Patch already present"

new_content = content.replace(anchor, f"  register: network_change\n\n{snippet}\n\n- name: Start the VM\n", 1)
yaml.safe_load(new_content)

st = os.stat(target)
fd, tmp_path = tempfile.mkstemp(prefix=".deploy-vm.", dir=target.parent)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(new_content)
    shutil.copymode(target, tmp_path)
    if os.geteuid() == 0:
        os.chown(tmp_path, st.st_uid, st.st_gid)
    os.replace(tmp_path, target)
except Exception:
    if os.path.exists(tmp_path):
        os.unlink(tmp_path)
    raise
print("OK: Patch applied and YAML validated.")
PY
```

## Configuration Example

See [`examples/range-config.yml`](examples/range-config.yml):

```yaml
ludus:
  - vm_name: "vulnhub-target"      # Must differ from the template name
    hostname: "target"
    template: Target-antisandbox   # "antisandbox" forces NIC model e1000
    vlan: 10
    ip_last_octet: 10              # Reserved as 10.<range_second_octet>.10.10
    ram_gb: 4
    cpus: 2
    unmanaged: true
    linux: true
    force_ip: true                 # Optional: shows .10 in inventory / etc-hosts

network:
  inter_vlan_default: REJECT
  wireguard_vlan_default: ACCEPT
  always_blocked_networks:
    - 192.168.1.0/24               # Replace with your LAN subnet
```

Deploy the range:

```bash
ludus range config set -r <range-name> -f examples/range-config.yml
ludus range deploy -r <range-name>
```

## Verification

1. Check the deployment log on the Proxmox/Ludus host (`Write static dhcp-host entry on range router` and `Clear conflicting leases and restart dnsmasq on range router` show `changed` on first run, `PLAY RECAP` has `failed=0`):

```bash
ludus range logs -r <range-name>
```

2. Open the **range router VM console** (not the Proxmox host shell) and verify the reservation and lease:

```bash
cat /etc/dnsmasq.d/99-ludus-static-vulnhub-target.conf
cat /var/lib/misc/dnsmasq.leases
ip neigh
```

3. Test connectivity from your WireGuard client (replace `X` with the range's second octet):

```bash
ludus testing start -r <range-name>
nmap -Pn -p 22,80 10.X.10.10
```

## Tips for VulnHub OVAs

* **Force `e1000` instead of `virtio`:** Ludus sets `model: "{{ 'e1000' if 'antisandbox' in template_vm_name else 'virtio' }}"`. Including lowercase `antisandbox` in the template name improves compatibility with older OVAs.
* **Avoid name collisions:** Keep `vm_name` different from `template` or Proxmox will attempt to start the template itself.
* **Static vs. dynamic range:** `dnsmasq` serves static `dhcp-host` entries outside `.100–.253` as long as they share the VLAN subnet (`10.X.10.0/24`).

## Troubleshooting

### Patch tasks are skipped during deploy
All conditions must be true: `clone_vm is successful`, `vm_id > 0`, `unmanaged: true`, `vlan` defined (not `null`), and `ip_last_octet` non-empty. Inspect:

```bash
cat /opt/ludus/ranges/<range-name>/range-config.yml
ludus range logs -r <range-name> | grep -A 8 -E "Configure static DHCP|static dhcp-host"
```

### VM still gets a dynamic IP (e.g., `.113` instead of `.10`)
Ensure you are checking the **range router VM**, not the Proxmox host (`/etc/dnsmasq.d/dnsmasq-vmbr0.conf` only serves router WAN IPs). On the router console and Proxmox host, verify the MAC matches:

```bash
qm config <VMID> | grep '^net0:'
grep -rniE "dhcp-host|dhcp-range" /etc/dnsmasq.d/
cat /var/lib/misc/dnsmasq.leases
```

### `ludus range status` shows `null` for the IP
Expected for `unmanaged: true` VMs without `qemu-guest-agent`. Check `dnsmasq.leases` and `ip neigh` on the router or scan the VLAN (`nmap -sn 10.X.10.0/24`).

### VM receives no IP at all
Verify on Proxmox that `net0` is on the range bridge (e.g., `vmbr1002`, not `vmbr0`) with the right VLAN tag, then sniff DHCP traffic on the router console while booting the VM:

```bash
qm config <VMID> | grep -E '^(name|net0):'
tcpdump -ni <vlan_interface> port 67 or port 68
```

If no `DHCPDISCOVER` packets arrive, add `antisandbox` to the template name (`e1000`) or inspect the VM console for hardcoded VirtualBox/VMware interface names (`eth0`, `enp0s3`) or static IPs.

### `TASK ERROR: you can't start a vm if it's a template`
`vm_name` matches `template` in `range-config.yml`. Give `vm_name` a distinct value and redeploy.

### Proxmox API HTTP 401/403/404/0
The task reuses `api_host`, `api_user`, `proxmox_token_id`, `proxmox_token_secret`, `effective_target_node`, and `vm_id` (`no_log: true` hides tokens). Verify `VM.Audit` token permissions (`401`/`403`), port `8006` reachability (`0`), and that `vm_id` exists on `effective_target_node` (`404`/`500`).

### `dnsmasq --test` fails and triggers rollback
The `rescue` block deletes the invalid `99-ludus-static-*.conf` and restarts `dnsmasq`. Check for duplicate `dhcp-host` entries or syntax issues on the router console:

```bash
dnsmasq --test
journalctl -u dnsmasq -n 40 --no-pager
```

### `install.sh` cannot find the anchor (`found 0 occurrence(s)`)
Whitespace or task names changed in your Ludus version. Check `deploy-vm.yml` and adjust `anchor` in `scripts/install.sh` or insert manually:

```bash
grep -nC 5 "network_change" /opt/ludus/ansible/range-management/tasks/proxmox/deploy-vm.yml
```

### Ludus cannot read `deploy-vm.yml` after patching
Restore ownership and permissions:

```bash
chown ludus:ludus /opt/ludus/ansible/range-management/tasks/proxmox/deploy-vm.yml
chmod 0644 /opt/ludus/ansible/range-management/tasks/proxmox/deploy-vm.yml
```

### `ansible.log: no such file or directory`
Pass `-r <range-name>` explicitly: `ludus range logs -r <range-name>`.

### Stale reservations after removing or renaming VMs
Delete orphaned files manually on the router console:

```bash
rm -f /etc/dnsmasq.d/99-ludus-static-<old_vm_name>.conf
dnsmasq --test && systemctl restart dnsmasq
```

## Rollback & Maintenance

```bash
# Restore original deploy-vm.yml from backup
./scripts/uninstall.sh

# Or strip only the BEGIN/END marked block
./scripts/uninstall.sh --strip
```

After a **Ludus upgrade**, check if the patch is still present and refresh the backup if overwritten:

```bash
grep -n "Configure static DHCP reservation" /opt/ludus/ansible/range-management/tasks/proxmox/deploy-vm.yml
./scripts/install.sh --force-backup --dry-run
./scripts/install.sh --force-backup
```

## Security Notes & Limitations

* Only `net0` is reserved automatically (`net1+` are ignored).
* `validate_certs: false` matches default self-signed Proxmox VE certificates; switch to `true` in `patches/unmanaged-dhcp.yml` if using a trusted CA.
* `no_log: true` keeps the Proxmox API token secret out of `ansible.log`.

## License

Released under the [MIT License](LICENSE).
