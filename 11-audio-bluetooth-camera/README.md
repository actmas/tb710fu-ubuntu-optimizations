# 11 — Audio, WCD9395 Hi-Fi Analog Headset, Bluetooth AAC/HQ, WebRTC Mic & Cameras

## Components

| Directory | Key Files | Highlights |
| :--- | :--- | :--- |
| `wcd9395-analog-headset/` | `build_wcd_dtb.py`, `tb710fu-qmp-wcd.dts`, `tb710fu-qmp-wcd.dtb` (+ `SHA256SUMS`), `70-tb710fu-headset-jack.rules`, `tb710fu-headset-audio.py` | Unlocks WCD9395 USB-C passive analog headset Hi-Fi Class-H DAC + mic/inline controls via an **independent systemd-boot entry** (stock DTB untouched), `70-` udev rule ordering before `73-seat-late` for `uaccess`, and zero-polling `select(evdev)` auto-routing (`0.0/s` idle wakeups). |
| `bluetooth-aac-and-hq/` | PipeWire 1.6.2 AAC SPA plugin (`src/` + `libspa-codec-bluez5-aac.so` + `SHA256SUMS`), `90-tb710fu-bluez-hq.conf`, `tb-bt-speaker` | Adds **AAC** support to PipeWire BlueZ5 alongside LDAC HQ 990 kbps, aptX HD, LE Audio LC3, SBC-XQ, and **A2DP Receiver** (`tb-bt-speaker` turns the tablet into a 4-speaker Bluetooth speaker). |
| `pipewire-and-speakers/` | `60-tb710fu-aec-mic.conf`, `99-tb710fu-speaker-period-opt.conf`, `tb-stereo-rotate.py`, `tb-airplay`, `tb-net-audio` | WebRTC full-duplex echo-canceling conference mic (`monitor.mode=true`), low-IRQ speaker period sizing, zero-polling 180° quad-speaker L/R swap (`tb-stereo-rotate.py`, 0 ms shutdown), **AirPlay 2** receiver (`tb-airplay`), and **PipeWire ROC 40 ms lossless LAN speaker** (`tb-net-audio`). |
| `cameras-and-flash/` | `92-tb710fu-cameras-clean.conf`, `tb-cam-focus`, `fix-cameras-and-flash.sh` | Hides 19 bogus raw `qcom-camss`/Iris V4L2 nodes and labels Front 13MP (`GC13A2`), Rear 13MP (`OV13B10`), and Macro 2MP (`GC02M1`); adds GTK3/CLI VCM focus + contrast AF (`tb-cam-focus`); recovers front/macro cameras and PM8550 flash/torch safely. |

## Install & Rollback

```bash
# PipeWire AAC plugin, BlueZ HQ, WebRTC AEC mic, stereo auto-rotate, AirPlay/ROC & camera cleanup
sudo bash install-audio-bt-camera.sh

# Optional: WCD9395 USB-C passive analog headset (independent boot entry, requires reboot)
sudo bash wcd9395-analog-headset/install-wcd-headset.sh

# Optional: recover front 13MP, rear macro 2MP & PM8550 flash/torch
sudo bash cameras-and-flash/fix-cameras-and-flash.sh

# Rollback
sudo bash install-audio-bt-camera.sh --rollback
sudo bash wcd9395-analog-headset/install-wcd-headset.sh --rollback
```
