# Third-Party Licenses & Upstream Attributions

Original scripts, daemons (`tb-powerd`, `tb-charger-mode`, `tb-hardware-hub`, `tb-wifi-ap`, `tb-lan-share`, `tb-charge-ctl`, `tb-usb-pd`, `tb-usb-display`, `tb-usb-av`, `tb-usb-hid-gui`, `tb-usbip`, `tb-iphone-hub`, `tb-hw-record`, `tb-external-display-guard`, `tb-pogo-fn-remap`, `tb-usb-net@local`, etc.), systemd units, configuration templates, and documentation in this repository are licensed under the [MIT License](LICENSE).

The following components include upstream code, patches, or derived artifacts governed by their respective licenses:

| Path | Upstream Project | License | Notes |
| :--- | :--- | :--- | :--- |
| `01-gpu-and-video/mesa-patches/*.patch` | [Mesa 3D Graphics Library](https://gitlab.freedesktop.org/mesa/mesa) (Freedreno / Turnip) | MIT | Backported upstream `main` fixes (`cc358607`, `9f257897`, `38c71656`, `be1c9063`) + TB710FU `driconf` patch for Mesa #16387. |
| `01-gpu-and-video/vaapi/` | Qualcomm Iris VA-API Driver (`qcom-va-driver`) | MIT | Source patch (`qcom-va-driver.patch`) and ARM64 build (`qcom_drv_video.so`). |
| `05-display-and-dp-audio/dp-audio/` & `11-audio-bluetooth-camera/wcd9395-analog-headset/` | Linux Kernel Device Tree (Qualcomm SM8650) & AudioReach Topology | GPL-2.0 / BSD-3-Clause | Derived `sm8650-lenovo-tb710fu` DTS/DTB adding `dp0-dai-link` / `wcd-playback-dai-link` and AudioReach `DISPLAY_PORT_RX_0` topology binaries. |
| `07-usb-network/prebuilt-modules/` & `09-kernel-modules/` | Linux Kernel (`rndis_host`, `ipheth`, `cfg80211`, `ath12k`, `btqca`, `qcom_q6v5`, etc.) | GPL-2.0-only | Out-of-tree modules (`tb_wifi_regdom_sync.c` + prebuilt `.ko`), surgical binary patcher (`patch_ath12k_fw_stats.py`), and source build scripts targeting mainline Linux 7.2.x. |
| `08-onscreen-keyboard/extension/` | [Vishram1123/gjs-osk](https://github.com/Vishram1123/gjs-osk) | GPL-3.0-or-later | Modified GJS-OSK adding window avoidance (`avoidance.js`), physical keyboard / Pogo fold suppression (`keyboardPolicy.js`), and zero-idle-polling optimizations. Bundled SVG icons preserve their SPDX headers (CC-BY-SA-4.0). |
| `11-audio-bluetooth-camera/bluetooth-aac-and-hq/` | [PipeWire](https://gitlab.freedesktop.org/pipewire/pipewire) (`spa/plugins/bluez5`) | MIT | Standalone PipeWire 1.6.2 Bluetooth AAC codec plugin (`a2dp-codec-aac.c` + `libspa-codec-bluez5-aac.so`, linked against system `libfdk-aac2`). |
