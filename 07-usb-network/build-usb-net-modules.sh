#!/usr/bin/env bash
# 为当前内核 (7.2.6-tb710fu-20261124) 编译并安装 rndis_host.ko 与 ipheth.ko
# 无需重编译或刷写整个内核，直接生成匹配 vermagic 的独立模块
set -euo pipefail

if [ "${EUID:-$(id -u)}" -ne 0 ]; then
    echo "请使用 sudo 运行本脚本："
    echo "  sudo bash \"$0\""
    exit 1
fi

KVER="$(uname -r)"
BASE_VER="${KVER%%-*}"          # 例如 7.2.6
MAJOR_VER="${BASE_VER%%.*}"     # 例如 7
TARBALL="linux-${BASE_VER}.tar.xz"
URL="https://cdn.kernel.org/pub/linux/kernel/v${MAJOR_VER}.x/${TARBALL}"
WORKDIR="/tmp/tb-usb-mod-build"
SRCDIR="${WORKDIR}/linux-${BASE_VER}"
EXTRA_DIR="/lib/modules/${KVER}/extra"
EXPECTED_VERMAGIC="$(modinfo -F vermagic cdc_ether 2>/dev/null || true)"

echo "==> 目标内核: ${KVER}"
echo "==> 期望 vermagic: ${EXPECTED_VERMAGIC}"

echo "==> [1/6] 检查并安装编译依赖 (flex, bison, libssl-dev, libelf-dev) ..."
NEED_PKGS=()
command -v flex >/dev/null 2>&1 || NEED_PKGS+=(flex)
command -v bison >/dev/null 2>&1 || NEED_PKGS+=(bison)
dpkg -s libssl-dev >/dev/null 2>&1 || NEED_PKGS+=(libssl-dev)
dpkg -s libelf-dev >/dev/null 2>&1 || NEED_PKGS+=(libelf-dev)
if [ "${#NEED_PKGS[@]}" -gt 0 ]; then
    apt-get update
    apt-get install -y --no-install-recommends "${NEED_PKGS[@]}"
fi

echo "==> [2/6] 下载并解压内核源码 ${TARBALL} ..."
mkdir -p "$WORKDIR"
if [ ! -f "${WORKDIR}/${TARBALL}" ]; then
    curl -fL --retry 3 -C - -o "${WORKDIR}/${TARBALL}" "$URL"
fi
if [ ! -d "$SRCDIR" ]; then
    echo "    正在解压（仅耗时约 10-20 秒）..."
    tar -xf "${WORKDIR}/${TARBALL}" -C "$WORKDIR"
fi

echo "==> [3/6] 从运行中内核导入 /proc/config.gz 并开启 RNDIS_HOST 与 IPHETH ..."
cd "$SRCDIR"
zcat /proc/config.gz > .config
scripts/config --module CONFIG_USB_NET_RNDIS_HOST
scripts/config --module CONFIG_USB_IPHETH
scripts/config --disable CONFIG_LOCALVERSION_AUTO
make olddefconfig

echo "==> [4/6] 准备模块构建环境 (modules_prepare) ..."
make -j"$(nproc)" modules_prepare

echo "==> [5/6] 编译 rndis_host.ko 与 ipheth.ko ..."
# 未编译完整 vmlinux 时无 Module.symvers，且当前内核未开启 MODVERSIONS，使用 KBUILD_MODPOST_WARN=1 正常链接
KBUILD_MODPOST_WARN=1 make -j"$(nproc)" M=drivers/net/usb rndis_host.ko ipheth.ko

for ko in drivers/net/usb/rndis_host.ko drivers/net/usb/ipheth.ko; do
    if [ ! -f "$ko" ]; then
        echo "错误：未生成 ${ko}" >&2
        exit 1
    fi
    got_vm="$(modinfo -F vermagic "$ko")"
    echo "    ${ko} -> vermagic: ${got_vm}"
    if [ -n "$EXPECTED_VERMAGIC" ] && [ "$got_vm" != "$EXPECTED_VERMAGIC" ]; then
        echo "错误：vermagic 不匹配！" >&2
        echo "  期望: ${EXPECTED_VERMAGIC}" >&2
        echo "  实际: ${got_vm}" >&2
        exit 1
    fi
done

echo "==> [6/6] 安装模块到 ${EXTRA_DIR} 并加载测试 ..."
install -d -m 0755 "$EXTRA_DIR"
install -m 0644 drivers/net/usb/rndis_host.ko "${EXTRA_DIR}/rndis_host.ko"
install -m 0644 drivers/net/usb/ipheth.ko "${EXTRA_DIR}/ipheth.ko"
depmod -a "$KVER"

modprobe rndis_host
modprobe ipheth

echo ""
echo "✅ 编译与加载全部成功！"
lsmod | grep -E "^(rndis_host|ipheth|cdc_ether|usbnet)\b" || true
echo ""
echo "提示："
echo "  - 临时源码目录位于 ${WORKDIR}（确认使用正常后可执行 sudo rm -rf ${WORKDIR} 释放空间）。"
echo "  - 接入 iPhone 共享网络时，请在 iPhone 上打开「个人热点」并在弹窗中点击「信任」。"
echo "  - 接入安卓手机共享网络时，请在手机端开启「USB 网络共享」。"
