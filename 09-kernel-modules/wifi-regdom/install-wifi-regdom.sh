#!/usr/bin/env bash
# Install persistent WCN7850 CN + 6 GHz 320 MHz cfg80211 regdomain guard (tb_wifi_regdom_sync.ko)
# Verifies SHA-256 & running kernel vermagic before loading.
set -euo pipefail

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "Please run with sudo: sudo bash $0 [--rollback]" >&2
  exit 1
fi

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KVER="$(uname -r)"
DST_DIR="/lib/modules/${KVER}/extra/tb710fu-opt"

if [[ "${1:-}" == "--rollback" ]]; then
  modprobe -r tb_wifi_regdom_sync 2>/dev/null || true
  rm -f "${DST_DIR}/tb_wifi_regdom_sync.ko" /etc/modules-load.d/tb-wifi-regdom-sync.conf
  depmod -a "$KVER"
  echo "Removed tb_wifi_regdom_sync.ko."
  exit 0
fi

(cd "$DIR" && sha256sum -c SHA256SUMS)
EXPECTED_VM="$(modinfo -F vermagic cfg80211 2>/dev/null || true)"
GOT_VM="$(modinfo -F vermagic "${DIR}/tb_wifi_regdom_sync.ko")"
if [[ -n "$EXPECTED_VM" && "$GOT_VM" != "$EXPECTED_VM" ]]; then
  echo "ERROR: vermagic mismatch ($GOT_VM != $EXPECTED_VM); rebuild tb_wifi_regdom_sync.c against your kernel headers." >&2
  exit 1
fi

install -d -m 0755 "$DST_DIR"
install -m 0644 "${DIR}/tb_wifi_regdom_sync.ko" "${DST_DIR}/tb_wifi_regdom_sync.ko"
depmod -a "$KVER"
echo "tb_wifi_regdom_sync" > /etc/modules-load.d/tb-wifi-regdom-sync.conf
modprobe -r tb_wifi_regdom_sync 2>/dev/null || true
modprobe tb_wifi_regdom_sync
iw reg get | grep -A 8 'phy#0' || true
