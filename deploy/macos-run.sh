#!/usr/bin/env bash
# Launcher used by the macOS LaunchAgent (see deploy/install-macos.sh).
# launchd has no EnvironmentFile, so this reads the secrets here instead of
# putting the Hugging Face token into the plist.
set -euo pipefail
APP_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PORT="${PORT:-8010}"
cd "$APP_DIR"
if [ -f "$APP_DIR/data/secrets.env" ]; then
  set -a; . "$APP_DIR/data/secrets.env"; set +a
fi
umask 077
exec "$APP_DIR/.venv/bin/uvicorn" qumol.app:app --host 127.0.0.1 --port "$PORT" \
  --proxy-headers --forwarded-allow-ips 127.0.0.1 --no-server-header
