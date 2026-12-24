# 04 — Hardware Offline Charging Mode (`tb-charger-mode`)

On Qualcomm SM8650 (Lenovo TB710FU), PM8550B triggers a hardware PON (`0x71C2 USB_CHARGER`) whenever USB-C power is connected while powered off — causing Linux to boot all the way into the full Ubuntu desktop just to charge.

`tb-charger-mode` implements a **single-unit, zero-`systemctl isolate` offline charging mode** running between `dbus-broker.service` and `basic.target`:

- **Normal Power-Button Boot (`0x0087`) or Reboot (`HARD_RESET`/`WARM_RESET`)**:
  Reads PMK8550 SDAM PON FIFO (`0x7400..0x75ff`) read-only (~7 ms) and exits `0` immediately (**~15 ms total overhead**).
- **USB Charger Boot (`0x71C2` after `SHUTDOWN 0x04`)**:
  Holds off `basic.target`, GDM, NetworkManager, Bluetooth, snapd, and desktop services while blanking the display, soft-blocking Wi-Fi/BT, and unbinding the Pogo keyboard:
  - **Short-press Power (`< 1.5s`)**: renders a clean battery percentage & charging UI directly on `/dev/fb0` for 4 seconds.
  - **Long-press Power (`≥ 1.5s`)**: restores display/radios/Pogo and exits `0` so systemd continues directly into Ubuntu Desktop in **~2–3 seconds**.
  - **Unplug USB-C (`0.8s` debounce)**: executes clean `systemctl poweroff` (stays powered off).
  - **Fail-open safety**: any unexpected error restores display and continues normal boot.

## Install, Self-Test & Uninstall

```bash
# Install & run read-only hardware PON/framebuffer self-test
sudo bash install.sh

# Temporarily bypass offline charging on next boot
sudo touch /etc/tb-charger-mode.disable

# Uninstall completely
sudo bash uninstall.sh
```
