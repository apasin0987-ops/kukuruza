#!/usr/bin/env bash
set -euo pipefail

IFACE="${IFACE_NAME:-warp}"
AMN_BRIDGE="${AMNEZIA_BRIDGE:-amn0}"
TABLE_ID="${TABLE_ID:-51820}"
RULE_PRIO="${RULE_PRIO:-100}"
ROUTE_PROTO="${ROUTE_PROTO:-42}"
MTU="${MTU:-1320}"
TCP_MSS="${TCP_MSS:-1240}"
REFRESH_INTERVAL="${REFRESH_INTERVAL:-900}"
CONF_FILE="${PROTON_CONF:-/config/proton.conf}"

log() {
  echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] $*"
}

if [ ! -f "$CONF_FILE" ]; then
  log "ERROR: Config file $CONF_FILE not found!"
  log "Place your ProtonVPN WireGuard config in ./proton.conf and restart the container."
  exit 1
fi

# Extract required fields (IPv4 only, strip CR/spaces)
parse_field() {
  local key="$1"
  awk -F'=' -v k="$key" '
    $0 ~ "^[[:space:]]*"k"[[:space:]]*=" {
      sub(/^[^=]*=/, "");
      gsub(/\r/, "");
      gsub(/^[[:space:]]+|[[:space:]]+$/, "");
      print;
      exit;
    }
  ' "$CONF_FILE"
}

PRIV_KEY=$(parse_field "PrivateKey")
PUB_KEY=$(parse_field "PublicKey")
PSK=$(parse_field "PresharedKey" || true)
ENDPOINT=$(parse_field "Endpoint")
RAW_ADDR=$(parse_field "Address")
WARP_CIDR=$(echo "$RAW_ADDR" | cut -d',' -f1 | tr -d ' ')
WARP_IP="${WARP_CIDR%%/*}"
ENDPOINT_HOST="${ENDPOINT%:*}"

if [ -z "$PRIV_KEY" ] || [ -z "$PUB_KEY" ] || [ -z "$ENDPOINT" ] || [ -z "$WARP_IP" ]; then
  log "ERROR: Invalid $CONF_FILE — missing PrivateKey, PublicKey, Endpoint, or IPv4 Address."
  exit 1
fi

# Auto-detect host default uplink interface & IP
MAIN_IFACE=$(ip -4 route show default | awk '{for(i=1;i<=NF;i++) if($i=="dev") {print $(i+1); exit}}')
MAIN_IP=$(ip -4 addr show dev "$MAIN_IFACE" 2>/dev/null | awk '/inet /{print $2; exit}' | cut -d'/' -f1 || true)

# Export for update-routes.sh and check.sh
export IFACE WARP_IP ROUTE_PROTO ENDPOINT_HOST MAIN_IFACE MAIN_IP

cleanup() {
  log "Shutting down $IFACE and cleaning up routes/rules..."
  ip -4 route flush proto "$ROUTE_PROTO" 2>/dev/null || true
  ip -4 rule del from "${WARP_IP}/32" lookup "$TABLE_ID" prio "$RULE_PRIO" 2>/dev/null || true
  iptables -D DOCKER-USER -i "$AMN_BRIDGE" -o "$IFACE" -p udp --dport 443 -j REJECT --reject-with icmp-port-unreachable 2>/dev/null || true
  iptables -D DOCKER-USER -i "$AMN_BRIDGE" -o "$IFACE" -j ACCEPT 2>/dev/null || true
  iptables -D DOCKER-USER -i "$IFACE" -o "$AMN_BRIDGE" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
  iptables -t mangle -D FORWARD -o "$IFACE" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$TCP_MSS" 2>/dev/null || true
  iptables -t mangle -D FORWARD -i "$IFACE" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$TCP_MSS" 2>/dev/null || true
  iptables -t mangle -D FORWARD -i "$AMN_BRIDGE" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$TCP_MSS" 2>/dev/null || true
  iptables -t mangle -D FORWARD -o "$AMN_BRIDGE" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$TCP_MSS" 2>/dev/null || true
  ip link del dev "$IFACE" 2>/dev/null || true
  log "Cleanup complete."
}

trap 'cleanup; exit 0' SIGTERM SIGINT

# Clean up any stale state from previous unclean stop
cleanup >/dev/null 2>&1 || true

log "Starting WireGuard interface '$IFACE' (IP: $WARP_IP, Endpoint: $ENDPOINT, Table: $TABLE_ID)..."

# Build stripped WireGuard config for wg setconf
WG_TMP="/tmp/wg-clean.conf"
{
  echo "[Interface]"
  echo "PrivateKey = ${PRIV_KEY}"
  echo ""
  echo "[Peer]"
  echo "PublicKey = ${PUB_KEY}"
  [ -n "$PSK" ] && echo "PresharedKey = ${PSK}"
  echo "AllowedIPs = 0.0.0.0/0"
  echo "Endpoint = ${ENDPOINT}"
  echo "PersistentKeepalive = 25"
} > "$WG_TMP"
chmod 600 "$WG_TMP"

ip link add dev "$IFACE" type wireguard
wg setconf "$IFACE" "$WG_TMP"
rm -f "$WG_TMP"

ip -4 address add "${WARP_IP}/32" dev "$IFACE"
ip link set mtu "$MTU" up dev "$IFACE"

# Isolated routing table (main default route & SSH remain untouched!)
ip -4 route replace default dev "$IFACE" table "$TABLE_ID"
ip -4 rule add from "${WARP_IP}/32" lookup "$TABLE_ID" prio "$RULE_PRIO"

# Allow AmneziaWG bridge -> tunnel + drop QUIC (UDP/443) over tunnel to prevent MTU stalls
if ip link show "$AMN_BRIDGE" >/dev/null 2>&1; then
  iptables -I DOCKER-USER 1 -i "$AMN_BRIDGE" -o "$IFACE" -j ACCEPT
  iptables -I DOCKER-USER 1 -i "$AMN_BRIDGE" -o "$IFACE" -p udp --dport 443 -j REJECT --reject-with icmp-port-unreachable
  iptables -I DOCKER-USER 1 -i "$IFACE" -o "$AMN_BRIDGE" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
  iptables -t mangle -A FORWARD -i "$AMN_BRIDGE" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$TCP_MSS"
  iptables -t mangle -A FORWARD -o "$AMN_BRIDGE" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$TCP_MSS"
  log "Configured DOCKER-USER and TCPMSS rules for bridge '$AMN_BRIDGE'."
else
  log "WARNING: Bridge '$AMN_BRIDGE' not found. Only host-originated traffic will use '$IFACE'."
fi

iptables -t mangle -A FORWARD -o "$IFACE" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$TCP_MSS"
iptables -t mangle -A FORWARD -i "$IFACE" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$TCP_MSS"

# Anti-bufferbloat on main uplink
if [ -n "$MAIN_IFACE" ]; then
  tc qdisc replace dev "$MAIN_IFACE" root fq_codel 2>/dev/null || true
fi

# Initial route sync
/app/scripts/update-routes.sh

log "Ready! Refreshing AI routes every ${REFRESH_INTERVAL}s."

# Periodic refresh loop (interruptible immediately by SIGTERM)
while true; do
  sleep "$REFRESH_INTERVAL" &
  wait $! || break
  /app/scripts/update-routes.sh || log "WARNING: Route refresh failed, will retry next cycle."
done
