#!/usr/bin/env bash
# Install TB710FU Hardware Battery Charge Protection (tb-charge-ctl, Wave 9 NVMEM fix),
# USB-PD 3.0 Source/Sink control (tb-usb-pd), and GNOME Shell 50 Quick Settings tile (tb-charge-limit@local).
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
TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
TARGET_UID="$(id -u "$TARGET_USER")"

if [[ "${1:-}" == "--rollback" ]]; then
  systemctl disable --now tb-charge-limit.service 2>/dev/null || true
  rm -f /etc/systemd/system/tb-charge-limit.service \
        /usr/local/sbin/tb-charge-ctl \
        /usr/local/sbin/tb-usb-pd \
        /etc/sudoers.d/tb-charge-pd
  rm -rf "${TARGET_HOME}/.local/share/gnome-shell/extensions/tb-charge-limit@local"
  systemctl daemon-reload
  echo "Rolled back battery charge protection & USB-PD."
  exit 0
fi

install -m 0755 "$DIR/tb-charge-ctl" /usr/local/sbin/tb-charge-ctl
install -m 0755 "$DIR/tb-usb-pd" /usr/local/sbin/tb-usb-pd
install -m 0644 "$DIR/tb-charge-limit.service" /etc/systemd/system/tb-charge-limit.service

cat <<EOF > /etc/sudoers.d/tb-charge-pd
${TARGET_USER} ALL=(root) NOPASSWD: /usr/local/sbin/tb-charge-ctl, /usr/local/sbin/tb-usb-pd
EOF
chmod 0440 /etc/sudoers.d/tb-charge-pd
visudo -cf /etc/sudoers.d/tb-charge-pd

systemctl daemon-reload
systemctl enable --now tb-charge-limit.service

EXT_DST="${TARGET_HOME}/.local/share/gnome-shell/extensions/tb-charge-limit@local"
install -d -m 0755 -o "$TARGET_USER" -g "$TARGET_USER" "$EXT_DST"
cp -a "$DIR/gnome-extension/tb-charge-limit@local/." "$EXT_DST/"
chown -R "${TARGET_USER}:${TARGET_USER}" "$EXT_DST"
runuser -u "$TARGET_USER" -- env \
  DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${TARGET_UID}/bus" \
  gnome-extensions enable tb-charge-limit@local 2>/dev/null || true

echo "Installed tb-charge-ctl, tb-usb-pd, and GNOME extension tb-charge-limit@local."
echo "Rollback: sudo bash $0 --rollback"
