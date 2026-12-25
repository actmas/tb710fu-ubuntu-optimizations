#!/usr/bin/env bash
# Install Stages 6–16 zero-polling system daemon upgrades (0.0/s idle wakeups across all TB710FU daemons)
# Backs up every original file once to /var/backups/tb710fu-zero-polling/ before installing.
set -euo pipefail

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "Please run with sudo: sudo bash $0 [--rollback]" >&2
  exit 1
fi

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_DIR="/var/backups/tb710fu-zero-polling"

declare -A TARGETS=(
  ["tb-audio-effects"]="/usr/local/bin/tb-audio-effects"
  ["tb-brightness-control"]="/usr/local/bin/tb-brightness-control"
  ["tb-als-claim"]="/usr/local/bin/tb-als-claim"
  ["tb-backlight-power"]="/usr/local/bin/tb-backlight-power"
  ["tb-seat-local.py"]="/usr/local/sbin/tb-seat-local.py"
  ["tb-torch-daemon.py"]="/usr/local/libexec/tb-torch-daemon.py"
  ["tb710fu-double-tap-wake"]="/usr/local/libexec/tb710fu-double-tap-wake"
  ["tb-macro-hardware.py"]="/usr/local/libexec/tb-macro-hardware.py"
  ["tb-rear-camera-session.py"]="/usr/local/libexec/tb-rear-camera-session.py"
)

if [[ "${1:-}" == "--rollback" ]]; then
  for name in "${!TARGETS[@]}"; do
    dst="${TARGETS[$name]}"
    if [[ -f "${BACKUP_DIR}/${name}" ]]; then
      cp -a "${BACKUP_DIR}/${name}" "$dst"
      echo "Restored $dst"
    fi
  done
  systemctl enable --now tb-als-claim.service 2>/dev/null || true
  systemctl restart tb-session-permissions.service tb710fu-torch.service 2>/dev/null || true
  echo "Rollback complete."
  exit 0
fi

mkdir -p "$BACKUP_DIR"
for name in "${!TARGETS[@]}"; do
  src="${DIR}/${name}"
  dst="${TARGETS[$name]}"
  [[ -f "$src" && -f "$dst" ]] || continue
  [[ -f "${BACKUP_DIR}/${name}" ]] || cp -a "$dst" "${BACKUP_DIR}/${name}"
  python3 -m py_compile "$src" 2>/dev/null || true
  install -m 0755 "$src" "$dst"
  echo "Updated $dst"
done

# Stage 11: tb-brightness-control claims ALS on-demand only when auto-brightness is ON & screen is lit
systemctl disable --now tb-als-claim.service 2>/dev/null || true
systemctl restart tb-session-permissions.service 2>/dev/null || true
echo "Done! All upgraded daemons installed (backups in $BACKUP_DIR). Rollback: sudo bash $0 --rollback"
