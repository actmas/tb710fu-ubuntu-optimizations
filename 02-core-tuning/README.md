# 02 — Core 6-Core SM8650 Scheduling, Zero-Polling Daemons, Battery Charge Protection & Security

Tailored specifically for the **Lenovo Xiaoxin Pad Pro GT (`TB710FU`)** 6-core Qualcomm SM8650 (`soc_id=696`, rev `2.0`: `1× A520 + 4× A720 + 1× X4`, `cpu1`/`cpu5` fused off).

## Measured Results (Stage 2–16 + Wave 1–18)

| Metric | Before | After | Impact |
| :--- | :--- | :--- | :--- |
| `apps_rsc` interrupts | `3,249 /s` | **`239 /s`** | **-92.6%**, core temp **-16 to -17 °C** |
| Single-core idle freq lock (`cpu0`/`cpu6`/`cpu7`) | Pinned at MAX (`schedutil` + `uclamp_min_rt=1024`) | Tuned `ondemand` + `uclamp_min_rt=0` | Full idle downclocking + **3.302 GHz Cortex-X4 turbo boost** on AC `performance` |
| Custom system & sensor daemons idle wakeups | ~446,000+/day timer polls + `iio-sensor-proxy 61.3/s` | **15/15 daemons at `0.00/s`** | ADSP `ipcc_0/glink-smem` **`47.0/s → 0.67/s (-98.6%)`** |
| UFS 4.0 root storage (`sda`) | `201.5 MHz` floor / `1024 KB` read-ahead | `100 MHz` floor, `scheduler=none`, `256 KB` | Persisted across reboot via udev + tmpfiles |
| PipeWire RT audio at boot | 50 s `RTKit NoReply` login stall | `@pipewire` native `RTPRIO=88 / NI=-11` | Zero login audio stall |

## Scripts & Submodules

| Path | Purpose | Rollback |
| :--- | :--- | :--- |
| `apply-boot-and-memory.sh` | Boot speedup (`tb710fu-torch` fix, direct `/dev/dri/card0` wait, async camera/touch/wifi-regdom, Wave 18 `tb-sensor-recover.timer` `OnBootSec=90s` fix), **6 GiB ZSTD ZRAM** (falls back to `lzo-rle`), THP `madvise`, UFS `none + 256 KB`, UPower 3% `PowerOff`, AC-only maintenance drop-ins, `@pipewire` RT group, `earlyoom`, Lenovo touchpad quirk | Standard drop-ins & `.bak-opt` backups |
| `setup-power-profiles.sh` + `apply-core-tuning.sh` | Installs `tuned-ppd` + Stage 13 / Wave 2 `power-policy.py` (single-core `ondemand` + Cortex-X4 `3.302 GHz` AC boost + NM/resume Wi-Fi & UFS refresh), `uclamp_min_rt=0`, disables `irqbalance`, hardens `earlyoom`, smooths VM writeback | `rollback-core-tuning.sh` |
| `zero-polling-daemons/install-zero-polling.sh` | Stages 6–16 event-driven upgrades (`tb-audio-effects`, `tb-brightness-control`, `tb-seat-local.py`, `tb-torch-daemon.py`, `tb710fu-double-tap-wake`, `tb-macro-hardware.py`, `tb-rear-camera-session.py`) | `--rollback` |
| `battery-charge-and-pd/install-charge-and-pd.sh` | Hardware PMIC charge protection (`tb-charge-ctl`, Wave 9 NVMEM cold-boot fix: 80% desk / cool 3A / 90% / 100%), USB-PD 3.0 `source`/`sink` (`tb-usb-pd` 8860 mAh reverse power bank), and GNOME 50 tile `tb-charge-limit@local` | `--rollback` |
| `storage-and-security/install-storage-and-gamepads.sh` | Hardware AES-256-XTS LUKS2 encrypted vault (`tb-vault`) + PS5/PS4/Switch/Xbox/8BitDo/Logitech gamepad `uaccess` udev rules | `--rollback` |
| `fix-adsp-battery-boot.sh` | Installs `tb-battery-recover.service` to auto-recover wedged ADSP / `pmic_glink` / LPASS at boot | `systemctl disable tb-battery-recover.service` |
| `apply-snap-and-timers.sh` | Cleans disabled Snap revisions, disables `motd-news.timer` & completed firstboot units, weekly `man-db.timer` | `rollback-snap-and-timers.sh` |
| `optional/disable-pen-restore-144hz.sh` & `optional/setup-ssh-firewall.sh` | Optional stylus disable and pure `nftables` SSH guard (`table inet ssh_guard`) | `--rollback` |
