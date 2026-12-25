#!/usr/bin/env bash
# TB710FU Wave 13: Apply surgical 6-instruction ARM64 patch to ath12k.ko into updates/tb710fu-wifi-ap/
# NEVER modifies stock /lib/modules/.../kernel/drivers/net/wireless/ath/ath12k/ath12k.ko.
set -euo pipefail

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "Please run with sudo: sudo bash $0 [--rollback]" >&2
  exit 1
fi

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KVER="$(uname -r)"
OUT_DIR="/lib/modules/${KVER}/updates/tb710fu-wifi-ap"
OUT_KO="${OUT_DIR}/ath12k.ko"

if [[ "${1:-}" == "--rollback" ]]; then
  rm -rf "$OUT_DIR" /run/tb710fu-ath12k-reboot-required
  depmod -a "$KVER"
  echo "Rolled back updates/tb710fu-wifi-ap/ath12k.ko. Reboot to reload stock ath12k.ko."
  exit 0
fi

python3 "${DIR}/patch_ath12k_fw_stats.py" --output "$OUT_KO"
depmod -a "$KVER"
touch /run/tb710fu-ath12k-reboot-required
echo "Patched ath12k.ko installed to ${OUT_KO}. Reboot once to activate STA+AP concurrency & 5 GHz CN beacons."
echo "Rollback: sudo bash $0 --rollback"
