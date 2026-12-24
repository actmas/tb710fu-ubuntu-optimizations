# TB710FU Power V2.1 — 唤醒延迟分析与优化方案

## 1. 已确认的唤醒关键路径瓶颈（严格区分数据来源）

1. **内核 `early resume` 阶段（数据来源：T2.5 `pm_test platform` 实测，待真实 `s2idle` 复核）**：
   - `ath12k_wifi7_pci 0000:01:00.0` (`pci_pm_resume_early`)：**`3134.62 ms`（3.13 秒）**
   - `qcom-pcie 1c00000.pcie` (`genpd_resume_noirq`)：**`474.19 ms`（0.47 秒）**
   - `PM: resume of devices complete`：**`251.48 ms`**
2. **用户态与 `systemd-sleep` 阶段（数据来源：T5 真实 `s2idle` 用户日志）**：
   - `03:18:02` `gnome-shell` 解冻 → `03:18:04` `tb-power-key` 完成 `dpms=['On'] panel_active=Y bl_power=0 brightness=645`（`2s`）。
   - `tb-battery-deep-idle-restore.service`（仍在 `suspend.target.wants` 中启用，但 `tb-battery-deep-idle.timer` 已 `disabled` 且 `tb-power-v2-sleep` 不再触发它）会在唤醒后执行 `sleep 2` 并并发调用 `tb-pogo-power.sh on` 与 `nmcli`。

## 3. A/B/C 单变量真实 `s2idle` 实测对比（2026-12-15）

| 实验组 | 配置变量 | `noirq resume` | `early resume` | `resume` | 体感亮屏 | 结论 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **A 组** | 旧恢复服务启用 + Wi-Fi 开启 | `479.93 ms` | `3131.08 ms` | `245.39 ms` | **~5.0s** | 第一阶段 ≤5s 达标 |
| **B 组** | 停用 `tb-battery-deep-idle-restore` + Wi-Fi 开启 | — | — | — | **~5.0s** | 消除并发重绑，旧 `sleep 2` 不在关键路径 |
| **C 组** | B 组 + `nmcli radio wifi off` | `477.71 ms` | `3123.48 ms` | `248.75 ms` | **~4.5s** | 关闭 Wi-Fi **无法跳过** `ath12k` 3.12s 回调 |

## 4. 结论
- **用户态优化已基本见顶**（仅占 ~1.1s，包含 GNOME 解冻与安全锁屏）。
- **核心瓶颈在内核驱动**：`ath12k_wifi7_pci` `pci_pm_resume_early`（3.12s）+ `qcom-pcie`（0.48s）占总唤醒延迟的 **~77%**。如需继续压缩至 ≤3s / ≤1.5s，需后续专门评估 `ath12k` 内核休眠/恢复流程。
