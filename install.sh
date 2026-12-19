#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"

if ! command -v docker >/dev/null 2>&1; then
  echo "ERROR: Docker is not installed. Install Docker (or AmneziaVPN) first."
  exit 1
fi

if docker compose version >/dev/null 2>&1; then
  COMPOSE="docker compose"
elif command -v docker-compose >/dev/null 2>&1; then
  COMPOSE="docker-compose"
else
  echo "ERROR: docker compose plugin not found. Install it with: apt-get install -y docker-compose-plugin"
  exit 1
fi

# Allow passing a config file path as argument: ./install.sh /path/to/wg.conf
if [ "${1:-}" != "" ] && [ -f "$1" ]; then
  cp "$1" ./proton.conf
  chmod 600 ./proton.conf
  echo "Copied $1 -> ./proton.conf"
fi

if [ ! -f ./proton.conf ]; then
  echo "=== proton.conf not found ==="
  echo "Option 1 (recommended): upload your .conf file via scp to $(pwd)/proton.conf and re-run ./install.sh"
  echo "Option 2: pass file path as argument: ./install.sh /path/to/wg-file.conf"
  echo "Option 3: paste your ProtonVPN WireGuard config below, then press Enter and Ctrl+D:"
  echo ""
  cat > ./proton.conf
  chmod 600 ./proton.conf
  clear 2>/dev/null || true
fi

if ! grep -q "PrivateKey" ./proton.conf || grep -q "PASTE_YOUR_PRIVATE_KEY_HERE" ./proton.conf; then
  echo "ERROR: ./proton.conf does not contain a valid PrivateKey."
  exit 1
fi

echo "Building and starting ai-proton-router container..."
$COMPOSE up -d --build

echo "Waiting 5 seconds for WireGuard handshake and route sync..."
sleep 5

docker exec ai-proton-router /app/scripts/check.sh
