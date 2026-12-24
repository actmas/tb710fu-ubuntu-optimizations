#!/usr/bin/env bash
# TB710FU (Lenovo Xiaoxin Pad Pro GT, 6-core SM8650 soc_id=696)
# Core System Tuning:
#   0. Pre-flight hardware & kernel read-only diagnostic confirmation
#   1. Tune power-policy.py for 6-core (1x A520 + 4x A720 + 1x X4):
#      - Restore EEVDF base_slice_ns 500000 -> 2100000 (kernel default)
#      - Relax AC performance rate_limit_us 500 -> 1500, gpu_poll 10 -> 25, ufs_min -> 100MHz, cpuidle -> teo
#      - Merge PCI/I2C runtime PM & idle_refresh_policy into event-driven power-policy.py
#      - Disable redundant udev power_supply change fork loop
#   2. Sync /etc/environment.d/80-tb710fu-gpu.conf (optional if GPU module present)
#   3. Disable ineffective irqbalance.service on SM8650 GICv3
#   4. Harden earlyoom with critical daemon --avoid whitelist
#   5. Smooth UFS dirty writeback & reclaim in /etc/sysctl.d/65-tb710fu-zram-tuning.conf
#
# Safety red lines strictly preserved:
#   - NEVER touches 3d00000.gpu / 3d6a000.gmu runtime PM (must remain 'on')
#   - NEVER attempts to online fused-off CPU1 / CPU5
#   - NEVER touches a600000.usb / kernel cmdline / apt-mark hold packages
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Please run with sudo: sudo bash $0" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
BACKUP_ROOT="/var/backups/tb710fu-opt-20261224-stage2"
mkdir -p "$BACKUP_ROOT"

backup_once() {
  local src="$1"
  local rel="${src#/}"
  local dst="${BACKUP_ROOT}/${rel}"
  if [[ -e "$src" && ! -e "$dst" ]]; then
    mkdir -p "$(dirname "$dst")"
    cp -a "$src" "$dst"
  fi
}

echo "======================================================================"
echo "[0/5] Hardware & kernel read-only preflight check"
echo "======================================================================"
echo "Machine : $(cat /sys/devices/soc0/machine 2>/dev/null || echo unknown)"
echo "SoC ID  : $(cat /sys/devices/soc0/soc_id 2>/dev/null || echo unknown) (rev $(cat /sys/devices/soc0/revision 2>/dev/null || echo ?))"
echo "Online  : $(cat /sys/devices/system/cpu/online) | Offline: $(cat /sys/devices/system/cpu/offline)"

echo ""
echo "======================================================================"
echo "[1/5] Tuning power-policy.py (6-core SM8650, eliminating 0.5ms IRQ/IPI storm)"
echo "======================================================================"
POLICY_SCRIPT="/usr/local/libexec/tb710fu-droidloom-power/power-policy.py"
install -d -m 0755 "$(dirname "$POLICY_SCRIPT")"
backup_once "$POLICY_SCRIPT"
backup_once "/etc/udev/rules.d/90-tb710fu-power-save.rules"

cat <<'PYEOF' > "${POLICY_SCRIPT}.new"
#!/usr/bin/python3 -I
"""TB710FU (6-core SM8650 soc_id=696) low-level 3-mode power scheduler.

Uses org.freedesktop.UPower.PowerProfiles (tuned-ppd) + UPower OnBattery D-Bus
events (zero polling, no udev power_supply change fork storms).

Safety red lines:
  - NEVER modifies 3d00000.gpu or 3d6a000.gmu runtime PM (must stay 'on').
  - NEVER modifies a600000.usb runtime PM or autosuspend_delay_ms.
  - NEVER touches fused-off CPU1 / CPU5 hotplug state.
"""
from pathlib import Path
import json
import subprocess
import sys

from gi.repository import Gio, GLib

CPU = Path("/sys/devices/system/cpu/cpufreq")
GPU = Path("/sys/class/devfreq/3d00000.gpu")
UFS = Path("/sys/class/devfreq/1d84000.ufshc")
CPUIDLE_GOV = Path("/sys/devices/system/cpu/cpuidle/current_governor")
DIRTY_WB = Path("/proc/sys/vm/dirty_writeback_centisecs")
SLICE = Path("/sys/kernel/debug/sched/base_slice_ns")
IDLE_REFRESH_POLICY = Path("/sys/module/msm/parameters/idle_refresh_policy")
BACKUP = Path("/run/tb710fu-profile-tuning/original.json")

PPD_IFACE = "org.freedesktop.UPower.PowerProfiles"
PPD_PATH = "/org/freedesktop/UPower/PowerProfiles"
UPOWER_IFACE = "org.freedesktop.UPower"
UPOWER_PATH = "/org/freedesktop/UPower"

# Profile hardware matrix for TB710FU (6-core SM8650: 1xA520 + 4xA720 + 1xX4):
# - cpu_max: caps in (policy0[A520], policy2[A720], policy6[A720], policy7[X4]) kHz
# - rate_us: schedutil/rate_limit_us (1500us avoids apps_rsc 3k+ IRQ/s storm on single A520 CPU0)
# - gpu_max: 3d00000.gpu max_freq (Hz)
# - gpu_poll: 3d00000.gpu polling_interval (ms)
# - ufs_min / ufs_max / ufs_poll: 1d84000.ufshc devfreq (Hz / ms)
# - cpuidle: teo (better mobile ARM64 idle state prediction)
# - dirty_wb: vm.dirty_writeback_centisecs
# - slice_ns: EEVDF base_slice_ns (2100000ns = kernel default, avoids 0.5ms preemption/IPI storm)
# - wifi_ps: "off" (low latency) or "on" (battery saving) or "auto"
PROFILES = {
    "performance": {
        "cpu_max": (2265600, 2956800, 2956800, 3052800),
        "rate_us": 1500,
        "gpu_max": 903000000,
        "gpu_poll": 25,
        "ufs_min": 100000000,
        "ufs_max": 403000000,
        "ufs_poll": 40,
        "cpuidle": "teo",
        "dirty_wb": 500,
        "slice_ns": 2100000,
        "wifi_ps": "off",
    },
    "balanced": {
        "cpu_max": (1804800, 2438400, 2438400, 2380800),
        "rate_us": 2000,
        "gpu_max": 629000000,
        "gpu_poll": 30,
        "ufs_min": 100000000,
        "ufs_max": 403000000,
        "ufs_poll": 60,
        "cpuidle": "teo",
        "dirty_wb": 1500,
        "slice_ns": 2100000,
        "wifi_ps": "auto",  # off on AC, on on Battery
    },
    "power-saver": {
        "cpu_max": (1344000, 1708800, 1708800, 1593600),
        "rate_us": 4000,
        "gpu_max": 422000000,
        "gpu_poll": 50,
        "ufs_min": 100000000,
        "ufs_max": 201500000,
        "ufs_poll": 100,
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


def build_sysfs_targets(profile):
    cfg = PROFILES[profile]
    result = {}

    # 1. CPU frequency caps & schedutil responsiveness
    policies = {}
    for policy in CPU.glob("policy*"):
        cpus = tuple(int(cpu) for cpu in (policy / "related_cpus").read_text().split())
        policies[cpus] = policy
    layouts = (
        ((0, 1), (2, 3, 4), (5, 6), (7,)),
        ((0, 1, 2), (3, 4), (5, 6), (7,)),
    )
    layout = next((c for c in layouts if set(c) == policies.keys()), None)
    if layout is not None:
        for cpus, cap in zip(layout, cfg["cpu_max"]):
            policy = policies[cpus]
            freqs = [int(v) for v in (policy / "scaling_available_frequencies").read_text().split()]
            result[policy / "scaling_max_freq"] = str(pick_freq(freqs, cap, "le"))
            node = policy / "schedutil/rate_limit_us"
            if node.exists():
                result[node] = str(cfg["rate_us"])

    # 2. GPU devfreq (Adreno 750) - NEVER touch power/control!
    if GPU.exists():
        gpu_freqs = [int(v) for v in (GPU / "available_frequencies").read_text().split()]
        result[GPU / "max_freq"] = str(pick_freq(gpu_freqs, cfg["gpu_max"], "le"))
        if (GPU / "polling_interval").exists():
            result[GPU / "polling_interval"] = str(cfg["gpu_poll"])

    # 3. UFS 4.0 storage devfreq
    if UFS.exists():
        ufs_freqs = [int(v) for v in (UFS / "available_frequencies").read_text().split()]
        target_min = pick_freq(ufs_freqs, cfg["ufs_min"], "ge")
        target_max = pick_freq(ufs_freqs, cfg["ufs_max"], "le")
        if target_min > target_max:
            target_min = target_max
        cur_max = int((UFS / "max_freq").read_text())
        if target_min > cur_max:
            result[UFS / "max_freq"] = str(target_max)
            result[UFS / "min_freq"] = str(target_min)
        else:
            result[UFS / "min_freq"] = str(target_min)
            result[UFS / "max_freq"] = str(target_max)
        if (UFS / "polling_interval").exists():
            result[UFS / "polling_interval"] = str(cfg["ufs_poll"])

    # 4. CPUIdle governor (teo preferred on ARM64 mobile SoC)
    if CPUIDLE_GOV.exists():
        avail_govs = (CPUIDLE_GOV.parent / "available_governors").read_text().split()
        if cfg["cpuidle"] in avail_govs:
            result[CPUIDLE_GOV] = cfg["cpuidle"]

    # 5. VM dirty writeback interval
    if DIRTY_WB.exists():
        result[DIRTY_WB] = str(cfg["dirty_wb"])

    # 6. Kernel EEVDF base slice
    if SLICE.exists():
        result[SLICE] = str(cfg["slice_ns"])

    return result


def apply_battery_bus_pm(on_battery):
    """Strictly PCI/I2C only; NEVER touches GPU/GMU/USB."""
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


def set_wifi_powersave(mode, on_battery):
    state = ("on" if on_battery else "off") if mode == "auto" else mode
    subprocess.run(
        ["/usr/sbin/iw", "dev", "wlp1s0", "set", "power_save", state],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        check=False,
        timeout=3,
    )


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

    def get_on_battery():
        prop = upower_proxy.get_cached_property("OnBattery")
        return bool(prop.unpack()) if prop is not None else False

    def apply_current_profile(*unused):
        active = ppd_proxy.get_cached_property("ActiveProfile")
        profile = active.unpack() if active is not None else "balanced"
        if profile not in PROFILES:
            profile = "balanced"
        values = build_sysfs_targets(profile)
        if not BACKUP.exists():
            BACKUP.parent.mkdir(parents=True, exist_ok=True)
            original = {str(p): p.read_text().strip() for p in values if p.exists()}
            tmp = BACKUP.with_suffix(".tmp")
            tmp.write_text(json.dumps(original))
            tmp.replace(BACKUP)
        write_values(values)
        on_bat = get_on_battery()
        set_wifi_powersave(PROFILES[profile]["wifi_ps"], on_bat)
        apply_battery_bus_pm(on_bat)
        print(f"Applied profile={profile} (on_battery={on_bat})", flush=True)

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

    ppd_proxy.connect("g-properties-changed", apply_current_profile)
    ppd_proxy.connect("notify::g-name-owner", lambda *_: sync_power_source(force=True))
    upower_proxy.connect("g-properties-changed", on_upower_changed)

    sync_power_source(force=True)
    GLib.MainLoop().run()


if __name__ == "__main__":
    main()
PYEOF

python3 -m py_compile "${POLICY_SCRIPT}.new"
install -m 0755 "${POLICY_SCRIPT}.new" "$POLICY_SCRIPT"
rm -f "${POLICY_SCRIPT}.new"

if [[ -f /etc/udev/rules.d/90-tb710fu-power-save.rules ]]; then
  mv -f /etc/udev/rules.d/90-tb710fu-power-save.rules /etc/udev/rules.d/90-tb710fu-power-save.rules.disabled-opt20261224
  udevadm control --reload-rules
fi
systemctl disable tb-power-profile.service 2>/dev/null || true
if systemctl list-unit-files tb710fu-profile-tuning.service --no-legend 2>/dev/null | grep -q tb710fu-profile-tuning; then
  systemctl restart tb710fu-profile-tuning.service
  sleep 1
  systemctl is-active --quiet tb710fu-profile-tuning.service
  echo "OK: tb710fu-profile-tuning.service restarted."
fi

echo ""
echo "======================================================================"
echo "[2/5] Syncing /etc/environment.d/80-tb710fu-gpu.conf"
echo "======================================================================"
backup_once "/etc/environment.d/80-tb710fu-gpu.conf"
if [[ -f "${REPO_ROOT}/01-gpu-and-video/sync-system-env.sh" ]]; then
  bash "${REPO_ROOT}/01-gpu-and-video/sync-system-env.sh"
fi

echo ""
echo "======================================================================"
echo "[3/5] Disabling ineffective irqbalance.service on SM8650 GICv3"
echo "======================================================================"
systemctl disable --now irqbalance.service 2>/dev/null || true

echo ""
echo "======================================================================"
echo "[4/5] Hardening earlyoom with critical daemon --avoid whitelist"
echo "======================================================================"
if command -v earlyoom >/dev/null 2>&1 || systemctl list-unit-files earlyoom.service --no-legend 2>/dev/null | grep -q earlyoom; then
  backup_once "/etc/default/earlyoom"
  cat <<'EOF' > /etc/default/earlyoom
# TB710FU 10GB RAM + 6GB ZRAM earlyoom protection
# Trigger when available RAM <= 5% AND free swap <= 10%; report hourly.
EARLYOOM_ARGS="-m 5 -s 10 -r 3600 --avoid '(^|/)(systemd|init|gnome-shell|Xwayland|pipewire|wireplumber|dbus-broker|sshd|tb-powerd|tuned|tuned-ppd)$' --prefer '(^|/)(chrome|chromium|electron|language_server)'"
EOF
  systemctl enable --now earlyoom.service
  systemctl restart earlyoom.service
  sleep 1
  systemctl is-active --quiet earlyoom.service
  echo "OK: earlyoom.service active with hardened whitelist."
else
  echo "INFO: earlyoom not installed; run apply-boot-and-memory.sh first or 'apt install earlyoom'."
fi

echo ""
echo "======================================================================"
echo "[5/5] Smoothing VM dirty writeback & reclaim (/etc/sysctl.d/65-tb710fu-zram-tuning.conf)"
echo "======================================================================"
backup_once "/etc/sysctl.d/65-tb710fu-zram-tuning.conf"
cat <<'EOF' > /etc/sysctl.d/65-tb710fu-zram-tuning.conf
# TB710FU 10GB RAM + ZRAM + UFS 4.0 optimization
vm.page-cluster = 0
vm.swappiness = 100
vm.vfs_cache_pressure = 50
vm.dirty_bytes = 268435456
vm.dirty_background_bytes = 67108864
vm.watermark_boost_factor = 0
fs.inotify.max_user_watches = 524288
fs.inotify.max_user_instances = 1024
EOF
sysctl -p /etc/sysctl.d/65-tb710fu-zram-tuning.conf

echo ""
echo "======================================================================"
echo "Core tuning applied — Live Hardware Red-Line Verification"
echo "======================================================================"
echo "GPU/GMU PM (MUST stay on/on): gpu=$(cat /sys/bus/platform/devices/3d00000.gpu/power/control 2>/dev/null || echo N/A) gmu=$(cat /sys/bus/platform/devices/3d6a000.gmu/power/control 2>/dev/null || echo N/A)"
echo "CPU online/offline: $(cat /sys/devices/system/cpu/online) / $(cat /sys/devices/system/cpu/offline)"
echo "EEVDF base_slice_ns: $(cat /sys/kernel/debug/sched/base_slice_ns 2>/dev/null || echo N/A)"
echo "CPUIDLE gov: $(cat /sys/devices/system/cpu/cpuidle/current_governor 2>/dev/null || echo N/A)"
echo "Backup dir: $BACKUP_ROOT (rollback: sudo bash ${SCRIPT_DIR}/rollback-core-tuning.sh)"
