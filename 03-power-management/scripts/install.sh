#!/usr/bin/env bash
# TB710FU Power Management V2.5 Safe Atomic Installer
# - Zero disruption to active GNOME Wayland, network, audio, Bluetooth, USB/DP, or apps
# - Supports --dry-run (can run without sudo for preflight verification)
# - Creates complete timestamped backup before changing any system file
set -euo pipefail

DRY_RUN=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    -h|--help)
      echo "Usage: [sudo] $0 [--dry-run]"
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 2
      ;;
  esac
done

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
USB_POLICY="/usr/local/lib/tb-usb-idle-safe/policy.py"
USB_POLICY_SHA256="543b5c0298474e267e284274e540cebcf784658d19205e7ab73c0cbc44043db0"

echo "=== [0/5] 预检（只读，不中断任何工作进程） ==="
python3 -m py_compile "$REPO_DIR/src/tb_powerd.py" "$REPO_DIR/src/tb_powerctl.py"
bash -n "$REPO_DIR/src/tb_power_sleep_hook.sh"
if [[ -f "$USB_POLICY" ]]; then
  actual_sha="$(sha256sum "$USB_POLICY" | awk '{print $1}')"
  if [[ "$actual_sha" != "$USB_POLICY_SHA256" ]]; then
    echo "警告: $USB_POLICY SHA256 与预期不一致 ($actual_sha)，本脚本不会修改该文件。"
  else
    echo "  [OK] tb-usb-idle-safe/policy.py 校验完好（绝不触碰）"
  fi
fi
python3 "$REPO_DIR/src/tb_powerd.py" --dry-run --once >/dev/null
echo "  [OK] 脚本语法与状态机自检通过"
for bin in pactl pacat amixer; do
  if command -v "$bin" >/dev/null 2>&1; then
    echo "  [OK] 音频工具就绪: $(command -v "$bin")"
  else
    echo "  [WARN] 未找到 $bin（V2.5 休眠扬声器静音折叠将自动降级）"
  fi
done

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo ""
  echo "=== [DRY-RUN] 计划执行的安装动作（未对系统做任何写入） ==="
  echo "  1. 完整备份当前线上文件至 /var/backups/tb710fu-power-v2/<timestamp>/"
  echo "  2. 安装:"
  echo "     - /usr/local/sbin/tb-powerd.py"
  echo "     - /usr/local/bin/tb-powerctl"
  echo "     - /etc/tb-powerd.conf"
  echo "     - /etc/systemd/system/tb-powerd.service"
  echo "     - /usr/lib/systemd/system-sleep/tb-power-v2-sleep"
  echo "     - /etc/systemd/system/iio-sensor-proxy.service.d/20-tb-power-v2-sleep.conf"
  echo "     - /etc/systemd/system/tb-sensor-recover.service.d/20-tb-power-v2-sleep.conf"
  echo "     - /etc/systemd/system/tb-sensors-resume.service (enable, 不 --now)"
  echo "  3. 仅当 99-tb-power-v2.conf 有变更时才更新并 reload logind（绝不 restart logind）"
  echo "  4. 清理残留不可执行备份 /usr/lib/systemd/system-sleep/tb710fu-suspend-power.bak-* 至备份目录"
  echo "  5. 仅 systemctl daemon-reload + restart tb-powerd.service（不重启传感器/网络/蓝牙/音频/GUI）"
  exit 0
fi

if [[ "${EUID}" -ne 0 ]]; then
  echo "请使用 sudo 运行安装脚本: sudo $0"
  exit 1
fi

BACKUP_DIR="/var/backups/tb710fu-power-v2/$(date +%Y%m%d_%H%M%S)"
mkdir -p "$BACKUP_DIR/files"

echo "=== [1/5] 完整备份当前线上配置与脚本至 $BACKUP_DIR ==="
for f in \
  /usr/local/sbin/tb-powerd.py \
  /usr/local/bin/tb-powerctl \
  /etc/tb-powerd.conf \
  /etc/systemd/system/tb-powerd.service \
  /usr/lib/systemd/system-sleep/tb-power-v2-sleep \
  /etc/systemd/system/iio-sensor-proxy.service.d/20-tb-power-v2-sleep.conf \
  /etc/systemd/system/tb-sensor-recover.service.d/20-tb-power-v2-sleep.conf \
  /etc/systemd/system/tb-sensors-resume.service; do
  if [[ -e "$f" ]]; then
    mkdir -p "$BACKUP_DIR/files$(dirname "$f")"
    cp -a "$f" "$BACKUP_DIR/files$f"
  fi
done
cp -a /etc/systemd/logind.conf.d "$BACKUP_DIR/" 2>/dev/null || true
for bak in /usr/lib/systemd/system-sleep/tb710fu-*; do
  [[ -e "$bak" ]] || continue
  cp -a "$bak" "$BACKUP_DIR/" 2>/dev/null || true
done
echo "v2.5-pre-upgrade" > "$BACKUP_DIR/META"

echo "=== [2/5] 安装 tb-powerd V2.5、tb-powerctl 与统一配置 ==="
install -m 0755 "$REPO_DIR/src/tb_powerd.py" /usr/local/sbin/tb-powerd.py
install -m 0755 "$REPO_DIR/src/tb_powerctl.py" /usr/local/bin/tb-powerctl
install -m 0644 "$REPO_DIR/config/tb-powerd.conf" /etc/tb-powerd.conf
install -m 0644 "$REPO_DIR/systemd/tb-powerd.service" /etc/systemd/system/tb-powerd.service

echo "=== [3/5] 安装 V2.5 sleep hook 与 ADSP 传感器休眠联动单元 ==="
rm -f /etc/systemd/logind.conf.d/99-tb-nosleep.conf
rm -f /usr/lib/systemd/system-sleep/tb710fu-suspend-power \
      /usr/lib/systemd/system-sleep/tb710fu-pogo-sleep \
      /usr/lib/systemd/system-sleep/tb710fu-suspend-power.bak-*
install -m 0755 "$REPO_DIR/src/tb_power_sleep_hook.sh" /usr/lib/systemd/system-sleep/tb-power-v2-sleep

quiesce_sensors="$(awk '
  BEGIN { in_s=0; v="true" }
  /^[[:space:]]*\[/ { l=$0; gsub(/^[[:space:]]+|[[:space:]]+$/, "", l); in_s=(l=="[standby]"); next }
  in_s && $0 ~ /^[[:space:]]*quiesce_adsp_sensors[[:space:]]*=/ {
    r=substr($0, index($0, "=")+1); gsub(/^[[:space:]]+|[[:space:]]+$/, "", r); v=tolower(r)
  }
  END { print v }
' "$REPO_DIR/config/tb-powerd.conf" 2>/dev/null || echo true)"

if [[ "$quiesce_sensors" == "true" || "$quiesce_sensors" == "1" || "$quiesce_sensors" == "yes" ]]; then
  install -d -m 0755 /etc/systemd/system/iio-sensor-proxy.service.d
  install -m 0644 "$REPO_DIR/systemd/iio-sensor-proxy-sleep.conf" \
    /etc/systemd/system/iio-sensor-proxy.service.d/20-tb-power-v2-sleep.conf

  install -d -m 0755 /etc/systemd/system/tb-sensor-recover.service.d
  install -m 0644 "$REPO_DIR/systemd/tb-sensor-recover-sleep.conf" \
    /etc/systemd/system/tb-sensor-recover.service.d/20-tb-power-v2-sleep.conf

  install -m 0644 "$REPO_DIR/systemd/tb-sensors-resume.service" \
    /etc/systemd/system/tb-sensors-resume.service
else
  systemctl disable tb-sensors-resume.service 2>/dev/null || true
  rm -f /etc/systemd/system/tb-sensors-resume.service \
        /etc/systemd/system/iio-sensor-proxy.service.d/20-tb-power-v2-sleep.conf \
        /etc/systemd/system/tb-sensor-recover.service.d/20-tb-power-v2-sleep.conf
fi

logind_changed=0
if [[ ! -f /etc/systemd/logind.conf.d/99-tb-power-v2.conf ]] || \
   ! cmp -s "$REPO_DIR/logind/99-tb-power-v2.conf" /etc/systemd/logind.conf.d/99-tb-power-v2.conf; then
  install -m 0644 "$REPO_DIR/logind/99-tb-power-v2.conf" /etc/systemd/logind.conf.d/99-tb-power-v2.conf
  logind_changed=1
fi

echo "=== [4/5] 生效配置（仅 reload systemd 并重启轻量后台 tb-powerd，不影响当前工作） ==="
systemctl disable --now tb-hall-cover.service 2>/dev/null || true
systemctl disable tb-battery-deep-idle-restore.service 2>/dev/null || true
systemctl daemon-reload
systemctl enable tb-powerd.service
if [[ -f /etc/systemd/system/tb-sensors-resume.service ]]; then
  systemctl enable tb-sensors-resume.service
fi
systemctl restart tb-powerd.service
if [[ "$logind_changed" -eq 1 ]]; then
  systemctl reload systemd-logind.service 2>/dev/null || echo "提示：logind 配置将在下次重启后生效（避免在线重启 logind 导致 Wayland 黑屏）。"
fi

echo "=== [5/5] 安装后只读验证 ==="
sleep 1
systemctl is-active --quiet tb-powerd.service && echo "  [OK] tb-powerd.service active"
systemctl is-active --quiet iio-sensor-proxy.service && echo "  [OK] iio-sensor-proxy.service 未受打扰，继续运行"
/usr/local/bin/tb-powerctl status
echo ""
echo "V2.5 安装完成！可运行 'sudo tb-powerctl standby-audit' 查看当前 AW882xx/LPASS/qcom_stats 基线；"
echo "如需一键回滚，执行: sudo $REPO_DIR/scripts/rollback.sh"
