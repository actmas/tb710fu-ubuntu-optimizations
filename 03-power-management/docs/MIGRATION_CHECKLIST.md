# TB710FU Power V2 硬件操作迁移对照表

| 硬件/机制 | 旧实现 (`tb710fu-suspend-power` / `pogo-sleep`) | V2 实现 (`tb-power-v2-sleep`) | 结论与依据 |
| :--- | :--- | :--- | :--- |
| **GPU / GMU** (`3d00000.gpu`, `3d6a000.gmu`) | `pre` 阶段强制保持 `power/control=on` | **完全继承**：`pre` 阶段强制 `on` | 防止 GMU fence timeout 死机，必须保留 |
| **USB & PHY** (`88e8000.phy`, `88e3000.phy`, `a600000.usb`) | `pre` 设为 `auto`，`post` 恢复原值 | **完全继承**：保存原值后设 `auto`，`post` 恢复 | 防止 `dwc3-qcom HS-PHY not in L2` 导致 `-EBUSY` 休眠中止 |
| **ADSP / CDSP / 触摸唤醒** (`6800000.remoteproc`, `32300000.remoteproc`, `spi0.0`) | `pre` 设为 `disabled`，`post` 恢复原值 | **完全继承**：保存原值后设 `disabled`，`post` 恢复 | 抑制 ADSP `smp2p` 频繁误唤醒与触摸误唤醒 |
| **Pogo 键盘** (`pogo-keyboard`) | `tb710fu-pogo-sleep` 禁用 wakeup + `tb-pogo-power.sh off` 解绑 | **整合**：`tb-power-v2-sleep` 统一保存并禁用 `pogo-keyboard/power/wakeup`，`post` 恢复 | 配合 `90-tb710fu-pogo-no-wakeup.rules` 消除重复脚本，减少解绑竞态 |
| **霍尔开盖唤醒** (`tb710fu-cover-open-wake`) | 独立 `system-sleep` 钩子按需加载 `tb_cover_wake.ko` | **保留原钩子不动** | 独立内核模块加载逻辑，与 V2 无冲突 |
| **电池 10 分钟深睡** (`tb-battery-deep-idle.timer`) | `pre` 阶段启动 `WakeSystem=true` 定时器 | **暂不主动唤醒**：P2 可靠性验收后再于 P4/P5 评估收益 | 避免引入额外唤醒变量，先确保基础 `s2idle` 稳定 |
| **`logind` 配置** | `zz-tb-controls.conf` + 残缺 `99-tb-nosleep.conf` | `99-tb-power-v2.conf`（仅 `reload`，不在线 `restart`） | 避免 Wayland 黑屏，统一事件所有权 |
