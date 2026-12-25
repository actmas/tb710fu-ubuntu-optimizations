#!/usr/bin/env bash
echo "============================================================"
echo "  TB710FU USB-C 便携副屏指南 (macOS)"
echo "============================================================"
echo ""
echo "方式 1（零安装软件 · 推荐）："
echo "  1. 在 TB710FU 平板打开「AirPlay 2 投屏接收 (TB710FU-3.2K)」"
echo "  2. 在 Mac 顶部控制中心 -> 屏幕镜像 -> 选择 TB710FU-3.2K -> 「用作单独显示器」"
echo "     (数据直接走 5 Gbps USB-C 直连通道 10.42.44.1，无需装任何软件！)"
echo ""
echo "方式 2（高刷 120Hz · Moonlight + Sunshine）："
if command -v sunshine >/dev/null 2>&1; then
    echo "  检测到已安装 Sunshine，正在启动..."
    sunshine &
    open "https://localhost:47990"
else
    echo "  如需 120Hz 低延迟串流，可运行：brew install --cask lizardbyte/homebrew/sunshine"
fi
echo ""
read -rp "按回车键关闭窗口..."
