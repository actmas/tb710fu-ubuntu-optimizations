#!/usr/bin/env bash
# Install user-level display guard, 144/120/60Hz rate manager, battery adaptive refresh,
# auto-rotate fallback, DDC/CI external brightness, and safe DSI login restore.
# Run without sudo for user services; pass --install-ddc-udev with sudo for I2C DDC/CI permissions.
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [[ "${1:-}" == "--install-ddc-udev" ]]; then
  [[ "${EUID:-$(id -u)}" -eq 0 ]] || { echo "Run with sudo for --install-ddc-udev" >&2; exit 1; }
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends --no-upgrade ddcutil 2>/dev/null || true
  install -m 0644 "$DIR/65-tb710fu-ddc-i2c.rules" /etc/udev/rules.d/65-tb710fu-ddc-i2c.rules
  udevadm control --reload-rules && udevadm trigger --subsystem-match=i2c-dev || true
  echo "Installed 65-tb710fu-ddc-i2c.rules."
  exit 0
fi

USER_HOME="${HOME}"
mkdir -p "$USER_HOME/.local/bin" "$USER_HOME/.config/systemd/user"
for f in tb-external-display-guard.py tb-display-login-restore tb-display-rate tb710fu-adaptive-refresh.py tb-auto-rotate.py tb-ext-brightness; do
  install -m 0755 "$DIR/$f" "$USER_HOME/.local/bin/$f"
done

cat <<'EOF' > "$USER_HOME/.config/systemd/user/tb-external-display-guard.service"
[Unit]
Description=TB710FU External Display Refresh-Rate & Stability Guard
After=graphical-session.target
PartOf=graphical-session.target

[Service]
Type=simple
ExecStart=/usr/bin/python3 -I %h/.local/bin/tb-external-display-guard.py
Restart=on-failure
RestartSec=3
TimeoutStopSec=5

[Install]
WantedBy=graphical-session.target
EOF

cat <<'EOF' > "$USER_HOME/.config/systemd/user/tb710fu-adaptive-refresh.service"
[Unit]
Description=TB710FU Battery Idle Adaptive Refresh Rate (144/120Hz <-> 60Hz)
After=graphical-session.target
PartOf=graphical-session.target

[Service]
Type=simple
ExecStart=/usr/bin/python3 -I %h/.local/bin/tb710fu-adaptive-refresh.py
Restart=on-failure
RestartSec=3
TimeoutStopSec=5

[Install]
WantedBy=graphical-session.target
EOF

cat <<'EOF' > "$USER_HOME/.config/systemd/user/tb-auto-rotate.service"
[Unit]
Description=TB710FU GNOME Wayland Accelerometer Auto-Rotation Fallback
After=graphical-session.target
PartOf=graphical-session.target

[Service]
Type=simple
ExecStart=/usr/bin/python3 -I %h/.local/bin/tb-auto-rotate.py
Restart=on-failure
RestartSec=3
TimeoutStopSec=5

[Install]
WantedBy=graphical-session.target
EOF

cat <<'EOF' > "$USER_HOME/.config/systemd/user/tb-display-login-restore.service"
[Unit]
Description=TB710FU Safe DSI Panel Login Recovery
After=graphical-session.target
PartOf=graphical-session.target

[Service]
Type=oneshot
ExecStart=%h/.local/bin/tb-display-login-restore

[Install]
WantedBy=graphical-session.target
EOF

systemctl --user daemon-reload
systemctl --user enable --now \
  tb-external-display-guard.service \
  tb710fu-adaptive-refresh.service \
  tb-auto-rotate.service \
  tb-display-login-restore.service
echo "Installed & enabled display stability, adaptive refresh, auto-rotate, and DDC/CI tools."
echo "For external monitor DDC/CI brightness permissions, also run: sudo bash $0 --install-ddc-udev"
