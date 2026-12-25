#!/usr/bin/env bash
# TB710FU Consolidated Boot Speedup, Memory (ZRAM/THP/earlyoom) & Hardware Hygiene
# Consolidates verified improvements without obsolete/conflicting intermediate steps:
#   1. Fix tb710fu-torch.service crash loop when rear flash LED is absent
#   2. Cap journald disk usage & burst rate; disable apport & fwupd-refresh
#   3. Accelerate boot: direct /dev/dri/card0 wait for tb-panel-cycle, non-blocking
#      camera/flash/unblank/vtfix/wifi-regdom/touch-rebind, disable failing tb710fu-mtp@
#   4. Reduce tb-sensor-recover.timer polling (60s -> 10min) & fix NM Wi-Fi powersave priority
#   5. Memory & Storage: 6 GiB lzo-rle ZRAM, THP madvise, UFS 256KB read_ahead, earlyoom
#   6. Fix Lenovo Pogo touchpad libinput BTN_RIGHT quirk
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Please run with sudo: sudo bash $0" >&2
  exit 1
fi

echo "=== [1/6] Fix tb710fu-torch crash loop & cap journald ==="
if systemctl list-unit-files tb710fu-torch.service --no-legend 2>/dev/null | grep -q tb710fu-torch; then
  install -d -m 0755 /etc/systemd/system/tb710fu-torch.service.d
  cat <<'EOF' > /etc/systemd/system/tb710fu-torch.service.d/30-fix-missing-led.conf
[Unit]
ConditionPathExists=/sys/class/leds/tb710fu:flash:rear

[Service]
ExecCondition=/usr/bin/python3 /usr/local/libexec/tb-flash-hardware.py check
ReadWritePaths=-/sys/class/leds/tb710fu:flash:rear
EOF
  systemctl daemon-reload
  systemctl stop tb710fu-torch.service 2>/dev/null || true
  systemctl reset-failed tb710fu-torch.service 2>/dev/null || true
  systemctl start tb710fu-torch.service 2>/dev/null || true
fi

install -d -m 0755 /etc/systemd/journald.conf.d
cat <<'EOF' > /etc/systemd/journald.conf.d/90-tb710fu-limits.conf
[Journal]
SystemMaxUse=150M
RuntimeMaxUse=50M
MaxRetentionSec=7day
RateLimitIntervalSec=10s
RateLimitBurst=200
EOF
systemctl restart systemd-journald
journalctl --vacuum-size=100M || true

systemctl disable --now apport.service apport-autoreport.timer apport-autoreport.service 2>/dev/null || true
systemctl disable --now fwupd-refresh.timer 2>/dev/null || true
systemctl mask fwupd-refresh.service 2>/dev/null || true
for svc in iperf3.service ModemManager.service tb-ubuntu-usb-ncm.service; do
  if systemctl list-unit-files "$svc" --no-legend 2>/dev/null | grep -q "$svc"; then
    systemctl disable --now "$svc" 2>/dev/null || true
  fi
done

echo "=== [2/6] Accelerate boot chain (remove udev-settle & serial blockers) ==="
if [[ -f /etc/systemd/system/tb-panel-cycle.service ]]; then
  [[ -f /etc/systemd/system/tb-panel-cycle.service.bak-opt ]] || cp -a /etc/systemd/system/tb-panel-cycle.service /etc/systemd/system/tb-panel-cycle.service.bak-opt
  sed -i -E '/^(After|Wants)=.*systemd-udev-settle\.service/d' /etc/systemd/system/tb-panel-cycle.service
  install -d -m 0755 /etc/systemd/system/tb-panel-cycle.service.d
  cat <<'EOF' > /etc/systemd/system/tb-panel-cycle.service.d/10-wait-card0-direct.conf
[Unit]
After=
After=local-fs.target
Wants=

[Service]
ExecStartPre=/bin/sh -c 'for _ in $(seq 1 100); do [ -e /dev/dri/card0 ] && exit 0; sleep 0.1; done; exit 0'
EOF
fi

for unit in tb-unblank.service tb-vtfix.service; do
  if systemctl list-unit-files "$unit" --no-legend 2>/dev/null | grep -q "$unit"; then
    install -d -m 0755 "/etc/systemd/system/${unit}.d"
    cat <<'EOF' > "/etc/systemd/system/${unit}.d/10-async.conf"
[Unit]
After=display-manager.service

[Service]
Type=simple
EOF
  fi
done

for unit in tb-wifi-regdom.service tb-touch-rebind.service; do
  if systemctl list-unit-files "$unit" --no-legend 2>/dev/null | grep -q "$unit"; then
    install -d -m 0755 "/etc/systemd/system/${unit}.d"
    cat <<'EOF' > "/etc/systemd/system/${unit}.d/10-async.conf"
[Service]
Type=simple
RemainAfterExit=no
EOF
  fi
done

if [[ -f /usr/local/bin/tb-touch-rebind.sh ]]; then
  [[ -f /usr/local/bin/tb-touch-rebind.sh.bak-opt ]] || cp -a /usr/local/bin/tb-touch-rebind.sh /usr/local/bin/tb-touch-rebind.sh.bak-opt
  sed -i 's/sleep 2/sleep 0.3/' /usr/local/bin/tb-touch-rebind.sh
fi

for unit in tb710fu-front-camera.service tb710fu-macro-camera.service tb710fu-flash-hardware.service; do
  p="/etc/systemd/system/${unit}"
  if [[ -f "$p" ]]; then
    [[ -f "${p}.bak-opt" ]] || cp -a "$p" "${p}.bak-opt"
    sed -i -E 's/(^Before=.*) display-manager\.service/\1/; s/^Before=display-manager\.service$//' "$p"
  fi
done

# Disable failing tb710fu-mtp@ udev trigger (~5.2s boot delay)
systemctl stop 'tb710fu-mtp@*.service' 2>/dev/null || true
if [[ -f /etc/udev/rules.d/80-tb710fu-mtp.rules ]]; then
  mv -f /etc/udev/rules.d/80-tb710fu-mtp.rules /etc/udev/rules.d/80-tb710fu-mtp.rules.disabled
fi
systemctl reset-failed 'tb710fu-mtp@*.service' 2>/dev/null || true

echo "=== [3/6] Reduce sensor recovery timer frequency (Wave 18 OnBootSec fix) & fix NM Wi-Fi priority ==="
if systemctl list-unit-files tb-sensor-recover.timer --no-legend 2>/dev/null | grep -q tb-sensor-recover; then
  install -d -m 0755 /etc/systemd/system/tb-sensor-recover.timer.d
  cat <<'EOF' > /etc/systemd/system/tb-sensor-recover.timer.d/10-less-frequent.conf
[Timer]
# Clearing any monotonic timer resets the entire monotonic list in systemd;
# explicitly re-declare OnBootSec=90s so the timer never gets stuck in SubState=elapsed.
OnBootSec=
OnUnitActiveSec=
OnBootSec=90s
OnUnitActiveSec=10min
EOF
fi
if [[ -f /etc/NetworkManager/conf.d/90-tb710fu-wifi-powersave.conf ]]; then
  mv -f /etc/NetworkManager/conf.d/90-tb710fu-wifi-powersave.conf /etc/NetworkManager/conf.d/zz-tb710fu-wifi-powersave.conf
  systemctl reload NetworkManager 2>/dev/null || nmcli general reload 2>/dev/null || true
fi

echo "=== [4/6] Configure 6 GiB ZRAM (zstd if available, else lzo-rle), THP madvise, UFS I/O, UPower 3% PowerOff & AC-only maintenance ==="
ZRAM_ALG="lzo-rle"
if grep -qw zstd /sys/block/zram0/comp_algorithm 2>/dev/null || modinfo zram 2>/dev/null | grep -q updates; then
  ZRAM_ALG="zstd"
fi
install -d -m 0755 /etc/systemd/zram-generator.conf.d
cat <<EOF > /etc/systemd/zram-generator.conf.d/90-tb710fu-zstd.conf
[zram0]
zram-size = 6144
compression-algorithm = ${ZRAM_ALG}
swap-priority = 100
EOF

install -d -m 0755 /etc/tmpfiles.d
cat <<'EOF' > /etc/tmpfiles.d/90-tb710fu-thp.conf
w /sys/kernel/mm/transparent_hugepage/enabled - - - - madvise
EOF
cat <<'EOF' > /etc/tmpfiles.d/92-tb710fu-ufs-io.conf
w /sys/block/sda/queue/scheduler - - - - none
w /sys/block/sda/queue/read_ahead_kb - - - - 256
w /sys/block/sda/queue/add_random - - - - 0
EOF
[[ -w /sys/kernel/mm/transparent_hugepage/enabled ]] && echo madvise > /sys/kernel/mm/transparent_hugepage/enabled

install -d -m 0755 /etc/udev/rules.d
cat <<'EOF' > /etc/udev/rules.d/60-tb710fu-ufs-io.rules
ACTION=="add|change", SUBSYSTEM=="block", KERNEL=="sd[a-z]", ATTR{queue/rotational}=="0", ATTR{queue/scheduler}="none", ATTR{queue/read_ahead_kb}="256", ATTR{queue/add_random}="0"
EOF
[[ -w /sys/block/sda/queue/scheduler ]] && echo none > /sys/block/sda/queue/scheduler 2>/dev/null || true
[[ -w /sys/block/sda/queue/read_ahead_kb ]] && echo 256 > /sys/block/sda/queue/read_ahead_kb 2>/dev/null || true
[[ -w /sys/block/sda/queue/add_random ]] && echo 0 > /sys/block/sda/queue/add_random 2>/dev/null || true

# Stage 15: ZRAM-only tablet cannot HybridSleep -> clean PowerOff at 3% protects ext4
install -d -m 0755 /etc/UPower/UPower.conf.d
cat <<'EOF' > /etc/UPower/UPower.conf.d/20-tb710fu-critical-poweroff.conf
[UPower]
CriticalPowerAction=PowerOff
PercentageAction=3.0
EOF

# Stage 15: Gate heavy maintenance tasks to AC power only
for svc in fstrim.service dpkg-db-backup.service update-notifier-download.service update-notifier-motd.service; do
  if systemctl list-unit-files "$svc" --no-legend 2>/dev/null | grep -q "$svc"; then
    install -d -m 0755 "/etc/systemd/system/${svc}.d"
    cat <<'EOF' > "/etc/systemd/system/${svc}.d/20-tb710fu-ac-only.conf"
[Unit]
ConditionACPower=true
EOF
  fi
done

# Stage 16: Add desktop user to @pipewire group for native RTPRIO=88 (fixes 50s RTKit stall)
TARGET_USER="${SUDO_USER:-}"
if [[ -z "$TARGET_USER" || "$TARGET_USER" == "root" ]]; then
  TARGET_USER="$(awk -F: '$3>=1000 && $3<60000 {print $1; exit}' /etc/passwd)"
fi
if getent group pipewire >/dev/null 2>&1 && [[ -n "$TARGET_USER" ]]; then
  usermod -aG pipewire "$TARGET_USER" 2>/dev/null || true
fi

if ! command -v earlyoom >/dev/null 2>&1; then
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-upgrade earlyoom
  apt-get clean
fi
systemctl enable --now earlyoom.service

echo "=== [5/6] Fix Lenovo Pogo touchpad libinput BTN_RIGHT quirk ==="
install -d -m 0755 /etc/libinput
cat <<'EOF' > /etc/libinput/local-overrides.quirks
[Lenovo Keyboard Pack For Yoga Tab Touchpad]
MatchName=*Lenovo Keyboard Pack For Yoga Tab Touchpad*
AttrEventCodeDisable=BTN_RIGHT;
EOF

echo "=== [6/6] Reload systemd & udev ==="
udevadm control --reload-rules
systemctl daemon-reload
systemctl restart tb-sensor-recover.timer 2>/dev/null || true

echo "Done! Failed units:"
systemctl --failed --no-pager || true
echo "Note: 6 GiB ZRAM and boot-chain speedups take full effect after reboot."
