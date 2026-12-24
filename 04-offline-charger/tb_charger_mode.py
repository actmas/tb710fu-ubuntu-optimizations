#!/usr/bin/env python3
"""TB710FU Offline Charging Mode (PMK8550 PON FIFO + PM8550B USB_CHARGER).

On Qualcomm SM8650 (Lenovo TB710FU), PM8550B hardware triggers PON (0x71C2
USB_CHARGER) whenever USB-C power is present in State=OFF (both when shutting
down while plugged in and when plugging in a charger while powered off).

Single-unit, zero-isolate architecture (tb-charger-mode.service):
  Runs between dbus-broker.service and basic.target (before tb-panel-cycle,
  GDM, NetworkManager, Bluetooth, snapd, tb-powerd, getty, etc.):
  - Normal Power-button boot (0x0087) or Restart (HARD_RESET/WARM_RESET):
      Reads PMK8550 SDAM 0x7400..0x75ff via read-only seek (~7ms) and exits 0
      immediately (~15ms total). Zero impact on normal boot or reboot.
  - USB_CHARGER boot (0x71C2 after SHUTDOWN 0x04):
      Stays inside `run` (TimeoutStartSec=infinity), holding off basic.target
      and the entire desktop/network stack. Keeps screen black/blanked, Wi-Fi
      and BT soft-blocked, and Pogo keyboard unbound while charging:
      * Short-press Power (<1.5s) -> show crisp battery UI on /dev/fb0 for 4s
      * Long-press Power (>=1.5s) -> restore display/radios/pogo & return 0
        so systemd immediately continues straight into Ubuntu Desktop (~2-3s!)
      * Unplug USB-C (0.8s debounce) -> clean `systemctl poweroff` (stays OFF!)
      * Any unexpected error -> fail-open (restore display & return 0).
"""

import errno
import fcntl
import json
import mmap
import os
import re
import select
import signal
import socket
import struct
import subprocess
import sys
import time
import traceback
from pathlib import Path

# ---------------------------------------------------------------------------
# Hardware constants (Lenovo TB710FU / SM8650 / PMK8550 + PM8550B)
# ---------------------------------------------------------------------------
REGMAP_PMK8550 = Path("/sys/kernel/debug/regmap/0-00/registers")
SDAM_BASE = 0x7400
SDAM_READ_REGS = 0x200  # 0x7400..0x75ff (2 SDAM blocks)

REG_SDAM_COUNT = 0x45
REG_PUSH_PTR = 0x46
REG_PUSH_SDAM_NUM = 0x47
REG_FIFO_DATA_START = 0x4B
REG_FIFO_DATA_END = 0xBF
FIFO_SIZE = REG_FIFO_DATA_END - REG_FIFO_DATA_START + 1  # 117 bytes/SDAM
FIFO_ENTRY_SIZE = 4

PON_EVENT_PON_TRIGGER = 0x01
PON_EVENT_RESET_TRIGGER = 0x06
PON_EVENT_RESET_TYPE = 0x07
PON_EVENT_WARM_RESET_COUNT = 0x08
PON_EVENT_PON_SUCCESS = 0x0E

PON_RESET_WARM = 0x01
PON_RESET_SHUTDOWN = 0x04
PON_RESET_HARD = 0x07

PON_TRIGGER_USB_CHARGER_PM8550B = 0x71C2
PON_TRIGGER_KPDPWR = 0x0087

PON_TRIGGER_NAMES = {
    0x0084: "PS_HOLD",
    0x0085: "HARD_RESET",
    0x0086: "RESIN_N",
    0x0087: "KPDPWR_N",
    0x0621: "RTC_ALARM",
    0x0640: "SMPL",
    0x71C2: "USB_CHARGER(PM8550B)",
}
RESET_TRIGGER_NAMES = {
    0x0080: "KPDPWR_N_S2",
    0x0081: "RESIN_N_S2",
    0x0082: "KPDPWR_N_AND_RESIN_N_S2",
    0x0083: "PMIC_WATCHDOG_S2",
    0x0084: "PS_HOLD",
    0x0085: "SW_RESET",
}
RESET_TYPE_NAMES = {
    0x01: "WARM_RESET",
    0x04: "SHUTDOWN",
    0x07: "HARD_RESET",
}

DISABLE_FILE = Path("/etc/tb-charger-mode.disable")
CHECKED_STAMP = Path("/run/tb-charger-checked")
STATE_JSON = Path("/run/tb-charger-mode.json")
LOG_FILE = Path("/run/tb-charger.log")

BACKLIGHT_DIR = Path("/sys/class/backlight/sy7758-backlight")
FB_DEV = Path("/dev/fb0")
FB_BLANK = Path("/sys/class/graphics/fb0/blank")
FBCON_BLINK = Path("/sys/class/graphics/fbcon/cursor_blink")
POGO_SCRIPT = Path("/usr/local/sbin/tb-pogo-power.sh")
POGO_DRV_LINK = Path("/sys/bus/platform/drivers/lenovo,lenovo_keyboard/pogo-keyboard")
QRTR_NS_BIN = Path("/usr/bin/qrtr-ns")

PWRKEY_BY_PATH = Path(
    "/dev/input/by-path/platform-c400000.spmi-platform-c400000.spmi:pmic@0:pon@1300:pwrkey-event"
)

EV_STRUCT = struct.Struct("@llHHi")
EV_KEY = 0x01
KEY_POWER = 116

LONG_PRESS_SEC = 1.5
SCREEN_TIMEOUT_SEC = 4.0
UNPLUG_DEBOUNCE_SEC = 1.5
DISPLAY_BRIGHTNESS_CHARGER = 900   # ~22% of 4080
DISPLAY_BRIGHTNESS_BOOT = 1800     # ~44% of 4080

# ---------------------------------------------------------------------------
# Logging & Sysfs Helpers
# ---------------------------------------------------------------------------
def log(msg: str) -> None:
    line = f"[tb-charger {time.strftime('%H:%M:%S')}] {msg}\n"
    sys.stderr.write(line)
    sys.stderr.flush()
    try:
        with open(LOG_FILE, "a") as f:
            f.write(line)
        os.chmod(LOG_FILE, 0o644)
    except OSError:
        pass


def read_text(path: Path, default: str = "") -> str:
    try:
        return path.read_text().strip()
    except OSError:
        return default


def write_text(path: Path, value: str) -> bool:
    try:
        path.write_text(value)
        return True
    except OSError:
        return False


def read_int(path: Path, default: int | None = None) -> int | None:
    raw = read_text(path)
    if not raw:
        return default
    try:
        return int(raw)
    except ValueError:
        return default


# ---------------------------------------------------------------------------
# Read-only PMK8550 SDAM PON FIFO Reader & Decoder
# ---------------------------------------------------------------------------
def detect_regmap_line_width(fd: int) -> int:
    head = os.pread(fd, 64, 0)
    nl = head.find(b"\n")
    if nl <= 0:
        raise RuntimeError(f"unexpected regmap header: {head!r}")
    return nl + 1


def read_pmk8550_pon_sdams(path: Path = REGMAP_PMK8550) -> dict[int, int]:
    """Read ONLY 0x7400..0x75ff from PMK8550 regmap using direct pread seek."""
    fd = os.open(str(path), os.O_RDONLY)
    try:
        line_len = detect_regmap_line_width(fd)
        offset = SDAM_BASE * line_len
        want = SDAM_READ_REGS * line_len
        chunks = []
        remaining = want
        pos = offset
        while remaining > 0:
            data = os.pread(fd, min(remaining, 65536), pos)
            if not data:
                break
            chunks.append(data)
            pos += len(data)
            remaining -= len(data)
    finally:
        os.close(fd)

    text = b"".join(chunks).decode("ascii", errors="ignore")
    regs: dict[int, int] = {}
    for line in text.splitlines():
        m = re.match(r"^([0-9a-fA-F]+):\s*([0-9a-fA-F]+)$", line.strip())
        if m:
            regs[int(m.group(1), 16)] = int(m.group(2), 16)
    return regs


def decode_pon_fifo(regs: dict[int, int]) -> list[tuple[int, int, int, int]]:
    """Decode PMK8550 PON log FIFO into chronological (state, event, d1, d0) entries."""
    sdam_type = regs.get(SDAM_BASE + 0x04)
    if sdam_type != 0x2E:
        raise RuntimeError(f"0x{SDAM_BASE:04x} is not an SDAM (type={sdam_type})")

    sdam_count = regs.get(SDAM_BASE + REG_SDAM_COUNT, 0) + 1
    addr_end = regs.get(SDAM_BASE + REG_PUSH_PTR, 0)
    sdam_end = regs.get(SDAM_BASE + REG_PUSH_SDAM_NUM, 0)

    if not (1 <= sdam_count <= 2):
        raise RuntimeError(f"unexpected PON FIFO sdam_count={sdam_count}")
    if not (REG_FIFO_DATA_START <= addr_end <= REG_FIFO_DATA_END):
        raise RuntimeError(f"unexpected PON FIFO addr_end=0x{addr_end:02x}")
    if not (0 <= sdam_end < sdam_count):
        raise RuntimeError(f"unexpected PON FIFO sdam_end={sdam_end}")

    fifo_bytes: list[int] = []
    for s in range(sdam_count):
        base = SDAM_BASE + s * 0x100
        for off in range(REG_FIFO_DATA_START, REG_FIFO_DATA_END + 1):
            fifo_bytes.append(regs.get(base + off, 0))

    total = len(fifo_bytes)
    max_entries = total // FIFO_ENTRY_SIZE
    fifo_index_end = sdam_end * FIFO_SIZE + addr_end - REG_FIFO_DATA_START
    fifo_index_start = (fifo_index_end - max_entries * FIFO_ENTRY_SIZE) % total

    entries: list[tuple[int, int, int, int]] = []
    for i in range(max_entries):
        idx = (fifo_index_start + i * FIFO_ENTRY_SIZE) % total
        st = fifo_bytes[idx]
        ev = fifo_bytes[(idx + 1) % total]
        d1 = fifo_bytes[(idx + 2) % total]
        d0 = fifo_bytes[(idx + 3) % total]
        if st == 0 and ev == 0 and d1 == 0 and d0 == 0:
            continue
        entries.append((st, ev, d1, d0))
    return entries


def analyze_last_boot(entries: list[tuple[int, int, int, int]]) -> dict:
    """Extract the most recent PON trigger, warm reset count, and preceding reset type."""
    last_pon_idx = None
    last_pon_code = None
    warm_reset_count = 0

    for i in range(len(entries) - 1, -1, -1):
        _, ev, d1, d0 = entries[i]
        if ev == PON_EVENT_WARM_RESET_COUNT and last_pon_idx is None:
            warm_reset_count = (d1 << 8) | d0
        elif ev == PON_EVENT_PON_TRIGGER:
            last_pon_idx = i
            last_pon_code = (d1 << 8) | d0
            break

    prev_reset_type = None
    prev_reset_trigger = None
    if last_pon_idx is not None:
        for i in range(last_pon_idx - 1, -1, -1):
            _, ev, d1, d0 = entries[i]
            if ev == PON_EVENT_PON_SUCCESS:
                break
            if ev == PON_EVENT_RESET_TYPE and prev_reset_type is None:
                prev_reset_type = d0
            elif ev == PON_EVENT_RESET_TRIGGER and prev_reset_trigger is None:
                prev_reset_trigger = (d1 << 8) | d0

    is_usb_charger_boot = (
        last_pon_code == PON_TRIGGER_USB_CHARGER_PM8550B
        and prev_reset_type in (None, PON_RESET_SHUTDOWN)
        and warm_reset_count == 0
    )
    return {
        "pon_code": last_pon_code,
        "pon_name": PON_TRIGGER_NAMES.get(last_pon_code, f"0x{last_pon_code:04X}")
        if last_pon_code is not None else "NONE",
        "prev_reset_trigger": prev_reset_trigger,
        "prev_reset_trigger_name": RESET_TRIGGER_NAMES.get(
            prev_reset_trigger, f"0x{prev_reset_trigger:04X}"
        )
        if prev_reset_trigger is not None else "NONE",
        "prev_reset_type": prev_reset_type,
        "prev_reset_type_name": RESET_TYPE_NAMES.get(
            prev_reset_type, f"0x{prev_reset_type:02X}"
        )
        if prev_reset_type is not None else "NONE",
        "warm_reset_count": warm_reset_count,
        "is_usb_charger_boot": is_usb_charger_boot,
    }


def recent_boot_history(entries: list[tuple[int, int, int, int]], limit: int = 6) -> list[dict]:
    boots: list[dict] = []
    cur: dict = {}
    for _, ev, d1, d0 in entries:
        code = (d1 << 8) | d0
        if ev == PON_EVENT_RESET_TRIGGER:
            cur["reset_trigger"] = RESET_TRIGGER_NAMES.get(code, f"0x{code:04X}")
        elif ev == PON_EVENT_RESET_TYPE:
            cur["reset_type"] = RESET_TYPE_NAMES.get(d0, f"0x{d0:02X}")
        elif ev == PON_EVENT_PON_TRIGGER:
            cur["pon_trigger"] = PON_TRIGGER_NAMES.get(code, f"0x{code:04X}")
            cur["pon_raw"] = f"0x{code:04X}"
        elif ev == PON_EVENT_PON_SUCCESS:
            if cur:
                boots.append(cur)
                cur = {}
    return boots[-limit:]


# ---------------------------------------------------------------------------
# Power Supply & Temporary QRTR-NS Helpers
# ---------------------------------------------------------------------------
def charger_supply_paths() -> list[Path]:
    base = Path("/sys/class/power_supply")
    candidates = [
        base / "qcom-battmgr-usb" / "online",
        base / "ucsi-source-psy-pmic_glink.ucsi.01" / "online",
        base / "qcom-battmgr-wls" / "online",
    ]
    return [p for p in candidates if p.exists()]


def is_charger_online() -> bool | None:
    paths = charger_supply_paths()
    if not paths:
        return None
    saw_valid = False
    for p in paths:
        val = read_int(p)
        if val is not None:
            saw_valid = True
            if val == 1:
                return True
    return False if saw_valid else None


def read_battery_info() -> dict:
    bat = Path("/sys/class/power_supply/battery")
    usb = Path("/sys/class/power_supply/qcom-battmgr-usb")
    cap = read_int(bat / "capacity")
    status = read_text(bat / "status", "Unknown")
    bat_uv = read_int(bat / "voltage_now")
    bat_ua = read_int(bat / "current_now")
    usb_uv = read_int(usb / "voltage_now")
    usb_ua = read_int(usb / "current_now")
    usb_on = is_charger_online()
    return {
        "capacity": cap,
        "status": status,
        "bat_v": (bat_uv / 1_000_000.0) if bat_uv is not None else None,
        "bat_a": (bat_ua / 1_000_000.0) if bat_ua is not None else None,
        "usb_v": (usb_uv / 1_000_000.0) if usb_uv is not None else None,
        "usb_a": (usb_ua / 1_000_000.0) if usb_ua is not None else None,
        "usb_online": usb_on,
    }


def wait_for_power_supply(timeout_sec: float) -> bool:
    deadline = time.monotonic() + timeout_sec
    while time.monotonic() < deadline:
        if is_charger_online() is not None:
            return True
        time.sleep(0.15)
    return False


def try_recover_pmic_glink() -> bool:
    log("qcom-battmgr not ready; attempting lightweight pmic_glink rebind")
    rpmsg_drv = Path("/sys/bus/rpmsg/drivers/qcom_pmic_glink_rpmsg")
    rpmsg_dev = "6800000.remoteproc:glink-edge.PMIC_RTR_ADSP_APPS.-1.-1"
    if (rpmsg_drv / rpmsg_dev).exists():
        write_text(rpmsg_drv / "unbind", rpmsg_dev)
        time.sleep(0.5)
        write_text(rpmsg_drv / "bind", rpmsg_dev)
        if wait_for_power_supply(4.0):
            return True

    rproc = Path("/sys/class/remoteproc/remoteproc0/state")
    if rproc.exists():
        log("restarting ADSP remoteproc0 to recover qcom-battmgr")
        write_text(rproc, "stop")
        time.sleep(1.2)
        write_text(rproc, "start")
        if wait_for_power_supply(8.0):
            return True
    return False


# ---------------------------------------------------------------------------
# Minimal Crisp 5x7 Pixel Font & Framebuffer (/dev/fb0) Battery UI
# ---------------------------------------------------------------------------
FONT_5X7: dict[str, tuple[int, ...]] = {
    "0": (0x0E, 0x11, 0x13, 0x15, 0x19, 0x11, 0x0E),
    "1": (0x04, 0x0C, 0x04, 0x04, 0x04, 0x04, 0x0E),
    "2": (0x0E, 0x11, 0x01, 0x06, 0x08, 0x10, 0x1F),
    "3": (0x1F, 0x02, 0x04, 0x06, 0x01, 0x11, 0x0E),
    "4": (0x02, 0x06, 0x0A, 0x12, 0x1F, 0x02, 0x02),
    "5": (0x1F, 0x10, 0x1E, 0x01, 0x01, 0x11, 0x0E),
    "6": (0x06, 0x08, 0x10, 0x1E, 0x11, 0x11, 0x0E),
    "7": (0x1F, 0x01, 0x02, 0x04, 0x08, 0x08, 0x08),
    "8": (0x0E, 0x11, 0x11, 0x0E, 0x11, 0x11, 0x0E),
    "9": (0x0E, 0x11, 0x11, 0x0F, 0x01, 0x02, 0x0C),
    "%": (0x18, 0x19, 0x02, 0x04, 0x08, 0x13, 0x03),
    ".": (0x00, 0x00, 0x00, 0x00, 0x00, 0x0C, 0x0C),
    ":": (0x00, 0x0C, 0x0C, 0x00, 0x0C, 0x0C, 0x00),
    "-": (0x00, 0x00, 0x00, 0x1F, 0x00, 0x00, 0x00),
    "|": (0x04, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04),
    "/": (0x01, 0x02, 0x02, 0x04, 0x08, 0x08, 0x10),
    "(": (0x02, 0x04, 0x08, 0x08, 0x08, 0x04, 0x02),
    ")": (0x08, 0x04, 0x02, 0x02, 0x02, 0x04, 0x08),
    " ": (0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00),
    "A": (0x0E, 0x11, 0x11, 0x1F, 0x11, 0x11, 0x11),
    "B": (0x1E, 0x11, 0x11, 0x1E, 0x11, 0x11, 0x1E),
    "C": (0x0E, 0x11, 0x10, 0x10, 0x10, 0x11, 0x0E),
    "D": (0x1C, 0x12, 0x11, 0x11, 0x11, 0x12, 0x1C),
    "E": (0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x1F),
    "F": (0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x10),
    "G": (0x0E, 0x11, 0x10, 0x17, 0x11, 0x11, 0x0F),
    "H": (0x11, 0x11, 0x11, 0x1F, 0x11, 0x11, 0x11),
    "I": (0x0E, 0x04, 0x04, 0x04, 0x04, 0x04, 0x0E),
    "J": (0x07, 0x02, 0x02, 0x02, 0x12, 0x12, 0x0C),
    "K": (0x11, 0x12, 0x14, 0x18, 0x14, 0x12, 0x11),
    "L": (0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x1F),
    "M": (0x11, 0x1B, 0x15, 0x15, 0x11, 0x11, 0x11),
    "N": (0x11, 0x19, 0x15, 0x13, 0x11, 0x11, 0x11),
    "O": (0x0E, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E),
    "P": (0x1E, 0x11, 0x11, 0x1E, 0x10, 0x10, 0x10),
    "Q": (0x0E, 0x11, 0x11, 0x11, 0x15, 0x12, 0x0D),
    "R": (0x1E, 0x11, 0x11, 0x1E, 0x14, 0x12, 0x11),
    "S": (0x0F, 0x10, 0x10, 0x0E, 0x01, 0x01, 0x1E),
    "T": (0x1F, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04),
    "U": (0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E),
    "V": (0x11, 0x11, 0x11, 0x11, 0x11, 0x0A, 0x04),
    "W": (0x11, 0x11, 0x11, 0x15, 0x15, 0x1B, 0x11),
    "X": (0x11, 0x11, 0x0A, 0x04, 0x0A, 0x11, 0x11),
    "Y": (0x11, 0x11, 0x0A, 0x04, 0x04, 0x04, 0x04),
    "Z": (0x1F, 0x01, 0x02, 0x04, 0x08, 0x10, 0x1F),
}


class FramebufferCanvas:
    def __init__(self, width: int, height: int, stride: int,
                 r_off: int = 16, g_off: int = 8, b_off: int = 0) -> None:
        self.w = width
        self.h = height
        self.stride = stride
        self.r_off = r_off
        self.g_off = g_off
        self.b_off = b_off
        self.buf = bytearray(stride * height)

    def pack_rgb(self, r: int, g: int, b: int) -> bytes:
        val = ((r & 0xFF) << self.r_off) | ((g & 0xFF) << self.g_off) | ((b & 0xFF) << self.b_off)
        return struct.pack("<I", val)

    def fill_rect(self, x: int, y: int, w: int, h: int, color: bytes) -> None:
        x0 = max(0, x)
        y0 = max(0, y)
        x1 = min(self.w, x + w)
        y1 = min(self.h, y + h)
        if x0 >= x1 or y0 >= y1:
            return
        row_bytes = color * (x1 - x0)
        row_len = len(row_bytes)
        stride = self.stride
        x_off = x0 * 4
        buf = self.buf
        for yy in range(y0, y1):
            off = yy * stride + x_off
            buf[off:off + row_len] = row_bytes

    def draw_text_centered(self, cy: int, text: str, scale: int, color: bytes) -> None:
        text = text.upper()
        char_w = 5 * scale
        gap = scale
        total_w = len(text) * (char_w + gap) - (gap if text else 0)
        x = (self.w - total_w) // 2
        y = cy - (7 * scale) // 2
        for ch in text:
            glyph = FONT_5X7.get(ch, FONT_5X7[" "])
            for r_idx, bits in enumerate(glyph):
                if not bits:
                    continue
                yy = y + r_idx * scale
                for c_idx in range(5):
                    if bits & (1 << (4 - c_idx)):
                        self.fill_rect(x + c_idx * scale, yy, scale, scale, color)
            x += char_w + gap

    def render_charging(self, info: dict) -> None:
        white = self.pack_rgb(244, 247, 250)
        muted = self.pack_rgb(148, 163, 184)
        border = self.pack_rgb(203, 213, 225)
        cap = info.get("capacity")
        pct = max(0, min(100, cap)) if isinstance(cap, int) else 0
        status = (info.get("status") or "Charging").upper()

        if pct >= 20:
            fill_col = self.pack_rgb(34, 197, 94)
        elif pct >= 10:
            fill_col = self.pack_rgb(245, 158, 11)
        else:
            fill_col = self.pack_rgb(239, 68, 68)

        bw = max(240, int(self.w * 0.24))
        bh = max(120, int(self.h * 0.17))
        thick = max(8, bw // 42)
        bx = (self.w - bw) // 2
        by = int(self.h * 0.26)

        self.fill_rect(bx, by, bw, thick, border)
        self.fill_rect(bx, by + bh - thick, bw, thick, border)
        self.fill_rect(bx, by, thick, bh, border)
        self.fill_rect(bx + bw - thick, by, thick, bh, border)

        nub_w = max(14, thick * 2)
        nub_h = bh // 3
        self.fill_rect(bx + bw, by + (bh - nub_h) // 2, nub_w, nub_h, border)

        pad = thick * 2
        inner_w = bw - pad * 2
        inner_h = bh - pad * 2
        fill_w = int(inner_w * pct / 100)
        if fill_w > 0:
            self.fill_rect(bx + pad, by + pad, fill_w, inner_h, fill_col)

        pct_text = f"{pct}%" if isinstance(cap, int) else "--%"
        big_scale = max(6, self.w // 135)
        self.draw_text_centered(int(self.h * 0.56), pct_text, big_scale, white)

        sub_scale = max(3, self.w // 460)
        label = "FULLY CHARGED" if status == "FULL" or pct == 100 else "CHARGING"
        self.draw_text_centered(int(self.h * 0.67), label, sub_scale, fill_col)

        parts = []
        if info.get("usb_v") and info["usb_v"] > 0.5:
            parts.append(f"{info['usb_v']:.1f}V")
        if info.get("usb_a") and info["usb_a"] > 0.05:
            parts.append(f"{info['usb_a']:.1f}A")
        if info.get("usb_v") and info.get("usb_a") and info["usb_v"] > 0.5 and info["usb_a"] > 0.05:
            parts.append(f"{info['usb_v'] * info['usb_a']:.1f}W")
        if parts:
            self.draw_text_centered(int(self.h * 0.74), "   ".join(parts), max(2, sub_scale - 1), muted)

        hint_scale = max(2, self.w // 640)
        self.draw_text_centered(
            int(self.h * 0.88),
            "HOLD POWER 2S TO BOOT  |  UNPLUG TO POWER OFF",
            hint_scale,
            muted,
        )

    def render_message(self, title: str, subtitle: str = "") -> None:
        white = self.pack_rgb(244, 247, 250)
        muted = self.pack_rgb(148, 163, 184)
        self.draw_text_centered(int(self.h * 0.48), title, max(4, self.w // 320), white)
        if subtitle:
            self.draw_text_centered(int(self.h * 0.57), subtitle, max(2, self.w // 540), muted)


def open_fb_info() -> tuple[int, int, int, int, int, int, int, int] | None:
    if not FB_DEV.exists():
        return None
    try:
        fd = os.open(str(FB_DEV), os.O_RDWR)
    except OSError:
        return None
    try:
        vinfo = bytearray(160)  # sizeof(struct fb_var_screeninfo) on aarch64
        finfo = bytearray(80)   # sizeof(struct fb_fix_screeninfo) on aarch64
        fcntl.ioctl(fd, 0x4600, vinfo, True)  # FBIOGET_VSCREENINFO
        fcntl.ioctl(fd, 0x4602, finfo, True)  # FBIOGET_FSCREENINFO
        xres, yres, _, _, _, _, bpp, _ = struct.unpack_from("8I", vinfo, 0)
        r_off = struct.unpack_from("I", vinfo, 32)[0]
        g_off = struct.unpack_from("I", vinfo, 44)[0]
        b_off = struct.unpack_from("I", vinfo, 56)[0]
        smem_len = struct.unpack_from("I", finfo, 24)[0]
        line_len = struct.unpack_from("I", finfo, 48)[0]
        if bpp != 32 or xres <= 0 or yres <= 0 or line_len < xres * 4 or smem_len < line_len * yres:
            os.close(fd)
            return None
        return (fd, xres, yres, line_len, smem_len, r_off, g_off, b_off)
    except Exception as exc:
        log(f"fb0 ioctl failed: {exc}")
        os.close(fd)
        return None


def blit_to_fb0(draw_fn) -> bool:
    info = open_fb_info()
    if not info:
        return False
    fd, w, h, stride, _smem_len, r_off, g_off, b_off = info
    try:
        canvas = FramebufferCanvas(w, h, stride, r_off, g_off, b_off)
        draw_fn(canvas)
        size = stride * h
        with mmap.mmap(fd, size, mmap.MAP_SHARED, mmap.PROT_WRITE | mmap.PROT_READ) as mm:
            mm[:size] = canvas.buf
        return True
    except Exception as exc:
        log(f"fb0 blit failed: {exc}")
        return False
    finally:
        os.close(fd)


def clear_fb0() -> None:
    blit_to_fb0(lambda _c: None)


# ---------------------------------------------------------------------------
# Display, Radio, Pogo & Input Controls
# ---------------------------------------------------------------------------
def set_backlight(brightness: int, power_on: bool) -> None:
    if not BACKLIGHT_DIR.exists():
        return
    max_b = read_int(BACKLIGHT_DIR / "max_brightness", 4080) or 4080
    val = max(0, min(max_b, brightness))
    if power_on:
        write_text(BACKLIGHT_DIR / "bl_power", "0\n")
        write_text(BACKLIGHT_DIR / "brightness", f"{val}\n")
    else:
        write_text(BACKLIGHT_DIR / "brightness", "0\n")
        write_text(BACKLIGHT_DIR / "bl_power", "4\n")


def screen_off() -> None:
    set_backlight(0, power_on=False)
    clear_fb0()
    write_text(FB_BLANK, "1\n")


def screen_on(brightness: int) -> None:
    write_text(FB_BLANK, "0\n")
    time.sleep(0.15)
    set_backlight(brightness, power_on=True)


def save_and_block_rfkill() -> dict[str, str]:
    saved: dict[str, str] = {}
    base = Path("/sys/class/rfkill")
    if not base.exists():
        return saved
    for rf in sorted(base.glob("rfkill*")):
        soft_path = rf / "soft"
        cur = read_text(soft_path)
        if cur in ("0", "1"):
            saved[str(soft_path)] = cur
            if cur == "0":
                write_text(soft_path, "1\n")
    return saved


def restore_rfkill(saved: dict[str, str]) -> None:
    for path_str, val in saved.items():
        write_text(Path(path_str), f"{val}\n")


def find_pwrkey_device() -> Path | None:
    if PWRKEY_BY_PATH.exists():
        return PWRKEY_BY_PATH
    for name_file in sorted(Path("/sys/class/input").glob("event*/device/name")):
        if read_text(name_file) == "pmic_pwrkey":
            dev = Path("/dev/input") / name_file.parent.parent.name
            if dev.exists():
                return dev
    return None


def open_pwrkey() -> int | None:
    dev = find_pwrkey_device()
    if not dev:
        return None
    try:
        return os.open(str(dev), os.O_RDONLY | os.O_NONBLOCK)
    except OSError as exc:
        log(f"failed to open {dev}: {exc}")
        return None


def open_uevent_socket() -> socket.socket | None:
    try:
        sock = socket.socket(socket.AF_NETLINK, socket.SOCK_DGRAM, 15)
        sock.bind((os.getpid(), 1))
        sock.setblocking(False)
        return sock
    except OSError as exc:
        log(f"netlink uevent socket unavailable: {exc}")
        return None


def request_clean_poweroff() -> None:
    """Trigger clean system poweroff with safe fallback."""
    try:
        res = subprocess.run(
            ["/usr/bin/systemctl", "--no-block", "poweroff"],
            capture_output=True, text=True, check=False, timeout=10,
        )
        if res.returncode == 0:
            log("systemctl --no-block poweroff queued cleanly")
            return
        log(f"systemctl --no-block poweroff failed rc={res.returncode}: {res.stderr.strip()}")
    except Exception as exc:
        log(f"systemctl --no-block poweroff exception: {exc}")

    log("falling back to sync + systemctl --force poweroff")
    try:
        os.sync()
    except OSError:
        pass
    subprocess.run(["/usr/bin/systemctl", "--force", "poweroff"], check=False, timeout=10)


# ---------------------------------------------------------------------------
# Subcommand: status (read-only)
# ---------------------------------------------------------------------------
def cmd_status() -> int:
    print(f"disable_file: {DISABLE_FILE} ({'PRESENT' if DISABLE_FILE.exists() else 'absent'})")
    print(f"checked_stamp: {CHECKED_STAMP} ({'PRESENT' if CHECKED_STAMP.exists() else 'absent'})")
    try:
        t0 = time.monotonic()
        regs = read_pmk8550_pon_sdams()
        dt_ms = (time.monotonic() - t0) * 1000.0
        entries = decode_pon_fifo(regs)
        summary = analyze_last_boot(entries)
        print(f"pmk8550_read: OK ({len(regs)} regs in {dt_ms:.1f}ms, {len(entries)} FIFO entries)")
        print(
            f"last_boot: pon={summary['pon_name']} "
            f"(prev_reset={summary['prev_reset_trigger_name']} / {summary['prev_reset_type_name']}, "
            f"warm_resets={summary['warm_reset_count']})"
        )
        print(f"would_enter_charger_mode: {summary['is_usb_charger_boot']}")
        print("recent_boots:")
        for i, b in enumerate(recent_boot_history(entries, 6), 1):
            print(
                f"  [{i}] reset={b.get('reset_trigger', '?')}({b.get('reset_type', '?')}) -> "
                f"pon={b.get('pon_trigger', '?')} ({b.get('pon_raw', '?')})"
            )
    except Exception as exc:
        print(f"pmk8550_read: ERROR ({exc})")

    info = read_battery_info()
    print(
        f"power_supply: online={info['usb_online']} cap={info['capacity']}% "
        f"status={info['status']} usb={info['usb_v']}V/{info['usb_a']}A"
    )
    pwr_fd = open_pwrkey()
    pwr_ok = pwr_fd is not None
    if pwr_fd is not None:
        os.close(pwr_fd)
    print(f"pwrkey_device: {find_pwrkey_device()} (open={'OK' if pwr_ok else 'FAIL'})")

    fb_info = open_fb_info()
    if fb_info is not None:
        fd, w, h, stride, smem, ro, go, bo = fb_info
        os.close(fd)
        print(f"fb0_ioctl: OK ({w}x{h} 32bpp stride={stride} smem={smem} R={ro} G={go} B={bo})")
    else:
        print("fb0_ioctl: UNAVAILABLE (may require root)")

    uev = open_uevent_socket()
    if uev is not None:
        uev.close()
        print("uevent_netlink: OK")
    else:
        print("uevent_netlink: FAIL")

    print(f"backlight: brightness={read_text(BACKLIGHT_DIR / 'brightness')} bl_power={read_text(BACKLIGHT_DIR / 'bl_power')}")
    return 0


# ---------------------------------------------------------------------------
# Subcommand: run (single-unit blocking hook before basic.target)
# ---------------------------------------------------------------------------
def cmd_run() -> int:
    if CHECKED_STAMP.exists():
        return 0
    try:
        CHECKED_STAMP.write_text(f"{time.time():.0f}\n")
    except OSError:
        pass

    if DISABLE_FILE.exists():
        log("disabled via /etc/tb-charger-mode.disable; normal boot")
        return 0

    cmdline = read_text(Path("/proc/cmdline"))
    if "tb_no_charger=1" in cmdline.split():
        log("disabled via kernel cmdline tb_no_charger=1; normal boot")
        return 0

    deadline = time.monotonic() + 2.0
    while not REGMAP_PMK8550.exists() and time.monotonic() < deadline:
        time.sleep(0.05)

    if not REGMAP_PMK8550.exists():
        log("PMK8550 regmap not available; normal boot")
        return 0

    try:
        regs = read_pmk8550_pon_sdams()
        entries = decode_pon_fifo(regs)
        summary = analyze_last_boot(entries)
    except Exception as exc:
        log(f"PON FIFO read/decode error ({exc}); normal boot")
        return 0

    try:
        STATE_JSON.write_text(json.dumps(summary, indent=2) + "\n")
        os.chmod(STATE_JSON, 0o644)
    except OSError:
        pass

    if not summary["is_usb_charger_boot"]:
        log(
            f"normal boot: pon={summary['pon_name']} "
            f"prev_reset={summary['prev_reset_trigger_name']}/{summary['prev_reset_type_name']} "
            f"warm_resets={summary['warm_reset_count']}"
        )
        return 0

    log(
        f"USB_CHARGER boot detected (pon={summary['pon_name']}, "
        f"prev_reset={summary['prev_reset_type_name']}); entering offline charging mode"
    )
    return run_offline_charger_loop()


def run_offline_charger_loop() -> int:
    stop_flag = False
    poweroff_requested = False

    def handle_sig(signum, _frame):
        nonlocal stop_flag
        log(f"received signal {signum}")
        stop_flag = True

    signal.signal(signal.SIGTERM, handle_sig)
    signal.signal(signal.SIGINT, handle_sig)

    write_text(Path("/proc/sys/kernel/printk"), "1 4 1 7\n")
    write_text(FBCON_BLINK, "0\n")

    saved_rfkill: dict[str, str] = {}
    pogo_was_bound = False
    qrtr_proc: subprocess.Popen | None = None

    def stop_temp_qrtr() -> None:
        nonlocal qrtr_proc
        if qrtr_proc is None:
            return
        try:
            if qrtr_proc.poll() is None:
                qrtr_proc.terminate()
                try:
                    qrtr_proc.wait(timeout=2.0)
                except subprocess.TimeoutExpired:
                    qrtr_proc.kill()
                    qrtr_proc.wait(timeout=1.0)
            log("stopped temporary qrtr-ns")
        except OSError:
            pass
        qrtr_proc = None

    def restore_for_normal_boot() -> None:
        stop_temp_qrtr()
        if pogo_was_bound and POGO_SCRIPT.exists():
            subprocess.run([str(POGO_SCRIPT), "on"], check=False, timeout=4)
        screen_on(DISPLAY_BRIGHTNESS_BOOT)

    try:
        # Darken display as early as possible
        bl_deadline = time.monotonic() + 2.0
        while not BACKLIGHT_DIR.exists() and time.monotonic() < bl_deadline:
            time.sleep(0.05)
        screen_off()

        if POGO_DRV_LINK.exists() and POGO_SCRIPT.exists():
            pogo_was_bound = True
            subprocess.run([str(POGO_SCRIPT), "off"], check=False, timeout=4)

        # Wait for qcom-battmgr; start temporary qrtr-ns if needed before basic.target
        if not wait_for_power_supply(1.5):
            if QRTR_NS_BIN.exists():
                log("starting temporary qrtr-ns for ADSP/pmic_glink charger telemetry")
                qrtr_proc = subprocess.Popen(
                    [str(QRTR_NS_BIN), "-f", "1"],
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                )
            if not wait_for_power_supply(6.0):
                if not try_recover_pmic_glink():
                    log("qcom-battmgr unavailable after recovery -> failing open to desktop")
                    restore_for_normal_boot()
                    return 0

        # If user already unplugged during the 3s boot, shut down immediately
        if is_charger_online() is False:
            time.sleep(UNPLUG_DEBOUNCE_SEC)
            if is_charger_online() is False:
                log("charger already unplugged on startup -> powering off cleanly")
                poweroff_requested = True
                stop_temp_qrtr()
                request_clean_poweroff()
                for _ in range(50):
                    if stop_flag:
                        break
                    time.sleep(0.1)
                return 0

        pwr_fd = open_pwrkey()
        if pwr_fd is None:
            time.sleep(1.0)
            pwr_fd = open_pwrkey()
        if pwr_fd is None:
            log("pmic_pwrkey unavailable -> failing open to desktop")
            restore_for_normal_boot()
            return 0

        uevent_sock = open_uevent_socket()
        info0 = read_battery_info()
        log(
            f"offline charging active: cap={info0['capacity']}% status={info0['status']} "
            f"usb={info0['usb_v']}V/{info0['usb_a']}A"
        )

        screen_is_on = False
        screen_off_at = 0.0
        last_drawn_cap = None
        last_drawn_status = None
        last_draw_mono = 0.0

        key_down_mono: float | None = None
        unplug_since: float | None = None

        try:
            while not stop_flag:
                now = time.monotonic()

                # 1. Long-press Power (>=1.5s) -> boot Ubuntu Desktop directly
                if key_down_mono is not None and (now - key_down_mono) >= LONG_PRESS_SEC:
                    log("power key long-press -> continuing boot into Ubuntu Desktop")
                    blit_to_fb0(lambda c: c.render_message("BOOTING UBUNTU...", "PLEASE RELEASE POWER KEY"))
                    restore_for_normal_boot()
                    return 0

                # 2. Charger unplug (debounced against USB-PD renegotiation)
                online = is_charger_online()
                if online is False:
                    if unplug_since is None:
                        unplug_since = now
                        log("charger offline detected; debouncing...")
                    elif (now - unplug_since) >= UNPLUG_DEBOUNCE_SEC:
                        log("charger unplugged confirmed -> powering off cleanly")
                        poweroff_requested = True
                        if screen_is_on:
                            screen_off()
                            screen_is_on = False
                        stop_temp_qrtr()
                        request_clean_poweroff()
                        for _ in range(50):
                            if stop_flag:
                                break
                            time.sleep(0.1)
                        return 0
                elif online is True:
                    if unplug_since is not None:
                        log("charger back online during debounce")
                    unplug_since = None

                # 3. Screen timeout & periodic refresh while lit
                if screen_is_on:
                    if now >= screen_off_at:
                        screen_off()
                        screen_is_on = False
                    elif (now - last_draw_mono) >= 1.0:
                        info = read_battery_info()
                        if info["capacity"] != last_drawn_cap or info["status"] != last_drawn_status:
                            blit_to_fb0(lambda c, inf=info: c.render_charging(inf))
                            last_drawn_cap = info["capacity"]
                            last_drawn_status = info["status"]
                        last_draw_mono = now

                # 4. Event-driven sleep in kernel select()
                if key_down_mono is not None or unplug_since is not None:
                    timeout = 0.1
                elif screen_is_on:
                    timeout = min(0.5, max(0.05, screen_off_at - now))
                else:
                    timeout = 1.0

                rfds: list = [pwr_fd]
                if uevent_sock is not None:
                    rfds.append(uevent_sock)
                try:
                    ready, _, _ = select.select(rfds, [], [], timeout)
                except InterruptedError:
                    continue

                if uevent_sock is not None and uevent_sock in ready:
                    try:
                        while True:
                            uevent_sock.recv(65536)
                    except (BlockingIOError, OSError):
                        pass

                if pwr_fd in ready:
                    try:
                        while True:
                            raw = os.read(pwr_fd, EV_STRUCT.size * 16)
                            if not raw:
                                break
                            for off in range(0, len(raw) - (len(raw) % EV_STRUCT.size), EV_STRUCT.size):
                                _, _, ev_type, code, value = EV_STRUCT.unpack_from(raw, off)
                                if ev_type != EV_KEY or code != KEY_POWER:
                                    continue
                                ev_now = time.monotonic()
                                if value == 1:
                                    key_down_mono = ev_now
                                elif value == 0:
                                    held = (ev_now - key_down_mono) if key_down_mono is not None else 0.0
                                    key_down_mono = None
                                    if held < LONG_PRESS_SEC:
                                        if screen_is_on:
                                            screen_off()
                                            screen_is_on = False
                                        else:
                                            info = read_battery_info()
                                            blit_to_fb0(lambda c, inf=info: c.render_charging(inf))
                                            screen_on(DISPLAY_BRIGHTNESS_CHARGER)
                                            screen_is_on = True
                                            screen_off_at = time.monotonic() + SCREEN_TIMEOUT_SEC
                                            last_drawn_cap = info["capacity"]
                                            last_drawn_status = info["status"]
                                            last_draw_mono = time.monotonic()
                    except OSError as exc:
                        if exc.errno not in (errno.EAGAIN, errno.EWOULDBLOCK):
                            log(f"pwrkey read error: {exc}")
        finally:
            os.close(pwr_fd)
            if uevent_sock is not None:
                uevent_sock.close()

        stop_temp_qrtr()
        return 0
    except Exception:
        log("unhandled exception in offline charger loop:\n" + traceback.format_exc())
        if not poweroff_requested:
            restore_for_normal_boot()
        else:
            stop_temp_qrtr()
        return 0


# ---------------------------------------------------------------------------
# Subcommand: selftest (pure in-memory verification, no hardware writes)
# ---------------------------------------------------------------------------
def cmd_selftest() -> int:
    def make_fifo(events: list[tuple[int, int, int, int]]) -> dict[int, int]:
        regs: dict[int, int] = {SDAM_BASE + 0x04: 0x2E, SDAM_BASE + REG_SDAM_COUNT: 0x01}
        flat: list[int] = []
        for e in events:
            flat.extend(e)
        for i, b in enumerate(flat):
            s = i // FIFO_SIZE
            off = REG_FIFO_DATA_START + (i % FIFO_SIZE)
            regs[SDAM_BASE + s * 0x100 + off] = b
        end_idx = len(flat)
        regs[SDAM_BASE + REG_PUSH_SDAM_NUM] = end_idx // FIFO_SIZE
        regs[SDAM_BASE + REG_PUSH_PTR] = REG_FIFO_DATA_START + (end_idx % FIFO_SIZE)
        return regs

    r1 = make_fifo([
        (0x03, 0x0E, 0x00, 0x00),
        (0x04, 0x06, 0x00, 0x84),
        (0x04, 0x07, 0x00, 0x04),
        (0x05, 0x01, 0x71, 0xC2),
        (0x01, 0x08, 0x00, 0x00),
        (0x03, 0x0E, 0x00, 0x00),
    ])
    assert analyze_last_boot(decode_pon_fifo(r1))["is_usb_charger_boot"] is True

    r2 = make_fifo([
        (0x03, 0x0E, 0x00, 0x00),
        (0x04, 0x06, 0x00, 0x84),
        (0x04, 0x07, 0x00, 0x04),
        (0x05, 0x01, 0x00, 0x87),
        (0x01, 0x08, 0x00, 0x00),
        (0x03, 0x0E, 0x00, 0x00),
    ])
    assert analyze_last_boot(decode_pon_fifo(r2))["is_usb_charger_boot"] is False

    r3 = make_fifo([
        (0x03, 0x0E, 0x00, 0x00),
        (0x04, 0x06, 0x00, 0x84),
        (0x04, 0x07, 0x00, 0x07),
        (0x05, 0x01, 0x71, 0xC2),
        (0x01, 0x08, 0x00, 0x00),
        (0x03, 0x0E, 0x00, 0x00),
    ])
    assert analyze_last_boot(decode_pon_fifo(r3))["is_usb_charger_boot"] is False

    t0 = time.monotonic()
    c = FramebufferCanvas(3200, 2000, 12800)
    c.render_charging({"capacity": 86, "status": "Charging", "usb_v": 8.87, "usb_a": 1.34})
    render_ms = (time.monotonic() - t0) * 1000.0
    assert any(c.buf)
    print(f"SELFTEST PASS (FIFO cases A/B/C ok, 3200x2000 render={render_ms:.1f}ms)")
    return 0


def main() -> int:
    cmd = sys.argv[1] if len(sys.argv) > 1 else "status"
    if cmd == "run":
        return cmd_run()
    if cmd == "status":
        return cmd_status()
    if cmd == "selftest":
        return cmd_selftest()
    sys.stderr.write("Usage: tb-charger-mode.py {run|status|selftest}\n")
    return 2


if __name__ == "__main__":
    sys.exit(main())
