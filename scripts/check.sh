#!/usr/bin/env bash
set -euo pipefail

IFACE="${IFACE_NAME:-warp}"
IPSET_NAME="${IPSET_NAME:-warp_ips}"

echo "=== WireGuard ($IFACE) ==="
wg show "$IFACE" || echo "Interface $IFACE is down"

echo ""
echo "=== Native VPS IP (direct) ==="
curl -4 -s --max-time 8 https://ipinfo.io/ip || echo "failed"
echo ""

echo "=== Tunnel IP ($IFACE) ==="
curl -4 -s --max-time 8 --interface "$IFACE" https://ipinfo.io/json || echo "failed"
echo ""

echo "=== Google internal countryCode via $IFACE ==="
curl -4 -sL --max-time 10 --interface "$IFACE" https://www.youtube.com/ \
  | grep -oE '"countryCode":"[A-Z]{2}"' | head -n 2 || echo "not found"

echo ""
echo "=== ipset ($IPSET_NAME) entries: $(ipset list "$IPSET_NAME" 2>/dev/null | grep -c '^[0-9]' || echo 0) ==="
echo "=== fwmark rule & mangle PREROUTING ==="
ip -4 rule show | grep -E '51820|fwmark' || true
iptables -t mangle -vnL PREROUTING | grep "$IPSET_NAME" || true
iptables -t nat -vnL PREROUTING | grep 5353 || true
