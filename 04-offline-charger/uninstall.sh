#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "请使用 sudo 运行卸载脚本：sudo $0"
  exit 1
fi

echo "=== 卸载 TB710FU 离线充电模式 ==="
systemctl disable tb-charger-mode.service 2>/dev/null || true
systemctl disable tb-charger-detect.service 2>/dev/null || true
rm -f /etc/systemd/system/tb-charger-mode.service \
      /etc/systemd/system/tb-charger-detect.service \
      /etc/systemd/system/tb-charger.target \
      /etc/systemd/system/tb-charger-daemon.service \
      /usr/local/sbin/tb-charger-mode.py \
      /etc/tb-charger-mode.disable \
      /run/tb-charger-checked \
      /run/tb-charger-mode.json \
      /run/tb-charger.log
systemctl daemon-reload
echo "卸载完成，已完全恢复原状。"
