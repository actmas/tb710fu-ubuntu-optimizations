# TB710FU Ubuntu Optimizations

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Device](https://img.shields.io/badge/Device-Lenovo%20Xiaoxin%20Pad%20Pro%20GT%20(TB710FU)-red)](#target-hardware)
[![OS](https://img.shields.io/badge/OS-Ubuntu%2026.04%20LTS%20ARM64-E95420)](#target-hardware)

**English** | **[简体中文](README.zh-CN.md)**

A complete, modular, production-tested open-source optimization suite for running **Ubuntu 26.04 LTS (ARM64 / GNOME 50 Wayland)** on the **Lenovo Xiaoxin Pad Pro GT (`TB710FU`, Qualcomm SM8650)**.

Covers the full **Wave 1–18 + Stage 2–16 + Power V2.5** hardware unlock and stability baseline — zero stock `/boot/Image` or `kernel/*.ko` overwrites, strict adherence to all [7 Hardware Red Lines](docs/HARDWARE_RED_LINES.md), and one-command rollback on every module.

---

## Target Hardware

| Component | Specification |
| :--- | :--- |
| **Device** | Lenovo Xiaoxin Pad Pro GT (`TB710FU` / `lenovo,tb710fu`) |
| **SoC** | Qualcomm 6-core SM8650 (`soc_id=696`, rev `2.0`): `1× Cortex-A520 (cpu0)` + `4× Cortex-A720 (cpu2,3,4,6)` + `1× Cortex-X4 (cpu7)` (`cpu1`/`cpu5` fused off) |
| **GPU / NPU / VPU** | Adreno 750 (`FD750` / Turnip Vulkan / OpenCL 3.0 Rusticl) + Hexagon 45 TOPS CDSP NPU + Qualcomm Iris VA-API Decode & Encode |
| **Display & Audio** | 11.1" `3200×2000` 144 Hz Dual-DSI (`NT36532`) + USB-C DP Alt-Mode + 4× AW882xx Speakers + WCD9395 Hi-Fi Analog DAC |
| **Wireless / Storage** | Qualcomm WCN7850 Wi-Fi 7 + Bluetooth 5.4 BLE/LE Audio / UFS 4.0 (`1d84000.ufshc`) / 10 GB RAM |
| **Verified Baseline** | Ubuntu 26.04.1 LTS (`Resolute Raccoon`), Kernel `7.2.6-tb710fu-20261124`, GNOME Shell 50 (Wayland) |

---

## Measured Highlights

| Area | Before | After | Impact |
| :--- | :--- | :--- | :--- |
| **Adreno 750 GPU & Iris VPU** | `glmark2 986–1053`, Chrome white blocks (`#16656`/`#16387`), no HW encode | **`glmark2 1742`** (`+76.7%`), 0 Chrome artifacts, 4K VA-API decode **& encode**, OpenCL 3.0 & Hexagon 45 TOPS NPU | **-22% CPU** vs Zink; native Wayland HW screen recorder (`tb-hw-record`) |
| **6-Core SM8650 Thermal & Turbo** | `apps_rsc 3,249/s`, single-core `schedutil` MAX-freq lock, `uclamp_min_rt=1024` | `apps_rsc 239/s` (**-92.6%**), tuned `ondemand` + `uclamp_min_rt=0`, **Cortex-X4 3.302 GHz turbo** on AC | **-16 to -17 °C** core temp; full idle downclock + uncapped peak burst |
| **Zero-Polling System Daemons** | ~446k/day timer polls, `iio-sensor-proxy 61.3/s`, 50s RTKit boot stall | **15/15 daemons at `0.00/s`**, ADSP `ipcc_0` **`-98.6%`**, `@pipewire RTPRIO=88`, 0ms shutdown | Zero background wakeups; eliminates 50s login & 90s shutdown stalls |
| **Unified Power V2.5 & Offline Charger** | `350–550 mW` `s2idle` drain; USB-C plug boots full desktop | Full PipeWire speaker/AW882xx + SoundWire + ADSP SSC + WCN7850 BT sleep collapse; `/dev/fb0` offline charger | Unblocks ADSP island & `AOSD/CXSD` with **0 ms** wake delay |
| **WCN7850 Wi-Fi 7 & BLE 5.4** | World `00` regdom (`no IR`), STA+AP `-71` 4s freeze, no BLE/ISO | Persistent `CN` + 6 GHz 320 MHz guard, 6-insn `ath12k` STA+AP patch, dual-channel Wi-Fi 6/7 hotspot, BLE 5.4 + LE Audio + AAC | Full 23/30 dBm 5 GHz AP beacons, zero `wiphy_lock` freezes, 35+ extra `.ko` modules |
| **USB-C Multi-Function Ecosystem** | Missing `ipheth`/`rndis_host`, single gadget mode | 4-way mutex USB-C hub: NAT/Host, MTP/ISO/Serial, **5 Gbps 3.2K Portable Display**, **Driverless UAC2/UVC AV Dock**, **BIOS HID/Macro Pad**, **USB/IP** | Turns one USB-C port into a complete studio, travel display, and dev bench |
| **Audio, Cameras & Desktop Cockpit** | 19 bogus camera nodes, no analog headset, scattered CLIs | WCD9395 Hi-Fi analog headset, WebRTC AEC mic, 180° quad-speaker L/R swap, AirPlay 2, ROC 40ms lossless speaker, 3 clean cameras + AF, **GTK4 `tb-hardware-hub`** | One-stop desktop control center with 20-point system health audit |

---

## 12 Modular Packages

| Module | Description | Requires `sudo` | Rollback |
| :--- | :--- | :---: | :---: |
| [`01-gpu-and-video/`](01-gpu-and-video/README.md) | Mesa 26.3.3+ A750 patches, Chrome white-block fix + VA-API decode/encode, `tb710fu-gpu-guard`, Adreno OpenCL 3.0, Hexagon 45 TOPS CDSP NPU, `tb-hw-encode`, `tb-hw-record`, `tb-gpu-top`, YouTube 4K fixes | User (`vaapi/`, `opencl-and-compute/`, `streaming/` use `sudo`) | Yes |
| [`02-core-tuning/`](02-core-tuning/README.md) | 6-core SM8650 `power-policy.py` (single-core `ondemand` + X4 3.30 GHz), `tuned-ppd`, 6 GiB ZSTD ZRAM, `earlyoom`, UFS `none+256K`, `@pipewire` RT, zero-polling daemons, PMIC charge protection + USB-PD reverse power bank, AES-LUKS2 `tb-vault`, gamepad `uaccess`, Wave 18 timer fix | Yes | Yes |
| [`03-power-management/`](03-power-management/README.md) | Unified Power Management **V2.5** (`tb-powerd`, `tb-powerctl`, `tb-power-v2-sleep` full AW882xx/SoundWire/ADSP/BT collapse + `qcom_stats`) + unified suspend/resume guard `95-tb710fu-opt-resume` | Yes | Yes |
| [`04-offline-charger/`](04-offline-charger/README.md) | PMK8550 PON FIFO + PM8550B `USB_CHARGER` offline charging mode with `/dev/fb0` battery UI (~15 ms bypass on normal boot) | Yes | Yes |
| [`05-display-and-dp-audio/`](05-display-and-dp-audio/README.md) | USB-C DP/HDMI audio (DTS/DTB + AudioReach `.bin` + Netlink watcher), `tb-display-rate` (144/120/60 Hz + XWayland scaling), Wave 18 3-way display guard + battery adaptive refresh, `tb-auto-rotate`, DDC/CI `tb-ext-brightness`, GDM logout black-screen fix | DP audio / GDM / DDC udev: Yes; Daemons: User | Yes |
| [`06-pogo-keyboard/`](06-pogo-keyboard/README.md) | Lenovo Pogo GPIO137 `s2idle` fix, Stage 7 Netlink zero-polling F1–F9 media hotkey remap, Stage 13 zero-polling Hall cover with DP-1 guard, screen-off Pogo power unbind | Yes | Yes |
| [`07-usb-network/`](07-usb-network/README.md) | `rndis_host.ko`/`ipheth.ko`, 4-way mutex multi-mode USB-C hub (NAT/Host/MTP/ISO/Serial + `tb-usb-net@local`), 5 Gbps 3.2K Portable Display, Driverless UAC2/UVC AV Dock, Driverless HID Touchpad & BIOS Macro Pad, Wave 18 USB/IP passthrough | Yes | Yes |
| [`08-onscreen-keyboard/`](08-onscreen-keyboard/README.md) | Upgraded GJS-OSK (GNOME Shell 45–51) with automatic window avoidance, Pogo fold-aware physical keyboard policy, Stage 11 zero idle polling & GJS unit tests | No | Yes |
| [`09-kernel-modules/`](09-kernel-modules/README.md) | Out-of-tree builders for 35+ missing modules (BBR/FQ/CAKE/WireGuard/ZRAM-ZSTD/ksmbd/CIFS/F2FS/dm-crypt/USB-IP/Gadgets/Gamepads + `qcom_q6v5` 5 Hz IRQ fix), Bluetooth 5.4 BLE + LE Audio (`btqca` dynamic BD_ADDR), `tb_wifi_regdom_sync.ko`, and Wave 13 6-insn `ath12k.ko` STA+AP patcher | Yes | Yes |
| [`10-wireless-and-networking/`](10-wireless-and-networking/README.md) | Wi-Fi 6/7 VHT blacklist unlock, Dual-Channel Concurrent Hotspot + Wi-Fi 7 channel scanner (`tb-wifi-ap`, `tb-wifi-ap-gui`, `tb-wifi-ap@local`), hardened in-kernel SMB3 (`tb-lan-share`), TCP BBR+FQ, WoWLAN, on-demand GNOME RDP (`tb-rdp`), iPhone Interop Hub (`tb-iphone-hub`/`drop`/`usb`) | Yes | Yes |
| [`11-audio-bluetooth-camera/`](11-audio-bluetooth-camera/README.md) | WCD9395 USB-C passive analog headset Hi-Fi DAC (independent DTB + zero-polling jack daemon), PipeWire 1.6.2 Bluetooth AAC plugin + HQ BlueZ + `tb-bt-speaker`, WebRTC AEC mic, 180° quad-speaker L/R swap, AirPlay 2 (`tb-airplay`), PipeWire ROC 40 ms lossless speaker (`tb-net-audio`), clean 3-camera labels + VCM AF (`tb-cam-focus`) + PM8550 flash recovery | Yes | Yes |
| [`12-desktop-control-center/`](12-desktop-control-center/README.md) | Unified GTK4/Libadwaita **TB710FU Hardware Control Center** (`tb-hardware-hub`) with 20-point system health audit + portable `.desktop` menu launchers | No | Yes |

---

## Quick Start

> **Warning**: Read [`docs/HARDWARE_RED_LINES.md`](docs/HARDWARE_RED_LINES.md) before applying system changes. Install modules incrementally and verify after each step.

```bash
git clone https://github.com/actmas/tb710fu-ubuntu-optimizations.git
cd tb710fu-ubuntu-optimizations

# 1. Core tuning, boot speedup, 6 GiB ZRAM, zero-polling daemons, battery charge protection & USB-PD
sudo bash 02-core-tuning/apply-boot-and-memory.sh
sudo bash 02-core-tuning/setup-power-profiles.sh
sudo bash 02-core-tuning/fix-adsp-battery-boot.sh
sudo bash 02-core-tuning/zero-polling-daemons/install-zero-polling.sh
sudo bash 02-core-tuning/battery-charge-and-pd/install-charge-and-pd.sh
sudo bash 02-core-tuning/storage-and-security/install-storage-and-gamepads.sh
sudo bash 02-core-tuning/apply-snap-and-timers.sh

# 2. Unified Power Management V2.5 + Suspend/Resume Guard + Offline Charger
bash 03-power-management/scripts/install.sh --dry-run
sudo bash 03-power-management/scripts/install.sh
sudo bash 03-power-management/scripts/install-opt-resume-hook.sh
sudo bash 04-offline-charger/install.sh

# 3. Out-of-tree Kernel Modules, BLE 5.4, Persistent CN Regdom & ath12k STA+AP Patch
sudo bash 09-kernel-modules/build-extra-modules.sh --install
sudo bash 09-kernel-modules/build-bluetooth-ble.sh --install
sudo bash 09-kernel-modules/wifi-regdom/install-wifi-regdom.sh
sudo bash 09-kernel-modules/ath12k-ap-patch/apply-ath12k-patch.sh

# 4. GPU, 4K VA-API Decode/Encode, OpenCL 3.0 & Hexagon CDSP NPU
sudo bash 01-gpu-and-video/vaapi/install-vaapi.sh
bash 01-gpu-and-video/apply.sh
sudo bash 01-gpu-and-video/opencl-and-compute/install-compute-media.sh

# 5. Display Guard, Refresh-Rate Switcher, DP Audio, Pogo Keyboard & GJS-OSK
bash 05-display-and-dp-audio/display-stability/install-display-guard.sh
sudo bash 05-display-and-dp-audio/display-stability/install-display-guard.sh --install-ddc-udev
sudo bash 05-display-and-dp-audio/display-stability/fix-gdm-logout-blackscreen.sh
sudo bash 05-display-and-dp-audio/dp-audio/setup-dp-audio.sh
sudo bash 06-pogo-keyboard/fix-pogo-suspend.sh
sudo bash 06-pogo-keyboard/setup-pogo-fn-remap.sh
sudo bash 06-pogo-keyboard/setup-pogo-display-power.sh
bash 08-onscreen-keyboard/install.sh

# 6. USB-C Ecosystem, Wireless/Hotspot/SMB3/iPhone Hub, Audio/BT/Cameras & Control Center
sudo bash 07-usb-network/install-prebuilt-modules.sh
sudo bash 07-usb-network/setup-usb-network-switcher.sh
sudo bash 10-wireless-and-networking/install-wireless-suite.sh
sudo bash 11-audio-bluetooth-camera/install-audio-bt-camera.sh
sudo bash 11-audio-bluetooth-camera/wcd9395-analog-headset/install-wcd-headset.sh
bash 12-desktop-control-center/install-desktop-apps.sh
```

---

## Automated Offline Tests

```bash
# Power V2.5 daemon & mock-sysfs sleep-hook verification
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

- Original code, scripts, daemons, GTK4 desktop tools, and documentation are licensed under the **[MIT License](LICENSE)**.
- Third-party patches, kernel modules, device-tree binaries, PipeWire AAC plugin, and GJS-OSK derivative follow their respective upstream licenses — see **[THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md)**.
- **Disclaimer**: Hardware-level tuning (DTB, firmware topology, out-of-tree kernel modules, sysfs power controls, systemd hooks) is provided "as is". Always verify `uname -r` and keep a backup boot entry before modifying `/boot` or `/lib/firmware`.
