#!/usr/bin/env bash
set -euo pipefail

TARGET_FILE="/opt/ludus/ansible/range-management/tasks/proxmox/deploy-vm.yml"
BACKUP_FILE=""
STRIP_ONLY=false
DRY_RUN=false

usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Restores Ludus's deploy-vm.yml from backup or strips the marked
ludus-unmanaged-static-dhcp block directly.

Options:
  --target <path>    Path to deploy-vm.yml (default: ${TARGET_FILE})
  --backup <path>    Backup file path (default: <target>.bak)
  --strip            Remove only the BEGIN/END marked block instead of restoring backup
  --dry-run          Preview action without modifying files
  -h, --help         Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --target) TARGET_FILE="${2:?Missing argument for --target}"; shift 2 ;;
    --backup) BACKUP_FILE="${2:?Missing argument for --backup}"; shift 2 ;;
    --strip) STRIP_ONLY=true; shift ;;
    --dry-run) DRY_RUN=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Error: Unknown option '$1'" >&2; usage >&2; exit 1 ;;
  esac
done

BACKUP_FILE="${BACKUP_FILE:-${TARGET_FILE}.bak}"
[[ -f "$TARGET_FILE" ]] || { echo "Error: Target file not found: $TARGET_FILE" >&2; exit 1; }

if [[ "$STRIP_ONLY" == "true" ]]; then
  command -v python3 >/dev/null 2>&1 || { echo "Error: python3 is required for --strip." >&2; exit 1; }
  python3 -c "import yaml" >/dev/null 2>&1 || { echo "Error: PyYAML is required (apt install python3-yaml)." >&2; exit 1; }

  python3 - "$TARGET_FILE" "$DRY_RUN" <<'PY'
import os, re, shutil, sys, tempfile
from pathlib import Path
import yaml

target = Path(sys.argv[1])
dry_run = sys.argv[2].lower() == "true"
content = target.read_text(encoding="utf-8")

pattern = re.compile(r"\n?# BEGIN ludus-unmanaged-static-dhcp\n.*?# END ludus-unmanaged-static-dhcp\n", re.DOTALL)
if not pattern.search(content):
    print("Info: No marked ludus-unmanaged-static-dhcp block found. Nothing to remove.")
    sys.exit(0)

new_content = pattern.sub("", content, count=1)
yaml.safe_load(new_content)

if dry_run:
    print(f"DRY RUN OK: Would strip marked patch block from {target} (resulting YAML is valid).")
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

print(f"OK: Stripped marked patch block from {target} (YAML validated, ownership preserved).")
PY
else
  [[ -f "$BACKUP_FILE" ]] || { echo "Error: Backup not found: $BACKUP_FILE (use --strip to remove marked block)." >&2; exit 1; }
  if [[ "$DRY_RUN" == "true" ]]; then
    echo "DRY RUN OK: Would restore $TARGET_FILE from $BACKUP_FILE."
    exit 0
  fi
  cp -p "$BACKUP_FILE" "$TARGET_FILE"
  if command -v python3 >/dev/null 2>&1 && python3 -c "import yaml" >/dev/null 2>&1; then
    python3 - "$TARGET_FILE" <<'PY'
import sys, yaml
with open(sys.argv[1], encoding="utf-8") as f:
    yaml.safe_load(f)
PY
  fi
  echo "OK: Restored $TARGET_FILE from $BACKUP_FILE."
  ls -l "$TARGET_FILE"
fi
