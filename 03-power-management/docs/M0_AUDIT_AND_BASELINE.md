# TB710FU Unified Power Management V2 — M0 完整审计与基线报告

> 设备：Lenovo TB710FU (SM8650 / ARM64 / `7.2.6-tb710fu-20261124`)  
> 审计时间：2026-12-15

## 1. 现有电源管理组件清单

### 1.1 系统级 systemd 服务与定时器
| 单元名称 | 作用 | 状态 |
| :--- | :--- | :--- |
| `tb-hall-cover.service` | 监听 GPIO 66（霍尔传感器），防 Pogo 吸附误触发，锁屏并关背光（**不触发休眠**） | active (running) |
| `tb-power-profile.service` | 电池/插电切换时调整 Wi-Fi power_save、PCIe/I2C runtime PM、`idle_refresh_policy` | active (exited) |
| `tb710fu-profile-tuning.service` | 运行 `power-policy.py` 调整 CPU/GPU 性能档位 | active (running) |
| `tb-battery-deep-idle.timer` | 休眠前启动 10 分钟 `WakeSystem=true` 定时器 | inactive (loaded) |
| `tb-battery-deep-idle.service` | 10 分钟后执行 `/usr/local/sbin/tb-battery-deep-idle.sh apply`（关 Wi-Fi/BT/笔守护进程再休眠） | inactive (static) |
| `tb-battery-deep-idle-restore.service` | `suspend.target` 唤醒后执行 `restore-on-wake`（重绑 Pogo、Wi-Fi 自愈、恢复 BT/笔） | enabled |

### 1.2 用户级 systemd 服务（`~/.config/systemd/user/`）
| 单元名称 | 作用 | 问题 |
| :--- | :--- | :--- |
| `tb-lock-suspend.service` | 监听 `org.gnome.ScreenSaver` 与空闲，电池态锁屏后触发 `logind.Manager.Suspend` | 仅在用户登录时运行；GDM/注销后失效；`trigger_suspend()` 强制要求 `panel_is_blanked()` 导致亮屏锁屏卡死 |
| `tb-gnome-power-button.service` | 监听 `KEY_POWER`，执行锁屏/熄屏/亮屏 | 与 `logind`、`gsd-media-keys` 各自独立处理电源键 |
| `tb-pogo-display-watch.service` | 熄屏解绑/亮屏重绑 Pogo 键盘 | disabled |

### 1.3 `system-sleep` Hooks（`/usr/lib/systemd/system-sleep/`）
- `tb710fu-suspend-power`：休眠前保持 GPU/GMU `on`、设置 `88e8000.phy`/`88e3000.phy`/`a600000.usb` 为 `auto`、解绑 `pogo-keyboard`、屏蔽 `6800000.remoteproc`(ADSP)/`32300000.remoteproc`(CDSP)/`spi0.0`(触摸) wakeup、启动 `tb-battery-deep-idle.timer`。
- `tb710fu-pogo-sleep`：分离状态下禁用 `pogo-keyboard` wakeup（与 `tb710fu-suspend-power` 及 udev 规则冗余）。
- `tb710fu-cover-open-wake`：休眠前确保加载 `tb_cover_wake-20261124.ko`（当前未加载）。

### 1.4 `logind` / `sleep.conf` / `udev` / `dconf`
- `/etc/systemd/sleep.conf.d/99-tb710fu-s2idle.conf`：`SuspendState=mem`，`MemorySleepMode=s2idle`。
- `/etc/systemd/logind.conf.d/zz-tb-controls.conf`：`HandlePowerKey=ignore`、`HandlePowerKeyLongPress=ignore`、`HandleLidSwitch=ignore`。
- `/etc/systemd/logind.conf.d/99-tb-nosleep.conf`：缺少 `[Login]` 节头，且与 `zz-tb-controls.conf` 冲突。
- `/etc/udev/rules.d/90-tb710fu-pogo-no-wakeup.rules`：永久设置 `pogo-keyboard/power/wakeup=disabled`。
- GNOME 用户设置：`sleep-inactive-battery-timeout=300`（`suspend`），`lid-close-battery-action='suspend'`。
- GDM 设置（`/etc/gdm3/greeter.dconf-defaults`）：自动休眠全部注释未启用。

---

## 2. 现有休眠、硬件与唤醒链路

```
[合盖 GPIO 66] ─> tb-hall-cover.py ─> 锁屏 + 关背光 (不休眠)
                                         │
                                         ▼ (仅用户登录后有效)
[锁屏事件] ────> tb-lock-suspend.py ─> logind.Manager.Suspend(false)
                                         │
                                         ▼
[systemd-sleep] ─> tb710fu-suspend-power (pre) ─> /sys/power/state (mem/s2idle)
                 ─> tb710fu-pogo-sleep (pre)
                 ─> tb710fu-cover-open-wake (pre)
```

---

## 3. 输入事件、唤醒源与底层硬件审计

- **霍尔传感器**：`event0: gpio-keys` 支持标准 `SW_LID`（`sw=1`），且对应 `/sys/class/wakeup/wakeup3`（`gpio-keys`），具备内核唤醒能力。因磁吸键盘吸附会触发瞬态脉冲，需要 Pogo 吸附去抖。
- **电源键**：`event1: pmic_pwrkey`，`event2: pmic_resin`。
- **外接显示器**：`/sys/class/drm/card0-DP-1/status`（`disconnected` / `connected`）。
- **电源供应**：`battery`、`qcom-battmgr-usb`、`qcom-battmgr-wls`、`ucsi-source-psy-pmic_glink.ucsi.01`。
- **Inhibitors**：
  - `logind`：`NetworkManager`/`UPower`/`gnome-shell`/`gsd-power`（`delay`）、`gsd-media-keys`（`block` 电源/休眠键）。
  - `GNOME SessionManager`：`/org/gnome/SessionManager/Inhibitor1`（示例桌面应用, `Flags=8` 阻止空闲）。
- **Sleep & cpuidle**：
  - `/sys/power/state`：`freeze mem disk`；`/sys/power/mem_sleep`：`[s2idle] deep`。
  - `cpuidle`：`state0`（`WFI`）、`state1`（`cpu-sleep-0-0 / silver-rail-power-collapse`）。
  - `/sys/kernel/debug/`：当前无 `root` 权限无法读取（需 `sudo` 采集 RPMh/AOSS 统计）。

---

## 4. 基线测试结果（2026-12-15）

- **当前开机周期休眠统计**：`success=0`，`fail=0`。
- **异常耗电实测**：`00:14:55` 用户会话退出后，因系统无任何休眠触发机制，至 `02:02:29` 持续以 `3.5~3.9 W` 放电，电量从 `99%` 降至 `79%`。
- **待 `sudo` 与物理操作补充的基线项**：手动 `systemctl suspend` 30 次循环测试、RPMh/AOSS 统计读取、实际待机功耗（0.8W / 0.3W）测量。
