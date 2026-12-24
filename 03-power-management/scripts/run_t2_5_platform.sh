#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "请使用 sudo 运行: sudo $0"
  exit 1
fi

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LOG_DIR="$REPO_DIR/logs/tests"
mkdir -p "$LOG_DIR"

ORIG_TEST="$(cat /sys/power/pm_test | sed -n 's/.*\[\([^]]*\)\].*/\1/p')"
ORIG_DBG="$(cat /sys/power/pm_debug_messages)"
ORIG_TIMES="$(cat /sys/power/pm_print_times)"

cleanup() {
  echo "${ORIG_TEST:-none}" > /sys/power/pm_test 2>/dev/null || true
  echo "${ORIG_DBG:-0}" > /sys/power/pm_debug_messages 2>/dev/null || true
  echo "${ORIG_TIMES:-0}" > /sys/power/pm_print_times 2>/dev/null || true
}
trap cleanup EXIT

OUT="$(python3 "$REPO_DIR/scripts/power_test_harness.py" pre t2_5_pm_test_platform)"
TID="$(echo "$OUT" | cut -d: -f2)"
echo "T2_5_ID=$TID"

echo 1 > /sys/power/pm_debug_messages
echo 1 > /sys/power/pm_print_times
echo platform > /sys/power/pm_test

sync
journalctl --sync 2>/dev/null || true

systemctl suspend
sleep 3

dmesg -T > "$LOG_DIR/t2_5_${TID}_dmesg_full.log"
dmesg -T | grep -iE "PM:|suspend|resume|noirq|late|early|gmu|pogo|dwc3|ath12k|error|fail|timeout" > "$LOG_DIR/t2_5_${TID}_dmesg_filtered.log" || true

python3 "$REPO_DIR/scripts/power_test_harness.py" post "$TID"
echo "T2.5 完成！完整日志: $LOG_DIR/t2_5_${TID}_dmesg_full.log"
