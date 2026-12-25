#!/usr/bin/env bash
# TB710FU Power Management V2.5 Safe Rollback Script
# - Default: restores exact pre-upgrade backup snapshot without disturbing active work
# - Optional --to-v1: removes V2 completely and re-enables legacy V1 units
set -euo pipefail

TO_V1=0
for arg in "$@"; do
  case "$arg" in
    --to-v1) TO_V1=1 ;;
    -h|--help)
      echo "Usage: sudo $0 [--to-v1]"
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 2
      ;;
  esac
done

if [[ "${EUID}" -ne 0 ]]; then
  echo "请使用 sudo 运行回滚脚本: sudo $0"
  exit 1
fi

LATEST_BACKUP="$(ls -dt /var/backups/tb710fu-power-v2/* 2>/dev/null | head -n 1 || true)"

# Always remove V2.4 sensor sleep coupling units first (does not disturb running iio-sensor-proxy).
systemctl disable tb-sensors-resume.service 2>/dev/null || true
rm -f /etc/systemd/system/tb-sensors-resume.service
rm -f /etc/systemd/system/iio-sensor-proxy.service.d/20-tb-power-v2-sleep.conf
rm -f /etc/systemd/system/tb-sensor-recover.service.d/20-tb-power-v2-sleep.conf
rmdir /etc/systemd/system/tb-sensor-recover.service.d 2>/dev/null || true

if [[ "$TO_V1" -eq 0 && -n "$LATEST_BACKUP" && -d "$LATEST_BACKUP/files" ]]; then
  echo "=== 从 $LATEST_BACKUP 恢复升级前 V2 快照 ==="
  for f in \
    /usr/local/sbin/tb-powerd.py \
    /usr/local/bin/tb-powerctl \
    /etc/tb-powerd.conf \
    /etc/systemd/system/tb-powerd.service \
    /usr/lib/systemd/system-sleep/tb-power-v2-sleep \
    /etc/systemd/system/iio-sensor-proxy.service.d/20-tb-power-v2-sleep.conf \
    /etc/systemd/system/tb-sensor-recover.service.d/20-tb-power-v2-sleep.conf \
    /etc/systemd/system/tb-sensors-resume.service; do
    if [[ -e "$LATEST_BACKUP/files$f" ]]; then
      mkdir -p "$(dirname "$f")"
      cp -a "$LATEST_BACKUP/files$f" "$f"
      echo "  [RESTORED] $f"
    fi
  done
  systemctl daemon-reload
  if [[ -f /etc/systemd/system/tb-sensors-resume.service ]]; then
    systemctl enable tb-sensors-resume.service 2>/dev/null || true
  fi
  systemctl restart tb-powerd.service
  echo "已无感回滚至升级前快照（$LATEST_BACKUP）。"
  exit 0
fi

echo "=== 执行完整回滚至 V1 ==="
systemctl disable --now tb-powerd.service 2>/dev/null || true
rm -f /etc/systemd/system/tb-powerd.service
rm -f /usr/local/sbin/tb-powerd.py /usr/local/bin/tb-powerctl /etc/tb-powerd.conf
rm -f /etc/systemd/logind.conf.d/99-tb-power-v2.conf
rm -f /usr/lib/systemd/system-sleep/tb-power-v2-sleep

if [[ -n "$LATEST_BACKUP" && -d "$LATEST_BACKUP/logind.conf.d" ]]; then
  cp -a "$LATEST_BACKUP/logind.conf.d/"* /etc/systemd/logind.conf.d/ 2>/dev/null || true
fi

systemctl daemon-reload
systemctl enable --now tb-hall-cover.service 2>/dev/null || true
systemctl enable tb-battery-deep-idle-restore.service 2>/dev/null || true
systemctl reload systemd-logind.service 2>/dev/null || echo "提示：logind 配置将在下次重启后生效。"
echo "已完整回滚 TB710FU Power V2。"
