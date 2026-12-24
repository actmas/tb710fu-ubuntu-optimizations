#!/usr/bin/env python3
"""Persistent suspend/resume test harness for TB710FU Power V2."""
import json
from pathlib import Path
import subprocess
import sys
import time
import uuid

LOG_DIR = Path(__file__).resolve().parent.parent / "logs" / "tests"


def read_sysfs(path: str) -> str:
    try:
        return Path(path).read_text().strip()
    except OSError:
        return "N/A"


def check_devices() -> dict:
    wifi = subprocess.run(
        ["nmcli", "-t", "-f", "DEVICE,STATE", "dev"],
        capture_output=True, text=True, check=False,
    ).stdout
    wlp1s0 = next((l.split(":")[1] for l in wifi.splitlines() if l.startswith("wlp1s0:")), "missing")
    return {
        "wifi_wlp1s0": wlp1s0,
        "gpu_control": read_sysfs("/sys/bus/platform/devices/3d00000.gpu/power/control"),
        "pogo_connect": read_sysfs("/sys/bus/platform/devices/pogo-keyboard/kb_connect_status"),
        "dp_status": read_sysfs("/sys/class/drm/card0-DP-1/status"),
        "dsi_status": read_sysfs("/sys/class/drm/card0-DSI-1/status"),
    }


def snapshot() -> dict:
    return {
        "wall_ts": time.time(),
        "iso": time.strftime("%Y-%m-%d %H:%M:%S"),
        "boottime": time.clock_gettime(time.CLOCK_BOOTTIME),
        "monotonic": time.clock_gettime(time.CLOCK_MONOTONIC),
        "suspend_success": read_sysfs("/sys/power/suspend_stats/success"),
        "suspend_fail": read_sysfs("/sys/power/suspend_stats/fail"),
        "battery_status": read_sysfs("/sys/class/power_supply/battery/status"),
        "battery_capacity": read_sysfs("/sys/class/power_supply/battery/capacity"),
        "charge_now": read_sysfs("/sys/class/power_supply/battery/charge_now"),
        "devices": check_devices(),
    }


def main():
    LOG_DIR.mkdir(parents=True, exist_ok=True)
    cmd = sys.argv[1] if len(sys.argv) > 1 else "snapshot"
    if cmd == "pre":
        tid = uuid.uuid4().hex[:8]
        out = LOG_DIR / f"test_{tid}.json"
        out.write_text(json.dumps({"id": tid, "trigger": sys.argv[2] if len(sys.argv) > 2 else "manual", "pre": snapshot()}, indent=2))
        print(f"PRE_RECORDED:{tid}:{out}")
    elif cmd == "post" and len(sys.argv) > 2:
        tid = sys.argv[2]
        out = LOG_DIR / f"test_{tid}.json"
        data = json.loads(out.read_text())
        post = snapshot()
        pre = data["pre"]
        boot_d = post["boottime"] - pre["boottime"]
        mono_d = post["monotonic"] - pre["monotonic"]
        sleep_sec = round(max(0.0, boot_d - mono_d), 2)
        succ_d = int(post["suspend_success"]) - int(pre["suspend_success"]) if post["suspend_success"].isdigit() and pre["suspend_success"].isdigit() else 0
        fail_d = int(post["suspend_fail"]) - int(pre["suspend_fail"]) if post["suspend_fail"].isdigit() and pre["suspend_fail"].isdigit() else 0
        status = "PASS" if (succ_d > 0 and fail_d == 0 and sleep_sec >= 2.0) else "FAIL"
        data.update({"post": post, "sleep_sec": sleep_sec, "suspend_success_delta": succ_d, "suspend_fail_delta": fail_d, "result": status})
        out.write_text(json.dumps(data, indent=2))
        print(f"POST_RECORDED:{tid}:result={status}:sleep={sleep_sec}s:succ+={succ_d}:fail+={fail_d}")
    elif cmd == "snapshot":
        print(json.dumps(snapshot(), indent=2))
    else:
        print("Usage: power_test_harness.py {snapshot|pre [trigger]|post <id>}")
        sys.exit(2)


if __name__ == "__main__":
    main()
