#!/usr/bin/env bash
# TB710FU DisplayPort / HDMI Monitor Audio Installer & Rollback (v2 - DTB Edition)
# Does NOT modify /boot/Image; works by:
#   1. Installing DTB with phandle + dp0-dai-link (and creating a systemd-boot backup entry)
#   2. Installing AudioReach topology with DISPLAY_PORT_RX_0
#   3. Enabling WirePlumber pro-output-1 (MultiMedia2 -> DISPLAY_PORT_RX_0)
#   4. Enabling boot-time ALSA mixer route service (tb-dp-audio-mixer.service)
#
# Usage:
#   sudo bash setup-dp-audio.sh [--24bit]
#   sudo bash setup-dp-audio.sh --rollback
set -euo pipefail

if [ "${EUID:-$(id -u)}" -ne 0 ]; then
    echo "Please run with sudo:" >&2
    echo "  sudo bash \"$0\" [--24bit]" >&2
    echo "  sudo bash \"$0\" --rollback" >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_DIR="/var/backups/tb710fu-dp-audio"
TPLG_SRC="${SCRIPT_DIR}/Lenovo-TB710FU-tplg-dp.bin"
if [ "${1:-}" = "--24bit" ]; then
    TPLG_SRC="${SCRIPT_DIR}/Lenovo-TB710FU-tplg-dp-24bit.bin"
fi
DTB_SRC="${SCRIPT_DIR}/sm8650-lenovo-tb710fu-dp-audio.dtb"
TPLG_DST="/lib/firmware/qcom/sm8650/Lenovo-TB710FU-tplg.bin"
DTBO_DST="/lib/firmware/tb710fu-dp-20261117.dtbo"
DTB_DST="/boot/sm8650-lenovo-tb710fu.dtb"
DTB_BOOT_BAK="/boot/sm8650-lenovo-tb710fu.dtb.orig"
LOADER_BAK="/loader/entries/ubuntu-backup.conf"
WP_DST="/etc/wireplumber/wireplumber.conf.d/99-tb710fu-disable-unused-pcm.conf"
SVC_DST="/etc/systemd/system/tb-dp-audio-mixer.service"

if [ "${1:-}" = "--rollback" ]; then
    echo "==> Rolling back DP audio changes to stock backup ..."
    if [ -f "${BACKUP_DIR}/sm8650-lenovo-tb710fu.dtb.orig" ]; then
        cp -a "${BACKUP_DIR}/sm8650-lenovo-tb710fu.dtb.orig" "$DTB_DST"
    elif [ -f "$DTB_BOOT_BAK" ]; then
        cp -a "$DTB_BOOT_BAK" "$DTB_DST"
    fi
    [ -f "${BACKUP_DIR}/tb710fu-dp-20261117.dtbo.orig" ] && cp -a "${BACKUP_DIR}/tb710fu-dp-20261117.dtbo.orig" "$DTBO_DST"
    [ -f "${BACKUP_DIR}/Lenovo-TB710FU-tplg.bin.orig" ] && cp -a "${BACKUP_DIR}/Lenovo-TB710FU-tplg.bin.orig" "$TPLG_DST"
    [ -f "${BACKUP_DIR}/99-tb710fu-disable-unused-pcm.conf.orig" ] && cp -a "${BACKUP_DIR}/99-tb710fu-disable-unused-pcm.conf.orig" "$WP_DST"
    systemctl disable --now tb-dp-audio-mixer.service 2>/dev/null || true
    rm -f "$SVC_DST"
    systemctl daemon-reload
    sync
    echo "Rollback complete. Reboot to apply."
    exit 0
fi

for f in "$TPLG_SRC" "$DTB_SRC"; do
    if [ ! -f "$f" ]; then
        echo "ERROR: Missing asset file: $f" >&2
        exit 1
    fi
done

echo "==> [0/5] Verifying asset SHA-256 checksums ..."
(cd "$SCRIPT_DIR" && sha256sum -c SHA256SUMS)

echo "==> [1/5] Backing up stock DTB, firmware & WirePlumber config to ${BACKUP_DIR} ..."
mkdir -p "$BACKUP_DIR"
[ -f "$DTB_DST" ] && [ ! -f "${BACKUP_DIR}/sm8650-lenovo-tb710fu.dtb.orig" ] && cp -a "$DTB_DST" "${BACKUP_DIR}/sm8650-lenovo-tb710fu.dtb.orig"
[ -f "${BACKUP_DIR}/sm8650-lenovo-tb710fu.dtb.orig" ] && [ ! -f "$DTB_BOOT_BAK" ] && cp -a "${BACKUP_DIR}/sm8650-lenovo-tb710fu.dtb.orig" "$DTB_BOOT_BAK"
[ -f "$DTBO_DST" ] && [ ! -f "${BACKUP_DIR}/tb710fu-dp-20261117.dtbo.orig" ] && cp -a "$DTBO_DST" "${BACKUP_DIR}/tb710fu-dp-20261117.dtbo.orig"
[ -f "$TPLG_DST" ] && [ ! -f "${BACKUP_DIR}/Lenovo-TB710FU-tplg.bin.orig" ] && cp -a "$TPLG_DST" "${BACKUP_DIR}/Lenovo-TB710FU-tplg.bin.orig"
[ -f "$WP_DST" ] && [ ! -f "${BACKUP_DIR}/99-tb710fu-disable-unused-pcm.conf.orig" ] && cp -a "$WP_DST" "${BACKUP_DIR}/99-tb710fu-disable-unused-pcm.conf.orig"

echo "==> [2/5] Installing DP-audio DTB (and preserving stock DTBO + backup boot entry) ..."
[ -f "${BACKUP_DIR}/tb710fu-dp-20261117.dtbo.orig" ] && cp -a "${BACKUP_DIR}/tb710fu-dp-20261117.dtbo.orig" "$DTBO_DST"
install -m 0644 "$DTB_SRC" "$DTB_DST"

if [ -d /loader/entries ] && [ -f "$DTB_BOOT_BAK" ]; then
    cat <<'BOOT_EOF' > "$LOADER_BAK"
title Ubuntu (TB710FU - Backup DTB)
linux /boot/Image
initrd /boot/tb710fu-root-initrd.cpio.gz
devicetree /boot/sm8650-lenovo-tb710fu.dtb.orig
options console=tty0 loglevel=7 clk_ignore_unused pd_ignore_unused regulator_ignore_unused rdinit=/init
BOOT_EOF
    echo "    Created backup boot entry: ${LOADER_BAK}"
fi

echo "==> [3/5] Installing AudioReach topology (${TPLG_SRC##*/}) ..."
install -d -m 0755 "$(dirname "$TPLG_DST")"
install -m 0644 "$TPLG_SRC" "$TPLG_DST"

echo "==> [4/5] Configuring WirePlumber for HDMI / DP Monitor Audio (pro-output-1) ..."
install -d -m 0755 "$(dirname "$WP_DST")"
cat <<'WP_EOF' > "$WP_DST"
# MultiMedia2 (hw:0,1 / pro-output-1) -> DISPLAY_PORT_RX_0 (HDMI / DP Monitor Audio)
monitor.alsa.rules = [
  {
    matches = [ { node.name = "alsa_output.platform-sound.pro-output-1" } ]
    actions = { update-props = {
      node.disabled = false
      node.description = "HDMI / DP Monitor Audio"
      node.nick = "HDMI / DP Audio"
      priority.session = 1800
      audio.format = "S16LE"
      audio.rate = 48000
      audio.channels = 2
      audio.position = [ FL FR ]
      api.alsa.soft-mixer = true
      api.alsa.period-size = 960
      api.alsa.period-num = 8
      api.alsa.headroom = 960
    } }
  }
]
WP_EOF
chmod 0644 "$WP_DST"

echo "==> [5/5] Enabling DISPLAY_PORT_RX_0 ALSA mixer route service ..."
cat <<'SVC_EOF' > "$SVC_DST"
[Unit]
Description=Enable TB710FU DisplayPort Audio Mixer route
After=sound.target
Before=display-manager.service gdm.service

[Service]
Type=oneshot
ExecStart=/bin/sh -c 'for i in $(seq 1 30); do amixer -c 0 cget name="DISPLAY_PORT_RX_0 Audio Mixer MultiMedia2" >/dev/null 2>&1 && break; sleep 0.5; done; amixer -c 0 cset name="DISPLAY_PORT_RX_0 Audio Mixer MultiMedia2" 1 >/dev/null 2>&1 || true'
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
SVC_EOF
systemctl daemon-reload
systemctl enable tb-dp-audio-mixer.service
sync

echo ""
echo "DP audio installation complete. Reboot once so the updated DTB takes effect."
echo "Rollback anytime: sudo bash \"$0\" --rollback"
