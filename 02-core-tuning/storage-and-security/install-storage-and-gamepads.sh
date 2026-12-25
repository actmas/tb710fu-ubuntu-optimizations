#!/usr/bin/env bash
# Install Hardware AES-256-XTS LUKS2 Private Vault manager (tb-vault) and Gamepad uaccess udev rules
# (PS5 DualSense / PS4 / Nintendo Switch / Xbox / 8BitDo / Logitech — enables gyro, rumble & triggers).
set -euo pipefail

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "Please run with sudo: sudo bash $0 [--rollback]" >&2
  exit 1
fi

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET_USER="${SUDO_USER:-}"
if [[ -z "$TARGET_USER" || "$TARGET_USER" == "root" ]]; then
  TARGET_USER="$(awk -F: '$3>=1000 && $3<60000 {print $1; exit}' /etc/passwd)"
fi

if [[ "${1:-}" == "--rollback" ]]; then
  rm -f /usr/local/sbin/tb-vault \
        /etc/sudoers.d/tb-vault \
        /etc/udev/rules.d/68-tb710fu-gamepads-uaccess.rules
  udevadm control --reload-rules 2>/dev/null || true
  echo "Rolled back tb-vault and gamepad uaccess rules (vault image left untouched)."
  exit 0
fi

DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends --no-upgrade cryptsetup 2>/dev/null || true
install -m 0755 "$DIR/tb-vault" /usr/local/sbin/tb-vault
install -m 0644 "$DIR/68-tb710fu-gamepads-uaccess.rules" /etc/udev/rules.d/68-tb710fu-gamepads-uaccess.rules
cat <<EOF > /etc/sudoers.d/tb-vault
${TARGET_USER} ALL=(root) NOPASSWD: /usr/local/sbin/tb-vault
EOF
chmod 0440 /etc/sudoers.d/tb-vault
visudo -cf /etc/sudoers.d/tb-vault
udevadm control --reload-rules && udevadm trigger --subsystem-match=hidraw --subsystem-match=input || true

echo "Installed tb-vault (requires dm-crypt.ko from 09-kernel-modules) and gamepad uaccess rules."
