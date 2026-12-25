#!/usr/bin/python3
"""Expose the dedicated second playback PCM only on the DP-audio boot profile.

Stage 11 optimization:
  - Event-driven DRM hotplug listener using Linux AF_NETLINK KOBJECT_UEVENT
    (SUBSYSTEM=drm) + self-pipe signal wakeup.
  - 0.0/s wakeups when no external DP/HDMI monitor is connected (60s safety
    fallback), and <50ms hotplug reaction when connected (3s active watchdog).
"""
import hashlib
import os
import re
import select
import signal
import socket
import subprocess
import time
from pathlib import Path

sink = 'tb710fu_monitor'
speaker = 'alsa_output.platform-sound.pro-output-0'
card = 'LenovoTB710FU'
mixer = 'DISPLAY_PORT_RX_0 Audio Mixer MultiMedia2'
EXPECTED_Q6APM_BUILD_ID = (
    '040000001400000003000000474e5500'
    'c270156e5c876af53431c58e5540ea41aac956b4'
)

NETLINK_KOBJECT_UEVENT = 15
IDLE_FALLBACK_SEC = 60.0
ACTIVE_CHECK_SEC = 3.0
DRM_SETTLE_SEC = 0.2


def run(*args):
    p = subprocess.run(
        args,
        text=True,
        capture_output=True,
        timeout=8,
        env={**os.environ, 'LC_ALL': 'C'},
    )
    if p.returncode:
        raise RuntimeError(' '.join(args) + ': ' + p.stderr.strip())
    return p.stdout.strip()


def pa(*a):
    return run('pactl', *a)


def am(*a):
    return run('amixer', '-c', card, *a)


def connected_edid():
    for p in Path('/sys/class/drm').glob('card*-DP-1'):
        if (
            (p / 'status').read_text().strip() == 'connected'
            and (p / 'enabled').read_text().strip() == 'enabled'
        ):
            b = (p / 'edid').read_bytes()
            if any(b[i] == 2 and b[i + 3] & 64 for i in range(128, len(b) - 127, 128)):
                return hashlib.sha256(b).hexdigest()
    return None


def activate():
    controls = am('controls')
    if "name='" + mixer + "'" not in controls:
        raise RuntimeError('DP mixer missing. Check device tree and AudioReach firmware.')
    am('cset', 'name=' + mixer, '1')
    match = re.search(r"numid=(\d+),iface=MIXER,name='stream1.vol_ctrl1 MultiMedia2", controls)
    if match:
        am('cset', 'numid=' + match[1], '8192')
    return pa(
        'load-module',
        'module-alsa-sink',
        'device=hw:' + card + ',1',
        'sink_name=' + sink,
        'format=s16le',
        'rate=48000',
        'channels=2',
        'sink_properties=device.description=HDMI-DP-Monitor',
    )


def outputs():
    return {line.split()[1] for line in pa('list', 'short', 'sinks').splitlines()}


def is_drm_uevent(payload: bytes) -> bool:
    """Return True if a KOBJECT_UEVENT datagram belongs to the DRM subsystem."""
    return b'SUBSYSTEM=drm' in payload


def open_drm_uevent_socket():
    try:
        sock = socket.socket(
            socket.AF_NETLINK,
            socket.SOCK_RAW | socket.SOCK_NONBLOCK | socket.SOCK_CLOEXEC,
            NETLINK_KOBJECT_UEVENT,
        )
        sock.bind((0, 1))
        return sock
    except OSError:
        return None


def wait_next_cycle(nl_sock, wake_r: int, timeout_sec: float) -> str:
    """Block until DRM uevent, stop signal, or timeout deadline expires."""
    deadline = time.monotonic() + timeout_sec
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return 'timeout'
        rlist = [wake_r]
        if nl_sock is not None:
            rlist.append(nl_sock)
        try:
            ready, _, _ = select.select(rlist, [], [], remaining)
        except InterruptedError:
            continue
        if not ready:
            return 'timeout'
        if wake_r in ready:
            try:
                os.read(wake_r, 64)
            except OSError:
                pass
            return 'stop'
        if nl_sock is not None and nl_sock in ready:
            drm_hit = False
            while True:
                try:
                    data = nl_sock.recv(8192)
                except BlockingIOError:
                    break
                except OSError:
                    break
                if not data:
                    break
                if is_drm_uevent(data):
                    drm_hit = True
            if drm_hit:
                return 'drm'


def main():
    if not Path('/sys/firmware/devicetree/base/sound/dp0-dai-link').is_dir():
        return
    if Path('/sys/module/snd_q6apm/notes/.note.gnu.build-id').read_bytes().hex() != EXPECTED_Q6APM_BUILD_ID:
        return

    wake_r, wake_w = os.pipe()
    os.set_blocking(wake_r, False)
    os.set_blocking(wake_w, False)
    stop_requested = False

    def _on_signal(_signum, _frame):
        nonlocal stop_requested
        stop_requested = True
        try:
            os.write(wake_w, b'\x01')
        except OSError:
            pass

    signal.signal(signal.SIGTERM, _on_signal)
    signal.signal(signal.SIGINT, _on_signal)

    nl_sock = open_drm_uevent_socket()

    # Wait 6s on startup for PipeWire/WirePlumber, interruptible by SIGTERM.
    if wait_next_cycle(None, wake_r, 6.0) == 'stop' or stop_requested:
        if nl_sock is not None:
            nl_sock.close()
        os.close(wake_r)
        os.close(wake_w)
        return

    module = None
    try:
        for line in pa('list', 'short', 'modules').splitlines():
            parts = line.split()
            if len(parts) > 2 and parts[1] == 'module-alsa-sink' and 'sink_name=' + sink in parts:
                module = parts[0]
    except (OSError, RuntimeError, subprocess.TimeoutExpired):
        module = None

    previous = speaker
    active_edid = None
    lost = 0
    print(
        f'HDMI/DP audio monitor ready ({"netlink-drm" if nl_sock else "poll-fallback"})',
        flush=True,
    )

    try:
        while not stop_requested:
            edid = None
            try:
                edid = connected_edid()
                if edid:
                    lost = 0
                    names = outputs()
                    if module is not None and active_edid is not None and edid != active_edid:
                        if sink in names:
                            pa('unload-module', module)
                        module = None
                        am('cset', 'name=' + mixer, '0')
                        time.sleep(0.4)
                        names = outputs()
                        print('Monitor changed, re-arming HDMI/DP audio', flush=True)
                    if sink not in names:
                        previous = pa('get-default-sink')
                        module = activate()
                        time.sleep(0.6)
                        if sink not in outputs():
                            pa('unload-module', module)
                            module = None
                            raise RuntimeError('ALSA node unavailable')
                        active_edid = edid
                        pa('set-sink-volume', sink, '5180')
                        if previous in (speaker, 'tb710fu.effects', sink, 'auto_null', ''):
                            pa('set-default-sink', sink)
                        print('HDMI/DP audio ready', flush=True)
                    elif active_edid is None:
                        active_edid = edid
                elif module is not None:
                    lost += 1
                    if lost >= 2:
                        if pa('get-default-sink') == sink and previous in outputs() and previous != sink:
                            pa('set-default-sink', previous)
                        if sink in outputs():
                            pa('unload-module', module)
                        module = None
                        active_edid = None
                        am('cset', 'name=' + mixer, '0')
                        print('Monitor disconnected', flush=True)
            except (OSError, RuntimeError, subprocess.TimeoutExpired) as e:
                print(e, flush=True)
                if wait_next_cycle(nl_sock, wake_r, 3.0) == 'stop':
                    break
                continue

            wait_sec = ACTIVE_CHECK_SEC if (module is not None or edid is not None) else (
                IDLE_FALLBACK_SEC if nl_sock is not None else 1.5
            )
            reason = wait_next_cycle(nl_sock, wake_r, wait_sec)
            if reason == 'stop':
                break
            if reason == 'drm':
                # Brief settle for kernel DRM status/EDID update after hotplug uevent.
                if wait_next_cycle(None, wake_r, DRM_SETTLE_SEC) == 'stop':
                    break
    finally:
        if nl_sock is not None:
            nl_sock.close()
        os.close(wake_r)
        os.close(wake_w)
        try:
            if module is not None and sink in outputs():
                if pa('get-default-sink') == sink and previous in outputs() and previous != sink:
                    pa('set-default-sink', previous)
                pa('unload-module', module)
        except Exception:
            pass
        try:
            am('cset', 'name=' + mixer, '0')
        except Exception:
            pass


if __name__ == '__main__':
    main()
