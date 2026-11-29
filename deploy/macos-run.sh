#!/usr/bin/env bash
# Launcher used by the macOS LaunchAgent/LaunchDaemon (see deploy/install-macos.sh).
# The server runs offline (HF_HUB_OFFLINE=1, set in the plist) and gets no secrets:
# the installer downloads the models beforehand.
set -euo pipefail
APP_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PORT="${PORT:-8010}"
cd "$APP_DIR"
umask 077
exec "$APP_DIR/.venv/bin/uvicorn" qumol.app:app --host 127.0.0.1 --port "$PORT" \
  --proxy-headers --forwarded-allow-ips 127.0.0.1 --no-server-header
