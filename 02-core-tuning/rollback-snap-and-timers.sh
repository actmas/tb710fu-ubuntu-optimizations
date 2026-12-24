#!/usr/bin/env bash
# 一键回滚 Stage 4 定时器与启动项改动
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "请使用 sudo 运行：sudo bash $0"
  exit 1
fi

rm -rf /etc/systemd/system/man-db.timer.d/10-weekly.conf
rmdir /etc/systemd/system/man-db.timer.d 2>/dev/null || true

systemctl enable --now motd-news.timer 2>/dev/null || true
systemctl enable tb-firstboot-ssh-keys.service 2>/dev/null || true
systemctl enable tb-oem-first-owner.service 2>/dev/null || true
systemctl daemon-reload
systemctl restart man-db.timer 2>/dev/null || true

echo "Stage 4 定时器与启动项已回滚（已清理的 disabled 旧版 snap 无需恢复）。"
