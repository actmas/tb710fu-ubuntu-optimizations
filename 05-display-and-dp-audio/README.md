# 05 — Display Refresh-Rate Suite, External Display Stability & USB-C DP / HDMI Audio

## A. USB-C DisplayPort / HDMI Monitor Audio (`dp-audio/`)

Enables external monitor audio over USB-C DP / HDMI without modifying `/boot/Image`:
- **Device Tree**: `sm8650-lenovo-tb710fu-dp-audio.dtb` (+ `.dts` source & overlay) adds `dp0-dai-link`.
- **AudioReach Topology**: `Lenovo-TB710FU-tplg-dp.bin` (16-bit) & `Lenovo-TB710FU-tplg-dp-24bit.bin` (24-bit) add `DISPLAY_PORT_RX_0`.
- **Zero-Polling Monitor Audio Watcher**: `tb710fu-monitor-audio-v4.py` uses `AF_NETLINK` DRM hotplug events (`0.00/s` idle).

```bash
sudo bash dp-audio/setup-dp-audio.sh           # or --24bit / --rollback
```

## B. Refresh-Rate Coordination, Auto-Rotate, DDC/CI & GDM Stability (`display-stability/`)

- **`tb-display-rate`**: Switch internal panel between `144 Hz` / `120 Hz` / `60 Hz` and toggle Mutter `xwayland-native-scaling` sharp rendering, storing preference in `~/.config/tb710fu-display-rate.json`.
- **`tb-external-display-guard.py` + `tb710fu-adaptive-refresh.py` (Wave 18 3-way sync)**: Respects user's 144/120/60 Hz preference (locking 60 Hz never snaps back to 120 Hz), drops to 60 Hz only on battery idle (Stage 15 fixes idle-watch spam on AC/DP), and strictly enforces `DSI-1 ≤ 120 Hz` when external DP-1 is attached (preventing SM8650 NT36532 MDP FIFO underflow).
- **`tb-auto-rotate.py`**: Accelerometer rotation fallback when an external pointer is connected; releases `ClaimAccelerometer` when orientation-lock is enabled (`0.00/s` idle, `try/finally` clean shutdown).
- **`tb-ext-brightness` + `65-tb710fu-ddc-i2c.rules`**: External monitor hardware brightness via DDC/CI over USB-C DP AUX I2C.
- **`fix-gdm-logout-blackscreen.sh`**: Syncs safe `monitors.xml` to GDM and prevents dual-display DPMS `3 → 0` underflow on logout.

```bash
# User-level display daemons (all configured with TimeoutStopSec=5)
bash display-stability/install-display-guard.sh

# System-level DDC/CI udev rules & GDM logout blackscreen fix
sudo bash display-stability/install-display-guard.sh --install-ddc-udev
sudo bash display-stability/fix-gdm-logout-blackscreen.sh
```
