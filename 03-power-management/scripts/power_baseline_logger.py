#!/usr/bin/env python3
"""Accurate average power baseline logger for TB710FU Power V2."""
import json
from pathlib import Path
import sys
import time

LOG_DIR = Path(__file__).resolve().parent.parent / "logs" / "power"


def read_int(path: str):
    try:
        return int(Path(path).read_text().strip())
    except (OSError, ValueError):
        return None


def read_str(path: str, default: str = "N/A") -> str:
    try:
        return Path(path).read_text().strip()
    except OSError:
        return default


def sample() -> dict:
    return {
        "wall_ts": time.time(),
        "iso": time.strftime("%Y-%m-%d %H:%M:%S"),
        "boot_id": read_str("/proc/sys/kernel/random/boot_id"),
        "boottime": time.clock_gettime(time.CLOCK_BOOTTIME),
        "monotonic": time.clock_gettime(time.CLOCK_MONOTONIC),
        "capacity_pct": read_int("/sys/class/power_supply/battery/capacity"),
        "status": read_str("/sys/class/power_supply/battery/status"),
        "energy_now_uwh": read_int("/sys/class/power_supply/battery/energy_now"),
        "charge_now_uah": read_int("/sys/class/power_supply/battery/charge_now"),
        "charge_full_uah": read_int("/sys/class/power_supply/battery/charge_full"),
        "voltage_uv": read_int("/sys/class/power_supply/battery/voltage_now"),
        "suspend_success": read_int("/sys/power/suspend_stats/success") or 0,
        "suspend_fail": read_int("/sys/power/suspend_stats/fail") or 0,
        "pogo_connect": read_str("/sys/bus/platform/devices/pogo-keyboard/kb_connect_status"),
    }


def main():
    LOG_DIR.mkdir(parents=True, exist_ok=True)
    if len(sys.argv) < 3:
        print("Usage: power_baseline_logger.py {start|stop} <label>")
        sys.exit(2)
    action, label = sys.argv[1], sys.argv[2]
    out = LOG_DIR / f"baseline_{label}.json"
    if action == "start":
        out.write_text(json.dumps({"label": label, "start": sample()}, indent=2))
        print(f"STARTED:{label}:{out}")
    elif action == "stop":
        data = json.loads(out.read_text())
        s0, s1 = data["start"], sample()
        wall_h = max(1e-6, (s1["wall_ts"] - s0["wall_ts"]) / 3600.0)
        sleep_s = round(max(0.0, (s1["boottime"] - s0["boottime"]) - (s1["monotonic"] - s0["monotonic"])), 2)

        valid = True
        invalid_reasons = []
        if s0["boot_id"] != s1["boot_id"]:
            valid = False
            invalid_reasons.append("boot_id_changed")
        if s0["status"] != "Discharging" or s1["status"] != "Discharging":
            valid = False
            invalid_reasons.append("not_discharging")

        if s0["energy_now_uwh"] is not None and s1["energy_now_uwh"] is not None:
            d_wh = (s0["energy_now_uwh"] - s1["energy_now_uwh"]) / 1e6
            method = "energy_now"
        elif s0["charge_now_uah"] is not None and s1["charge_now_uah"] is not None and s0["voltage_uv"] and s1["voltage_uv"]:
            avg_v = ((s0["voltage_uv"] + s1["voltage_uv"]) / 2.0) / 1e6
            d_ah = (s0["charge_now_uah"] - s1["charge_now_uah"]) / 1e6
            d_wh = d_ah * avg_v
            method = "charge_delta_x_avg_voltage"
        else:
            d_wh = 0.0
            valid = False
            method = "unavailable"
            invalid_reasons.append("missing_energy_and_charge")

        avg_w = round(d_wh / wall_h, 4)
        pct_per_h = round(((s0["capacity_pct"] or 0) - (s1["capacity_pct"] or 0)) / wall_h, 2)
        data.update({
            "stop": s1,
            "valid": valid,
            "invalid_reasons": invalid_reasons,
            "method": method,
            "wall_sec": round(s1["wall_ts"] - s0["wall_ts"], 2),
            "sleep_sec": sleep_s,
            "energy_delta_wh": round(d_wh, 4),
            "avg_power_w": avg_w,
            "pct_per_hour": pct_per_h,
            "est_8h_pct": round(pct_per_h * 8, 2),
        })
        out.write_text(json.dumps(data, indent=2))
        print(json.dumps(data, indent=2))


if __name__ == "__main__":
    main()
