#!/usr/bin/env bash
# TB710FU Phase 4: Install WCD9395 USB-C Passive Analog Headset Hi-Fi DAC & Jack Detection
# Creates an independent systemd-boot entry (NEVER overwrites stock /boot/tb710fu-qmp.dtb or entry).
set -euo pipefail

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "Please run with sudo: sudo bash $0 [--rollback]" >&2
  exit 1
fi

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_DIR="/var/backups/tb710fu-wcd-headset"
TARGET_USER="${SUDO_USER:-}"
if [[ -z "$TARGET_USER" || "$TARGET_USER" == "root" ]]; then
  TARGET_USER="$(awk -F: '$3>=1000 && $3<60000 {print $1; exit}' /etc/passwd)"
fi
TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
TARGET_UID="$(id -u "$TARGET_USER")"

if [[ "${1:-}" == "--rollback" ]]; then
  rm -f /loader/entries/tb710fu-qmp-wcd.conf \
        /boot/tb710fu-qmp-wcd.dtb \
        /etc/udev/rules.d/70-tb710fu-headset-jack.rules \
        "${TARGET_HOME}/.local/bin/tb710fu-headset-audio.py" \
        "${TARGET_HOME}/.config/systemd/user/tb710fu-headset-audio.service"
  [[ -f "${BACKUP_DIR}/loader.conf.orig" ]] && cp -a "${BACKUP_DIR}/loader.conf.orig" /loader/loader.conf
  udevadm control --reload-rules 2>/dev/null || true
  echo "Rolled back WCD9395 analog headset DTB and daemon."
  exit 0
fi

(cd "$DIR" && sha256sum -c SHA256SUMS)
mkdir -p "$BACKUP_DIR"
[[ -f /loader/loader.conf && ! -f "${BACKUP_DIR}/loader.conf.orig" ]] && cp -a /loader/loader.conf "${BACKUP_DIR}/loader.conf.orig"

echo "==> [1/3] Installing /boot/tb710fu-qmp-wcd.dtb & independent systemd-boot entry ..."
install -m 0644 "${DIR}/tb710fu-qmp-wcd.dtb" /boot/tb710fu-qmp-wcd.dtb
if [[ -d /loader/entries ]]; then
  cat <<'EOF' > /loader/entries/tb710fu-qmp-wcd.conf
title TB710FU QMP + WCD9395 Hi-Fi Analog & DP Audio
linux /boot/Image
initrd /boot/tb710fu-qmp-tb710fu-dppm-initrd.cpio.gz
devicetree /boot/tb710fu-qmp-wcd.dtb
options console=tty0 loglevel=7 clk_ignore_unused pd_ignore_unused regulator_ignore_unused rdinit=/init firmware_class.path=/lib/firmware/tb710fu-monitor
EOF
  cat <<'EOF' > /loader/loader.conf
default tb710fu-qmp-wcd.conf
timeout 3
editor no
EOF
fi

echo "==> [2/3] Installing 70-tb710fu-headset-jack.rules (before 73-seat-late for uaccess ACL) ..."
rm -f /etc/udev/rules.d/92-tb710fu-headset-jack.rules
install -m 0644 "${DIR}/70-tb710fu-headset-jack.rules" /etc/udev/rules.d/70-tb710fu-headset-jack.rules
udevadm control --reload-rules && udevadm trigger --subsystem-match=input || true

echo "==> [3/3] Installing zero-polling tb710fu-headset-audio.py user service ..."
install -d -m 0755 -o "$TARGET_USER" -g "$TARGET_USER" "${TARGET_HOME}/.local/bin" "${TARGET_HOME}/.config/systemd/user"
install -m 0755 -o "$TARGET_USER" -g "$TARGET_USER" "${DIR}/tb710fu-headset-audio.py" "${TARGET_HOME}/.local/bin/tb710fu-headset-audio.py"
install -m 0644 -o "$TARGET_USER" -g "$TARGET_USER" "${DIR}/tb710fu-headset-audio.service" "${TARGET_HOME}/.config/systemd/user/tb710fu-headset-audio.service"
runuser -u "$TARGET_USER" -- env \
  XDG_RUNTIME_DIR="/run/user/${TARGET_UID}" \
  DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${TARGET_UID}/bus" \
  systemctl --user daemon-reload && \
runuser -u "$TARGET_USER" -- env \
  XDG_RUNTIME_DIR="/run/user/${TARGET_UID}" \
  DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${TARGET_UID}/bus" \
  systemctl --user enable --now tb710fu-headset-audio.service 2>/dev/null || true

echo "Done! Reboot to activate WCD9395 USB-C analog headset support. Rollback: sudo bash $0 --rollback"
