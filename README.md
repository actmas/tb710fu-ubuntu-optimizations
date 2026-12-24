# TB710FU Ubuntu Optimizations

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Device](https://img.shields.io/badge/Device-Lenovo%20Xiaoxin%20Pad%20Pro%20GT%20(TB710FU)-red)](#target-hardware)
[![OS](https://img.shields.io/badge/OS-Ubuntu%2026.04%20LTS%20ARM64-E95420)](#target-hardware)

**English** | **[简体中文](README.zh-CN.md)**

A modular, production-tested open-source optimization suite for running **Ubuntu 26.04 LTS (ARM64 / GNOME Wayland)** on the **Lenovo Xiaoxin Pad Pro GT (`TB710FU`, Qualcomm SM8650)**.

Every module is self-contained, preserves strict SM8650 hardware safety invariants, and includes automated backups and one-command rollback scripts.

---

## Target Hardware

| Component | Specification |
| :--- | :--- |
| **Device** | Lenovo Xiaoxin Pad Pro GT (`TB710FU` / `lenovo,tb710fu`) |
| **SoC** | Qualcomm 6-core SM8650 (`soc_id=696`, rev `2.0`): `1× Cortex-A520 (cpu0)` + `4× Cortex-A720 (cpu2,3,4,6)` + `1× Cortex-X4 (cpu7)` (`cpu1`/`cpu5` fused off) |
| **GPU / Video** | Adreno 750 (`CHIP_ID=0xffff43051401`, Freedreno `FD750` / Turnip Vulkan) + Qualcomm Iris VPU (`qcom_drv_video.so`) |
| **Display** | 11.1" `3200×2000` 144 Hz Dual-DSI (`NT36532`) + USB-C DisplayPort Alt-Mode |
| **Wireless / Storage** | Qualcomm WCN7850 Wi-Fi 7 + Bluetooth / UFS 4.0 (`1d84000.ufshc`) / 10 GB RAM |
| **Verified Baseline** | Ubuntu 26.04.1 LTS (`Resolute Raccoon`), Kernel `7.2.6-tb710fu-20261124`, GNOME Shell 50 (Wayland) |

---

## Measured Highlights

| Optimization Area | Before (Stock / Early Config) | After | Impact |
| :--- | :--- | :--- | :--- |
| **Adreno 750 GPU (`glmark2` offscreen)** | `986` (Mutter cap) / `1053` (Chrome `noubwc`) | **`1742`** (`shading`: `1064 → 2551 FPS`) | **+76.7% / +65.4%**, 0 Chrome white-block pixels (fixes Mesa `#16656` & `#16387`) |
| **4K Hardware Video Decode** | Software fallback / Zink overhead | Native Freedreno `FD750` + Zero-Copy VA-API | 4K H.264/HEVC/VP9 HW decode, **-22% CPU** vs Zink |
| **6-Core SM8650 IRQ & Thermal Tuning** | `apps_rsc` `3,249 IRQ/s`, `%sy 18.9%` | `apps_rsc` **`239 IRQ/s` (-92.6%)**, `%sy 4.7%` | **-16 to -17 °C** core temp drop, `IPI0 -81%`, UFS idles to `100 MHz` |
| **Standby Power (`tb-powerd` V2.4)** | `~350–550 mW` (`1.05–1.61%/h`) | Collapses SoundWire/LPASS + ADSP SSC + WCN7850 BT (`qca_power_off`) + `mhi0` | Unblocks ADSP island & `AOSD/CXSD` deep sleep with **0 ms** wake delay |
| **Offline Charging Mode** | Plugging USB-C while powered off boots full desktop | Dedicated `/dev/fb0` low-power charging mode (`~15 ms` bypass on normal boot) | Short-press battery UI, long-press (`≥1.5s`) boots desktop in `~2–3s`, unplug auto power-off |
| **USB-C DisplayPort / HDMI Audio** | No monitor audio sink | Full `DISPLAY_PORT_RX_0` DTB + AudioReach topology + WirePlumber | Working 16-bit / 24-bit DP/HDMI monitor audio + safe backup boot entry |
| **USB Dual-Mode Tethering** | Missing `ipheth` & `rndis_host`, manual USB role switches | Out-of-tree `.ko` modules + GNOME Shell 50 Quick Settings toggle | 1-click switch between USB Gadget NCM Share (NAT) & Host (iPhone/Android/USB NIC) |
| **On-Screen Keyboard (GJS-OSK)** | Overlaps bottom input fields; pops up when Pogo/BT keyboard attached | Window avoidance + Pogo fold-aware / USB / BT keyboard policy | Automatic window shifting + zero spurious popups + landscape split toggle |

---

## Repository Modules

| Module | Description | Requires `sudo` | Rollback |
| :--- | :--- | :---: | :---: |
| [`01-gpu-and-video/`](01-gpu-and-video/README.md) | Mesa 26.3.3+ A750 patches, Chrome white-block root fix, `tb710fu-gpu-guard`, Qualcomm VA-API 4K decode, YouTube 4K TCP & fullscreen fix | User-level (`vaapi/` & `streaming/` use `sudo`) | Yes (`rollback.sh`) |
| [`02-core-tuning/`](02-core-tuning/README.md) | 6-core SM8650 `power-policy.py`, `tuned-ppd` 3-mode profiles, 6 GiB `lzo-rle` ZRAM, `earlyoom`, boot speedup, ADSP/battery boot recovery, optional pen disable & `nftables` SSH guard | Yes | Yes (`rollback-*.sh`) |
| [`03-power-management/`](03-power-management/README.md) | Unified Power Management V2.4 (`tb-powerd`, `tb-powerctl`, `tb-power-v2-sleep`), Standby Deep Collapse & `qcom_stats` telemetry | Yes | Yes (`scripts/rollback.sh`) |
| [`04-offline-charger/`](04-offline-charger/README.md) | PMK8550 PON FIFO + PM8550B `USB_CHARGER` offline charging mode with `/dev/fb0` battery UI | Yes | Yes (`uninstall.sh`) |
| [`05-display-and-dp-audio/`](05-display-and-dp-audio/README.md) | DisplayPort/HDMI audio (DTS/DTB + AudioReach `.bin` + WirePlumber), external display refresh guard & GDM logout black-screen fix | DP audio & GDM: Yes; Guard: User | Yes (`--rollback`) |
| [`06-pogo-keyboard/`](06-pogo-keyboard/README.md) | Lenovo Pogo keyboard GPIO137 `s2idle` fix, Hall sensor attach debounce, WCN7850 post-resume Wi-Fi heal, F1–F9 media hotkey remap | Yes | Standard files |
| [`07-usb-network/`](07-usb-network/README.md) | Out-of-tree `rndis_host.ko` & `ipheth.ko` builder + prebuilt modules + NAT/Host switcher + GNOME Shell 50 Quick Settings extension (`tb-usb-net@local`) | Yes | Mode `off` / remove files |
| [`08-onscreen-keyboard/`](08-onscreen-keyboard/README.md) | Upgraded GJS-OSK (GNOME Shell 45–51) with automatic window avoidance, Pogo fold-aware keyboard policy & unit tests | No | Yes (`rollback.sh`) |

---

## Quick Start (Recommended Order)

> **Warning**: Read [`docs/HARDWARE_RED_LINES.md`](docs/HARDWARE_RED_LINES.md) first. Install only the modules you need and test after each step.

```bash
git clone https://github.com/actmas/tb710fu-ubuntu-optimizations.git
cd tb710fu-ubuntu-optimizations

# 1. Core boot speedup, 6 GiB ZRAM, THP madvise, earlyoom & 6-core SM8650 tuning
sudo bash 02-core-tuning/apply-boot-and-memory.sh
sudo bash 02-core-tuning/setup-power-profiles.sh
sudo bash 02-core-tuning/fix-adsp-battery-boot.sh
sudo bash 02-core-tuning/apply-snap-and-timers.sh

# 2. Unified Power Management V2.4 (supports --dry-run first)
bash 03-power-management/scripts/install.sh --dry-run
sudo bash 03-power-management/scripts/install.sh

# 3. Offline Charging Mode (optional, recommended)
sudo bash 04-offline-charger/install.sh

# 4. GPU & 4K VA-API Hardware Decode (see 01-gpu-and-video/README.md to build Mesa 26.3.3+)
sudo bash 01-gpu-and-video/vaapi/install-vaapi.sh
bash 01-gpu-and-video/apply.sh

# 5. External Display Stability & DP/HDMI Audio (optional)
bash 05-display-and-dp-audio/display-stability/install-display-guard.sh
sudo bash 05-display-and-dp-audio/display-stability/fix-gdm-logout-blackscreen.sh
sudo bash 05-display-and-dp-audio/dp-audio/setup-dp-audio.sh

# 6. Lenovo Pogo Keyboard Fixes (if you use the magnetic keyboard)
sudo bash 06-pogo-keyboard/fix-pogo-suspend.sh
sudo bash 06-pogo-keyboard/setup-pogo-fn-remap.sh
sudo bash 06-pogo-keyboard/setup-pogo-display-power.sh

# 7. USB Dual-Mode Network Tethering (optional)
sudo bash 07-usb-network/install-prebuilt-modules.sh   # or build-usb-net-modules.sh
sudo bash 07-usb-network/setup-usb-network-switcher.sh

# 8. Upgraded GJS On-Screen Keyboard (optional)
bash 08-onscreen-keyboard/install.sh
```

---

## Automated Tests

Offline unit tests run without modifying live system state:

```bash
# Power V2.4 daemon & mock-sysfs sleep-hook verification
python3 03-power-management/scripts/test_standby_v24.py

# Offline charger read-only hardware log & framebuffer self-test
python3 04-offline-charger/tb_charger_mode.py selftest

# GJS-OSK window avoidance & physical keyboard policy tests
MUTTER_TYPELIB=$(find /usr/lib -maxdepth 3 -type d -name 'mutter-*' 2>/dev/null | head -n 1)
GI_TYPELIB_PATH="$MUTTER_TYPELIB" gjs -m 08-onscreen-keyboard/tests/test_avoidance.mjs
GI_TYPELIB_PATH="$MUTTER_TYPELIB" gjs -m 08-onscreen-keyboard/tests/test_keyboard_policy.mjs
```

---

## License & Disclaimer

- Original code, scripts, daemons, and documentation are licensed under the **[MIT License](LICENSE)**.
- Third-party patches, kernel modules, device-tree binaries, and the GJS-OSK derivative follow their respective upstream licenses — see **[THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md)**.
- **Disclaimer**: Hardware-level tuning (DTB, firmware topology, sysfs power controls, systemd boot hooks) is provided "as is". Always verify your kernel version (`uname -r`) and keep a backup boot entry before modifying `/boot` or `/lib/firmware`.
