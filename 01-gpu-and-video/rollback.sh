#!/usr/bin/env bash
# Rollback TB710FU user-space GPU driver optimization and restore pre-install backups
set -euo pipefail

USER_HOME="${HOME}"
STATE_DIR="${XDG_CONFIG_HOME:-$USER_HOME/.config}/tb710fu-gpu-opt"
BACKUP_DIR="${XDG_STATE_HOME:-$USER_HOME/.local/state}/tb710fu-gpu-opt/backup"

systemctl --user disable --now tb710fu-gpu-guard.service 2>/dev/null || true
rm -f "$USER_HOME/.config/systemd/user/tb710fu-gpu-guard.service"
systemctl --user daemon-reload 2>/dev/null || true

restore_or_remove() {
  local name="$1"
  local dst="$2"
  if [[ -f "$BACKUP_DIR/$name" ]]; then
    install -m 0644 "$BACKUP_DIR/$name" "$dst"
  else
    rm -f "$dst"
  fi
}

restore_or_remove "80-tb710fu-gpu.conf" "$USER_HOME/.config/environment.d/80-tb710fu-gpu.conf"
restore_or_remove "chrome-flags.conf" "$USER_HOME/.config/chrome-flags.conf"
restore_or_remove "google-chrome.desktop" "$USER_HOME/.local/share/applications/google-chrome.desktop"
restore_or_remove ".drirc" "$USER_HOME/.drirc"

rm -f "$USER_HOME/.local/bin/tb710fu-mesa-run" \
      "$USER_HOME/.local/bin/tb710fu-gpu-guard" \
      "$USER_HOME/.local/bin/google-chrome-stable" \
      "$USER_HOME/.local/bin/google-chrome"
rm -rf "$STATE_DIR"

update-desktop-database "$USER_HOME/.local/share/applications" 2>/dev/null || true

systemctl --user unset-environment \
  LD_LIBRARY_PATH LIBGL_DRIVERS_PATH GBM_BACKENDS_PATH \
  __EGL_VENDOR_LIBRARY_FILENAMES VK_DRIVER_FILES TU_DEBUG 2>/dev/null || true

echo "Rolled back TB710FU GPU optimization. Custom Mesa (if built under ~/.local/opt/mesa-26.3.3-tb710fu) can be removed manually."
