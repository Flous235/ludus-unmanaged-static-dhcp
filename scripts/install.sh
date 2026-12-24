#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

TARGET_FILE="/opt/ludus/ansible/range-management/tasks/proxmox/deploy-vm.yml"
PATCH_FILE="${REPO_ROOT}/patches/unmanaged-dhcp.yml"
BACKUP_FILE=""
DRY_RUN=false
FORCE_BACKUP=false

usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Inserts patches/unmanaged-dhcp.yml into Ludus's deploy-vm.yml while preserving
ownership, permissions, and YAML validity.

Options:
  --target <path>    Path to deploy-vm.yml (default: ${TARGET_FILE})
  --patch <path>     Path to unmanaged-dhcp.yml (default: ${PATCH_FILE})
  --backup <path>    Backup file path (default: <target>.bak)
  --force-backup     Overwrite an existing backup (use after Ludus upgrades)
  --dry-run          Validate anchor, patch, and YAML without modifying files
  -h, --help         Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --target) TARGET_FILE="${2:?Missing argument for --target}"; shift 2 ;;
    --patch) PATCH_FILE="${2:?Missing argument for --patch}"; shift 2 ;;
    --backup) BACKUP_FILE="${2:?Missing argument for --backup}"; shift 2 ;;
    --force-backup) FORCE_BACKUP=true; shift ;;
    --dry-run) DRY_RUN=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Error: Unknown option '$1'" >&2; usage >&2; exit 1 ;;
  esac
done

BACKUP_FILE="${BACKUP_FILE:-${TARGET_FILE}.bak}"

[[ -f "$TARGET_FILE" ]] || { echo "Error: Target file not found: $TARGET_FILE" >&2; exit 1; }
[[ -f "$PATCH_FILE" ]] || { echo "Error: Patch file not found: $PATCH_FILE" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "Error: python3 is required." >&2; exit 1; }
python3 -c "import yaml" >/dev/null 2>&1 || { echo "Error: PyYAML is required (apt install python3-yaml)." >&2; exit 1; }

python3 - "$PATCH_FILE" <<'PY'
import sys, yaml
with open(sys.argv[1], encoding="utf-8") as f:
    data = yaml.safe_load(f)
assert isinstance(data, list) and len(data) > 0, "Patch file must contain a non-empty YAML task list."
PY

if grep -q "Configure static DHCP reservation on router for unmanaged VMs" "$TARGET_FILE"; then
  echo "Info: Patch already applied to $TARGET_FILE. Nothing to do."
  exit 0
fi

if [[ "$DRY_RUN" == "false" ]]; then
  if [[ ! -f "$BACKUP_FILE" || "$FORCE_BACKUP" == "true" ]]; then
    cp -p "$TARGET_FILE" "$BACKUP_FILE"
    echo "Backup created: $BACKUP_FILE"
  else
    echo "Info: Keeping existing backup at $BACKUP_FILE (use --force-backup to overwrite)."
  fi
fi

python3 - "$TARGET_FILE" "$PATCH_FILE" "$DRY_RUN" <<'PY'
import os, shutil, sys, tempfile
from pathlib import Path
import yaml

target, patch = Path(sys.argv[1]), Path(sys.argv[2])
dry_run = sys.argv[3].lower() == "true"

content = target.read_text(encoding="utf-8")
snippet = patch.read_text(encoding="utf-8").rstrip()
anchor = "  register: network_change\n\n- name: Start the VM\n"

count = content.count(anchor)
if count != 1:
    print(f"Error: Expected insertion anchor exactly once, found {count} occurrence(s). No changes made.", file=sys.stderr)
    sys.exit(1)

new_content = content.replace(anchor, f"  register: network_change\n\n{snippet}\n\n- name: Start the VM\n", 1)
yaml.safe_load(new_content)

if dry_run:
    print(f"DRY RUN OK: Anchor verified and patched YAML for {target} is valid. No files modified.")
    sys.exit(0)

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

print(f"OK: Patch applied to {target} (YAML validated, ownership and permissions preserved).")
PY

if [[ "$DRY_RUN" == "false" ]]; then
  ls -l "$TARGET_FILE" "$BACKUP_FILE"
  echo "Next: ensure unmanaged: true, vlan, and ip_last_octet are set, then run: ludus range deploy -r <range-name>"
fi
