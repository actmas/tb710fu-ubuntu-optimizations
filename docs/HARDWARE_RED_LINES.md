# TB710FU / SM8650 Hardware Red Lines & Safety Guide

> **Read this before modifying kernel parameters, sysfs nodes, power policies, or system packages on the Lenovo Xiaoxin Pad Pro GT (`TB710FU`).**

These invariants were established through kernel disassembly, live sysfs/debugfs audits, and multi-day soak tests on Ubuntu 26.04 LTS (`7.2.6-tb710fu-20261124`). Every script in this repository strictly respects them.

---

## 1. Adreno 750 GPU & GMU Runtime PM Must Remain `on`
- **Nodes**:
  - `/sys/bus/platform/devices/3d00000.gpu/power/control` → **`on`**
  - `/sys/bus/platform/devices/3d6a000.gmu/power/control` → **`on`**
- **Why**: Setting runtime PM to `auto` during active screen-on workloads triggers GMU fence timeouts and full GPU lockups. During system sleep (`s2idle`), `adreno_system_suspend` calls `pm_runtime_force_suspend` unconditionally (~423 µs), so keeping runtime PM `on` while awake has zero standby penalty.

## 2. `CPU1` & `CPU5` Are Hardware Fused-Off (6-Core SM8650 `soc_id=696`)
- **Topology**: `1× Cortex-A520 (cpu0)` + `4× Cortex-A720 (cpu2,3,4,6)` + `1× Cortex-X4 (cpu7)`.
- **Offline list**: `cpu1`, `cpu5` are permanently disabled in silicon/PSCI (`soc_id=696`, rev `2.0`).
- **Rule**: Never try to force-online `cpu1`/`cpu5`, and avoid aggressive `500 µs` `schedutil/rate_limit_us` or `500 µs` EEVDF `base_slice_ns` that overload the single A520 (`cpu0`) with `apps_rsc` IRQ storms (`3,200+ IRQ/s`).

## 3. Type-C USB Controller (`a600000.usb`) & QMP Pre-Sleep Contract
- **Nodes**: `/sys/bus/platform/devices/a600000.usb/power/autosuspend_delay_ms` (`5000`), `power/control` (managed exclusively by `tb-usb-idle-safe` if installed).
- **Rule**: Do not force `a600000.usb` into runtime suspend from generic udev power-save rules or pre-sleep hooks; doing so breaks Type-C DP Alt-Mode / QMP Combo PHY state recovery across suspend/resume.

## 4. Dual-DSI Panel (`NT36532`) + External DP/HDMI MDP FIFO Underflow
- **Symptom**: Running `PowerSaveMode 3 → 0` DPMS cycling (or running `DSI-1` at 144 Hz simultaneously with a high-refresh external DP monitor) triggers SM8650 MDP FIFO underflow, leaving the screen black with backlight stuck on.
- **Rule**: Cap `DSI-1` to `≤ 120 Hz` when an external monitor is connected (`tb-external-display-guard.py`), and never run DPMS `3 → 0` recovery in GDM while DP/HDMI is connected (`fix-gdm-logout-blackscreen.sh`).

## 5. Custom Held Packages (`apt-mark hold`) & Firewall (`nftables` vs `ufw`)
- **Held packages**: The TB710FU Ubuntu image holds custom-patched system packages (e.g., `systemd`, `udev`, `bluez`, `wireplumber`, `xorg`). **Never run `apt-mark unhold` blindly** before `apt upgrade`.
- **Firewall**: The custom `7.2.6-tb710fu` kernel does not ship `xt_comment`, which causes `ufw` / `iptables` forward chains to conflict with container/NAT tooling. Always use pure **`nftables`** with isolated `table inet <name>` tables instead of `ufw`.

## 6. Pogo Keyboard GPIO137 Wakeup Bug (`-EBUSY` Suspend Abort)
- **Symptom**: When the magnetic Lenovo Pogo keyboard is attached and unpowered, GPIO137 (`pogo-keyboard`) repeatedly aborts `s2idle` with `-EBUSY (-16)`.
- **Rule**: Keep `/sys/bus/platform/devices/pogo-keyboard/power/wakeup` set to `disabled` via `06-pogo-keyboard/fix-pogo-suspend.sh`.

## 7. Never Restart `systemd-logind` Online
- Restarting `systemd-logind.service` while a Wayland GNOME session is active kills the graphical seat and causes a black screen. Only use `systemctl reload systemd-logind.service` (or reboot) when updating `/etc/systemd/logind.conf.d/`.
