#!/usr/bin/env bash
# TB710FU Unified system-sleep hook (V2.5 — Full Audio/LPASS/ADSP Deep-Collapse)
# - Safety Red Line: Preserves GPU/GMU pinned ON (prevents GMU fence timeout;
#   adreno_system_suspend unconditionally calls pm_runtime_force_suspend in s2idle)
# - Safety Red Line: Preserves USB/PHY autosuspend_delay_ms=5000 contract with
#   tb-usb-idle-safe & tb-qmp-presleep (guard.py / launch.py)
# - Opt 1 (V2.4/V2.5): Pre-suspend collapse of SoundWire/WCD9390/LPASS audio chain
#   (5-tier cascade: sdw:* -> sdw-master-* -> 6ad0000/6d30000.soundwire ->
#   6ac0000/6ae0000/6d44000.codec + 6e80000.pinctrl), full exact restore on wake.
#   V2.5 decouples SoundWire gating from card0/pcm0p (SECONDARY TDM on main TLMM,
#   quiesced separately by tb-powerd) and records pcm0p + AW882xx shutdown telemetry.
# - Opt 4a (V2.4): Masks mhi0/power/wakeup during s2idle (restored on wake)
# - Unbinds/rebinds pogo-keyboard & logs per-cycle power + qcom_stats (AOSD/CXSD)
#   telemetry to /var/log/tb-power-v2-cycles.jsonl
set -u

[ "${2:-}" = suspend ] || [ "${2:-}" = suspend-then-hibernate ] || [ "${2:-}" = hybrid-sleep ] || exit 0

SYSFS_ROOT="${TB_POWER_SYSFS_ROOT:-/sys}"
PROC_ROOT="${TB_POWER_PROC_ROOT:-/proc}"
RUN_ROOT="${TB_POWER_RUN_ROOT:-/run}"
LOG_ROOT="${TB_POWER_LOG_ROOT:-/var/log}"
DEBUGFS_ROOT="${TB_POWER_DEBUGFS_ROOT:-/sys/kernel/debug}"
CONF_FILE="${TB_POWER_CONF_FILE:-/etc/tb-powerd.conf}"
POGO_SCRIPT="${TB_POWER_POGO_SCRIPT:-/usr/local/sbin/tb-pogo-power.sh}"

STATE_DIR="$RUN_ROOT/tb-power-v2-sleep"
LOG_FILE="$RUN_ROOT/tb-power-v2-sleep.log"
BT_RECONNECT_FILE="$RUN_ROOT/tb-power-v2-bt-reconnect"
POGO_BOUND_MARK="$RUN_ROOT/tb-power-v2-pogo-bound"
CYCLES_FILE="$LOG_ROOT/tb-power-v2-cycles.jsonl"
DRV_LINK="$SYSFS_ROOT/bus/platform/drivers/lenovo,lenovo_keyboard/pogo-keyboard"

LPASS_PLATFORM_NODES=(
  "6ad0000.soundwire"
  "6d30000.soundwire"
  "6ac0000.codec"
  "6ae0000.codec"
  "6d44000.codec"
  "6e80000.pinctrl"
)

log_msg() {
  local msg="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
  echo "$msg"
  echo "$msg" >> "$LOG_FILE" 2>/dev/null || true
}

read_conf_bool() {
  local section="$1" key="$2" default="$3" val=""
  if [ -r "$CONF_FILE" ]; then
    val="$(awk -v sec="[$section]" -v k="$key" '
      BEGIN { in_sec = 0 }
      /^[[:space:]]*\[/ {
        line = $0
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
        in_sec = (line == sec)
        next
      }
      in_sec && $0 !~ /^[[:space:]]*[#;]/ {
        split($0, parts, "=")
        if (length(parts) >= 2) {
          lhs = parts[1]
          gsub(/^[[:space:]]+|[[:space:]]+$/, "", lhs)
          if (lhs == k) {
            rhs = substr($0, index($0, "=") + 1)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", rhs)
            print tolower(rhs)
            exit
          }
        }
      }
    ' "$CONF_FILE" 2>/dev/null || true)"
  fi
  case "$val" in
    1|true|yes|on) echo "1" ;;
    0|false|no|off) echo "0" ;;
    *) echo "$default" ;;
  esac
}

save_and_set() {
  local path="$1" val="$2" key="$3"
  [ -w "$path" ] || return 0
  mkdir -p "$STATE_DIR"
  cat "$path" > "$STATE_DIR/$key" 2>/dev/null || true
  printf '%s\n' "$val" > "$path" 2>/dev/null || true
}

restore_saved() {
  local path="$1" key="$2"
  [ -r "$STATE_DIR/$key" ] && [ -w "$path" ] || return 0
  cat "$STATE_DIR/$key" > "$path" 2>/dev/null || true
}

save_entry_to_manifest() {
  local manifest="$1" path="$2" val="$3" key="$4"
  [ -w "$path" ] || return 0
  mkdir -p "$STATE_DIR"
  cat "$path" > "$STATE_DIR/$key" 2>/dev/null || true
  printf '%s\t%s\n' "$key" "$path" >> "$STATE_DIR/$manifest"
  printf '%s\n' "$val" > "$path" 2>/dev/null || true
}

restore_manifest() {
  local manifest="$1"
  [ -r "$STATE_DIR/$manifest" ] || return 0
  while IFS=$'\t' read -r key path; do
    [ -n "${key:-}" ] && [ -n "${path:-}" ] || continue
    restore_saved "$path" "$key"
  done < "$STATE_DIR/$manifest"
}

soundwire_pcm_running() {
  local f state
  for f in "$PROC_ROOT"/asound/card*/pcm*/sub*/status; do
    [ -r "$f" ] || continue
    # card0/pcm0p is MultiMedia1 -> SECONDARY_TDM (main TLMM f100000.pinctrl +
    # I2C AW882xx amps), completely independent of WCD9390 SoundWire/LPASS LPI nodes.
    # Only codec/SoundWire PCMs (pcm1p/pcm2c) or external cards gate SoundWire collapse.
    case "$f" in
      */asound/card0/pcm0p/sub*/status) continue ;;
    esac
    state="$(head -n 1 "$f" 2>/dev/null || true)"
    case "$state" in
      *RUNNING*|*DRAINING*) return 0 ;;
    esac
  done
  return 1
}

collapse_soundwire_pre() {
  if soundwire_pcm_running; then
    log_msg "pre: LPASS/SoundWire collapse skipped (SoundWire/codec ALSA PCM active)"
    echo "skipped_pcm_active" > "$STATE_DIR/lpass_collapse_mode"
    return 0
  fi

  local idx=0 d base p
  # Step 1: Temporarily shorten autosuspend_delay_ms across the 5-tier cascade
  # (default 3000ms x 4 tiers = 12s; 50ms allows full cascade in ~300ms).
  for d in "$SYSFS_ROOT"/bus/soundwire/devices/sdw:* "$SYSFS_ROOT"/bus/soundwire/devices/sdw-master-*; do
    [ -d "$d" ] || continue
    p="$d/power/autosuspend_delay_ms"
    if [ -w "$p" ]; then
      idx=$((idx + 1))
      save_entry_to_manifest "sdw_delay_restore.tsv" "$p" "50" "sdw_delay_${idx}"
    fi
  done
  for base in "${LPASS_PLATFORM_NODES[@]}"; do
    p="$SYSFS_ROOT/bus/platform/devices/$base/power/autosuspend_delay_ms"
    if [ -w "$p" ]; then
      idx=$((idx + 1))
      save_entry_to_manifest "sdw_delay_restore.tsv" "$p" "50" "sdw_delay_${idx}"
    fi
  done

  # Step 2: Allow WCD9390 SoundWire slaves (forbidden by wcd939x_codec_set_jack)
  # to enter runtime suspend ONLY for the duration of s2idle.
  local sdw_idx=0
  for d in "$SYSFS_ROOT"/bus/soundwire/devices/sdw:*; do
    [ -d "$d" ] || continue
    p="$d/power/control"
    if [ -w "$p" ]; then
      sdw_idx=$((sdw_idx + 1))
      save_entry_to_manifest "sdw_ctrl_restore.tsv" "$p" "auto" "sdw_ctrl_${sdw_idx}"
    fi
  done

  if [ "$sdw_idx" -eq 0 ]; then
    echo "no_sdw_slaves" > "$STATE_DIR/lpass_collapse_mode"
    return 0
  fi

  # Step 3: Bounded early-exit poll (max 1.5s, 50ms steps) until LPASS nodes suspend.
  local t0 t1 i all_susp st present_cnt susp_cnt
  t0="$(date +%s%3N)"
  all_susp=0
  for i in $(seq 1 30); do
    present_cnt=0
    susp_cnt=0
    for base in "${LPASS_PLATFORM_NODES[@]}"; do
      p="$SYSFS_ROOT/bus/platform/devices/$base/power/runtime_status"
      [ -r "$p" ] || continue
      present_cnt=$((present_cnt + 1))
      st="$(cat "$p" 2>/dev/null || echo unknown)"
      [ "$st" = "suspended" ] && susp_cnt=$((susp_cnt + 1))
    done
    if [ "$present_cnt" -gt 0 ] && [ "$susp_cnt" -eq "$present_cnt" ]; then
      all_susp=1
      break
    fi
    sleep 0.05
  done
  t1="$(date +%s%3N)"
  local elapsed_ms=$((t1 - t0))

  local adsp_use summary=""
  adsp_use="$(cat "$SYSFS_ROOT/bus/platform/devices/6800000.remoteproc/power/runtime_usage" 2>/dev/null || echo na)"
  for base in "${LPASS_PLATFORM_NODES[@]}"; do
    p="$SYSFS_ROOT/bus/platform/devices/$base/power/runtime_status"
    [ -r "$p" ] || continue
    summary="${summary} ${base}=$(cat "$p" 2>/dev/null || echo ?)"
  done
  echo "${all_susp}" > "$STATE_DIR/lpass_all_suspended"
  echo "${elapsed_ms}" > "$STATE_DIR/lpass_collapse_ms"
  if [ "$all_susp" -eq 1 ]; then
    echo "collapsed" > "$STATE_DIR/lpass_collapse_mode"
  else
    echo "partial" > "$STATE_DIR/lpass_collapse_mode"
  fi
  local pcm0p_st="missing"
  if [ -r "$PROC_ROOT/asound/card0/pcm0p/sub0/status" ]; then
    pcm0p_st="$(head -n 1 "$PROC_ROOT/asound/card0/pcm0p/sub0/status" 2>/dev/null | sed 's/^state:[[:space:]]*//')"
  fi
  log_msg "pre: LPASS/SoundWire collapse all_susp=${all_susp} elapsed=${elapsed_ms}ms pcm0p=${pcm0p_st} adsp_use=${adsp_use}${summary}"
}

restore_soundwire_post() {
  # Restore autosuspend delays first, then restore sdw:* power/control=on
  # so WCD9390 MBHC jack detection and audio resume identically to stock.
  restore_manifest "sdw_delay_restore.tsv"
  restore_manifest "sdw_ctrl_restore.tsv"
  if [ -r "$STATE_DIR/sdw_ctrl_restore.tsv" ]; then
    log_msg "post: LPASS/SoundWire restored (adsp_use=$(cat "$SYSFS_ROOT/bus/platform/devices/6800000.remoteproc/power/runtime_usage" 2>/dev/null || echo na))"
  fi
}

bt_is_soft_blocked() {
  local f found=0 blocked=0
  for f in "$SYSFS_ROOT"/class/rfkill/rfkill*; do
    [ -d "$f" ] || continue
    if [ "$(cat "$f/type" 2>/dev/null || true)" = "bluetooth" ]; then
      found=1
      [ "$(cat "$f/soft" 2>/dev/null || echo 0)" = "1" ] && blocked=1
    fi
  done
  [ "$found" -eq 1 ] && [ "$blocked" -eq 1 ]
}

case "${1:-}" in
  pre)
    rm -rf "$STATE_DIR"
    rm -f "$BT_RECONNECT_FILE"
    mkdir -p "$STATE_DIR"

    # 1. Safety Red Line: GPU/GMU stay pinned ON (adreno_system_suspend handles s2idle).
    for d in 3d00000.gpu 3d6a000.gmu; do
      printf '%s\n' "on" > "$SYSFS_ROOT/bus/platform/devices/$d/power/control" 2>/dev/null || true
    done

    # 2. USB & PHY: preserve exact tb-usb-idle-safe / tb-qmp-presleep contract
    #    (never alter a600000.usb/power/autosuspend_delay_ms=5000).
    for d in 88e8000.phy 88e3000.phy a600000.usb; do
      save_and_set "$SYSFS_ROOT/bus/platform/devices/$d/power/control" "auto" "plat_${d}_ctrl"
    done

    t_settle_0="$(date +%s%3N)"
    # 3. V2.4/V2.5 Opt 1: Collapse SoundWire / WCD9390 / LPASS audio chain before s2idle.
    if [ "$(read_conf_bool standby collapse_soundwire_audio 1)" = "1" ]; then
      collapse_soundwire_pre
    else
      echo "disabled" > "$STATE_DIR/lpass_collapse_mode"
    fi
    t_settle_1="$(date +%s%3N)"
    # Ensure at least 200ms settle for USB/PHY as in V2 baseline without adding extra delay.
    if [ $((t_settle_1 - t_settle_0)) -lt 200 ]; then
      sleep 0.2
    fi
    log_msg "pre: settle done; a600000.usb=$(cat "$SYSFS_ROOT/bus/platform/devices/a600000.usb/power/runtime_status" 2>/dev/null || echo unknown)"

    # 4. Pogo keyboard unbind & BT MAC snapshot (skip bluetoothctl if BT already powered off).
    local_bound="0"
    [ -e "$DRV_LINK" ] && local_bound="1"
    echo "$local_bound" > "$STATE_DIR/pogo_was_bound"
    if ! bt_is_soft_blocked && command -v bluetoothctl >/dev/null 2>&1; then
      timeout 2 bluetoothctl devices Connected 2>/dev/null | awk '$1=="Device"{print $2}' > "$STATE_DIR/bt_connected_macs" || true
    fi
    log_msg "pre: pogo bound=$local_bound kb_connect=$(cat "$SYSFS_ROOT/bus/platform/devices/pogo-keyboard/kb_connect_status" 2>/dev/null || echo na)"
    if [ "$local_bound" = "1" ] && [ -x "$POGO_SCRIPT" ]; then
      : > "$POGO_BOUND_MARK"
      t0="$(date +%s%3N)"
      timeout 3 "$POGO_SCRIPT" off 2>/dev/null || true
      t1="$(date +%s%3N)"
      after_bound="0"
      [ -e "$DRV_LINK" ] && after_bound="1"
      log_msg "pre: pogo unbind elapsed=$((t1 - t0))ms bound_after=$after_bound"
    fi

    # 5. Wakeup source masking (V2 baseline + V2.4 mhi0 mask).
    save_and_set "$SYSFS_ROOT/bus/platform/devices/6800000.remoteproc/power/wakeup" "disabled" "wake_adsp"
    save_and_set "$SYSFS_ROOT/bus/platform/devices/32300000.remoteproc/power/wakeup" "disabled" "wake_cdsp"
    save_and_set "$SYSFS_ROOT/bus/spi/devices/spi0.0/power/wakeup" "disabled" "wake_touch"
    save_and_set "$SYSFS_ROOT/bus/platform/devices/pogo-keyboard/power/wakeup" "disabled" "wake_pogo"
    if [ "$(read_conf_bool standby mask_mhi0_wakeup 1)" = "1" ]; then
      save_and_set "$SYSFS_ROOT/bus/mhi/devices/mhi0/power/wakeup" "disabled" "wake_mhi0"
    fi

    # 6. Pre-sleep boundary telemetry (battery + device collapse states + qcom_stats).
    TB_STATE_DIR="$STATE_DIR" TB_SYSFS="$SYSFS_ROOT" TB_PROC="$PROC_ROOT" TB_DEBUGFS="$DEBUGFS_ROOT" \
    python3 -c '
import json, os, pathlib, re, time

S = pathlib.Path(os.environ["TB_SYSFS"])
P = pathlib.Path(os.environ["TB_PROC"])
D = pathlib.Path(os.environ["TB_DEBUGFS"])
ST = pathlib.Path(os.environ["TB_STATE_DIR"])
r = lambda p: p.read_text().strip() if p.exists() else ""

def parse_qcom_stats():
    out = {}
    qdir = D / "qcom_stats"
    if not qdir.is_dir():
        return out
    try:
        entries = sorted(qdir.iterdir())
    except OSError:
        return out
    for fp in entries:
        if not fp.is_file() or fp.name == "ddr_stats":
            continue
        try:
            text = fp.read_text(errors="replace")
        except OSError:
            continue
        # Mainline qcom_stats.ko exposes one file per domain (aosd, cxsd, adsp, adsp_island, apss, cdsp, wpss...)
        # Legacy kernels expose multi-section files (soc_sleep_stats, subsystem_sleep_stats). Handle both.
        multi = fp.name in ("soc_sleep_stats", "subsystem_sleep_stats")
        cur = None if multi else fp.name.lower()
        if cur:
            out.setdefault(cur, {})
        for line in text.splitlines():
            s = line.strip()
            if not s:
                continue
            if ":" not in s:
                cur = s.lower()
                out.setdefault(cur, {})
                continue
            k, v = [x.strip() for x in s.split(":", 1)]
            if not v:
                cur = k.lower()
                out.setdefault(cur, {})
                continue
            if cur:
                lk = k.lower()
                if lk == "count":
                    try: out[cur]["count"] = int(v, 0)
                    except ValueError: pass
                elif "accumulated duration" in lk:
                    try: out[cur]["ticks"] = int(v.split()[0], 0)
                    except ValueError: pass
                elif "client votes" in lk:
                    out[cur]["client_votes"] = v
    return {k: v for k, v in out.items() if v}

bt_blocked = None
for n in sorted((S / "class/rfkill").glob("rfkill*")):
    if r(n / "type") == "bluetooth":
        bt_blocked = (r(n / "soft") == "1")

lpass_states = {}
for dev in ("6ad0000.soundwire", "6d30000.soundwire", "6ac0000.codec", "6ae0000.codec", "6d44000.codec", "6e80000.pinctrl"):
    p = S / "bus/platform/devices" / dev / "power/runtime_status"
    if p.exists():
        lpass_states[dev] = r(p)

pcm0p_raw = r(P / "asound/card0/pcm0p/sub0/status")
pcm0p_first = pcm0p_raw.splitlines()[0].strip() if pcm0p_raw else "missing"
pcm0p_state = pcm0p_first.split(":", 1)[1].strip() if pcm0p_first.startswith("state:") else pcm0p_first

aw_stopped = 0
aw_total = 0
for addr in ("0-0034", "0-0035", "0-0036", "0-0037"):
    rp = S / "bus/i2c/devices" / addr / "reg"
    if not rp.is_file():
        continue
    aw_total += 1
    r01 = r04 = None
    try:
        for line in rp.read_text(errors="replace").splitlines():
            if line.startswith("reg:0x01="):
                r01 = int(line.split("=", 1)[1].strip(), 16)
            elif line.startswith("reg:0x04="):
                r04 = int(line.split("=", 1)[1].strip(), 16)
            if r01 is not None and r04 is not None:
                break
    except (OSError, ValueError):
        pass
    if r01 is not None and r04 is not None and (r01 & 0x0211) == 0 and (r04 & 0x0003) == 0x0003:
        aw_stopped += 1

d = {
  "ts": time.time(),
  "iso": time.strftime("%Y-%m-%d %H:%M:%S"),
  "boot_id": r(P / "sys/kernel/random/boot_id"),
  "boottime": time.clock_gettime(time.CLOCK_BOOTTIME),
  "monotonic": time.clock_gettime(time.CLOCK_MONOTONIC),
  "cap": r(S / "class/power_supply/battery/capacity"),
  "charge": r(S / "class/power_supply/battery/charge_now"),
  "volt": r(S / "class/power_supply/battery/voltage_now"),
  "status": r(S / "class/power_supply/battery/status"),
  "succ": r(S / "power/suspend_stats/success"),
  "fail": r(S / "power/suspend_stats/fail"),
  "bt_soft_blocked": bt_blocked,
  "mhi0_wakeup": r(S / "bus/mhi/devices/mhi0/power/wakeup"),
  "pcm0p_state": pcm0p_state,
  "aw882xx_stopped": aw_stopped,
  "aw882xx_total": aw_total,
  "adsp_use": r(S / "bus/platform/devices/6800000.remoteproc/power/runtime_usage"),
  "lpass_states": lpass_states,
  "lpass_collapse_mode": r(ST / "lpass_collapse_mode"),
  "lpass_all_suspended": r(ST / "lpass_all_suspended"),
  "lpass_collapse_ms": r(ST / "lpass_collapse_ms"),
  "qcom_stats": parse_qcom_stats(),
}
(ST / "cycle_pre.json").write_text(json.dumps(d))
' 2>/dev/null || true

    if [ "$SYSFS_ROOT" = "/sys" ]; then
      timeout 2 journalctl --sync 2>/dev/null || true
    fi
    ;;

  post)
    # 1. Restore SoundWire / LPASS audio chain immediately on wake.
    restore_soundwire_post

    # 2. Restore USB / PHY runtime PM controls.
    restore_saved "$SYSFS_ROOT/bus/platform/devices/88e8000.phy/power/control" "plat_88e8000.phy_ctrl"
    restore_saved "$SYSFS_ROOT/bus/platform/devices/88e3000.phy/power/control" "plat_88e3000.phy_ctrl"
    restore_saved "$SYSFS_ROOT/bus/platform/devices/a600000.usb/power/control" "plat_a600000.usb_ctrl"

    # 3. Restore wakeup settings.
    restore_saved "$SYSFS_ROOT/bus/platform/devices/6800000.remoteproc/power/wakeup" "wake_adsp"
    restore_saved "$SYSFS_ROOT/bus/platform/devices/32300000.remoteproc/power/wakeup" "wake_cdsp"
    restore_saved "$SYSFS_ROOT/bus/spi/devices/spi0.0/power/wakeup" "wake_touch"
    restore_saved "$SYSFS_ROOT/bus/platform/devices/pogo-keyboard/power/wakeup" "wake_pogo"
    restore_saved "$SYSFS_ROOT/bus/mhi/devices/mhi0/power/wakeup" "wake_mhi0"

    # 4. Rebind pogo keyboard if it was bound before suspend.
    if { [ -f "$POGO_BOUND_MARK" ] || { [ -e "$SYSFS_ROOT/bus/platform/devices/pogo-keyboard" ] && [ ! -e "$DRV_LINK" ]; }; } && [ -x "$POGO_SCRIPT" ]; then
      t0="$(date +%s%3N)"
      timeout 4 "$POGO_SCRIPT" on 2>/dev/null || true
      t1="$(date +%s%3N)"
      rm -f "$POGO_BOUND_MARK"
      after_bound="0"
      [ -e "$DRV_LINK" ] && after_bound="1"
      log_msg "post: pogo rebind elapsed=$((t1 - t0))ms bound_after=$after_bound"
    fi

    if [ -s "$STATE_DIR/bt_connected_macs" ]; then
      cp -f "$STATE_DIR/bt_connected_macs" "$BT_RECONNECT_FILE" 2>/dev/null || true
    fi

    # 5. Post-sleep boundary telemetry + average power + qcom_stats deltas.
    if [ -f "$STATE_DIR/cycle_pre.json" ]; then
      TB_STATE_DIR="$STATE_DIR" TB_SYSFS="$SYSFS_ROOT" TB_PROC="$PROC_ROOT" TB_DEBUGFS="$DEBUGFS_ROOT" TB_CYCLES="$CYCLES_FILE" \
      python3 -c '
import json, os, pathlib, time

S = pathlib.Path(os.environ["TB_SYSFS"])
P = pathlib.Path(os.environ["TB_PROC"])
D = pathlib.Path(os.environ["TB_DEBUGFS"])
ST = pathlib.Path(os.environ["TB_STATE_DIR"])
CF = pathlib.Path(os.environ["TB_CYCLES"])
r = lambda p: p.read_text().strip() if p.exists() else ""

def parse_qcom_stats():
    out = {}
    qdir = D / "qcom_stats"
    if not qdir.is_dir():
        return out
    try:
        entries = sorted(qdir.iterdir())
    except OSError:
        return out
    for fp in entries:
        if not fp.is_file() or fp.name == "ddr_stats":
            continue
        try:
            text = fp.read_text(errors="replace")
        except OSError:
            continue
        # Mainline qcom_stats.ko exposes one file per domain (aosd, cxsd, adsp, adsp_island, apss, cdsp, wpss...)
        # Legacy kernels expose multi-section files (soc_sleep_stats, subsystem_sleep_stats). Handle both.
        multi = fp.name in ("soc_sleep_stats", "subsystem_sleep_stats")
        cur = None if multi else fp.name.lower()
        if cur:
            out.setdefault(cur, {})
        for line in text.splitlines():
            s = line.strip()
            if not s:
                continue
            if ":" not in s:
                cur = s.lower()
                out.setdefault(cur, {})
                continue
            k, v = [x.strip() for x in s.split(":", 1)]
            if not v:
                cur = k.lower()
                out.setdefault(cur, {})
                continue
            if cur:
                lk = k.lower()
                if lk == "count":
                    try: out[cur]["count"] = int(v, 0)
                    except ValueError: pass
                elif "accumulated duration" in lk:
                    try: out[cur]["ticks"] = int(v.split()[0], 0)
                    except ValueError: pass
                elif "client votes" in lk:
                    out[cur]["client_votes"] = v
    return {k: v for k, v in out.items() if v}

pre = json.loads((ST / "cycle_pre.json").read_text())
post = {
  "ts": time.time(),
  "iso": time.strftime("%Y-%m-%d %H:%M:%S"),
  "boot_id": r(P / "sys/kernel/random/boot_id"),
  "boottime": time.clock_gettime(time.CLOCK_BOOTTIME),
  "monotonic": time.clock_gettime(time.CLOCK_MONOTONIC),
  "cap": r(S / "class/power_supply/battery/capacity"),
  "charge": r(S / "class/power_supply/battery/charge_now"),
  "volt": r(S / "class/power_supply/battery/voltage_now"),
  "status": r(S / "class/power_supply/battery/status"),
  "succ": r(S / "power/suspend_stats/success"),
  "fail": r(S / "power/suspend_stats/fail"),
  "adsp_use": r(S / "bus/platform/devices/6800000.remoteproc/power/runtime_usage"),
  "qcom_stats": parse_qcom_stats(),
}

sleep_s = round(max(0.0, (post["boottime"] - pre["boottime"]) - (post["monotonic"] - pre["monotonic"])), 2)
wall_s = round(max(0.0, post["ts"] - pre["ts"]), 2)
metrics = {"wall_sec": wall_s, "sleep_sec": sleep_s}

try:
    if pre.get("status") == "Discharging" and post.get("status") == "Discharging" and wall_s > 0:
        wall_h = wall_s / 3600.0
        c0, c1 = int(pre["charge"]), int(post["charge"])
        v0, v1 = int(pre["volt"]), int(post["volt"])
        p0, p1 = int(pre["cap"]), int(post["cap"])
        d_wh = ((c0 - c1) / 1e6) * (((v0 + v1) / 2.0) / 1e6)
        metrics["energy_delta_wh"] = round(d_wh, 4)
        metrics["avg_power_w"] = round(d_wh / wall_h, 4)
        metrics["pct_per_hour"] = round((p0 - p1) / wall_h, 2)
except (ValueError, KeyError, TypeError):
    pass

q_delta = {}
q0 = pre.get("qcom_stats") or {}
q1 = post.get("qcom_stats") or {}
for name in sorted(set(q0.keys()) & set(q1.keys())):
    entry = {}
    if "count" in q0[name] and "count" in q1[name]:
        entry["count_delta"] = q1[name]["count"] - q0[name]["count"]
    if "ticks" in q0[name] and "ticks" in q1[name]:
        dt = max(0, q1[name]["ticks"] - q0[name]["ticks"])
        entry["dur_sec"] = round(dt / 19200000.0, 2)
    if entry:
        q_delta[name] = entry
if q_delta:
    metrics["qcom_stats_delta"] = q_delta

CF.parent.mkdir(parents=True, exist_ok=True)
with CF.open("a") as f:
    f.write(json.dumps({"pre": pre, "post": post, "sleep_sec": sleep_s, "metrics": metrics}) + "\n")
try:
    os.chmod(CF, 0o644)
except OSError:
    pass
' 2>/dev/null || true
    fi
    rm -rf "$STATE_DIR"
    ;;
esac
