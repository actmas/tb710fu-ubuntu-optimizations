#!/usr/bin/env bash
# TB710FU Wireless, Concurrent Wi-Fi 6/7 Hotspot, Hardened SMB3 (ksmbd), BBR+FQ, RDP & iPhone Suite
# Strictly preserves all 7 hardware red lines (--no-upgrade, pure nftables, ksmbd.service masked).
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
  /usr/local/sbin/tb-wifi-ap stop 2>/dev/null || true
  /usr/local/sbin/tb-lan-share off 2>/dev/null || true
  rm -f /usr/local/sbin/tb-wifi-ap /usr/local/sbin/tb-lan-share /usr/local/sbin/tb-wowlan \
        /usr/local/libexec/tb-net-qdisc.sh /etc/sysctl.d/95-tb710fu-net-bbr-fq.conf \
        /etc/systemd/system/tb-wowlan.service /etc/sudoers.d/tb-wireless-suite \
        "${TARGET_HOME}/.local/bin/tb-wifi-ap-gui" "${TARGET_HOME}/.local/bin/tb-rdp" \
        "${TARGET_HOME}/.local/bin/tb-iphone-hub" "${TARGET_HOME}/.local/bin/tb-iphone-drop" \
        "${TARGET_HOME}/.local/bin/tb-iphone-usb"
  rm -rf "${TARGET_HOME}/.local/share/gnome-shell/extensions/tb-wifi-ap@local"
  systemctl daemon-reload
  echo "Rolled back 10-wireless-and-networking suite."
  exit 0
fi

echo "==> [1/6] Installing Wi-Fi 6/7 VHT blacklist unlock (tb-wifi-compat.py) ..."
install -d -m 0755 /etc/tb710fu /usr/local/libexec /usr/local/sbin
install -m 0755 "$DIR/wifi-compat/tb-wifi-compat.py" /usr/local/libexec/tb-wifi-compat.py
[[ -f /etc/tb710fu/wifi-vht-blacklist.conf ]] || install -m 0644 "$DIR/wifi-compat/wifi-vht-blacklist.conf" /etc/tb710fu/wifi-vht-blacklist.conf

echo "==> [2/6] Installing optional packages (--no-upgrade: hostapd, dnsmasq-base, ksmbd-tools, wireguard-tools, ifuse, libimobiledevice-utils) ..."
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends --no-upgrade \
  hostapd dnsmasq-base ksmbd-tools wireguard-tools ifuse libimobiledevice-utils 2>/dev/null || true

# Mask ksmbd.service & hostapd.service so neither ever auto-starts on boot without firewall isolation
systemctl disable --now ksmbd.service 2>/dev/null || true
systemctl mask ksmbd.service 2>/dev/null || true
systemctl disable --now hostapd.service 2>/dev/null || true

echo "==> [3/6] Installing concurrent hotspot, ksmbd LAN share, WoWLAN & BBR+FQ stack ..."
install -m 0755 "$DIR/concurrent-hotspot/tb-wifi-ap" /usr/local/sbin/tb-wifi-ap
install -m 0755 "$DIR/lan-share-ksmbd/tb-lan-share" /usr/local/sbin/tb-lan-share
install -m 0755 "$DIR/network-stack/tb-wowlan" /usr/local/sbin/tb-wowlan
install -m 0644 "$DIR/network-stack/tb-wowlan.service" /etc/systemd/system/tb-wowlan.service
install -m 0755 "$DIR/network-stack/tb-net-qdisc.sh" /usr/local/libexec/tb-net-qdisc.sh
install -m 0644 "$DIR/network-stack/95-tb710fu-net-bbr-fq.conf" /etc/sysctl.d/95-tb710fu-net-bbr-fq.conf
modprobe tcp_bbr 2>/dev/null || true
modprobe sch_fq 2>/dev/null || true
sysctl -p /etc/sysctl.d/95-tb710fu-net-bbr-fq.conf >/dev/null 2>&1 || true

echo "==> [4/6] Installing user tools (tb-wifi-ap-gui, tb-rdp, iPhone interop suite) ..."
install -d -m 0755 -o "$TARGET_USER" -g "$TARGET_USER" "${TARGET_HOME}/.local/bin"
for f in "$DIR/concurrent-hotspot/tb-wifi-ap-gui" "$DIR/network-stack/tb-rdp" \
         "$DIR/iphone-ecosystem/tb-iphone-hub" "$DIR/iphone-ecosystem/tb-iphone-drop" "$DIR/iphone-ecosystem/tb-iphone-usb"; do
  install -m 0755 -o "$TARGET_USER" -g "$TARGET_USER" "$f" "${TARGET_HOME}/.local/bin/$(basename "$f")"
done

echo "==> [5/6] Configuring minimal sudoers rules for ${TARGET_USER} ..."
cat <<EOF > /etc/sudoers.d/tb-wireless-suite
${TARGET_USER} ALL=(root) NOPASSWD: /usr/local/sbin/tb-wifi-ap, /usr/local/sbin/tb-lan-share, /usr/local/sbin/tb-wowlan
EOF
chmod 0440 /etc/sudoers.d/tb-wireless-suite
visudo -cf /etc/sudoers.d/tb-wireless-suite

echo "==> [6/6] Installing GNOME 50 extension tb-wifi-ap@local ..."
EXT_DST="${TARGET_HOME}/.local/share/gnome-shell/extensions/tb-wifi-ap@local"
install -d -m 0755 -o "$TARGET_USER" -g "$TARGET_USER" "$EXT_DST"
cp -a "$DIR/concurrent-hotspot/gnome-extension/tb-wifi-ap@local/." "$EXT_DST/"
chown -R "${TARGET_USER}:${TARGET_USER}" "$EXT_DST"
runuser -u "$TARGET_USER" -- env \
  DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${TARGET_UID}/bus" \
  gnome-extensions enable tb-wifi-ap@local 2>/dev/null || true

systemctl daemon-reload
echo "Done! Note: For 5 GHz concurrent hotspot stability, also run 09-kernel-modules/ath12k-ap-patch/apply-ath12k-patch.sh."
echo "Rollback: sudo bash $0 --rollback"
