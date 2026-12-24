# 06 — Lenovo Pogo Magnetic Keyboard Fixes & Media Hotkeys

Fixes and quality-of-life improvements for the official **Lenovo Keyboard Pack For Yoga Tab** (Pogo UART / `lenovo,lenovo_keyboard`, `17ef:61ba`).

| Script | What It Fixes / Adds |
| :--- | :--- |
| `fix-pogo-suspend.sh` | Installs `/etc/udev/rules.d/90-tb710fu-pogo-no-wakeup.rules` to permanently disable `pogo-keyboard/power/wakeup`, preventing GPIO137 from aborting `s2idle` with `-EBUSY (-16)`. |
| `setup-pogo-fn-remap.sh` | Installs `tb-pogo-fn-remap.service` (`evdev` + `UInput` bridge) mapping top-row `F1–F9` to media/brightness/display hotkeys when no modifier (`Ctrl`/`Alt`/`Super`) is held (modifier combos like `Alt+F4` still send real `F1–F9`). |
| `setup-pogo-display-power.sh` | Installs `/usr/local/sbin/tb-pogo-power.sh` (`flock`-serialized driver `unbind`/`bind` freeing IRQ 164) and minimal sudoers rule; integrates automatically with `03-power-management`. |
| `fix-pogo-attach-and-wifi.sh` | Legacy/standalone fix adding 6 s Hall-sensor (GPIO 66) attach debounce to `tb-hall-cover.py` and WCN7850 `wlp1s0` post-resume Wi-Fi self-healing. *(Note: if you install `03-power-management` Power V2.4, `tb-powerd` already includes the 6 s Pogo attach debounce and supersedes `tb-hall-cover.service`.)* |

## Usage

```bash
sudo bash fix-pogo-suspend.sh
sudo bash setup-pogo-fn-remap.sh
sudo bash setup-pogo-display-power.sh
```
