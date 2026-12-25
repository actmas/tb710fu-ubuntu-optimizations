# 12 — TB710FU Native Desktop Control Center (`tb-hardware-hub`)

A unified GTK4 / Libadwaita control center (`tb-hardware-hub`) plus portable GNOME application menu launchers (`.desktop`) for all TB710FU GUI tools:

- **One-stop hardware cockpit**: Battery charge protection (80%/90%/100%/cool 3A), USB-PD live wattage & 8860 mAh reverse power bank, Cortex-X4 3.30 GHz profile & thermal readout, UFS 4.0 wear/EOL & ZRAM monitor, AES-256-XTS encrypted vault, 144/120/60 Hz refresh rate & XWayland scaling toggle, Bluetooth 4-speaker mode, AirPlay 2, PipeWire ROC 40 ms lossless LAN speaker, on-demand GNOME RDP, in-kernel SMB3 share, external monitor DDC/CI brightness, and quick launchers for Wi-Fi 7 Hotspot, iPhone Hub, USB-C Display, USB-C AV Dock, USB-C HID/Macro Pad, USB/IP, and Iris Screen Recorder.
- **Built-in 20-Point System Health Audit**: Checks failed system/user units, `apt-mark hold` count, `tb710fu-gpu-guard`, Wi-Fi 7 `phy#0` `CN` regdom, WoWLAN state, WebRTC AEC mic, stereo rotation, Hexagon CDSP NPU, 3/3 cameras, `ksmbd` boot isolation, `@pipewire` RT group, Iris VA-API hardware decode/encode, `ath12k` patch status, EXT4 root error count, RDP autostart isolation, and `tb-sensor-recover.timer` health.

## Install & Rollback

```bash
# User-level install (no sudo required)
bash install-desktop-apps.sh

# Rollback
bash install-desktop-apps.sh --rollback
```
