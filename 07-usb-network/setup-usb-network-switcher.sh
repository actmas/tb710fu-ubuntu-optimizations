#!/usr/bin/env bash
# TB710FU Ubuntu USB 双模式网络切换安装脚本 (v2)
# 功能：
#   1. USB 分享网络给其他设备（USB Gadget CDC NCM + dnsmasq DHCP/DNS + nftables NAT + VPN/TUN 路由旁路）
#   2. 通过 USB 访问其他设备共享的网络（USB Host 模式 + NetworkManager 自动 DHCP + 热插拔角色保持）
#   3. 关闭模式（完全停止共享与 Gadget）
#   4. GNOME Shell 50 快速设置面板（与 Wi-Fi / 蓝牙 / 亮度同级）开关与子菜单（tb-usb-net@local）
set -euo pipefail

if [ "${EUID:-$(id -u)}" -ne 0 ]; then
    echo "请使用 sudo 运行本安装脚本："
    echo "  sudo bash \"$0\""
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET_USER="${SUDO_USER:-}"
if [ -z "$TARGET_USER" ] || [ "$TARGET_USER" = "root" ]; then
    TARGET_USER="$(awk -F: '$3>=1000 && $3<60000 {print $1; exit}' /etc/passwd)"
fi
TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
if [ -z "$TARGET_HOME" ] || [ ! -d "$TARGET_HOME" ]; then
    echo "无法定位用户 ${TARGET_USER} 的主目录" >&2
    exit 1
fi

echo "==> [1/5] 安装后端控制脚本 /usr/local/sbin/tb-usb-net.sh ..."
install -d -m 0755 /usr/local/sbin
cat <<'EOF' > /usr/local/sbin/tb-usb-net.sh
#!/usr/bin/env bash
set -euo pipefail

STATE_DIR="/run/tb-usb-net"
LOCK_FILE="${STATE_DIR}/lock"
MODE_FILE="${STATE_DIR}/mode"
PID_FILE="${STATE_DIR}/dnsmasq.pid"
LEASE_FILE="${STATE_DIR}/dnsmasq.leases"
DNSMASQ_UNIT="tb-usb-net-dnsmasq.service"
GADGET_DIR="/sys/kernel/config/usb_gadget/g1"
USB_ROLE_FILE="/sys/class/usb_role/a600000.usb-role-switch/role"

# 使用独立网段 10.42.43.0/24，避免对端设备复用旧的 172.16.43.x 无网关救援租约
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
    flock -w 15 9 || { echo "Another USB network operation is in progress" >&2; exit 1; }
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

    # 清理为分享网段添加的策略路由（绕过 VPN / TUN 劫持）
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

    sysctl -w net.ipv4.ip_forward=0 >/dev/null 2>&1 || true
}

unbind_gadget() {
    if [ -f "${GADGET_DIR}/UDC" ]; then
        local cur_udc
        cur_udc="$(cat "${GADGET_DIR}/UDC" 2>/dev/null || true)"
        if [ -n "$cur_udc" ]; then
            ip link set usb0 down 2>/dev/null || true
            printf '\n' > "${GADGET_DIR}/UDC" 2>/dev/null || true
            sleep 0.3
        fi
    fi
}

ensure_gadget_bound() {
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

    mkdir -p "$GADGET_DIR"
    if [ -z "$(cat "${GADGET_DIR}/UDC" 2>/dev/null || true)" ]; then
        echo 0x1d6b > "${GADGET_DIR}/idVendor"
        echo 0x0104 > "${GADGET_DIR}/idProduct"
        mkdir -p "${GADGET_DIR}/strings/0x409" \
                 "${GADGET_DIR}/functions/ncm.usb0" \
                 "${GADGET_DIR}/configs/c.1/strings/0x409"
        echo "TB710FU-ubuntu-ncm" > "${GADGET_DIR}/strings/0x409/product"
        echo "tb710fu" > "${GADGET_DIR}/strings/0x409/serialnumber"
        echo "ncm" > "${GADGET_DIR}/configs/c.1/strings/0x409/configuration"
        [ -e "${GADGET_DIR}/configs/c.1/ncm.usb0" ] || ln -s "${GADGET_DIR}/functions/ncm.usb0" "${GADGET_DIR}/configs/c.1/ncm.usb0"
        echo "$udc" > "${GADGET_DIR}/UDC"
    fi

    n=0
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

set_mode_share() {
    require_root
    acquire_lock

    # 同时停止救援 SSH 和旧 udhcpd，防止抢占 67 端口或分配无网关租约
    systemctl stop tb710fu-host.service tb-ubuntu-usb-ncm.service 2>/dev/null || true
    stop_share_services
    ensure_gadget_bound

    if command -v nmcli >/dev/null 2>&1; then
        nmcli device set usb0 managed no >/dev/null 2>&1 || true
    fi

    ip addr flush dev usb0 2>/dev/null || true
    ip addr replace "$SHARE_CIDR" dev usb0
    ip link set usb0 up

    sysctl -w net.ipv4.ip_forward=1 >/dev/null
    sysctl -w net.ipv4.conf.usb0.rp_filter=0 >/dev/null 2>&1 || true

    # 关键：在常见 TUN / VPN 策略路由 (5000+) 之前让 usb0 流量走 main 路由表，确保 NAT 正常出网
    ip rule add pref "$RULE_PREF_SRC" from "$SHARE_SUBNET" lookup main
    ip rule add pref "$RULE_PREF_DST" to "$SHARE_SUBNET" lookup main
    ip route flush cache 2>/dev/null || true

    nft -f - <<NFT_EOF
table inet tb_usb_share {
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

    # --port=0 关闭本机 DNS 转发，避免本地代理 Fake-IP (198.18.x.x) 污染对端解析；
    # 使用 systemd-run 托管到 system.slice，避免 GNOME 会话重载/注销时误杀 dnsmasq。
    systemd-run \
        --unit="$DNSMASQ_UNIT" \
        --collect \
        --description="TB710FU USB Share DHCP Server" \
        /usr/sbin/dnsmasq \
        --keep-in-foreground \
        --user=root \
        --port=0 \
        --pid-file="$PID_FILE" \
        --interface=usb0 \
        --listen-address="$SHARE_IP" \
        --bind-dynamic \
        --except-interface=lo \
        --dhcp-authoritative \
        --dhcp-range=10.42.43.10,10.42.43.100,255.255.255.0,12h \
        --dhcp-option=option:router,"$SHARE_IP" \
        --dhcp-option=option:dns-server,223.5.5.5,119.29.29.29,8.8.8.8 \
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
    unbind_gadget

    for mod in cdc_ncm cdc_ether r8152 r8153_ecm asix ax88179_178a smsc95xx lan78xx rndis_host ipheth; do
        modprobe "$mod" 2>/dev/null || true
    done

    force_host_role

    printf 'client\n' > "$MODE_FILE"
    chmod 0644 "$MODE_FILE"

    sleep 0.5
    # 若已提前插入 iPhone，确保 usbmuxd 运行以完成信任与热点握手
    if grep -qi '^05ac$' /sys/bus/usb/devices/*/idVendor 2>/dev/null; then
        systemctl start usbmuxd.service 2>/dev/null || true
    fi
    connect_usb_client_ifaces
}

set_mode_off() {
    require_root
    acquire_lock

    systemctl stop tb710fu-host.service tb-ubuntu-usb-ncm.service 2>/dev/null || true
    stop_share_services
    unbind_gadget

    # 断开当前可能存在的外部 USB 网卡连接（保留常规 USB 外设能力）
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
    if [ "$mode" = "client" ]; then
        force_host_role
        sleep 0.5
        connect_usb_client_ifaces
    elif [ "$mode" = "share" ]; then
        if [ -w "$USB_ROLE_FILE" ]; then
            printf 'device\n' > "$USB_ROLE_FILE" 2>/dev/null || true
        fi
        if [ -x /usr/local/bin/tb-usbmode ]; then
            /usr/local/bin/tb-usbmode device >/dev/null 2>&1 || true
        fi
    fi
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
        if not vid or vid == "1d6b":  # skip root hubs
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
            # Check if any interface is RNDIS (e0/01/03 or 02/02/ff)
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
udc = read_text("/sys/kernel/config/usb_gadget/g1/UDC")
gadget_bound = bool(udc)
mode_file = read_text("/run/tb-usb-net/mode")

# 非 root 用户也能通过 /proc/<pid> 或 systemd 单元准确判断 dnsmasq 是否存活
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

if mode_file == "share" and gadget_bound and dnsmasq_alive:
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
            if c_host and c_host != "*":
                clients.append(f"{c_ip} ({c_host})")
            else:
                clients.append(c_ip)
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
            share)  set_mode_share ;;
            client) set_mode_client ;;
            off)    set_mode_off ;;
            *)
                echo "Usage: $0 set [share|client|off]" >&2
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
        echo "Usage: $0 [status|set <share|client|off>]" >&2
        exit 2
        ;;
esac
EOF
chmod 0755 /usr/local/sbin/tb-usb-net.sh

echo "==> [2/5] 配置 sudo 免密权限 /etc/sudoers.d/tb-usb-net ..."
cat <<EOF > /etc/sudoers.d/tb-usb-net
${TARGET_USER} ALL=(root) NOPASSWD: /usr/local/sbin/tb-usb-net.sh
EOF
chmod 0440 /etc/sudoers.d/tb-usb-net
visudo -cf /etc/sudoers.d/tb-usb-net

echo "==> [3/5] 配置 NetworkManager 允许管理外部 USB 网卡 ..."
cat <<'EOF' > /etc/NetworkManager/conf.d/95-tb-usb-ethernet-managed.conf
[keyfile]
unmanaged-devices=interface-name:usb0
EOF
chmod 0644 /etc/NetworkManager/conf.d/95-tb-usb-ethernet-managed.conf
systemctl reload NetworkManager 2>/dev/null || nmcli general reload 2>/dev/null || true

echo "==> [4/5] 配置 udev 规则（热插拔自动联网与 Type-C 角色保持）..."
cat <<'EOF' > /etc/udev/rules.d/95-tb-usb-net-client.rules
ACTION=="add", SUBSYSTEM=="net", SUBSYSTEMS=="usb", RUN+="/usr/bin/systemd-run --no-block /usr/local/sbin/tb-usb-net.sh udev-add %k"
ACTION=="add", SUBSYSTEM=="typec", KERNEL=="port*-partner", RUN+="/usr/bin/systemd-run --no-block /usr/local/sbin/tb-usb-net.sh typec-partner"
EOF
chmod 0644 /etc/udev/rules.d/95-tb-usb-net-client.rules
udevadm control --reload-rules

echo "==> [5/6] 安装并启用 GNOME Shell 快速设置扩展 tb-usb-net@local ..."
EXT_SRC="${SCRIPT_DIR}/gnome-extension/tb-usb-net@local"
EXT_DIR="${TARGET_HOME}/.local/share/gnome-shell/extensions/tb-usb-net@local"
if [ -d "$EXT_SRC" ]; then
    mkdir -p "$(dirname "$EXT_DIR")"
    rm -rf "$EXT_DIR"
    cp -a "$EXT_SRC" "$EXT_DIR"
fi
if [ -d "$EXT_DIR" ]; then
    chown -R "${TARGET_USER}:${TARGET_USER}" "$EXT_DIR"
    USER_UID="$(id -u "$TARGET_USER")"
    su - "$TARGET_USER" -c "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/${USER_UID}/bus gnome-extensions enable tb-usb-net@local" 2>/dev/null || true
else
    echo "警告：未找到扩展目录 ${EXT_DIR}" >&2
fi

echo "==> [6/6] 清理临时编译目录与 apt 缓存，释放内存与硬盘空间 ..."
if [ -d /tmp/tb-usb-mod-build ]; then
    rm -rf /tmp/tb-usb-mod-build
    echo "    已删除 /tmp/tb-usb-mod-build"
fi
apt-get autoremove -y --purge >/dev/null 2>&1 || true
apt-get clean >/dev/null 2>&1 || true
echo "    已清理 apt 缓存"

echo ""
echo "✅ 加固与清理全部完成！"
echo "  - 预编译/备用模块目录: ${SCRIPT_DIR}/prebuilt-modules/"
echo "  - 后端脚本已加固（flock 防并发 + systemd-run 托管 dnsmasq + iPhone/Android 准确状态提示）"
echo "  - 命令行快速验证: /usr/local/sbin/tb-usb-net.sh status"
