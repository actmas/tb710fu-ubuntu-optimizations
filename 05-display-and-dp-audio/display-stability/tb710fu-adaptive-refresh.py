#!/usr/bin/env python3
"""TB710FU event-driven adaptive refresh rate daemon for GNOME Wayland.

Switches DSI-1 seamlessly between 120Hz (active) and 60Hz (idle) using
org.gnome.Mutter.IdleMonitor (zero polling) and org.gnome.Mutter.DisplayConfig
(temporary modeset, preserving scale, rotation, and multi-monitor layout).
"""

import json
import logging
import os
import signal
import sys

import gi

gi.require_version("Gio", "2.0")
from gi.repository import Gio, GLib  # noqa: E402

try:
    from gi.repository import GLibUnix  # noqa: E402
except ImportError:
    GLibUnix = None

CONNECTOR = os.environ.get("TB_ARR_CONNECTOR", "DSI-1")
HIGH_MODE = os.environ.get("TB_ARR_HIGH_MODE", "3200x2000@120.000")
HIGH_MODES = tuple(
    m.strip()
    for m in os.environ.get("TB_ARR_HIGH_MODES", "3200x2000@144.000,3200x2000@120.000").split(",")
    if m.strip()
)
LOW_MODE = os.environ.get("TB_ARR_LOW_MODE", "3200x2000@60.000")
IDLE_MS = int(os.environ.get("TB_ARR_IDLE_MS", "3000"))
BATTERY_ONLY = os.environ.get("TB_ARR_BATTERY_ONLY", "1") != "0"

from pathlib import Path  # noqa: E402

RATE_CFG = Path.home() / ".config/tb710fu-display-rate.json"
RATE_MODE_MAP = {
    "144": "3200x2000@144.000",
    "120": "3200x2000@120.000",
    "60": "3200x2000@60.000",
}


def _preferred_rate_mode() -> str | None:
    try:
        mode = str(json.loads(RATE_CFG.read_text()).get("mode", "")).strip()
        return RATE_MODE_MAP.get(mode)
    except Exception:
        return None


def _external_dp_connected() -> bool:
    for p in Path("/sys/class/drm").glob("card*-DP-*"):
        try:
            if (p / "status").read_text().strip() == "connected":
                return True
        except OSError:
            pass
    return False


def _on_battery() -> bool:
    try:
        return Path("/sys/class/power_supply/battery/status").read_text().strip() == "Discharging"
    except OSError:
        return False

IDLE_DEST = "org.gnome.Mutter.IdleMonitor"
IDLE_PATH = "/org/gnome/Mutter/IdleMonitor/Core"
IDLE_IFACE = "org.gnome.Mutter.IdleMonitor"

DISP_DEST = "org.gnome.Mutter.DisplayConfig"
DISP_PATH = "/org/gnome/Mutter/DisplayConfig"
DISP_IFACE = "org.gnome.Mutter.DisplayConfig"

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [tb710fu-arr] %(levelname)s: %(message)s",
)
log = logging.getLogger("tb710fu-arr")


class AdaptiveRefreshDaemon:
    def __init__(self) -> None:
        self.bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
        self.loop = GLib.MainLoop()
        self.idle_watch_id: int | None = None
        self.active_watch_id: int | None = None
        self.sub_id: int | None = None
        self.current_target: str | None = None
        self.preferred_high_mode: str = HIGH_MODE

    def _get_disp_prop(self, name: str):
        res = self.bus.call_sync(
            DISP_DEST,
            DISP_PATH,
            "org.freedesktop.DBus.Properties",
            "Get",
            GLib.Variant("(ss)", (DISP_IFACE, name)),
            GLib.VariantType("(v)"),
            Gio.DBusCallFlags.NONE,
            2000,
            None,
        )
        return res.unpack()[0]

    def set_refresh_mode(self, target_mode: str | None) -> bool:
        want_low = (target_mode == LOW_MODE)
        pref_mode = _preferred_rate_mode()
        if pref_mode == LOW_MODE:
            # User explicitly locked 60 Hz power-saver mode via tb-display-rate; stay hands-off.
            self.current_target = None
            log.debug("User preferred mode is %s; skipping ARR switch", LOW_MODE)
            return False
        if pref_mode in HIGH_MODES:
            self.preferred_high_mode = pref_mode
        if want_low:
            # Hardware Red Line #4: never modeset DSI-1 while external DP is connected
            if _external_dp_connected():
                log.debug("External DP connected; keeping high refresh steady")
                return False
            # Stay silky smooth (144Hz/120Hz) on AC; save power with 60Hz idle drop on Battery
            if BATTERY_ONLY and not _on_battery():
                log.debug("On AC power (BATTERY_ONLY=1); skipping drop to %s", LOW_MODE)
                return False
        try:
            if self._get_disp_prop("PowerSaveMode") != 0:
                log.debug("Display in power save mode; skipping switch to %s", target_mode)
                return False
            if not self._get_disp_prop("ApplyMonitorsConfigAllowed"):
                log.debug("ApplyMonitorsConfig not allowed; skipping switch to %s", target_mode)
                return False

            state = self.bus.call_sync(
                DISP_DEST,
                DISP_PATH,
                DISP_IFACE,
                "GetCurrentState",
                None,
                None,
                Gio.DBusCallFlags.NONE,
                2000,
                None,
            ).unpack()
        except GLib.Error as exc:
            log.warning("Failed to query DisplayConfig: %s", exc.message)
            return False

        serial, monitors, logical_monitors, props = state

        # Map connector -> (current_mode_id, available_mode_ids)
        connector_modes: dict[str, tuple[str | None, set[str]]] = {}
        for mon_spec, modes, _mon_props in monitors:
            conn = mon_spec[0]
            cur_mode = None
            avail = set()
            for mode_id, _w, _h, _rr, _ps, _ss, mode_props in modes:
                avail.add(mode_id)
                if mode_props.get("is-current"):
                    cur_mode = mode_id
            connector_modes[conn] = (cur_mode, avail)

        if CONNECTOR not in connector_modes:
            log.debug("Connector %s not found; skipping", CONNECTOR)
            return False

        cur_mode, avail_modes = connector_modes[CONNECTOR]
        # Track whichever high refresh mode the user actively selected (144Hz or 120Hz)
        if cur_mode in HIGH_MODES and pref_mode is None:
            self.preferred_high_mode = cur_mode

        resolved_target = LOW_MODE if want_low else (target_mode or self.preferred_high_mode)
        if not want_low and _external_dp_connected() and resolved_target == "3200x2000@144.000":
            resolved_target = HIGH_MODE
        if resolved_target not in avail_modes:
            log.warning("Target mode %s not available on %s", resolved_target, CONNECTOR)
            return False

        if cur_mode == resolved_target:
            if want_low:
                # Already at 60 Hz before idle triggered (e.g. manually chosen 60 Hz):
                # return False so UserActiveWatch is NOT armed to bump it back up to 120 Hz.
                return False
            self.current_target = resolved_target
            return True

        # Respect any custom mode outside the managed 144Hz/120Hz/60Hz family
        if cur_mode not in (*HIGH_MODES, LOW_MODE):
            log.debug("Connector %s in unmanaged mode %s; skipping", CONNECTOR, cur_mode)
            return False

        target_mode = resolved_target

        new_logical = []
        for x, y, scale, transform, primary, lm_mons, _lm_props in logical_monitors:
            mon_entries = []
            for m_conn, _v, _p, _s in lm_mons:
                if m_conn == CONNECTOR:
                    mode_to_use = target_mode
                else:
                    mode_to_use = connector_modes.get(m_conn, (None, set()))[0]
                    if not mode_to_use:
                        log.warning("Missing current mode for %s; aborting switch", m_conn)
                        return False
                mon_entries.append((m_conn, mode_to_use, {}))
            new_logical.append((x, y, scale, transform, primary, mon_entries))

        apply_props = {}
        if "layout-mode" in props:
            apply_props["layout-mode"] = GLib.Variant("u", int(props["layout-mode"]))

        try:
            # method=1 => temporary (does not overwrite monitors.xml or prompt confirmation)
            self.bus.call_sync(
                DISP_DEST,
                DISP_PATH,
                DISP_IFACE,
                "ApplyMonitorsConfig",
                GLib.Variant(
                    "(uua(iiduba(ssa{sv}))a{sv})",
                    (serial, 1, new_logical, apply_props),
                ),
                None,
                Gio.DBusCallFlags.NONE,
                2000,
                None,
            )
            self.current_target = target_mode
            log.info("Switched %s: %s -> %s", CONNECTOR, cur_mode, target_mode)
            return True
        except GLib.Error as exc:
            log.warning("ApplyMonitorsConfig failed: %s", exc.message)
            return False

    def _add_idle_watch(self) -> None:
        res = self.bus.call_sync(
            IDLE_DEST,
            IDLE_PATH,
            IDLE_IFACE,
            "AddIdleWatch",
            GLib.Variant("(t)", (IDLE_MS,)),
            GLib.VariantType("(u)"),
            Gio.DBusCallFlags.NONE,
            2000,
            None,
        )
        self.idle_watch_id = res.unpack()[0]
        log.info("Registered IdleWatch id=%d (%d ms)", self.idle_watch_id, IDLE_MS)

    def _add_active_watch(self) -> None:
        if self.active_watch_id is not None:
            return
        res = self.bus.call_sync(
            IDLE_DEST,
            IDLE_PATH,
            IDLE_IFACE,
            "AddUserActiveWatch",
            None,
            GLib.VariantType("(u)"),
            Gio.DBusCallFlags.NONE,
            2000,
            None,
        )
        self.active_watch_id = res.unpack()[0]

    def _remove_watch(self, watch_id: int | None) -> None:
        if watch_id is None:
            return
        try:
            self.bus.call_sync(
                IDLE_DEST,
                IDLE_PATH,
                IDLE_IFACE,
                "RemoveWatch",
                GLib.Variant("(u)", (watch_id,)),
                None,
                Gio.DBusCallFlags.NONE,
                1000,
                None,
            )
        except GLib.Error:
            pass

    def _on_watch_fired(self, _conn, _sender, _path, _iface, _signal, params) -> None:
        watch_id = params.unpack()[0]
        if watch_id == self.idle_watch_id:
            # Stage 15: only arm UserActiveWatch when we actually dropped to LOW_MODE
            # (eliminates wasted DisplayConfig.GetCurrentState D-Bus round-trips on AC / DP).
            if self.set_refresh_mode(LOW_MODE):
                self._add_active_watch()
        elif watch_id == self.active_watch_id:
            # UserActiveWatch is one-shot and auto-removed by Mutter once fired
            self.active_watch_id = None
            if self.current_target == LOW_MODE:
                self.set_refresh_mode(None)

    def stop(self, *_args) -> bool:
        try:
            self._remove_watch(self.idle_watch_id)
            self._remove_watch(self.active_watch_id)
            if self.sub_id is not None:
                self.bus.signal_unsubscribe(self.sub_id)
            if self.current_target == LOW_MODE:
                log.info("Stopping daemon; restoring %s", self.preferred_high_mode)
                self.set_refresh_mode(None)
        except Exception as exc:
            log.warning("Shutdown cleanup skipped: %s", exc)
        finally:
            self.loop.quit()
        return False

    def run(self) -> None:
        self.sub_id = self.bus.signal_subscribe(
            IDLE_DEST,
            IDLE_IFACE,
            "WatchFired",
            IDLE_PATH,
            None,
            Gio.DBusSignalFlags.NONE,
            self._on_watch_fired,
        )
        self._add_idle_watch()

        # If already idle past threshold on startup, drop to LOW_MODE now
        try:
            idle_now = self.bus.call_sync(
                IDLE_DEST,
                IDLE_PATH,
                IDLE_IFACE,
                "GetIdletime",
                None,
                GLib.VariantType("(t)"),
                Gio.DBusCallFlags.NONE,
                2000,
                None,
            ).unpack()[0]
            if idle_now >= IDLE_MS:
                if self.set_refresh_mode(LOW_MODE):
                    self._add_active_watch()
        except GLib.Error:
            pass

        if GLibUnix is not None:
            GLibUnix.signal_add(GLib.PRIORITY_DEFAULT, signal.SIGTERM, self.stop)
            GLibUnix.signal_add(GLib.PRIORITY_DEFAULT, signal.SIGINT, self.stop)
        else:
            GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, signal.SIGTERM, self.stop)
            GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, signal.SIGINT, self.stop)
        log.info(
            "Adaptive refresh daemon running: %s (%s <-> %s, idle=%dms)",
            CONNECTOR,
            HIGH_MODE,
            LOW_MODE,
            IDLE_MS,
        )
        self.loop.run()


if __name__ == "__main__":
    try:
        AdaptiveRefreshDaemon().run()
    except Exception as exc:
        log.exception("Fatal error: %s", exc)
        sys.exit(1)
