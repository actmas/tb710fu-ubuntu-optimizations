# TB710FU Ubuntu 深度优化套件

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Device](https://img.shields.io/badge/Device-联想小新%20Pad%20Pro%20GT%20(TB710FU)-red)](#目标设备与验证环境)
[![OS](https://img.shields.io/badge/OS-Ubuntu%2026.04%20LTS%20ARM64-E95420)](#目标设备与验证环境)

**[English](README.md)** | **简体中文**

面向 **联想小新 Pad Pro GT（`TB710FU`，高通 SM8650）** 运行 **Ubuntu 26.04 LTS（ARM64 / GNOME Wayland）** 的模块化、可回滚全栈设备优化开源套件。

所有模块均严格遵守 SM8650 / TB710FU 硬件安全红线，支持按需单独部署，并内置备份与一键回滚能力。

---

## 目标设备与验证环境

| 硬件/软件项 | 规格说明 |
| :--- | :--- |
| **设备型号** | 联想小新 Pad Pro GT (`TB710FU` / `lenovo,tb710fu`) |
| **处理器** | 高通定制 6 核 SM8650 (`soc_id=696`, rev `2.0`)：`1× Cortex-A520 (cpu0)` + `4× Cortex-A720 (cpu2,3,4,6)` + `1× Cortex-X4 (cpu7)`（`cpu1`/`cpu5` 原厂硬件熔丝禁用） |
| **GPU / 视频解码** | Adreno 750 (`CHIP_ID=0xffff43051401`, Freedreno `FD750` / Turnip Vulkan) + Qualcomm Iris VPU (`qcom_drv_video.so`) |
| **屏幕与显示** | 11.1 英寸 `3200×2000` 144 Hz 双 DSI 面板 (`NT36532`) + USB-C DisplayPort Alt-Mode |
| **无线与存储** | 高通 WCN7850 Wi-Fi 7 + 蓝牙 / UFS 4.0 (`1d84000.ufshc`) / 10 GB 内存 |
| **实机验证基线** | Ubuntu 26.04.1 LTS (`Resolute Raccoon`)、内核 `7.2.6-tb710fu-20261124`、GNOME Shell 50 (Wayland) |

---

## 核心实测收益

| 优化领域 | 优化前 | 优化后 | 实测成效 |
| :--- | :--- | :--- | :--- |
| **Adreno 750 显卡 (`glmark2` 离屏)** | `986`（旧 Mutter 限制）/ `1053`（Chrome `noubwc`） | **`1742`**（`shading`: `1064 → 2551 FPS`） | **+76.7% / +65.4%**，彻底根治 Chrome 局部白块（修复 Mesa `#16656` 与 `#16387`） |
| **4K 硬件视频解码** | 软解或 Zink 转换开销 | 原生 Freedreno `FD750` + 零拷贝 VA-API | 4K H.264/HEVC/VP9 硬解 100% 通过，CPU 占用较 Zink **降低 22%** |
| **6 核 SM8650 调度与降温** | `apps_rsc` `3,249 次/秒`、`%sy 18.9%` | `apps_rsc` **`239 次/秒` (-92.6%)**、`%sy 4.7%` | 核心温度直降 **16–17 °C**、`IPI0 -81%`、UFS 正常回落 `100 MHz` |
| **统一电源管理与深度待机 (V2.4)** | `~350–550 mW` (`1.05–1.61%/h`) | 休眠期折叠 SoundWire/LPASS + 停 ADSP SSC + 电池断蓝牙 (`qca_power_off`) + 屏蔽 `mhi0` | 解除 ADSP 岛休眠与 `AOSD/CXSD` 阻塞，唤醒亮屏 **0 ms 额外延迟** |
| **硬件级离线充电模式** | 关机插电自动拉起完整桌面 | `/dev/fb0` 独立低功耗离线充电模式（正常开机仅 ~15 ms 旁路） | 短按电源显示电量、长按（≥1.5s）2–3 秒直入桌面、拔线自动关机 |
| **USB-C DP / HDMI 显示器音频** | 外接显示器无音频输出 | 完整 `DISPLAY_PORT_RX_0` DTB + AudioReach 拓扑 + WirePlumber | 支持 16-bit / 24-bit 显示器音频，自动创建原版 DTB 备用启动项 |
| **USB 双模式网络共享与接入** | 缺少 `ipheth`/`rndis_host` 驱动，角色切换繁琐 | 内核外部模块构建脚本 + 预编译 `.ko` + GNOME 50 快速设置面板扩展 | 一键切换 USB 分享网络 (NCM+NAT) / 接入 iPhone・安卓・USB 网卡 / 关闭 |
| **平板虚拟键盘 (升级版 GJS-OSK)** | 遮挡底部输入框；接实体键盘仍误弹出 | 自动窗口避让 + 实体键盘（磁吸键盘折叠感知/USB/蓝牙）抑制策略 | 输入框自动避让、无误弹出、支持横屏合并/分体一键切换 |

---

## 仓库模块一览

| 模块目录 | 核心功能 | 需要 `sudo` | 支持回滚 |
| :--- | :--- | :---: | :---: |
| [`01-gpu-and-video/`](01-gpu-and-video/README.md) | Mesa 26.3.3+ A750 补丁、Chrome 白块根治、`tb710fu-gpu-guard` 登录自愈、Qualcomm VA-API 4K 硬解、YouTube 4K TCP 调优与全屏顶栏修复扩展 | 用户级（`vaapi/` 与 `streaming/` 需 `sudo`） | 支持 (`rollback.sh`) |
| [`02-core-tuning/`](02-core-tuning/README.md) | 6 核 SM8650 `power-policy.py`、`tuned-ppd` 三档电源、6 GiB `lzo-rle` ZRAM、`earlyoom`、开机提速、ADSP/电量开机自愈、可选手写笔停用与纯 `nftables` SSH 防护 | 是 | 支持 (`rollback-*.sh`) |
| [`03-power-management/`](03-power-management/README.md) | 统一电源管理 V2.4 (`tb-powerd` / `tb-powerctl` / `tb-power-v2-sleep`)、待机深度降耗与 `qcom_stats` 闭环遥测 | 是 | 支持 (`scripts/rollback.sh`) |
| [`04-offline-charger/`](04-offline-charger/README.md) | 基于 PMK8550 PON FIFO + PM8550B `USB_CHARGER` 的单单元离线充电模式（`/dev/fb0` 电量 UI） | 是 | 支持 (`uninstall.sh`) |
| [`05-display-and-dp-audio/`](05-display-and-dp-audio/README.md) | DP/HDMI 显示器音频（DTS/DTB + AudioReach `.bin` + WirePlumber）、外接屏刷新率守护与 GDM 登出黑屏修复 | DP 音频与 GDM 需 `sudo`；守护为用户级 | 支持 (`--rollback`) |
| [`06-pogo-keyboard/`](06-pogo-keyboard/README.md) | 磁吸键盘 GPIO137 休眠中止 (`-EBUSY`) 修复、霍尔吸附防误锁屏、WCN7850 唤醒 Wi-Fi 自愈、F1–F9 多媒体热键映射 | 是 | 标准配置 |
| [`07-usb-network/`](07-usb-network/README.md) | `rndis_host.ko` / `ipheth.ko` 模块编译与预编译包 + NAT/Host 双模式后端 + GNOME 50 快速设置扩展 (`tb-usb-net@local`) | 是 | 支持关闭/卸载 |
| [`08-onscreen-keyboard/`](08-onscreen-keyboard/README.md) | 升级版 GJS-OSK（GNOME Shell 45–51）：窗口避让 + 实体键盘/磁吸折叠抑制策略 + 单元测试 | 否 | 支持 (`rollback.sh`) |

---

## 快速上手（推荐部署顺序）

> **重要提示**：部署前请务必阅读 [`docs/HARDWARE_RED_LINES.md`](docs/HARDWARE_RED_LINES.md)。建议按需逐个模块安装并验证。

```bash
git clone https://github.com/actmas/tb710fu-ubuntu-optimizations.git
cd tb710fu-ubuntu-optimizations

# 1. 开机提速、6 GiB ZRAM、THP madvise、earlyoom 与 6 核 SM8650 调度降温
sudo bash 02-core-tuning/apply-boot-and-memory.sh
sudo bash 02-core-tuning/setup-power-profiles.sh
sudo bash 02-core-tuning/fix-adsp-battery-boot.sh
sudo bash 02-core-tuning/apply-snap-and-timers.sh

# 2. 统一电源管理 V2.4（建议先执行 --dry-run 预检）
bash 03-power-management/scripts/install.sh --dry-run
sudo bash 03-power-management/scripts/install.sh

# 3. 硬件级离线充电模式（可选，推荐）
sudo bash 04-offline-charger/install.sh

# 4. 显卡驱动优化与 4K VA-API 硬解（构建 Mesa 26.3.3+ 步骤见 01-gpu-and-video/README.md）
sudo bash 01-gpu-and-video/vaapi/install-vaapi.sh
bash 01-gpu-and-video/apply.sh

# 5. 外接屏稳定性守护与 DP/HDMI 音频（可选）
bash 05-display-and-dp-audio/display-stability/install-display-guard.sh
sudo bash 05-display-and-dp-audio/display-stability/fix-gdm-logout-blackscreen.sh
sudo bash 05-display-and-dp-audio/dp-audio/setup-dp-audio.sh

# 6. 联想磁吸 Pogo 键盘修复与多媒体快捷键（如使用磁吸键盘）
sudo bash 06-pogo-keyboard/fix-pogo-suspend.sh
sudo bash 06-pogo-keyboard/setup-pogo-fn-remap.sh
sudo bash 06-pogo-keyboard/setup-pogo-display-power.sh

# 7. USB 双模式网络共享与 iPhone/安卓热插拔联网（可选）
sudo bash 07-usb-network/install-prebuilt-modules.sh   # 若内核版本不同，运行 build-usb-net-modules.sh
sudo bash 07-usb-network/setup-usb-network-switcher.sh

# 8. 升级版 GJS 虚拟键盘（可选）
bash 08-onscreen-keyboard/install.sh
```

---

## 离线自动化测试

以下测试套件均在隔离环境/只读模式下运行，不改动线上系统状态：

```bash
# Power V2.4 守护进程与模拟 sysfs 休眠钩子单元测试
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

- 本仓库原创脚本、守护进程、配置模板与文档采用 **[MIT License](LICENSE)** 开源。
- 第三方补丁、内核模块、设备树二进制及 GJS-OSK 衍生扩展遵循各自上游开源协议，详见 **[THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md)**。
- **免责声明**：本套件涉及 DTB、固件拓扑、sysfs 电源策略与 systemd 引导钩子等底层改动，按“现状”提供。修改 `/boot` 或 `/lib/firmware` 前请核对内核版本（`uname -r`）并保留备用启动项。
