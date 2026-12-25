#!/usr/bin/env bash
# TB710FU Full USB-C Gadget & Network Ecosystem Installer (Wave 1/8/10/14/16/18)
# Installs:
#   - /usr/local/sbin/tb-usb-net.sh (Share NAT / Host Client / MTP / ISO / Mass-Storage / Serial + 4-way mutex)
#   - /usr/local/sbin/tb-usb-gadget-pro + ~/.local/bin/tb-usb-hid-gui (Driverless Touchpad & BIOS Macro Pad / MIDI)
#   - /usr/local/sbin/tb-usb-display + ~/.local/bin/{tb-usb-display-gui,tb-hdmi-in} + drive-files/
#   - /usr/local/sbin/tb-usb-av-gadget + ~/.local/bin/{tb-usb-av,tb-usb-av-gui} (UAC2 4-speaker DAC + 13MP UVC Webcam)
#   - /usr/local/sbin/tb-usbip + ~/.local/bin/tb-usbip-gui (USB/IP Network Passthrough with nftables LAN isolation)
#   - GNOME Shell 50 Quick Settings extension: tb-usb-net@local
set -euo pipefail

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "Please run with sudo: sudo bash $0 [--rollback]" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET_USER="${SUDO_USER:-}"
if [[ -z "$TARGET_USER" || "$TARGET_USER" == "root" ]]; then
  TARGET_USER="$(awk -F: '$3>=1000 && $3<60000 {print $1; exit}' /etc/passwd)"
fi
TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
TARGET_UID="$(id -u "$TARGET_USER")"

if [[ "${1:-}" == "--rollback" ]]; then
  /usr/local/sbin/tb-usb-net.sh set off 2>/dev/null || true
  /usr/local/sbin/tb-usb-display off 2>/dev/null || true
  /usr/local/sbin/tb-usb-av-gadget off 2>/dev/null || true
  /usr/local/sbin/tb-usb-gadget-pro off 2>/dev/null || true
  /usr/local/sbin/tb-usbip server-off 2>/dev/null || true
  rm -f /usr/local/sbin/tb-usb-net.sh \
        /usr/local/sbin/tb-usb-gadget-pro \
        /usr/local/sbin/tb-usb-display \
        /usr/local/sbin/tb-usb-av-gadget \
        /usr/local/sbin/tb-usbip \
        /etc/sudoers.d/tb-usb-net \
        /etc/NetworkManager/conf.d/95-tb-usb-ethernet-managed.conf \
        /etc/udev/rules.d/95-tb-usb-net-client.rules
  rm -f "${TARGET_HOME}/.local/bin/tb-usb-hid-gui" \
        "${TARGET_HOME}/.local/bin/tb-usb-display-gui" \
        "${TARGET_HOME}/.local/bin/tb-hdmi-in" \
        "${TARGET_HOME}/.local/bin/tb-usb-av" \
        "${TARGET_HOME}/.local/bin/tb-usb-av-gui" \
        "${TARGET_HOME}/.local/bin/tb-usbip-gui"
  rm -rf "${TARGET_HOME}/.local/share/gnome-shell/extensions/tb-usb-net@local"
  udevadm control --reload-rules 2>/dev/null || true
  systemctl reload NetworkManager 2>/dev/null || true
  echo "Rolled back 07-usb-network ecosystem."
  exit 0
fi

echo "==> [1/6] Installing USB-C system backends into /usr/local/sbin/ ..."
install -d -m 0755 /usr/local/sbin
install -m 0755 "${SCRIPT_DIR}/tb-usb-net.sh" /usr/local/sbin/tb-usb-net.sh
install -m 0755 "${SCRIPT_DIR}/tb-usb-gadget-pro" /usr/local/sbin/tb-usb-gadget-pro
install -m 0755 "${SCRIPT_DIR}/usb-display/tb-usb-display" /usr/local/sbin/tb-usb-display
install -m 0755 "${SCRIPT_DIR}/usb-av-dock/tb-usb-av-gadget" /usr/local/sbin/tb-usb-av-gadget
install -m 0755 "${SCRIPT_DIR}/usbip/tb-usbip" /usr/local/sbin/tb-usbip

echo "==> [2/6] Installing user CLI & GTK4 GUI tools into ${TARGET_HOME}/.local/bin/ ..."
install -d -m 0755 -o "$TARGET_USER" -g "$TARGET_USER" "${TARGET_HOME}/.local/bin"
install -m 0755 -o "$TARGET_USER" -g "$TARGET_USER" "${SCRIPT_DIR}/tb-usb-hid-gui" "${TARGET_HOME}/.local/bin/tb-usb-hid-gui"
install -m 0755 -o "$TARGET_USER" -g "$TARGET_USER" "${SCRIPT_DIR}/usb-display/tb-usb-display-gui" "${TARGET_HOME}/.local/bin/tb-usb-display-gui"
install -m 0755 -o "$TARGET_USER" -g "$TARGET_USER" "${SCRIPT_DIR}/usb-display/tb-hdmi-in" "${TARGET_HOME}/.local/bin/tb-hdmi-in"
install -m 0755 -o "$TARGET_USER" -g "$TARGET_USER" "${SCRIPT_DIR}/usb-av-dock/tb-usb-av" "${TARGET_HOME}/.local/bin/tb-usb-av"
install -m 0755 -o "$TARGET_USER" -g "$TARGET_USER" "${SCRIPT_DIR}/usb-av-dock/tb-usb-av-gui" "${TARGET_HOME}/.local/bin/tb-usb-av-gui"
install -m 0755 -o "$TARGET_USER" -g "$TARGET_USER" "${SCRIPT_DIR}/usbip/tb-usbip-gui" "${TARGET_HOME}/.local/bin/tb-usbip-gui"

install -d -m 0755 /srv/TB710FU-Display/drive-files
cp -a "${SCRIPT_DIR}/usb-display/drive-files/." /srv/TB710FU-Display/drive-files/

echo "==> [3/6] Installing minimal sudoers rules for ${TARGET_USER} ..."
cat <<EOF > /etc/sudoers.d/tb-usb-net
${TARGET_USER} ALL=(root) NOPASSWD: /usr/local/sbin/tb-usb-net.sh, /usr/local/sbin/tb-usb-gadget-pro, /usr/local/sbin/tb-usb-display, /usr/local/sbin/tb-usb-av-gadget, /usr/local/sbin/tb-usbip
EOF
chmod 0440 /etc/sudoers.d/tb-usb-net
visudo -cf /etc/sudoers.d/tb-usb-net

echo "==> [4/6] Configuring NetworkManager & udev rules for USB hotplug ..."
cat <<'EOF' > /etc/NetworkManager/conf.d/95-tb-usb-ethernet-managed.conf
[keyfile]
unmanaged-devices=interface-name:usb0
EOF
chmod 0644 /etc/NetworkManager/conf.d/95-tb-usb-ethernet-managed.conf
systemctl reload NetworkManager 2>/dev/null || nmcli general reload 2>/dev/null || true

cat <<'EOF' > /etc/udev/rules.d/95-tb-usb-net-client.rules
ACTION=="add", SUBSYSTEM=="net", SUBSYSTEMS=="usb", RUN+="/usr/bin/systemd-run --no-block /usr/local/sbin/tb-usb-net.sh udev-add %k"
ACTION=="add", SUBSYSTEM=="typec", KERNEL=="port*-partner", RUN+="/usr/bin/systemd-run --no-block /usr/local/sbin/tb-usb-net.sh typec-partner"
EOF
chmod 0644 /etc/udev/rules.d/95-tb-usb-net-client.rules
udevadm control --reload-rules

echo "==> [5/6] Installing optional userspace tools (usbip, dosfstools) if absent (--no-upgrade) ..."
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends --no-upgrade \
  usbip dosfstools mtools 2>/dev/null || true

echo "==> [6/6] Installing & enabling GNOME Shell 50 extension tb-usb-net@local ..."
EXT_DST="${TARGET_HOME}/.local/share/gnome-shell/extensions/tb-usb-net@local"
install -d -m 0755 -o "$TARGET_USER" -g "$TARGET_USER" "$EXT_DST"
cp -a "${SCRIPT_DIR}/gnome-extension/tb-usb-net@local/." "$EXT_DST/"
chown -R "${TARGET_USER}:${TARGET_USER}" "$EXT_DST"
runuser -u "$TARGET_USER" -- env \
  DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${TARGET_UID}/bus" \
  gnome-extensions enable tb-usb-net@local 2>/dev/null || true

echo "Done! Verify status with: /usr/local/sbin/tb-usb-net.sh status"
echo "Rollback anytime: sudo bash $0 --rollback"
