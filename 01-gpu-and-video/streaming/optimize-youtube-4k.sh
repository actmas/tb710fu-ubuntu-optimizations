#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "请使用 sudo 运行此脚本：sudo $0"
  exit 1
fi

echo "[1/3] 写入流媒体 TCP 与网络缓冲区调优 (/etc/sysctl.d/70-tb710fu-youtube-net.conf)"
cat <<'EOF' > /etc/sysctl.d/70-tb710fu-youtube-net.conf
# TB710FU 4K 流媒体与高延迟代理链路 TCP 调优
# 防止 DASH 分片间隔空闲后重置拥塞窗口
net.ipv4.tcp_slow_start_after_idle = 0
# 开启 MTU 黑洞探测，避免透明代理/TUN 链路分片丢包
net.ipv4.tcp_mtu_probing = 1
# 启用 TCP Fast Open 降低分片请求握手延迟
net.ipv4.tcp_fastopen = 3
# 增大 socket 读写缓冲上限以支撑 4K 突发拉流
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.ipv4.tcp_rmem = 4096 262144 33554432
net.ipv4.tcp_wmem = 4096 65536 16777216
EOF
sysctl -p /etc/sysctl.d/70-tb710fu-youtube-net.conf >/dev/null

echo "[2/3] 恢复 Wi-Fi CN 国家码与发射功率"
if systemctl list-unit-files tb-wifi-regdom.service --no-legend 2>/dev/null | grep -q tb-wifi-regdom; then
  systemctl enable tb-wifi-regdom.service >/dev/null 2>&1 || true
fi
iw reg set CN 2>/dev/null || true
if iw dev wlp1s0 info >/dev/null 2>&1; then
  iw dev wlp1s0 set power_save off 2>/dev/null || true
  iw dev wlp1s0 set txpower auto 2>/dev/null || true
fi

echo "[3/3] 当前生效状态："
sysctl net.ipv4.tcp_slow_start_after_idle net.ipv4.tcp_mtu_probing net.ipv4.tcp_fastopen net.core.rmem_max
iw dev wlp1s0 link | grep -E 'SSID|signal|bitrate' || true
iw dev wlp1s0 info | grep -E 'txpower|channel' || true
echo "完成。请重启 Chrome 使 --disable-quic 与 VA-API 硬解参数生效。"
