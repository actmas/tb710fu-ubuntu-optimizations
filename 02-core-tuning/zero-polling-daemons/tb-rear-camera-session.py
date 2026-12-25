#!/usr/bin/python3
"""Recover rear-camera enumeration if session startup beat device access."""
import subprocess
import time

CAMERA_PATH = '/base/soc@0/cci@ac15000/i2c-bus@1/camera@36'


# Stage 16: true wall-clock deadline in wait_for_camera
def camera_present():
    try:
        output = subprocess.check_output(['pw-cli', 'ls', 'Node'], text=True,
                                         stderr=subprocess.DEVNULL, timeout=3)
        return 'libcamera:' + CAMERA_PATH in output
    except (OSError, subprocess.SubprocessError):
        return False


def wait_for_camera(seconds):
    deadline = time.monotonic() + max(0.0, float(seconds))
    while True:
        if camera_present():
            return True
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return False
        time.sleep(min(1.0, remaining))


def main():
    if wait_for_camera(12):
        return
    print('Rear camera not yet enumerated; restarting the session media manager.', flush=True)
    subprocess.run(['systemctl', '--user', 'try-restart', 'wireplumber.service'],
                   timeout=20, check=True)
    if not wait_for_camera(25):
        raise RuntimeError('Rear camera is still unavailable after media-manager restart')


if __name__ == '__main__':
    main()
