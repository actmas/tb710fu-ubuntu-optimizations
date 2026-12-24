#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "请使用 sudo 运行此脚本：sudo $0"
  exit 1
fi

echo "=== [1/3] 安装磁吸键盘多媒体快捷键映射守护进程 /usr/local/sbin/tb-pogo-fn-remap.py ==="
cat <<'EOF' > /usr/local/sbin/tb-pogo-fn-remap.py
#!/usr/bin/python3 -I
"""TB710FU: Remap Lenovo Pogo keyboard top row F1-F9 to media hotkeys when modifiers aren't held."""
import glob
import select
import time
import evdev
from evdev import ecodes as e

REMAP_NAME = "Lenovo Keyboard Pack For Yoga Tab Keyboard (Media)"
TARGET_PHYS = "input/lenovo_kb"

FN_TO_MEDIA = {
    e.KEY_F1: e.KEY_MUTE,
    e.KEY_F2: e.KEY_VOLUMEDOWN,
    e.KEY_F3: e.KEY_VOLUMEUP,
    e.KEY_F4: e.KEY_MICMUTE,
    e.KEY_F5: e.KEY_BRIGHTNESSDOWN,
    e.KEY_F6: e.KEY_BRIGHTNESSUP,
    e.KEY_F8: e.KEY_ZOOM,
    e.KEY_F9: e.KEY_SCREEN,
}

MODIFIERS = {
    e.KEY_LEFTCTRL, e.KEY_RIGHTCTRL,
    e.KEY_LEFTALT, e.KEY_RIGHTALT,
    e.KEY_LEFTMETA, e.KEY_RIGHTMETA,
}


def find_pogo_kb():
    for path in sorted(glob.glob("/dev/input/event*")):
        try:
            dev = evdev.InputDevice(path)
            if dev.phys == TARGET_PHYS and dev.name != REMAP_NAME:
                return dev
            dev.close()
        except OSError:
            continue
    return None


def run_bridge(dev):
    # Ensure all target media keys exist in capabilities
    caps = dev.capabilities(absinfo=False)
    keys = set(caps.get(e.EV_KEY, []))
    keys.update(FN_TO_MEDIA.values())
    caps[e.EV_KEY] = sorted(keys)
    caps.pop(e.EV_SYN, None)

    ui = evdev.UInput(
        events=caps,
        name=REMAP_NAME,
        vendor=dev.info.vendor,
        product=dev.info.product,
        version=dev.info.version,
        bustype=dev.info.bustype,
        phys=TARGET_PHYS,
    )

    held_mods = set()
    active_remaps = {}  # orig_code -> mapped_code

    try:
        dev.grab()
        print(f"tb-pogo-fn-remap: grabbed {dev.path} ({dev.name})", flush=True)
        while True:
            r, _, _ = select.select([dev.fd, ui.fd], [], [], 5.0)
            if dev.fd in r:
                for ev in dev.read():
                    if ev.type == e.EV_KEY:
                        if ev.code in MODIFIERS:
                            if ev.value:
                                held_mods.add(ev.code)
                            else:
                                held_mods.discard(ev.code)

                        if ev.code in FN_TO_MEDIA:
                            if ev.value == 1:
                                mapped = ev.code if held_mods else FN_TO_MEDIA[ev.code]
                                active_remaps[ev.code] = mapped
                                ui.write(e.EV_KEY, mapped, 1)
                            elif ev.value == 0:
                                mapped = active_remaps.pop(ev.code, FN_TO_MEDIA[ev.code])
                                ui.write(e.EV_KEY, mapped, 0)
                            elif ev.value == 2:
                                mapped = active_remaps.get(ev.code, FN_TO_MEDIA[ev.code])
                                ui.write(e.EV_KEY, mapped, 2)
                            continue
                    ui.write(ev.type, ev.code, ev.value)
            if ui.fd in r:
                for ev in ui.read():
                    if ev.type == e.EV_LED:
                        dev.write(ev.type, ev.code, ev.value)
    finally:
        try:
            dev.ungrab()
        except OSError:
            pass
        try:
            dev.close()
        except OSError:
            pass
        try:
            ui.close()
        except OSError:
            pass


def main():
    while True:
        dev = find_pogo_kb()
        if dev is None:
            time.sleep(1.5)
            continue
        try:
            run_bridge(dev)
        except OSError as exc:
            print(f"tb-pogo-fn-remap: device disconnected/error ({exc}), waiting...", flush=True)
            time.sleep(1.0)


if __name__ == "__main__":
    main()
EOF
chmod 0755 /usr/local/sbin/tb-pogo-fn-remap.py
python3 -m py_compile /usr/local/sbin/tb-pogo-fn-remap.py

echo "=== [2/3] 创建 systemd 服务 /etc/systemd/system/tb-pogo-fn-remap.service ==="
cat <<'EOF' > /etc/systemd/system/tb-pogo-fn-remap.service
[Unit]
Description=TB710FU Pogo keyboard F1-F9 to media hotkey remapper
After=systemd-udev-settle.service

[Service]
Type=simple
ExecStart=/usr/bin/python3 -I /usr/local/sbin/tb-pogo-fn-remap.py
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF

echo "=== [3/3] 启用并启动服务 ==="
systemctl daemon-reload
systemctl enable --now tb-pogo-fn-remap.service
systemctl status tb-pogo-fn-remap.service --no-pager
echo "=== 完成！现在可以直接按音量、亮度等快捷调节键测试 ==="
