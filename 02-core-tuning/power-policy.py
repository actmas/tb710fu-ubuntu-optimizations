#!/usr/bin/python3 -I
"""TB710FU (6-core SM8650 soc_id=696) low-level 3-mode power scheduler (Stage 13).

Uses org.freedesktop.UPower.PowerProfiles (tuned-ppd) + UPower OnBattery +
logind PrepareForSleep(false) + NetworkManager StateChanged D-Bus events (zero polling).

Stage 13 upgrades:
  - Fixes SM8650 6-core single-CPU domain schedutil max-frequency lock on policy0
    (cpu0 A520, cpu1 fused-off) and policy6 (cpu6 A720, cpu5 fused-off) — where
    sugov_update_single_freq() pinned cpu0 at 2.27 GHz (98.3%) and cpu6 at 2.96 GHz
    (86.7%, triggering 11k+ LMh dcvsh-irq-6 thermal throttles) even at 12-25% load.
  - Uses tuned per-policy `ondemand` for all single-CPU policies (policy0/6/7) so
    idle drops cleanly to 365/499/480 MHz while preserving 100% instant burst to
    2.27 / 2.96 / 3.05 (balanced) & 3.30 GHz Turbo (AC performance), keeping 3-core
    shared policy2 (cpu2/3/4) on `schedutil`.
  - Fixes policy7/boost teardown when leaving AC `performance` -> battery `balanced`
    (lowers scaling_max_freq before clearing policy7/boost and global cpufreq/boost).
  - Uses GLibUnix.signal_add (fallback GLib.unix_signal_add) for clean SIGTERM/SIGINT.
  - Preserves all Stage 5/6/9 wins & X4 3.30 GHz Turbo Boost on AC performance.

Safety red lines:
  - NEVER modifies 3d00000.gpu or 3d6a000.gmu runtime PM (must stay 'on').
  - NEVER modifies a600000.usb runtime PM or autosuspend_delay_ms.
  - NEVER touches fused-off CPU1 / CPU5 hotplug state.
"""
import json
from pathlib import Path
import signal
import subprocess
import sys

from gi.repository import Gio, GLib

try:
    import gi
    gi.require_version("GLibUnix", "2.0")
    from gi.repository import GLibUnix
except (ValueError, ImportError):
    GLibUnix = None

CPU = Path("/sys/devices/system/cpu/cpufreq")
GPU = Path("/sys/class/devfreq/3d00000.gpu")
UFS = Path("/sys/class/devfreq/1d84000.ufshc")
UFS_DEV = Path("/sys/bus/platform/devices/1d84000.ufshc")
UFS_BLOCK_QUEUE = Path("/sys/block/sda/queue")
CPUIDLE_GOV = Path("/sys/devices/system/cpu/cpuidle/current_governor")
DIRTY_WB = Path("/proc/sys/vm/dirty_writeback_centisecs")
RT_UCLAMP = Path("/proc/sys/kernel/sched_util_clamp_min_rt_default")
SLICE = Path("/sys/kernel/debug/sched/base_slice_ns")
IDLE_REFRESH_POLICY = Path("/sys/module/msm/parameters/idle_refresh_policy")
BACKUP = Path("/run/tb710fu-profile-tuning/original.json")

PPD_IFACE = "org.freedesktop.UPower.PowerProfiles"
PPD_PATH = "/org/freedesktop/UPower/PowerProfiles"
UPOWER_IFACE = "org.freedesktop.UPower"
UPOWER_PATH = "/org/freedesktop/UPower"
LOGIN1_IFACE = "org.freedesktop.login1.Manager"
LOGIN1_PATH = "/org/freedesktop/login1"
NM_IFACE = "org.freedesktop.NetworkManager"
NM_PATH = "/org/freedesktop/NetworkManager"
NM_STATE_CONNECTED_LOCAL = 50

PROFILES = {
    "performance": {
        "cpu_max": (2265600, 2956800, 2956800, 3302400),
        "cpu7_boost": 1,
        "single_cpu_gov": "ondemand",
        "shared_cpu_gov": "schedutil",
        "od_up": 55,
        "od_rate_us": 10000,
        "od_io_busy": 1,
        "od_down_factor": 1,
        "rate_us": 1500,
        "gpu_max": 903000000,
        "gpu_poll": 25,
        "ufs_min": 100000000,
        "ufs_max": 403000000,
        "ufs_poll": 40,
        "ufs_auto_hibern8": 50000,
        "ufs_clkgate_delay_ms": 50,
        "rt_uclamp_min": 0,
        "cpuidle": "teo",
        "dirty_wb": 500,
        "slice_ns": 2100000,
        "wifi_ps": "off",
    },
    "balanced": {
        "cpu_max": (2265600, 2956800, 2956800, 3052800),
        "cpu7_boost": 0,
        "single_cpu_gov": "ondemand",
        "shared_cpu_gov": "schedutil",
        "od_up": 65,
        "od_rate_us": 10000,
        "od_io_busy": 1,
        "od_down_factor": 1,
        "rate_us": 2500,
        "gpu_max": 903000000,
        "gpu_poll": 40,
        "ufs_min": 100000000,
        "ufs_max": 403000000,
        "ufs_poll": 60,
        "ufs_auto_hibern8": 10000,
        "ufs_clkgate_delay_ms": 15,
        "rt_uclamp_min": 0,
        "cpuidle": "teo",
        "dirty_wb": 1500,
        "slice_ns": 2100000,
        "wifi_ps": "auto",  # off on AC, on on Battery
    },
    "power-saver": {
        "cpu_max": (1459200, 1824000, 1824000, 1708800),
        "cpu7_boost": 0,
        "single_cpu_gov": "ondemand",
        "shared_cpu_gov": "schedutil",
        "od_up": 75,
        "od_rate_us": 20000,
        "od_io_busy": 0,
        "od_down_factor": 1,
        "rate_us": 4000,
        "gpu_max": 422000000,
        "gpu_poll": 50,
        "ufs_min": 100000000,
        "ufs_max": 201500000,
        "ufs_poll": 100,
        "ufs_auto_hibern8": 5000,
        "ufs_clkgate_delay_ms": 10,
        "rt_uclamp_min": 0,
        "cpuidle": "teo",
        "dirty_wb": 3000,
        "slice_ns": 2500000,
        "wifi_ps": "on",
    },
}


def pick_freq(available, target, mode="le"):
    if mode == "le":
        candidates = [v for v in available if v <= target]
        return max(candidates) if candidates else min(available)
    candidates = [v for v in available if v >= target]
    return min(candidates) if candidates else max(available)


def _policy_is_single_online(policy: Path, related_cpus: tuple) -> bool:
    """Return True if the cpufreq policy currently has only 1 online CPU."""
    aff = policy / "affected_cpus"
    if aff.exists():
        try:
            return len(aff.read_text().split()) <= 1
        except OSError:
            pass
    # Fallback for offline tests without affected_cpus: SM8650 fused domains (0,1), (5,6), (7,)
    return related_cpus in ((0, 1), (5, 6), (7,))


def _governor_supported(policy: Path, governor: str) -> bool:
    avail = policy / "scaling_available_governors"
    if not avail.exists():
        return True
    try:
        return governor in avail.read_text().split()
    except OSError:
        return True


def build_sysfs_targets(
    profile,
    cpu_root=CPU,
    gpu_root=GPU,
    ufs_root=UFS,
    ufs_dev_root=UFS_DEV,
    cpuidle_gov=CPUIDLE_GOV,
    dirty_wb=DIRTY_WB,
    rt_uclamp=RT_UCLAMP,
    slice_path=SLICE,
):
    cfg = PROFILES[profile]
    result = {}

    policies = {}
    if cpu_root.is_dir():
        for policy in sorted(cpu_root.glob("policy*")):
            cpus = tuple(int(cpu) for cpu in (policy / "related_cpus").read_text().split())
            policies[cpus] = policy
    layouts = (
        ((0, 1), (2, 3, 4), (5, 6), (7,)),
        ((0, 1, 2), (3, 4), (5, 6), (7,)),
    )
    layout = next((c for c in layouts if set(c) == policies.keys()), None)
    if layout is not None:
        global_boost_node = cpu_root / "boost"
        for cpus, cap in zip(layout, cfg["cpu_max"]):
            policy = policies[cpus]
            freqs = [int(v) for v in (policy / "scaling_available_frequencies").read_text().split()]
            boost_node = policy / "boost"
            boost_freqs_node = policy / "scaling_boost_frequencies"

            if cpus == (7,):
                want_boost = int(cfg.get("cpu7_boost", 0))
                if want_boost:
                    if global_boost_node.exists():
                        result[global_boost_node] = "1"
                    if boost_node.exists():
                        result[boost_node] = "1"
                    if boost_freqs_node.exists():
                        freqs.extend(int(v) for v in boost_freqs_node.read_text().split())
                    result[policy / "scaling_max_freq"] = str(pick_freq(freqs, cap, "le"))
                else:
                    # Lower max freq BEFORE disabling boost so kernel never rejects max > non-boost ceiling
                    result[policy / "scaling_max_freq"] = str(pick_freq(freqs, cap, "le"))
                    if boost_node.exists():
                        result[boost_node] = "0"
                    if global_boost_node.exists():
                        result[global_boost_node] = "0"
            else:
                result[policy / "scaling_max_freq"] = str(pick_freq(freqs, cap, "le"))

            is_single = _policy_is_single_online(policy, cpus)
            want_gov = cfg.get("single_cpu_gov", "ondemand") if is_single else cfg.get("shared_cpu_gov", "schedutil")
            gov_node = policy / "scaling_governor"
            if gov_node.exists() and _governor_supported(policy, want_gov):
                result[gov_node] = want_gov

    if gpu_root.exists():
        gpu_freqs = [int(v) for v in (gpu_root / "available_frequencies").read_text().split()]
        result[gpu_root / "max_freq"] = str(pick_freq(gpu_freqs, cfg["gpu_max"], "le"))
        if (gpu_root / "polling_interval").exists():
            result[gpu_root / "polling_interval"] = str(cfg["gpu_poll"])

    if ufs_root.exists():
        ufs_freqs = [int(v) for v in (ufs_root / "available_frequencies").read_text().split()]
        target_min = pick_freq(ufs_freqs, cfg["ufs_min"], "ge")
        target_max = pick_freq(ufs_freqs, cfg["ufs_max"], "le")
        if target_min > target_max:
            target_min = target_max
        cur_max = int((ufs_root / "max_freq").read_text())
        if target_min > cur_max:
            result[ufs_root / "max_freq"] = str(target_max)
            result[ufs_root / "min_freq"] = str(target_min)
        else:
            result[ufs_root / "min_freq"] = str(target_min)
            result[ufs_root / "max_freq"] = str(target_max)
        if (ufs_root / "polling_interval").exists():
            result[ufs_root / "polling_interval"] = str(cfg["ufs_poll"])

    if (ufs_dev_root / "auto_hibern8").exists():
        result[ufs_dev_root / "auto_hibern8"] = str(cfg["ufs_auto_hibern8"])
    if (ufs_dev_root / "clkgate_delay_ms").exists():
        result[ufs_dev_root / "clkgate_delay_ms"] = str(cfg["ufs_clkgate_delay_ms"])

    if cpuidle_gov.exists():
        avail_govs = (cpuidle_gov.parent / "available_governors").read_text().split()
        if cfg["cpuidle"] in avail_govs:
            result[cpuidle_gov] = cfg["cpuidle"]

    if rt_uclamp.exists():
        result[rt_uclamp] = str(cfg["rt_uclamp_min"])

    if dirty_wb.exists():
        result[dirty_wb] = str(cfg["dirty_wb"])

    if slice_path.exists():
        result[slice_path] = str(cfg["slice_ns"])

    return result


def build_governor_tunables(profile, cpu_root=CPU):
    """Build per-policy governor tunables after scaling_governor directories materialize."""
    cfg = PROFILES[profile]
    tunables = {}
    if not cpu_root.is_dir():
        return tunables

    global_od = cpu_root / "ondemand"
    global_od_written = False
    for policy in sorted(cpu_root.glob("policy*")):
        gov_node = policy / "scaling_governor"
        if not gov_node.exists():
            continue
        try:
            gov = gov_node.read_text().strip()
        except OSError:
            continue
        if gov == "ondemand":
            od_dir = policy / "ondemand"
            if od_dir.is_dir():
                target_dir = od_dir
            elif global_od.is_dir() and not global_od_written:
                target_dir = global_od
                global_od_written = True
            else:
                continue
            for name, key, default in (
                ("sampling_rate", "od_rate_us", 10000),
                ("up_threshold", "od_up", 65),
                ("io_is_busy", "od_io_busy", 1),
                ("sampling_down_factor", "od_down_factor", 1),
            ):
                node = target_dir / name
                if node.exists():
                    tunables[node] = str(cfg.get(key, default))
        elif gov == "schedutil":
            node = policy / "schedutil/rate_limit_us"
            if node.exists():
                tunables[node] = str(cfg["rate_us"])
    return tunables


def apply_ufs_block_queue_tuning(queue_dir=UFS_BLOCK_QUEUE):
    """Ensure UFS 4.0 root disk uses none scheduler + 256 KB read-ahead across reboots."""
    changed = {}
    if not queue_dir.is_dir():
        return changed
    rot = queue_dir / "rotational"
    if rot.exists():
        try:
            if rot.read_text().strip() != "0":
                return changed
        except OSError:
            return changed

    sched = queue_dir / "scheduler"
    if sched.exists():
        try:
            raw = sched.read_text().strip()
            if "[none]" not in raw and "none" in raw.split():
                sched.write_text("none")
                changed["scheduler"] = "none"
        except OSError:
            pass

    for name, target in (("read_ahead_kb", "256"), ("add_random", "0")):
        p = queue_dir / name
        if p.exists():
            try:
                if p.read_text().strip() != target:
                    p.write_text(target)
                    changed[name] = target
            except OSError:
                pass
    return changed


def apply_battery_bus_pm(on_battery):
    """Consolidated from legacy tb-power-profile.sh (strictly PCI/I2C only, never GPU/GMU/USB)."""
    if not on_battery:
        return
    for pattern in ("/sys/bus/pci/devices/*/power/control", "/sys/bus/i2c/devices/*/power/control"):
        for ctrl in Path("/").glob(pattern.lstrip("/")):
            try:
                if ctrl.read_text().strip() != "auto":
                    ctrl.write_text("auto")
            except OSError:
                pass
    if IDLE_REFRESH_POLICY.exists():
        try:
            if IDLE_REFRESH_POLICY.read_text().strip() != "2":
                IDLE_REFRESH_POLICY.write_text("2")
        except OSError:
            pass


def set_wifi_powersave(mode, on_battery, run_fn=subprocess.run):
    state = ("on" if on_battery else "off") if mode == "auto" else mode
    run_fn(
        ["/usr/sbin/iw", "dev", "wlp1s0", "set", "power_save", state],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        check=False,
        timeout=3,
    )
    return state


def write_values(values):
    for path, target in values.items():
        try:
            previous = path.read_text().strip()
            if previous != str(target):
                path.write_text(str(target))
        except (OSError, ValueError) as exc:
            print(f"Warning: failed to set {path}={target}: {exc}", file=sys.stderr, flush=True)


def restore():
    if BACKUP.exists():
        try:
            values = json.loads(BACKUP.read_text())
            write_values({Path(p): v for p, v in values.items()})
        except (OSError, ValueError) as exc:
            print(f"Restore warning: {exc}", file=sys.stderr, flush=True)


def set_ppd_profile(bus, target_profile):
    try:
        bus.call_sync(
            PPD_IFACE,
            PPD_PATH,
            "org.freedesktop.DBus.Properties",
            "Set",
            GLib.Variant("(ssv)", (PPD_IFACE, "ActiveProfile", GLib.Variant("s", target_profile))),
            None,
            Gio.DBusCallFlags.NONE,
            3000,
            None,
        )
        return True
    except GLib.Error as exc:
        print(f"Could not set ActiveProfile={target_profile}: {exc}", file=sys.stderr, flush=True)
        return False


def main():
    if sys.argv[1:] == ["restore"]:
        restore()
        return
    if b"lenovo,tb710fu" not in Path("/proc/device-tree/compatible").read_bytes().split(b"\0"):
        raise SystemExit("Unsupported tablet")

    bus = Gio.bus_get_sync(Gio.BusType.SYSTEM, None)
    ppd_proxy = Gio.DBusProxy.new_sync(
        bus, Gio.DBusProxyFlags.NONE, None, PPD_IFACE, PPD_PATH, PPD_IFACE, None
    )
    upower_proxy = Gio.DBusProxy.new_sync(
        bus, Gio.DBusProxyFlags.NONE, None, UPOWER_IFACE, UPOWER_PATH, UPOWER_IFACE, None
    )

    last_on_battery = None
    resume_timer_id = None
    wifi_timer_id = None
    loop = GLib.MainLoop()

    def get_on_battery():
        prop = upower_proxy.get_cached_property("OnBattery")
        return bool(prop.unpack()) if prop is not None else False

    def get_active_profile():
        active = ppd_proxy.get_cached_property("ActiveProfile")
        profile = active.unpack() if active is not None else "balanced"
        return profile if profile in PROFILES else "balanced"

    def apply_wifi_only():
        nonlocal wifi_timer_id
        wifi_timer_id = None
        profile = get_active_profile()
        on_bat = get_on_battery()
        wifi_st = set_wifi_powersave(PROFILES[profile]["wifi_ps"], on_bat)
        print(f"Network connected -> enforced wifi_ps={wifi_st} (profile={profile}, on_battery={on_bat})", flush=True)
        return False

    def apply_current_profile(*unused):
        profile = get_active_profile()
        values = build_sysfs_targets(profile)
        if not BACKUP.exists():
            BACKUP.parent.mkdir(parents=True, exist_ok=True)
            original = {str(p): p.read_text().strip() for p in values if p.exists()}
            tmp = BACKUP.with_suffix(".tmp")
            tmp.write_text(json.dumps(original))
            tmp.replace(BACKUP)
        write_values(values)
        write_values(build_governor_tunables(profile))
        on_bat = get_on_battery()
        wifi_st = set_wifi_powersave(PROFILES[profile]["wifi_ps"], on_bat)
        apply_battery_bus_pm(on_bat)
        print(
            f"Applied profile={profile} (on_battery={on_bat}, wifi_ps={wifi_st}, single_gov={PROFILES[profile]['single_cpu_gov']}, rt_uclamp=0)",
            flush=True,
        )

    def sync_power_source(force=False):
        nonlocal last_on_battery
        on_bat = get_on_battery()
        if not force and on_bat == last_on_battery:
            return
        last_on_battery = on_bat
        desired = "balanced" if on_bat else "performance"
        active = ppd_proxy.get_cached_property("ActiveProfile")
        current = active.unpack() if active is not None else None
        if current != desired:
            print(f"Power source changed (on_battery={on_bat}) -> switching profile to {desired}", flush=True)
            if not set_ppd_profile(bus, desired):
                apply_current_profile()
        else:
            apply_current_profile()

    def on_upower_changed(proxy, changed_props, invalidated):
        if "OnBattery" in changed_props.unpack():
            sync_power_source(force=False)

    def on_resume_reapply():
        nonlocal resume_timer_id
        resume_timer_id = None
        print("Resume settle complete -> re-applying profile, Wi-Fi PS, and UFS hibern8", flush=True)
        sync_power_source(force=True)
        return False

    def on_prepare_for_sleep(_conn, _sender, _path, _iface, _signal, params):
        nonlocal resume_timer_id
        going_to_sleep = bool(params.unpack()[0])
        if resume_timer_id is not None:
            GLib.source_remove(resume_timer_id)
            resume_timer_id = None
        if not going_to_sleep:
            resume_timer_id = GLib.timeout_add_seconds(3, on_resume_reapply)

    def on_nm_state_changed(_conn, _sender, _path, _iface, _signal, params):
        nonlocal wifi_timer_id
        state = int(params.unpack()[0])
        if state >= NM_STATE_CONNECTED_LOCAL:
            if wifi_timer_id is not None:
                GLib.source_remove(wifi_timer_id)
            wifi_timer_id = GLib.timeout_add(1500, apply_wifi_only)

    def on_stop(*_):
        loop.quit()
        return False

    add_sig = GLibUnix.signal_add if GLibUnix is not None else GLib.unix_signal_add
    for signum in (signal.SIGTERM, signal.SIGINT):
        add_sig(GLib.PRIORITY_DEFAULT, signum, on_stop)

    ppd_proxy.connect("g-properties-changed", apply_current_profile)
    ppd_proxy.connect("notify::g-name-owner", lambda *_: sync_power_source(force=True))
    upower_proxy.connect("g-properties-changed", on_upower_changed)
    bus.signal_subscribe(
        "org.freedesktop.login1",
        LOGIN1_IFACE,
        "PrepareForSleep",
        LOGIN1_PATH,
        None,
        Gio.DBusSignalFlags.NONE,
        on_prepare_for_sleep,
    )
    bus.signal_subscribe(
        "org.freedesktop.NetworkManager",
        NM_IFACE,
        "StateChanged",
        NM_PATH,
        None,
        Gio.DBusSignalFlags.NONE,
        on_nm_state_changed,
    )

    ufs_tuned = apply_ufs_block_queue_tuning()
    if ufs_tuned:
        print(f"Enforced UFS block queue tuning: {ufs_tuned}", flush=True)
    sync_power_source(force=True)
    loop.run()


if __name__ == "__main__":
    main()
