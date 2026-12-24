#!/usr/bin/env bash
# Rollback / uninstall upgraded GJS-OSK extension
set -euo pipefail

EXT_UUID="gjsosk@vishram1123.com"
DST_DIR="${HOME}/.local/share/gnome-shell/extensions/${EXT_UUID}"
BACKUP_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/tb710fu-gjsosk/backup"

echo "[rollback] Disabling ${EXT_UUID}..."
gnome-extensions disable "$EXT_UUID" 2>/dev/null || true

if [[ -d "$BACKUP_DIR/prev-extension" ]]; then
  rm -rf "$DST_DIR"
  cp -a "$BACKUP_DIR/prev-extension" "$DST_DIR"
  echo "[rollback] Restored previous ${EXT_UUID} from ${BACKUP_DIR}/prev-extension."
else
  rm -rf "$DST_DIR"
  echo "[rollback] Removed ${DST_DIR}."
fi

if [[ -f "$BACKUP_DIR/enabled-extensions.txt" ]]; then
  gsettings set org.gnome.shell enabled-extensions "$(cat "$BACKUP_DIR/enabled-extensions.txt")" 2>/dev/null || true
fi

echo "[rollback] Done."
