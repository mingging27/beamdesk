#!/bin/zsh
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
PORT="${1:-47921}"

echo "Building BeamRelay (Release)..."
cd "$ROOT_DIR"
swift build -c release --product BeamRelay
echo "Starting BeamRelay on TCP/UDP port $PORT..."
exec "$ROOT_DIR/.build/release/BeamRelay" --port "$PORT"
