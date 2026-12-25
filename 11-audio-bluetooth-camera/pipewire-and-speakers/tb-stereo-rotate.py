#!/usr/bin/env python3
"""TB710FU Quad-Speaker Auto Stereo Rotation Daemon (iPad Pro / HyperOS style).

Event-driven (zero polling): subscribes to org.gnome.Mutter.DisplayConfig
MonitorsChanged and keeps the PipeWire link between `tb710fu.effects.playback`
and `alsa_output.platform-sound.pro-output-0` aligned with physical screen
orientation (swaps FL <-> FR when DSI-1 is rotated 180 degrees / transform=2).
"""
import logging
import signal
import subprocess
import sys
import gi

gi.require_version("Gio", "2.0")
gi.require_version("GLib", "2.0")
from gi.repository import Gio, GLib

try:
    gi.require_version("GLibUnix", "2.0")
    from gi.repository import GLibUnix
except (ValueError, ImportError):
    GLibUnix = None

DISP_DEST = "org.gnome.Mutter.DisplayConfig"
DISP_PATH = "/org/gnome/Mutter/DisplayConfig"
DISP_IFACE = "org.gnome.Mutter.DisplayConfig"

SRC_NODE = "tb710fu.effects.playback"
DST_NODE = "alsa_output.platform-sound.pro-output-0"

logging.basicConfig(level=logging.INFO, format="%(asctime)s [tb-stereo-rotate] %(message)s")
log = logging.getLogger("tb-stereo-rotate")


def run_cmd(*args, timeout=5):
    try:
        return subprocess.run(args, text=True, capture_output=True, timeout=timeout)
    except (subprocess.TimeoutExpired, OSError) as exc:
        log.warning("Command %s failed/timed out: %s", args, exc)
        return subprocess.CompletedProcess(args, 124, "", str(exc))


def get_dsi_transform(bus) -> int:
    try:
        res = bus.call_sync(
            DISP_DEST, DISP_PATH, DISP_IFACE, "GetCurrentState",
            None, None, Gio.DBusCallFlags.NONE, 2000, None
        ).unpack()
    except GLib.Error:
        return 0
    _serial, _monitors, logical_monitors, _props = res
    for _x, _y, _scale, transform, _primary, lm_mons, _lm_props in logical_monitors:
        for conn, _v, _p, _s in lm_mons:
            if conn == "DSI-1":
                return int(transform)
    return 0


def current_link_state(timeout=5) -> str:
    p = run_cmd("pw-link", "-l", timeout=timeout)
    if p.returncode != 0:
        return "missing"
    lines = p.stdout.splitlines()
    fl_to = None
    fr_to = None
    cur = None
    for line in lines:
        if not line.startswith(" "):
            cur = line.strip()
        elif "|->" in line and cur:
            target = line.split("|->", 1)[1].strip()
            if cur == f"{SRC_NODE}:output_FL" and target.startswith(DST_NODE):
                fl_to = target.split(":")[-1]
            elif cur == f"{SRC_NODE}:output_FR" and target.startswith(DST_NODE):
                fr_to = target.split(":")[-1]
    if fl_to == "playback_FL" and fr_to == "playback_FR":
        return "normal"
    if fl_to == "playback_FR" and fr_to == "playback_FL":
        return "swapped"
    return "other"


def apply_stereo_wiring(swapped: bool, timeout=5):
    desired = "swapped" if swapped else "normal"
    cur = current_link_state(timeout=timeout)
    if cur in (desired, "missing"):
        return
    # Remove any existing FL/FR links between effects playback and physical speaker
    for src_ch in ("output_FL", "output_FR"):
        for dst_ch in ("playback_FL", "playback_FR"):
            run_cmd("pw-link", "-d", f"{SRC_NODE}:{src_ch}", f"{DST_NODE}:{dst_ch}", timeout=timeout)
    if swapped:
        r1 = run_cmd("pw-link", f"{SRC_NODE}:output_FL", f"{DST_NODE}:playback_FR", timeout=timeout)
        r2 = run_cmd("pw-link", f"{SRC_NODE}:output_FR", f"{DST_NODE}:playback_FL", timeout=timeout)
    else:
        r1 = run_cmd("pw-link", f"{SRC_NODE}:output_FL", f"{DST_NODE}:playback_FL", timeout=timeout)
        r2 = run_cmd("pw-link", f"{SRC_NODE}:output_FR", f"{DST_NODE}:playback_FR", timeout=timeout)
    if r1.returncode == 0 and r2.returncode == 0:
        log.info("Speaker stereo channels -> %s", desired)


def should_run_safety_timer(swapped: bool) -> bool:
    """Only arm the 30s PipeWire re-check timer while inverted 180 degrees."""
    return bool(swapped)


def main():
    bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
    loop = GLib.MainLoop()
    last_swapped = None
    safety_id = 0

    def update_safety_timer(swapped: bool):
        nonlocal safety_id
        if should_run_safety_timer(swapped):
            if not safety_id:
                safety_id = GLib.timeout_add_seconds(30, safety_tick)
        else:
            if safety_id:
                GLib.source_remove(safety_id)
                safety_id = 0

    def sync(_unused=None):
        nonlocal last_swapped
        tr = get_dsi_transform(bus)
        # Mutter transform: 0=normal, 1=90° CCW, 2=180° inverted, 3=270° CCW
        swapped = (tr == 2)
        apply_stereo_wiring(swapped)
        last_swapped = swapped
        update_safety_timer(swapped)
        return True

    def safety_tick():
        nonlocal safety_id
        tr = get_dsi_transform(bus)
        swapped = (tr == 2)
        if swapped:
            apply_stereo_wiring(True)
            return True
        apply_stereo_wiring(False)
        safety_id = 0
        return False

    bus.signal_subscribe(
        DISP_DEST, DISP_IFACE, "MonitorsChanged", DISP_PATH,
        None, Gio.DBusSignalFlags.NONE, lambda *_: sync(),
    )

    def stop(*_):
        nonlocal safety_id
        try:
            if safety_id:
                GLib.source_remove(safety_id)
                safety_id = 0
            if last_swapped:
                apply_stereo_wiring(False, timeout=1.5)
        except Exception as exc:
            log.warning("Shutdown cleanup skipped: %s", exc)
        finally:
            loop.quit()
        return False

    if GLibUnix is not None:
        GLibUnix.signal_add(GLib.PRIORITY_DEFAULT, signal.SIGTERM, stop)
        GLibUnix.signal_add(GLib.PRIORITY_DEFAULT, signal.SIGINT, stop)
    else:
        GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, signal.SIGTERM, stop)
        GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, signal.SIGINT, stop)

    sync()
    log.info("TB710FU speaker stereo rotation daemon started (swapped=%s)", last_swapped)
    loop.run()


if __name__ == "__main__":
    main()
