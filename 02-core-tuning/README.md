# 02 — Core 6-Core SM8650 Scheduling, Thermal, Memory & Boot Tuning

Tailored specifically for the **Lenovo Xiaoxin Pad Pro GT (`TB710FU`)** 6-core Qualcomm SM8650 (`soc_id=696`, rev `2.0`: `1× A520 + 4× A720 + 1× X4`, `cpu1`/`cpu5` fused off).

## Measured Results (`apply-core-tuning.sh`)

| Metric | Before | After | Delta |
| :--- | :--- | :--- | :--- |
| `apps_rsc` interrupts | `3,249 /s` | **`239 /s`** | **-92.6%** |
| `IPI0` / `IPI5` | baseline | `-81.0%` / `-87.9%` | Eliminated 0.5 ms slice/schedutil storm |
| Kernel `%sy` overhead | `18.9%` | **`4.7%`** | `sugov` CPU near zero |
| Core temperature (steady workload) | baseline | **-16 to -17 °C** | Major thermal headroom gain |
| UFS 4.0 idle floor | stuck at `201.5 MHz` | **`100 MHz`** | Lower idle storage power |

## Scripts Included

| Script | Purpose | Rollback |
| :--- | :--- | :--- |
| `apply-boot-and-memory.sh` | Consolidated boot speedup (fixes `tb710fu-torch` crash loop, direct `/dev/dri/card0` wait for `tb-panel-cycle`, async camera/touch/wifi-regdom, disables failing `tb710fu-mtp@`, `apport`, `fwupd-refresh`), **6 GiB `lzo-rle` ZRAM**, THP `madvise`, UFS 256 KB `read_ahead`, `earlyoom`, Lenovo touchpad `libinput` quirk | Standard systemd drop-ins & `.bak-opt` backups |
| `setup-power-profiles.sh` | Installs `tuned-ppd` with TB710FU-safe profiles to unlock GNOME 3-mode Performance / Balanced / Power Saver switcher and invokes `apply-core-tuning.sh` | `rollback-core-tuning.sh` |
| `apply-core-tuning.sh` | Deploys tuned 6-core `power-policy.py` (EEVDF `base_slice_ns=2100000`, `rate_limit_us=1500/2000/4000`, `gpu_poll=25/30/50 ms`, `ufs_min=100 MHz`, `cpuidle=teo`), disables ineffective `irqbalance`, hardens `earlyoom` critical-daemon `--avoid` whitelist, smooths VM dirty writeback (`256M`/`64M`, `watermark_boost_factor=0`) | `rollback-core-tuning.sh` |
| `fix-adsp-battery-boot.sh` | Installs `tb-battery-recover.service` to auto-recover wedged ADSP / `pmic_glink` / LPASS at boot (fixes 0% battery `-EAGAIN` & missing ALSA soundcard boot race) | `systemctl disable tb-battery-recover.service` |
| `apply-snap-and-timers.sh` | Cleans disabled old Snap revisions & 0-connection `gaming-graphics-core26`, disables `motd-news.timer` & completed firstboot units, changes `man-db.timer` to weekly | `rollback-snap-and-timers.sh` |
| `optional/disable-pen-restore-144hz.sh` | Optional: disables Lenovo AP600U stylus service & blacklists trial kernel modules if you do not use a stylus | Remove `/etc/modprobe.d/99-disable-pen.conf` |
| `optional/setup-ssh-firewall.sh` | Optional: pure **`nftables`** SSH guard (`table inet ssh_guard`; avoids `ufw`/`xt_comment` kernel incompatibility). Supports `TRUSTED_LAN_CIDR="192.168.x.0/24"` | `sudo bash optional/setup-ssh-firewall.sh --rollback` |

> All scripts strictly preserve hardware red lines (`3d00000.gpu`/`3d6a000.gmu` PM = `on`, `a600000.usb` QMP contract, `apt-mark hold` packages, fused-off `CPU1`/`CPU5`).
