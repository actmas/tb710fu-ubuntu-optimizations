#!/usr/bin/env bash
# Fix TB710FU GDM logout black-screen with backlight stuck on (MDP FIFO underflow)
#   1. Remove duplicate tb-gdm-display-restore.service units if present
#   2. Sync user's safe monitors.xml & GPU environment.d config to GDM (readable by dynamic UIDs)
#   3. Patch /usr/local/bin/tb-display-greeter-restore to skip DPMS 3->0 while an external
#      DP/HDMI display is attached (prevents SM8650 NT36532 dual-DSI MDP FIFO underflow)
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Please run with sudo: sudo bash $0" >&2
  exit 1
fi

TARGET_USER="${SUDO_USER:-}"
if [[ -z "$TARGET_USER" || "$TARGET_USER" == "root" ]]; then
  TARGET_USER="$(awk -F: '$3>=1000 && $3<60000 {print $1; exit}' /etc/passwd)"
fi
TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
SRC_MON="${TARGET_HOME}/.config/monitors.xml"
SRC_GPU="${TARGET_HOME}/.config/environment.d/80-tb710fu-gpu.conf"

echo "[1/3] Cleaning duplicate tb-gdm-display-restore units"
rm -f /etc/systemd/user/gnome-session@gnome-login.target.wants/tb-gdm-display-restore.service \
      /etc/systemd/user/graphical-session.target.wants/tb-gdm-display-restore.service \
      /etc/systemd/user/tb-gdm-display-restore.service \
      /usr/local/bin/tb-gdm-display-restore

echo "[2/3] Syncing monitors.xml from ${TARGET_USER} to GDM (world-readable for dynamic greeter UID)"
if [[ -f "$SRC_MON" ]]; then
  if [[ -d /var/lib/gdm3/seat0/config ]]; then
    chmod 0755 /var/lib/gdm3/seat0/config
    install -m 0644 "$SRC_MON" /var/lib/gdm3/seat0/config/monitors.xml
    if [[ -f "$SRC_GPU" ]]; then
      mkdir -p /var/lib/gdm3/seat0/config/environment.d
      chmod 0755 /var/lib/gdm3/seat0/config/environment.d
      install -m 0644 "$SRC_GPU" /var/lib/gdm3/seat0/config/environment.d/80-tb710fu-gpu.conf
    fi
  fi
  mkdir -p /var/lib/gdm3/.config
  chmod 0755 /var/lib/gdm3/.config
  install -m 0644 "$SRC_MON" /var/lib/gdm3/.config/monitors.xml
else
  echo "NOTE: $SRC_MON not found; configure displays in GNOME Settings first, then re-run to sync to GDM."
fi

echo "[3/3] Hardening /usr/local/bin/tb-display-greeter-restore against dual-display DPMS underflow"
cat <<'EOF' > /usr/local/bin/tb-display-greeter-restore
#!/bin/sh
# Recover the NT36532 dual-DSI panel in GDM greeter sessions (e.g. after logout).
set -eu
test -r /sys/class/drm/card0-DSI-1/status || exit 0
test "$(cat /sys/class/drm/card0-DSI-1/status)" = connected || exit 0

# Never run PowerSaveMode 3 -> 0 while an external display is connected:
# on SM8650 NT36532 dual-DSI, DPMS cycling with DP active triggers MDP FIFO underflow.
for ext_status in /sys/class/drm/card*-DP-*/status /sys/class/drm/card*-HDMI-*/status; do
    test -r "$ext_status" || continue
    if test "$(cat "$ext_status" 2>/dev/null || true)" = connected; then
        exit 0
    fi
done

# Only run in GDM greeter sessions; normal user sessions use tb-display-login-restore.
session=""
is_greeter=0
for _ in $(seq 1 100); do
    session=$(loginctl show-user "$(id -u)" -p Display --value 2>/dev/null || true)
    if test -n "$session"; then
        cls=$(loginctl show-session "$session" -p Class --value 2>/dev/null || true)
        if test "$cls" = "greeter"; then
            is_greeter=1
            break
        elif test "$cls" = "user"; then
            exit 0
        fi
    fi
    sleep 0.1
done
test "$is_greeter" -eq 1 || exit 0

destination=org.gnome.Mutter.DisplayConfig
object=/org/gnome/Mutter/DisplayConfig
interface=org.gnome.Mutter.DisplayConfig
get_mode() {
    gdbus call --session --timeout 5 --dest "$destination" --object-path "$object" \
        --method org.freedesktop.DBus.Properties.Get "$interface" PowerSaveMode
}
set_mode() {
    gdbus call --session --timeout 5 --dest "$destination" --object-path "$object" \
        --method org.freedesktop.DBus.Properties.Set "$interface" PowerSaveMode "<int32 $1>"
}

ready=0
for _ in $(seq 1 100); do
    if test "$(loginctl show-session "$session" -p Active --value 2>/dev/null || true)" = yes \
        && test "$(loginctl show-session "$session" -p Type --value 2>/dev/null || true)" = wayland \
        && get_mode 2>/dev/null | grep -q '(<0>,)'; then
        ready=1
        break
    fi
    sleep 0.1
done
test "$ready" -eq 1 || exit 0

sleep 0.1
trap 'set_mode 0 >/dev/null 2>&1 || true' EXIT
set_mode 3 >/dev/null
sleep 0.6
set_mode 0 >/dev/null
trap - EXIT
echo "TB710FU DSI greeter recovery completed for session $session"
EOF
chmod 0755 /usr/local/bin/tb-display-greeter-restore

echo "Done! External-display GDM logout blackscreen fix applied."
