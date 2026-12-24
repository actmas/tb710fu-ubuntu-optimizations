#!/usr/bin/env bash
# TB710FU (6-core SM8650 soc_id=696): Install tuned-ppd to unlock native GNOME
# 3-mode power profiles (Performance / Balanced / Power Saver) and wire them to
# tb710fu-profile-tuning.service.
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Please run with sudo: sudo bash $0" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "=== [1/4] Installing tuned-ppd ==="
apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y tuned-ppd

echo "=== [2/4] Creating TB710FU-safe Tuned placeholder profiles (preserves GPU PM & ZRAM) ==="
for p in tb710fu-performance tb710fu-balanced tb710fu-powersave; do
  install -d -m 0755 "/etc/tuned/profiles/${p}"
done

cat <<'EOF' > /etc/tuned/profiles/tb710fu-performance/tuned.conf
[main]
summary=TB710FU Performance Mode (managed by tb710fu-profile-tuning)
EOF

cat <<'EOF' > /etc/tuned/profiles/tb710fu-balanced/tuned.conf
[main]
summary=TB710FU Balanced Mode (managed by tb710fu-profile-tuning)
EOF

cat <<'EOF' > /etc/tuned/profiles/tb710fu-powersave/tuned.conf
[main]
summary=TB710FU Power-Saver Mode (managed by tb710fu-profile-tuning)
EOF

if [[ -f /etc/tuned/ppd.conf && ! -f /etc/tuned/ppd.conf.bak-tb710fu ]]; then
  cp -a /etc/tuned/ppd.conf /etc/tuned/ppd.conf.bak-tb710fu
fi
cat <<'EOF' > /etc/tuned/ppd.conf
[main]
default=balanced
battery_detection=false
sysfs_acpi_monitor=false

[profiles]
power-saver=tb710fu-powersave
balanced=tb710fu-balanced
performance=tb710fu-performance

[battery]
balanced=tb710fu-balanced
EOF

systemctl enable --now tuned.service tuned-ppd.service
systemctl restart tuned.service tuned-ppd.service

echo "=== [3/4] Wiring tb710fu-profile-tuning.service ordering to tuned-ppd & upower ==="
install -d -m 0755 /etc/systemd/system/tb710fu-profile-tuning.service.d
cat <<'EOF' > /etc/systemd/system/tb710fu-profile-tuning.service.d/10-tuned-ppd-upower.conf
[Unit]
After=
Wants=
After=tuned-ppd.service upower.service
Wants=tuned-ppd.service upower.service
EOF
systemctl daemon-reload

echo "=== [4/4] Applying tuned 6-core SM8650 power-policy.py ==="
if [[ -x "${SCRIPT_DIR}/apply-core-tuning.sh" ]]; then
  bash "${SCRIPT_DIR}/apply-core-tuning.sh"
else
  systemctl restart tb710fu-profile-tuning.service 2>/dev/null || true
fi

echo "=== Active profiles ==="
powerprofilesctl list || true
