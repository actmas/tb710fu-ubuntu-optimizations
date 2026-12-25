#!/usr/bin/env bash
# Install PipeWire Bluetooth AAC plugin, HQ BlueZ config, WebRTC AEC mic, speaker period tuning,
# 180-deg stereo auto-rotate, AirPlay 2 & PipeWire ROC 40ms network speaker, and clean 3-camera labels.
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
SPA_BLUEZ_DIR="/usr/lib/aarch64-linux-gnu/spa-0.2/bluez5"

if [[ "${1:-}" == "--rollback" ]]; then
  rm -f "${SPA_BLUEZ_DIR}/libspa-codec-bluez5-aac.so" \
        "${TARGET_HOME}/.config/wireplumber/wireplumber.conf.d/90-tb710fu-bluez-hq.conf" \
        "${TARGET_HOME}/.config/wireplumber/wireplumber.conf.d/99-tb710fu-speaker-period-opt.conf" \
        "${TARGET_HOME}/.config/wireplumber/wireplumber.conf.d/92-tb710fu-cameras-clean.conf" \
        "${TARGET_HOME}/.config/pipewire/pipewire.conf.d/60-tb710fu-aec-mic.conf" \
        "${TARGET_HOME}/.config/systemd/user/tb-stereo-rotate.service" \
        "${TARGET_HOME}/.local/bin/tb-bt-speaker" \
        "${TARGET_HOME}/.local/bin/tb-stereo-rotate.py" \
        "${TARGET_HOME}/.local/bin/tb-airplay" \
        "${TARGET_HOME}/.local/bin/tb-net-audio" \
        "${TARGET_HOME}/.local/bin/tb-cam-focus"
  echo "Rolled back audio/Bluetooth/camera configs. Restart PipeWire to apply."
  exit 0
fi

echo "==> [1/4] Installing optional runtime deps (--no-upgrade: libfdk-aac2, pipewire-v4l2, uxplay) ..."
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends --no-upgrade \
  libfdk-aac2 pipewire-v4l2 uxplay 2>/dev/null || true

echo "==> [2/4] Installing PipeWire Bluetooth AAC codec plugin ..."
(cd "$DIR/bluetooth-aac-and-hq" && sha256sum -c SHA256SUMS)
if [[ -d "$SPA_BLUEZ_DIR" ]]; then
  install -m 0644 "$DIR/bluetooth-aac-and-hq/libspa-codec-bluez5-aac.so" "${SPA_BLUEZ_DIR}/libspa-codec-bluez5-aac.so"
fi

echo "==> [3/4] Installing PipeWire / WirePlumber configs (BlueZ HQ, WebRTC AEC mic, speaker period, 3-camera labels) ..."
WP_DIR="${TARGET_HOME}/.config/wireplumber/wireplumber.conf.d"
PW_DIR="${TARGET_HOME}/.config/pipewire/pipewire.conf.d"
install -d -m 0755 -o "$TARGET_USER" -g "$TARGET_USER" "$WP_DIR" "$PW_DIR" "${TARGET_HOME}/.local/bin" "${TARGET_HOME}/.config/systemd/user"
install -m 0644 -o "$TARGET_USER" -g "$TARGET_USER" "$DIR/bluetooth-aac-and-hq/90-tb710fu-bluez-hq.conf" "$WP_DIR/"
install -m 0644 -o "$TARGET_USER" -g "$TARGET_USER" "$DIR/pipewire-and-speakers/99-tb710fu-speaker-period-opt.conf" "$WP_DIR/"
install -m 0644 -o "$TARGET_USER" -g "$TARGET_USER" "$DIR/cameras-and-flash/92-tb710fu-cameras-clean.conf" "$WP_DIR/"
install -m 0644 -o "$TARGET_USER" -g "$TARGET_USER" "$DIR/pipewire-and-speakers/60-tb710fu-aec-mic.conf" "$PW_DIR/"

echo "==> [4/4] Installing user audio/camera tools & tb-stereo-rotate.service ..."
for f in "$DIR/bluetooth-aac-and-hq/tb-bt-speaker" \
         "$DIR/pipewire-and-speakers/tb-stereo-rotate.py" \
         "$DIR/pipewire-and-speakers/tb-airplay" \
         "$DIR/pipewire-and-speakers/tb-net-audio" \
         "$DIR/cameras-and-flash/tb-cam-focus"; do
  install -m 0755 -o "$TARGET_USER" -g "$TARGET_USER" "$f" "${TARGET_HOME}/.local/bin/$(basename "$f")"
done

cat <<'EOF' > "${TARGET_HOME}/.config/systemd/user/tb-stereo-rotate.service"
[Unit]
Description=TB710FU Quad-Speaker Auto L/R Swap on 180-deg Rotation
After=graphical-session.target pipewire.service wireplumber.service
PartOf=graphical-session.target

[Service]
Type=simple
ExecStart=/usr/bin/python3 -I %h/.local/bin/tb-stereo-rotate.py
Restart=on-failure
RestartSec=3
TimeoutStopSec=5

[Install]
WantedBy=graphical-session.target
EOF
chown "${TARGET_USER}:${TARGET_USER}" "${TARGET_HOME}/.config/systemd/user/tb-stereo-rotate.service"

runuser -u "$TARGET_USER" -- env \
  XDG_RUNTIME_DIR="/run/user/${TARGET_UID}" \
  DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${TARGET_UID}/bus" \
  systemctl --user daemon-reload && \
runuser -u "$TARGET_USER" -- env \
  XDG_RUNTIME_DIR="/run/user/${TARGET_UID}" \
  DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${TARGET_UID}/bus" \
  systemctl --user enable --now tb-stereo-rotate.service 2>/dev/null || true

echo "Done! Restart PipeWire (systemctl --user restart pipewire wireplumber) to activate AAC, AEC mic & camera labels."
echo "Rollback: sudo bash $0 --rollback"
