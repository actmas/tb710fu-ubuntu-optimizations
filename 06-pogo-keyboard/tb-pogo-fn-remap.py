#!/usr/bin/python3 -I
"""TB710FU: Remap Lenovo Pogo keyboard top row F1-F9 to media hotkeys (Stage 7 netlink event-driven)."""
import glob
import os
import select
import signal
import socket
import time
import evdev
from evdev import ecodes as e

REMAP_NAME = "Lenovo Keyboard Pack For Yoga Tab Keyboard (Media)"
TARGET_PHYS = "input/lenovo_kb"
NETLINK_KOBJECT_UEVENT = 15
UEVENT_FALLBACK_SEC = 60.0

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


def is_input_add_uevent(payload: bytes) -> bool:
    """Return True if a raw kernel uevent packet indicates an input device add/change."""
    if not payload:
        return False
    fields = payload.split(b"\x00")
    has_input = b"SUBSYSTEM=input" in fields
    has_action = (b"ACTION=add" in fields) or (b"ACTION=change" in fields) or (b"ACTION=bind" in fields)
    return has_input and has_action


def open_uevent_socket():
    try:
        sock = socket.socket(socket.AF_NETLINK, socket.SOCK_DGRAM, NETLINK_KOBJECT_UEVENT)
        sock.bind((0, 1))
        sock.setblocking(False)
        return sock
    except OSError:
        return None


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


def run_bridge(dev, wake_r, stop_flag):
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
        while not stop_flag[0]:
            try:
                r, _, _ = select.select([dev.fd, ui.fd, wake_r], [], [])
            except InterruptedError:
                continue
            if wake_r in r:
                try:
                    os.read(wake_r, 64)
                except BlockingIOError:
                    pass
                if stop_flag[0]:
                    break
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
    stop_flag = [False]
    wake_r, wake_w = os.pipe()
    os.set_blocking(wake_r, False)
    os.set_blocking(wake_w, False)
    prev_wakeup_fd = signal.set_wakeup_fd(wake_w, warn_on_full_buffer=False)

    def _on_stop(*_):
        stop_flag[0] = True

    signal.signal(signal.SIGTERM, _on_stop)
    signal.signal(signal.SIGINT, _on_stop)

    uevent_sock = open_uevent_socket()
    print(
        f"tb-pogo-fn-remap: ready (netlink_uevent={'on' if uevent_sock else 'fallback'})",
        flush=True,
    )

    try:
        while not stop_flag[0]:
            dev = find_pogo_kb()
            if dev is not None:
                try:
                    run_bridge(dev, wake_r, stop_flag)
                except OSError as exc:
                    print(f"tb-pogo-fn-remap: device disconnected/error ({exc}), waiting...", flush=True)
                    time.sleep(0.5)
                continue

            # Detached: block silently on kernel input uevents (with 60s safety sweep)
            if uevent_sock is None:
                try:
                    select.select([wake_r], [], [], 15.0)
                except InterruptedError:
                    pass
                continue

            deadline = time.monotonic() + UEVENT_FALLBACK_SEC
            while not stop_flag[0]:
                rem = deadline - time.monotonic()
                if rem <= 0:
                    break
                try:
                    ready, _, _ = select.select([uevent_sock, wake_r], [], [], rem)
                except InterruptedError:
                    continue
                if wake_r in ready:
                    try:
                        os.read(wake_r, 64)
                    except BlockingIOError:
                        pass
                    if stop_flag[0]:
                        break
                if uevent_sock in ready:
                    matched = False
                    while True:
                        try:
                            pkt = uevent_sock.recv(8192)
                        except BlockingIOError:
                            break
                        except OSError:
                            break
                        if is_input_add_uevent(pkt):
                            matched = True
                    if matched:
                        # Brief settle for udev /dev/input/event* node creation
                        time.sleep(0.15)
                        break
    finally:
        if uevent_sock is not None:
            try:
                uevent_sock.close()
            except OSError:
                pass
        signal.set_wakeup_fd(prev_wakeup_fd)
        os.close(wake_r)
        os.close(wake_w)


if __name__ == "__main__":
    main()
