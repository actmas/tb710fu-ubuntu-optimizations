# 03 — Unified Power Management V2.5 (`tb-powerd` + Full Audio/LPASS/ADSP Deep Collapse)

System-level, event-driven power management daemon (`tb-powerd.service`), `s2idle` deep-collapse hook (`tb-power-v2-sleep`), and Wave 5/9/16 unified suspend/resume state guard (`95-tb710fu-opt-resume`).

## Highlights (V2.5)

- **Single authoritative power FSM** (`ACTIVE → IDLE/LOCKED → SUSPENDING → SUSPENDED → RESUMING → ERROR`) covering GNOME, GDM, TTY, and logout.
- **Full Audio/LPASS/ADSP Sleep Closure (V2.5)**:
  1. **PipeWire Speaker Sink Suspend + AW882xx Quad-Amp Shutdown**: During `PrepareForSleep(true)`, suspends `alsa_output.platform-sound.pro-output-0` so `/dev/snd/pcmC0D0p` closes (powering down all 4 AW882xx PAs, stopping SECONDARY TDM clocks, closing the ADSP Q6APM graph, and unblocking `AOSD/CXSD`). On resume, asynchronously unsuspends + primes audio and hardware-verifies all 4 AW882xx registers (`0-0034..0-0037`) with automatic self-healing.
  2. **SoundWire / WCD9390 / LPASS collapse** (decoupled from `pcm0p` TDM in V2.5).
  3. **ADSP SSC 60 Hz sensor quiesce** via `iio-sensor-proxy` `Conflicts=sleep.target` + async `tb-sensors-resume.service` (0 ms wake delay).
  4. **WCN7850 Bluetooth battery-sleep power-off** (`rfkill block` → `qca_power_off`) + async wake reconnect; `mhi0` wakeup masking; closed-loop **`qcom_stats`** (`aosd`, `cxsd`, `adsp`, `adsp_island`) + AW882xx telemetry in `/var/log/tb-power-v2-cycles.jsonl`.
- **Unified Suspend/Resume Guard (`95-tb710fu-opt-resume`)**: Cleanly stops active hotspot, USB gadgets (`g_display`, `g_av`, `g_pro`), and `tb-usbipd` pre-sleep, and asynchronously restores charge limit, optional WoWLAN, X4 profile, and previously active hotspot post-wake (0 ms wake delay).

## Install, Inspect & Rollback

```bash
# Dry-run preflight (read-only, no sudo needed)
bash scripts/install.sh --dry-run

# Atomic install (creates timestamped backup in /var/backups/tb710fu-power-v2/)
sudo bash scripts/install.sh

# Optional: install Wave 16 unified suspend/resume guard for hotspot/USB gadgets/charge limit
sudo bash scripts/install-opt-resume-hook.sh

# Inspect status, standby baseline, or sleep-cycle power telemetry
tb-powerctl status
sudo tb-powerctl standby-audit
tb-powerctl cycles

# Run offline mock-sysfs unit tests
python3 scripts/test_standby_v24.py

# Rollback
sudo bash scripts/rollback.sh
sudo bash scripts/install-opt-resume-hook.sh --rollback
```

See [`docs/ARCHITECTURE_V2.md`](docs/ARCHITECTURE_V2.md) and [`docs/STANDBY_DEEP_COLLAPSE_V2_4.md`](docs/STANDBY_DEEP_COLLAPSE_V2_4.md) for deep technical details.
