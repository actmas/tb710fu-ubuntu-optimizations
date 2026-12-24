#!/usr/bin/env bash
# TB710FU Safe Snap Redundancy Cleanup & Boot/Timer Hygiene
#   1. Remove disabled old snap revisions & orphan gaming-graphics-core26 (0 active plugs)
#   2. Disable unused motd-news.timer & completed firstboot units
#   3. Reduce man-db.timer frequency from daily to weekly
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Please run with sudo: sudo bash $0" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "=== [1/3] Cleaning disabled old Snap revisions ==="
SNAP_BEFORE="$(du -sh /var/lib/snapd 2>/dev/null | awk '{print $1}' || echo N/A)"
LOOPS_BEFORE="$(lsblk -dn -o NAME | grep -c '^loop' || echo 0)"

if command -v snap >/dev/null 2>&1; then
  snap set system refresh.retain=2 || true

  while read -r snapname rev; do
    [[ -n "${snapname:-}" && -n "${rev:-}" ]] || continue
    echo "Removing disabled snap revision: ${snapname} (rev ${rev})"
    snap remove "$snapname" --revision="$rev"
  done < <(LANG=C snap list --all | awk '/disabled/{print $1, $3}')

  if snap list gaming-graphics-core26 >/dev/null 2>&1; then
    CONN_COUNT="$(LANG=C snap connections gaming-graphics-core26 2>/dev/null | awk 'NR>1 && $2!="-" && $3!="-"{c++} END{print c+0}')"
    if [[ "$CONN_COUNT" -eq 0 ]]; then
      echo "Removing orphaned snap (0 connections): gaming-graphics-core26"
      snap remove --purge gaming-graphics-core26
    else
      echo "SKIP: gaming-graphics-core26 has ${CONN_COUNT} active connection(s)."
    fi
  fi
fi

SNAP_AFTER="$(du -sh /var/lib/snapd 2>/dev/null | awk '{print $1}' || echo N/A)"
LOOPS_AFTER="$(lsblk -dn -o NAME | grep -c '^loop' || echo 0)"
echo "Snap disk usage: ${SNAP_BEFORE} -> ${SNAP_AFTER} | loop mounts: ${LOOPS_BEFORE} -> ${LOOPS_AFTER}"

echo "=== [2/3] Disabling motd-news.timer & completed firstboot units ==="
systemctl disable --now motd-news.timer 2>/dev/null || true
systemctl disable tb-firstboot-ssh-keys.service 2>/dev/null || true
systemctl disable tb-oem-first-owner.service 2>/dev/null || true

echo "=== [3/3] Lowering man-db.timer frequency to weekly ==="
install -d -m 0755 /etc/systemd/system/man-db.timer.d
cat <<'EOF' > /etc/systemd/system/man-db.timer.d/10-weekly.conf
[Timer]
OnCalendar=
OnCalendar=weekly
RandomizedDelaySec=1h
Persistent=true
EOF
systemctl daemon-reload
systemctl restart man-db.timer 2>/dev/null || true

echo "Done! Rollback: sudo bash ${SCRIPT_DIR}/rollback-snap-and-timers.sh"
