#!/usr/bin/env bash
set -euo pipefail

STATE_DIR="/run/tb-usb-net"
LOCK_FILE="${STATE_DIR}/lock"
MODE_FILE="${STATE_DIR}/mode"
IMAGE_FILE="${STATE_DIR}/mass_image"
PID_FILE="${STATE_DIR}/dnsmasq.pid"
LEASE_FILE="${STATE_DIR}/dnsmasq.leases"
DNSMASQ_UNIT="tb-usb-net-dnsmasq.service"

GADGET_NCM="/sys/kernel/config/usb_gadget/g1"
GADGET_MASS="/sys/kernel/config/usb_gadget/g_mass"
GADGET_ACM="/sys/kernel/config/usb_gadget/g_acm"
GADGET_MTP="/sys/kernel/config/usb_gadget/tb710fu-mtp"
USB_ROLE_FILE="/sys/class/usb_role/a600000.usb-role-switch/role"
TARGET_USER="${TB_TARGET_USER:-${SUDO_USER:-}}"
if [ -z "$TARGET_USER" ] || [ "$TARGET_USER" = "root" ]; then
    TARGET_USER="$(awk -F: '$3>=1000 && $3<60000 {print $1; exit}' /etc/passwd)"
fi
TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
ISO_DEFAULT_DIR="${TARGET_HOME}/ISO"

# 独立网段 10.42.43.0/24，避免对端设备复用旧的 172.16.43.x 无网关救援租约
SHARE_IP="10.42.43.1"
SHARE_CIDR="10.42.43.1/24"
SHARE_SUBNET="10.42.43.0/24"
RULE_PREF_SRC=4500
RULE_PREF_DST=4501

require_root() {
    if [ "${EUID:-$(id -u)}" -ne 0 ]; then
        echo "Root privileges required" >&2
        exit 1
    fi
}

acquire_lock() {
    mkdir -p "$STATE_DIR"
    exec 9>"$LOCK_FILE"
    flock -w 15 9 || { echo "Another USB operation is in progress" >&2; exit 1; }
}

stop_share_services() {
    systemctl stop "$DNSMASQ_UNIT" 2>/dev/null || true
    systemctl reset-failed "$DNSMASQ_UNIT" 2>/dev/null || true

    if [ -f "$PID_FILE" ]; then
        local pid
        pid="$(cat "$PID_FILE" 2>/dev/null || true)"
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            kill "$pid" 2>/dev/null || true
            for _ in 1 2 3 4 5; do
                kill -0 "$pid" 2>/dev/null || break
                sleep 0.1
            done
            kill -9 "$pid" 2>/dev/null || true
        fi
        rm -f "$PID_FILE"
    fi
    pkill -f "dhcp-leasefile=${LEASE_FILE}" 2>/dev/null || true

    while ip rule del pref "$RULE_PREF_SRC" 2>/dev/null; do :; done
    while ip rule del pref "$RULE_PREF_DST" 2>/dev/null; do :; done
    ip route flush cache 2>/dev/null || true

    if command -v nft >/dev/null 2>&1; then
        nft delete table inet tb_usb_share 2>/dev/null || true
    fi

    if command -v iptables >/dev/null 2>&1; then
        while iptables -D FORWARD -i usb0 -m comment --comment tb-usb-share -j ACCEPT 2>/dev/null; do :; done
        while iptables -D FORWARD -o usb0 -m conntrack --ctstate RELATED,ESTABLISHED -m comment --comment tb-usb-share -j ACCEPT 2>/dev/null; do :; done
    fi

    [ -d /sys/class/net/ap0 ] || sysctl -w net.ipv4.ip_forward=0 >/dev/null 2>&1 || true
}

unbind_one_gadget() {
    local gdir="$1"
    if [ -f "${gdir}/UDC" ]; then
        local cur_udc
        cur_udc="$(cat "${gdir}/UDC" 2>/dev/null || true)"
        if [ -n "$cur_udc" ]; then
            printf '\n' > "${gdir}/UDC" 2>/dev/null || true
            sleep 0.25
        fi
    fi
}

cleanup_mass_gadget() {
    unbind_one_gadget "$GADGET_MASS"
    if [ -d "$GADGET_MASS" ]; then
        [ -w "${GADGET_MASS}/functions/mass_storage.0/lun.0/file" ] && \
            printf '\n' > "${GADGET_MASS}/functions/mass_storage.0/lun.0/file" 2>/dev/null || true
        rm -f "${GADGET_MASS}/configs/c.1/mass_storage.0" 2>/dev/null || true
        rmdir "${GADGET_MASS}/configs/c.1/strings/0x409" 2>/dev/null || true
        rmdir "${GADGET_MASS}/configs/c.1" 2>/dev/null || true
        rmdir "${GADGET_MASS}/functions/mass_storage.0" 2>/dev/null || true
        rmdir "${GADGET_MASS}/strings/0x409" 2>/dev/null || true
        rmdir "$GADGET_MASS" 2>/dev/null || true
    fi
    rm -f "$IMAGE_FILE"
}

cleanup_acm_gadget() {
    systemctl stop serial-getty@ttyGS0.service 2>/dev/null || true
    unbind_one_gadget "$GADGET_ACM"
    if [ -d "$GADGET_ACM" ]; then
        rm -f "${GADGET_ACM}/configs/c.1/acm.usb0" 2>/dev/null || true
        rmdir "${GADGET_ACM}/configs/c.1/strings/0x409" 2>/dev/null || true
        rmdir "${GADGET_ACM}/configs/c.1" 2>/dev/null || true
        rmdir "${GADGET_ACM}/functions/acm.usb0" 2>/dev/null || true
        rmdir "${GADGET_ACM}/strings/0x409" 2>/dev/null || true
        rmdir "$GADGET_ACM" 2>/dev/null || true
    fi
}

unbind_all_gadgets() {
    local udc
    udc="$(ls /sys/class/udc 2>/dev/null | head -n 1 || true)"
    if [ -n "$udc" ]; then
        systemctl stop "tb710fu-mtp@${udc}.service" 2>/dev/null || true
    fi
    systemctl stop "tb710fu-mtp@a600000.usb.service" 2>/dev/null || true
    unbind_one_gadget "$GADGET_MTP"

    ip link set usb0 down 2>/dev/null || true
    unbind_one_gadget "$GADGET_NCM"
    cleanup_mass_gadget
    cleanup_acm_gadget
    [ -d /sys/kernel/config/usb_gadget/g_display ] && [ -x /usr/local/sbin/tb-usb-display ] && /usr/local/sbin/tb-usb-display off >/dev/null 2>&1 || true
    [ -d /sys/kernel/config/usb_gadget/g_av ] && [ -x /usr/local/sbin/tb-usb-av-gadget ] && /usr/local/sbin/tb-usb-av-gadget off >/dev/null 2>&1 || true
    [ -d /sys/kernel/config/usb_gadget/g_pro ] && [ -x /usr/local/sbin/tb-usb-gadget-pro ] && /usr/local/sbin/tb-usb-gadget-pro off >/dev/null 2>&1 || true
}

ensure_device_role_and_udc() {
    mountpoint -q /sys/kernel/config || mount -t configfs none /sys/kernel/config
    modprobe libcomposite 2>/dev/null || true

    if [ -w "$USB_ROLE_FILE" ]; then
        printf 'device\n' > "$USB_ROLE_FILE" 2>/dev/null || true
    fi
    if [ -x /usr/local/bin/tb-usbmode ]; then
        /usr/local/bin/tb-usbmode device >/dev/null 2>&1 || true
    fi

    local n=0 udc=""
    while [ "$n" -lt 20 ]; do
        udc="$(ls /sys/class/udc 2>/dev/null | head -n 1 || true)"
        [ -n "$udc" ] && break
        sleep 0.25
        n=$((n + 1))
    done
    if [ -z "$udc" ]; then
        echo "No USB Device Controller (UDC) found" >&2
        exit 1
    fi
    echo "$udc"
}

ensure_ncm_gadget_bound() {
    local udc
    udc="$(ensure_device_role_and_udc)"

    mkdir -p "$GADGET_NCM"
    if [ -z "$(cat "${GADGET_NCM}/UDC" 2>/dev/null || true)" ]; then
        echo 0x1d6b > "${GADGET_NCM}/idVendor"
        echo 0x0104 > "${GADGET_NCM}/idProduct"
        mkdir -p "${GADGET_NCM}/strings/0x409" \
                 "${GADGET_NCM}/functions/ncm.usb0" \
                 "${GADGET_NCM}/configs/c.1/strings/0x409"
        echo "TB710FU-ubuntu-ncm" > "${GADGET_NCM}/strings/0x409/product"
        echo "tb710fu" > "${GADGET_NCM}/strings/0x409/serialnumber"
        echo "ncm" > "${GADGET_NCM}/configs/c.1/strings/0x409/configuration"
        [ -e "${GADGET_NCM}/configs/c.1/ncm.usb0" ] || ln -s "${GADGET_NCM}/functions/ncm.usb0" "${GADGET_NCM}/configs/c.1/ncm.usb0"
        echo "$udc" > "${GADGET_NCM}/UDC"
    fi

    local n=0
    while [ ! -e /sys/class/net/usb0 ] && [ "$n" -lt 30 ]; do
        sleep 0.2
        n=$((n + 1))
    done
    if [ ! -e /sys/class/net/usb0 ]; then
        echo "Timed out waiting for usb0 gadget interface" >&2
        exit 1
    fi

    if [ -x /usr/local/libexec/tb-usb-ncm-identity.py ]; then
        /usr/local/libexec/tb-usb-ncm-identity.py >/dev/null 2>&1 || true
    fi
}

validate_image_path() {
    local raw="$1"
    if [ -z "$raw" ]; then
        echo "Missing ISO/IMG file path" >&2
        exit 2
    fi
    local resolved
    resolved="$(realpath -e -- "$raw" 2>/dev/null || true)"
    if [ -z "$resolved" ] || [ ! -f "$resolved" ] || [ ! -s "$resolved" ]; then
        echo "Image file not found or empty: $raw" >&2
        exit 2
    fi
    case "$resolved" in
        "${TARGET_HOME}"/*|/srv/TB710FU-USB/*) ;;
        *)
            echo "Refusing image outside ${TARGET_HOME} or /srv/TB710FU-USB: $resolved" >&2
            exit 2
            ;;
    esac
    echo "$resolved"
}

set_mode_share() {
    require_root
    acquire_lock

    systemctl stop tb710fu-host.service tb-ubuntu-usb-ncm.service 2>/dev/null || true
    stop_share_services
    unbind_all_gadgets
    ensure_ncm_gadget_bound

    if command -v nmcli >/dev/null 2>&1; then
        nmcli device set usb0 managed no >/dev/null 2>&1 || true
    fi

    ip addr flush dev usb0 2>/dev/null || true
    ip addr replace "$SHARE_CIDR" dev usb0
    ip link set usb0 up

    sysctl -w net.ipv4.ip_forward=1 >/dev/null
    sysctl -w net.ipv4.conf.usb0.rp_filter=0 >/dev/null 2>&1 || true

    # Inherit host proxy state (VPN/TUN policy routing / Tailscale table 52 / direct main);
    # only pin return traffic destined TO USB clients in main table.
    ip rule add pref "$RULE_PREF_DST" to "$SHARE_SUBNET" lookup main
    ip route flush cache 2>/dev/null || true

    nft -f - <<NFT_EOF
table inet tb_usb_share {
    chain input {
        type filter hook input priority -10; policy accept;
        iifname "usb0" udp dport { 53, 67, 68 } accept
        iifname "usb0" tcp dport 53 accept
    }
    chain forward {
        type filter hook forward priority -10; policy accept;
        iifname "usb0" tcp flags syn tcp option maxseg size set rt mtu
        oifname "usb0" tcp flags syn tcp option maxseg size set rt mtu
        iifname "usb0" accept
        oifname "usb0" ct state established,related accept
    }
    chain postrouting {
        type nat hook postrouting priority srcnat;
        oifname != "usb0" ip saddr ${SHARE_SUBNET} masquerade
    }
}
NFT_EOF

    if command -v iptables >/dev/null 2>&1; then
        if iptables -S FORWARD 2>/dev/null | grep -q -- '-P FORWARD DROP'; then
            iptables -I FORWARD 1 -i usb0 -m comment --comment tb-usb-share -j ACCEPT
            iptables -I FORWARD 2 -o usb0 -m conntrack --ctstate RELATED,ESTABLISHED -m comment --comment tb-usb-share -j ACCEPT
        fi
    fi

    : > "$LEASE_FILE"
    chmod 0644 "$LEASE_FILE"

    systemd-run \
        --unit="$DNSMASQ_UNIT" \
        --collect \
        --description="TB710FU USB Share DHCP Server" \
        /usr/sbin/dnsmasq \
        --keep-in-foreground \
        --user=root \
        --cache-size=0 \
        --filter-AAAA \
        --pid-file="$PID_FILE" \
        --interface=usb0 \
        --listen-address="$SHARE_IP" \
        --bind-interfaces \
        --except-interface=lo \
        --dhcp-authoritative \
        --dhcp-range=10.42.43.10,10.42.43.100,255.255.255.0,12h \
        --dhcp-option=option:router,"$SHARE_IP" \
        --dhcp-option=option:dns-server,"$SHARE_IP" \
        --server=1.1.1.1 \
        --server=223.5.5.5 \
        --dhcp-leasefile="$LEASE_FILE" \
        --no-hosts \
        --conf-file=/dev/null >/dev/null

    for _ in 1 2 3 4 5 6 7 8 9 10; do
        [ -s "$PID_FILE" ] && break
        sleep 0.1
    done
    chmod 0644 "$PID_FILE" 2>/dev/null || true
    printf 'share\n' > "$MODE_FILE"
    chmod 0644 "$MODE_FILE"
}

connect_usb_client_ifaces() {
    command -v nmcli >/dev/null 2>&1 || return 0
    for netpath in /sys/class/net/*; do
        [ -d "$netpath" ] || continue
        local dev
        dev="$(basename "$netpath")"
        case "$dev" in
            lo|wlp*|wlan*|tun*|utun*|wg*|tailscale*|docker*|virbr*) continue ;;
        esac
        [ -d "${netpath}/wireless" ] && continue
        local devlink
        devlink="$(readlink -f "${netpath}/device" 2>/dev/null || true)"
        case "$devlink" in
            *usb*)
                nmcli device set "$dev" managed yes >/dev/null 2>&1 || true
                (nmcli device connect "$dev" >/dev/null 2>&1 || true) &
                ;;
        esac
    done
}

force_host_role() {
    if [ -w "$USB_ROLE_FILE" ]; then
        printf 'host\n' > "$USB_ROLE_FILE" 2>/dev/null || true
    fi
    if [ -x /usr/local/bin/tb-usbmode ]; then
        /usr/local/bin/tb-usbmode host >/dev/null 2>&1 || true
    fi
}

set_mode_client() {
    require_root
    acquire_lock

    systemctl stop tb710fu-host.service tb-ubuntu-usb-ncm.service 2>/dev/null || true
    stop_share_services
    unbind_all_gadgets

    for mod in cdc_ncm cdc_ether r8152 r8153_ecm asix ax88179_178a smsc95xx lan78xx rndis_host ipheth aqc111 cdc_mbim qmi_wwan; do
        modprobe "$mod" 2>/dev/null || true
    done

    force_host_role

    printf 'client\n' > "$MODE_FILE"
    chmod 0644 "$MODE_FILE"

    sleep 0.5
    if grep -qi '^05ac$' /sys/bus/usb/devices/*/idVendor 2>/dev/null; then
        systemctl start usbmuxd.service 2>/dev/null || true
    fi
    connect_usb_client_ifaces
}

set_mode_mtp() {
    require_root
    acquire_lock

    systemctl stop tb710fu-host.service tb-ubuntu-usb-ncm.service 2>/dev/null || true
    stop_share_services
    unbind_all_gadgets

    local udc
    udc="$(ensure_device_role_and_udc)"
    mkdir -p /srv/TB710FU-USB
    chmod 0777 /srv/TB710FU-USB 2>/dev/null || true

    systemctl start "tb710fu-mtp@${udc}.service"
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        [ -n "$(cat "${GADGET_MTP}/UDC" 2>/dev/null || true)" ] && break
        sleep 0.2
    done
    if [ -z "$(cat "${GADGET_MTP}/UDC" 2>/dev/null || true)" ]; then
        echo "MTP gadget failed to bind UDC (${udc})" >&2
        exit 1
    fi

    printf 'mtp\n' > "$MODE_FILE"
    chmod 0644 "$MODE_FILE"
}

set_mode_mass() {
    local kind="$1"   # iso or disk
    local raw_img="${2:-}"
    require_root
    acquire_lock

    if [ "$raw_img" = "auto" ] || [ -z "$raw_img" ]; then
        raw_img="$(find "$ISO_DEFAULT_DIR" "${TARGET_HOME}/下载" "${TARGET_HOME}/Downloads" -maxdepth 2 -type f \( -iname '*.iso' -o -iname '*.img' \) -printf '%T@ %p\n' 2>/dev/null | sort -nr | head -n 1 | cut -d' ' -f2- || true)"
        if [ -z "$raw_img" ]; then
            echo "未在 ~/ISO 或 ~/下载 目录找到 .iso/.img 镜像文件" >&2
            exit 2
        fi
    fi

    local img
    img="$(validate_image_path "$raw_img")"

    systemctl stop tb710fu-host.service tb-ubuntu-usb-ncm.service 2>/dev/null || true
    stop_share_services
    unbind_all_gadgets

    local udc
    udc="$(ensure_device_role_and_udc)"
    mkdir -p "${GADGET_MASS}/strings/0x409" \
             "${GADGET_MASS}/functions/mass_storage.0" \
             "${GADGET_MASS}/configs/c.1/strings/0x409"

    echo 0x1d6b > "${GADGET_MASS}/idVendor"
    echo 0x0104 > "${GADGET_MASS}/idProduct"
    echo 0x0300 > "${GADGET_MASS}/bcdUSB"
    echo "super-speed" > "${GADGET_MASS}/max_speed" 2>/dev/null || true
    echo "Lenovo" > "${GADGET_MASS}/strings/0x409/manufacturer"
    echo "TB710FU USB Drive" > "${GADGET_MASS}/strings/0x409/product"
    echo "tb710fu-mass" > "${GADGET_MASS}/strings/0x409/serialnumber"
    echo "Mass Storage" > "${GADGET_MASS}/configs/c.1/strings/0x409/configuration"

    echo 1 > "${GADGET_MASS}/functions/mass_storage.0/stall" 2>/dev/null || true
    echo 1 > "${GADGET_MASS}/functions/mass_storage.0/lun.0/removable"
    echo 0 > "${GADGET_MASS}/functions/mass_storage.0/lun.0/nofua" 2>/dev/null || true
    if [ "$kind" = "iso" ]; then
        echo 1 > "${GADGET_MASS}/functions/mass_storage.0/lun.0/cdrom"
        echo 1 > "${GADGET_MASS}/functions/mass_storage.0/lun.0/ro"
    else
        echo 0 > "${GADGET_MASS}/functions/mass_storage.0/lun.0/cdrom"
        echo 0 > "${GADGET_MASS}/functions/mass_storage.0/lun.0/ro"
    fi
    echo "$img" > "${GADGET_MASS}/functions/mass_storage.0/lun.0/file"

    [ -e "${GADGET_MASS}/configs/c.1/mass_storage.0" ] || \
        ln -s "${GADGET_MASS}/functions/mass_storage.0" "${GADGET_MASS}/configs/c.1/mass_storage.0"
    echo "$udc" > "${GADGET_MASS}/UDC"

    printf '%s\n' "$img" > "$IMAGE_FILE"
    chmod 0644 "$IMAGE_FILE"
    printf '%s\n' "$kind" > "$MODE_FILE"
    chmod 0644 "$MODE_FILE"
}

set_mode_serial() {
    local with_login="${1:-0}"
    require_root
    acquire_lock

    systemctl stop tb710fu-host.service tb-ubuntu-usb-ncm.service 2>/dev/null || true
    stop_share_services
    unbind_all_gadgets

    local udc
    udc="$(ensure_device_role_and_udc)"
    mkdir -p "${GADGET_ACM}/strings/0x409" \
             "${GADGET_ACM}/functions/acm.usb0" \
             "${GADGET_ACM}/configs/c.1/strings/0x409"

    echo 0x1d6b > "${GADGET_ACM}/idVendor"
    echo 0x0104 > "${GADGET_ACM}/idProduct"
    echo "Lenovo" > "${GADGET_ACM}/strings/0x409/manufacturer"
    echo "TB710FU USB Serial" > "${GADGET_ACM}/strings/0x409/product"
    echo "tb710fu-acm" > "${GADGET_ACM}/strings/0x409/serialnumber"
    echo "CDC ACM Serial" > "${GADGET_ACM}/configs/c.1/strings/0x409/configuration"

    [ -e "${GADGET_ACM}/configs/c.1/acm.usb0" ] || \
        ln -s "${GADGET_ACM}/functions/acm.usb0" "${GADGET_ACM}/configs/c.1/acm.usb0"
    echo "$udc" > "${GADGET_ACM}/UDC"

    for _ in 1 2 3 4 5 6 7 8 9 10; do
        [ -e /dev/ttyGS0 ] && break
        sleep 0.2
    done
    if [ "$with_login" = "1" ] && [ -e /dev/ttyGS0 ]; then
        systemctl start serial-getty@ttyGS0.service 2>/dev/null || true
    fi

    printf 'serial\n' > "$MODE_FILE"
    chmod 0644 "$MODE_FILE"
}

set_mode_off() {
    require_root
    acquire_lock

    systemctl stop tb710fu-host.service tb-ubuntu-usb-ncm.service 2>/dev/null || true
    stop_share_services
    unbind_all_gadgets

    if command -v nmcli >/dev/null 2>&1; then
        for netpath in /sys/class/net/*; do
            [ -d "$netpath" ] || continue
            local dev devlink
            dev="$(basename "$netpath")"
            case "$dev" in
                lo|wlp*|wlan*|tun*|utun*|wg*|tailscale*|docker*|virbr*) continue ;;
            esac
            [ -d "${netpath}/wireless" ] && continue
            devlink="$(readlink -f "${netpath}/device" 2>/dev/null || true)"
            case "$devlink" in
                *usb*) nmcli device disconnect "$dev" >/dev/null 2>&1 || true ;;
            esac
        done
    fi

    printf 'off\n' > "$MODE_FILE"
    chmod 0644 "$MODE_FILE"
}

handle_udev_add() {
    local dev="${1:-}"
    [ -n "$dev" ] || exit 0
    [ -f "$MODE_FILE" ] || exit 0
    local mode
    mode="$(cat "$MODE_FILE" 2>/dev/null || true)"
    [ "$mode" = "client" ] || exit 0
    [ -d "/sys/class/net/${dev}/wireless" ] && exit 0
    if command -v nmcli >/dev/null 2>&1; then
        nmcli device set "$dev" managed yes >/dev/null 2>&1 || true
        nmcli device connect "$dev" >/dev/null 2>&1 || true
    fi
}

handle_typec_partner() {
    [ -f "$MODE_FILE" ] || exit 0
    local mode
    mode="$(cat "$MODE_FILE" 2>/dev/null || true)"
    case "$mode" in
        client)
            force_host_role
            sleep 0.5
            connect_usb_client_ifaces
            ;;
        share|mtp|iso|disk|serial)
            if [ -w "$USB_ROLE_FILE" ]; then
                printf 'device\n' > "$USB_ROLE_FILE" 2>/dev/null || true
            fi
            if [ -x /usr/local/bin/tb-usbmode ]; then
                /usr/local/bin/tb-usbmode device >/dev/null 2>&1 || true
            fi
            ;;
    esac
}

print_status_json() {
    python3 - <<'PY_EOF'
import json
import subprocess
from pathlib import Path

def read_text(path):
    try:
        return Path(path).read_text().strip()
    except Exception:
        return ""

def get_ipv4(dev):
    if not dev:
        return ""
    try:
        out = subprocess.check_output(
            ["ip", "-4", "-o", "addr", "show", "dev", dev],
            stderr=subprocess.DEVNULL,
            text=True,
        )
        for line in out.splitlines():
            parts = line.split()
            if "inet" in parts:
                idx = parts.index("inet")
                if idx + 1 < len(parts):
                    return parts[idx + 1].split("/")[0]
    except Exception:
        pass
    return ""

def get_nm_states():
    states = {}
    try:
        out = subprocess.check_output(
            ["nmcli", "-t", "-f", "DEVICE,STATE", "device", "status"],
            stderr=subprocess.DEVNULL,
            text=True,
        )
        for line in out.splitlines():
            if ":" in line:
                d, s = line.split(":", 1)
                states[d] = s
    except Exception:
        pass
    return states

def list_usb_devices():
    devs = []
    hint = ""
    usb_dir = Path("/sys/bus/usb/devices")
    if not usb_dir.exists():
        return devs, hint
    for p in sorted(usb_dir.iterdir()):
        vid = read_text(p / "idVendor").lower()
        pid = read_text(p / "idProduct").lower()
        if not vid or vid == "1d6b":
            continue
        mfg = read_text(p / "manufacturer")
        prod = read_text(p / "product")
        label = " ".join(x for x in (mfg, prod) if x) or f"{vid}:{pid}"
        devs.append(label)
        if vid == "05ac":
            if Path("/sys/module/ipheth").exists():
                hint = "检测到 iPhone：请确认手机已开启「个人热点」并在弹窗中点击「信任」。"
            else:
                hint = "检测到 iPhone：当前内核缺少 ipheth 驱动。"
        else:
            for intf in p.glob(f"{p.name}:*"):
                cls = read_text(intf / "bInterfaceClass").lower()
                sub = read_text(intf / "bInterfaceSubClass").lower()
                proto = read_text(intf / "bInterfaceProtocol").lower()
                if (cls == "e0" and sub == "01" and proto == "03") or (cls == "02" and sub == "02" and proto == "ff"):
                    if Path("/sys/module/rndis_host").exists():
                        hint = "检测到安卓 RNDIS 设备：正在等待网卡初始化或手机端确认共享。"
                    else:
                        hint = "检测到 RNDIS 设备：当前内核缺少 rndis_host 驱动。"
    return devs, hint

usb_role = read_text("/sys/class/usb_role/a600000.usb-role-switch/role")
typec_role = read_text("/sys/class/typec/port0/data_role")
udc_ncm = read_text("/sys/kernel/config/usb_gadget/g1/UDC")
udc_mtp = read_text("/sys/kernel/config/usb_gadget/tb710fu-mtp/UDC")
udc_mass = read_text("/sys/kernel/config/usb_gadget/g_mass/UDC")
udc_acm = read_text("/sys/kernel/config/usb_gadget/g_acm/UDC")
gadget_bound = bool(udc_ncm or udc_mtp or udc_mass or udc_acm)
mode_file = read_text("/run/tb-usb-net/mode")
mass_image = read_text("/run/tb-usb-net/mass_image")

pid_str = read_text("/run/tb-usb-net/dnsmasq.pid")
dnsmasq_alive = pid_str.isdigit() and Path(f"/proc/{pid_str}").exists()
if not dnsmasq_alive:
    try:
        rc = subprocess.run(
            ["systemctl", "is-active", "--quiet", "tb-usb-net-dnsmasq.service"],
            stderr=subprocess.DEVNULL,
        ).returncode
        dnsmasq_alive = (rc == 0)
    except Exception:
        pass

if udc_mtp:
    mode = "mtp"
elif udc_mass:
    mode = mode_file if mode_file in ("iso", "disk") else "iso"
elif udc_acm:
    mode = "serial"
elif mode_file == "share" and bool(udc_ncm) and dnsmasq_alive:
    mode = "share"
elif mode_file == "client":
    mode = "client"
elif mode_file == "off":
    mode = "off"
elif usb_role == "host" and not gadget_bound:
    mode = "client"
else:
    mode = "off"

iface = ""
carrier = False
ip = ""
clients = []
nm_state = ""
usb_devices = []
hint = ""

if mode == "share":
    if Path("/sys/class/net/usb0").exists():
        iface = "usb0"
        carrier = read_text("/sys/class/net/usb0/carrier") == "1"
        ip = get_ipv4("usb0")
    lease_text = read_text("/run/tb-usb-net/dnsmasq.leases")
    for line in lease_text.splitlines():
        parts = line.split()
        if len(parts) >= 4:
            c_ip = parts[2]
            c_host = parts[3]
            clients.append(f"{c_ip} ({c_host})" if c_host and c_host != "*" else c_ip)
elif mode == "client":
    nm_states = get_nm_states()
    candidates = []
    net_dir = Path("/sys/class/net")
    for p in sorted(net_dir.iterdir()):
        dev = p.name
        if dev == "lo" or dev.startswith(("wlp", "wlan", "tun", "utun", "wg", "tailscale", "docker", "virbr")):
            continue
        if (p / "wireless").exists():
            continue
        dev_link = p / "device"
        if not dev_link.exists():
            continue
        try:
            resolved = str(dev_link.resolve())
        except Exception:
            continue
        if "usb" in resolved:
            dev_ip = get_ipv4(dev)
            dev_carrier = read_text(p / "carrier") == "1"
            candidates.append((bool(dev_ip), dev_carrier, dev, dev_ip, nm_states.get(dev, "")))
    if candidates:
        candidates.sort(key=lambda x: (x[0], x[1]), reverse=True)
        _, carrier, iface, ip, nm_state = candidates[0]
    else:
        usb_devices, hint = list_usb_devices()
elif mode == "mtp":
    iface = "/srv/TB710FU-USB"
elif mode in ("iso", "disk"):
    iface = Path(mass_image).name if mass_image else ""
elif mode == "serial":
    iface = "/dev/ttyGS0" if Path("/dev/ttyGS0").exists() else ""

print(json.dumps({
    "mode": mode,
    "usb_role": usb_role,
    "typec_role": typec_role,
    "gadget_bound": gadget_bound,
    "iface": iface,
    "carrier": carrier,
    "ip": ip,
    "clients": clients,
    "nm_state": nm_state,
    "usb_devices": usb_devices,
    "mass_image": mass_image,
    "hint": hint,
}, ensure_ascii=False))
PY_EOF
}

case "${1:-status}" in
    status)
        print_status_json
        ;;
    set)
        case "${2:-}" in
            share)        set_mode_share ;;
            client)       set_mode_client ;;
            mtp)          set_mode_mtp ;;
            iso)          set_mode_mass iso "${3:-auto}" ;;
            iso-auto)     set_mode_mass iso auto ;;
            disk)         set_mode_mass disk "${3:-}" ;;
            serial)       set_mode_serial 0 ;;
            serial-login) set_mode_serial 1 ;;
            off)          set_mode_off ;;
            *)
                echo "Usage: $0 set [share|client|mtp|iso [path]|iso-auto|disk <path>|serial|serial-login|off]" >&2
                exit 2
                ;;
        esac
        ;;
    udev-add)
        handle_udev_add "${2:-}"
        ;;
    typec-partner)
        handle_typec_partner
        ;;
    *)
        echo "Usage: $0 [status|set <share|client|mtp|iso|disk|serial|off>]" >&2
        exit 2
        ;;
esac
