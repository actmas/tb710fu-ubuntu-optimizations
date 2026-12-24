# 03 — Unified Power Management V2.4 (`tb-powerd` + Standby Deep Collapse)

System-level, event-driven power management daemon (`tb-powerd.service`) and sleep-hook suite (`tb-power-v2-sleep`) for the Lenovo TB710FU.

## Highlights

- **Single authoritative power FSM** (`ACTIVE → IDLE/LOCKED → SUSPENDING → SUSPENDED → RESUMING → ERROR`), works across GNOME, GDM, TTY, and logout states.
- **Standby Deep Collapse (V2.4)** — targets the four root causes of SM8650 `s2idle` overnight drain without affecting screen-on usage:
  1. **SoundWire / WCD9390 / LPASS collapse** during sleep when ALSA PCM is idle (saves ~40–100 mW, unblocks ADSP).
  2. **ADSP SSC 60 Hz sensor quiesce** via `iio-sensor-proxy` `Conflicts=sleep.target` + async `tb-sensors-resume.service` (saves ~50–150 mW, 0 ms wake delay).
  3. **WCN7850 Bluetooth battery-sleep power-off** via `rfkill block` (`qca_power_off`) + async wake reconnect (saves ~30–80 mW, untouched on AC).
  4. **`mhi0` wakeup masking** + closed-loop **`qcom_stats`** (`aosd`, `cxsd`, `adsp`, `adsp_island`) telemetry logged to `/var/log/tb-power-v2-cycles.jsonl`.
- **Clamshell external display support**: configurable `dp_external_lid_suspend = false` and Pogo attach Hall-sensor grace window (`6s`).

## Install, Inspect & Rollback

```bash
# Dry-run preflight (read-only, no sudo needed)
bash scripts/install.sh --dry-run

# Atomic install (creates timestamped backup in /var/backups/tb710fu-power-v2/)
sudo bash scripts/install.sh

# Check status, standby baseline, or sleep-cycle power telemetry
tb-powerctl status
sudo tb-powerctl standby-audit
tb-powerctl cycles

# Run offline mock-sysfs unit tests
python3 scripts/test_standby_v24.py

# Rollback to pre-upgrade snapshot (or --to-v1 for complete removal)
sudo bash scripts/rollback.sh
```

See [`docs/ARCHITECTURE_V2.md`](docs/ARCHITECTURE_V2.md) and [`docs/STANDBY_DEEP_COLLAPSE_V2_4.md`](docs/STANDBY_DEEP_COLLAPSE_V2_4.md) for deep technical documentation.
