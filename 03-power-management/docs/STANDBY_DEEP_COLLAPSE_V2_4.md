# TB710FU Power V2.4 — 休眠待机深度降耗审计与实施方案

> 目标：在**零打扰当前正常工作**（不触发实时休眠/重启、不触碰活动网络/蓝牙/音频/显示/工作进程）的前提下，定位并根治 SM8650 `s2idle` 待机异常耗电根因，交付一键原子部署、全自动回滚与 `qcom_stats` 闭环验证方案。

---

## 1. 历史基线实测数据（UPower `*ALIUM*` 电量计历史还原）

- **最近一次确认纯 `s2idle` 长睡**（`2026-12-23 00:49:51 → 19:57:07`，19.12 h，1 次休眠周期）：
  - 电量：`98% → 77%`（约 `-20%`），平均待机耗电 **`~1.05%/h` ≈ `350–370 mW`**。
- **近期多轮电池长睡（12-17 ~ 12-22）**：**`1.09–1.61%/h` ≈ `370–550 mW`**。
- **早期最佳基线（12-15 ~ 12-16，25.60 h）**：`-16.0%`，约 **`0.62%/h` ≈ `210 mW`**。
- **平台硬件能力**：SM8650 设备树已启用 PSCI OSI `cluster-sleep-0` (`0x41000044`) 与 `cluster-sleep-1` (`0x4100c344`，APSS + CXPC/AOSS 深度睡眠)；内核已加载 `qcom_stats.ko` 与 UFS `spm_lvl=5`（已验证对应 `POWERDOWN + LINK OFF`，即最高省电档）。

---

## 2. 内核反汇编与 sysfs 定位的四大待机漏电根因

| 优先级 | 根因模块 | 硬证据（反汇编 / sysfs / IRQ） | V2.4 仅休眠期治理策略 | 预估降耗 |
| :--- | :--- | :--- | :--- | :--- |
| **P0** | **SoundWire / WCD9390 / LPASS 音频链整夜常活** | `wcd939x_codec_set_jack` 对 `sdw:2:0:0217:010e:00:4` 与 `sdw:3:0:0217:010e:00:3` 调用 `pm_runtime_forbid()`（`ctrl=on`, `susp_ms=0`）；且 `wcd939x-sdw`、`soundwire-qcom`、`rx_macro`、`tx_macro`、`va_macro`、`lpass-lpi-pinctrl` **均无 system `suspend` 回调**（`t2_5` dmesg 全为 `0 usecs`），仅支持 `runtime_suspend`。结果导致 8 个 LPASS 设备与 `6800000.remoteproc`（`use=4`）在整夜 `s2idle` 中永不折叠。对比：`wsa_macro` 与 `audio-codec` 已可正常休眠 `99.99%` 时间。 | `tb-power-v2-sleep pre` 在确认无活动 ALSA PCM 流后，临时将 5 级级联节点的 `autosuspend_delay_ms` 从 `3000ms` 缩至 `50ms`，将两个 `sdw:*` 从设备 `control` 临时置 `auto`，有界轮询 ≤1.5s 确认全部折叠（典型 ~0.35s）；`post` 唤醒立即还原 `delay` 与 `control=on`，完全不影响亮屏音频与耳机插拔检测。 | **~40–100 mW**（并释放 LPASS/Q6PRM 对 ADSP 折叠的阻塞） |
| **P0** | **ADSP 传感器核心 (`SSC`) 60Hz 持续采样不断流** | `tb-als-claim` 24×7 持有 `ClaimLight()` + `ClaimAccelerometer()`；实测 `iio-sensor-proxy` 58.3 ctxt/s、`ipcc_0` 67.3 IRQ/s、`glink-smem` 69.3 IRQ/s。`iio-sensor-proxy` 不监听 `PrepareForSleep`，休眠冻结用户态后 QMI SSC 流仍打开，持续阻止 ADSP 进岛休眠与 SM8650 AOSS 睡眠 (`AOSD`)。反汇编证实 `iio-sensor-proxy` 注册了 `termination_signal_handler`（`SIGTERM` → `g_main_loop_quit` → `ssc_sensor_*_close_sync`），且 `tb-als-claim` 已内置 `Gio.bus_watch_name` 自动重认领。 | 复用本机已验证的 `tb-usb-idle-safe` + `tb-usb-idle-resume` 原生 systemd 模式：通过 `iio-sensor-proxy.service.d/20-tb-power-v2-sleep.conf`（`Conflicts=sleep.target`, `Before=sleep.target`, `TimeoutStopSec=5`）在进休眠前优雅停流；唤醒后由 `tb-sensors-resume.service` 异步无阻塞拉起（**0ms 唤醒延迟**），`tb-als-claim` 自动恢复自动旋转与光感。同时为 `tb-sensor-recover.service` 加 `Conflicts=sleep.target` 防止竞态。 | **~50–150 mW**（并解锁 ADSP 岛休眠与 `AOSD`） |
| **P1** | **WCN7850 蓝牙休眠未断电 (`qca_suspend` 仅 IBS)** | 反汇编 `hci_uart.ko` 证实：`qca_suspend` 仅发送 IBS `0xFE` 并关串口时钟，**不调用 `qca_power_off()`**，导致 `wcn7850-pmu` 蓝牙单元与 BLE 链路在整夜 `s2idle` 持续供电；而 `qca_close()` 会直接调用 `qca_power_off()` → `pwrseq_power_off()`（释放 `wcn7850-pmu` BT 供电）。同时 `mhi0/power/wakeup` 为 `enabled` 且未被屏蔽。 | 在 `tb-powerd` 同步线上 Dec 19 基线（完整保留 `AC_RESIDENT_PATCH_V1` 与电源键/Pogo 防误触修复）基础上，持有 `logind` **`delay`** 抑制锁：仅在**电池休眠**且蓝牙原本开启时，在 `PrepareForSleep(true)` 记录已连 MAC（如蓝牙外设）并执行 `rfkill block bluetooth`（触发 `qca_power_off`，从第 0 分钟省电、无需 10 分钟 RTC 唤醒）；唤醒后异步解封并重连（**0ms 亮屏延迟**）。插电休眠或原本已关蓝牙时零动作。同时在 `tb-power-v2-sleep` 中保存并临时屏蔽 `mhi0/power/wakeup`。 | **~30–80 mW**（电池休眠即时生效） |
| **P2** | **线上代码与工作区漂移 + 缺乏 `qcom_stats` 闭环遥测** | 线上 `/usr/lib/systemd/system-sleep/tb-power-v2-sleep` 停留在 Dec 15 旧版（缺少 `cycles.jsonl` 记录）；工作区 `tb_powerd.py` 落后于线上 Dec 19 补丁。 | 双向对齐基线并在 `tb-power-v2-sleep` 中自动采集主线 `qcom_stats.ko` 的单域 debugfs 文件（`aosd`、`cxsd`、`apss`、`adsp`、`adsp_island`、`cdsp`、`wpss`）休眠前后增量，写入 `0644` 权限 `/var/log/tb-power-v2-cycles.jsonl`，配套 `tb-powerctl standby-audit` 与 `tb-powerctl cycles`。 | 可量化闭环验证每次睡眠的 `mW` 与 `AOSD/CXSD/ADSP` 驻留率 |

---

## 3. 严格遵守的硬件与架构安全红线

1. **GPU / GMU (`3d00000.gpu`, `3d6a000.gmu`)**：反汇编 `/boot/tb710fu-dppm-msm.ko` 证实 `adreno_system_suspend` 无条件调用 `pm_runtime_force_suspend`（423 µs 下电），亮屏期必须持续固定 `power/control=on` 以防止 GMU fence timeout 死机。
2. **USB / QMP Combo PHY (`a600000.usb`, `88e8000.phy`)**：严禁修改 `/usr/local/lib/tb-usb-idle-safe/policy.py`（SHA256 校验保护），严禁修改 `a600000.usb/power/autosuspend_delay_ms=5000` 或在 `PM: suspend entry` 前强行触发 runtime suspend，以完整保留 `tb-qmp-presleep/launch.py` 对 `['PM: suspend entry (s2idle)', 'TBQMP USB init mode=2 result=0', 'PM: suspend exit']` 的日志证明契约。
3. **UFS (`1d84000.ufshc`)**：已实测 `spm_lvl=5` 即 `POWERDOWN + LINK OFF` 最高省电档，保持不变。
4. **防死锁与零黑屏**：`tb-power-v2-sleep` 内绝不调用同步 `systemctl`/`nmcli`；安装与回滚绝不在线 `restart systemd-logind.service`；安装时不重启 `iio-sensor-proxy`、`NetworkManager`、`bluetooth`、`pipewire`、`tb-usb-idle-safe` 或任何 GUI 进程。
5. **不碰内核启动参数**：`clk_ignore_unused pd_ignore_unused regulator_ignore_unused` 属启动期参数且需重启验证，列为未来独立评估项，本次不修改引导配置。

---

## 4. 部署、验收与回滚命令

### 一键无感部署（仅重启轻量后台 `tb-powerd`，不打扰当前工作）
```bash
sudo ./scripts/install.sh
```

### 部署后立即可执行的只读基线检查（含 `qcom_stats`）
```bash
sudo tb-powerctl standby-audit
```

### 下一次自然电池休眠醒来后查看实测功耗与 `AOSD/CXSD/ADSP` 折叠结果
```bash
tb-powerctl cycles
cat /run/tb-power-v2-sleep.log | tail -n 20
```

### 一键无感回滚至升级前快照
```bash
sudo ./scripts/rollback.sh
```

### 按需单开关微调（修改 `/etc/tb-powerd.conf` 的 `[standby]` 段即可，无需改代码）
- `bt_power_off_on_battery_suspend = true|false`
- `collapse_soundwire_audio = true|false`
- `mask_mhi0_wakeup = true|false`
- `quiesce_adsp_sensors = true|false`
