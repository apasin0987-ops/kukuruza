#!/usr/bin/env bash
set -euo pipefail

IFACE="${IFACE_NAME:-warp}"
AMN_BRIDGE="${AMNEZIA_BRIDGE:-amn0}"
TABLE_ID="${TABLE_ID:-51820}"
RULE_PRIO="${RULE_PRIO:-100}"
FWMARK_PRIO="${FWMARK_PRIO:-90}"
FWMARK="${FWMARK:-0x51820}"
IPSET_NAME="${IPSET_NAME:-warp_ips}"
DNS_PORT="${DNS_PORT:-5353}"
MTU="${MTU:-1320}"
TCP_MSS="${TCP_MSS:-1240}"
REFRESH_INTERVAL="${REFRESH_INTERVAL:-900}"
CONF_FILE="${PROTON_CONF:-/config/proton.conf}"
DOMAINS_FILE="${DOMAINS_FILE:-/config/domains.txt}"

log() {
  echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] $*"
}

if [ ! -f "$CONF_FILE" ]; then
  log "ERROR: Config file $CONF_FILE not found!"
  exit 1
fi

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

if [ -z "$PRIV_KEY" ] || [ -z "$PUB_KEY" ] || [ -z "$ENDPOINT" ] || [ -z "$WARP_IP" ]; then
  log "ERROR: Invalid $CONF_FILE — missing PrivateKey, PublicKey, Endpoint, or IPv4 Address."
  exit 1
fi

MAIN_IFACE=$(ip -4 route show default | awk '{for(i=1;i<=NF;i++) if($i=="dev") {print $(i+1); exit}}')
MAIN_IP=$(ip -4 addr show dev "$MAIN_IFACE" 2>/dev/null | awk '/inet /{print $2; exit}' | cut -d'/' -f1 || true)
AMN_IP=$(ip -4 addr show dev "$AMN_BRIDGE" 2>/dev/null | awk '/inet /{print $2; exit}' | cut -d'/' -f1 || true)

export IFACE WARP_IP IPSET_NAME MAIN_IFACE MAIN_IP

DNSMASQ_PID=""

cleanup() {
  log "Shutting down $IFACE, dnsmasq, and cleaning up rules..."
  [ -n "${DNSMASQ_PID:-}" ] && kill "$DNSMASQ_PID" 2>/dev/null || true
  pkill -f "/tmp/dnsmasq-warp.conf" 2>/dev/null || true

  # Remove old proto 42 routes if any remained
  ip -4 route flush proto 42 2>/dev/null || true

  # Remove policy routing rules
  ip -4 rule del fwmark "$FWMARK" lookup "$TABLE_ID" prio "$FWMARK_PRIO" 2>/dev/null || true
  ip -4 rule del from "${WARP_IP}/32" lookup "$TABLE_ID" prio "$RULE_PRIO" 2>/dev/null || true

  # Remove iptables rules
  iptables -t mangle -D PREROUTING -i "$AMN_BRIDGE" -m set --match-set "$IPSET_NAME" dst -j MARK --set-mark "$FWMARK" 2>/dev/null || true
  iptables -t nat -D PREROUTING -i "$AMN_BRIDGE" -p udp --dport 53 -j REDIRECT --to-ports "$DNS_PORT" 2>/dev/null || true
  iptables -t nat -D PREROUTING -i "$AMN_BRIDGE" -p tcp --dport 53 -j REDIRECT --to-ports "$DNS_PORT" 2>/dev/null || true
  iptables -D INPUT -i "$AMN_BRIDGE" -p udp --dport "$DNS_PORT" -j ACCEPT 2>/dev/null || true
  iptables -D INPUT -i "$AMN_BRIDGE" -p tcp --dport "$DNS_PORT" -j ACCEPT 2>/dev/null || true

  iptables -D DOCKER-USER -i "$AMN_BRIDGE" -o "$IFACE" -p udp --dport 443 -j REJECT --reject-with icmp-port-unreachable 2>/dev/null || true
  iptables -D DOCKER-USER -i "$AMN_BRIDGE" -o "$IFACE" -j ACCEPT 2>/dev/null || true
  iptables -D DOCKER-USER -i "$IFACE" -o "$AMN_BRIDGE" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true

  iptables -t mangle -D FORWARD -o "$IFACE" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$TCP_MSS" 2>/dev/null || true
  iptables -t mangle -D FORWARD -i "$IFACE" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$TCP_MSS" 2>/dev/null || true
  iptables -t mangle -D FORWARD -i "$AMN_BRIDGE" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$TCP_MSS" 2>/dev/null || true
  iptables -t mangle -D FORWARD -o "$AMN_BRIDGE" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$TCP_MSS" 2>/dev/null || true

  ipset destroy "$IPSET_NAME" 2>/dev/null || true
  ip link del dev "$IFACE" 2>/dev/null || true
  log "Cleanup complete."
}

trap 'cleanup; exit 0' SIGTERM SIGINT

cleanup >/dev/null 2>&1 || true

log "Starting WireGuard '$IFACE' (IP: $WARP_IP, Endpoint: $ENDPOINT, Table: $TABLE_ID)..."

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

# Isolated routing table (main default route & SSH untouched!)
ip -4 route replace default dev "$IFACE" table "$TABLE_ID"
ip -4 rule add from "${WARP_IP}/32" lookup "$TABLE_ID" prio "$RULE_PRIO"
ip -4 rule add fwmark "$FWMARK" lookup "$TABLE_ID" prio "$FWMARK_PRIO"

# Create dynamic ipset with 1-hour entry timeout
ipset create "$IPSET_NAME" hash:ip family inet timeout 3600 -exist

# Configure forwarding, fwmark routing, TCPMSS, and transparent DNS redirect on AmneziaWG bridge
if [ -n "$AMN_IP" ]; then
  iptables -I DOCKER-USER 1 -i "$AMN_BRIDGE" -o "$IFACE" -j ACCEPT
  iptables -I DOCKER-USER 1 -i "$AMN_BRIDGE" -o "$IFACE" -p udp --dport 443 -j REJECT --reject-with icmp-port-unreachable
  iptables -I DOCKER-USER 1 -i "$IFACE" -o "$AMN_BRIDGE" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT

  iptables -t mangle -A PREROUTING -i "$AMN_BRIDGE" -m set --match-set "$IPSET_NAME" dst -j MARK --set-mark "$FWMARK"
  iptables -t mangle -A FORWARD -i "$AMN_BRIDGE" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$TCP_MSS"
  iptables -t mangle -A FORWARD -o "$AMN_BRIDGE" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$TCP_MSS"

  # Build dnsmasq config for real-time wildcard domain -> ipset capture
  DNSMASQ_CONF="/tmp/dnsmasq-warp.conf"
  {
    echo "listen-address=${AMN_IP}"
    echo "port=${DNS_PORT}"
    echo "bind-interfaces"
    echo "no-resolv"
    echo "no-hosts"
    echo "cache-size=4000"
    echo "filter-AAAA"
    echo "server=1.1.1.1"
    echo "server=8.8.8.8"
    if [ -f "$DOMAINS_FILE" ]; then
      sed 's/\r$//; s/#.*$//; s/^[[:space:]]*//; s/[[:space:]]*$//' "$DOMAINS_FILE" \
        | grep -v '^$' \
        | while read -r d; do
            echo "ipset=/${d}/${IPSET_NAME}"
          done
    fi
  } > "$DNSMASQ_CONF"

  dnsmasq --conf-file="$DNSMASQ_CONF" --keep-in-foreground --log-facility=- &
  DNSMASQ_PID=$!

  iptables -I INPUT 1 -i "$AMN_BRIDGE" -p udp --dport "$DNS_PORT" -j ACCEPT
  iptables -I INPUT 1 -i "$AMN_BRIDGE" -p tcp --dport "$DNS_PORT" -j ACCEPT
  iptables -t nat -I PREROUTING 1 -i "$AMN_BRIDGE" -p udp --dport 53 -j REDIRECT --to-ports "$DNS_PORT"
  iptables -t nat -I PREROUTING 1 -i "$AMN_BRIDGE" -p tcp --dport 53 -j REDIRECT --to-ports "$DNS_PORT"

  log "Live dnsmasq + ipset ($IPSET_NAME) active on ${AMN_IP}:${DNS_PORT} (transparent DNS redirect from ${AMN_BRIDGE}:53)."
else
  log "WARNING: Bridge '$AMN_BRIDGE' not found. Only WireGuard interface '$IFACE' is up."
fi

iptables -t mangle -A FORWARD -o "$IFACE" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$TCP_MSS"
iptables -t mangle -A FORWARD -i "$IFACE" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$TCP_MSS"

if [ -n "$MAIN_IFACE" ]; then
  tc qdisc replace dev "$MAIN_IFACE" root fq_codel 2>/dev/null || true
fi

# Pre-seed ipset (fallback for clients that might use DoH)
/app/scripts/update-routes.sh || true

log "Ready! Pre-seeding ipset every ${REFRESH_INTERVAL}s (real-time DNS capture is always active)."

while true; do
  sleep "$REFRESH_INTERVAL" &
  wait $! || break
  if [ -n "$DNSMASQ_PID" ] && ! kill -0 "$DNSMASQ_PID" 2>/dev/null; then
    log "WARNING: dnsmasq exited unexpectedly, restarting..."
    dnsmasq --conf-file="/tmp/dnsmasq-warp.conf" --keep-in-foreground --log-facility=- &
    DNSMASQ_PID=$!
  fi
  /app/scripts/update-routes.sh || true
done
