# 05 — External Display Stability & USB-C DisplayPort / HDMI Audio

## A. USB-C DisplayPort / HDMI Monitor Audio (`dp-audio/`)

Enables external monitor audio over USB-C DP / HDMI without modifying `/boot/Image`:
- **Device Tree**: `sm8650-lenovo-tb710fu-dp-audio.dtb` (source: `sm8650-lenovo-tb710fu-dp-audio.dts` & overlay `tb710fu-dp-audio.dts`) adds `dp0-dai-link` linking LPASS `MultiMedia2` to `displayport-controller@af54000`.
- **AudioReach Topology**: `Lenovo-TB710FU-tplg-dp.bin` (16-bit, default) and `Lenovo-TB710FU-tplg-dp-24bit.bin` (24-bit) add `DISPLAY_PORT_RX_0`.
- **WirePlumber + Mixer Service**: enables `alsa_output.platform-sound.pro-output-1` and sets `DISPLAY_PORT_RX_0 Audio Mixer MultiMedia2` on boot.
- **Safety**: Automatically verifies `SHA256SUMS`, backs up originals to `/var/backups/tb710fu-dp-audio`, and creates a `systemd-boot` backup entry (`Ubuntu (TB710FU - Backup DTB)`).

```bash
# Install (16-bit default; pass --24bit for 24-bit topology)
sudo bash dp-audio/setup-dp-audio.sh
sudo reboot

# Rollback anytime
sudo bash dp-audio/setup-dp-audio.sh --rollback
```

## B. External Display Guard & GDM Logout Black-Screen Fix (`display-stability/`)

- **`tb-external-display-guard.py`**: Listens to `org.gnome.Mutter.DisplayConfig` `MonitorsChanged` and automatically caps built-in `DSI-1` to `≤ 120 Hz` when an external display is connected (preventing SM8650 NT36532 dual-DSI MDP FIFO underflow), while restoring full `144 Hz` in single-screen mode.
- **`tb-display-login-restore`**: Safe single-boot DSI panel login recovery.
- **`fix-gdm-logout-blackscreen.sh`**: Syncs your safe `monitors.xml` to GDM (world-readable for dynamic greeter UIDs) and prevents `tb-display-greeter-restore` from running DPMS `3 → 0` cycling while an external monitor is attached.

```bash
# User-level display guard & login restore
bash display-stability/install-display-guard.sh

# System-level GDM logout blackscreen fix
sudo bash display-stability/fix-gdm-logout-blackscreen.sh
```
