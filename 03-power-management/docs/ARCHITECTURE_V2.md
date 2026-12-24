# TB710FU Unified Power Management V2 — 架构设计文档

## 1. 设计原则
- **系统级统一控制**：由系统级守护进程 `tb-powerd.service` 统一接管策略，开机即运行，不依赖用户是否登录（覆盖 GNOME、GDM、TTY、注销及桌面崩溃场景）。
- **纯事件驱动**：基于 `GLib.MainLoop` + `Gio` D-Bus 信号 + `evdev`（`select`/IOChannel）+ `udev`/`sysfs` 变化监听，避免高频轮询。
- **职责清晰**：
  - `tb-powerd`：唯一休眠策略决策者（状态机、去抖、inhibitor 检查、通过 `org.freedesktop.login1.Manager.Suspend` 执行休眠）。
  - 桌面会话层（GNOME / `tb-hall-cover` / `tb-power-key`）：仅负责锁屏与显示背光控制，不再各自拥有独立休眠策略。
  - `tb-power-sleep-hook`：统一 `system-sleep` 硬件钩子，休眠前保存原始状态、唤醒后恢复，不依赖任何用户级服务。

## 2. 有限状态机（FSM）

```
ACTIVE ──(空闲/合盖/电源键)──> IDLE / LOCKED ──(延迟倒计时到期且无阻断)──> SUSPENDING
  ▲                                                                           │
  └────────────── RESUMING <────────────── SUSPENDED <────────────────────────┘
                     │
                     └──(连续失败/异常)──> ERROR (退避冷却后恢复)
```

- **ACTIVE**：正常使用中。
- **IDLE**：达到熄屏/空闲阈值。
- **LOCKED**：会话已锁定或合盖。
- **SUSPENDING**：已通过 `logind` 发起 `Suspend(False)`，等待 `PrepareForSleep(True)`。
- **SUSPENDED**：系统已进入 `s2idle`。
- **RESUMING**：收到 `PrepareForSleep(False)`，进入唤醒冷却期（防止唤醒风暴与立即重入休眠）。
- **ERROR**：休眠连续失败达到上限，进入退避保护状态。

## 3. 事件所有权划分
- **电源键（`pmic_pwrkey`）**：`tb-powerd` 监听短按 -> 通知锁屏/熄屏 -> 3 秒后休眠（可通过 `tb-powerd.conf` 配置）。
- **霍尔合盖（`gpio-keys` `SW_LID` / GPIO 66）**：保留 Pogo 吸附防误触发去抖（6s 宽限期），合盖 -> 锁屏/熄屏 -> 2 秒后休眠；开盖 -> 唤醒并亮屏。
- **Inhibitor 处理**：
  - 尊重 `org.freedesktop.login1.Manager.ListInhibitors()` 中的 `block` 级 `sleep` 锁，以及 `org.gnome.SessionManager` 中的 `idle` 锁（如视频播放、AI 长任务）；仅在用户显式开启 `tb-powerctl keep-awake` 时保持唤醒。
