#!/usr/bin/python3
"""Grant only the active local session access to the tablet's power controls (Stage 9).

Stage 9 fix over Stage 7:
  * Uses sd_login_monitor_new(NULL, ...) instead of "seat" so session transitions
    from `opening` -> `active` at GDM login wake immediately (<1ms), eliminating
    the 7x boot-time PermissionError retries on tb-gnome-power-button.service.
  * Uses a 1.0s settle sweep while waiting for an active local session or pwrkey
    device node at boot/login, then drops to 60.0s silent sd-login event wait
    (0.0/s steady-state wakeups) once steady state is established.
"""
import ctypes as C
import glob
import os
from pathlib import Path
import pwd
import select
import signal
import subprocess

sd = C.CDLL('libsystemd.so.0')
free = C.CDLL(None).free
free.argtypes = [C.c_void_p]
free.restype = None
string, uid_type = C.c_char_p, C.c_uint
sd.sd_seat_get_active.argtypes = [string, C.POINTER(string), C.POINTER(uid_type)]
sd.sd_session_get_uid.argtypes = [string, C.POINTER(uid_type)]
sd.sd_session_is_active.argtypes = [string]
for func in (sd.sd_session_get_seat, sd.sd_session_get_class, sd.sd_session_get_type):
    func.argtypes = [string, C.POINTER(string)]

sd.sd_login_monitor_new.argtypes = [string, C.POINTER(C.c_void_p)]
sd.sd_login_monitor_new.restype = C.c_int
sd.sd_login_monitor_get_fd.argtypes = [C.c_void_p]
sd.sd_login_monitor_get_fd.restype = C.c_int
sd.sd_login_monitor_flush.argtypes = [C.c_void_p]
sd.sd_login_monitor_flush.restype = C.c_int
sd.sd_login_monitor_unref.argtypes = [C.c_void_p]
sd.sd_login_monitor_unref.restype = C.c_void_p

BOOT_SETTLE_SEC = 1.0
SAFETY_SWEEP_SEC = 60.0
BACKLIGHT = Path('/sys/class/backlight/sy7758-backlight')
GESTURES = Path('/sys/bus/mipi-dsi/devices/ae94000.dsi.0/dt2w_enabled')


def field(getter, session):
    value = string()
    if getter(session, C.byref(value)) < 0:
        return None
    try:
        return value.value
    finally:
        free(value)


def seat():
    session, uid = string(), uid_type()
    if sd.sd_seat_get_active(b'seat0', C.byref(session), C.byref(uid)) < 0:
        return None
    try:
        return session.value, uid.value
    finally:
        free(session)


def active_user():
    current = seat()
    if not current or not current[0]:
        return None
    session, uid = current
    check = uid_type()
    if (sd.sd_session_get_uid(session, C.byref(check)) < 0 or check.value != uid
            or field(sd.sd_session_get_seat, session) != b'seat0'
            or field(sd.sd_session_get_class, session) != b'user'
            or field(sd.sd_session_get_type, session) not in (b'wayland', b'x11')):
        return None
    try:
        account = pwd.getpwuid(uid)
    except (KeyError, OSError, OverflowError):
        return None
    if sd.sd_session_is_active(session) != 1 or seat() != current:
        return None
    return uid, account.pw_name


def key_devices():
    return sorted(glob.glob('/dev/input/by-path/*:pwrkey-event'))


def set_key_acl(path, uid, grant):
    action = f'u:{uid}:rw' if grant else f'u:{uid}'
    subprocess.run(
        ['setfacl', '-m' if grant else '-x', action, path],
        timeout=3, check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
    )


def open_login_monitor():
    """Monitor ALL sd-login categories (seat + session + uid) for instant login handoff."""
    mon = C.c_void_p()
    if sd.sd_login_monitor_new(None, C.byref(mon)) < 0 or not mon:
        return None, -1
    fd = sd.sd_login_monitor_get_fd(mon)
    if fd < 0:
        sd.sd_login_monitor_unref(mon)
        return None, -1
    return mon, fd


def choose_wait_timeout(uid, known_keys, has_monitor):
    if uid is None or not known_keys:
        return BOOT_SETTLE_SEC
    return SAFETY_SWEEP_SEC if has_monitor else 15.0


def sync_once(previous, known_keys):
    user = active_user()
    uid = user[0] if user else None
    keys = tuple((p, os.stat(p).st_ino) for p in key_devices() if os.path.exists(p))
    if uid != previous or keys != known_keys:
        if previous is not None:
            for path, _ in known_keys:
                if os.path.exists(path):
                    set_key_acl(path, previous, False)
        if uid is not None:
            for path, _ in keys:
                set_key_acl(path, uid, True)
        previous, known_keys = uid, keys

    attributes = [
        BACKLIGHT / 'brightness',
        BACKLIGHT / 'bl_power',
        Path('/sys/module/tb_focus_manual/parameters/position'),
    ]
    for p in attributes:
        try:
            if not p.exists():
                continue
            owner = uid if uid is not None else 0
            if p.stat().st_uid != owner:
                os.chown(p, owner, -1)
        except OSError as exc:
            print(f'backlight access: {exc}', flush=True)
    try:
        owner = uid if uid is not None else 0
        if GESTURES.exists() and GESTURES.stat().st_uid != owner:
            os.chown(GESTURES, 0, -1)
            GESTURES.write_text('0\n')
            os.chown(GESTURES, owner, -1)
    except OSError as exc:
        print(f'double tap access: {exc}', flush=True)

    return previous, known_keys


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

    mon, mon_fd = open_login_monitor()
    print(f"tb-seat-local: ready (sd_login_monitor_all={'on' if mon_fd >= 0 else 'fallback'})", flush=True)

    previous = None
    known_keys = ()
    try:
        while not stop_flag[0]:
            previous, known_keys = sync_once(previous, known_keys)
            read_fds = [wake_r] + ([mon_fd] if mon_fd >= 0 else [])
            timeout = choose_wait_timeout(previous, known_keys, mon_fd >= 0)
            try:
                ready, _, _ = select.select(read_fds, [], [], timeout)
            except InterruptedError:
                continue
            if wake_r in ready:
                try:
                    os.read(wake_r, 64)
                except BlockingIOError:
                    pass
            if mon_fd >= 0 and mon_fd in ready:
                sd.sd_login_monitor_flush(mon)
    finally:
        if mon is not None:
            sd.sd_login_monitor_unref(mon)
        signal.set_wakeup_fd(prev_wakeup_fd)
        os.close(wake_r)
        os.close(wake_w)


if __name__ == '__main__':
    main()
