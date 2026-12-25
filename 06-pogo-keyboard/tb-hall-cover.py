#!/usr/bin/python3
"""Handle the TB710FU cover for the active local graphical session (Stage 13 event-driven).

Stage 13 upgrades:
  - Replaces 1 Hz polling loop (86,400 wakeups/day + <1s attach race window) with
    select() multiplexing GPIO 66 edge events (gpiod fd) + Linux AF_NETLINK
    KOBJECT_UEVENT (instant Pogo keyboard attach/detach notification) + self-pipe
    signal wakeup + 60s safety sweep (0.00/s idle wakeups).
  - Preserves exact Hall debounce (0.80s close / 0.15s open), 6s Pogo attach grace
    suppression, and Hardware Red Line #4 external DP PowerSaveMode guard.
"""
from datetime import timedelta
import os
from pathlib import Path
import select
import signal
import socket
import subprocess
import sys
import time
import gpiod
from gpiod.line import Direction, Edge, Value

sys.path.insert(0, '/usr/local/lib')
from tb710fu_session import active_user, user_command

CHIP = '/dev/gpiochip0'
LINE = 66
POGO_CONNECT = Path('/sys/bus/platform/devices/pogo-keyboard/kb_connect_status')

CLOSE_DEBOUNCE_SEC = 0.80
OPEN_DEBOUNCE_SEC = 0.15
POGO_ATTACH_GRACE_SEC = 6.0
SAFETY_SWEEP_SEC = 60.0
NETLINK_KOBJECT_UEVENT = 15


def read_pogo_connect(path: Path = POGO_CONNECT):
    try:
        return path.read_text().strip()
    except OSError:
        return None


def open_uevent_socket():
    """Open non-blocking AF_NETLINK KOBJECT_UEVENT socket for instant pogo uevents."""
    try:
        sock = socket.socket(
            socket.AF_NETLINK,
            socket.SOCK_DGRAM | socket.SOCK_NONBLOCK | socket.SOCK_CLOEXEC,
            NETLINK_KOBJECT_UEVENT,
        )
        sock.bind((0, 1))  # KERNEL_GROUP = 1
        return sock
    except OSError:
        return None


def is_pogo_uevent(raw: bytes) -> bool:
    """Return True if a kernel uevent packet relates to pogo-keyboard / input / platform."""
    lower = raw.lower()
    return (
        b'pogo' in lower
        or b'lenovo_keyboard' in lower
        or b'subsystem=input' in lower
        or b'subsystem=serio' in lower
    )


def run_as(user, command):
    return subprocess.run(
        user_command(user, command),
        timeout=5,
        check=True,
        text=True,
        capture_output=True,
    )


def external_dp_connected():
    for status in Path('/sys/class/drm').glob('card*-DP-*/status'):
        try:
            if status.read_text().strip() == 'connected':
                return True
        except OSError:
            pass
    return False


def cover_event(closed):
    user = active_user()
    if user is None:
        print('no active graphical user; cover event skipped', flush=True)
        return
    try:
        if closed:
            state = run_as(user, [
                'busctl', '--user', 'call', 'org.gnome.ScreenSaver',
                '/org/gnome/ScreenSaver', 'org.gnome.ScreenSaver', 'GetActive',
            ]).stdout.strip()
            if state != 'b true':
                run_as(user, [
                    'busctl', '--user', 'call', 'org.gnome.ScreenSaver',
                    '/org/gnome/ScreenSaver', 'org.gnome.ScreenSaver', 'Lock',
                ])
        # Hardware Red Line #4: NEVER trigger Mutter PowerSaveMode 3->0 while external DP is connected
        if not external_dp_connected():
            mode = '3' if closed else '0'
            run_as(user, [
                'busctl', '--user', 'set-property', 'org.gnome.Mutter.DisplayConfig',
                '/org/gnome/Mutter/DisplayConfig', 'org.gnome.Mutter.DisplayConfig',
                'PowerSaveMode', 'i', mode,
            ])
        else:
            print('external DP connected; skipping Mutter PowerSaveMode toggle (Red Line #4)', flush=True)
        run_as(user, ['/usr/local/bin/tb-backlight-power', 'off' if closed else 'on'])
        print('cover closed' if closed else 'cover opened', flush=True)
    except (OSError, subprocess.SubprocessError) as exc:
        print(f'cover action failed: {exc}', flush=True)


def main():
    stop_flag = [False]
    wake_r, wake_w = os.pipe()
    os.set_blocking(wake_r, False)
    os.set_blocking(wake_w, False)
    prev_wakeup_fd = signal.set_wakeup_fd(wake_w, warn_on_full_buffer=False)

    def _on_stop(*_):
        stop_flag[0] = True

    signal.signal(signal.SIGTERM, _on_stop)
    signal.signal(signal.SIGINT, _on_stop)

    uevent_sock = open_uevent_socket()
    settings = gpiod.LineSettings(direction=Direction.INPUT, edge_detection=Edge.BOTH)
    last_pogo = read_pogo_connect()
    last_pogo_attach_ts = 0.0

    def update_pogo_state():
        nonlocal last_pogo, last_pogo_attach_ts
        cur = read_pogo_connect()
        if cur is not None:
            if last_pogo == '0' and cur == '1':
                last_pogo_attach_ts = time.monotonic()
                print('pogo keyboard attached (0 -> 1); suppressing cover-close for 6s', flush=True)
            last_pogo = cur

    try:
        with gpiod.request_lines(CHIP, consumer='tb710fu-cover-hall', config={LINE: settings}) as req:
            last_closed = (req.get_value(LINE) == Value.INACTIVE)
            gpio_fd = req.fd
            print(
                f'monitoring GPIO 66; low=closed, high=open '
                f'(initial closed={last_closed}, netlink={"on" if uevent_sock else "off"})',
                flush=True,
            )
            while not stop_flag[0]:
                read_fds = [wake_r, gpio_fd]
                if uevent_sock is not None:
                    read_fds.append(uevent_sock)
                timeout = SAFETY_SWEEP_SEC if uevent_sock is not None else 5.0
                try:
                    ready, _, _ = select.select(read_fds, [], [], timeout)
                except InterruptedError:
                    continue

                if wake_r in ready:
                    try:
                        os.read(wake_r, 64)
                    except BlockingIOError:
                        pass
                    if stop_flag[0]:
                        break

                if uevent_sock is not None and uevent_sock in ready:
                    pogo_hit = False
                    while True:
                        try:
                            pkt = uevent_sock.recv(8192)
                        except BlockingIOError:
                            break
                        except OSError:
                            break
                        if not pkt:
                            break
                        if is_pogo_uevent(pkt):
                            pogo_hit = True
                    if pogo_hit:
                        update_pogo_state()

                if gpio_fd not in ready:
                    # Periodic 60s safety sweep (or uevent-only wake)
                    if not ready:
                        update_pogo_state()
                    continue

                req.read_edge_events()
                pogo_before = read_pogo_connect()
                update_pogo_state()

                # Drain fast bounces; require longer sustained low before treating as cover-closed.
                initial_closed = (req.get_value(LINE) == Value.INACTIVE)
                debounce = CLOSE_DEBOUNCE_SEC if initial_closed else OPEN_DEBOUNCE_SEC
                deadline = time.monotonic() + debounce
                while not stop_flag[0] and time.monotonic() < deadline:
                    rem = max(0.0, deadline - time.monotonic())
                    if req.wait_edge_events(timedelta(seconds=min(rem, 0.1))):
                        req.read_edge_events()
                    update_pogo_state()

                if stop_flag[0]:
                    break

                closed = (req.get_value(LINE) == Value.INACTIVE)
                pogo_after = read_pogo_connect()
                update_pogo_state()

                if closed == last_closed:
                    continue

                if closed:
                    recently_attached = (time.monotonic() - last_pogo_attach_ts) < POGO_ATTACH_GRACE_SEC
                    pogo_changed_during_bounce = (
                        pogo_before is not None and pogo_after is not None and pogo_before != pogo_after
                    )
                    if recently_attached or pogo_changed_during_bounce:
                        print(
                            f'ignoring cover-closed pulse during pogo attach '
                            f'(before={pogo_before}, after={pogo_after})',
                            flush=True,
                        )
                        continue

                last_closed = closed
                cover_event(closed)
    finally:
        if uevent_sock is not None:
            uevent_sock.close()
        signal.set_wakeup_fd(prev_wakeup_fd)
        os.close(wake_r)
        os.close(wake_w)


if __name__ == '__main__':
    main()
