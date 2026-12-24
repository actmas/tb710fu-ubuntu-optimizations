#!/usr/bin/env bash
# 可选：同步系统级 /etc/environment.d/80-tb710fu-gpu.conf（清除旧 noubwc 限制，仅在需要 sudo 同步系统默认配置时运行）
# 注意：普通用户会话已由 ~/.config/environment.d/80-tb710fu-gpu.conf 完整覆盖，无需强制运行本脚本。
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "请使用 sudo 运行：sudo bash $0"
  exit 1
fi

cp -a /etc/environment.d/80-tb710fu-gpu.conf /etc/environment.d/80-tb710fu-gpu.conf.bak-20261223 2>/dev/null || true
cat > /etc/environment.d/80-tb710fu-gpu.conf <<'EOF'
# TB710FU (Adreno 750) GPU & video decode base environment (2026-12-23)
# User session upgrades to Mesa 26.3.3+ via ~/.config/environment.d/80-tb710fu-gpu.conf
GSK_RENDERER=vulkan
ELECTRON_OZONE_PLATFORM_HINT=auto
GST_VA_ALL_DRIVERS=1
LIBVA_DRIVER_NAME=qcom
IRIS_VAAPI_ASYNC_EXPORT=1
EOF

echo "已同步 /etc/environment.d/80-tb710fu-gpu.conf（原文件备份至 .bak-20261223）。"
