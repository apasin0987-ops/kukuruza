#!/usr/bin/env bash
set -euo pipefail

IFACE="${IFACE_NAME:-warp}"
ROUTE_PROTO="${ROUTE_PROTO:-42}"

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
echo "=== Active /32 routes (proto $ROUTE_PROTO): $(ip -4 route show proto "$ROUTE_PROTO" | wc -l) ==="
for d in gemini.google.com chatgpt.com claude.ai youtube.com www.google.com; do
  ip=$(dig +short +time=2 A "$d" @1.1.1.1 | grep -E '^[0-9]+\.' | head -n1 || true)
  [ -n "$ip" ] && echo "  $d ($ip) -> $(ip -4 route get "$ip" 2>/dev/null | head -n1)"
done
