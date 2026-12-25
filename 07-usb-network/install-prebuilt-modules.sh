#!/usr/bin/env bash
# Install prebuilt rndis_host.ko & ipheth.ko after verifying SHA-256 and kernel vermagic match.
# If your kernel version differs, run ./build-usb-net-modules.sh instead.
set -euo pipefail

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "Please run with sudo: sudo bash $0" >&2
  exit 1
fi

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MOD_DIR="${DIR}/prebuilt-modules"
KVER="$(uname -r)"
EXTRA_DIR="/lib/modules/${KVER}/extra"
EXPECTED_VERMAGIC="$(modinfo -F vermagic cdc_ether 2>/dev/null || true)"

(cd "$MOD_DIR" && sha256sum -c SHA256SUMS)

for ko in rndis_host.ko ipheth.ko; do
  got_vm="$(modinfo -F vermagic "${MOD_DIR}/${ko}")"
  if [[ -n "$EXPECTED_VERMAGIC" && "$got_vm" != "$EXPECTED_VERMAGIC" ]]; then
    echo "ERROR: vermagic mismatch for ${ko}!" >&2
    echo "  Running kernel : ${EXPECTED_VERMAGIC}" >&2
    echo "  Prebuilt module: ${got_vm}" >&2
    echo "Please compile from source instead: sudo bash ${DIR}/build-usb-net-modules.sh" >&2
    exit 1
  fi
done

install -d -m 0755 "$EXTRA_DIR"
install -m 0644 "${MOD_DIR}/rndis_host.ko" "${EXTRA_DIR}/rndis_host.ko"
install -m 0644 "${MOD_DIR}/ipheth.ko" "${EXTRA_DIR}/ipheth.ko"
depmod -a "$KVER"
modprobe rndis_host
modprobe ipheth

echo "Installed and loaded rndis_host & ipheth for kernel ${KVER}."
lsmod | grep -E "^(rndis_host|ipheth|cdc_ether|usbnet)\b" || true
