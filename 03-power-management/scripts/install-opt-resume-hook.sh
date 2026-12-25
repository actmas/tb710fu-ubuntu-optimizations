#!/usr/bin/env bash
# Install Wave 5/9/16 unified suspend/resume state guard (/usr/lib/systemd/system-sleep/95-tb710fu-opt-resume)
# Pre-sleep: cleanly stops active tb-wifi-ap, USB gadgets (g_display/g_av/g_pro), and tb-usbipd.
# Post-wake: asynchronously restores charge limit, optional WoWLAN, X4 profile, and previously active AP (0ms delay).
set -euo pipefail

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "Please run with sudo: sudo bash $0 [--rollback]" >&2
  exit 1
fi

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DST="/usr/lib/systemd/system-sleep/95-tb710fu-opt-resume"

if [[ "${1:-}" == "--rollback" ]]; then
  rm -f "$DST" /run/tb-wifi-ap-resume-restore
  echo "Removed $DST."
  exit 0
fi

install -m 0755 "${DIR}/src/95-tb710fu-opt-resume" "$DST"
echo "Installed $DST. Rollback: sudo bash $0 --rollback"
