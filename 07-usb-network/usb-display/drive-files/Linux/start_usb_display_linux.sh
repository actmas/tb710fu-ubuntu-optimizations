#!/usr/bin/env bash
echo "============================================================"
echo "  TB710FU USB-C 便携副屏助手 (Linux)"
echo "  平板固定 USB IP: 10.42.44.1"
echo "============================================================"
if command -v sunshine >/dev/null 2>&1; then
    echo "检测到 Sunshine，正在启动并打开配对页 https://localhost:47990 ..."
    sunshine &
    xdg-open "https://localhost:47990" >/dev/null 2>&1 || true
else
    echo "本机未安装 Sunshine。"
    echo "安装方式：flatpak install flathub dev.lizardbyte.app.Sunshine"
    echo "安装后在平板点击「启动 Moonlight」即可直连本机 10.42.44.x！"
fi
