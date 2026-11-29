#!/usr/bin/env bash
# Install or update QuMol on a Mac and run it as a LaunchAgent (no sudo needed).
# Safe to re-run: it pulls the latest code, updates dependencies and restarts the service.
#
#   curl -fsSL https://raw.githubusercontent.com/Autonomous-Scientific-Agents/QuMol/main/deploy/install-macos.sh | bash
#   # or, from a clone:  bash deploy/install-macos.sh
#
# Needs the Xcode Command Line Tools (xcode-select --install) and uv (https://docs.astral.sh/uv/).
#
# Options (environment variables), as in install.sh:
#   APP_DIR, PORT, METHOD (toyff | uma), UMA_SETTINGS, REF, PROXY=cloudflare
#   TAILSCALE serve | funnel | off (default: off), TS_PORT (default 8443)
#   CF_TOKEN_FILE  path to a Cloudflare Tunnel token: also installs cloudflared and runs the
#                  tunnel as a second LaunchAgent (implies PROXY=cloudflare)
#   CLOUDFLARED_VERSION  cloudflared release to install (default below)
#
# Differences from the Linux installer:
#   - A LaunchAgent runs only while you are logged in. On a dedicated server, turn on automatic
#     login (System Settings > Users & Groups) and disable sleep (sudo pmset -a sleep 0).
#   - macOS has no systemd-style sandbox: the server runs as your user and can read your home
#     folder. Use a dedicated user account for the server if that matters.
#   - UMA runs on the CPU: fairchem accepts only cpu or cuda, not Apple's mps.
set -euo pipefail
[ "$(uname -s)" = "Darwin" ] || { echo "!! This script is for macOS; use deploy/install.sh on Linux."; exit 1; }

APP_DIR="${APP_DIR:-$HOME/qumol}"
PORT="${PORT:-8010}"
METHOD="${METHOD:-toyff}"
UMA_SETTINGS="${UMA_SETTINGS:-default}"
TAILSCALE="${TAILSCALE:-off}"
TS_PORT="${TS_PORT:-8443}"
CF_TOKEN_FILE="${CF_TOKEN_FILE:-}"
[ -n "$CF_TOKEN_FILE" ] && PROXY=cloudflare
PROXY="${PROXY:-}"
CLOUDFLARED_VERSION="${CLOUDFLARED_VERSION:-2026.10.7}"
REPO="${REPO:-https://github.com/Autonomous-Scientific-Agents/QuMol.git}"
LABEL="xyz.qumol.server"
CF_LABEL="xyz.qumol.cloudflared"
AGENTS="$HOME/Library/LaunchAgents"
export PATH="$HOME/.local/bin:$PATH"

if [ "$PROXY" = "cloudflare" ] && [ "$TAILSCALE" = "funnel" ]; then
  echo "!! PROXY=cloudflare trusts the CF-Connecting-IP header, which public Funnel visitors could forge."; exit 1
fi
xcode-select -p >/dev/null 2>&1 || { echo "!! Install the Command Line Tools first: xcode-select --install"; exit 1; }
command -v uv >/dev/null || { echo "!! Install uv first: https://docs.astral.sh/uv/getting-started/installation/"; exit 1; }

echo "==> QuMol → $APP_DIR (port $PORT, method $METHOD)"
if [ -d "$APP_DIR/.git" ]; then
  echo "==> Updating code"; git -C "$APP_DIR" fetch --tags -q origin
else
  echo "==> Cloning $REPO"; git clone -q "$REPO" "$APP_DIR"
fi
if [ -n "${REF:-}" ]; then
  git -C "$APP_DIR" -c advice.detachedHead=false checkout -q "$REF"
else
  git -C "$APP_DIR" checkout -q main && git -C "$APP_DIR" merge -q --ff-only origin/main
fi
echo "    at $(git -C "$APP_DIR" rev-parse --short HEAD)"

echo "==> Python environment"
PY="$APP_DIR/.venv/bin/python"
[ -x "$PY" ] || uv venv -q --python 3.14 "$APP_DIR/.venv"
uv pip install -q --python "$PY" -r "$APP_DIR/requirements.txt"
if [ "$METHOD" = "uma" ]; then
  echo "==> UMA (fairchem-core; PyPI torch on macOS is already the CPU build)"
  uv pip install -q --python "$PY" ase fairchem-core torchani
  TOKEN="${HF_TOKEN:-}"
  [ -z "$TOKEN" ] && [ -f "$HOME/.cache/huggingface/token" ] && TOKEN="$(cat "$HOME/.cache/huggingface/token")"
  mkdir -p "$APP_DIR/data" && chmod 700 "$APP_DIR/data"
  if [ -n "$TOKEN" ]; then
    (umask 077; printf 'HF_TOKEN=%s\n' "$TOKEN" > "$APP_DIR/data/secrets.env")
  elif [ -f "$APP_DIR/data/secrets.env" ]; then
    echo "    using the Hugging Face token saved earlier"
  else
    echo "!! No Hugging Face token found. Accept the UMA terms, then re-run with HF_TOKEN=hf_..."; exit 1
  fi
fi

echo "==> Front-end libraries (pinned, checksum-verified)"
bash "$APP_DIR/scripts/fetch_vendor.sh"

mkdir -p "$APP_DIR/data/cache" "$APP_DIR/data/home" "$APP_DIR/data/logs" "$AGENTS"
chmod 700 "$APP_DIR/data"
chmod +x "$APP_DIR/deploy/macos-run.sh"

# (Re)load a LaunchAgent in the logged-in user's domain.
reload_agent() {
  local label="$1" plist="$AGENTS/$1.plist"
  launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
  # bootout returns before the old job is gone; bootstrapping too early fails with error 5.
  for _ in $(seq 1 30); do launchctl print "gui/$(id -u)/$label" >/dev/null 2>&1 || break; sleep 0.5; done
  launchctl bootstrap "gui/$(id -u)" "$plist"
  launchctl enable "gui/$(id -u)/$label"
}

echo "==> LaunchAgent $LABEL"
cat > "$AGENTS/$LABEL.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array><string>$APP_DIR/deploy/macos-run.sh</string></array>
  <key>WorkingDirectory</key><string>$APP_DIR</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PORT</key><string>$PORT</string>
    <key>PATH</key><string>/usr/bin:/bin:/usr/sbin:/sbin</string>
    <key>QUMOL_DB</key><string>$APP_DIR/data/qumol.db</string>
    <key>QUMOL_METHOD</key><string>$METHOD</string>
    <key>QUMOL_UMA_SETTINGS</key><string>$UMA_SETTINGS</string>
    <key>QUMOL_CLIENT_IP_HEADER</key><string>$( [ "$PROXY" = "cloudflare" ] && echo cf-connecting-ip )</string>
    <key>HF_HOME</key><string>$APP_DIR/data/cache/huggingface</string>
    <key>XDG_CACHE_HOME</key><string>$APP_DIR/data/cache</string>
    <key>FAIRCHEM_CACHE_DIR</key><string>$APP_DIR/data/cache/fairchem</string>
    <key>HOME</key><string>$APP_DIR/data/home</string>
    <key>NUMBA_CACHE_DIR</key><string>$APP_DIR/data/cache/numba</string>
    <key>MPLCONFIGDIR</key><string>$APP_DIR/data/cache/matplotlib</string>
    <key>WANDB_MODE</key><string>disabled</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ThrottleInterval</key><integer>5</integer>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardOutPath</key><string>$APP_DIR/data/logs/qumol.log</string>
  <key>StandardErrorPath</key><string>$APP_DIR/data/logs/qumol.log</string>
</dict>
</plist>
EOF
reload_agent "$LABEL"

echo "==> Health check"
ok=""
for i in $(seq 1 30); do
  if curl -fsS "http://127.0.0.1:$PORT/api/health" 2>/dev/null; then echo; ok=1; break; fi
  sleep 1
done
if [ -z "$ok" ]; then echo "QuMol did not start. Logs:"; tail -40 "$APP_DIR/data/logs/qumol.log"; exit 1; fi
echo "QuMol is running on 127.0.0.1:$PORT (database: $APP_DIR/data/qumol.db)."

if [ -n "$CF_TOKEN_FILE" ]; then
  echo "==> Cloudflare Tunnel (cloudflared $CLOUDFLARED_VERSION)"
  [ -r "$CF_TOKEN_FILE" ] || { echo "!! Can't read $CF_TOKEN_FILE"; exit 1; }
  chmod 600 "$CF_TOKEN_FILE"
  CF_DIR="$HOME/.local/cloudflared"; CF_BIN="$CF_DIR/cloudflared"
  if ! "$CF_BIN" --version 2>/dev/null | grep -q "$CLOUDFLARED_VERSION"; then
    mkdir -p "$CF_DIR"; TMP="$(mktemp -d)"
    BASE="https://github.com/cloudflare/cloudflared/releases/download/$CLOUDFLARED_VERSION"
    curl -fsSL -o "$TMP/cf.tgz" "$BASE/cloudflared-darwin-arm64.tgz"
    REL="$(curl -fsSL "https://api.github.com/repos/cloudflare/cloudflared/releases/tags/$CLOUDFLARED_VERSION")"
    # GitHub records a SHA-256 digest for each uploaded asset (the .tgz) ...
    WANT_TGZ="$(printf '%s' "$REL" | /usr/bin/python3 -c 'import json,sys
for a in json.load(sys.stdin)["assets"]:
    if a["name"] == "cloudflared-darwin-arm64.tgz": print((a.get("digest") or "").removeprefix("sha256:"))')"
    GOT_TGZ="$(shasum -a 256 "$TMP/cf.tgz" | cut -d' ' -f1)"
    [ -n "$WANT_TGZ" ] && [ "$WANT_TGZ" = "$GOT_TGZ" ] || { echo "!! cloudflared .tgz checksum mismatch ($GOT_TGZ vs ${WANT_TGZ:-none})"; exit 1; }
    tar -xzf "$TMP/cf.tgz" -C "$TMP"
    # ... and Cloudflare's release notes list the SHA-256 of the binary inside it.
    WANT_BIN="$(printf '%s' "$REL" | grep -oE 'cloudflared-darwin-arm64\.tgz: *[0-9a-f]{64}' | grep -oE '[0-9a-f]{64}' | head -1)"
    GOT_BIN="$(shasum -a 256 "$TMP/cloudflared" | cut -d' ' -f1)"
    [ -n "$WANT_BIN" ] && [ "$WANT_BIN" = "$GOT_BIN" ] || { echo "!! cloudflared binary checksum mismatch ($GOT_BIN vs ${WANT_BIN:-none})"; exit 1; }
    mv "$TMP/cloudflared" "$CF_BIN" && chmod 755 "$CF_BIN"
    rm -rf "$TMP"
  fi
  cat > "$AGENTS/$CF_LABEL.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$CF_LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$CF_BIN</string><string>--no-autoupdate</string><string>tunnel</string>
    <string>run</string><string>--token-file</string><string>$CF_TOKEN_FILE</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>5</integer>
  <key>StandardOutPath</key><string>$APP_DIR/data/logs/cloudflared.log</string>
  <key>StandardErrorPath</key><string>$APP_DIR/data/logs/cloudflared.log</string>
</dict>
</plist>
EOF
  reload_agent "$CF_LABEL"
  echo "    tunnel started; logs: $APP_DIR/data/logs/cloudflared.log"
fi

if [ "$TAILSCALE" != "off" ]; then
  TS="$(command -v tailscale || echo /Applications/Tailscale.app/Contents/MacOS/Tailscale)"
  if [ -x "$TS" ]; then
    echo "==> Tailscale $TAILSCALE on https port $TS_PORT"
    "$TS" "$TAILSCALE" --bg --https="$TS_PORT" "http://127.0.0.1:$PORT" || echo "!! tailscale $TAILSCALE failed"
  else
    echo "!! tailscale not found; skipping"
  fi
fi

echo
echo "Logs: tail -f $APP_DIR/data/logs/qumol.log
Restart: launchctl kickstart -k gui/\$(id -u)/$LABEL
Update later by re-running this script."
