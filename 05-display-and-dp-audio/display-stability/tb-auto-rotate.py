#!/usr/bin/env python3
"""TB710FU auto-rotation fallback daemon for GNOME Wayland (Stage 11: on-demand sensor claim).

When a Bluetooth/USB pointer (such as an external mouse) is connected on a
tablet without SW_TABLET_MODE, Mutter exits touch_mode and sets
PanelOrientationManaged=false, pausing GNOME's built-in accelerometer rotation.

Stage 11 power optimization:
  - Only claims SensorProxy accelerometer & subscribes to SensorProxy
    PropertiesChanged when orientation-lock is False (auto-rotate enabled).
  - When orientation-lock is True, immediately releases the accelerometer claim
    and unsubscribes from SensorProxy signals so ADSP SSC accelerometer streams
    shut down completely (0.0/s wakeups, 0 ipcc_0/glink-smem ADSP IRQs).
"""

import logging
import signal
import gi

gi.require_version("Gio", "2.0")
gi.require_version("GLib", "2.0")
from gi.repository import Gio, GLib

try:
    gi.require_version("GLibUnix", "2.0")
    from gi.repository import GLibUnix
except (ValueError, ImportError):
    GLibUnix = None

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [tb-auto-rotate] %(levelname)s: %(message)s",
)
log = logging.getLogger("tb-auto-rotate")

SENSOR_BUS_NAME = "net.hadess.SensorProxy"
SENSOR_OBJ_PATH = "/net/hadess/SensorProxy"
SENSOR_IFACE = "net.hadess.SensorProxy"

DISP_BUS_NAME = "org.gnome.Mutter.DisplayConfig"
DISP_OBJ_PATH = "/org/gnome/Mutter/DisplayConfig"
DISP_IFACE = "org.gnome.Mutter.DisplayConfig"

SCREENSAVER_BUS_NAME = "org.gnome.ScreenSaver"
SCREENSAVER_OBJ_PATH = "/org/gnome/ScreenSaver"
SCREENSAVER_IFACE = "org.gnome.ScreenSaver"

INTERNAL_CONNECTOR = "DSI-1"
DEBOUNCE_MS = 250
CLAIM_RETRY_SEC = 2
CLAIM_MAX_ATTEMPTS = 20

# Matches GNOME Mutter meta_orientation_to_transform() -> MtkMonitorTransform
ORIENTATION_TO_TRANSFORM = {
    "normal": 0,      # MTK_MONITOR_TRANSFORM_NORMAL
    "left-up": 1,     # MTK_MONITOR_TRANSFORM_90
    "bottom-up": 2,   # MTK_MONITOR_TRANSFORM_180
    "right-up": 3,    # MTK_MONITOR_TRANSFORM_270
}


def _unwrap(val):
    while isinstance(val, GLib.Variant):
        val = val.unpack()
    return val


def should_hold_sensor_claim(orientation_locked: bool, sensor_owner: str | None) -> bool:
    """Pure decision helper: claim accelerometer only when unlocked and SensorProxy exists."""
    return (not bool(orientation_locked)) and bool(sensor_owner)


class AutoRotateDaemon:
    def __init__(self):
        self.loop = GLib.MainLoop()
        self.sys_bus = Gio.bus_get_sync(Gio.BusType.SYSTEM, None)
        self.ses_bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
        self.touch_settings = Gio.Settings.new(
            "org.gnome.settings-daemon.peripherals.touchscreen"
        )
        self.sensor_owner = None
        self.sensor_watch_id = 0
        self.sensor_sub_id = 0
        self.claimed_owner = None
        self.claim_retry_id = 0
        self.claim_attempts = 0
        self.debounce_id = 0
        self.last_orientation = None
        self.disp_sub_id = 0
        self.ss_sub_id = 0

        self.touch_settings.connect("changed::orientation-lock", self._on_lock_changed)
        self._subscribe_session_signals()
        self._watch_sensor_bus()

    def _is_locked(self) -> bool:
        return bool(self.touch_settings.get_boolean("orientation-lock"))

    def _subscribe_session_signals(self):
        self.disp_sub_id = self.ses_bus.signal_subscribe(
            DISP_BUS_NAME,
            "org.freedesktop.DBus.Properties",
            "PropertiesChanged",
            DISP_OBJ_PATH,
            DISP_IFACE,
            Gio.DBusSignalFlags.NONE,
            self._on_display_props_changed,
        )
        self.ss_sub_id = self.ses_bus.signal_subscribe(
            SCREENSAVER_BUS_NAME,
            SCREENSAVER_IFACE,
            "ActiveChanged",
            SCREENSAVER_OBJ_PATH,
            None,
            Gio.DBusSignalFlags.NONE,
            self._on_screensaver_changed,
        )

    def _subscribe_sensor_signals(self):
        if self.sensor_sub_id:
            return
        self.sensor_sub_id = self.sys_bus.signal_subscribe(
            SENSOR_BUS_NAME,
            "org.freedesktop.DBus.Properties",
            "PropertiesChanged",
            SENSOR_OBJ_PATH,
            SENSOR_IFACE,
            Gio.DBusSignalFlags.NONE,
            self._on_sensor_props_changed,
        )

    def _unsubscribe_sensor_signals(self):
        if self.sensor_sub_id:
            self.sys_bus.signal_unsubscribe(self.sensor_sub_id)
            self.sensor_sub_id = 0

    def _watch_sensor_bus(self):
        self.sensor_watch_id = Gio.bus_watch_name_on_connection(
            self.sys_bus,
            SENSOR_BUS_NAME,
            Gio.BusNameWatcherFlags.NONE,
            self._on_sensor_appeared,
            self._on_sensor_vanished,
        )

    def _on_sensor_appeared(self, _conn, _name, owner):
        self.sensor_owner = owner
        if self._is_locked():
            log.info(
                "SensorProxy appeared (%s); orientation-lock=true, staying idle (no claim)",
                owner,
            )
            self._unsubscribe_sensor_signals()
            self.claimed_owner = None
            return
        log.info("SensorProxy appeared (%s); reclaiming accelerometer", owner)
        self.claimed_owner = None
        self._subscribe_sensor_signals()
        self._ensure_claimed(reset_attempts=True)

    def _on_sensor_vanished(self, _conn, _name):
        log.info("SensorProxy vanished; clearing accelerometer claim")
        self.sensor_owner = None
        self.claimed_owner = None
        self._cancel_claim_retry()
        if self._is_locked():
            self._unsubscribe_sensor_signals()

    def _cancel_claim_retry(self):
        if self.claim_retry_id:
            GLib.source_remove(self.claim_retry_id)
            self.claim_retry_id = 0

    def _schedule_claim_retry(self):
        if self.claim_retry_id or self._is_locked():
            return
        if self.claim_attempts >= CLAIM_MAX_ATTEMPTS:
            log.warning(
                "Giving up ClaimAccelerometer after %d attempts (will retry on unlock/toggle/restart)",
                self.claim_attempts,
            )
            return
        self.claim_retry_id = GLib.timeout_add_seconds(
            CLAIM_RETRY_SEC, self._on_claim_retry_timeout
        )

    def _on_claim_retry_timeout(self):
        self.claim_retry_id = 0
        if not self._is_locked():
            self._ensure_claimed(reset_attempts=False)
        return GLib.SOURCE_REMOVE

    def _get_sensor_prop_live(self, prop_name: str):
        try:
            res = self.sys_bus.call_sync(
                SENSOR_BUS_NAME,
                SENSOR_OBJ_PATH,
                "org.freedesktop.DBus.Properties",
                "Get",
                GLib.Variant("(ss)", (SENSOR_IFACE, prop_name)),
                None,
                Gio.DBusCallFlags.NONE,
                2000,
                None,
            )
            return _unwrap(res)[0]
        except Exception:
            return None

    def _ensure_claimed(self, reset_attempts: bool = False) -> bool:
        if not should_hold_sensor_claim(self._is_locked(), self.sensor_owner):
            self._release_claim()
            return False

        if reset_attempts:
            self._cancel_claim_retry()
            self.claim_attempts = 0

        owner = self.sensor_owner
        if self.claimed_owner == owner:
            self._subscribe_sensor_signals()
            return True

        self._subscribe_sensor_signals()
        self.claim_attempts += 1

        # Wait until iio-sensor-proxy has registered the SSC accelerometer;
        # claiming while HasAccelerometer=False is recorded as a no-op per bus name.
        has_accel = self._get_sensor_prop_live("HasAccelerometer")
        if not has_accel:
            if self.claim_attempts == 1:
                log.info("SensorProxy (%s) has no accelerometer yet; waiting...", owner)
            self._schedule_claim_retry()
            return False

        try:
            self.sys_bus.call_sync(
                SENSOR_BUS_NAME,
                SENSOR_OBJ_PATH,
                SENSOR_IFACE,
                "ClaimAccelerometer",
                None,
                None,
                Gio.DBusCallFlags.NONE,
                3000,
                None,
            )
        except Exception as exc:
            if self.claim_attempts in (1, CLAIM_MAX_ATTEMPTS):
                log.warning(
                    "ClaimAccelerometer failed (attempt %d/%d): %s",
                    self.claim_attempts,
                    CLAIM_MAX_ATTEMPTS,
                    exc,
                )
            self._schedule_claim_retry()
            return False

        self.claimed_owner = owner
        self._cancel_claim_retry()
        self.claim_attempts = 0

        orient = self._get_sensor_orientation()
        log.info(
            "Claimed accelerometer on SensorProxy (%s); orientation=%s",
            owner,
            orient,
        )
        if orient:
            self._schedule_apply(orient)
        return True

    def _release_claim(self):
        self._cancel_claim_retry()
        self._unsubscribe_sensor_signals()
        if not self.claimed_owner:
            return
        try:
            if self.sensor_owner == self.claimed_owner:
                self.sys_bus.call_sync(
                    SENSOR_BUS_NAME,
                    SENSOR_OBJ_PATH,
                    SENSOR_IFACE,
                    "ReleaseAccelerometer",
                    None,
                    None,
                    Gio.DBusCallFlags.NONE,
                    1000,
                    None,
                )
                log.info("Released accelerometer claim on SensorProxy (%s)", self.claimed_owner)
        except Exception:
            pass
        self.claimed_owner = None

    def _get_sensor_orientation(self):
        if not self.sensor_owner:
            return None
        live = self._get_sensor_prop_live("AccelerometerOrientation")
        return str(live) if live is not None else None

    def _on_lock_changed(self, _settings, _key):
        locked = self._is_locked()
        log.info("orientation-lock changed -> %s", locked)
        if locked:
            if self.debounce_id:
                GLib.source_remove(self.debounce_id)
                self.debounce_id = 0
            self._release_claim()
        else:
            self._ensure_claimed(reset_attempts=True)
            orient = self._get_sensor_orientation()
            if orient:
                self._schedule_apply(orient)

    def _on_display_props_changed(
        self, _conn, _sender, _path, _iface, _signal, params
    ):
        if self._is_locked():
            return
        try:
            _changed_iface, changed, _invalidated = params.unpack()
        except Exception:
            return
        watched = (
            "PanelOrientationManaged",
            "HasExternalMonitor",
            "ApplyMonitorsConfigAllowed",
        )
        if not any(k in changed for k in watched):
            return
        if not self.claimed_owner:
            self._ensure_claimed(reset_attempts=True)
        orient = self._get_sensor_orientation()
        if orient:
            self._schedule_apply(orient)

    def _on_screensaver_changed(
        self, _conn, _sender, _path, _iface, _signal, params
    ):
        if self._is_locked():
            return
        try:
            (active,) = params.unpack()
        except Exception:
            return
        if not active:
            if not self.claimed_owner:
                self._ensure_claimed(reset_attempts=True)
            orient = self._get_sensor_orientation()
            if orient:
                self._schedule_apply(orient)

    def _on_sensor_props_changed(
        self, _conn, _sender, _path, _iface, _signal, params
    ):
        if self._is_locked():
            return
        try:
            _changed_iface, changed, _invalidated = params.unpack()
        except Exception:
            return
        if changed.get("HasAccelerometer") and not self.claimed_owner:
            self._ensure_claimed(reset_attempts=True)
        if "AccelerometerOrientation" in changed:
            orient = str(_unwrap(changed["AccelerometerOrientation"]))
            log.info("Sensor orientation changed -> %s", orient)
            self._schedule_apply(orient)

    def _schedule_apply(self, orientation: str):
        if orientation not in ORIENTATION_TO_TRANSFORM:
            return
        self.last_orientation = orientation
        if self.debounce_id:
            GLib.source_remove(self.debounce_id)
            self.debounce_id = 0
        self.debounce_id = GLib.timeout_add(DEBOUNCE_MS, self._apply_debounced)

    def _apply_debounced(self):
        self.debounce_id = 0
        if self.last_orientation:
            self._apply_orientation(self.last_orientation)
        return GLib.SOURCE_REMOVE

    def _get_display_props(self) -> dict:
        res = self.ses_bus.call_sync(
            DISP_BUS_NAME,
            DISP_OBJ_PATH,
            "org.freedesktop.DBus.Properties",
            "GetAll",
            GLib.Variant("(s)", (DISP_IFACE,)),
            None,
            Gio.DBusCallFlags.NONE,
            2000,
            None,
        )
        raw = res.unpack()[0]
        return {k: _unwrap(v) for k, v in raw.items()}

    def _apply_orientation(self, orientation: str):
        if self._is_locked():
            return

        target_transform = ORIENTATION_TO_TRANSFORM.get(orientation)
        if target_transform is None:
            return

        try:
            dprops = self._get_display_props()
        except Exception as exc:
            log.debug("DisplayConfig props unavailable: %s", exc)
            return

        if dprops.get("PanelOrientationManaged", False):
            # Mutter natively owns orientation; stand down.
            return
        if dprops.get("HasExternalMonitor", False):
            return
        if not dprops.get("ApplyMonitorsConfigAllowed", False):
            return

        try:
            state = self.ses_bus.call_sync(
                DISP_BUS_NAME,
                DISP_OBJ_PATH,
                DISP_IFACE,
                "GetCurrentState",
                None,
                None,
                Gio.DBusCallFlags.NONE,
                2000,
                None,
            ).unpack()
        except Exception as exc:
            log.warning("GetCurrentState failed: %s", exc)
            return

        serial, monitors, logical_monitors, global_props = state

        # Only operate when built-in DSI-1 is the sole active logical monitor.
        if len(logical_monitors) != 1:
            return
        lm_x, lm_y, lm_scale, lm_transform, lm_primary, lm_mons, _lm_props = logical_monitors[0]
        if len(lm_mons) != 1 or lm_mons[0][0] != INTERNAL_CONNECTOR:
            return

        if int(lm_transform) == target_transform:
            return

        current_mode = None
        out_props = {}
        for mon in monitors:
            spec, modes, m_props = mon
            if spec[0] != INTERNAL_CONNECTOR:
                continue
            for m in modes:
                m_id, _w, _h, _r, _ps, _ss, mp = m
                if mp.get("is-current"):
                    current_mode = m_id
                    break
            for read_k, write_k, sig in (
                ("color-mode", "color-mode", "u"),
                ("rgb-range", "rgb-range", "u"),
            ):
                if read_k in m_props:
                    out_props[write_k] = GLib.Variant(sig, _unwrap(m_props[read_k]))
            break

        if not current_mode:
            return

        apply_props = {}
        if "layout-mode" in global_props:
            apply_props["layout-mode"] = GLib.Variant("u", int(_unwrap(global_props["layout-mode"])))

        new_logical = [
            (
                int(lm_x),
                int(lm_y),
                float(lm_scale),
                int(target_transform),
                bool(lm_primary),
                [(INTERNAL_CONNECTOR, current_mode, out_props)],
            )
        ]

        try:
            # method=1 -> META_MONITORS_CONFIG_METHOD_TEMPORARY (does not overwrite monitors.xml)
            self.ses_bus.call_sync(
                DISP_BUS_NAME,
                DISP_OBJ_PATH,
                DISP_IFACE,
                "ApplyMonitorsConfig",
                GLib.Variant(
                    "(uua(iiduba(ssa{sv}))a{sv})",
                    (int(serial), 1, new_logical, apply_props),
                ),
                None,
                Gio.DBusCallFlags.NONE,
                3000,
                None,
            )
            log.info(
                "Rotated %s: orientation=%s transform %d -> %d",
                INTERNAL_CONNECTOR,
                orientation,
                int(lm_transform),
                target_transform,
            )
        except Exception as exc:
            log.warning("ApplyMonitorsConfig failed: %s", exc)

    def _stop(self, *_args):
        try:
            if self.debounce_id:
                GLib.source_remove(self.debounce_id)
                self.debounce_id = 0
            if self.sensor_watch_id:
                Gio.bus_unwatch_name(self.sensor_watch_id)
                self.sensor_watch_id = 0
            if self.disp_sub_id:
                self.ses_bus.signal_unsubscribe(self.disp_sub_id)
                self.disp_sub_id = 0
            if self.ss_sub_id:
                self.ses_bus.signal_unsubscribe(self.ss_sub_id)
                self.ss_sub_id = 0
            self._release_claim()
        except Exception as exc:
            log.warning("Shutdown cleanup skipped: %s", exc)
        finally:
            self.loop.quit()
        return GLib.SOURCE_REMOVE

    def run(self):
        if GLibUnix is not None:
            GLibUnix.signal_add(GLib.PRIORITY_DEFAULT, signal.SIGTERM, self._stop)
            GLibUnix.signal_add(GLib.PRIORITY_DEFAULT, signal.SIGINT, self._stop)
        else:
            GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, signal.SIGTERM, self._stop)
            GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, signal.SIGINT, self._stop)
        try:
            self.loop.run()
        finally:
            self._release_claim()


if __name__ == "__main__":
    AutoRotateDaemon().run()
