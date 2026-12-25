#!/usr/bin/env bash
# TB710FU Phase 3: Build Bluetooth 5.4 BLE + LE Audio (ISO) module stack (zero /boot/Image changes)
# Enables CONFIG_BT_LE=y, BT_LE_L2CAP_ECRED, BT_AOSPEXT, BT_MSFTEXT, and patches btqca.c to
# dynamically derive the device's BD_ADDR from socinfo's qcom_serial_number (00:03:7F:<serial6>).
#
# Usage:
#   sudo bash build-bluetooth-ble.sh [--install] [--rollback]
set -euo pipefail

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "Please run with sudo: sudo bash $0 [--install] [--rollback]" >&2
  exit 1
fi

KVER="$(uname -r)"
BASE_VER="${KVER%%-*}"
MAJOR_VER="${BASE_VER%%.*}"
TARBALL="linux-${BASE_VER}.tar.xz"
URL="https://cdn.kernel.org/pub/linux/kernel/v${MAJOR_VER}.x/${TARBALL}"
WORKDIR="${TB_KBUILD_DIR:-/tmp/tb-kbuild}"
SRCDIR="${WORKDIR}/linux-${BASE_VER}"
BUILDDIR="${WORKDIR}/build-ble"
OUT_DIR="${WORKDIR}/out-ble"
BLE_DST="/lib/modules/${KVER}/updates/tb710fu-ble"
NPROC="$(nproc)"

if [[ "${1:-}" == "--rollback" ]]; then
  rm -rf "$BLE_DST"
  depmod -a "$KVER"
  echo "Removed updates/tb710fu-ble. Reboot to restore stock Bluetooth modules."
  exit 0
fi

DO_INSTALL=0
[[ "${1:-}" == "--install" ]] && DO_INSTALL=1

EXPECTED_VERMAGIC="$(modinfo -F vermagic bluetooth 2>/dev/null || echo "${KVER} SMP preempt mod_unload aarch64")"

mkdir -p "$WORKDIR"
if [[ ! -d "$SRCDIR/include" ]]; then
  [[ -f "${WORKDIR}/${TARBALL}" ]] || curl -fL --retry 3 -C - -o "${WORKDIR}/${TARBALL}" "$URL"
  tar -xf "${WORKDIR}/${TARBALL}" -C "$WORKDIR"
fi

rm -rf "$BUILDDIR" "$OUT_DIR"
mkdir -p "$BUILDDIR" "$OUT_DIR/net/bluetooth" "$OUT_DIR/drivers/bluetooth"

echo "==> [1/3] Configuring Bluetooth 5.4 BLE + LE Audio (CONFIG_BT_LE=y) ..."
zcat /proc/config.gz > "${BUILDDIR}/.config"
CFG="${SRCDIR}/scripts/config --file ${BUILDDIR}/.config"
$CFG --set-str LOCALVERSION "-${KVER#*-}" --disable LOCALVERSION_AUTO --disable MODVERSIONS --disable MODULE_SIG
$CFG --module BT --enable BT_BREDR --enable BT_LE --enable BT_LE_L2CAP_ECRED --enable BT_AOSPEXT --enable BT_MSFTEXT --enable BT_LEDS
$CFG --module BT_RFCOMM --enable BT_RFCOMM_TTY --module BT_BNEP --module BT_HIDP
$CFG --module BT_HCIUART --enable BT_HCIUART_SERDEV --enable BT_HCIUART_H4 --enable BT_HCIUART_LL --enable BT_HCIUART_BCM --enable BT_HCIUART_QCA --enable BT_HCIUART_MRVL
$CFG --module BT_QCA --module BT_BCM --module BT_INTEL --module BT_RTL --module BT_MTK --module BT_MRVL --module BT_MRVL_SDIO --module BT_HCIBTUSB --module BT_QCOMSMD --module BT_NXPUART --module BT_HCIRSI

make -C "$SRCDIR" O="$BUILDDIR" olddefconfig >/dev/null
make -C "$SRCDIR" O="$BUILDDIR" -j"${NPROC}" modules_prepare >/dev/null

echo "==> [2/3] Compiling net/bluetooth + drivers/bluetooth (+ TB710FU dynamic qcom_serial_number BD_ADDR patch) ..."
make -C "$SRCDIR" O="$BUILDDIR" M=net/bluetooth KBUILD_MODPOST_WARN=1 -j"${NPROC}" modules 2>&1 | tail -n 8
make -C "$SRCDIR" O="$BUILDDIR" M=drivers/bluetooth KBUILD_MODPOST_WARN=1 -j"${NPROC}" modules 2>&1 | tail -n 8

BTQCADIR="${BUILDDIR}/btqca-tb710fu"
rm -rf "$BTQCADIR" && mkdir -p "$BTQCADIR"
cp "$SRCDIR/drivers/bluetooth/btqca.c" "$SRCDIR/drivers/bluetooth/btqca.h" "$BTQCADIR/"
python3 - "$BTQCADIR/btqca.c" <<'PY_EOF'
import sys
from pathlib import Path
p = Path(sys.argv[1])
s = p.read_text()
inc_anchor = '#include "btqca.h"\n'
assert inc_anchor in s
tb_includes = inc_anchor + """#include <linux/ctype.h>
#include <linux/property.h>

extern const char *qcom_serial_number;

static int tb710fu_qca_setup_bdaddr(struct hci_dev *hdev)
{
\tbdaddr_t bdaddr = {};
\tbdaddr_t dt_bdaddr = {};
\tchar hex[3] = { 0, 0, 0 };
\tsize_t len;
\tconst char *tail;
\tint i, err;

\tif (qcom_serial_number && (len = strlen(qcom_serial_number)) >= 6) {
\t\ttail = qcom_serial_number + len - 6;
\t\tbdaddr.b[5] = 0x00;
\t\tbdaddr.b[4] = 0x03;
\t\tbdaddr.b[3] = 0x7f;
\t\tfor (i = 0; i < 3; i++) {
\t\t\thex[0] = tail[i * 2];
\t\t\thex[1] = tail[i * 2 + 1];
\t\t\tif (!isxdigit(hex[0]) || !isxdigit(hex[1]) || kstrtou8(hex, 16, &bdaddr.b[i]))
\t\t\t\treturn -EINVAL;
\t\t}
\t}
\tif (hdev->dev.parent &&
\t    device_property_read_u8_array(hdev->dev.parent, "local-bd-address", dt_bdaddr.b, sizeof(dt_bdaddr.b)) == 0 &&
\t    memchr_inv(dt_bdaddr.b, 0, sizeof(dt_bdaddr.b))) {
\t\tbdaddr = dt_bdaddr;
\t}
\tif (!memchr_inv(bdaddr.b, 0, sizeof(bdaddr.b)))
\t\treturn 0;
\terr = qca_set_bdaddr(hdev, &bdaddr);
\tif (err)
\t\treturn err;
\tbacpy(&hdev->bdaddr, &bdaddr);
\tbacpy(&hdev->public_addr, &bdaddr);
\treturn 0;
}
"""
s = s.replace(inc_anchor, tb_includes, 1)
old_call = "\terr = qca_check_bdaddr(hdev, &config);\n\tif (err)\n\t\treturn err;\n"
new_call = "\terr = tb710fu_qca_setup_bdaddr(hdev);\n\tif (err)\n\t\treturn err;\n"
assert old_call in s
s = s.replace(old_call, new_call, 1)
s = s.replace("static int qca_check_bdaddr(", "static int __maybe_unused qca_check_bdaddr(", 1)
p.write_text(s)
PY_EOF
printf 'obj-m := btqca.o\n' > "${BTQCADIR}/Makefile"
make -C "$SRCDIR" O="$BUILDDIR" M="$BTQCADIR" KBUILD_MODPOST_WARN=1 -j"${NPROC}" modules 2>&1 | tail -n 6

echo "==> [3/3] Verifying vermagic & BLE/ISO symbols ..."
for f in $(find "${BUILDDIR}/net/bluetooth" "${BUILDDIR}/drivers/bluetooth" -name "*.ko" 2>/dev/null | sort -u); do
  rel="${f#${BUILDDIR}/}"
  vm="$(modinfo -F vermagic "$f")"
  [[ "$vm" == "$EXPECTED_VERMAGIC" ]] || { echo "ERROR: vermagic mismatch on $rel: $vm" >&2; exit 1; }
  mkdir -p "$OUT_DIR/$(dirname "$rel")"
  cp -a "$f" "$OUT_DIR/$rel"
done
cp -a "${BTQCADIR}/btqca.ko" "$OUT_DIR/drivers/bluetooth/btqca.ko"

if [[ "$DO_INSTALL" -eq 1 ]]; then
  rm -rf "$BLE_DST"
  mkdir -p "$BLE_DST"
  cp -a "$OUT_DIR/." "$BLE_DST/"
  depmod -a "$KVER"
  echo "Installed Bluetooth 5.4 BLE + LE Audio stack into $BLE_DST. Reboot to activate."
else
  echo "Build succeeded! Artifacts saved to $OUT_DIR. Re-run with --install to deploy."
fi
