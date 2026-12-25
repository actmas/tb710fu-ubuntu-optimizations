#!/usr/bin/env bash
# Install TB710FU Hardware Control Center (tb-hardware-hub), lightweight task monitor,
# and portable GNOME application menu launchers (.desktop) for installed TB710FU GUIs.
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
USER_HOME="${HOME}"
BIN_DIR="${USER_HOME}/.local/bin"
APP_DIR="${USER_HOME}/.local/share/applications"

if [[ "${1:-}" == "--rollback" ]]; then
  rm -f "${BIN_DIR}/tb-hardware-hub" "${BIN_DIR}/tb-task-manager"
  for name in tb-hardware-hub tb-wifi-ap-gui tb-iphone-hub tb-usb-display-gui \
              tb-usb-av-gui tb-usb-hid-gui tb-usbip-gui tb-hw-record tb-cam-focus tb-gpu-top; do
    rm -f "${APP_DIR}/${name}.desktop"
  done
  update-desktop-database "$APP_DIR" 2>/dev/null || true
  echo "Removed TB710FU Hardware Control Center & desktop launchers."
  exit 0
fi

mkdir -p "$BIN_DIR" "$APP_DIR"
install -m 0755 "${DIR}/tb-hardware-hub" "${BIN_DIR}/tb-hardware-hub"
install -m 0755 "${DIR}/tb-task-manager" "${BIN_DIR}/tb-task-manager"

write_desktop() {
  local id="$1" name="$2" name_en="$3" comment="$4" icon="$5" cats="$6" wmclass="$7"
  if [[ -x "${BIN_DIR}/${id}" ]]; then
    cat <<EOF > "${APP_DIR}/${id}.desktop"
[Desktop Entry]
Type=Application
Name=${name}
Name[en]=${name_en}
Comment=${comment}
Exec=${BIN_DIR}/${id}
Icon=${icon}
Terminal=false
Categories=${cats}
StartupWMClass=${wmclass}
EOF
    chmod 0644 "${APP_DIR}/${id}.desktop"
  fi
}

write_desktop "tb-hardware-hub" "TB710FU 硬件控制中心" "TB710FU Hardware Hub" "一站式硬件控制、电池保护、显示刷新率、音频、网络与 20 项全系统体检" "preferences-system" "Settings;System;" "local.tb710fu.HardwareHub"
write_desktop "tb-wifi-ap-gui" "并发热点管理" "Wi-Fi 7 Hotspot Manager" "双信道并发热点开关、Wi-Fi 7 信道分析、扫码直连与设备管理" "network-wireless-hotspot-symbolic" "Network;Settings;System;" "local.tb710fu.WifiApManager"
write_desktop "tb-iphone-hub" "iPhone 互联中心" "iPhone Interop Hub" "隔空快传、剪贴板接力、AirPlay 2、蓝牙音箱、SMB3 与 USB-C 有线互通" "phone-symbolic" "Network;Utility;" "local.tb710fu.IphoneHub"
write_desktop "tb-usb-display-gui" "USB 便携副屏中心" "USB-C Portable Display" "5Gbps USB-C 副屏、Moonlight Iris 硬解与 HDMI 采集卡模式" "video-display" "System;Utility;" "local.tb710fu.UsbDisplayHub"
write_desktop "tb-usb-av-gui" "USB-C 影音外设坞" "USB-C AV Dock" "免驱 USB-C 四扬声器声卡 (UAC2) 与 13MP 超级摄像头 (UVC)" "camera-web" "AudioVideo;Utility;" "local.tb710fu.UsbAvDock"
write_desktop "tb-usb-hid-gui" "USB-C 触控板与宏面板" "USB-C Touchpad & Macro Pad" "免驱 USB-C 触控板、键盘直通与 20 键 BIOS/效率宏面板" "input-touchpad" "Utility;System;" "local.tb710fu.UsbHidPad"
write_desktop "tb-usbip-gui" "USB/IP 网络透传中心" "USB/IP Network Passthrough" "通过局域网或 Tailscale 跨设备透传与挂载真实 USB 外设" "drive-removable-media-usb" "Utility;Network;System;" "local.tb710fu.UsbIpHub"
write_desktop "tb-hw-record" "Iris 硬件录屏工作室" "Iris HW Screen Recorder" "Wayland Portal + 高通 Iris VA-API 硬件 HEVC/H.264 录屏" "camera-video" "AudioVideo;Recorder;" "local.tb710fu.HwRecord"
write_desktop "tb-cam-focus" "后置主摄对焦" "Rear Camera Focus" "OV13B10 13MP 音圈马达滑块调焦与一键反差自动对焦" "camera-photo" "AudioVideo;Utility;" "local.tb710fu.CamFocus"
write_desktop "tb-gpu-top" "Adreno 750 GPU 监控" "Adreno 750 GPU Monitor" "实时查看 Adreno 750 频率、负载、温度与显存客户端" "utilities-system-monitor" "System;Monitor;" "local.tb710fu.GpuTop"

update-desktop-database "$APP_DIR" 2>/dev/null || true
echo "Installed TB710FU Hardware Hub & desktop launchers in ${APP_DIR}."
echo "Rollback: bash $0 --rollback"
