#!/usr/bin/env bash
set -euo pipefail
SCHEMA_DIR="$HOME/.local/share/gnome-shell/extensions/gjsosk@vishram1123.com/schemas"
CUR="$(gsettings --schemadir "$SCHEMA_DIR" get org.gnome.shell.extensions.gjsosk layout-landscape)"
if [[ "$CUR" == "12" || "$CUR" == "7" || "$CUR" == "6" || "$CUR" == "9" ]]; then
    gsettings --schemadir "$SCHEMA_DIR" set org.gnome.shell.extensions.gjsosk landscape-width-percent 86
    gsettings --schemadir "$SCHEMA_DIR" set org.gnome.shell.extensions.gjsosk layout-landscape 10
    echo "Switched landscape to: 合并大按键 (layout=10, width=86%)"
else
    gsettings --schemadir "$SCHEMA_DIR" set org.gnome.shell.extensions.gjsosk landscape-width-percent 70
    gsettings --schemadir "$SCHEMA_DIR" set org.gnome.shell.extensions.gjsosk layout-landscape 12
    echo "Switched landscape to: 分居两侧分体 (layout=12, width=70%)"
fi
