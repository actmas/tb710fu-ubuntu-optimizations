#!/usr/bin/env bash
# Install or rollback Qualcomm Iris VA-API driver (qcom_drv_video.so) for ARM64
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Please run with sudo: sudo bash $0 [--rollback]" >&2
  exit 1
fi

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DST="/usr/lib/aarch64-linux-gnu/dri/qcom_drv_video.so"
BAK="/var/backups/tb710fu-vaapi/qcom_drv_video.so.orig"

if [[ "${1:-}" == "--rollback" ]]; then
  if [[ -f "$BAK" ]]; then
    install -m 0755 "$BAK" "$DST"
    echo "Restored original $DST from $BAK"
  else
    rm -f "$DST"
    echo "Removed $DST (no original backup existed)"
  fi
  exit 0
fi

(cd "$DIR" && sha256sum -c qcom_drv_video.so.sha256)
if [[ -f "$DST" && ! -f "$BAK" ]]; then
  mkdir -p "$(dirname "$BAK")"
  cp -a "$DST" "$BAK"
fi
install -d -m 0755 "$(dirname "$DST")"
install -m 0755 "$DIR/qcom_drv_video.so" "$DST"
echo "Installed $DST successfully. Verify with: LIBVA_DRIVER_NAME=qcom vainfo"
