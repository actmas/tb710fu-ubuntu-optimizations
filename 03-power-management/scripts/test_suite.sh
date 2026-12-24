#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
echo "=== [1/5] Python 与 Bash 语法检查 ==="
python3 -m py_compile "$REPO_DIR/src/tb_powerd.py" "$REPO_DIR/src/tb_powerctl.py" "$REPO_DIR/scripts/test_standby_v24.py"
bash -n "$REPO_DIR/src/tb_power_sleep_hook.sh" "$REPO_DIR/scripts/install.sh" "$REPO_DIR/scripts/rollback.sh"

echo "=== [2/5] tb-powerd --dry-run --once 状态机自检 ==="
python3 "$REPO_DIR/src/tb_powerd.py" --dry-run --once

echo "=== [3/5] tb-powerctl 只读命令与 standby-audit 自检 ==="
python3 "$REPO_DIR/src/tb_powerctl.py" diagnose >/dev/null
python3 "$REPO_DIR/src/tb_powerctl.py" wakeup-sources >/dev/null
python3 "$REPO_DIR/src/tb_powerctl.py" battery-stats >/dev/null
python3 "$REPO_DIR/src/tb_powerctl.py" standby-audit >/dev/null

echo "=== [4/5] V2.4 离线单元测试与模拟 sysfs 休眠折叠测试 ==="
python3 "$REPO_DIR/scripts/test_standby_v24.py"

echo "=== [5/5] install.sh --dry-run 预检 ==="
bash "$REPO_DIR/scripts/install.sh" --dry-run >/dev/null

echo "全部本地自检通过！"
