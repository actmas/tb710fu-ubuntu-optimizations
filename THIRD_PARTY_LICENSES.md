# Third-Party Licenses & Upstream Attributions

Original scripts, daemons (`tb-powerd`, `tb-charger-mode`, `tb-external-display-guard`, `tb-pogo-fn-remap`, `tb-usb-net@local`, etc.), systemd units, configuration templates, and documentation in this repository are licensed under the [MIT License](LICENSE).

The following components include upstream code, patches, or derived artifacts governed by their respective licenses:

| Path | Upstream Project | License | Notes |
| :--- | :--- | :--- | :--- |
| `01-gpu-and-video/mesa-patches/*.patch` | [Mesa 3D Graphics Library](https://gitlab.freedesktop.org/mesa/mesa) (Freedreno / Turnip) | MIT | Backported upstream `main` fixes (`cc358607`, `9f257897`, `38c71656`, `be1c9063`) + TB710FU `driconf` patch for Mesa #16387. |
| `01-gpu-and-video/vaapi/` | Qualcomm Iris VA-API Driver (`qcom-va-driver`) | MIT | Source patch (`qcom-va-driver.patch`) and ARM64 build (`qcom_drv_video.so`). |
| `05-display-and-dp-audio/dp-audio/` | Linux Kernel Device Tree (Qualcomm SM8650) & AudioReach Topology | GPL-2.0 / BSD-3-Clause | Derived `sm8650-lenovo-tb710fu` DTS/DTB adding `dp0-dai-link` and AudioReach `DISPLAY_PORT_RX_0` topology binaries. |
| `07-usb-network/prebuilt-modules/` | Linux Kernel (`drivers/net/usb/rndis_host.c`, `drivers/net/usb/ipheth.c`) | GPL-2.0-only | Out-of-tree modules compiled from mainline Linux 7.2.6 source (`build-usb-net-modules.sh` reproduces them directly from `cdn.kernel.org`). |
| `08-onscreen-keyboard/extension/` | [Vishram1123/gjs-osk](https://github.com/Vishram1123/gjs-osk) | GPL-3.0-or-later | Modified GJS-OSK adding window avoidance (`avoidance.js`) and physical keyboard / Pogo fold suppression policy (`keyboardPolicy.js`). Bundled symbolic icons include CC-BY-SA-4.0 artwork (SPDX headers preserved in SVG files). |
