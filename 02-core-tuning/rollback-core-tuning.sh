#!/usr/bin/env bash
# 一键回滚 Stage 2 核心系统调优至备份快照
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "请使用 sudo 运行：sudo bash $0"
  exit 1
fi

BACKUP_ROOT="/var/backups/tb710fu-opt-20261224-stage2"
if [[ ! -d "$BACKUP_ROOT" ]]; then
  echo "ERROR: 未找到备份目录 $BACKUP_ROOT"
  exit 1
fi

restore_file() {
  local target="$1"
  local rel="${target#/}"
  local bak="${BACKUP_ROOT}/${rel}"
  if [[ -e "$bak" ]]; then
    cp -a "$bak" "$target"
    echo "Restored $target"
  fi
}

restore_file "/usr/local/libexec/tb710fu-droidloom-power/power-policy.py"
restore_file "/etc/environment.d/80-tb710fu-gpu.conf"
restore_file "/etc/default/earlyoom"
restore_file "/etc/sysctl.d/65-tb710fu-zram-tuning.conf"

if [[ -f /etc/udev/rules.d/90-tb710fu-power-save.rules.disabled-opt20261224 ]]; then
  mv -f /etc/udev/rules.d/90-tb710fu-power-save.rules.disabled-opt20261224 /etc/udev/rules.d/90-tb710fu-power-save.rules
  udevadm control --reload-rules
fi

systemctl enable tb-power-profile.service 2>/dev/null || true
systemctl enable --now irqbalance.service 2>/dev/null || true
# Reset dirty_bytes back to ratio mode when rolling back
sysctl -w vm.dirty_bytes=0 vm.dirty_background_bytes=0 vm.watermark_boost_factor=15000 >/dev/null 2>&1 || true
sysctl -p /etc/sysctl.d/65-tb710fu-zram-tuning.conf >/dev/null 2>&1 || true
systemctl restart tb710fu-profile-tuning.service earlyoom.service

echo "Stage 2 已完整回滚。"
