#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "请使用 sudo 运行安装脚本：sudo $0"
  exit 1
fi

SRC_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

echo "=== [1/4] 清理旧版单元并安装离线充电守护程序 ==="
systemctl disable tb-charger-detect.service 2>/dev/null || true
rm -f /etc/systemd/system/tb-charger-detect.service \
      /etc/systemd/system/tb-charger.target \
      /etc/systemd/system/tb-charger-daemon.service

install -m 0755 "${SRC_DIR}/tb_charger_mode.py" /usr/local/sbin/tb-charger-mode.py

echo "=== [2/4] 安装单单元 systemd 服务 ==="
install -m 0644 "${SRC_DIR}/tb-charger-mode.service" /etc/systemd/system/tb-charger-mode.service

echo "=== [3/4] 重新加载 systemd、校验依赖并启用服务 ==="
systemctl daemon-reload
systemctl enable tb-charger-mode.service

if ! verify_out="$(systemd-analyze verify /etc/systemd/system/tb-charger-mode.service 2>&1)"; then
  echo "$verify_out"
  if echo "$verify_out" | grep -qE "tb-charger-.*(Failed|cycle|Ordering|bad|Invalid|Syntax)"; then
    echo "ERROR: tb-charger-mode.service 校验失败，自动回滚！"
    "${SRC_DIR}/uninstall.sh"
    exit 1
  fi
else
  echo "systemd-analyze verify: OK"
fi

echo "=== [4/4] 只读自检 PMK8550 硬件日志读取与渲染 ==="
/usr/local/sbin/tb-charger-mode.py selftest
/usr/local/sbin/tb-charger-mode.py status

echo ""
echo "安装完成！（零 isolate 单服务架构，启动日志写入 /run/tb-charger.log）"
echo "  - 如需临时禁用：sudo touch /etc/tb-charger-mode.disable"
echo "  - 如需彻底卸载：sudo ${SRC_DIR}/uninstall.sh"
