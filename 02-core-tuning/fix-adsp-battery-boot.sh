#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "请使用 sudo 运行此脚本：sudo $0"
  exit 1
fi

echo "=== [1/3] 安装 ADSP/电量/音频统一自愈脚本 /usr/local/sbin/tb-battery-recover.sh ==="
cat <<'EOF' > /usr/local/sbin/tb-battery-recover.sh
#!/usr/bin/env bash
# TB710FU: Recover wedged ADSP / pmic_glink / LPASS at boot.
# Symptoms when ADSP wedges or misses PDR handshake at boot:
#   - Battery: /sys/class/power_supply/battery/capacity returns -EAGAIN, UPower shows 0%/empty
#   - Audio:   /proc/asound/cards shows "--- no soundcards ---", tb-audio-init.service fails
#   - Sensors: QRTR service 400 missing
set -u

BAT_CAP="/sys/class/power_supply/battery/capacity"
RPROC0_STATE="/sys/class/remoteproc/remoteproc0/state"
RPMSG_DRV="/sys/bus/rpmsg/drivers/qcom_pmic_glink_rpmsg"
RPMSG_DEV="6800000.remoteproc:glink-edge.PMIC_RTR_ADSP_APPS.-1.-1"
PLAT_DRV="/sys/bus/platform/drivers/qcom_pmic_glink"
PLAT_DEV="pmic-glink"

battery_ok() {
  local val
  val="$(cat "$BAT_CAP" 2>/dev/null || true)"
  [[ "$val" =~ ^[0-9]+$ ]]
}

audio_ok() {
  grep -qE '^[[:space:]]*[0-9]+ \[' /proc/asound/cards 2>/dev/null
}

# Fast path: give ADSP up to 4s after boot to finish bringing up battery + audio
for _ in $(seq 1 20); do
  if battery_ok && audio_ok; then
    echo "tb-adsp-recover: healthy (battery=$(cat "$BAT_CAP")%, audio=ok)"
    exit 0
  fi
  sleep 0.2
done

echo "tb-adsp-recover: degraded detected (battery_ok=$(battery_ok && echo yes || echo no), audio_ok=$(audio_ok && echo yes || echo no))"

# Case 1: Only battery is missing (audio works) -> try lightweight pmic_glink rebind first
if ! battery_ok && audio_ok; then
  if [[ -e "${RPMSG_DRV}/${RPMSG_DEV}" ]]; then
    echo "tb-adsp-recover: rebinding ${RPMSG_DEV}"
    echo "$RPMSG_DEV" > "${RPMSG_DRV}/unbind" 2>/dev/null || true
    sleep 0.5
    echo "$RPMSG_DEV" > "${RPMSG_DRV}/bind" 2>/dev/null || true
    for _ in $(seq 1 15); do
      battery_ok && break
      sleep 0.2
    done
  fi
  if ! battery_ok && [[ -e "${PLAT_DRV}/${PLAT_DEV}" ]]; then
    echo "tb-adsp-recover: rebinding ${PLAT_DEV}"
    echo "$PLAT_DEV" > "${PLAT_DRV}/unbind" 2>/dev/null || true
    sleep 0.8
    echo "$PLAT_DEV" > "${PLAT_DRV}/bind" 2>/dev/null || true
    for _ in $(seq 1 15); do
      battery_ok && break
      sleep 0.2
    done
  fi
fi

# Case 2: Audio is missing OR battery still failed -> ADSP (remoteproc0) itself wedged; restart ADSP
if ! battery_ok || ! audio_ok; then
  if [[ -w "$RPROC0_STATE" ]]; then
    echo "tb-adsp-recover: restarting ADSP (remoteproc0) to recover battery + audio + sensors..."
    echo stop > "$RPROC0_STATE" 2>/dev/null || true
    sleep 1.2
    echo start > "$RPROC0_STATE" 2>/dev/null || true

    # Wait up to 10s for ADSP, battery, and ALSA soundcard to come up
    for _ in $(seq 1 40); do
      if battery_ok && audio_ok; then
        break
      fi
      sleep 0.25
    done
  fi
fi

# Refresh dependent system services once recovered
if audio_ok; then
  systemctl restart tb-audio-init.service 2>/dev/null || true
  systemctl restart tb-microphone-init.service 2>/dev/null || true
fi
if battery_ok; then
  systemctl restart upower.service 2>/dev/null || true
  sleep 0.5
  systemctl restart tb710fu-profile-tuning.service 2>/dev/null || true
fi
systemctl restart iio-sensor-proxy.service 2>/dev/null || true

echo "tb-adsp-recover: finished (battery=$(cat "$BAT_CAP" 2>/dev/null || echo ERR)%, audio=$(audio_ok && echo ok || echo missing))"
exit 0
EOF
chmod 0755 /usr/local/sbin/tb-battery-recover.sh

echo "=== [2/3] 注册开机异步自愈服务 /etc/systemd/system/tb-battery-recover.service ==="
cat <<'EOF' > /etc/systemd/system/tb-battery-recover.service
[Unit]
Description=TB710FU ADSP / PMIC-Glink / Audio boot race recovery
After=qrtr-ns.service upower.service
Wants=qrtr-ns.service

[Service]
Type=simple
ExecStart=/usr/local/sbin/tb-battery-recover.sh

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable tb-battery-recover.service

echo "=== [3/3] 立即执行现场自愈（同时恢复电量 + 音频 + 传感器）并验证 ==="
/usr/local/sbin/tb-battery-recover.sh
echo "--- 恢复后电量 ---"
echo "capacity=$(cat /sys/class/power_supply/battery/capacity 2>&1 || true)% status=$(cat /sys/class/power_supply/battery/status 2>&1 || true)"
upower -i /org/freedesktop/UPower/devices/DisplayDevice 2>&1 | grep -E "state:|percentage:|icon-name:" || true
echo "--- 恢复后声卡 ---"
cat /proc/asound/cards 2>&1 || true
