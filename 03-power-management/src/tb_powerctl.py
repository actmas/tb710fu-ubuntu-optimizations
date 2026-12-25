#!/usr/bin/env python3
"""tb-powerctl: Management & Standby Diagnostics CLI for TB710FU Power V2.5."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

STATE_FILE = Path("/run/tb-powerd/state.json")
KEEP_AWAKE_FILE = Path("/run/tb-powerd/keep-awake")
CYCLES_FILE = Path("/var/log/tb-power-v2-cycles.jsonl")
USB_POLICY_PATH = Path("/usr/local/lib/tb-usb-idle-safe/policy.py")
USB_POLICY_SHA256 = "543b5c0298474e267e284274e540cebcf784658d19205e7ab73c0cbc44043db0"


def _read(path: Path, default: str = "-") -> str:
    try:
        return path.read_text().strip()
    except OSError:
        return default


def cmd_status():
    if STATE_FILE.is_file():
        print("=== tb-powerd state ===")
        print(STATE_FILE.read_text().strip())
    else:
        print("tb-powerd state file not found (/run/tb-powerd/state.json); daemon may not be installed/running.")
    print(f"keep-awake: {'ON' if KEEP_AWAKE_FILE.exists() else 'OFF'}")


def cmd_suspend():
    subprocess.run(["systemctl", "suspend"], check=False)


def _keep_awake_path() -> Path:
    if os.geteuid() == 0:
        return KEEP_AWAKE_FILE
    runtime = os.environ.get("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}")
    return Path(runtime) / "tb-powerd-keep-awake"


def cmd_keep_awake(arg: str):
    p = _keep_awake_path()
    if arg == "on":
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text("1\n")
        print(f"keep-awake: ON ({p})")
    elif arg == "off":
        p.unlink(missing_ok=True)
        KEEP_AWAKE_FILE.unlink(missing_ok=True) if p == KEEP_AWAKE_FILE else None
        print("keep-awake: OFF")
    else:
        print("Usage: tb-powerctl keep-awake {on|off}")
        sys.exit(2)


def cmd_inhibitors():
    print("=== systemd-inhibit ===")
    subprocess.run(["systemd-inhibit", "--list", "--no-pager"], check=False)


def cmd_wakeup_sources():
    print("=== Non-zero wakeup sources ===")
    for d in sorted(Path("/sys/class/wakeup").glob("wakeup*")):
        try:
            ev = int((d / "event_count").read_text().strip())
            wc = int((d / "wakeup_count").read_text().strip())
            ac = int((d / "active_count").read_text().strip())
            if ev or wc or ac:
                name = (d / "name").read_text().strip()
                print(f"{d.name} ({name}): active={ac} event={ev} wakeup={wc}")
        except OSError:
            continue


def cmd_battery_stats():
    bat = Path("/sys/class/power_supply/battery")
    for k in ("status", "capacity", "voltage_now", "current_now", "power_now", "charge_full", "charge_now"):
        p = bat / k
        if p.exists():
            print(f"{k}: {p.read_text().strip()}")


def cmd_cycles(limit: int = 10):
    print(f"=== Recent Suspend Cycles ({CYCLES_FILE}) ===")
    if not CYCLES_FILE.is_file():
        print("(no cycles logged yet; logs are written on each s2idle cycle once V2.4 hook is installed)")
        return
    try:
        lines = [l for l in CYCLES_FILE.read_text().splitlines() if l.strip()]
    except OSError as exc:
        print(f"Cannot read {CYCLES_FILE}: {exc}")
        return
    for raw in lines[-limit:]:
        try:
            rec = json.loads(raw)
        except ValueError:
            continue
        pre = rec.get("pre", {})
        post = rec.get("post", {})
        m = rec.get("metrics", {})
        sleep_s = rec.get("sleep_sec", m.get("sleep_sec", 0))
        pwr = m.get("avg_power_w")
        pph = m.get("pct_per_hour")
        q = m.get("qcom_stats_delta", {})
        aosd = q.get("aosd", {})
        cxsd = q.get("cxsd", {})
        adsp = q.get("adsp", {})
        line = (
            f"{pre.get('iso','?')} -> {post.get('iso','?')} | "
            f"sleep={sleep_s}s | cap={pre.get('cap','?')}%->{post.get('cap','?')}% ({pre.get('status','?')})"
        )
        if pwr is not None:
            line += f" | avg={pwr*1000:.0f}mW ({pph}%/h)"
        extras = []
        if "pcm0p_state" in pre:
            extras.append(f"pcm0p={pre.get('pcm0p_state')}")
        if pre.get("aw882xx_total"):
            extras.append(f"aw_off={pre.get('aw882xx_stopped', 0)}/{pre.get('aw882xx_total')}")
        if pre.get("lpass_all_suspended") != "":
            extras.append(f"lpass_susp={pre.get('lpass_all_suspended')}")
        elif pre.get("lpass_collapse_mode"):
            extras.append(f"lpass={pre.get('lpass_collapse_mode')}")
        if pre.get("bt_soft_blocked") is not None:
            extras.append(f"bt_off={pre.get('bt_soft_blocked')}")
        if pre.get("mhi0_wakeup"):
            extras.append(f"mhi0={pre.get('mhi0_wakeup')}")
        if extras:
            line += " | " + " ".join(extras)
        if aosd or cxsd or adsp:
            line += (
                f" | AOSD:+{aosd.get('count_delta','-')}/{aosd.get('dur_sec','-')}s"
                f" CXSD:+{cxsd.get('count_delta','-')}/{cxsd.get('dur_sec','-')}s"
                f" ADSP:+{adsp.get('count_delta','-')}/{adsp.get('dur_sec','-')}s"
            )
        print(line)


def cmd_standby_audit():
    print("=== [1] Safety Red Lines ===")
    gpu_ctrl = _read(Path("/sys/bus/platform/devices/3d00000.gpu/power/control"))
    gmu_ctrl = _read(Path("/sys/bus/platform/devices/3d6a000.gmu/power/control"))
    usb_delay = _read(Path("/sys/bus/platform/devices/a600000.usb/power/autosuspend_delay_ms"))
    mem_sleep = _read(Path("/sys/power/mem_sleep"))
    ufs_spm = _read(Path("/sys/bus/platform/devices/1d84000.ufshc/spm_lvl"))
    ufs_dev = _read(Path("/sys/bus/platform/devices/1d84000.ufshc/spm_target_dev_state"))
    ufs_lnk = _read(Path("/sys/bus/platform/devices/1d84000.ufshc/spm_target_link_state"))
    pol_ok = "missing"
    if USB_POLICY_PATH.is_file():
        digest = hashlib.sha256(USB_POLICY_PATH.read_bytes()).hexdigest()
        pol_ok = "OK" if digest == USB_POLICY_SHA256 else f"MISMATCH({digest[:12]})"
    print(f"  GPU/GMU control: gpu={gpu_ctrl} gmu={gmu_ctrl} (expected: on/on)")
    print(f"  USB autosuspend_delay_ms: {usb_delay} (expected: 5000); policy.py SHA256: {pol_ok}")
    print(f"  mem_sleep: {mem_sleep}")
    print(f"  UFS spm_lvl: {ufs_spm} ({ufs_dev}/{ufs_lnk})")

    print("\n=== [2] AW882xx TDM Speakers & SoundWire / LPASS Audio Chain (Live) ===")
    pcm0p_raw = _read(Path("/proc/asound/card0/pcm0p/sub0/status"), default="missing")
    pcm0p_first = pcm0p_raw.splitlines()[0].strip() if pcm0p_raw else "missing"
    pcm0p_st = pcm0p_first.split(":", 1)[1].strip() if pcm0p_first.startswith("state:") else pcm0p_first
    print(f"  pcm0p (MultiMedia1 TDM): {pcm0p_st}")
    for addr in ("0-0034", "0-0035", "0-0036", "0-0037"):
        rp = Path("/sys/bus/i2c/devices") / addr / "reg"
        if not rp.is_file():
            continue
        r01 = r04 = None
        try:
            for line in rp.read_text(errors="replace").splitlines():
                if line.startswith("reg:0x01="):
                    r01 = int(line.split("=", 1)[1].strip(), 16)
                elif line.startswith("reg:0x04="):
                    r04 = int(line.split("=", 1)[1].strip(), 16)
                if r01 is not None and r04 is not None:
                    break
        except (OSError, ValueError):
            pass
        if r01 is None or r04 is None:
            tag = "UNREADABLE"
        elif (r01 & 0x0211) == 0x0211 and (r04 & 0x0103) == 0:
            tag = "LOCKED"
        elif (r01 & 0x0211) == 0 and (r04 & 0x0003) == 0x0003:
            tag = "STOPPED"
        else:
            tag = "UNLOCKED!"
        r01_s = f"0x{r01:04x}" if r01 is not None else "-"
        r04_s = f"0x{r04:04x}" if r04 is not None else "-"
        print(f"  aw882xx {addr:12s} reg01={r01_s} reg04={r04_s} state={tag}")
    sdw_nodes = [
        ("sdw:2:0", Path("/sys/bus/soundwire/devices/sdw:2:0:0217:010e:00:4")),
        ("sdw:3:0", Path("/sys/bus/soundwire/devices/sdw:3:0:0217:010e:00:3")),
        ("6ad0000.soundwire", Path("/sys/bus/platform/devices/6ad0000.soundwire")),
        ("6d30000.soundwire", Path("/sys/bus/platform/devices/6d30000.soundwire")),
        ("6ac0000.codec(rx)", Path("/sys/bus/platform/devices/6ac0000.codec")),
        ("6ae0000.codec(tx)", Path("/sys/bus/platform/devices/6ae0000.codec")),
        ("6d44000.codec(va)", Path("/sys/bus/platform/devices/6d44000.codec")),
        ("6e80000.pinctrl", Path("/sys/bus/platform/devices/6e80000.pinctrl")),
        ("6800000.remoteproc", Path("/sys/bus/platform/devices/6800000.remoteproc")),
    ]
    for label, d in sdw_nodes:
        if not d.exists():
            continue
        p = d / "power"
        print(
            f"  {label:20s} ctrl={_read(p/'control'):4s} status={_read(p/'runtime_status'):11s} "
            f"use={_read(p/'runtime_usage'):2s} susp_ms={_read(p/'runtime_suspended_time')} delay={_read(p/'autosuspend_delay_ms')}"
        )

    print("\n=== [3] ADSP Sensors & Systemd Sleep Coupling ===")
    sensor_dropin = Path("/etc/systemd/system/iio-sensor-proxy.service.d/20-tb-power-v2-sleep.conf")
    sensor_resume = Path("/etc/systemd/system/tb-sensors-resume.service")
    print(f"  iio-sensor-proxy sleep drop-in: {'INSTALLED' if sensor_dropin.is_file() else 'NOT INSTALLED'}")
    print(f"  tb-sensors-resume.service:      {'INSTALLED' if sensor_resume.is_file() else 'NOT INSTALLED'}")
    for irq_key in ("ipcc_0", "glink-smem", "smp2p-adsp"):
        matches = []
        try:
            for line in Path("/proc/interrupts").read_text().splitlines():
                if irq_key in line:
                    cols = line.split()
                    total = 0
                    for c in cols[1:]:
                        if not c.isdigit():
                            break
                        total += int(c)
                    matches.append(f"{cols[0].rstrip(':')}={total}")
        except OSError:
            pass
        if matches:
            print(f"  IRQ {irq_key:12s}: {', '.join(matches)}")

    print("\n=== [4] WCN7850 Bluetooth & Wi-Fi MHI Wakeup ===")
    mhi_wake = _read(Path("/sys/bus/mhi/devices/mhi0/power/wakeup"))
    print(f"  mhi0/power/wakeup: {mhi_wake} (masked to disabled during s2idle by V2.5 hook)")
    for n in sorted(Path("/sys/class/rfkill").glob("rfkill*")):
        print(f"  {n.name} ({_read(n/'type')}): soft={_read(n/'soft')} hard={_read(n/'hard')}")

    print("\n=== [5] Qualcomm SoC/Subsystem Sleep Stats (qcom_stats) ===")
    qdir = Path("/sys/kernel/debug/qcom_stats")
    if os.geteuid() != 0:
        print("  (run with sudo to read /sys/kernel/debug/qcom_stats: sudo tb-powerctl standby-audit)")
    elif not qdir.is_dir():
        print("  (/sys/kernel/debug/qcom_stats not mounted or unavailable)")
    else:
        for fp in sorted(qdir.iterdir()):
            if not fp.is_file() or fp.name == "ddr_stats":
                continue
            try:
                lines = [l.strip() for l in fp.read_text().splitlines() if l.strip()]
            except OSError:
                continue
            cnt = dur = votes = "-"
            for l in lines:
                if l.startswith("Count:"):
                    cnt = l.split(":", 1)[1].strip()
                elif l.startswith("Accumulated Duration:"):
                    raw = int(l.split(":", 1)[1].strip(), 0)
                    dur = f"{raw / 19200000.0:.2f}s"
                elif l.startswith("Client Votes:"):
                    votes = l.split(":", 1)[1].strip()
            print(f"  {fp.name:14s}: count={cnt:8s} dur={dur:12s} votes={votes}")

    print()
    cmd_cycles(8)


def cmd_diagnose():
    print("=== Suspend Stats ===")
    for p in sorted(Path("/sys/power/suspend_stats").glob("*")):
        if p.is_file():
            print(f"{p.name}: {p.read_text().strip()}")
    print("\n=== mem_sleep ===")
    print(Path("/sys/power/mem_sleep").read_text().strip())
    print("\n=== DP & Battery ===")
    cmd_battery_stats()


def main():
    if len(sys.argv) < 2:
        print("Usage: tb-powerctl {status|suspend|keep-awake {on|off}|diagnose|standby-audit|cycles|inhibitors|wakeup-sources|battery-stats}")
        sys.exit(2)
    sub = sys.argv[1]
    if sub == "status":
        cmd_status()
    elif sub == "suspend":
        cmd_suspend()
    elif sub == "keep-awake":
        cmd_keep_awake(sys.argv[2] if len(sys.argv) > 2 else "")
    elif sub == "diagnose":
        cmd_diagnose()
    elif sub == "standby-audit":
        cmd_standby_audit()
    elif sub == "cycles":
        limit = int(sys.argv[2]) if len(sys.argv) > 2 and sys.argv[2].isdigit() else 10
        cmd_cycles(limit)
    elif sub == "inhibitors":
        cmd_inhibitors()
    elif sub == "wakeup-sources":
        cmd_wakeup_sources()
    elif sub == "battery-stats":
        cmd_battery_stats()
    else:
        print(f"Unknown command: {sub}")
        sys.exit(2)


if __name__ == "__main__":
    main()
