#!/usr/bin/env python3
"""TB710FU Unified Power Management Daemon (tb-powerd V2.5).

System-level, event-driven power manager with explicit FSM:
ACTIVE -> IDLE -> LOCKED -> SUSPENDING -> SUSPENDED -> RESUMING -> ERROR

V2.4 additions (strictly zero-disruption to active work):
- Synced live Dec 19 AC_RESIDENT_PATCH_V1 and power-key/pogo/Hall debounce fixes.
- Holds a logind `delay` sleep inhibitor so battery-only suspend cleanly powers
  down WCN7850 Bluetooth (`rfkill block bluetooth` -> `qca_close` -> `qca_power_off`
  -> `pwrseq_power_off`) BEFORE s2idle entry, with 0ms wake-latency async restore
  and reconnect on resume. Never touches Bluetooth on AC or when already off.

V2.5 additions (full Audio/LPASS/ADSP sleep closure):
- During `PrepareForSleep(true)`, suspends PipeWire's always-open speaker sink
  (`alsa_output.platform-sound.pro-output-0`) so `/dev/snd/pcmC0D0p` closes
  (powering down all 4 AW882xx PAs, stopping SECONDARY TDM clocks, closing the
  ADSP Q6APM playback graph, and unlocking SoundWire/LPASS + ADSP/CXSD/AOSD sleep)
  while preserving `session.suspend-timeout-seconds = 0` for all awake hours.
- On `PrepareForSleep(false)`, asynchronously unsuspends + silently primes the
  speaker sink (0ms wake latency) and hardware-verifies all 4 AW882xx chips
  (`0-0034..0-0037` `reg:0x01`/`0x04`), auto-healing any unlocked amp via
  `aw_dev_{0..3}_switch` while the TDM clock is already running.
"""
import configparser
import enum
import glob
import json
import os
from pathlib import Path
import pwd
import re
import shutil
import signal
import struct
import subprocess
import sys
import time

from gi.repository import Gio, GLib

try:
    import gi
    gi.require_version("GLibUnix", "2.0")
    from gi.repository import GLibUnix
except (ValueError, ImportError):
    GLibUnix = None

CONFIG_PATH = Path("/etc/tb-powerd.conf")
RUN_DIR = Path("/run/tb-powerd")
STATE_FILE = RUN_DIR / "state.json"
KEEP_AWAKE_FILE = RUN_DIR / "keep-awake"
BT_RESUME_STATE_FILE = RUN_DIR / "bt-resume-state.json"
AUDIO_RESUME_STATE_FILE = RUN_DIR / "audio-resume-state.json"
BT_HOOK_RECONNECT_FILE = Path("/run/tb-power-v2-bt-reconnect")
BATTERY_STATUS = Path("/sys/class/power_supply/battery/status")
USB_ONLINE_PATH = Path("/sys/class/power_supply/qcom-battmgr-usb/online")
DP_STATUS = Path("/sys/class/drm/card0-DP-1/status")
POGO_CONNECT = Path("/sys/bus/platform/devices/pogo-keyboard/kb_connect_status")
RFKILL_ROOT = Path("/sys/class/rfkill")
USER_RUN_ROOT = Path("/run/user")
SYSFS_ROOT = Path("/sys")
PCM0P_STATUS_PATH = Path("/proc/asound/card0/pcm0p/sub0/status")
SPEAKER_SINK_NAME = "alsa_output.platform-sound.pro-output-0"
AW882XX_I2C_DEVS = (("0-0034", 0), ("0-0035", 1), ("0-0036", 2), ("0-0037", 3))
SILENCE_PRIMER_BYTES = b"\x00" * (7200 * 4)  # 150ms of 48kHz S16LE stereo digital silence

EV_STRUCT = struct.Struct("@llHHi")
EV_KEY = 0x01
EV_SW = 0x05
KEY_POWER = 116
SW_LID = 0x00

MAC_RE = re.compile(r"^[0-9A-Fa-f]{2}(:[0-9A-Fa-f]{2}){5}$")


class State(str, enum.Enum):
    ACTIVE = "ACTIVE"
    IDLE = "IDLE"
    LOCKED = "LOCKED"
    SUSPENDING = "SUSPENDING"
    SUSPENDED = "SUSPENDED"
    RESUMING = "RESUMING"
    ERROR = "ERROR"


class PowerConfig:
    def __init__(self, path: Path = CONFIG_PATH):
        cp = configparser.ConfigParser()
        if path.is_file():
            cp.read(path)
        self.power_key_delay = cp.getint("policy", "power_key_suspend_delay_sec", fallback=3)
        self.lid_close_delay = cp.getint("policy", "lid_close_suspend_delay_sec", fallback=2)
        self.locked_idle_delay = cp.getint("policy", "locked_idle_suspend_delay_sec", fallback=15)
        self.battery_screen_off = cp.getint("policy", "battery_screen_off_sec", fallback=180)
        self.battery_suspend = cp.getint("policy", "battery_suspend_sec", fallback=300)
        self.gdm_suspend = cp.getint("policy", "gdm_suspend_sec", fallback=300)
        self.ac_suspend = cp.getint("policy", "ac_suspend_sec", fallback=0)
        self.dp_lid_suspend = cp.getboolean("policy", "dp_external_lid_suspend", fallback=False)
        self.resume_cooldown = cp.getint("policy", "resume_cooldown_sec", fallback=10)
        self.pogo_grace = cp.getint("policy", "pogo_attach_grace_sec", fallback=6)
        self.max_retries = cp.getint("policy", "max_suspend_retries", fallback=3)
        self.error_backoff = cp.getint("policy", "error_backoff_sec", fallback=60)
        # [hardware]
        self.memory_sleep_mode = cp.get("hardware", "memory_sleep_mode", fallback="s2idle").strip()
        self.deep_idle_delay_sec = cp.getint("hardware", "deep_idle_delay_sec", fallback=600)
        # [standby] (V2.4 + V2.5)
        self.bt_power_off_on_battery_suspend = cp.getboolean(
            "standby", "bt_power_off_on_battery_suspend", fallback=True
        )
        self.quiesce_pipewire_speaker_on_suspend = cp.getboolean(
            "standby", "quiesce_pipewire_speaker_on_suspend", fallback=True
        )
        self.verify_aw882xx_on_resume = cp.getboolean(
            "standby", "verify_aw882xx_on_resume", fallback=True
        )
        self.collapse_soundwire_audio = cp.getboolean(
            "standby", "collapse_soundwire_audio", fallback=True
        )
        self.mask_mhi0_wakeup = cp.getboolean(
            "standby", "mask_mhi0_wakeup", fallback=True
        )
        self.quiesce_adsp_sensors = cp.getboolean(
            "standby", "quiesce_adsp_sensors", fallback=True
        )


def _valid_macs(items) -> list:
    out = []
    seen = set()
    for raw in items:
        mac = str(raw).strip()
        if MAC_RE.match(mac) and mac.upper() not in seen:
            seen.add(mac.upper())
            out.append(mac)
    return out


def _read_pcm0p_state(pcm_status_path: Path = PCM0P_STATUS_PATH) -> str:
    try:
        first = pcm_status_path.read_text().splitlines()[0].strip()
    except (OSError, IndexError):
        return "missing"
    if first.startswith("state:"):
        return first.split(":", 1)[1].strip()
    return first or "unknown"


def read_aw882xx_status(sysfs_root: Path = SYSFS_ROOT) -> list:
    """Read hardware SYSST (0x01) & SYSCTRL (0x04) from all present AW882xx amps."""
    results = []
    for addr, dev_idx in AW882XX_I2C_DEVS:
        reg_path = sysfs_root / "bus/i2c/devices" / addr / "reg"
        if not reg_path.is_file():
            continue
        reg01 = reg04 = None
        try:
            for line in reg_path.read_text(errors="replace").splitlines():
                if line.startswith("reg:0x01="):
                    reg01 = int(line.split("=", 1)[1].strip(), 16)
                elif line.startswith("reg:0x04="):
                    reg04 = int(line.split("=", 1)[1].strip(), 16)
                if reg01 is not None and reg04 is not None:
                    break
        except (OSError, ValueError):
            pass
        locked = (
            reg01 is not None
            and reg04 is not None
            and (reg01 & 0x0211) == 0x0211
            and (reg04 & 0x0103) == 0
        )
        stopped = (
            reg01 is not None
            and reg04 is not None
            and (reg01 & 0x0211) == 0
            and (reg04 & 0x0003) == 0x0003
        )
        results.append(
            {
                "addr": addr,
                "dev_idx": dev_idx,
                "reg01": reg01,
                "reg04": reg04,
                "locked": locked,
                "stopped": stopped,
            }
        )
    return results


def _run_as_user(
    uid: int,
    cmd: list,
    user_run_root: Path = USER_RUN_ROOT,
    input_bytes: bytes = None,
    timeout: float = 3.0,
    run_fn=None,
):
    """Run a PipeWire/PulseAudio client command scoped to the target UID's runtime dir."""
    if run_fn is None:
        run_fn = subprocess.run
    runtime_dir = user_run_root / str(uid)
    env = {
        "PATH": "/usr/bin:/bin",
        "LC_ALL": "C",
        "XDG_RUNTIME_DIR": str(runtime_dir),
        "PULSE_RUNTIME_PATH": str(runtime_dir / "pulse"),
        "PULSE_SERVER": f"unix:{runtime_dir / 'pulse' / 'native'}",
    }
    kwargs = {
        "env": env,
        "capture_output": True,
        "timeout": timeout,
        "check": False,
    }
    if input_bytes is not None:
        kwargs["input"] = input_bytes
    else:
        kwargs["text"] = True
    try:
        pw = pwd.getpwuid(uid)
        env["HOME"] = pw.pw_dir
        env["USER"] = pw.pw_name
        gid = pw.pw_gid
    except KeyError:
        gid = uid
    if os.geteuid() == 0 and uid != 0:
        kwargs["user"] = uid
        kwargs["group"] = gid
        kwargs["extra_groups"] = []
    return run_fn(cmd, **kwargs)


def _discover_pulse_uids(user_run_root: Path = USER_RUN_ROOT) -> list:
    uids = []
    if not user_run_root.is_dir():
        return uids
    for entry in sorted(user_run_root.iterdir()):
        if not entry.name.isdigit():
            continue
        if (entry / "pulse" / "native").exists():
            uids.append(int(entry.name))
    return uids


def _sink_state_for_uid(
    uid: int,
    sink_name: str = SPEAKER_SINK_NAME,
    user_run_root: Path = USER_RUN_ROOT,
    pactl_bin: str = None,
    run_fn=None,
):
    pactl = pactl_bin or shutil.which("pactl") or "/usr/bin/pactl"
    try:
        proc = _run_as_user(
            uid,
            [pactl, "list", "short", "sinks"],
            user_run_root=user_run_root,
            timeout=2.0,
            run_fn=run_fn,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0:
        return None
    stdout = proc.stdout.decode(errors="replace") if isinstance(proc.stdout, bytes) else (proc.stdout or "")
    for line in stdout.splitlines():
        parts = line.split("\t")
        if len(parts) < 2:
            parts = line.split()
        if len(parts) >= 2 and parts[1] == sink_name:
            return parts[-1].strip().upper()
    return None


def heal_aw882xx_amps(
    sysfs_root: Path = SYSFS_ROOT,
    max_rounds: int = 3,
    amixer_bin: str = None,
    sleep_fn=time.sleep,
    run_fn=None,
) -> tuple:
    """Verify all 4 AW882xx amps are PLL-locked; self-heal any unlocked chip via aw_dev_i_switch."""
    if run_fn is None:
        run_fn = subprocess.run
    amixer = amixer_bin or shutil.which("amixer") or "/usr/bin/amixer"
    healed = 0
    statuses = read_aw882xx_status(sysfs_root)
    if not statuses:
        return (0, 0, 0)
    for _round in range(max_rounds):
        unlocked = [s for s in statuses if not s["locked"]]
        if not unlocked:
            return (len(statuses), len(statuses), healed)
        for amp in unlocked:
            ctrl = f"name=aw_dev_{amp['dev_idx']}_switch"
            try:
                run_fn(
                    [amixer, "-q", "-c", "0", "cset", ctrl, "0"],
                    capture_output=True,
                    timeout=2.0,
                    check=False,
                )
                sleep_fn(0.05)
                run_fn(
                    [amixer, "-q", "-c", "0", "cset", ctrl, "1"],
                    capture_output=True,
                    timeout=2.0,
                    check=False,
                )
                healed += 1
            except (OSError, subprocess.SubprocessError):
                pass
        sleep_fn(0.15)
        statuses = read_aw882xx_status(sysfs_root)
    locked_cnt = sum(1 for s in statuses if s["locked"])
    return (locked_cnt, len(statuses), healed)


def restore_speaker_from_state(
    state_file: Path,
    pcm0p_status_path: Path = PCM0P_STATUS_PATH,
    sysfs_root: Path = SYSFS_ROOT,
    user_run_root: Path = USER_RUN_ROOT,
    verify_aw882xx: bool = True,
    pactl_bin: str = None,
    pacat_bin: str = None,
    amixer_bin: str = None,
    sleep_fn=time.sleep,
    run_fn=None,
) -> dict:
    """Unsuspend PipeWire speaker sink, silently re-prime pcm0p, and verify/heal AW882xx PLL lock."""
    if not state_file.is_file():
        return {"restored": False, "reason": "no_state_file"}
    try:
        data = json.loads(state_file.read_text())
    except (OSError, ValueError, TypeError):
        state_file.unlink(missing_ok=True)
        return {"restored": False, "reason": "corrupt_state_file"}

    sink = str(data.get("sink") or SPEAKER_SINK_NAME)
    uids = [int(u) for u in data.get("uids", []) if str(u).isdigit()]
    if not uids:
        uids = _discover_pulse_uids(user_run_root)

    pactl = pactl_bin or shutil.which("pactl") or "/usr/bin/pactl"
    pacat = pacat_bin or shutil.which("pacat") or "/usr/bin/pacat"
    unsuspended_uids = []

    def _prime_uid(uid: int):
        try:
            _run_as_user(
                uid,
                [
                    pacat,
                    "-p",
                    f"--device={sink}",
                    "--rate=48000",
                    "--format=s16le",
                    "--channels=2",
                ],
                user_run_root=user_run_root,
                input_bytes=SILENCE_PRIMER_BYTES,
                timeout=4.0,
                run_fn=run_fn,
            )
        except (OSError, subprocess.SubprocessError):
            pass

    for uid in uids:
        if not (user_run_root / str(uid) / "pulse" / "native").exists():
            continue
        ok = False
        for attempt in range(3):
            try:
                proc = _run_as_user(
                    uid,
                    [pactl, "suspend-sink", sink, "0"],
                    user_run_root=user_run_root,
                    timeout=2.5,
                    run_fn=run_fn,
                )
                if proc.returncode == 0:
                    ok = True
                    break
            except (OSError, subprocess.SubprocessError):
                pass
            if attempt < 2:
                sleep_fn(0.3)
        if not ok:
            continue
        unsuspended_uids.append(uid)
        if _read_pcm0p_state(pcm0p_status_path) != "RUNNING":
            _prime_uid(uid)
            sleep_fn(0.25)
            if _read_pcm0p_state(pcm0p_status_path) != "RUNNING":
                sleep_fn(0.35)
                _prime_uid(uid)
                sleep_fn(0.25)

    pcm_state = _read_pcm0p_state(pcm0p_status_path)
    locked_cnt = total_cnt = healed_cnt = 0
    if verify_aw882xx and pcm_state == "RUNNING":
        locked_cnt, total_cnt, healed_cnt = heal_aw882xx_amps(
            sysfs_root=sysfs_root,
            max_rounds=3,
            amixer_bin=amixer_bin,
            sleep_fn=sleep_fn,
            run_fn=run_fn,
        )
        # Fallback: if any amp still failed lock after per-amp switch retries, cycle sink once.
        if total_cnt > 0 and locked_cnt < total_cnt and unsuspended_uids:
            uid = unsuspended_uids[0]
            try:
                _run_as_user(
                    uid,
                    [pactl, "suspend-sink", sink, "1"],
                    user_run_root=user_run_root,
                    timeout=2.0,
                    run_fn=run_fn,
                )
                sleep_fn(0.2)
                _run_as_user(
                    uid,
                    [pactl, "suspend-sink", sink, "0"],
                    user_run_root=user_run_root,
                    timeout=2.0,
                    run_fn=run_fn,
                )
            except (OSError, subprocess.SubprocessError):
                pass
            _prime_uid(uid)
            sleep_fn(0.25)
            locked_cnt, total_cnt, extra_healed = heal_aw882xx_amps(
                sysfs_root=sysfs_root,
                max_rounds=2,
                amixer_bin=amixer_bin,
                sleep_fn=sleep_fn,
                run_fn=run_fn,
            )
            healed_cnt += extra_healed
            pcm_state = _read_pcm0p_state(pcm0p_status_path)

    state_file.unlink(missing_ok=True)
    summary = {
        "restored": bool(unsuspended_uids),
        "uids": unsuspended_uids,
        "pcm0p": pcm_state,
        "aw882xx_locked": locked_cnt,
        "aw882xx_total": total_cnt,
        "healed": healed_cnt,
    }
    print(
        f"tb-powerd: speaker restore done uids={unsuspended_uids} pcm0p={pcm_state} "
        f"aw882xx_locked={locked_cnt}/{total_cnt} healed={healed_cnt}",
        flush=True,
    )
    return summary


class TBPowerDaemon:
    def __init__(
        self,
        dry_run: bool = False,
        config_path: Path = CONFIG_PATH,
        system_bus=None,
        run_dir: Path = RUN_DIR,
        user_run_root: Path = USER_RUN_ROOT,
        sysfs_root: Path = SYSFS_ROOT,
        pcm0p_status_path: Path = PCM0P_STATUS_PATH,
    ):
        self.dry_run = dry_run
        self.cfg = PowerConfig(config_path)
        self.run_dir = Path(run_dir)
        self.user_run_root = Path(user_run_root)
        self.sysfs_root = Path(sysfs_root)
        self.pcm0p_status_path = Path(pcm0p_status_path)
        self.state_file = self.run_dir / "state.json"
        self.keep_awake_file = self.run_dir / "keep-awake"
        self.bt_resume_state_file = self.run_dir / "bt-resume-state.json"
        self.audio_resume_state_file = self.run_dir / "audio-resume-state.json"
        self.state = State.ACTIVE
        self.last_transition_ts = time.time()
        self.last_resume_mono = 0.0
        self.last_pogo_change_mono = float("-inf")
        self.power_pressed = False
        self.ignore_release = False
        self.pogo_connected = self._read_text(POGO_CONNECT)
        self.lid_closed = False
        self.suspend_timer_id = None
        self.resume_timer_id = None
        self.retry_count = 0
        self.last_error = ""
        self.bt_proc = None
        self.audio_proc = None
        self.sleep_delay_fd = None
        self.system_bus = (
            system_bus
            if system_bus is not None
            else Gio.bus_get_sync(Gio.BusType.SYSTEM, None)
        )
        self.io_watches = []

    @staticmethod
    def _read_text(path: Path, default: str = "") -> str:
        try:
            return path.read_text().strip()
        except OSError:
            return default

    def on_battery(self) -> bool:
        return self._read_text(BATTERY_STATUS) == "Discharging"

    # AC_RESIDENT_PATCH_V1
    def ac_online(self) -> bool:
        usb_online = self._read_text(USB_ONLINE_PATH)
        if usb_online == "1":
            return True
        if usb_online == "0":
            return False
        return self._read_text(BATTERY_STATUS) in ("Charging", "Full", "Not charging")

    def ac_resident_active(self) -> bool:
        return self.cfg.ac_suspend == 0 and self.ac_online()

    def dp_connected(self) -> bool:
        return self._read_text(DP_STATUS) == "connected"

    def keep_awake_active(self) -> bool:
        if self.keep_awake_file.exists():
            return True
        return any(Path("/run/user").glob("*/tb-powerd-keep-awake"))

    def set_state(self, new_state: State, reason: str = ""):
        if self.state != new_state:
            print(f"tb-powerd: {self.state.value} -> {new_state.value} ({reason})", flush=True)
        self.state = new_state
        self.last_transition_ts = time.time()
        self._write_state_file(reason)

    def _write_state_file(self, reason: str = ""):
        if self.dry_run:
            return
        try:
            self.run_dir.mkdir(parents=True, exist_ok=True)
            data = {
                "version": "2.5",
                "state": self.state.value,
                "reason": reason,
                "on_battery": self.on_battery(),
                "ac_resident": self.ac_resident_active(),
                "dp_connected": self.dp_connected(),
                "lid_closed": self.lid_closed,
                "keep_awake": self.keep_awake_active(),
                "sleep_delay_inhibitor": self.sleep_delay_fd is not None,
                "standby_policy": {
                    "bt_power_off_on_battery_suspend": self.cfg.bt_power_off_on_battery_suspend,
                    "quiesce_pipewire_speaker_on_suspend": self.cfg.quiesce_pipewire_speaker_on_suspend,
                    "verify_aw882xx_on_resume": self.cfg.verify_aw882xx_on_resume,
                    "collapse_soundwire_audio": self.cfg.collapse_soundwire_audio,
                    "mask_mhi0_wakeup": self.cfg.mask_mhi0_wakeup,
                    "quiesce_adsp_sensors": self.cfg.quiesce_adsp_sensors,
                },
                "retry_count": self.retry_count,
                "last_error": self.last_error,
                "updated_at": self.last_transition_ts,
            }
            tmp = self.run_dir / ".state.json.tmp"
            tmp.write_text(json.dumps(data, indent=2))
            os.replace(tmp, self.state_file)
        except OSError as exc:
            print(f"tb-powerd: failed to write state file: {exc}", flush=True)

    def _acquire_sleep_delay_fd(self):
        """Acquire a logind 'delay' sleep inhibitor (never blocks suspend)."""
        if self.dry_run or self.sleep_delay_fd is not None or self.system_bus is None:
            return
        try:
            res, fd_list = self.system_bus.call_with_unix_fd_list_sync(
                "org.freedesktop.login1",
                "/org/freedesktop/login1",
                "org.freedesktop.login1.Manager",
                "Inhibit",
                GLib.Variant(
                    "(ssss)",
                    (
                        "sleep",
                        "tb-powerd",
                        "Quiesce battery standby radios before s2idle",
                        "delay",
                    ),
                ),
                GLib.VariantType.new("(h)"),
                Gio.DBusCallFlags.NONE,
                2000,
                None,
                None,
            )
            if fd_list is not None:
                fd_idx = int(res.unpack()[0])
                self.sleep_delay_fd = fd_list.get(fd_idx)
        except (GLib.Error, OSError, AttributeError, ValueError, TypeError) as exc:
            print(f"tb-powerd: sleep delay inhibitor unavailable: {exc}", flush=True)

    def _release_sleep_delay_fd(self):
        fd = self.sleep_delay_fd
        self.sleep_delay_fd = None
        if fd is not None:
            try:
                os.close(fd)
            except OSError:
                pass

    def _bt_is_unblocked(self) -> bool:
        """Return True if any Bluetooth rfkill node is unblocked (soft=0, hard=0)."""
        if not RFKILL_ROOT.is_dir():
            return False
        for node in sorted(RFKILL_ROOT.glob("rfkill*")):
            if self._read_text(node / "type") == "bluetooth":
                if self._read_text(node / "soft") == "0" and self._read_text(node / "hard") == "0":
                    return True
        return False

    def _get_connected_bt_macs(self) -> list:
        try:
            proc = subprocess.run(
                ["/usr/bin/bluetoothctl", "devices", "Connected"],
                capture_output=True,
                text=True,
                timeout=2,
                check=False,
            )
            if proc.returncode != 0:
                return []
            raw = []
            for line in proc.stdout.splitlines():
                parts = line.split()
                if len(parts) >= 2 and parts[0] == "Device":
                    raw.append(parts[1])
            return _valid_macs(raw)
        except (OSError, subprocess.SubprocessError):
            return []

    def _quiesce_bt_for_battery_sleep(self):
        """Power off WCN7850 Bluetooth on battery suspend via rfkill -> qca_power_off."""
        if not self.cfg.bt_power_off_on_battery_suspend:
            return
        if not self.on_battery() or self.ac_online():
            return
        if not self._bt_is_unblocked():
            if self.bt_resume_state_file.is_file():
                print(
                    "tb-powerd: battery pre-sleep BT still sleep-blocked from prior cycle, preserving resume state",
                    flush=True,
                )
            else:
                print("tb-powerd: battery pre-sleep BT already blocked by user, skipping", flush=True)
            return
        t0 = time.monotonic()
        macs = self._get_connected_bt_macs()
        if self.dry_run:
            print(
                f"tb-powerd: [dry-run] would rfkill block bluetooth (macs={macs})",
                flush=True,
            )
            return
        try:
            self.run_dir.mkdir(parents=True, exist_ok=True)
            payload = {"unblock": True, "macs": macs, "ts": time.time()}
            tmp = self.run_dir / ".bt-resume-state.json.tmp"
            tmp.write_text(json.dumps(payload))
            os.replace(tmp, self.bt_resume_state_file)
            subprocess.run(
                ["/usr/sbin/rfkill", "block", "bluetooth"],
                timeout=3,
                check=False,
            )
            deadline = time.monotonic() + 0.8
            while time.monotonic() < deadline and self._bt_is_unblocked():
                time.sleep(0.05)
            elapsed_ms = int((time.monotonic() - t0) * 1000)
            blocked = not self._bt_is_unblocked()
            print(
                f"tb-powerd: battery pre-sleep BT power-off blocked={blocked} macs={len(macs)} elapsed={elapsed_ms}ms",
                flush=True,
            )
        except (OSError, subprocess.SubprocessError) as exc:
            print(f"tb-powerd: battery pre-sleep BT power-off error: {exc}", flush=True)

    def _quiesce_speaker_for_sleep(self):
        """Suspend PipeWire's always-open speaker sink before s2idle so pcm0p closes."""
        if not self.cfg.quiesce_pipewire_speaker_on_suspend:
            return
        t0 = time.monotonic()
        uids = _discover_pulse_uids(self.user_run_root)
        if not uids:
            return
        pactl = shutil.which("pactl") or "/usr/bin/pactl"
        active_uids = []
        for uid in uids:
            st = _sink_state_for_uid(
                uid,
                sink_name=SPEAKER_SINK_NAME,
                user_run_root=self.user_run_root,
                pactl_bin=pactl,
            )
            if st is not None and st != "SUSPENDED":
                active_uids.append(uid)

        if not active_uids:
            if self.audio_resume_state_file.is_file():
                print(
                    "tb-powerd: pre-sleep speaker still sleep-suspended from prior cycle, preserving resume state",
                    flush=True,
                )
            return

        if self.dry_run:
            print(
                f"tb-powerd: [dry-run] would suspend PipeWire sink {SPEAKER_SINK_NAME} for uids={active_uids}",
                flush=True,
            )
            return

        try:
            self.run_dir.mkdir(parents=True, exist_ok=True)
            merged_uids = list(active_uids)
            if self.audio_resume_state_file.is_file():
                try:
                    prev = json.loads(self.audio_resume_state_file.read_text())
                    for u in prev.get("uids", []):
                        if int(u) not in merged_uids:
                            merged_uids.append(int(u))
                except (OSError, ValueError, TypeError):
                    pass
            payload = {"uids": merged_uids, "sink": SPEAKER_SINK_NAME, "ts": time.time()}
            tmp = self.run_dir / ".audio-resume-state.json.tmp"
            tmp.write_text(json.dumps(payload))
            os.replace(tmp, self.audio_resume_state_file)

            for uid in active_uids:
                _run_as_user(
                    uid,
                    [pactl, "suspend-sink", SPEAKER_SINK_NAME, "1"],
                    user_run_root=self.user_run_root,
                    timeout=2.0,
                )

            deadline = time.monotonic() + 0.6
            while time.monotonic() < deadline and _read_pcm0p_state(self.pcm0p_status_path) != "closed":
                time.sleep(0.05)

            pcm_state = _read_pcm0p_state(self.pcm0p_status_path)
            aw_list = read_aw882xx_status(self.sysfs_root)
            aw_stopped = sum(1 for a in aw_list if a["stopped"])
            elapsed_ms = int((time.monotonic() - t0) * 1000)
            print(
                f"tb-powerd: pre-sleep speaker quiesce uids={active_uids} pcm0p={pcm_state} "
                f"aw_stopped={aw_stopped}/{len(aw_list)} elapsed={elapsed_ms}ms",
                flush=True,
            )
        except (OSError, subprocess.SubprocessError) as exc:
            print(f"tb-powerd: pre-sleep speaker quiesce error: {exc}", flush=True)

    def has_sleep_block_inhibitor(self) -> bool:
        try:
            res = self.system_bus.call_sync(
                "org.freedesktop.login1",
                "/org/freedesktop/login1",
                "org.freedesktop.login1.Manager",
                "ListInhibitors",
                None,
                GLib.VariantType.new("(a(ssssuu))"),
                Gio.DBusCallFlags.NONE,
                2000,
                None,
            )
            for what, who, why, mode, _uid, _pid in res.unpack()[0]:
                if mode == "block" and "sleep" in what.split(":"):
                    print(f"tb-powerd: sleep blocked by inhibitor: {who} ({why})", flush=True)
                    return True
        except GLib.Error as exc:
            print(f"tb-powerd: ListInhibitors failed: {exc}", flush=True)
        return False

    def cancel_suspend_timer(self):
        if self.suspend_timer_id is not None:
            GLib.source_remove(self.suspend_timer_id)
            self.suspend_timer_id = None

    def cancel_resume_timer(self):
        if self.resume_timer_id is not None:
            GLib.source_remove(self.resume_timer_id)
            self.resume_timer_id = None

    def schedule_suspend(self, delay_sec: int, reason: str):
        self.cancel_suspend_timer()
        if self.state in (State.SUSPENDING, State.SUSPENDED):
            return
        if self.ac_resident_active():
            print(f"tb-powerd: AC resident mode active (ac_suspend_sec=0), ignoring suspend ({reason})", flush=True)
            return
        if self.keep_awake_active():
            print(f"tb-powerd: keep-awake active, ignoring suspend ({reason})", flush=True)
            return
        if self.lid_closed and self.dp_connected() and not self.cfg.dp_lid_suspend:
            print("tb-powerd: DP external monitor connected, clamshell mode active", flush=True)
            return
        print(f"tb-powerd: scheduling suspend in {delay_sec}s ({reason})", flush=True)
        self.suspend_timer_id = GLib.timeout_add_seconds(
            max(1, delay_sec), self._execute_suspend, reason
        )

    def _execute_suspend(self, reason: str) -> bool:
        self.suspend_timer_id = None
        if self.state in (State.SUSPENDING, State.SUSPENDED, State.ERROR):
            return False
        if reason == "power_key" and (self._pogo_changed() or
                (self._read_text(Path("/sys/module/nvt_36xxx/parameters/panel_active")) == "Y" and
                 self._read_text(Path("/sys/class/backlight/sy7758-backlight/bl_power")) == "0" and
                 self._read_text(Path("/sys/class/backlight/sy7758-backlight/brightness")) not in ("", "0"))):
            self._cancel_key_sleep("keyboard changed or screen back on")
            return False
        if (time.monotonic() - self.last_resume_mono) < self.cfg.resume_cooldown:
            print("tb-powerd: in resume cooldown, skipping suspend", flush=True)
            return False
        if self.ac_resident_active():
            self._cancel_key_sleep("AC resident mode active")
            return False
        if self.keep_awake_active() or self.has_sleep_block_inhibitor():
            self._cancel_key_sleep("sleep inhibited")
            return False
        self.set_state(State.SUSPENDING, reason)
        if self.dry_run:
            print(f"tb-powerd: [dry-run] would call logind Suspend(False) ({reason})", flush=True)
            self.set_state(State.ACTIVE, "dry-run complete")
            return False
        try:
            self.system_bus.call_sync(
                "org.freedesktop.login1",
                "/org/freedesktop/login1",
                "org.freedesktop.login1.Manager",
                "Suspend",
                GLib.Variant("(b)", (False,)),
                None,
                Gio.DBusCallFlags.NONE,
                5000,
                None,
            )
            self.retry_count = 0
        except GLib.Error as exc:
            self.retry_count += 1
            self.last_error = str(exc)
            print(f"tb-powerd: Suspend failed ({self.retry_count}/{self.cfg.max_retries}): {exc}", flush=True)
            if self.retry_count >= self.cfg.max_retries:
                self.set_state(State.ERROR, f"max retries exceeded: {exc}")
                GLib.timeout_add_seconds(self.cfg.error_backoff, self._recover_from_error)
            else:
                self.set_state(State.ACTIVE, "suspend failed")
        return False

    def _recover_from_error(self) -> bool:
        self.retry_count = 0
        self.set_state(State.ACTIVE, "error backoff expired")
        return False

    def on_prepare_for_sleep(self, _conn, _sender, _path, _iface, _signal, params):
        going_to_sleep = bool(params.unpack()[0])
        if going_to_sleep:
            try:
                self.power_pressed = False
                self.cancel_suspend_timer()
                self.cancel_resume_timer()
                if self.bt_proc and self.bt_proc.poll() is None:
                    self.bt_proc.terminate()
                    self.bt_proc = None
                if self.audio_proc and self.audio_proc.poll() is None:
                    self.audio_proc.terminate()
                    self.audio_proc = None
                self._quiesce_bt_for_battery_sleep()
                self._quiesce_speaker_for_sleep()
                self.set_state(State.SUSPENDED, "PrepareForSleep(true)")
            finally:
                # ALWAYS release delay inhibitor so suspend is never stalled.
                self._release_sleep_delay_fd()
        else:
            self.last_resume_mono = time.monotonic()
            self._acquire_sleep_delay_fd()
            self.cancel_resume_timer()
            self.set_state(State.RESUMING, "PrepareForSleep(false)")
            self.resume_timer_id = GLib.timeout_add_seconds(2, self._finish_resume)

    def _finish_resume(self) -> bool:
        self.resume_timer_id = None
        if self.state == State.RESUMING:
            self.set_state(State.ACTIVE, "resume settled")
            self._async_reconnect_bt()
            self._async_restore_speaker()
        return False

    def _async_restore_speaker(self):
        if not self.audio_resume_state_file.is_file():
            return
        if self.dry_run:
            print(
                f"tb-powerd: [dry-run] would async restore speaker from {self.audio_resume_state_file}",
                flush=True,
            )
            return
        cmd = [
            sys.executable,
            "-I",
            str(Path(__file__).resolve()),
            "--restore-speaker",
            str(self.audio_resume_state_file),
        ]
        if not self.cfg.verify_aw882xx_on_resume:
            cmd.append("--no-verify-aw882xx")
        try:
            self.audio_proc = subprocess.Popen(cmd, start_new_session=True)
            print("tb-powerd: launched async speaker restore & AW882xx PLL check", flush=True)
        except OSError as exc:
            print(f"tb-powerd: failed to launch async speaker restore: {exc}", flush=True)

    def _async_reconnect_bt(self):
        unblock = False
        macs = []
        if self.bt_resume_state_file.is_file():
            try:
                data = json.loads(self.bt_resume_state_file.read_text())
                unblock = bool(data.get("unblock", False))
                macs.extend(data.get("macs", []))
            except (OSError, ValueError, TypeError):
                unblock = True
            self.bt_resume_state_file.unlink(missing_ok=True)
        if BT_HOOK_RECONNECT_FILE.is_file():
            try:
                macs.extend(BT_HOOK_RECONNECT_FILE.read_text().splitlines())
            except OSError:
                pass
            BT_HOOK_RECONNECT_FILE.unlink(missing_ok=True)
        macs = _valid_macs(macs)
        if not unblock and not macs:
            return
        if self.dry_run:
            print(
                f"tb-powerd: [dry-run] would async restore BT unblock={unblock} macs={macs}",
                flush=True,
            )
            return
        script = r"""
unblock="$1"
shift
if [ "$unblock" = "1" ]; then
  /usr/sbin/rfkill unblock bluetooth >/dev/null 2>&1 || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    timeout 3 /usr/bin/bluetoothctl power on >/dev/null 2>&1 || true
    if timeout 3 /usr/bin/bluetoothctl show 2>/dev/null | grep -q "Powered: yes"; then
      break
    fi
    sleep 0.5
  done
fi
if [ "$#" -gt 0 ]; then
  sleep 1
  for m in "$@"; do
    timeout 5 /usr/bin/bluetoothctl connect "$m" >/dev/null 2>&1 || true
  done
fi
"""
        try:
            self.bt_proc = subprocess.Popen(
                ["/bin/bash", "-c", script, "tb-bt-restore", "1" if unblock else "0", *macs],
                start_new_session=True,
            )
            print(
                f"tb-powerd: launched async BT restore unblock={unblock} macs={len(macs)}",
                flush=True,
            )
        except OSError as exc:
            print(f"tb-powerd: failed to launch async BT restore: {exc}", flush=True)

    def _lock_active_sessions(self):
        try:
            subprocess.run(["loginctl", "lock-sessions"], timeout=3, check=False)
        except OSError:
            pass

    def _cancel_key_sleep(self, reason):
        self.cancel_suspend_timer()
        if self.state == State.LOCKED:
            self.set_state(State.ACTIVE, reason)
        print("tb-powerd: cancel key suspend:", reason, flush=True)

    def _pogo_changed(self):
        current = self._read_text(POGO_CONNECT)
        if current != self.pogo_connected:
            self.pogo_connected = current
            self.last_pogo_change_mono = time.monotonic()
            print("tb-powerd: pogo transition", current, flush=True)
        return time.monotonic() - self.last_pogo_change_mono < self.cfg.pogo_grace

    def _key_event(self, value):
        if value == 1:
            self.power_pressed = True
            self.ignore_release = self.state == State.LOCKED or (
                self._read_text(Path("/sys/module/nvt_36xxx/parameters/panel_active")) == "N"
                or self._read_text(Path("/sys/class/backlight/sy7758-backlight/bl_power")) == "4")
            self.pogo_connected = self._read_text(POGO_CONNECT)
            if self.ignore_release:
                self._cancel_key_sleep("power key while locked or display off")
            return
        if value != 0 or not self.power_pressed:
            return
        self.power_pressed = False
        if self.ignore_release or self._pogo_changed():
            return
        if time.monotonic() - self.last_resume_mono < self.cfg.resume_cooldown:
            return
        if self.state in (State.ACTIVE, State.IDLE):
            self.set_state(State.LOCKED, "power key")
            self._lock_active_sessions()
            self.schedule_suspend(self.cfg.power_key_delay, "power_key")
            if self.suspend_timer_id is None:
                inhibit_reason = (
                    "suspend inhibited (AC resident)"
                    if self.ac_resident_active()
                    else "suspend inhibited"
                )
                self.set_state(State.ACTIVE, inhibit_reason)

    def _lid_event(self, closed):
        if closed == self.lid_closed:
            return
        self.lid_closed = closed
        self.last_pogo_change_mono = time.monotonic()
        if self.suspend_timer_id is not None or self.state == State.LOCKED:
            self._cancel_key_sleep("Hall transition during power key delay")
        print("tb-powerd: Hall transition", closed, flush=True)

    def _on_evdev_event(self, source, _condition, dev_name: str):
        try:
            data = os.read(source.unix_get_fd(), EV_STRUCT.size * 16)
        except OSError:
            return True
        for off in range(0, len(data) - (len(data) % EV_STRUCT.size), EV_STRUCT.size):
            _sec, _usec, ev_type, code, value = EV_STRUCT.unpack_from(data, off)
            if ev_type == EV_KEY and code == KEY_POWER:
                self._key_event(value)
            elif ev_type == EV_SW and code == SW_LID:
                self._lid_event(value == 1)
        return True

    def attach_evdev_listeners(self):
        for name_file in sorted(glob.glob("/sys/class/input/event*/device/name")):
            dev_name = self._read_text(Path(name_file))
            if dev_name not in ("pmic_pwrkey", "gpio-keys"):
                continue
            ev_node = f"/dev/input/{Path(name_file).parent.parent.name}"
            try:
                fd = os.open(ev_node, os.O_RDONLY | os.O_NONBLOCK)
                chan = GLib.IOChannel.unix_new(fd)
                watch_id = GLib.io_add_watch(
                    chan, GLib.PRIORITY_DEFAULT, GLib.IOCondition.IN, self._on_evdev_event, dev_name
                )
                self.io_watches.append(watch_id)
                print(f"tb-powerd: listening on {ev_node} ({dev_name})", flush=True)
            except OSError as exc:
                print(f"tb-powerd: cannot open {ev_node} ({dev_name}): {exc}", flush=True)

    def run(self):
        self.system_bus.signal_subscribe(
            "org.freedesktop.login1",
            "org.freedesktop.login1.Manager",
            "PrepareForSleep",
            "/org/freedesktop/login1",
            None,
            Gio.DBusSignalFlags.NONE,
            self.on_prepare_for_sleep,
        )
        self._acquire_sleep_delay_fd()
        # Recover BT / speaker if a previous daemon instance exited while sleep-quiesced.
        if self.bt_resume_state_file.is_file():
            self._async_reconnect_bt()
        if self.audio_resume_state_file.is_file():
            self._async_restore_speaker()
        self.attach_evdev_listeners()
        self.set_state(State.ACTIVE, "daemon started")
        loop = GLib.MainLoop()

        def _on_stop(*_):
            loop.quit()
            return False

        add_sig = GLibUnix.signal_add if GLibUnix is not None else GLib.unix_signal_add
        add_sig(GLib.PRIORITY_DEFAULT, signal.SIGTERM, _on_stop)
        add_sig(GLib.PRIORITY_DEFAULT, signal.SIGINT, _on_stop)
        try:
            loop.run()
        finally:
            self._release_sleep_delay_fd()


def main():
    if "--restore-speaker" in sys.argv:
        idx = sys.argv.index("--restore-speaker")
        state_path = (
            Path(sys.argv[idx + 1])
            if idx + 1 < len(sys.argv) and not sys.argv[idx + 1].startswith("--")
            else AUDIO_RESUME_STATE_FILE
        )
        verify_aw = "--no-verify-aw882xx" not in sys.argv
        restore_speaker_from_state(state_path, verify_aw882xx=verify_aw)
        return
    dry_run = "--dry-run" in sys.argv
    daemon = TBPowerDaemon(dry_run=dry_run)
    if "--once" in sys.argv:
        daemon.set_state(State.ACTIVE, "once-check")
        print(json.dumps({
            "version": "2.5",
            "state": daemon.state.value,
            "on_battery": daemon.on_battery(),
            "ac_resident": daemon.ac_resident_active(),
            "dp_connected": daemon.dp_connected(),
            "keep_awake": daemon.keep_awake_active(),
            "bt_power_off_on_battery_suspend": daemon.cfg.bt_power_off_on_battery_suspend,
            "quiesce_pipewire_speaker_on_suspend": daemon.cfg.quiesce_pipewire_speaker_on_suspend,
            "verify_aw882xx_on_resume": daemon.cfg.verify_aw882xx_on_resume,
            "collapse_soundwire_audio": daemon.cfg.collapse_soundwire_audio,
            "mask_mhi0_wakeup": daemon.cfg.mask_mhi0_wakeup,
            "quiesce_adsp_sensors": daemon.cfg.quiesce_adsp_sensors,
        }))
        return
    daemon.run()


if __name__ == "__main__":
    main()
