#!/usr/bin/env bash
# TB710FU Kernel Modules Builder (Phase 2): Out-of-tree compilation of 35+ missing kernel modules
# WITHOUT touching /boot/Image or stock kernel/*.ko (strict vermagic & struct net ABI guard).
#
# Built modules:
#   - Network qdisc/BBR/TPROXY/VPN: sch_fq_codel, sch_cake, sch_fq, tcp_bbr,
#     nf_tproxy_ipv4/6, nf_socket_ipv4/6, nft_tproxy, nft_socket, wireguard (+crypto libs)
#   - ZRAM ZSTD: zram.ko (ZRAM_BACKEND_ZSTD + ZRAM_BACKEND_LZO + ZRAM_MULTI_COMP)
#   - USB Serial/Gamepads/HID/5GbE/WWAN: ch341, pl2303, hid-playstation, hid-nintendo, xpad,
#     hid-logitech{,-dj,-hidpp}, hid-apple, wacom, aqc111, cdc-wdm, cdc_mbim, qmi_wwan
#   - Filesystems/Crypto/USB-IP: cifs (+deps), ksmbd, f2fs, dm-crypt, usbip-core/host/vhci-hcd
#   - USB-C Gadget functions: u_audio, usb_f_hid, usb_f_uvc, usb_f_uac2, usb_f_midi
#   - ADSP 5Hz Handover IRQ storm fix: patched qcom_q6v5.ko
#
# Usage:
#   sudo bash build-extra-modules.sh [--install] [--rollback]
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
BUILDDIR="${WORKDIR}/build-extra"
OUT_DIR="${WORKDIR}/out-extra"
EXTRA_DST="/lib/modules/${KVER}/extra/tb710fu-opt"
OVERRIDE_DST="/lib/modules/${KVER}/updates/tb710fu-p2"
NPROC="$(nproc)"

if [[ "${1:-}" == "--rollback" ]]; then
  rm -rf "$EXTRA_DST" "$OVERRIDE_DST" /etc/modules-load.d/tb710fu-phase2.conf
  depmod -a "$KVER"
  echo "Removed out-of-tree extra modules and overrides. Reboot to load stock zram/qcom_q6v5."
  exit 0
fi

DO_INSTALL=0
[[ "${1:-}" == "--install" ]] && DO_INSTALL=1

EXPECTED_VERMAGIC="$(modinfo -F vermagic zram 2>/dev/null || echo "${KVER} SMP preempt mod_unload aarch64")"

echo "==> [0/4] Ensuring build dependencies (--no-upgrade) & downloading ${TARBALL} if needed ..."
NEED_PKGS=()
for cmd_pkg in "flex:flex" "bison:bison" "bc:bc" "gcc:build-essential"; do
  cmd="${cmd_pkg%%:*}"; pkg="${cmd_pkg##*:}"
  command -v "$cmd" >/dev/null 2>&1 || NEED_PKGS+=("$pkg")
done
dpkg -s libssl-dev >/dev/null 2>&1 || NEED_PKGS+=(libssl-dev)
dpkg -s libelf-dev >/dev/null 2>&1 || NEED_PKGS+=(libelf-dev)
if [[ "${#NEED_PKGS[@]}" -gt 0 ]]; then
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends --no-upgrade "${NEED_PKGS[@]}"
fi

mkdir -p "$WORKDIR"
if [[ ! -d "$SRCDIR/include" ]]; then
  [[ -f "${WORKDIR}/${TARBALL}" ]] || curl -fL --retry 3 -C - -o "${WORKDIR}/${TARBALL}" "$URL"
  tar -xf "${WORKDIR}/${TARBALL}" -C "$WORKDIR"
fi

rm -rf "$BUILDDIR" "$OUT_DIR"
mkdir -p "$BUILDDIR" "$OUT_DIR/extra" "$OUT_DIR/override"

echo "==> [1/4] Configuring from live /proc/config.gz (vermagic=${EXPECTED_VERMAGIC}) ..."
zcat /proc/config.gz > "${BUILDDIR}/.config"
CFG="${SRCDIR}/scripts/config --file ${BUILDDIR}/.config"
$CFG --set-str LOCALVERSION "-${KVER#*-}"
$CFG --disable LOCALVERSION_AUTO
$CFG --disable MODVERSIONS
$CFG --disable MODULE_SIG

# Network qdisc, BBR, TPROXY, WireGuard (ABI GUARD: keep WIREGUARD & NET_UDP_TUNNEL off in autoconf.h!)
$CFG --module NET_SCH_FQ_CODEL --module NET_SCH_CAKE --module NET_SCH_FQ
$CFG --enable TCP_CONG_ADVANCED --module TCP_CONG_BBR
$CFG --module NF_TPROXY_IPV4 --module NF_TPROXY_IPV6 --module NF_SOCKET_IPV4 --module NF_SOCKET_IPV6
$CFG --module NFT_TPROXY --module NFT_SOCKET
$CFG --disable WIREGUARD --disable NET_UDP_TUNNEL
$CFG --module CRYPTO_LIB_POLY1305 --module CRYPTO_LIB_CHACHA20POLY1305 --module CRYPTO_LIB_CURVE25519 --module CRYPTO_LIB_BLAKE2S

# ZRAM ZSTD
$CFG --module ZRAM --enable ZRAM_BACKEND_LZO --enable ZRAM_BACKEND_ZSTD --enable ZRAM_MULTI_COMP

# Serial, 5GbE/WWAN, Gamepads, HID
$CFG --module USB_SERIAL_CH341 --module USB_SERIAL_PL2303
$CFG --module USB_NET_AQC111 --module USB_WDM --module USB_NET_CDC_MBIM --module USB_NET_QMI_WWAN
$CFG --module HID_PLAYSTATION --enable PLAYSTATION_FF
$CFG --module HID_NINTENDO --enable NINTENDO_FF
$CFG --enable INPUT_JOYSTICK --module JOYSTICK_XPAD --enable JOYSTICK_XPAD_FF
$CFG --module HID_LOGITECH --module HID_LOGITECH_DJ --module HID_LOGITECH_HIDPP --module HID_APPLE --module HID_WACOM

# Filesystems, dm-crypt, USB-IP
$CFG --module NLS_UCS2_UTILS --module CIFS --enable CIFS_XATTR --enable CIFS_POSIX --module SMB_SERVER
$CFG --module F2FS_FS --enable F2FS_FS_XATTR --enable F2FS_FS_POSIX_ACL
$CFG --module DM_CRYPT --module USBIP_CORE --module USBIP_VHCI_HCD --module USBIP_HOST

# USB-C Gadget functions
$CFG --enable USB_CONFIGFS_F_HID --enable USB_CONFIGFS_F_UVC --enable USB_CONFIGFS_F_UAC2 --enable USB_CONFIGFS_F_MIDI
$CFG --module USB_U_AUDIO --module USB_F_HID --module USB_F_UVC --module USB_F_UAC2 --module USB_F_MIDI

echo "==> [2/4] Preparing kernel module build tree ..."
make -C "$SRCDIR" O="$BUILDDIR" olddefconfig >/dev/null
$CFG --module USB_U_AUDIO --module USB_F_HID --module USB_F_UVC --module USB_F_UAC2 --module USB_F_MIDI
make -C "$SRCDIR" O="$BUILDDIR" syncconfig >/dev/null 2>&1 || make -C "$SRCDIR" O="$BUILDDIR" olddefconfig >/dev/null
make -C "$SRCDIR" O="$BUILDDIR" -j"${NPROC}" modules_prepare >/dev/null

if grep -q "CONFIG_NET_UDP_TUNNEL" "${BUILDDIR}/include/generated/autoconf.h"; then
  echo "ERROR: ABI GUARD FAILED — CONFIG_NET_UDP_TUNNEL leaked into autoconf.h!" >&2
  exit 1
fi

echo "==> [3/4] Compiling subsystems ..."
build_m() {
  local sub="$1"; shift
  echo "  -> M=${sub} $*"
  make -C "$SRCDIR" O="$BUILDDIR" M="$sub" KBUILD_MODPOST_WARN=1 -j"${NPROC}" "$@" modules 2>&1 | tail -n 5
}

build_m net/sched
build_m net/ipv4 CONFIG_NET_UDP_TUNNEL=m
build_m net/ipv6 CONFIG_NET_UDP_TUNNEL=m
build_m net/netfilter
build_m lib/crypto CONFIG_CRYPTO_LIB_CHACHA20POLY1305=m CONFIG_CRYPTO_LIB_CURVE25519=m CONFIG_CRYPTO_LIB_CURVE25519_GENERIC=y CONFIG_CRYPTO_LIB_POLY1305=m CONFIG_CRYPTO_LIB_POLY1305_GENERIC=y
build_m drivers/net/wireguard CONFIG_WIREGUARD=m

# Patched nf_tproxy/nf_socket ipv4/ipv6 (stock vmlinux ABI compat via exported __udp4/6_lib_lookup)
TPROXYDIR="${BUILDDIR}/tproxy-patched"
rm -rf "$TPROXYDIR" && mkdir -p "$TPROXYDIR"
cp "$SRCDIR/net/ipv4/netfilter/nf_socket_ipv4.c" \
   "$SRCDIR/net/ipv4/netfilter/nf_tproxy_ipv4.c" \
   "$SRCDIR/net/ipv6/netfilter/nf_socket_ipv6.c" \
   "$SRCDIR/net/ipv6/netfilter/nf_tproxy_ipv6.c" "$TPROXYDIR/"
python3 - "$TPROXYDIR" <<'PY_EOF'
import sys
from pathlib import Path
d = Path(sys.argv[1])
v4_helper = """
static inline struct sock *tb_udp4_lib_lookup(const struct net *net,
\t\t\t\t\t      __be32 saddr, __be16 sport,
\t\t\t\t\t      __be32 daddr, __be16 dport, int dif)
{
\tstruct sock *sk = __udp4_lib_lookup(net, saddr, sport, daddr, dport, dif, 0, NULL);
\tif (sk && !refcount_inc_not_zero(&sk->sk_refcnt))
\t\tsk = NULL;
\treturn sk;
}
"""
v6_helper = """
static inline struct sock *tb_udp6_lib_lookup(const struct net *net,
\t\t\t\t\t      const struct in6_addr *saddr, __be16 sport,
\t\t\t\t\t      const struct in6_addr *daddr, __be16 dport, int dif)
{
\tstruct sock *sk = __udp6_lib_lookup(net, saddr, sport, daddr, dport, dif, 0, NULL);
\tif (sk && !refcount_inc_not_zero(&sk->sk_refcnt))
\t\tsk = NULL;
\treturn sk;
}
"""
for fn in ("nf_socket_ipv4.c", "nf_tproxy_ipv4.c"):
    p = d / fn; s = p.read_text()
    s = s.replace("udp4_lib_lookup(", "tb_udp4_lib_lookup(")
    s = s.replace("#include <net/udp.h>\n", "#include <net/udp.h>\n" + v4_helper, 1)
    p.write_text(s)
for fn in ("nf_socket_ipv6.c", "nf_tproxy_ipv6.c"):
    p = d / fn; s = p.read_text()
    s = s.replace("udp6_lib_lookup(", "tb_udp6_lib_lookup(")
    s = s.replace("#include <net/udp.h>\n", "#include <net/udp.h>\n" + v6_helper, 1)
    p.write_text(s)
PY_EOF
printf 'obj-m := nf_socket_ipv4.o nf_tproxy_ipv4.o nf_socket_ipv6.o nf_tproxy_ipv6.o\n' > "${TPROXYDIR}/Makefile"
make -C "$SRCDIR" O="$BUILDDIR" M="$TPROXYDIR" KBUILD_MODPOST_WARN=1 -j"${NPROC}" modules 2>&1 | tail -n 5

build_m drivers/block/zram
build_m drivers/usb/serial
build_m drivers/usb/class
build_m drivers/net/usb
build_m drivers/hid
build_m drivers/input/joystick
build_m drivers/usb/usbip
build_m fs/nls
build_m fs/smb/common
build_m fs/smb/client
build_m fs/smb/server
build_m fs/f2fs
build_m drivers/md
make -C "$SRCDIR" O="$BUILDDIR" M=drivers/usb/gadget/function KBUILD_MODPOST_WARN=1 -j"${NPROC}" \
  CONFIG_USB_U_AUDIO=m CONFIG_USB_F_HID=m CONFIG_USB_F_UVC=m CONFIG_USB_F_UAC2=m CONFIG_USB_F_MIDI=m \
  modules 2>&1 | tail -n 5

# Patched qcom_q6v5.ko (stop ADSP 5Hz spurious handover IRQ storm)
Q6DIR="${BUILDDIR}/q6v5-patched"
rm -rf "$Q6DIR" && mkdir -p "$Q6DIR"
cp "$SRCDIR/drivers/remoteproc/"*.h "$SRCDIR/drivers/remoteproc/qcom_q6v5.c" "$Q6DIR/"
python3 - "$Q6DIR/qcom_q6v5.c" <<'PY_EOF'
import sys
from pathlib import Path
p = Path(sys.argv[1])
s = p.read_text()
s = s.replace("\tdisable_irq(q6v5->handover_irq);\n", "\tif (!q6v5->handover_issued)\n\t\tdisable_irq(q6v5->handover_irq);\n", 1)
old_ho = """\tif (q6v5->handover_issued) {
\t\tdev_err(q6v5->dev, "Handover signaled, but it already happened\\n");
\t\treturn IRQ_HANDLED;
\t}

\tif (q6v5->handover)
\t\tq6v5->handover(q6v5);

\ticc_set_bw(q6v5->path, 0, 0);

\tq6v5->handover_issued = true;"""
new_ho = """\tif (q6v5->handover_issued) {
\t\tdev_dbg(q6v5->dev, "Handover signaled, but it already happened\\n");
\t\treturn IRQ_HANDLED;
\t}

\tif (q6v5->handover)
\t\tq6v5->handover(q6v5);

\ticc_set_bw(q6v5->path, 0, 0);

\tq6v5->handover_issued = true;
\tdisable_irq_nosync(q6v5->handover_irq);"""
assert old_ho in s, "handover_interrupt pattern not found"
p.write_text(s.replace(old_ho, new_ho, 1))
PY_EOF
printf 'obj-m := qcom_q6v5.o\n' > "${Q6DIR}/Makefile"
make -C "$SRCDIR" O="$BUILDDIR" M="$Q6DIR" KBUILD_MODPOST_WARN=1 -j"${NPROC}" modules 2>&1 | tail -n 5

echo "==> [4/4] Collecting & verifying vermagic (${EXPECTED_VERMAGIC}) ..."
EXTRA_LIST=(
  net/sched/sch_fq_codel.ko net/sched/sch_cake.ko net/sched/sch_fq.ko
  net/ipv4/tcp_bbr.ko net/ipv4/udp_tunnel.ko net/ipv6/ip6_udp_tunnel.ko
  net/netfilter/nft_tproxy.ko net/netfilter/nft_socket.ko drivers/net/wireguard/wireguard.ko
  drivers/usb/serial/ch341.ko drivers/usb/serial/pl2303.ko drivers/usb/class/cdc-wdm.ko
  drivers/net/usb/aqc111.ko drivers/net/usb/cdc_mbim.ko drivers/net/usb/qmi_wwan.ko
  drivers/hid/hid-playstation.ko drivers/hid/hid-nintendo.ko drivers/hid/hid-logitech.ko
  drivers/hid/hid-logitech-dj.ko drivers/hid/hid-logitech-hidpp.ko drivers/hid/hid-apple.ko
  drivers/hid/wacom.ko drivers/input/joystick/xpad.ko
  fs/nls/nls_ucs2_utils.ko fs/smb/client/cifs.ko fs/smb/server/ksmbd.ko fs/f2fs/f2fs.ko
  drivers/md/dm-crypt.ko drivers/usb/usbip/usbip-core.ko drivers/usb/usbip/vhci-hcd.ko drivers/usb/usbip/usbip-host.ko
  drivers/usb/gadget/function/u_audio.ko drivers/usb/gadget/function/usb_f_hid.ko
  drivers/usb/gadget/function/usb_f_uvc.ko drivers/usb/gadget/function/usb_f_uac2.ko drivers/usb/gadget/function/usb_f_midi.ko
)

for helper in $(find "${SRCDIR}/lib/crypto" "${SRCDIR}/fs/smb/common" "${BUILDDIR}/lib/crypto" "${BUILDDIR}/fs/smb/common" -name "*.ko" 2>/dev/null | sort -u); do
  base="$(basename "$helper")"
  find "/lib/modules/${KVER}/kernel" -name "$base" 2>/dev/null | grep -q . || cp -a "$helper" "$OUT_DIR/extra/"
done
for rel in "${EXTRA_LIST[@]}"; do
  f="${BUILDDIR}/${rel}"; [[ -f "$f" ]] || f="${SRCDIR}/${rel}"
  [[ -f "$f" ]] || continue
  vm="$(modinfo -F vermagic "$f")"
  [[ "$vm" == "$EXPECTED_VERMAGIC" ]] || { echo "ERROR: vermagic mismatch on $rel: $vm" >&2; exit 1; }
  cp -a "$f" "$OUT_DIR/extra/"
done
for tp in "${TPROXYDIR}"/*.ko; do
  [[ -f "$tp" ]] && cp -a "$tp" "$OUT_DIR/extra/"
done
for ov in "${BUILDDIR}/drivers/block/zram/zram.ko" "${Q6DIR}/qcom_q6v5.ko"; do
  [[ -f "$ov" ]] && cp -a "$ov" "$OUT_DIR/override/"
done

if [[ "$DO_INSTALL" -eq 1 ]]; then
  install -d -m 0755 "$EXTRA_DST" "$OVERRIDE_DST"
  install -m 0644 "$OUT_DIR/extra/"*.ko "$EXTRA_DST/"
  install -m 0644 "$OUT_DIR/override/"*.ko "$OVERRIDE_DST/"
  depmod -a "$KVER"
  echo "Installed modules into $EXTRA_DST and $OVERRIDE_DST (depmod updated)."
else
  echo "Build succeeded! Artifacts saved to $OUT_DIR. Re-run with --install to deploy."
fi
