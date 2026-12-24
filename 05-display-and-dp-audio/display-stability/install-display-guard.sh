#!/usr/bin/env bash
# Install user-level external display guard & safe DSI login restore (no sudo required)
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
USER_HOME="${HOME}"

mkdir -p "$USER_HOME/.local/bin" "$USER_HOME/.config/systemd/user"
install -m 0755 "$DIR/tb-external-display-guard.py" "$USER_HOME/.local/bin/tb-external-display-guard.py"
install -m 0755 "$DIR/tb-display-login-restore" "$USER_HOME/.local/bin/tb-display-login-restore"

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
systemctl --user enable --now tb-external-display-guard.service tb-display-login-restore.service
echo "Installed & enabled tb-external-display-guard.service and tb-display-login-restore.service."
