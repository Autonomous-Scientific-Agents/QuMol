#!/usr/bin/env bash
# Install or update QuMol on a Mac. Safe to re-run: it pulls the latest code, updates
# dependencies and restarts the service.
#
#   bash deploy/install-macos.sh                 # LaunchAgent: runs as you, no sudo
#   MODE=daemon bash deploy/install-macos.sh     # LaunchDaemon: own user, starts at boot (asks for sudo)
#
# Needs the Xcode Command Line Tools (xcode-select --install) and uv (https://docs.astral.sh/uv/).
#
# Options (environment variables), as in install.sh:
#   APP_DIR, PORT, METHOD (toyff | uma), UMA_SETTINGS, REF, PROXY=cloudflare
#   TAILSCALE serve | funnel | off (default: off), TS_PORT (default 8443)
#   CF_TOKEN_FILE  path to a Cloudflare Tunnel token: also installs cloudflared and runs the
#                  tunnel as a second service (implies PROXY=cloudflare)
#   CLOUDFLARED_VERSION  cloudflared release to install (default below)
#   MIGRATE_FROM   (daemon mode) an older data/ folder, e.g. ~/qumol/data from agent mode, to move
#                  into the new install. The old LaunchAgents are stopped first.
#
# The two modes:
#   agent   Code and data in ~/qumol, run as your user while you are logged in.
#   daemon  Code in /usr/local/qumol (yours, read-only to the service), data in
#           /usr/local/qumol/data owned by a hidden _qumol user, the tunnel as a separate
#           _cloudflared user. Starts at boot, needs no login, and can't read your home folder.
#           Logs: /Library/Logs/qumol/ (readable by admins).
#
# Either way the server runs offline (HF_HUB_OFFLINE=1): the models are downloaded at install
# time, so the Hugging Face token is never given to the running server.
# UMA runs on the CPU: fairchem accepts only cpu or cuda, not Apple's mps.
set -euo pipefail
[ "$(uname -s)" = "Darwin" ] || { echo "!! This script is for macOS; use deploy/install.sh on Linux."; exit 1; }
[ "$(id -u)" != 0 ] || { echo "!! Run this as your normal user; it asks for sudo when it needs it."; exit 1; }

MODE="${MODE:-agent}"
case "$MODE" in agent|daemon) ;; *) echo "!! MODE must be agent or daemon"; exit 1;; esac
PORT="${PORT:-8010}"
METHOD="${METHOD:-toyff}"
UMA_SETTINGS="${UMA_SETTINGS:-default}"
TAILSCALE="${TAILSCALE:-off}"
TS_PORT="${TS_PORT:-8443}"
CF_TOKEN_FILE="${CF_TOKEN_FILE:-}"
[ -n "$CF_TOKEN_FILE" ] && PROXY=cloudflare
PROXY="${PROXY:-}"
CLOUDFLARED_VERSION="${CLOUDFLARED_VERSION:-2026.10.7}"
MIGRATE_FROM="${MIGRATE_FROM:-}"
REPO="${REPO:-https://github.com/Autonomous-Scientific-Agents/QuMol.git}"
LABEL="xyz.qumol.server"
CF_LABEL="xyz.qumol.cloudflared"
export PATH="$HOME/.local/bin:$PATH"

if [ "$MODE" = daemon ]; then
  APP_DIR="${APP_DIR:-/usr/local/qumol}"
  DATA_DIR="$APP_DIR/data"
  LOG_DIR="/Library/Logs/qumol"
  PLIST_DIR="/Library/LaunchDaemons"
  DOMAIN="system"
  SVC_USER="_qumol"; CF_USER="_cloudflared"
  CF_BIN="$APP_DIR/bin/cloudflared"
  CF_TOKEN_DEST="/usr/local/etc/qumol/cloudflared.token"
  SUDO="sudo"
else
  APP_DIR="${APP_DIR:-$HOME/qumol}"
  DATA_DIR="$APP_DIR/data"
  LOG_DIR="$DATA_DIR/logs"
  PLIST_DIR="$HOME/Library/LaunchAgents"
  DOMAIN="gui/$(id -u)"
  SVC_USER="$(id -un)"; CF_USER="$SVC_USER"
  CF_BIN="$HOME/.local/cloudflared/cloudflared"
  CF_TOKEN_DEST="$CF_TOKEN_FILE"
  SUDO=""
fi
# A tunnel set up earlier keeps running on a re-run without CF_TOKEN_FILE: keep trusting its
# CF-Connecting-IP header, or every player would share Cloudflare's address in the rate limits.
[ -f "$PLIST_DIR/$CF_LABEL.plist" ] && PROXY=cloudflare
if [ "$MODE" = daemon ] && [ -z "$CF_TOKEN_FILE" ] && [ ! -f "$PLIST_DIR/$CF_LABEL.plist" ] \
   && [ -f "$HOME/Library/LaunchAgents/$CF_LABEL.plist" ]; then
  echo "!! A tunnel runs as a LaunchAgent; pass CF_TOKEN_FILE so the daemon can take it over."; exit 1
fi

if [ "$PROXY" = "cloudflare" ] && [ "$TAILSCALE" = "funnel" ]; then
  echo "!! PROXY=cloudflare trusts the CF-Connecting-IP header, which public Funnel visitors could forge."; exit 1
fi
xcode-select -p >/dev/null 2>&1 || { echo "!! Install the Command Line Tools first: xcode-select --install"; exit 1; }
command -v uv >/dev/null || { echo "!! Install uv first: https://docs.astral.sh/uv/getting-started/installation/"; exit 1; }
[ -z "$CF_TOKEN_FILE" ] || [ -r "$CF_TOKEN_FILE" ] || { echo "!! Can't read $CF_TOKEN_FILE"; exit 1; }

echo "==> QuMol ($MODE) → $APP_DIR (port $PORT, method $METHOD, runs as $SVC_USER)"
[ "$MODE" = daemon ] && sudo -v

# A hidden role account with no shell or password, like macOS's own _www or _spotlight.
make_role_user() {
  local name="$1" id
  if dscl . -read "/Users/$name" >/dev/null 2>&1; then return; fi
  for id in $(seq 480 499); do
    dscl . -search /Users UniqueID "$id" | grep -q . && continue
    dscl . -search /Groups PrimaryGroupID "$id" | grep -q . && continue
    break
  done
  echo "    creating user $name (uid $id)"
  sudo dscl . -create "/Groups/$name" PrimaryGroupID "$id"
  sudo dscl . -create "/Groups/$name" RealName "$name"
  sudo dscl . -create "/Users/$name" UniqueID "$id"
  sudo dscl . -create "/Users/$name" PrimaryGroupID "$id"
  sudo dscl . -create "/Users/$name" UserShell /usr/bin/false
  sudo dscl . -create "/Users/$name" NFSHomeDirectory /var/empty
  sudo dscl . -create "/Users/$name" RealName "QuMol service ($name)"
  sudo dscl . -create "/Users/$name" Password '*'
  sudo dscl . -create "/Users/$name" IsHidden 1
}
if [ "$MODE" = daemon ]; then
  echo "==> Service users"
  make_role_user "$SVC_USER"
  [ -n "$CF_TOKEN_FILE" ] && make_role_user "$CF_USER"
  if [ ! -d "$APP_DIR" ]; then sudo mkdir -p "$APP_DIR" && sudo chown "$(id -un):staff" "$APP_DIR"; fi
fi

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
# In daemon mode the interpreter must live inside APP_DIR: uv's default (~/.local/share/uv)
# is in your home folder, which the service user can't read.
[ "$MODE" = daemon ] && export UV_PYTHON_INSTALL_DIR="$APP_DIR/.python"
PY="$APP_DIR/.venv/bin/python"
[ -x "$PY" ] || uv venv -q --managed-python --python 3.14 "$APP_DIR/.venv"
uv pip install -q --python "$PY" -r "$APP_DIR/requirements.txt"
[ "$METHOD" = "uma" ] && uv pip install -q --python "$PY" ase fairchem-core torchani

echo "==> Front-end libraries (pinned, checksum-verified)"
bash "$APP_DIR/scripts/fetch_vendor.sh"
chmod +x "$APP_DIR/deploy/macos-run.sh"
# The service reads the code but never writes it.
find "$APP_DIR" -path "$DATA_DIR" -prune -o -exec chmod go+rX,go-w {} + 2>/dev/null || true

# Stop the per-user LaunchAgents before the daemons take over, so the tunnel never runs twice.
stop_agents() {
  local l
  for l in "$LABEL" "$CF_LABEL"; do
    if [ -f "$HOME/Library/LaunchAgents/$l.plist" ]; then
      echo "    removing LaunchAgent $l"
      launchctl bootout "gui/$(id -u)/$l" 2>/dev/null || true
      rm -f "$HOME/Library/LaunchAgents/$l.plist"
    fi
  done
}

echo "==> Data folder $DATA_DIR"
if [ "$MODE" = daemon ]; then
  sudo install -d -o "$SVC_USER" -g "$SVC_USER" -m 700 "$DATA_DIR"
  MIGRATE_DB=""
  if [ -n "$MIGRATE_FROM" ] && ! sudo test -f "$DATA_DIR/qumol.db"; then
    [ -f "$MIGRATE_FROM/qumol.db" ] || { echo "!! No qumol.db in $MIGRATE_FROM"; exit 1; }
    # Caches, PubChem table and puzzles now, while the old service still runs; the database
    # itself just before the switch. Never the token or the old logs.
    echo "    copying data from $MIGRATE_FROM (the database comes last)"
    sudo rsync -a --exclude secrets.env --exclude logs --exclude 'qumol.db*' "$MIGRATE_FROM/" "$DATA_DIR/"
    MIGRATE_DB=1
  fi
  sudo chown -R "$SVC_USER:$SVC_USER" "$DATA_DIR"
  sudo install -d -o "$SVC_USER" -g "$SVC_USER" -m 700 "$DATA_DIR/cache" "$DATA_DIR/home"
  sudo install -d -o root -g admin -m 755 "$LOG_DIR"
  sudo touch "$LOG_DIR/qumol.log" && sudo chown "$SVC_USER:admin" "$LOG_DIR/qumol.log" && sudo chmod 640 "$LOG_DIR/qumol.log"
  RUN_AS=(sudo -u "$SVC_USER")
else
  mkdir -p "$DATA_DIR/cache" "$DATA_DIR/home" "$LOG_DIR" && chmod 700 "$DATA_DIR"
  RUN_AS=()
fi
SVC_ENV=(HOME="$DATA_DIR/home" HF_HOME="$DATA_DIR/cache/huggingface" XDG_CACHE_HOME="$DATA_DIR/cache"
         FAIRCHEM_CACHE_DIR="$DATA_DIR/cache/fairchem" NUMBA_CACHE_DIR="$DATA_DIR/cache/numba"
         MPLCONFIGDIR="$DATA_DIR/cache/matplotlib" WANDB_MODE=disabled PATH=/usr/bin:/bin:/usr/sbin:/sbin)

if [ "$METHOD" = "uma" ]; then
  echo "==> Models (downloaded now, so the server can run offline)"
  # The UMA weights are gated: the token is used for this download only and is read from
  # HF_TOKEN, ~/.cache/huggingface/token or an agent-mode data/secrets.env.
  TOKEN="${HF_TOKEN:-}"
  [ -z "$TOKEN" ] && [ -f "$HOME/.cache/huggingface/token" ] && TOKEN="$(cat "$HOME/.cache/huggingface/token")"
  for f in "$HOME/qumol/data/secrets.env" "${MIGRATE_FROM:+$MIGRATE_FROM/secrets.env}"; do
    [ -z "$TOKEN" ] && [ -n "$f" ] && [ -f "$f" ] && TOKEN="$(sed -n 's/^HF_TOKEN=//p' "$f")"
  done
  # The token goes in on stdin, not the command line, so other processes can't see it.
  # QUMOL_UMA_SETTINGS=batch: load without compiling; the server compiles on its first job.
  if ! printf '%s' "$TOKEN" | (cd "$APP_DIR" && ${RUN_AS[@]+"${RUN_AS[@]}"} env -i "${SVC_ENV[@]}" \
      QUMOL_UMA_SETTINGS=batch TORCHANI_NO_WARN_EXTENSIONS=1 "$PY" -c '
import os, sys
tok = sys.stdin.read().strip()
if tok:
    os.environ["HF_TOKEN"] = tok
from qumol.calculators import get_calculator
get_calculator("uma").calc
import torchani
torchani.models.ANI1xnr()
print("    UMA and ANI-1xnr are cached")' 2>&1 | grep -E "^    |Error|error" ); then
    echo "!! Model download failed. Accept the UMA terms at https://huggingface.co/facebook/UMA,"
    echo "   then re-run with HF_TOKEN=hf_..."; exit 1
  fi
  # Older installs kept the token in data/secrets.env for the server. The server no longer
  # needs it: keep it where the Hugging Face tools (and the next run of this script) look.
  if [ "$MODE" = agent ] && [ -f "$DATA_DIR/secrets.env" ]; then
    if [ ! -s "$HOME/.cache/huggingface/token" ] && [ -n "$TOKEN" ]; then
      (umask 077; mkdir -p "$HOME/.cache/huggingface"; printf '%s' "$TOKEN" > "$HOME/.cache/huggingface/token")
    fi
    rm -f "$DATA_DIR/secrets.env"
  fi
fi

# (Re)load a launchd job. bootout returns before the old job is gone, and bootstrapping
# too early fails with error 5, so wait for it.
reload_job() {
  local label="$1"
  $SUDO launchctl bootout "$DOMAIN/$label" 2>/dev/null || true
  for _ in $(seq 1 30); do $SUDO launchctl print "$DOMAIN/$label" >/dev/null 2>&1 || break; sleep 0.5; done
  $SUDO launchctl bootstrap "$DOMAIN" "$PLIST_DIR/$label.plist"
  $SUDO launchctl enable "$DOMAIN/$label"
}
# Write a plist from stdin: root-owned for daemons, as launchd requires.
write_plist() {
  local dest="$PLIST_DIR/$1.plist" tmp
  tmp="$(mktemp)"; cat > "$tmp"
  plutil -lint -s "$tmp" || { echo "!! bad plist for $1"; rm -f "$tmp"; exit 1; }
  if [ "$MODE" = daemon ]; then sudo install -o root -g wheel -m 644 "$tmp" "$dest"
  else mkdir -p "$PLIST_DIR"; install -m 644 "$tmp" "$dest"; fi
  rm -f "$tmp"
}
user_keys() {  # UserName/GroupName for daemons; agents run as the logged-in user
  [ "$MODE" = daemon ] && printf '  <key>UserName</key><string>%s</string>\n  <key>GroupName</key><string>%s</string>\n' "$1" "$1"
  return 0
}

echo "==> Service $LABEL ($([ "$MODE" = daemon ] && echo LaunchDaemon || echo LaunchAgent))"
write_plist "$LABEL" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
$(user_keys "$SVC_USER")
  <key>ProgramArguments</key>
  <array><string>$APP_DIR/deploy/macos-run.sh</string></array>
  <key>WorkingDirectory</key><string>$APP_DIR</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PORT</key><string>$PORT</string>
    <key>PATH</key><string>/usr/bin:/bin:/usr/sbin:/sbin</string>
    <key>QUMOL_DB</key><string>$DATA_DIR/qumol.db</string>
    <key>QUMOL_METHOD</key><string>$METHOD</string>
    <key>QUMOL_UMA_SETTINGS</key><string>$UMA_SETTINGS</string>
    <key>QUMOL_CLIENT_IP_HEADER</key><string>$( [ "$PROXY" = "cloudflare" ] && echo cf-connecting-ip )</string>
    <key>HF_HOME</key><string>$DATA_DIR/cache/huggingface</string>
    <key>HF_HUB_OFFLINE</key><string>1</string>
    <key>XDG_CACHE_HOME</key><string>$DATA_DIR/cache</string>
    <key>FAIRCHEM_CACHE_DIR</key><string>$DATA_DIR/cache/fairchem</string>
    <key>HOME</key><string>$DATA_DIR/home</string>
    <key>NUMBA_CACHE_DIR</key><string>$DATA_DIR/cache/numba</string>
    <key>MPLCONFIGDIR</key><string>$DATA_DIR/cache/matplotlib</string>
    <key>WANDB_MODE</key><string>disabled</string>
  </dict>
  <key>Umask</key><integer>63</integer>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ThrottleInterval</key><integer>5</integer>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardOutPath</key><string>$LOG_DIR/qumol.log</string>
  <key>StandardErrorPath</key><string>$LOG_DIR/qumol.log</string>
</dict>
</plist>
EOF
if [ "$MODE" = daemon ]; then
  stop_agents   # from here until the new service answers, the site is down
  if [ -n "$MIGRATE_DB" ]; then
    echo "    moving the database"
    for f in qumol.db qumol.db-wal qumol.db-shm; do
      [ -f "$MIGRATE_FROM/$f" ] && sudo install -o "$SVC_USER" -g "$SVC_USER" -m 600 "$MIGRATE_FROM/$f" "$DATA_DIR/$f"
    done
    (cd "$DATA_DIR/.." && sudo -u "$SVC_USER" "$PY" -c 'import sqlite3, sys
c = sqlite3.connect(sys.argv[1]); ok = c.execute("pragma integrity_check").fetchone()[0]
n = c.execute("select count(*) from players").fetchone()[0]
print(f"    integrity {ok}, {n} players"); sys.exit(ok != "ok")' "$DATA_DIR/qumol.db")
  fi
fi
reload_job "$LABEL"

echo "==> Health check"
ok=""
for i in $(seq 1 60); do
  if curl -fsS "http://127.0.0.1:$PORT/api/health" 2>/dev/null; then echo; ok=1; break; fi
  sleep 1
done
if [ -z "$ok" ]; then echo "QuMol did not start. Logs:"; $SUDO tail -40 "$LOG_DIR/qumol.log"; exit 1; fi
echo "QuMol is running on 127.0.0.1:$PORT (database: $DATA_DIR/qumol.db)."

if [ -n "$CF_TOKEN_FILE" ]; then
  echo "==> Cloudflare Tunnel (cloudflared $CLOUDFLARED_VERSION, runs as $CF_USER)"
  if ! "$CF_BIN" --version 2>/dev/null | grep -q "$CLOUDFLARED_VERSION"; then
    mkdir -p "$(dirname "$CF_BIN")"; TMP="$(mktemp -d)"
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
  if [ "$MODE" = daemon ]; then
    # Only the tunnel user can read its token; the QuMol service can't.
    sudo install -d -o "$CF_USER" -g "$CF_USER" -m 700 "$(dirname "$CF_TOKEN_DEST")"
    sudo install -o "$CF_USER" -g "$CF_USER" -m 600 "$CF_TOKEN_FILE" "$CF_TOKEN_DEST"
    sudo touch "$LOG_DIR/cloudflared.log" && sudo chown "$CF_USER:admin" "$LOG_DIR/cloudflared.log" && sudo chmod 640 "$LOG_DIR/cloudflared.log"
  else
    chmod 600 "$CF_TOKEN_FILE"
  fi
  write_plist "$CF_LABEL" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$CF_LABEL</string>
$(user_keys "$CF_USER")
  <key>ProgramArguments</key>
  <array>
    <string>$CF_BIN</string><string>--no-autoupdate</string><string>tunnel</string>
    <string>run</string><string>--token-file</string><string>$CF_TOKEN_DEST</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict><key>HOME</key><string>/var/empty</string></dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>5</integer>
  <key>StandardOutPath</key><string>$LOG_DIR/cloudflared.log</string>
  <key>StandardErrorPath</key><string>$LOG_DIR/cloudflared.log</string>
</dict>
</plist>
EOF
  reload_job "$CF_LABEL"
  echo "    tunnel started; logs: $LOG_DIR/cloudflared.log"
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
echo "Logs: tail -f $LOG_DIR/qumol.log
Restart: ${SUDO:+sudo }launchctl kickstart -k $DOMAIN/$LABEL
Update later by re-running: ${MODE:+MODE=$MODE }bash $APP_DIR/deploy/install-macos.sh"
if [ "$MODE" = daemon ] && [ -n "$MIGRATE_FROM" ]; then
  echo "Once you're happy, delete the old copy (it holds the database and HF token): rm -rf $MIGRATE_FROM"
fi
