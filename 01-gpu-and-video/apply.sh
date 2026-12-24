#!/usr/bin/env bash
# Apply TB710FU Mesa 26.3.3+ user-space GPU driver stack & hardening (no sudo required)
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
USER_HOME="${HOME}"
MESA_PREFIX="${TB710FU_MESA_PREFIX:-$USER_HOME/.local/opt/mesa-26.3.3-tb710fu}"
STATE_DIR="${XDG_CONFIG_HOME:-$USER_HOME/.config}/tb710fu-gpu-opt"
GOLDEN_DIR="$STATE_DIR/golden"
BACKUP_DIR="${XDG_STATE_HOME:-$USER_HOME/.local/state}/tb710fu-gpu-opt/backup"

mkdir -p \
  "$USER_HOME/.local/bin" \
  "$USER_HOME/.config/environment.d" \
  "$USER_HOME/.local/share/applications" \
  "$USER_HOME/.config/systemd/user" \
  "$GOLDEN_DIR" \
  "$BACKUP_DIR"

backup_once() {
  local dst="$1"
  local name="$2"
  if [[ -f "$dst" && ! -f "$BACKUP_DIR/$name" ]]; then
    cp -a "$dst" "$BACKUP_DIR/$name"
  fi
}

backup_once "$USER_HOME/.drirc" ".drirc"
backup_once "$USER_HOME/.config/environment.d/80-tb710fu-gpu.conf" "80-tb710fu-gpu.conf"
backup_once "$USER_HOME/.config/chrome-flags.conf" "chrome-flags.conf"
backup_once "$USER_HOME/.local/share/applications/google-chrome.desktop" "google-chrome.desktop"

render_template() {
  local src="$1"
  local dst="$2"
  sed \
    -e "s|__USER_HOME__|${USER_HOME}|g" \
    -e "s|__MESA_PREFIX__|${MESA_PREFIX}|g" \
    "$src" > "$dst"
}

# Build golden snapshot for tb710fu-gpu-guard
install -m 0755 "$DIR/configs/tb710fu-mesa-run" "$GOLDEN_DIR/tb710fu-mesa-run"
install -m 0755 "$DIR/configs/google-chrome-stable" "$GOLDEN_DIR/google-chrome-stable"
install -m 0644 "$DIR/configs/.drirc" "$GOLDEN_DIR/.drirc"
install -m 0644 "$DIR/configs/chrome-flags.conf" "$GOLDEN_DIR/chrome-flags.conf"
render_template "$DIR/configs/google-chrome.desktop.in" "$GOLDEN_DIR/google-chrome.desktop"
chmod 0644 "$GOLDEN_DIR/google-chrome.desktop"

HAS_CUSTOM_MESA=0
if compgen -G "$MESA_PREFIX/lib/libgallium-*.so" >/dev/null 2>&1; then
  HAS_CUSTOM_MESA=1
  render_template "$DIR/configs/80-tb710fu-gpu.conf.in" "$GOLDEN_DIR/80-tb710fu-gpu.conf"
  chmod 0644 "$GOLDEN_DIR/80-tb710fu-gpu.conf"

  # Generate local SHA-256 manifest for installed Mesa binaries
  MANIFEST="$STATE_DIR/mesa.sha256"
  : > "$MANIFEST"
  for rel in \
    lib/libgallium-*.so \
    lib/libEGL_mesa.so.0.0.0 \
    lib/libGLX_mesa.so.0.0.0 \
    lib/libgbm.so.1.0.0 \
    lib/libvulkan_freedreno.so \
    lib/dri/libdril_dri.so \
    lib/gbm/dri_gbm.so \
    share/glvnd/egl_vendor.d/50_mesa.json \
    share/vulkan/icd.d/freedreno_icd.aarch64.json \
    share/drirc.d/00-msm-defaults.conf; do
    for match in "$MESA_PREFIX"/$rel; do
      [[ -f "$match" ]] && sha256sum "$match" >> "$MANIFEST"
    done
  done
else
  echo "NOTE: Custom Mesa not found at $MESA_PREFIX; installing .drirc, Chrome flags, and safe fallback wrappers."
  echo "      Build Mesa 26.3.3+ with patches in mesa-patches/ (see README.md), then re-run this script."
  rm -f "$GOLDEN_DIR/80-tb710fu-gpu.conf" "$STATE_DIR/mesa.sha256"
fi

# Deploy files
install -m 0755 "$GOLDEN_DIR/tb710fu-mesa-run" "$USER_HOME/.local/bin/tb710fu-mesa-run"
install -m 0755 "$GOLDEN_DIR/google-chrome-stable" "$USER_HOME/.local/bin/google-chrome-stable"
ln -sfn google-chrome-stable "$USER_HOME/.local/bin/google-chrome"
install -m 0755 "$DIR/configs/tb710fu-gpu-guard" "$USER_HOME/.local/bin/tb710fu-gpu-guard"
install -m 0644 "$GOLDEN_DIR/.drirc" "$USER_HOME/.drirc"
install -m 0644 "$GOLDEN_DIR/chrome-flags.conf" "$USER_HOME/.config/chrome-flags.conf"
install -m 0644 "$GOLDEN_DIR/google-chrome.desktop" "$USER_HOME/.local/share/applications/google-chrome.desktop"
install -m 0644 "$DIR/configs/tb710fu-gpu-guard.service" "$USER_HOME/.config/systemd/user/tb710fu-gpu-guard.service"

if [[ "$HAS_CUSTOM_MESA" -eq 1 ]]; then
  install -m 0644 "$GOLDEN_DIR/80-tb710fu-gpu.conf" "$USER_HOME/.config/environment.d/80-tb710fu-gpu.conf"
  systemctl --user set-environment \
    "LD_LIBRARY_PATH=$MESA_PREFIX/lib" \
    "LIBGL_DRIVERS_PATH=$MESA_PREFIX/lib/dri" \
    "GBM_BACKENDS_PATH=$MESA_PREFIX/lib/gbm" \
    "__EGL_VENDOR_LIBRARY_FILENAMES=$MESA_PREFIX/share/glvnd/egl_vendor.d/50_mesa.json" \
    "VK_DRIVER_FILES=$MESA_PREFIX/share/vulkan/icd.d/freedreno_icd.aarch64.json" \
    "GSK_RENDERER=vulkan" \
    "GST_VA_ALL_DRIVERS=1" \
    "LIBVA_DRIVER_NAME=qcom" \
    "IRIS_VAAPI_ASYNC_EXPORT=1" 2>/dev/null || true
  systemctl --user unset-environment FD_MESA_DEBUG TU_DEBUG 2>/dev/null || true
fi

update-desktop-database "$USER_HOME/.local/share/applications" 2>/dev/null || true
systemctl --user daemon-reload 2>/dev/null || true
systemctl --user enable --now tb710fu-gpu-guard.service 2>/dev/null || true

echo "Applied TB710FU GPU optimization & hardening (custom_mesa=$HAS_CUSTOM_MESA)."
