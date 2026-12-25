# 06 — Lenovo Pogo Magnetic Keyboard Fixes & Zero-Polling Daemons

Fixes and zero-polling upgrades for the official **Lenovo Keyboard Pack For Yoga Tab** (`lenovo,lenovo_keyboard`, `17ef:61ba`).

| File / Script | What It Fixes / Adds |
| :--- | :--- |
| `fix-pogo-suspend.sh` | Installs `/etc/udev/rules.d/90-tb710fu-pogo-no-wakeup.rules` disabling `pogo-keyboard/power/wakeup` so GPIO137 never aborts `s2idle` with `-EBUSY (-16)`. |
| `setup-pogo-fn-remap.sh` + `tb-pogo-fn-remap.py` | **Stage 7 zero-polling** `AF_NETLINK KOBJECT_UEVENT` + `evdev`/`UInput` bridge remapping top-row `F1–F9` to media/brightness/display hotkeys (modifier combos like `Alt+F4` send real `F1–F9`; 0 idle wakeups when keyboard is detached). |
| `tb-hall-cover.py` | **Stage 13 zero-polling** `select(gpiod + Netlink)` cover Hall sensor daemon with 6 s Pogo attach debounce and **Wave 2 external DP-1 clamshell red-line guard**. |
| `setup-pogo-display-power.sh` | Installs `/usr/local/sbin/tb-pogo-power.sh` (`flock`-serialized driver `unbind`/`bind` freeing IRQ 164) integrated with `03-power-management`. |
| `fix-pogo-attach-and-wifi.sh` | Standalone Hall-sensor debounce + WCN7850 post-resume Wi-Fi self-heal script for systems not running Power V2.5. |

```bash
sudo bash fix-pogo-suspend.sh
sudo bash setup-pogo-fn-remap.sh
sudo bash setup-pogo-display-power.sh
```
