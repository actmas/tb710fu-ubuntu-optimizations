#!/usr/bin/env bash
# TB710FU (Lenovo Xiaoxin Pad Pro GT, 6-core SM8650 soc_id=696)
# Core System Tuning (Stage 2 + Stage 5/6/9/13 + Wave 2 Cortex-X4 3.30GHz Turbo):
#   1. Deploy Stage 13 + Wave 2 power-policy.py:
#      - Single-core ondemand on policy0/policy6/policy7 (fixes schedutil max-freq pin & dcvsh throttling)
#      - Cortex-X4 3.302 GHz turbo boost on AC performance (clean reset on balanced/power-saver)
#      - Full burst frequencies unlocked on balanced; NM StateChanged + PrepareForSleep Wi-Fi/UFS refresh
#      - Move 5 Hz irq/17-smp2p-adsp off Cortex-X4 cpu7
#   2. Set kernel.sched_util_clamp_min_rt_default = 0 (SM8650 reference default)
#   3. Sync /etc/environment.d/80-tb710fu-gpu.conf
#   4. Disable ineffective irqbalance.service on SM8650 GICv3
#   5. Harden earlyoom whitelist & smooth VM dirty writeback
#
# Safety red lines strictly preserved:
#   - NEVER touches 3d00000.gpu / 3d6a000.gmu runtime PM (must remain 'on')
#   - NEVER attempts to online fused-off CPU1 / CPU5
#   - NEVER touches a600000.usb / kernel cmdline / apt-mark hold packages
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Please run with sudo: sudo bash $0" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
BACKUP_ROOT="/var/backups/tb710fu-opt-20261224-stage2"
mkdir -p "$BACKUP_ROOT"

backup_once() {
  local src="$1"
  local rel="${src#/}"
  local dst="${BACKUP_ROOT}/${rel}"
  if [[ -e "$src" && ! -e "$dst" ]]; then
    mkdir -p "$(dirname "$dst")"
    cp -a "$src" "$dst"
  fi
}

echo "=== [1/6] Installing latest Stage 13 + Wave 2 power-policy.py ==="
POLICY_SCRIPT="/usr/local/libexec/tb710fu-droidloom-power/power-policy.py"
install -d -m 0755 "$(dirname "$POLICY_SCRIPT")"
backup_once "$POLICY_SCRIPT"
backup_once "/etc/udev/rules.d/90-tb710fu-power-save.rules"

python3 -m py_compile "${SCRIPT_DIR}/power-policy.py"
install -m 0755 "${SCRIPT_DIR}/power-policy.py" "$POLICY_SCRIPT"

if [[ -f /etc/udev/rules.d/90-tb710fu-power-save.rules ]]; then
  mv -f /etc/udev/rules.d/90-tb710fu-power-save.rules /etc/udev/rules.d/90-tb710fu-power-save.rules.disabled-opt20261224
  udevadm control --reload-rules
fi
systemctl disable tb-power-profile.service 2>/dev/null || true

# Let power-policy.py own Wi-Fi power_save cleanly without NetworkManager overwriting it on roam
if [[ -d /etc/NetworkManager/conf.d ]]; then
  cat <<'EOF' > /etc/NetworkManager/conf.d/zz-tb710fu-wifi-powersave.conf
[connection]
wifi.powersave = 1
EOF
  systemctl reload NetworkManager 2>/dev/null || nmcli general reload 2>/dev/null || true
fi

if systemctl list-unit-files tb710fu-profile-tuning.service --no-legend 2>/dev/null | grep -q tb710fu-profile-tuning; then
  systemctl restart tb710fu-profile-tuning.service
  sleep 1
  systemctl is-active --quiet tb710fu-profile-tuning.service
fi

echo "=== [2/6] Setting SM8650 RT uclamp default = 0 (/etc/sysctl.d/66-tb710fu-rt-uclamp.conf) ==="
cat <<'EOF' > /etc/sysctl.d/66-tb710fu-rt-uclamp.conf
# TB710FU SM8650 reference default (0): prevents microsecond RT IRQ threads on
# single-core A520 (cpu0) / A720 (cpu6) from pinning frequencies at MAX during idle.
kernel.sched_util_clamp_min_rt_default = 0
EOF
sysctl -p /etc/sysctl.d/66-tb710fu-rt-uclamp.conf >/dev/null 2>&1 || true

echo "=== [3/6] Syncing /etc/environment.d/80-tb710fu-gpu.conf ==="
backup_once "/etc/environment.d/80-tb710fu-gpu.conf"
if [[ -f "${REPO_ROOT}/01-gpu-and-video/sync-system-env.sh" ]]; then
  bash "${REPO_ROOT}/01-gpu-and-video/sync-system-env.sh"
fi

echo "=== [4/6] Disabling ineffective irqbalance.service on SM8650 GICv3 ==="
systemctl disable --now irqbalance.service 2>/dev/null || true

echo "=== [5/6] Hardening earlyoom critical daemon whitelist ==="
if command -v earlyoom >/dev/null 2>&1 || systemctl list-unit-files earlyoom.service --no-legend 2>/dev/null | grep -q earlyoom; then
  backup_once "/etc/default/earlyoom"
  cat <<'EOF' > /etc/default/earlyoom
# TB710FU 10GB RAM + 6GB ZRAM earlyoom protection
# Trigger when available RAM <= 5% AND free swap <= 10%; report hourly.
EARLYOOM_ARGS="-m 5 -s 10 -r 3600 --avoid '(^|/)(systemd|init|gnome-shell|Xwayland|pipewire|wireplumber|dbus-broker|sshd|tb-powerd|tuned|tuned-ppd)$' --prefer '(^|/)(chrome|chromium|electron|language_server)'"
EOF
  systemctl enable --now earlyoom.service
  systemctl restart earlyoom.service
fi

echo "=== [6/6] Smoothing VM dirty writeback & reclaim (/etc/sysctl.d/65-tb710fu-zram-tuning.conf) ==="
backup_once "/etc/sysctl.d/65-tb710fu-zram-tuning.conf"
cat <<'EOF' > /etc/sysctl.d/65-tb710fu-zram-tuning.conf
# TB710FU 10GB RAM + ZRAM + UFS 4.0 optimization
vm.page-cluster = 0
vm.swappiness = 100
vm.vfs_cache_pressure = 50
vm.dirty_bytes = 268435456
vm.dirty_background_bytes = 67108864
vm.watermark_boost_factor = 0
fs.inotify.max_user_watches = 524288
fs.inotify.max_user_instances = 1024
EOF
sysctl -p /etc/sysctl.d/65-tb710fu-zram-tuning.conf

echo "Core tuning applied! GPU/GMU PM: $(cat /sys/bus/platform/devices/3d00000.gpu/power/control 2>/dev/null || echo N/A)/$(cat /sys/bus/platform/devices/3d6a000.gmu/power/control 2>/dev/null || echo N/A)"
echo "Rollback: sudo bash ${SCRIPT_DIR}/rollback-core-tuning.sh"
