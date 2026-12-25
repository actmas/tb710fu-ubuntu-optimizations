#!/usr/bin/env bash
# Install Stage 7 zero-polling (AF_NETLINK KOBJECT_UEVENT) Pogo keyboard F1-F9 media hotkey remapper
# and Stage 13 zero-polling + external DP-1 guarded Hall cover daemon.
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Please run with sudo: sudo bash $0" >&2
  exit 1
fi

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "=== [1/3] Installing zero-polling /usr/local/sbin/tb-pogo-fn-remap.py ==="
python3 -m py_compile "${DIR}/tb-pogo-fn-remap.py"
install -m 0755 "${DIR}/tb-pogo-fn-remap.py" /usr/local/sbin/tb-pogo-fn-remap.py

echo "=== [2/3] Installing /etc/systemd/system/tb-pogo-fn-remap.service ==="
cat <<'EOF' > /etc/systemd/system/tb-pogo-fn-remap.service
[Unit]
Description=TB710FU Pogo keyboard F1-F9 to media hotkey remapper (zero-polling Netlink)
After=systemd-udev-settle.service

[Service]
Type=simple
ExecStart=/usr/bin/python3 -I /usr/local/sbin/tb-pogo-fn-remap.py
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF

echo "=== [3/3] Enabling & starting tb-pogo-fn-remap.service ==="
systemctl daemon-reload
systemctl enable --now tb-pogo-fn-remap.service
echo "Done! F1-F9 media hotkeys active (modifier combos like Alt+F4 preserve real F-keys)."
