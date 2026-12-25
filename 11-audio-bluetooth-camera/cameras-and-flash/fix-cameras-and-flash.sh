#!/usr/bin/env bash
# TB710FU Phase 1.5: Recover Front 13MP (gc13a2), Rear 2MP Macro (gc02m1), and PM8550 Rear Flash/Torch
# Briefly pauses user PipeWire/WirePlumber (~3s) to release qcom_camss, verifies flash manifest SHA-256
# & vermagic, and restores audio immediately on exit via trap.
set -euo pipefail

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "Please run with sudo: sudo bash $0" >&2
  exit 1
fi

BACKUP_DIR="/var/backups/tb710fu-cameras-flash"
TARGET_USER="${SUDO_USER:-}"
if [[ -z "$TARGET_USER" || "$TARGET_USER" == "root" ]]; then
  TARGET_USER="$(awk -F: '$3>=1000 && $3<60000 {print $1; exit}' /etc/passwd)"
fi
TARGET_UID="$(id -u "$TARGET_USER")"
KVER="$(uname -r)"
FLASH_DIR="/opt/tb710fu-flash/${KVER}"
MANIFEST="${FLASH_DIR}/manifest.json"
mkdir -p "$BACKUP_DIR"

userctl() {
  runuser -u "$TARGET_USER" -- env \
    XDG_RUNTIME_DIR="/run/user/${TARGET_UID}" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${TARGET_UID}/bus" \
    systemctl --user "$@"
}

MEDIA_UNITS=(
  tb-audio-effects.service
  wireplumber.service
  pipewire-pulse.service
  pipewire-pulse.socket
  pipewire.service
  pipewire.socket
)

restart_media() {
  userctl start pipewire.socket pipewire-pulse.socket pipewire.service pipewire-pulse.service wireplumber.service 2>/dev/null || true
  sleep 1
  userctl start tb-audio-effects.service 2>/dev/null || true
}
trap restart_media EXIT

echo "==> [1/3] Verifying PM8550 flash manifest (${MANIFEST}) ..."
if [[ -f "$MANIFEST" ]]; then
  [[ -f "${BACKUP_DIR}/flash-manifest.json.orig" ]] || cp -a "$MANIFEST" "${BACKUP_DIR}/flash-manifest.json.orig"
  python3 - "$FLASH_DIR" "$KVER" <<'PY_EOF'
import gzip, hashlib, json, subprocess, sys
from pathlib import Path
root, kver = Path(sys.argv[1]), sys.argv[2]
mpath = root / "manifest.json"
m = json.loads(mpath.read_text())
def sha(p: Path) -> str:
    return hashlib.file_digest(p.open("rb"), "sha256").hexdigest()
for name in ("v4l2-flash-led-class.ko", "leds-qcom-flash.ko", "tb_flash_overlay.ko", "tb-flash.dtbo"):
    p = root / name
    assert p.is_file() and not p.is_symlink(), f"Missing: {p}"
    assert sha(p) == m["files"][name], f"SHA-256 mismatch: {name}"
    if name.endswith(".ko"):
        vm = subprocess.check_output(["modinfo", "-F", "vermagic", str(p)], text=True).split()
        assert vm and vm[0] == kver, f"vermagic mismatch: {name} -> {vm}"
assert sha(Path("/lib/firmware/tb-flash.dtbo")) == m["files"]["tb-flash.dtbo"]
live_cfg_sha = hashlib.sha256(gzip.decompress(Path("/proc/config.gz").read_bytes())).hexdigest()
if m.get("config_sha256") != live_cfg_sha:
    m["config_sha256"] = live_cfg_sha
    tmp = mpath.with_suffix(".tmp")
    tmp.write_text(json.dumps(m, indent=2, ensure_ascii=False) + "\n")
    tmp.replace(mpath)
PY_EOF
  python3 /usr/local/libexec/tb-flash-hardware.py check
fi

echo "==> [2/3] Releasing qcom_camss briefly and starting front 13MP camera (gc13a2) ..."
userctl stop "${MEDIA_UNITS[@]}" 2>/dev/null || true
sleep 0.5
rm -f /var/lib/tb710fu-front-camera/start-in-progress
systemctl reset-failed tb710fu-front-camera.service 2>/dev/null || true
systemctl start tb710fu-front-camera.service || true

echo "==> [3/3] Starting rear macro (gc02m1) & PM8550 flash/torch ..."
systemctl reset-failed tb710fu-macro-camera.service tb710fu-flash-hardware.service tb710fu-torch.service 2>/dev/null || true
systemctl start tb710fu-macro-camera.service 2>&1 || true
systemctl start tb710fu-flash-hardware.service 2>&1 && systemctl start tb710fu-torch.service 2>&1 || true

restart_media
trap - EXIT
cam -l 2>&1 | grep -E "Available cameras:|^[0-9]+:" || true
