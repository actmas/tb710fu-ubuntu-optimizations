#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "请使用 sudo 运行此脚本：sudo $0"
  exit 1
fi

echo "[1/2] 写入 udev 规则：永久禁用 pogo-keyboard 休眠唤醒 (/etc/udev/rules.d/90-tb710fu-pogo-no-wakeup.rules)"
cat <<'EOF' > /etc/udev/rules.d/90-tb710fu-pogo-no-wakeup.rules
# TB710FU: Pogo 键盘 GPIO137 中断在连接且未供电状态下会导致 s2idle 休眠中止 (-EBUSY / -16)
ACTION=="add|change", SUBSYSTEM=="platform", KERNEL=="pogo-keyboard", TEST=="power/wakeup", ATTR{power/wakeup}="disabled"
EOF

echo "[2/2] 立即应用并重载 udev 规则"
if [[ -w /sys/bus/platform/devices/pogo-keyboard/power/wakeup ]]; then
  printf '%s\n' "disabled" > /sys/bus/platform/devices/pogo-keyboard/power/wakeup
fi
udevadm control --reload-rules
udevadm trigger --action=change /sys/bus/platform/devices/pogo-keyboard 2>/dev/null || true

echo "当前 pogo-keyboard wakeup 状态：$(cat /sys/bus/platform/devices/pogo-keyboard/power/wakeup 2>/dev/null || echo unknown)"
