#!/usr/bin/env bash
# Optional: Standalone nftables SSH inbound guard for TB710FU
# Note: UFW conflicts with the custom TB710FU kernel (missing xt_comment); pure nftables works cleanly.
#
# Usage:
#   sudo bash setup-ssh-firewall.sh                     # allow lo, usb0, and optional Tailscale/WireGuard
#   sudo TRUSTED_LAN_CIDR="192.168.1.0/24" bash setup-ssh-firewall.sh
#   sudo bash setup-ssh-firewall.sh --rollback
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Please run with sudo: sudo bash $0 [--rollback]" >&2
  exit 1
fi

if [[ "${1:-}" == "--rollback" ]]; then
  systemctl disable --now tb-ssh-firewall.service 2>/dev/null || true
  rm -f /etc/systemd/system/tb-ssh-firewall.service /etc/nftables.d/ssh-guard.nft
  nft delete table inet ssh_guard 2>/dev/null || true
  systemctl daemon-reload
  echo "Removed tb-ssh-firewall.service and table inet ssh_guard."
  exit 0
fi

TRUSTED_LAN_CIDR="${TRUSTED_LAN_CIDR:-}"
TRUSTED_IFACES="${TRUSTED_IFACES:-lo usb0 tailscale0}"

IFACE_SET=""
for iface in $TRUSTED_IFACES; do
  IFACE_SET+="${IFACE_SET:+, }\"${iface}\""
done

LAN_RULE=""
if [[ -n "$TRUSTED_LAN_CIDR" ]]; then
  LAN_RULE="        tcp dport 22 ip saddr ${TRUSTED_LAN_CIDR} counter accept"
fi

install -d -m 0755 /etc/nftables.d
cat <<EOF > /etc/nftables.d/ssh-guard.nft
#!/usr/sbin/nft -f
# Dedicated nftables table restricting inbound SSH (TCP 22) to trusted interfaces/subnets.
table inet ssh_guard
delete table inet ssh_guard

table inet ssh_guard {
    chain input {
        type filter hook input priority filter; policy accept;
        tcp dport 22 iifname { ${IFACE_SET} } counter accept
${LAN_RULE}
        tcp dport 22 counter drop
    }
}
EOF
chmod 0644 /etc/nftables.d/ssh-guard.nft

cat <<'EOF' > /etc/systemd/system/tb-ssh-firewall.service
[Unit]
Description=Restrict SSH port 22 to trusted interfaces and optional LAN subnet
DefaultDependencies=no
After=network-pre.target
Before=network.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f /etc/nftables.d/ssh-guard.nft
ExecReload=/usr/sbin/nft -f /etc/nftables.d/ssh-guard.nft
ExecStop=/usr/sbin/nft delete table inet ssh_guard

[Install]
WantedBy=multi-user.target
EOF
chmod 0644 /etc/systemd/system/tb-ssh-firewall.service

systemctl daemon-reload
systemctl enable --now tb-ssh-firewall.service
nft list table inet ssh_guard
echo "Done! Rollback: sudo bash $0 --rollback"
