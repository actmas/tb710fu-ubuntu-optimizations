#!/usr/bin/env bash
# Install upgraded GJS-OSK for TB710FU (GNOME Shell 45-51) with Window Avoidance
# and Physical Keyboard (Pogo fold-aware / USB / Bluetooth) auto-popup suppression.
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EXT_UUID="gjsosk@vishram1123.com"
DST_DIR="${HOME}/.local/share/gnome-shell/extensions/${EXT_UUID}"
BACKUP_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/tb710fu-gjsosk/backup"

mkdir -p "$(dirname "$DST_DIR")" "$BACKUP_DIR"

if [[ -d "$DST_DIR" && ! -d "$BACKUP_DIR/prev-extension" ]]; then
  cp -a "$DST_DIR" "$BACKUP_DIR/prev-extension"
fi
if [[ ! -f "$BACKUP_DIR/enabled-extensions.txt" ]]; then
  gsettings get org.gnome.shell enabled-extensions > "$BACKUP_DIR/enabled-extensions.txt" 2>/dev/null || true
fi

rm -rf "$DST_DIR"
cp -a "$DIR/extension" "$DST_DIR"

if command -v glib-compile-schemas >/dev/null 2>&1 && [[ -d "$DST_DIR/schemas" ]]; then
  glib-compile-schemas "$DST_DIR/schemas"
fi

# Enable extension on current session (a Wayland re-login may be required if newly installed)
gnome-extensions enable "$EXT_UUID" 2>/dev/null || true

echo "Installed upgraded GJS-OSK to $DST_DIR."
echo "Note: Log out and log back in if GNOME Shell did not previously discover $EXT_UUID."
echo "Toggle landscape merged vs split layout anytime with: bash $DIR/toggle-split.sh"
