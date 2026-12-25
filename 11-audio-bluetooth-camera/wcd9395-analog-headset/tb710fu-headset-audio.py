#!/usr/bin/env python3
"""TB710FU WCD9395 USB-C Analog Hi-Fi Headphone & Headset Mic auto-router (Stage 10 event-driven).

Stage 10 upgrades:
  * Blocks on the 'Lenovo-TB710FU Headset Jack' evdev fd via select() instead of
    1.0s polling + 1 Hz `pactl list short sinks` forks (~86,400 forks/day -> 0/day).
  * Instant (<50ms debounced) plug/unplug routing when paired with 70-tb710fu-headset-jack.rules.
  * Rate-limits error logging (logs once per state transition instead of spamming journald every 4s).
  * Clean SIGTERM/SIGINT wakeup pipe and guaranteed WCD9395 mixer/sink cleanup on exit.
"""
import fcntl
import os
from pathlib import Path
import re
import select
import signal
import struct
import subprocess
import time

CARD = "LenovoTB710FU"
SINK = "tb710fu_headset"
SPEAKER = "alsa_output.platform-sound.pro-output-0"
FX_SINK = "tb710fu.effects"
MIXER_WCD = "RX_CODEC_DMA_RX_0 Audio Mixer MultiMedia2"
MIXER_DP = "DISPLAY_PORT_RX_0 Audio Mixer MultiMedia2"

EV_SW = 0x05
SW_HEADPHONE_INSERT = 0x02
SW_MICROPHONE_INSERT = 0x04
EVIOCGSW_8 = 0x8008451B  # _IOR('E', 0x1b, char[8])
INPUT_EVENT_FMT = "llHHi"
INPUT_EVENT_SIZE = struct.calcsize(INPUT_EVENT_FMT)

DEBOUNCE_SEC = 0.05
ACTIVE_DP_CHECK_SEC = 5.0
RETRY_BACKOFF_SEC = 10.0


def run(*args):
    p = subprocess.run(args, text=True, capture_output=True, timeout=8, env={**os.environ, "LC_ALL": "C"})
    if p.returncode:
        raise RuntimeError(" ".join(args) + ": " + p.stderr.strip())
    return p.stdout.strip()


def pa(*args):
    return run("pactl", *args)


def am(*args):
    return run("amixer", "-c", CARD, *args)


def find_jack_event() -> Path | None:
    for p in sorted(Path("/sys/class/input").glob("input*/name")):
        try:
            if "Headset Jack" in p.read_text().strip():
                for ev in p.parent.glob("event*"):
                    dev = Path("/dev/input") / ev.name
                    if dev.exists():
                        return dev
        except OSError:
            pass
    return None


def parse_jack_switches(buf: bytes | bytearray) -> tuple[bool, bool]:
    if len(buf) < 1:
        return False, False
    hp = bool(buf[SW_HEADPHONE_INSERT // 8] & (1 << (SW_HEADPHONE_INSERT % 8)))
    mic = bool(buf[SW_MICROPHONE_INSERT // 8] & (1 << (SW_MICROPHONE_INSERT % 8)))
    return hp, mic


def read_jack_switches_fd(fd: int) -> tuple[bool, bool]:
    buf = bytearray(8)
    fcntl.ioctl(fd, EVIOCGSW_8, buf, True)
    return parse_jack_switches(buf)


def has_sw_event(raw: bytes) -> bool:
    for off in range(0, len(raw) - INPUT_EVENT_SIZE + 1, INPUT_EVENT_SIZE):
        _sec, _usec, ev_type, ev_code, _val = struct.unpack_from(INPUT_EVENT_FMT, raw, off)
        if ev_type == EV_SW and ev_code in (SW_HEADPHONE_INSERT, SW_MICROPHONE_INSERT):
            return True
    return False


def dp_audio_connected() -> bool:
    for p in Path("/sys/class/drm").glob("card*-DP-1"):
        try:
            if (p / "status").read_text().strip() == "connected" and (p / "enabled").read_text().strip() == "enabled":
                return True
        except OSError:
            pass
    return False


def outputs() -> set[str]:
    return {line.split()[1] for line in pa("list", "short", "sinks").splitlines() if len(line.split()) >= 2}


def try_sset(ctrl: str, *vals: str):
    try:
        am("sset", ctrl, *vals)
    except RuntimeError:
        pass


def try_cset(name: str, val: str):
    try:
        am("cset", f"name={name}", val)
    except RuntimeError:
        pass


def read_headphone_impedance() -> int:
    """Read WCD9395 hardware-measured headphone impedance (ohms); 0 if unavailable."""
    vals = []
    for ctrl in ("HPHL Impedance", "HPHR Impedance"):
        try:
            out = am("cget", f"name={ctrl}")
            m = re.search(r"values=(\d+)", out)
            if m and int(m.group(1)) > 0:
                vals.append(int(m.group(1)))
        except RuntimeError:
            pass
    return max(vals) if vals else 0


def configure_wcd_rx(enable: bool):
    if enable:
        try_cset(MIXER_DP, "0")
        imp = read_headphone_impedance()
        if 1 <= imp < 40:
            # Sensitive low-impedance IEMs: low-noise drive to prevent hiss
            hph_mode, hph_pcm, hph_vol = "0", "78", "14"
            tier = f"IEM-LowNoise ({imp}Ω)"
        elif imp >= 80:
            # High-impedance audiophile headphones: Class-H Hi-Fi high-gain drive
            hph_mode, hph_pcm, hph_vol = "1", "90", "20"
            tier = f"HiFi-HighImp ({imp}Ω)"
        else:
            # Standard 32-80 ohm headphones or unmeasured impedance
            hph_mode, hph_pcm, hph_vol = "1", "84", "17"
            tier = f"HiFi-Standard ({imp}Ω)" if imp else "HiFi-Standard"
        try_cset("RX HPH Mode", hph_mode)
        try_sset("RX_MACRO RX0 MUX", "AIF1_PB")
        try_sset("RX_MACRO RX1 MUX", "AIF1_PB")
        try_sset("RX_INT0_1 MIX1 INP0", "RX0")
        try_sset("RX_INT1_1 MIX1 INP0", "RX1")
        try_sset("RX_INT0 DEM MUX", "CLSH_DSM_OUT")
        try_sset("RX_INT1 DEM MUX", "CLSH_DSM_OUT")
        try_sset("HPHL_COMP", "on")
        try_sset("HPHR_COMP", "on")
        try_sset("HPHL_RDAC", "on")
        try_sset("HPHR_RDAC", "on")
        try_sset("HPHL", "on")
        try_sset("HPHR", "on")
        try_sset("HPHL Volume", hph_vol)
        try_sset("HPHR Volume", hph_vol)
        try_sset("HPH PCM", hph_pcm)
        try_cset(MIXER_WCD, "1")
        controls = am("controls")
        m = re.search(r"numid=(\d+),iface=MIXER,name='stream1\.vol_ctrl1 MultiMedia2", controls)
        if m:
            am("cset", f"numid={m.group(1)}", "8192")
        print(f"WCD9395 impedance adaptive profile: {tier}", flush=True)
    else:
        try_cset(MIXER_WCD, "0")
        try_sset("HPHL", "off")
        try_sset("HPHR", "off")
        try_sset("HPHL_RDAC", "off")
        try_sset("HPHR_RDAC", "off")


def configure_headset_mic(use_headset: bool):
    if use_headset:
        try_sset("ADC2 MUX", "CH2_AMIC2")
    else:
        try_sset("ADC2 MUX", "CH2_AMIC3")


class HeadsetRouter:
    """State-tracked WCD9395 headset router (zero pactl calls while unplugged/idle)."""

    def __init__(
        self,
        pa_fn=pa,
        outputs_fn=outputs,
        dp_connected_fn=dp_audio_connected,
        config_rx_fn=configure_wcd_rx,
        config_mic_fn=configure_headset_mic,
        sleep_fn=time.sleep,
    ):
        self.pa = pa_fn
        self.outputs = outputs_fn
        self.dp_connected = dp_connected_fn
        self.config_rx = config_rx_fn
        self.config_mic = config_mic_fn
        self.sleep = sleep_fn
        self.module_id = None
        self.sink_active = False
        self.previous = FX_SINK
        self.mic_active = False

    def cleanup_stale_on_startup(self):
        try:
            if SINK in self.outputs():
                self.sink_active = True
                self.teardown()
        except (OSError, RuntimeError, subprocess.TimeoutExpired):
            pass

    def sync(self, hp: bool, mic: bool):
        want_active = bool(hp and not self.dp_connected())
        if want_active:
            if not self.sink_active:
                names = self.outputs()
                if SINK not in names:
                    self.previous = self.pa("get-default-sink")
                    self.config_rx(True)
                    self.module_id = self.pa(
                        "load-module", "module-alsa-sink",
                        f"device=hw:{CARD},1",
                        f"sink_name={SINK}",
                        "format=s16le", "rate=48000", "channels=2",
                        "sink_properties=device.description=TB710FU_USB-C_Analog_HiFi_Headset",
                    )
                    self.sleep(0.5)
                    if SINK in self.outputs():
                        self.pa("set-sink-volume", SINK, "35%")
                        if self.previous in (SPEAKER, FX_SINK, SINK, "auto_null", ""):
                            self.pa("set-default-sink", SINK)
                        self.sink_active = True
                        print("WCD9395 USB-C analog Hi-Fi headset ready", flush=True)
                    else:
                        self.pa("unload-module", self.module_id)
                        self.module_id = None
                        self.config_rx(False)
                else:
                    self.sink_active = True
            if mic != self.mic_active:
                self.config_mic(mic)
                self.mic_active = mic
        else:
            if self.module_id is not None or self.sink_active:
                self.teardown()
            if self.mic_active:
                self.config_mic(False)
                self.mic_active = False

    def teardown(self):
        try:
            names = self.outputs()
            if self.pa("get-default-sink") == SINK and self.previous in names and self.previous != SINK:
                self.pa("set-default-sink", self.previous)
        except (OSError, RuntimeError, subprocess.TimeoutExpired):
            pass
        if self.module_id is not None:
            try:
                self.pa("unload-module", self.module_id)
            except (OSError, RuntimeError, subprocess.TimeoutExpired):
                pass
            self.module_id = None
        self.sink_active = False
        self.config_rx(False)
        print("WCD9395 USB-C analog headset disconnected", flush=True)

    def shutdown(self):
        if self.module_id is not None or self.sink_active:
            self.teardown()
        if self.mic_active:
            self.config_mic(False)
            self.mic_active = False


def drain_wakeup(wake_r: int):
    try:
        os.read(wake_r, 64)
    except BlockingIOError:
        pass


def main():
    if not Path("/sys/firmware/devicetree/base/sound/wcd-playback-dai-link").is_dir():
        return

    stop_flag = [False]
    wake_r, wake_w = os.pipe()
    os.set_blocking(wake_r, False)
    os.set_blocking(wake_w, False)
    prev_wakeup_fd = signal.set_wakeup_fd(wake_w, warn_on_full_buffer=False)

    def _on_stop(*_):
        stop_flag[0] = True

    signal.signal(signal.SIGTERM, _on_stop)
    signal.signal(signal.SIGINT, _on_stop)

    router = HeadsetRouter()
    router.cleanup_stale_on_startup()
    last_err = None
    ev_fd = None

    try:
        while not stop_flag[0]:
            dev = find_jack_event()
            if dev is None:
                err = "Headset Jack input device not found; waiting"
                if err != last_err:
                    print(err, flush=True)
                    last_err = err
                try:
                    ready, _, _ = select.select([wake_r], [], [], RETRY_BACKOFF_SEC)
                    if wake_r in ready:
                        drain_wakeup(wake_r)
                except InterruptedError:
                    pass
                continue

            try:
                ev_fd = os.open(str(dev), os.O_RDONLY | os.O_NONBLOCK | os.O_CLOEXEC)
            except OSError as exc:
                err = f"Unable to open {dev}: {exc}"
                if err != last_err:
                    print(err, flush=True)
                    last_err = err
                try:
                    ready, _, _ = select.select([wake_r], [], [], RETRY_BACKOFF_SEC)
                    if wake_r in ready:
                        drain_wakeup(wake_r)
                except InterruptedError:
                    pass
                continue

            if last_err is not None:
                last_err = None
            print(f"WCD9395 headset jack listener ready on {dev} (evdev event-driven)", flush=True)

            try:
                hp, mic = read_jack_switches_fd(ev_fd)
                router.sync(hp, mic)

                while not stop_flag[0]:
                    # Pure event wait (0.0/s wakeups) when unplugged; 5s DP coexistence check only while plugged in.
                    timeout = ACTIVE_DP_CHECK_SEC if (hp or router.sink_active) else None
                    try:
                        ready, _, _ = select.select([ev_fd, wake_r], [], [], timeout)
                    except InterruptedError:
                        continue
                    if wake_r in ready:
                        drain_wakeup(wake_r)
                        if stop_flag[0]:
                            break
                    if ev_fd in ready:
                        saw_sw = False
                        while True:
                            try:
                                chunk = os.read(ev_fd, 4096)
                            except BlockingIOError:
                                break
                            if not chunk:
                                raise OSError("evdev EOF")
                            if has_sw_event(chunk):
                                saw_sw = True
                        if saw_sw:
                            time.sleep(DEBOUNCE_SEC)
                            hp, mic = read_jack_switches_fd(ev_fd)
                            router.sync(hp, mic)
                    elif hp or router.sink_active:
                        # Periodic DP coexistence check ONLY while headset is physically plugged in
                        router.sync(hp, mic)
            except (OSError, RuntimeError, subprocess.TimeoutExpired) as exc:
                err = f"Headset listener reset ({exc})"
                if err != last_err:
                    print(err, flush=True)
                    last_err = err
            finally:
                if ev_fd is not None:
                    try:
                        os.close(ev_fd)
                    except OSError:
                        pass
                    ev_fd = None
    finally:
        router.shutdown()
        signal.set_wakeup_fd(prev_wakeup_fd)
        os.close(wake_r)
        os.close(wake_w)


if __name__ == "__main__":
    main()
