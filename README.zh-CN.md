# TB710FU Ubuntu 全栈硬件与系统深度优化套件

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Device](https://img.shields.io/badge/Device-联想小新%20Pad%20Pro%20GT%20(TB710FU)-red)](#目标设备与验证环境)
[![OS](https://img.shields.io/badge/OS-Ubuntu%2026.04%20LTS%20ARM64-E95420)](#目标设备与验证环境)

**[English](README.md)** | **简体中文**

面向 **联想小新 Pad Pro GT（`TB710FU`，高通 SM8650）** 运行 **Ubuntu 26.04 LTS（ARM64 / GNOME 50 Wayland）** 的模块化、全栈硬件解锁与深度调优开源套件。

完整覆盖 **Wave 1–18 + Stage 2–16 + Power V2.5** 全部设备级稳定成果：绝不覆盖原厂 `/boot/Image` 与 `kernel/*.ko`，严格遵守 [7 条硬件安全红线](docs/HARDWARE_RED_LINES.md)，所有模块均可按需单独安装并一键回滚。

---

## 目标设备与验证环境

| 硬件/软件项 | 规格说明 |
| :--- | :--- |
| **设备型号** | 联想小新 Pad Pro GT (`TB710FU` / `lenovo,tb710fu`) |
| **处理器** | 高通定制 6 核 SM8650 (`soc_id=696`, rev `2.0`)：`1× Cortex-A520 (cpu0)` + `4× Cortex-A720 (cpu2,3,4,6)` + `1× Cortex-X4 (cpu7)`（`cpu1`/`cpu5` 原厂硬件熔丝禁用） |
| **GPU / NPU / VPU** | Adreno 750 (`FD750` / Turnip Vulkan / OpenCL 3.0 Rusticl) + Hexagon 45 TOPS CDSP NPU + 高通 Iris VA-API 硬解与硬编 |
| **屏幕与音频** | 11.1 英寸 `3200×2000` 144 Hz 双 DSI 面板 (`NT36532`) + USB-C DP Alt-Mode + 4× AW882xx 扬声器 + WCD9395 Hi-Fi 模拟 DAC |
| **无线与存储** | 高通 WCN7850 Wi-Fi 7 + 蓝牙 5.4 BLE/LE Audio / UFS 4.0 (`1d84000.ufshc`) / 10 GB 内存 |
| **实机验证基线** | Ubuntu 26.04.1 LTS (`Resolute Raccoon`)、内核 `7.2.6-tb710fu-20261124`、GNOME Shell 50 (Wayland) |

---

## 核心实测收益

| 优化领域 | 优化前 | 优化后 | 实测成效 |
| :--- | :--- | :--- | :--- |
| **Adreno 750 显卡与异构算力** | `glmark2 986–1053`、Chrome 局部白块 (`#16656`/`#16387`)、无硬编 | **`glmark2 1742`**（`+76.7%`）、0 白块、4K VA-API 硬解**与硬编**、OpenCL 3.0 + Hexagon 45 TOPS NPU | CPU 占用较 Zink **-22%**；原生 Wayland 硬件录屏工作室 (`tb-hw-record`) |
| **6 核 SM8650 调度与满血释放** | `apps_rsc 3,249 次/秒`、单核 `schedutil` 满频锁死、`uclamp_min_rt=1024` | `apps_rsc 239 次/秒` (**-92.6%**)、单核 `ondemand` + `uclamp_min_rt=0`、插电 **Cortex-X4 3.302 GHz 爆发** | 核心温度直降 **16–17 °C**；待机自由降频且峰值性能 0% 阉割 |
| **全机守护进程零轮询重构** | 每天 ~44.6 万次无效轮询、`iio-sensor-proxy 61.3/s`、50s RTKit 卡顿 | **15/15 定制与传感器守护全部 `0.00/s`**、ADSP `ipcc_0` **`-98.6%`**、`@pipewire RTPRIO=88`、0ms 关机 | 消除登录 50s 假死与关机 90s 阻塞，闲置唤醒归零 |
| **统一电源 V2.5 与离线充电** | `s2idle` 待机 `350–550 mW`；关机插电直接拉起完整桌面 | PipeWire 扬声器/4×AW882xx 功放 + SoundWire + ADSP SSC + WCN7850 蓝牙全链折叠；`/dev/fb0` 离线充电 | 解锁 ADSP 岛休眠与 `AOSD/CXSD`，唤醒亮屏 **0 ms 延迟** |
| **WCN7850 Wi-Fi 7 与蓝牙 5.4** | 默认 `00` 管制域 (`no IR`)、STA+AP `-71` 4 秒卡死、缺失 BLE/ISO | 持久 `CN` + 6 GHz 320 MHz 守卫、6 指令 `ath12k` 补丁、双信道 Wi-Fi 6/7 并发热点、蓝牙 5.4 BLE + LE Audio + AAC | 解锁 5 GHz 23/30 dBm 满功率 AP 信标、零 `wiphy_lock` 卡顿、35+ 缺失内核模块 |
| **USB-C 全能外设与网络生态** | 缺 `ipheth`/`rndis_host`、单模式易冲突 | 四路互斥 USB-C 中枢：NAT/Host、MTP/ISO/串口、**5 Gbps 3.2K 便携副屏**、**免驱 UAC2/UVC 影音坞**、**BIOS 触控板宏面板**、**USB/IP** | 单根 USB-C 线变身便携副屏、无损外置声卡、13MP 摄像头、BIOS 键盘与远程 USB 桥 |
| **音频、三摄与桌面控制中心** | 19 个冗余伪摄像头节点、无模拟耳机、命令分散 | WCD9395 Hi-Fi 模拟耳机、WebRTC 回声消除麦、四扬声器 180° 翻转互换、AirPlay 2、ROC 40ms 无损网络音箱、三摄纯净标签 + 自动对焦、**GTK4 `tb-hardware-hub`** | 一站式图形化控制中心 + 内置 20 项全系统体检 |

---

## 12 大模块化套件一览

| 模块目录 | 核心功能 | 需要 `sudo` | 支持回滚 |
| :--- | :--- | :---: | :---: |
| [`01-gpu-and-video/`](01-gpu-and-video/README.md) | Mesa 26.3.3+ A750 补丁、Chrome 白块根治 + VA-API 硬解/硬编、`tb710fu-gpu-guard`、Adreno OpenCL 3.0、Hexagon 45 TOPS CDSP NPU、`tb-hw-encode`、`tb-hw-record`、`tb-gpu-top`、YouTube 4K 调优 | 用户级（`vaapi/`、`opencl-and-compute/`、`streaming/` 需 `sudo`） | 支持 |
| [`02-core-tuning/`](02-core-tuning/README.md) | 6 核 SM8650 `power-policy.py`（单核 `ondemand` + X4 3.30 GHz）、`tuned-ppd`、6 GiB ZSTD ZRAM、`earlyoom`、UFS `none+256K`、`@pipewire` 实时音频、零轮询守护进程套件、PMIC 硬件充电保护 + USB-PD 反向充电宝、AES-LUKS2 保险箱 `tb-vault`、手柄 `uaccess`、Wave 18 定时器修复 | 是 | 支持 |
| [`03-power-management/`](03-power-management/README.md) | 统一电源管理 **V2.5** (`tb-powerd` / `tb-powerctl` / `tb-power-v2-sleep` 完整 AW882xx/SoundWire/ADSP/BT 折叠 + `qcom_stats` 遥测) + 统一休眠/唤醒守卫 `95-tb710fu-opt-resume` | 是 | 支持 |
| [`04-offline-charger/`](04-offline-charger/README.md) | 基于 PMK8550 PON FIFO + PM8550B `USB_CHARGER` 的单单元离线充电模式（`/dev/fb0` 电量 UI，正常开机仅 ~15 ms 旁路） | 是 | 支持 |
| [`05-display-and-dp-audio/`](05-display-and-dp-audio/README.md) | USB-C DP/HDMI 显示器音频（DTS/DTB + AudioReach `.bin` + Netlink 守护）、`tb-display-rate`（144/120/60 Hz + XWayland 锐化）、Wave 18 三方协同外接屏守护 + 电池自适应刷新率、`tb-auto-rotate`、外接屏 DDC/CI 亮度 `tb-ext-brightness`、GDM 登出黑屏修复 | DP 音频 / GDM / DDC udev 需 `sudo`；守护为用户级 | 支持 |
| [`06-pogo-keyboard/`](06-pogo-keyboard/README.md) | 磁吸键盘 GPIO137 休眠中止 (`-EBUSY`) 修复、Stage 7 Netlink 零轮询 `F1–F9` 多媒体热键、Stage 13 零轮询霍尔合盖（带外接 DP-1 红线保护）、息屏驱动解绑节能 | 是 | 支持 |
| [`07-usb-network/`](07-usb-network/README.md) | `rndis_host.ko`/`ipheth.ko`、四路互斥 USB-C 多模式中枢（NAT/Host/MTP/ISO/串口 + `tb-usb-net@local`）、5 Gbps 3.2K 便携副屏、免驱 UAC2/UVC 影音外设坞、免驱 HID 触控板与 20 键 BIOS 宏面板、Wave 18 USB/IP 网络 USB 透传 | 是 | 支持 |
| [`08-onscreen-keyboard/`](08-onscreen-keyboard/README.md) | 升级版 GJS-OSK（GNOME Shell 45–51）：窗口避让 + 磁吸键盘折叠感知/实体键盘抑制策略 + Stage 11 零闲置轮询 + GJS 单元测试 | 否 | 支持 |
| [`09-kernel-modules/`](09-kernel-modules/README.md) | 35+ 缺失内核模块一键外置编译（BBR/FQ/CAKE/WireGuard/ZRAM-ZSTD/ksmbd/CIFS/F2FS/dm-crypt/USB-IP/Gadget/手柄 + `qcom_q6v5` 5 Hz 中断修复）、蓝牙 5.4 BLE + LE Audio (`btqca` 动态 BD_ADDR)、持久 CN 管制域 `tb_wifi_regdom_sync.ko`、Wave 13 `ath12k.ko` 6 指令 STA+AP 防卡死补丁 | 是 | 支持 |
| [`10-wireless-and-networking/`](10-wireless-and-networking/README.md) | Wi-Fi 6/7 VHT 黑名单解锁、双信道并发热点 + Wi-Fi 7 信道分析器（`tb-wifi-ap` / `tb-wifi-ap-gui` / `tb-wifi-ap@local`）、加固内核级 SMB3 共享 (`tb-lan-share`)、TCP BBR+FQ、按需 WoWLAN、按需 GNOME RDP (`tb-rdp`)、iPhone 互联中心 (`tb-iphone-hub`/`drop`/`usb`) | 是 | 支持 |
| [`11-audio-bluetooth-camera/`](11-audio-bluetooth-camera/README.md) | WCD9395 USB-C 模拟耳机 Hi-Fi DAC（独立 DTB + 零轮询插孔守护）、PipeWire 1.6.2 蓝牙 AAC 插件 + 高音质 BlueZ + 四扬声器蓝牙音箱 (`tb-bt-speaker`)、WebRTC 回声消除麦、180° 翻转互换声道、AirPlay 2 (`tb-airplay`)、PipeWire ROC 40 ms 无损网络音箱 (`tb-net-audio`)、三摄纯净标签 + VCM 自动对焦 (`tb-cam-focus`) + PM8550 闪光灯恢复 | 是 | 支持 |
| [`12-desktop-control-center/`](12-desktop-control-center/README.md) | 原生 GTK4/Libadwaita **TB710FU 硬件控制中心** (`tb-hardware-hub`，内置 20 项全系统体检) 与可移植桌面应用菜单入口 | 否 | 支持 |

---

## 快速上手（推荐顺序）

> **重要提示**：部署前请先阅读 [`docs/HARDWARE_RED_LINES.md`](docs/HARDWARE_RED_LINES.md)，建议按需逐模块安装并在每步后验证。

```bash
git clone https://github.com/actmas/tb710fu-ubuntu-optimizations.git
cd tb710fu-ubuntu-optimizations

# 1. 核心调度、开机提速、6 GiB ZRAM、零轮询守护、充电保护与 USB-PD
sudo bash 02-core-tuning/apply-boot-and-memory.sh
sudo bash 02-core-tuning/setup-power-profiles.sh
sudo bash 02-core-tuning/fix-adsp-battery-boot.sh
sudo bash 02-core-tuning/zero-polling-daemons/install-zero-polling.sh
sudo bash 02-core-tuning/battery-charge-and-pd/install-charge-and-pd.sh
sudo bash 02-core-tuning/storage-and-security/install-storage-and-gamepads.sh
sudo bash 02-core-tuning/apply-snap-and-timers.sh

# 2. 统一电源管理 V2.5 + 休眠/唤醒守卫 + 离线充电模式
bash 03-power-management/scripts/install.sh --dry-run
sudo bash 03-power-management/scripts/install.sh
sudo bash 03-power-management/scripts/install-opt-resume-hook.sh
sudo bash 04-offline-charger/install.sh

# 3. 外置内核模块、蓝牙 5.4 BLE、持久 CN 管制域与 ath12k 并发补丁
sudo bash 09-kernel-modules/build-extra-modules.sh --install
sudo bash 09-kernel-modules/build-bluetooth-ble.sh --install
sudo bash 09-kernel-modules/wifi-regdom/install-wifi-regdom.sh
sudo bash 09-kernel-modules/ath12k-ap-patch/apply-ath12k-patch.sh

# 4. 显卡驱动、4K VA-API 硬解/硬编、OpenCL 3.0 与 Hexagon NPU
sudo bash 01-gpu-and-video/vaapi/install-vaapi.sh
bash 01-gpu-and-video/apply.sh
sudo bash 01-gpu-and-video/opencl-and-compute/install-compute-media.sh

# 5. 显示稳定性、刷新率切档、DP 音频、Pogo 键盘与虚拟键盘
bash 05-display-and-dp-audio/display-stability/install-display-guard.sh
sudo bash 05-display-and-dp-audio/display-stability/install-display-guard.sh --install-ddc-udev
sudo bash 05-display-and-dp-audio/display-stability/fix-gdm-logout-blackscreen.sh
sudo bash 05-display-and-dp-audio/dp-audio/setup-dp-audio.sh
sudo bash 06-pogo-keyboard/fix-pogo-suspend.sh
sudo bash 06-pogo-keyboard/setup-pogo-fn-remap.sh
sudo bash 06-pogo-keyboard/setup-pogo-display-power.sh
bash 08-onscreen-keyboard/install.sh

# 6. USB-C 全能生态、无线/热点/SMB3/iPhone 互联、音频/蓝牙/三摄与硬件控制中心
sudo bash 07-usb-network/install-prebuilt-modules.sh
sudo bash 07-usb-network/setup-usb-network-switcher.sh
sudo bash 10-wireless-and-networking/install-wireless-suite.sh
sudo bash 11-audio-bluetooth-camera/install-audio-bt-camera.sh
sudo bash 11-audio-bluetooth-camera/wcd9395-analog-headset/install-wcd-headset.sh
bash 12-desktop-control-center/install-desktop-apps.sh
```

---

## 离线自动化测试

```bash
# Power V2.5 守护进程与模拟 sysfs 休眠钩子单元测试
python3 03-power-management/scripts/test_standby_v24.py

# 离线充电模式 PMK8550 日志解析与渲染只读自检
python3 04-offline-charger/tb_charger_mode.py selftest

# GJS-OSK 窗口避让与实体键盘策略测试
MUTTER_TYPELIB=$(find /usr/lib -maxdepth 3 -type d -name 'mutter-*' 2>/dev/null | head -n 1)
GI_TYPELIB_PATH="$MUTTER_TYPELIB" gjs -m 08-onscreen-keyboard/tests/test_avoidance.mjs
GI_TYPELIB_PATH="$MUTTER_TYPELIB" gjs -m 08-onscreen-keyboard/tests/test_keyboard_policy.mjs
```

---

## 开源协议与免责声明

- 本仓库原创脚本、守护进程、GTK4 图形工具与文档采用 **[MIT License](LICENSE)** 开源。
- 第三方补丁、内核模块、设备树二进制、PipeWire AAC 插件及 GJS-OSK 衍生扩展遵循各自上游协议，详见 **[THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md)**。
- **免责声明**：本套件涉及 DTB、固件拓扑、外置内核模块、sysfs 电源策略与 systemd 钩子等底层改动，按“现状”提供。修改 `/boot` 或 `/lib/firmware` 前请核对 `uname -r` 并保留备用启动项。
