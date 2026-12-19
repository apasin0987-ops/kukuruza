#!/usr/bin/env bash
set -euo pipefail

IFACE="${IFACE:-${IFACE_NAME:-warp}}"
ROUTE_PROTO="${ROUTE_PROTO:-42}"
DOMAINS_FILE="${DOMAINS_FILE:-/config/domains.txt}"
EXCLUDE_FILE="${EXCLUDE_FILE:-/config/exclude-domains.txt}"

if [ -z "${WARP_IP:-}" ]; then
  WARP_IP=$(ip -4 addr show dev "$IFACE" 2>/dev/null | awk '/inet /{print $2; exit}' | cut -d'/' -f1 || true)
fi

if [ -z "${MAIN_IFACE:-}" ]; then
  MAIN_IFACE=$(ip -4 route show default | awk '{for(i=1;i<=NF;i++) if($i=="dev") {print $(i+1); exit}}')
fi
if [ -z "${MAIN_IP:-}" ] && [ -n "${MAIN_IFACE:-}" ]; then
  MAIN_IP=$(ip -4 addr show dev "$MAIN_IFACE" 2>/dev/null | awk '/inet /{print $2; exit}' | cut -d'/' -f1 || true)
fi

# Detect active WireGuard peer endpoint IP so we NEVER route it into the tunnel
ENDPOINT_IP=$(wg show "$IFACE" endpoints 2>/dev/null | awk '{print $2}' | cut -d':' -f1 | head -n1 || true)

ip link show "$IFACE" >/dev/null 2>&1 || exit 0
[ -n "${WARP_IP:-}" ] || exit 0

RESOLVERS=("1.1.1.1" "1.0.0.1" "8.8.8.8" "8.8.4.4" "9.9.9.9")

read_domains() {
  local file="$1"
  [ -f "$file" ] || return 0
  sed 's/\r$//; s/#.*$//; s/^[[:space:]]*//; s/[[:space:]]*$//' "$file" | grep -v '^$' || true
}

# 1. Resolve excluded domains (YouTube, Google Search, etc.)
EXCLUDED_IPS=$(
  while read -r d; do
    for r in "${RESOLVERS[@]}"; do
      dig +short +time=2 +tries=1 A "$d" "@$r" 2>/dev/null || true
    done
  done < <(read_domains "$EXCLUDE_FILE") \
  | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | sort -u
)

# 2. Resolve ONLY domains listed in domains.txt across multiple resolvers into memory FIRST (zero-downtime update)
NEW_IPS=$(
  while read -r d; do
    for r in "${RESOLVERS[@]}"; do
      dig +short +time=2 +tries=1 A "$d" "@$r" 2>/dev/null || true
    done
  done < <(read_domains "$DOMAINS_FILE") \
  | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | sort -u
)

# 3. Apply /32 routes atomically
COUNT=0
ip -4 route flush proto "$ROUTE_PROTO" 2>/dev/null || true
while read -r ip; do
  [ -z "$ip" ] && continue
  # Skip private/loopback ranges
  [[ "$ip" =~ ^(127\.|10\.|172\.(1[6-9]|2[0-9]|3[0-1])\.|192\.168\.) ]] && continue
  # Skip host VPS IP and VPN endpoint IP
  [ -n "${MAIN_IP:-}" ] && [ "$ip" = "$MAIN_IP" ] && continue
  [ -n "${ENDPOINT_IP:-}" ] && [ "$ip" = "$ENDPOINT_IP" ] && continue
  # Skip excluded domains' IPs
  if [ -n "$EXCLUDED_IPS" ] && echo "$EXCLUDED_IPS" | grep -qx "$ip"; then
    continue
  fi
  ip -4 route replace "${ip}/32" dev "$IFACE" src "$WARP_IP" proto "$ROUTE_PROTO"
  COUNT=$((COUNT + 1))
done <<< "$NEW_IPS"

echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] Updated ${COUNT} /32 AI routes via ${IFACE} (proto ${ROUTE_PROTO})."
