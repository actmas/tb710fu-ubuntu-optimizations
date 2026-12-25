#!/usr/bin/env bash
# TB710FU Wave 16 (Rev 2): Replace implicit mq(0:)+pfifo_fast on multi-queue TUN/net interfaces with explicit handle 1: mq + sch_fq on ALL TX queues
set -euo pipefail

IFACE="${1:-wlp1s0}"
[[ -d "/sys/class/net/${IFACE}" ]] || exit 0

modprobe sch_fq 2>/dev/null || true
tc qdisc show dev "$IFACE" >/dev/null 2>&1 || exit 0

TX_CNT="$(ls -1d "/sys/class/net/${IFACE}/queues"/tx-* 2>/dev/null | wc -l || echo 0)"
if [[ "$TX_CNT" -gt 1 ]]; then
    # Explicit mq handle 1: allows attaching sch_fq to every TX queue 1:1..1:N (no pfifo_fast fallback!)
    if tc qdisc replace dev "$IFACE" root handle 1: mq 2>/dev/null; then
        for ((i=1; i<=TX_CNT; i++)); do
            tc qdisc replace dev "$IFACE" parent "1:${i}" fq 2>/dev/null || true
        done
        exit 0
    fi
fi
tc qdisc replace dev "$IFACE" root fq 2>/dev/null || true
exit 0
