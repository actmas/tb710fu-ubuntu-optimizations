#!/usr/bin/env bash
# Install Adreno 750 OpenCL 3.0 (Rusticl), Hexagon 45 TOPS CDSP NPU, Iris HW Encoder/Recorder,
# and Adreno GPU Monitor (tb-gpu-top + GNOME 50 tb-gpu-usage@local).
# Strictly preserves apt-mark hold packages (--no-upgrade).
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
  systemctl disable --now hexagonrpcd-cdsp.service 2>/dev/null || true
  rm -f /etc/systemd/system/hexagonrpcd-cdsp.service \
        /etc/udev/rules.d/11-tb710fu-cdsp-uaccess.rules \
        /etc/environment.d/85-tb710fu-opencl.conf \
        "${TARGET_HOME}/.config/environment.d/85-tb710fu-opencl.conf" \
        "${TARGET_HOME}/.local/bin/tb-hw-encode" \
        "${TARGET_HOME}/.local/bin/tb-hw-record" \
        "${TARGET_HOME}/.local/bin/tb-gpu-top"
  rm -rf "${TARGET_HOME}/.local/share/gnome-shell/extensions/tb-gpu-usage@local"
  udevadm control --reload-rules 2>/dev/null || true
  systemctl daemon-reload
  echo "Rolled back 01-gpu-and-video/opencl-and-compute."
  exit 0
fi

echo "==> [1/4] Enabling Hexagon 45 TOPS CDSP NPU (/dev/fastrpc-cdsp + hexagonrpcd-cdsp.service) ..."
usermod -aG fastrpc "$TARGET_USER" 2>/dev/null || true
install -m 0644 "$DIR/11-tb710fu-cdsp-uaccess.rules" /etc/udev/rules.d/11-tb710fu-cdsp-uaccess.rules
install -m 0644 "$DIR/hexagonrpcd-cdsp.service" /etc/systemd/system/hexagonrpcd-cdsp.service
udevadm control --reload-rules && udevadm trigger --name-match='fastrpc-cdsp*' || true

echo "==> [2/4] Installing OpenCL 3.0 (Rusticl), Miracast & Hexagon RPC packages (--no-upgrade) ..."
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends --no-upgrade \
  mesa-opencl-icd clinfo gnome-network-displays hexagonrpcd 2>/dev/null || true

install -d -m 0755 /etc/environment.d "${TARGET_HOME}/.config/environment.d"
install -m 0644 "$DIR/85-tb710fu-opencl.conf" /etc/environment.d/85-tb710fu-opencl.conf
install -m 0644 -o "$TARGET_USER" -g "$TARGET_USER" "$DIR/85-tb710fu-opencl.conf" "${TARGET_HOME}/.config/environment.d/85-tb710fu-opencl.conf"

systemctl daemon-reload
if command -v hexagonrpcd >/dev/null 2>&1 || [[ -x /usr/bin/hexagonrpcd ]]; then
  systemctl enable --now hexagonrpcd-cdsp.service 2>/dev/null || true
fi

echo "==> [3/4] Installing Iris HW encoder (tb-hw-encode), screen recorder (tb-hw-record) & tb-gpu-top ..."
install -d -m 0755 -o "$TARGET_USER" -g "$TARGET_USER" "${TARGET_HOME}/.local/bin"
for bin in tb-hw-encode tb-hw-record tb-gpu-top; do
  install -m 0755 -o "$TARGET_USER" -g "$TARGET_USER" "$DIR/$bin" "${TARGET_HOME}/.local/bin/$bin"
done

echo "==> [4/4] Installing GNOME 50 GPU monitor extension (tb-gpu-usage@local) ..."
EXT_DST="${TARGET_HOME}/.local/share/gnome-shell/extensions/tb-gpu-usage@local"
install -d -m 0755 -o "$TARGET_USER" -g "$TARGET_USER" "$EXT_DST"
cp -a "$DIR/gnome-extension/tb-gpu-usage@local/." "$EXT_DST/"
chown -R "${TARGET_USER}:${TARGET_USER}" "$EXT_DST"
runuser -u "$TARGET_USER" -- env \
  DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${TARGET_UID}/bus" \
  gnome-extensions enable tb-gpu-usage@local 2>/dev/null || true

echo "Done! Rollback: sudo bash $0 --rollback"
