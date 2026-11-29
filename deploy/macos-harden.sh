#!/usr/bin/env bash
# Harden a Mac that serves QuMol. Run as your normal user; it asks for sudo.
#
#   bash deploy/macos-harden.sh
#
# It is safe to re-run. What it does:
#   1. ssh: keys only, no passwords, no root login. It refuses unless you already have an
#      authorized key, so you can't lock yourself out.
#   2. The application firewall, with stealth mode. "Block all incoming" stays off, so Apple's
#      own services (ssh, AirDrop, Handoff, Universal Clipboard) keep working.
#   3. AirPlay Receiver off (it listens on ports 5000 and 7000 on every network).
#      SKIP_AIRPLAY=1 keeps it.
#   4. Your home folder readable only by you (macOS makes it readable by group staff).
# It does not touch Bluetooth, Wi-Fi or Handoff.
set -euo pipefail
[ "$(uname -s)" = "Darwin" ] || { echo "!! macOS only"; exit 1; }
[ "$(id -u)" != 0 ] || { echo "!! Run this as your normal user; it asks for sudo when it needs it."; exit 1; }
sudo -v

echo "==> ssh: keys only"
grep -qE '^(ssh-|ecdsa-|sk-)' "$HOME/.ssh/authorized_keys" 2>/dev/null \
  || { echo "!! No key in ~/.ssh/authorized_keys: add one first (ssh-copy-id), or you'd be locked out."; exit 1; }
# sshd uses the first value it reads, and macOS's own drop-in is 100-macos.conf: sort before it.
CONF=/etc/ssh/sshd_config.d/050-keys-only.conf
TMP="$(mktemp)"
cat > "$TMP" <<'EOF'
# Written by QuMol deploy/macos-harden.sh: log in with a key only.
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
EOF
sudo install -o root -g wheel -m 644 "$TMP" "$CONF"; rm -f "$TMP"
if ! sudo /usr/sbin/sshd -t; then
  sudo rm -f "$CONF"; echo "!! sshd rejected the settings; removed $CONF"; exit 1
fi
sudo /usr/sbin/sshd -T 2>&1 | grep -E '^(passwordauthentication|kbdinteractiveauthentication|permitrootlogin) ' | sed 's/^/    /' || true
# macOS starts sshd per connection, so new logins use this at once; open sessions stay open.

echo "==> Firewall"
FW=/usr/libexec/ApplicationFirewall/socketfilterfw
# Report a failing option instead of stopping: some differ between macOS versions.
fw() { sudo "$FW" "$@" >/dev/null 2>&1 || echo "    ($FW $* failed)"; }
fw --setglobalstate on
fw --setstealthmode on
fw --setallowsigned on        # Apple-signed services (sshd, sharingd) allowed
fw --setblockall off          # keeps Continuity and AirDrop working
"$FW" --getglobalstate --getstealthmode 2>&1 | sed 's/^/    /' || true
if ! "$FW" --getglobalstate 2>/dev/null | grep -qiE 'enabled|State = 1'; then
  echo "    still off: turn it on in System Settings > Network > Firewall (and Options > stealth mode)"
fi

if [ -z "${SKIP_AIRPLAY:-}" ]; then
  echo "==> AirPlay Receiver off"
  defaults -currentHost write com.apple.controlcenter AirplayRecieverEnabled -bool false   # (sic: Apple's spelling)
  killall ControlCenter 2>/dev/null || true      # it restarts at once and reads the setting
  sleep 2
  if lsof -nP -iTCP:7000 -sTCP:LISTEN 2>/dev/null | grep -q ControlCe; then
    echo "    still listening: turn it off in System Settings > General > AirDrop & Handoff > AirPlay Receiver"
  else
    echo "    ports 5000/7000 closed"
  fi
fi

echo "==> Home folder"
chmod 700 "$HOME"
stat -f '    %Sp %N' "$HOME"

echo
echo "Done. Check from another machine that ssh with your key still works before closing this session."
