#!/usr/bin/env python3
"""TB710FU guard for reliable dual-display hotplug and max refresh rate.

On SM8650 (tb710fu_quad_trial=Y), DSI-1 @ 144Hz requires 4 DPU Layer Mixers /
DSPPs, leaving insufficient mixers when an external monitor (DP/HDMI) is active
(dpu_rm_reserve fails with -119 / ENAVAIL), which can leave either DSI-1 off
or both screens black.

This daemon watches org.gnome.Mutter.DisplayConfig.MonitorsChanged and:
1. When any external monitor is connected (even if DSI-1 or both screens failed
   to light up): ensures BOTH DSI-1 (at safe max <=120Hz) and the external
   monitor (with optional conservative dock-HDMI timings via TB_EDG_DOCK_MONITOR) are
   enabled in an extended dual-screen layout.
2. When no external monitor is connected: ensures DSI-1 is active at its
   hotplug-safe refresh rate (120Hz).
"""

from __future__ import annotations

import logging
from pathlib import Path

def hbr3_profile():
    node = Path("/sys/firmware/devicetree/base/soc@0/display-subsystem@ae00000/displayport-controller@af54000/ports/port@1/endpoint/link-frequencies")
    try:
        return int.from_bytes(node.read_bytes()[-8:], "big") == 8100000000
    except OSError:
        return False

HBR3_PROFILE = hbr3_profile()
try:
    AUTO_PROFILE = "tb710fu-auto-initrd.cpio.gz" in Path("/proc/cmdline").read_text()
except OSError:
    AUTO_PROFILE = False

import os
import signal
import subprocess
import sys
import time

import gi

gi.require_version("Gio", "2.0")
from gi.repository import Gio, GLib  # noqa: E402

try:
    from gi.repository import GLibUnix  # noqa: E402
except ImportError:
    GLibUnix = None

INTERNAL_CONNECTOR = os.environ.get("TB_EDG_CONNECTOR", "DSI-1")
MAX_DUAL_RATE_HZ = float(os.environ.get("TB_EDG_MAX_DUAL_RATE", "125.0"))
SINGLE_RATE_CFG = Path.home() / ".config/tb710fu-display-rate.json"
DEBOUNCE_MS = int(os.environ.get("TB_EDG_DEBOUNCE_MS", "150"))
SINGLE_RESTORE_DELAY_MS = int(os.environ.get("TB_EDG_SINGLE_DELAY_MS", "3000"))


def _single_screen_max_hz() -> float:
    """Return user's preferred single-screen refresh cap (144/120/60 Hz); dual-screen always uses MAX_DUAL_RATE_HZ."""
    try:
        import json
        mode = str(json.loads(SINGLE_RATE_CFG.read_text()).get("mode", "120"))
        if mode == "144":
            return 145.0
        if mode == "60":
            return 61.0
    except Exception:
        pass
    return MAX_DUAL_RATE_HZ

DISP_DEST = "org.gnome.Mutter.DisplayConfig"
DISP_PATH = "/org/gnome/Mutter/DisplayConfig"
DISP_IFACE = "org.gnome.Mutter.DisplayConfig"
APPLY_SIGNATURE = "(uua(iiduba(ssa{sv}))a{sv})"

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [tb-ext-display-guard] %(levelname)s: %(message)s",
)
log = logging.getLogger("tb-ext-display-guard")


def _unwrap(val):
    return val.unpack() if isinstance(val, GLib.Variant) else val


def _preferred_res(modes: list, current_mode: tuple | None) -> tuple[int, int]:
    if current_mode:
        return (int(current_mode[1]), int(current_mode[2]))
    for m in modes:
        if _unwrap(m[-1].get("is-preferred")):
            return (int(m[1]), int(m[2]))
    if modes:
        return (int(modes[0][1]), int(modes[0][2]))
    return (1920, 1080)


def ranked_modes_for_res(
    modes: list,
    current_mode: tuple | None,
    max_rate_hz: float | None = None,
) -> list[tuple]:
    """Return modes at preferred/current resolution sorted highest rate first."""
    target_res = _preferred_res(modes, current_mode)
    same_res = [m for m in modes if (int(m[1]), int(m[2])) == target_res]
    pool = same_res if same_res else list(modes)
    if max_rate_hz is not None:
        filtered = [m for m in pool if float(m[3]) <= max_rate_hz]
        if filtered:
            pool = filtered
    return sorted(pool, key=lambda m: float(m[3]), reverse=True)


def pick_safe_dual_mode(modes: list, current_mode: tuple | None) -> tuple | None:
    """Pick highest safe <=120Hz mode (preferring 120Hz, then 60Hz) for DSI-1."""
    ranked = ranked_modes_for_res(modes, current_mode, max_rate_hz=MAX_DUAL_RATE_HZ)
    return ranked[0] if ranked else None


def pick_best_scale(mode: tuple, preferred_scale: float) -> float:
    supported = mode[5]
    if supported and not any(abs(preferred_scale - s) < 1e-4 for s in supported):
        return float(min(supported, key=lambda s: abs(s - preferred_scale)))
    return float(preferred_scale)


def analyze_state(state: tuple) -> dict:
    """Extract connected/active connectors, current modes, and layout."""
    serial, monitors, logical, props = state
    active_conns: set[str] = set()
    logical_by_conn: dict[str, tuple] = {}
    for entry in logical:
        x, y, scale, transform, primary, lm_mons, _lm_props = entry
        for spec in lm_mons:
            conn = spec[0]
            active_conns.add(conn)
            logical_by_conn[conn] = (x, y, float(scale), int(transform), bool(primary))

    current_modes: dict[str, tuple] = {}
    all_modes: dict[str, list] = {}
    mon_props_map: dict[str, dict] = {}
    leased_specs: list[tuple] = []
    connected_conns: list[str] = []

    for mon_spec, modes, mon_props in monitors:
        conn = mon_spec[0]
        if _unwrap(mon_props.get("is-for-lease")):
            leased_specs.append(tuple(mon_spec))
            continue
        if not modes:
            continue
        connected_conns.append(conn)
        all_modes[conn] = modes
        mon_props_map[conn] = mon_props
        for mode in modes:
            if _unwrap(mode[-1].get("is-current")):
                current_modes[conn] = mode
                break

    external_connected = [c for c in connected_conns if c != INTERNAL_CONNECTOR]
    dsi_connected = INTERNAL_CONNECTOR in all_modes
    dsi_active = INTERNAL_CONNECTOR in active_conns and INTERNAL_CONNECTOR in current_modes
    external_active = any(c in active_conns and c in current_modes for c in external_connected)
    return {
        "monitor_specs": {a[0]: tuple(a) for a, _, _ in monitors},
        "serial": serial,
        "logical": logical,
        "logical_by_conn": logical_by_conn,
        "props": props,
        "connected_conns": connected_conns,
        "external_connected": external_connected,
        "dsi_connected": dsi_connected,
        "active_conns": active_conns,
        "current_modes": current_modes,
        "all_modes": all_modes,
        "mon_props": mon_props_map,
        "leased_specs": leased_specs,
        "dsi_active": dsi_active,
        "external_active": external_active,
    }


def _output_settings(info: dict, conn: str) -> dict:
    m_props = info["mon_props"].get(conn, {})
    settings = {}
    for read_k, write_k, sig in (
        ("is-underscanning", "underscanning", "b"),
        ("color-mode", "color-mode", "u"),
        ("rgb-range", "rgb-range", "u"),
    ):
        if read_k in m_props:
            settings[write_k] = GLib.Variant(sig, _unwrap(m_props[read_k]))
    return settings


def _apply_props(info: dict) -> dict:
    apply_props = {}
    if "layout-mode" in info["props"]:
        apply_props["layout-mode"] = GLib.Variant("u", int(_unwrap(info["props"]["layout-mode"])))
    if info["leased_specs"]:
        apply_props["monitors-for-lease"] = GLib.Variant("a(ssss)", info["leased_specs"])
    return apply_props


def build_candidate_plans(info: dict, failed_modes: set[tuple[str, str]]) -> list[tuple[list, dict, str]]:
    """Build ordered candidate ApplyMonitorsConfig payloads (highest rate first)."""
    if not info["dsi_connected"] and not info["external_connected"]:
        return []

    apply_props = _apply_props(info)

    # Case 1: Single screen (only DSI-1 connected) -> ensure DSI-1 is active at user's preferred rate (144/120/60Hz).
    if not info["external_connected"]:
        if not info["dsi_connected"]:
            return []
        dsi_cur = info["current_modes"].get(INTERNAL_CONNECTOR)
        single_cap = _single_screen_max_hz()
        dsi_ranked = [
            m for m in ranked_modes_for_res(info["all_modes"][INTERNAL_CONNECTOR], dsi_cur, single_cap)
            if (INTERNAL_CONNECTOR, m[0]) not in failed_modes
        ]
        if not dsi_ranked:
            return []
        target = dsi_ranked[0]
        if info["dsi_active"] and dsi_cur and dsi_cur[0] == target[0]:
            return []
        old = info["logical_by_conn"].get(INTERNAL_CONNECTOR)
        pref_scale = old[2] if old else 2.0
        transform = old[3] if old else 0
        plans = []
        for mode in dsi_ranked:
            scale = pick_best_scale(mode, pref_scale)
            logical = [(0, 0, scale, transform, True, [(INTERNAL_CONNECTOR, mode[0], _output_settings(info, INTERNAL_CONNECTOR))])]
            plans.append((logical, apply_props, f"{INTERNAL_CONNECTOR}={mode[0]}"))
        return plans

    # Case 2: External monitor(s) connected -> ensure BOTH DSI-1 (<=120Hz) and external(s) (max Hz) are active.
    dsi_cur = info["current_modes"].get(INTERNAL_CONNECTOR)
    dsi_mode = pick_safe_dual_mode(info["all_modes"][INTERNAL_CONNECTOR], dsi_cur) if info["dsi_connected"] else None

    ext_conns = info["external_connected"]
    ext_ranked_map: dict[str, list[tuple]] = {}
    for ec in ext_conns:
        cur = info["current_modes"].get(ec)
        specs = info["monitor_specs"]
        dock_mon = os.environ.get("TB_EDG_DOCK_MONITOR", "").strip()
        is_dock_target = bool(dock_mon) and (":".join(specs[ec][1:3]) == dock_mon or specs[ec][2] == dock_mon)
        direct = is_dock_target and any(m[0] == "2560x1440@170.002" for m in info["all_modes"][ec])
        if is_dock_target:
            if direct and (AUTO_PROFILE or not HBR3_PROFILE):
                cap = 170.5
                order = ("2560x1440@170.002", "2560x1440@119.998", "2560x1440@59.951", "1920x1080@60.000")
            elif HBR3_PROFILE:
                cap = 120.1
                order = ("2560x1440@119.998", "2560x1440@59.951", "1920x1080@60.000")
            else:
                cap = 60.1
                order = ("2560x1440@59.951", "1920x1080@60.000")
        else:
            cap = None
            order = ()
        ranked = [
            m for m in ranked_modes_for_res(info["all_modes"][ec], cur, cap)
            if (ec, m[0]) not in failed_modes
        ]
        if is_dock_target:
            choices = [m for name in order for m in info["all_modes"][ec]
                       if m[0] == name and (ec, name) not in failed_modes]
            if choices:
                ranked = choices
        if not ranked:
            ranked = ranked_modes_for_res(info["all_modes"][ec], cur, cap)
        if ranked:
            ext_ranked_map[ec] = ranked

    if not ext_ranked_map:
        return []

    # Check if everything is already active at the desired modes.
    all_active = (not info["dsi_connected"] or info["dsi_active"]) and all(
        ec in info["active_conns"] and ec in info["current_modes"] for ec in ext_ranked_map
    )
    dsi_ok = (not dsi_mode) or (dsi_cur and float(dsi_cur[3]) <= MAX_DUAL_RATE_HZ and dsi_cur[0] == dsi_mode[0])
    ext_ok = all(
        info["current_modes"].get(ec) and info["current_modes"][ec][0] == ext_ranked_map[ec][0][0]
        for ec in ext_ranked_map
    )
    if all_active and dsi_ok and ext_ok:
        return []

    # Build fallback list by stepping down the primary external monitor's refresh rate.
    primary_ext = ext_conns[0]
    plans: list[tuple[list, dict, str]] = []
    for ext_mode in ext_ranked_map[primary_ext]:
        chosen: dict[str, tuple] = {primary_ext: ext_mode}
        for ec in ext_conns[1:]:
            if ec in ext_ranked_map:
                chosen[ec] = ext_ranked_map[ec][0]
        if dsi_mode:
            chosen[INTERNAL_CONNECTOR] = dsi_mode

        # Preserve existing layout if all target connectors were already active.
        preserve = all(c in info["logical_by_conn"] and info["current_modes"].get(c, ())[1:3] == mode[1:3] for c, mode in chosen.items())
        new_logical = []
        if preserve:
            seen_primary = False
            for x, y, scale, transform, primary, lm_mons, _lm_props in info["logical"]:
                outputs = []
                for m_conn, _v, _p, _s in lm_mons:
                    if m_conn not in chosen:
                        continue
                    mode = chosen[m_conn]
                    scale = pick_best_scale(mode, float(scale))
                    outputs.append((m_conn, mode[0], _output_settings(info, m_conn)))
                if outputs:
                    is_primary = bool(primary) and not seen_primary
                    if is_primary:
                        seen_primary = True
                    new_logical.append((int(x), int(y), float(scale), int(transform), is_primary, outputs))
            if new_logical and not seen_primary:
                x, y, s, t, _p, o = new_logical[0]
                new_logical[0] = (x, y, s, t, True, o)
        else:
            # Recover clean dual layout: external on top at (0, 0), DSI-1 centered below as primary.
            cursor_x = 0
            max_ext_h = 0
            for ec in ext_conns:
                if ec not in chosen:
                    continue
                em = chosen[ec]
                old = info["logical_by_conn"].get(ec)
                escale = pick_best_scale(em, old[2] if old else 1.0)
                etrans = old[3] if old else 0
                ew = int(round(int(em[1]) / escale))
                eh = int(round(int(em[2]) / escale))
                new_logical.append((cursor_x, 0, escale, etrans, not bool(dsi_mode) and cursor_x == 0, [(ec, em[0], _output_settings(info, ec))]))
                cursor_x += ew
                max_ext_h = max(max_ext_h, eh)
            if dsi_mode:
                old_d = info["logical_by_conn"].get(INTERNAL_CONNECTOR)
                dscale = pick_best_scale(dsi_mode, old_d[2] if old_d else 2.0)
                dtrans = old_d[3] if old_d else 0
                dw = int(round(int(dsi_mode[1]) / dscale))
                dx = max(0, (cursor_x - dw) // 2)
                new_logical.append((dx, max_ext_h, dscale, dtrans, True, [(INTERNAL_CONNECTOR, dsi_mode[0], _output_settings(info, INTERNAL_CONNECTOR))]))

        desc = ", ".join(f"{c}={m[0]}" for c, m in chosen.items())
        plans.append((new_logical, apply_props, desc))
    return plans


class ExternalDisplayGuard:
    def __init__(self) -> None:
        self.bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
        self.loop = GLib.MainLoop()
        self.pending_id: int | None = None
        self.sub_id: int | None = None
        self.startup_retries: int = 0
        self.failed_modes: set[tuple[str, str]] = set()
        self.last_topology: tuple[str, ...] = ()
        self.single_defer_id: int | None = None

        self.hpd_pending = False
        self.settle_until = 0.0
        self.resume_at = 0.0
        self.ignore_until = 0.0
        self.last_restart_at = 0.0
        self.restarting_ext = False

    def _drm_event(self, fd, condition):
        while True:
            dev = self.monitor.poll(timeout=0)
            if dev is None:
                break
            if dev.action != "change" or dev.sys_name not in ("card0", "card0-DP-1"):
                continue
            if dev.get("CONNECTOR") and dev.get("CONNECTOR") != self.dp_id:
                continue
            now = time.monotonic()
            log.info("DRM change %s hotplug=%s connector=%s", dev.sys_name, dev.get("HOTPLUG"), dev.get("CONNECTOR"))
            if now < self.ignore_until:
                log.info("Ignoring post-modeset DRM event during settle window")
                continue
            self.hpd_pending = True
            self.settle_until = now + 1.0
            self._schedule()
        return True

    def _cancel_single_defer(self) -> None:
        if self.single_defer_id is not None:
            GLib.source_remove(self.single_defer_id)
            self.single_defer_id = None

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

    def _set_power_save(self, mode: int) -> None:
        self.bus.call_sync(
            DISP_DEST,
            DISP_PATH,
            "org.freedesktop.DBus.Properties",
            "Set",
            GLib.Variant("(ssv)", (DISP_IFACE, "PowerSaveMode", GLib.Variant("i", mode))),
            None,
            Gio.DBusCallFlags.NONE,
            3000,
            None,
        )

    def _wait_dsi_dpms(self, expected: str, timeout_s: float = 1.5) -> bool:
        path = f"/sys/class/drm/card0-{INTERNAL_CONNECTOR}/dpms"
        deadline = time.monotonic() + timeout_s
        while time.monotonic() < deadline:
            try:
                with open(path, "r", encoding="utf-8") as fh:
                    if fh.read().strip().lower() == expected.lower():
                        return True
            except OSError:
                return False
            time.sleep(0.05)
        return False

    def _recover_dsi_latch(self) -> None:
        """Reset dual-DSI NT36532 panel latch via PowerSaveMode 3 -> 0 cycle."""
        try:
            if int(self._get_disp_prop("PowerSaveMode")) != 0:
                return
            log.info("Running DSI panel latch recovery (PowerSaveMode 3 -> 0)")
            self._set_power_save(3)
            self._wait_dsi_dpms("Off", 1.5)
            time.sleep(0.45)
        except GLib.Error as exc:
            log.warning("DSI latch recovery (off) failed: %s", exc.message)
        finally:
            try:
                self._set_power_save(0)
                self._wait_dsi_dpms("On", 1.5)
            except GLib.Error as exc:
                log.warning("DSI latch recovery (on) failed: %s", exc.message)
        bl_tool = os.path.expanduser("~/.local/bin/tb-backlight-power-user.py")
        if os.path.isfile(bl_tool) and os.access(bl_tool, os.X_OK):
            subprocess.run([bl_tool, "on"], check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def evaluate(self) -> bool:
        self.pending_id = None
        try:
            state = self.bus.call_sync(
                DISP_DEST,
                DISP_PATH,
                DISP_IFACE,
                "GetCurrentState",
                None,
                None,
                Gio.DBusCallFlags.NONE,
                3000,
                None,
            ).unpack()
        except GLib.Error as exc:
            if self.startup_retries < 15:
                self.startup_retries += 1
                self.pending_id = GLib.timeout_add(1000, self.evaluate)
            else:
                log.warning("GetCurrentState failed: %s", exc.message)
            return False

        info = analyze_state(state)
        topo = tuple(sorted(info["connected_conns"]))
        previous = self.last_topology
        if topo != self.last_topology:
            self.failed_modes.clear()
            self.last_topology = topo

        # If we just finished the 2s external off-period, re-enable directly
        # without re-entering the restart branch, and ignore post-training HPD.
        now = time.monotonic()
        if self.restarting_ext:
            if now < self.resume_at:
                self._schedule()
                return False
            self.restarting_ext = False
            self.hpd_pending = False
            self.ignore_until = now + 4.5
            return self._apply_for_state(info)

        # A dock can keep EDID and the desktop topology unchanged across HDMI HPD.
        # Only restart Dock HDMI (not fresh Direct DP plugs) and enforce cooldown
        # + post-enable ignore window so link training never causes a restart loop.
        restart = self.hpd_pending or previous == (INTERNAL_CONNECTOR,)
        self.hpd_pending = False
        is_direct_dp = (
            "DP-1" in info["all_modes"]
            and any(m[0] == "2560x1440@170.002" for m in info["all_modes"]["DP-1"])
        )
        dock_mon = os.environ.get("TB_EDG_DOCK_MONITOR", "").strip()
        need_dock_restart = (
            bool(dock_mon)
            and restart
            and not is_direct_dp
            and (now - self.last_restart_at) >= 8.0
            and topo == ("DP-1", INTERNAL_CONNECTOR)
            and (":".join(info["monitor_specs"]["DP-1"][1:3]) == dock_mon or info["monitor_specs"]["DP-1"][2] == dock_mon)
            and info["dsi_active"] and info["external_active"]
            and any(m[0] == "2560x1440@59.951" for m in info["all_modes"]["DP-1"])
        )
        if need_dock_restart:
            x, y, scale, rot, _ = info["logical_by_conn"][INTERNAL_CONNECTOR]
            panel = info["current_modes"][INTERNAL_CONNECTOR][0]
            layout = [(0, 0, scale, rot, True, [(INTERNAL_CONNECTOR, panel, {})])]
            try:
                self.bus.call_sync(DISP_DEST, DISP_PATH, DISP_IFACE, "ApplyMonitorsConfig",
                    GLib.Variant(APPLY_SIGNATURE, (info["serial"], 1, layout, _apply_props(info))),
                    None, Gio.DBusCallFlags.NONE, 3000, None)
                log.info("Dock monitor reconnected, restarting external output in 2.2 seconds")
                self.restarting_ext = True
                self.last_restart_at = now
                self.resume_at = now + 2.2
                self.ignore_until = self.resume_at + 4.5
                self._schedule()
                return False
            except GLib.Error as exc:
                log.warning("External restart failed: %s", exc.message)
        # If single-screen was ALREADY active with a valid native mode (e.g. user chose 144Hz/60Hz
        # or tb710fu-adaptive-refresh dropped to 60Hz on battery idle), do not fight it.
        # Only defer-restore when transitioning back from an external display disconnect.
        if not info["external_connected"] and info["dsi_active"]:
            dsi_cur = info["current_modes"].get(INTERNAL_CONNECTOR)
            if previous == (INTERNAL_CONNECTOR,) and dsi_cur and (int(dsi_cur[1]), int(dsi_cur[2])) == (3200, 2000):
                self._cancel_single_defer()
                return False
            dsi_ranked = ranked_modes_for_res(info["all_modes"].get(INTERNAL_CONNECTOR, []), dsi_cur, _single_screen_max_hz())
            if dsi_ranked and dsi_cur and dsi_cur[0] != dsi_ranked[0][0]:
                if self.single_defer_id is None:
                    self.single_defer_id = GLib.timeout_add(
                        SINGLE_RESTORE_DELAY_MS, self._apply_deferred_single
                    )
                return False
        self._cancel_single_defer()

        return self._apply_for_state(info)

    def _apply_deferred_single(self) -> bool:
        self.single_defer_id = None
        try:
            state = self.bus.call_sync(
                DISP_DEST, DISP_PATH, DISP_IFACE, "GetCurrentState",
                None, None, Gio.DBusCallFlags.NONE, 3000, None,
            ).unpack()
        except GLib.Error:
            return False
        info = analyze_state(state)
        if info["external_connected"]:
            return False
        return self._apply_for_state(info)

    def _apply_for_state(self, info: dict) -> bool:
        plans = build_candidate_plans(info, self.failed_modes)
        if not plans:
            return False

        try:
            if not self._get_disp_prop("ApplyMonitorsConfigAllowed"):
                return False
        except GLib.Error:
            return False

        for new_logical, apply_props, desc in plans:
            try:
                # method=1 (temporary) keeps monitors.xml at safe 120Hz for cold-boot
                # stability (avoiding SM8650 cold-boot EINVAL on 170Hz), while promoting
                # DP-1 to max Hz (170Hz) once the desktop session is settled.
                self.bus.call_sync(
                    DISP_DEST,
                    DISP_PATH,
                    DISP_IFACE,
                    "ApplyMonitorsConfig",
                    GLib.Variant(APPLY_SIGNATURE, (info["serial"], 1, new_logical, apply_props)),
                    None,
                    Gio.DBusCallFlags.NONE,
                    3000,
                    None,
                )
                log.info("Applied display config: %s", desc)
                return False
            except GLib.Error as exc:
                log.warning("ApplyMonitorsConfig (%s) failed: %s", desc, exc.message)
                for _x, _y, _s, _t, _p, outputs in new_logical:
                    for conn, mode_id, _settings in outputs:
                        if conn != INTERNAL_CONNECTOR:
                            self.failed_modes.add((conn, mode_id))
                # Refresh serial before trying next fallback mode
                try:
                    state = self.bus.call_sync(
                        DISP_DEST, DISP_PATH, DISP_IFACE, "GetCurrentState",
                        None, None, Gio.DBusCallFlags.NONE, 3000, None,
                    ).unpack()
                    info["serial"] = state[0]
                except GLib.Error:
                    break

        return False

    def _schedule(self, *_args) -> None:
        if self.pending_id is not None:
            GLib.source_remove(self.pending_id)
        delay = max(DEBOUNCE_MS, int(1000 * (max(self.resume_at, self.settle_until) - time.monotonic())))
        self.pending_id = GLib.timeout_add(delay, self.evaluate)

    def stop(self, *_args) -> bool:
        self._cancel_single_defer()
        if self.pending_id is not None:
            GLib.source_remove(self.pending_id)
            self.pending_id = None
        if self.sub_id is not None:
            self.bus.signal_unsubscribe(self.sub_id)
            self.sub_id = None
        self.loop.quit()
        return False

    def run(self) -> None:
        try:
            import pyudev
            with open("/sys/class/drm/card0-DP-1/connector_id") as f:
                self.dp_id = f.read().strip()
            self.monitor = pyudev.Monitor.from_netlink(pyudev.Context(), source="kernel")
            self.monitor.filter_by("drm")
            self.monitor.start()
            GLib.io_add_watch(self.monitor.fileno(), GLib.PRIORITY_DEFAULT, GLib.IO_IN, self._drm_event)
            log.info("Watching DRM kernel events for DP-1, id=%s", self.dp_id)
        except (ImportError, OSError) as exc:
            log.warning("Using desktop events only: %s", exc)
        self.sub_id = self.bus.signal_subscribe(
            DISP_DEST,
            DISP_IFACE,
            "MonitorsChanged",
            DISP_PATH,
            None,
            Gio.DBusSignalFlags.NONE,
            self._schedule,
        )
        if GLibUnix is not None:
            GLibUnix.signal_add(GLib.PRIORITY_DEFAULT, signal.SIGTERM, self.stop)
            GLibUnix.signal_add(GLib.PRIORITY_DEFAULT, signal.SIGINT, self.stop)
        else:
            GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, signal.SIGTERM, self.stop)
            GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, signal.SIGINT, self.stop)

        self.pending_id = GLib.timeout_add(500, self.evaluate)
        log.info(
            "External display guard listening (%s max %.1fHz when dual, auto=%s, dock=%dHz, direct=%dHz, single=120Hz)",
            INTERNAL_CONNECTOR,
            MAX_DUAL_RATE_HZ,
            AUTO_PROFILE,
            120 if HBR3_PROFILE else 60,
            170 if (AUTO_PROFILE or not HBR3_PROFILE) else 120,
        )
        self.loop.run()


if __name__ == "__main__":
    try:
        ExternalDisplayGuard().run()
    except Exception as exc:
        log.exception("Fatal error: %s", exc)
        sys.exit(1)
