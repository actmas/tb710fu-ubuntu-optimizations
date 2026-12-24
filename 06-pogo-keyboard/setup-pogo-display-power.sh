#!/usr/bin/env bash
# TB710FU: Install safe Pogo keyboard unbind/bind helper (/usr/local/sbin/tb-pogo-power.sh)
# and minimal NOPASSWD sudoers rule for the invoking user.
# Unbinding lenovo,lenovo_keyboard frees IRQ 164 (GPIO137) and powers down the Pogo bus when screen is off.
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Please run with sudo: sudo bash $0" >&2
  exit 1
fi

TARGET_USER="${SUDO_USER:-}"
if [[ -z "$TARGET_USER" || "$TARGET_USER" == "root" ]]; then
  TARGET_USER="$(awk -F: '$3>=1000 && $3<60000 {print $1; exit}' /etc/passwd)"
fi

echo "=== [1/2] Installing /usr/local/sbin/tb-pogo-power.sh ==="
cat <<'EOF' > /usr/local/sbin/tb-pogo-power.sh
#!/usr/bin/env bash
# TB710FU: Safely unbind/bind lenovo,lenovo_keyboard (pogo-keyboard)
# Unbinding frees IRQ 164 (GPIO137) and powers down the pogo interface when display is off.
set -u

DRV_DIR="/sys/bus/platform/drivers/lenovo,lenovo_keyboard"
DEV="pogo-keyboard"
LOCK_FILE="/run/lock/tb-pogo-power.lock"
ACTION="${1:-}"

mkdir -p /run/lock
exec 9>"$LOCK_FILE"
flock -w 5 9 || exit 1

case "$ACTION" in
  off)
    if [[ -e "$DRV_DIR/$DEV" ]]; then
      printf '%s\n' "$DEV" > "$DRV_DIR/unbind" 2>/dev/null || true
    fi
    ;;
  on)
    if [[ ! -e "$DRV_DIR/$DEV" ]] && [[ -e "/sys/bus/platform/devices/$DEV" ]]; then
      printf '%s\n' "$DEV" > "$DRV_DIR/bind" 2>/dev/null || true
    fi
    ;;
  *)
    echo "Usage: $0 {off|on}" >&2
    exit 2
    ;;
esac
EOF
chmod 0755 /usr/local/sbin/tb-pogo-power.sh

echo "=== [2/2] Configuring minimal sudoers rule for ${TARGET_USER} ==="
cat <<EOF > /etc/sudoers.d/tb-pogo-power
${TARGET_USER} ALL=(root) NOPASSWD: /usr/local/sbin/tb-pogo-power.sh
EOF
chmod 0440 /etc/sudoers.d/tb-pogo-power
visudo -cf /etc/sudoers.d/tb-pogo-power

echo "Done! Note: 03-power-management (Power V2.4) automatically integrates with /usr/local/sbin/tb-pogo-power.sh during sleep/resume."
