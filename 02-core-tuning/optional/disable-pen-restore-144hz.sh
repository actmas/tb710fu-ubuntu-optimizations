#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "请使用 sudo 运行此脚本：sudo $0"
  exit 1
fi

echo "[1/3] 停用并禁用手写笔电源/通信服务 (tb710fu-pen-power.service)"
if systemctl list-unit-files tb710fu-pen-power.service --no-legend 2>/dev/null | grep -q tb710fu-pen-power; then
  systemctl disable --now tb710fu-pen-power.service 2>/dev/null || true
fi

echo "[2/3] 卸载并屏蔽手写笔内核模块 (/etc/modprobe.d/99-disable-pen.conf)"
modprobe -r tb710fu_pen_power_trial tb710fu_pen_i2c_trial 2>/dev/null || true
cat <<'EOF' > /etc/modprobe.d/99-disable-pen.conf
# 停用 Lenovo AP600U 手写笔相关内核模块
blacklist tb710fu_pen_power_trial
blacklist tb710fu_pen_i2c_trial
EOF

echo "[3/3] 验证状态："
systemctl is-enabled tb710fu-pen-power.service 2>/dev/null || true
lsmod | grep -i pen || echo "手写笔内核模块已卸载"
