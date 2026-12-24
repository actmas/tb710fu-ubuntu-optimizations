#!/usr/bin/env bash
# TB710FU 紧急修复：
# 1. 平板模式吸附磁吸键盘时，霍尔传感器 (GPIO 66) 误触发合盖锁屏 + 休眠
# 2. 休眠期间解绑 pogo-keyboard 竞态导致唤醒卡顿
# 3. 唤醒后 wlp1s0 (WCN7850) 处于 unavailable 导致 Wi-Fi 无法搜索网络
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "请使用 sudo 运行此脚本：sudo $0"
  exit 1
fi

STAMP="$(date +%Y%m%d_%H%M%S)"

echo "=== [1/3] 修复 /usr/local/sbin/tb-hall-cover.py（磁吸键盘吸附防误触发合盖锁屏）==="
if [[ -f /usr/local/sbin/tb-hall-cover.py ]]; then
  cp -a /usr/local/sbin/tb-hall-cover.py "/usr/local/sbin/tb-hall-cover.py.bak-${STAMP}"
fi
cat <<'EOF' > /usr/local/sbin/tb-hall-cover.py
#!/usr/bin/python3
"""Handle the TB710FU cover for the active local graphical session.

Debounces GPIO 66 (cover Hall sensor) and ignores brief/spurious Hall-closed
pulses triggered when snapping the magnetic Pogo keyboard onto the tablet.
"""
from datetime import timedelta
from pathlib import Path
import subprocess
import sys
import time
import gpiod
from gpiod.line import Direction, Edge, Value

sys.path.insert(0, '/usr/local/lib')
from tb710fu_session import active_user, user_command

CHIP = '/dev/gpiochip0'
LINE = 66
POGO_CONNECT = Path('/sys/bus/platform/devices/pogo-keyboard/kb_connect_status')

CLOSE_DEBOUNCE_SEC = 0.80
OPEN_DEBOUNCE_SEC = 0.15
POGO_ATTACH_GRACE_SEC = 6.0


def read_pogo_connect():
    try:
        return POGO_CONNECT.read_text().strip()
    except OSError:
        return None


def run_as(user, command):
    return subprocess.run(
        user_command(user, command),
        timeout=5,
        check=True,
        text=True,
        capture_output=True,
    )


def cover_event(closed):
    user = active_user()
    if user is None:
        print('no active graphical user; cover event skipped', flush=True)
        return
    try:
        if closed:
            state = run_as(user, [
                'busctl', '--user', 'call', 'org.gnome.ScreenSaver',
                '/org/gnome/ScreenSaver', 'org.gnome.ScreenSaver', 'GetActive',
            ]).stdout.strip()
            if state != 'b true':
                run_as(user, [
                    'busctl', '--user', 'call', 'org.gnome.ScreenSaver',
                    '/org/gnome/ScreenSaver', 'org.gnome.ScreenSaver', 'Lock',
                ])
        mode = '3' if closed else '0'
        run_as(user, [
            'busctl', '--user', 'set-property', 'org.gnome.Mutter.DisplayConfig',
            '/org/gnome/Mutter/DisplayConfig', 'org.gnome.Mutter.DisplayConfig',
            'PowerSaveMode', 'i', mode,
        ])
        run_as(user, ['/usr/local/bin/tb-backlight-power', 'off' if closed else 'on'])
        print('cover closed' if closed else 'cover opened', flush=True)
    except (OSError, subprocess.SubprocessError) as exc:
        print(f'cover action failed: {exc}', flush=True)


def main():
    settings = gpiod.LineSettings(direction=Direction.INPUT, edge_detection=Edge.BOTH)
    last_pogo = read_pogo_connect()
    last_pogo_attach_ts = 0.0

    def update_pogo_state():
        nonlocal last_pogo, last_pogo_attach_ts
        cur = read_pogo_connect()
        if cur is not None:
            if last_pogo == '0' and cur == '1':
                last_pogo_attach_ts = time.monotonic()
                print('pogo keyboard attached (0 -> 1); suppressing cover-close for 6s', flush=True)
            last_pogo = cur

    with gpiod.request_lines(CHIP, consumer='tb710fu-cover-hall', config={LINE: settings}) as req:
        last_closed = (req.get_value(LINE) == Value.INACTIVE)
        print(f'monitoring GPIO 66; low=closed, high=open (initial closed={last_closed})', flush=True)
        while True:
            update_pogo_state()
            if not req.wait_edge_events(timedelta(seconds=1)):
                continue
            req.read_edge_events()
            pogo_before = read_pogo_connect()
            update_pogo_state()

            # Drain fast bounces; require longer sustained low before treating as cover-closed.
            initial_closed = (req.get_value(LINE) == Value.INACTIVE)
            debounce = CLOSE_DEBOUNCE_SEC if initial_closed else OPEN_DEBOUNCE_SEC
            deadline = time.monotonic() + debounce
            while time.monotonic() < deadline:
                rem = max(0.0, deadline - time.monotonic())
                if req.wait_edge_events(timedelta(seconds=min(rem, 0.1))):
                    req.read_edge_events()
                update_pogo_state()

            closed = (req.get_value(LINE) == Value.INACTIVE)
            pogo_after = read_pogo_connect()
            update_pogo_state()

            if closed == last_closed:
                continue

            if closed:
                recently_attached = (time.monotonic() - last_pogo_attach_ts) < POGO_ATTACH_GRACE_SEC
                pogo_changed_during_bounce = (
                    pogo_before is not None and pogo_after is not None and pogo_before != pogo_after
                )
                if recently_attached or pogo_changed_during_bounce:
                    print(
                        f'ignoring cover-closed pulse during pogo attach '
                        f'(before={pogo_before}, after={pogo_after})',
                        flush=True,
                    )
                    continue

            last_closed = closed
            cover_event(closed)


if __name__ == '__main__':
    main()
EOF
chmod 0755 /usr/local/sbin/tb-hall-cover.py
python3 -m py_compile /usr/local/sbin/tb-hall-cover.py
systemctl restart tb-hall-cover.service

echo "=== [2/3] 加固 /usr/lib/systemd/system-sleep/tb710fu-suspend-power（防止 pogo 解绑卡死休眠/唤醒）==="
if [[ -f /usr/lib/systemd/system-sleep/tb710fu-suspend-power ]]; then
  cp -a /usr/lib/systemd/system-sleep/tb710fu-suspend-power "/usr/lib/systemd/system-sleep/tb710fu-suspend-power.bak-${STAMP}"
  if ! grep -q 'timeout 3 /usr/local/sbin/tb-pogo-power.sh off' /usr/lib/systemd/system-sleep/tb710fu-suspend-power; then
    sed -i 's#/usr/local/sbin/tb-pogo-power.sh off#timeout 3 /usr/local/sbin/tb-pogo-power.sh off#' \
      /usr/lib/systemd/system-sleep/tb710fu-suspend-power
  fi
fi

echo "=== [3/3] 更新 /usr/local/sbin/tb-battery-deep-idle.sh（唤醒立即恢复 pogo + 自动自愈 wlp1s0 unavailable）==="
if [[ -f /usr/local/sbin/tb-battery-deep-idle.sh ]]; then
  cp -a /usr/local/sbin/tb-battery-deep-idle.sh "/usr/local/sbin/tb-battery-deep-idle.sh.bak-${STAMP}"
fi
cat <<'EOF' > /usr/local/sbin/tb-battery-deep-idle.sh
#!/usr/bin/env bash
# TB710FU:
# - After 10 minutes of suspend on battery, turn off Wi-Fi/BT and pause pen daemon.
# - On EVERY wake (restore-on-wake), immediately rebind pogo-keyboard and self-heal
#   wlp1s0 if NetworkManager reports it "unavailable" (prevents "Scanning not allowed
#   while unavailable" after s2idle).
set -u

STATE_DIR="/run/tb710fu-deep-idle"
APPLIED_FLAG="$STATE_DIR/applied"
ACTION="${1:-apply}"

is_on_battery() {
  local st
  st="$(cat /sys/class/power_supply/battery/status 2>/dev/null || true)"
  [[ "$st" == "Discharging" ]]
}

restore_pogo() {
  local pogo_mark="/run/tb710fu-pogo-suspend-bound"
  if [[ -f "$pogo_mark" ]] && [[ ! -f "$STATE_DIR/applying" ]] && [[ -x /usr/local/sbin/tb-pogo-power.sh ]]; then
    timeout 4 /usr/local/sbin/tb-pogo-power.sh on 2>/dev/null || true
    rm -f "$pogo_mark"
  fi
}

wifi_dev_state() {
  /usr/bin/nmcli -t -f DEVICE,STATE dev 2>/dev/null | awk -F: '$1=="wlp1s0"{print $2; exit}'
}

heal_wifi_on_wake() {
  # Only heal if user has Wi-Fi radio enabled (or deep-idle turned it off).
  local radio st
  radio="$(/usr/bin/nmcli radio wifi 2>/dev/null || echo enabled)"
  if [[ "$radio" != "enabled" ]]; then
    return 0
  fi

  st="$(wifi_dev_state)"
  if [[ "$st" == "connected" || "$st" == "connecting" || "$st" == "disconnected" ]]; then
    return 0
  fi

  echo "tb-battery-deep-idle: wlp1s0 state after wake is '${st:-missing}', running Wi-Fi self-heal..."
  /usr/sbin/rfkill unblock wifi 2>/dev/null || true
  /usr/bin/nmcli radio wifi on 2>/dev/null || true
  /usr/bin/nmcli device set wlp1s0 managed yes 2>/dev/null || true
  /usr/sbin/ip link set wlp1s0 up 2>/dev/null || true
  sleep 2

  st="$(wifi_dev_state)"
  if [[ "$st" == "connected" || "$st" == "connecting" || "$st" == "disconnected" ]]; then
    /usr/bin/nmcli device wifi rescan ifname wlp1s0 2>/dev/null || true
    echo "tb-battery-deep-idle: wlp1s0 recovered (step 1 -> $st)"
    return 0
  fi

  echo "tb-battery-deep-idle: wlp1s0 still '${st:-missing}', restarting wpa_supplicant..."
  systemctl restart wpa_supplicant.service 2>/dev/null || true
  sleep 3

  st="$(wifi_dev_state)"
  if [[ "$st" == "connected" || "$st" == "connecting" || "$st" == "disconnected" ]]; then
    /usr/bin/nmcli device wifi rescan ifname wlp1s0 2>/dev/null || true
    echo "tb-battery-deep-idle: wlp1s0 recovered (step 2 wpa_supplicant -> $st)"
    return 0
  fi

  echo "tb-battery-deep-idle: wlp1s0 still '${st:-missing}', cycling NetworkManager Wi-Fi radio..."
  /usr/bin/nmcli radio wifi off 2>/dev/null || true
  sleep 1
  /usr/sbin/rfkill unblock wifi 2>/dev/null || true
  /usr/bin/nmcli radio wifi on 2>/dev/null || true
  sleep 2
  /usr/bin/nmcli device wifi rescan ifname wlp1s0 2>/dev/null || true
  echo "tb-battery-deep-idle: wlp1s0 after step 3 -> '$(wifi_dev_state)'"
}

restore_all() {
  if [[ -f "$APPLIED_FLAG" ]]; then
    echo "tb-battery-deep-idle: waiting for resume to settle before restoring..."
    sleep 2
    echo "tb-battery-deep-idle: restoring Wi-Fi, Bluetooth, and pen daemon..."
    if [[ "$(cat "$STATE_DIR/wifi_was_on" 2>/dev/null || echo 0)" == "1" ]]; then
      /usr/sbin/rfkill unblock wifi 2>/dev/null || true
      /usr/bin/nmcli radio wifi on 2>/dev/null || true
    fi
    if [[ "$(cat "$STATE_DIR/bt_was_unblocked" 2>/dev/null || echo 0)" == "1" ]]; then
      for _ in 1 2 3 4 5 6 7 8 9 10; do
        /usr/sbin/rfkill unblock bluetooth 2>/dev/null || true
        timeout 3 /usr/bin/bluetoothctl power on >/dev/null 2>&1 || true
        if timeout 3 /usr/bin/bluetoothctl show 2>/dev/null | grep -q "Powered: yes"; then
          break
        fi
        sleep 0.5
      done
      if [[ -s "$STATE_DIR/bt_connected_macs" ]]; then
        macs="$(cat "$STATE_DIR/bt_connected_macs" 2>/dev/null || true)"
        sleep 1
        for mac in $macs; do
          timeout 4 /usr/bin/bluetoothctl connect "$mac" >/dev/null 2>&1 || true
        done
      fi
    fi
    if [[ "$(cat "$STATE_DIR/pen_was_active" 2>/dev/null || echo 0)" == "1" ]]; then
      systemctl start --no-block tb710fu-pen-power.service 2>/dev/null || true
    fi
  fi
  rm -rf "$STATE_DIR"
}

if [[ "$ACTION" == "restore-on-wake" ]]; then
  if [[ -f "$STATE_DIR/applying" ]] || \
     [[ "$(systemctl show -p ActiveState --value tb-battery-deep-idle.service 2>/dev/null || true)" == "activating" ]]; then
    exit 0
  fi
  systemctl stop --no-block tb-battery-deep-idle.timer 2>/dev/null || true
  # Rebind pogo-keyboard promptly on wake instead of stalling 2s first.
  restore_pogo
  if [[ -f "$APPLIED_FLAG" ]]; then
    restore_all
  else
    sleep 2
    if [[ -f "$STATE_DIR/applying" ]] || \
       [[ "$(systemctl show -p ActiveState --value tb-battery-deep-idle.service 2>/dev/null || true)" == "activating" ]]; then
      exit 0
    fi
  fi
  heal_wifi_on_wake
  exit 0
fi

if [[ "$ACTION" == "restore" ]]; then
  systemctl stop --no-block tb-battery-deep-idle.timer 2>/dev/null || true
  restore_pogo
  restore_all
  heal_wifi_on_wake
  exit 0
fi

# ACTION == "apply" (triggered by 10-min WakeSystem timer)
if ! is_on_battery; then
  echo "tb-battery-deep-idle: on AC power, skipping deep idle."
  rm -rf "$STATE_DIR"
  exit 0
fi

if [[ -f "$APPLIED_FLAG" ]]; then
  exit 0
fi

mkdir -p "$STATE_DIR"
touch "$STATE_DIR/applying"

if [[ "$(/usr/bin/nmcli radio wifi 2>/dev/null || echo disabled)" == "enabled" ]]; then
  echo 1 > "$STATE_DIR/wifi_was_on"
  /usr/bin/nmcli radio wifi off 2>/dev/null || true
else
  echo 0 > "$STATE_DIR/wifi_was_on"
fi

if ! /usr/sbin/rfkill list bluetooth 2>/dev/null | grep -q "Soft blocked: yes"; then
  echo 1 > "$STATE_DIR/bt_was_unblocked"
  /usr/bin/bluetoothctl devices Connected 2>/dev/null | awk '{print $2}' > "$STATE_DIR/bt_connected_macs" || true
  /usr/sbin/rfkill block bluetooth 2>/dev/null || true
else
  echo 0 > "$STATE_DIR/bt_was_unblocked"
fi

if systemctl is-active --quiet tb710fu-pen-power.service 2>/dev/null; then
  echo 1 > "$STATE_DIR/pen_was_active"
  systemctl stop tb710fu-pen-power.service 2>/dev/null || true
else
  echo 0 > "$STATE_DIR/pen_was_active"
fi

date +%s > "$APPLIED_FLAG"

for _ in 1 2 3 4 5 6; do
  if ! /usr/bin/nmcli -t -f DEVICE,STATE dev 2>/dev/null | grep -qE '^wlp1s0:(connected|connecting|disconnecting|deactivating)'; then
    break
  fi
  sleep 0.5
done
sleep 1

if ! is_on_battery; then
  echo "tb-battery-deep-idle: AC connected during settle, restoring."
  restore_all
  restore_pogo
  heal_wifi_on_wake
  exit 0
fi

unlocked=0
while read -r sid _; do
  [ -n "${sid:-}" ] || continue
  if [[ "$(loginctl show-session "$sid" -p Type --value 2>/dev/null || true)" == "wayland" ]] && \
     [[ "$(loginctl show-session "$sid" -p State --value 2>/dev/null || true)" == "active" ]] && \
     [[ "$(loginctl show-session "$sid" -p LockedHint --value 2>/dev/null || true)" == "no" ]]; then
    unlocked=1
    break
  fi
done < <(loginctl list-sessions --no-legend 2>/dev/null || true)

if [[ "$unlocked" == "1" ]]; then
  echo "tb-battery-deep-idle: active session unlocked, restoring instead of suspending."
  restore_all
  restore_pogo
  heal_wifi_on_wake
  exit 0
fi

for _ in $(seq 1 40); do
  r_st="$(systemctl show -p ActiveState --value tb-battery-deep-idle-restore.service 2>/dev/null || true)"
  s_st="$(systemctl show -p ActiveState --value suspend.target 2>/dev/null || true)"
  if [[ "$r_st" != "activating" && "$r_st" != "active" && "$s_st" != "activating" && "$s_st" != "active" ]]; then
    break
  fi
  sleep 0.25
done

echo "tb-battery-deep-idle: applied (Wi-Fi/BT off, pen daemon paused); re-entering suspend."
rm -f "$STATE_DIR/applying"
systemctl suspend --no-block 2>/dev/null || true
EOF
chmod 0755 /usr/local/sbin/tb-battery-deep-idle.sh
bash -n /usr/local/sbin/tb-battery-deep-idle.sh

systemctl daemon-reload
echo "=== 全部修复已完成！==="
systemctl is-active tb-hall-cover.service
