# 08 — Upgraded GJS On-Screen Keyboard (GNOME Shell 45–51)

Enhanced fork of [Vishram1123/gjs-osk](https://github.com/Vishram1123/gjs-osk) (GPL-3.0-or-later) tailored for tablet daily driving on TB710FU / GNOME Shell 50 (Wayland).

## Key Additions Over Upstream GJS-OSK

1. **Automatic Window Avoidance (`extension/avoidance.js`)**: Automatically shifts/resizes bottom-region normal/dialog windows when the OSK opens so text inputs are not covered, and restores original geometry when the keyboard closes.
2. **External Physical Keyboard & Pogo Fold-Aware Policy (`extension/keyboardPolicy.js`)**:
   - Scans `/sys/class/input/event*` typing capability bitmasks (`TYPING_MASK`) while filtering out virtual/uinput keyboards, touchscreens, mice, pens, and system buttons.
   - Detects the Lenovo Pogo keyboard (`17ef:61ba`, `input/lenovo_kb`) and respects `/run/tb710fu-pogo-fold-*/state`: suppresses automatic OSK pop-up when unfolded, and immediately re-enables OSK when folded back into tablet mode.
   - Supports manual override via the GNOME Quick Settings indicator toggle (`indicator-enabled`).
3. **Zero Idle Main-Thread Polling (Stage 11)**: Eliminates background `50ms/300ms` idle intervals and redundant Clutter relayouts when the OSK is closed (`23.3/s → 0/s` main-thread wakeups).
4. **Landscape Merged / Split Toggle (`toggle-split.sh`)**: One-command switch between full-width merged keys (`layout=10, 86%`) and thumb-friendly split layout (`layout=12, 70%`).

## Install, Test & Rollback

```bash
# Install extension & compile GSettings schemas (no sudo)
bash install.sh

# Toggle merged vs split landscape layout
bash toggle-split.sh

# Run GJS unit tests
MUTTER_TYPELIB=$(find /usr/lib -maxdepth 3 -type d -name 'mutter-*' 2>/dev/null | head -n 1)
GI_TYPELIB_PATH="$MUTTER_TYPELIB" gjs -m tests/test_avoidance.mjs
GI_TYPELIB_PATH="$MUTTER_TYPELIB" gjs -m tests/test_keyboard_policy.mjs

# Rollback / uninstall
bash rollback.sh
```

See [`LICENSE`](LICENSE) and [`../THIRD_PARTY_LICENSES.md`](../THIRD_PARTY_LICENSES.md) for GPL-3.0 licensing details.
