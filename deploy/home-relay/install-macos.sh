#!/usr/bin/env bash
# Run the F1 home relay on this Mac: a background SSH tunnel through which the Oracle VM reaches
# F1 live timing (F1 refuses connections from cloud servers, but not from a home connection).
#
# Usage:  bash deploy/home-relay/install-macos.sh <vm-ip> <admin-ssh-key> [user]
# e.g.    bash deploy/home-relay/install-macos.sh 130.61.249.113 ~/Downloads/ssh-key-2026-11-29.key opc
#
# It:
#  1. creates a separate SSH key for the relay (~/.ssh/f1tracker_relay) that the VM allows to open
#     only this one tunnel: no shell or commands, no other listening ports, no forwarding into the VM
#  2. turns the F1 stream on in the VM's .env and points it at the tunnel (F1_PROXY)
#  3. installs a LaunchAgent that keeps the tunnel open and reconnects after sleep or network changes
# Run it again at any time; it updates everything in place. Remove with: bash uninstall-macos.sh
set -euo pipefail

HOST="${1:?Usage: install-macos.sh <vm-ip> <admin-ssh-key> [user]}"
ADMIN_KEY="${2:?Usage: install-macos.sh <vm-ip> <admin-ssh-key> [user]}"
USER_NAME="${3:-opc}"
LISTEN="172.30.0.1:1080"  # Docker gateway on the VM (deploy/oracle/compose.yaml)
KEY="$HOME/.ssh/f1tracker_relay"
LABEL="com.f1tracker.relay"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/f1tracker-relay.log"
STACK=/opt/f1tracker/deploy/oracle

admin() { ssh -i "$ADMIN_KEY" -o BatchMode=yes -o StrictHostKeyChecking=accept-new "$USER_NAME@$HOST" "$@"; }

echo "==> Checking the VM is ready for the relay"
if ! admin "sudo sshd -T | grep -qi '^gatewayports clientspecified'"; then
  echo "The VM does not allow the relay tunnel yet. Re-run deploy/oracle/setup.sh on the VM first." >&2
  exit 1
fi

echo "==> Creating the relay's own SSH key"
mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh"
[ -f "$KEY" ] || ssh-keygen -q -t ed25519 -N "" -C "f1tracker-relay" -f "$KEY"
PUB="$(cat "$KEY.pub")"

echo "==> Allowing that key to open only the relay tunnel on the VM"
admin "mkdir -p ~/.ssh && touch ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys &&
  { grep -v ' f1tracker-relay\$' ~/.ssh/authorized_keys || true; } > ~/.ssh/authorized_keys.new &&
  echo 'restrict,port-forwarding,permitlisten=\"$LISTEN\",permitopen=\"127.0.0.1:9\",command=\"/bin/false\" $PUB' >> ~/.ssh/authorized_keys.new &&
  cat ~/.ssh/authorized_keys.new > ~/.ssh/authorized_keys && rm ~/.ssh/authorized_keys.new"

echo "==> Starting the tunnel in the background (LaunchAgent $LABEL)"
mkdir -p "$(dirname "$PLIST")" "$(dirname "$LOG")"
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/bin/ssh</string>
    <string>-N</string>
    <string>-i</string><string>$KEY</string>
    <string>-o</string><string>BatchMode=yes</string>
    <string>-o</string><string>StrictHostKeyChecking=accept-new</string>
    <string>-o</string><string>ExitOnForwardFailure=yes</string>
    <string>-o</string><string>ServerAliveInterval=20</string>
    <string>-o</string><string>ServerAliveCountMax=3</string>
    <string>-R</string><string>$LISTEN</string>
    <string>$USER_NAME@$HOST</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>15</integer>
  <key>StandardErrorPath</key><string>$LOG</string>
  <key>StandardOutPath</key><string>$LOG</string>
</dict>
</plist>
EOF
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST"

echo "==> Turning on the F1 stream through the relay on the VM"
admin "cd $STACK &&
  sed -i -e '/^#* *SOURCE=/d' -e '/^#* *F1_PROXY=/d' .env &&
  printf 'SOURCE=f1stream\nF1_PROXY=socks5://$LISTEN\n' >> .env &&
  sudo docker compose -f compose.yaml up -d app 2>&1 | tail -5; exit \${PIPESTATUS[0]}" || { echo "Could not update the app on the VM (see the lines above)." >&2; exit 1; }

echo "==> Waiting for the app to connect to F1 through the relay"
for _ in $(seq 1 12); do
  sleep 5
  status="$(curl -s -m 10 "https://$HOST.sslip.io/health" || true)"
  case "$status" in
    *'"status":"ok"'*|*"Connected to F1 live timing"*) echo "$status"; echo; echo "Done. The relay runs in the background and starts again after a restart."; echo "Log: $LOG"; exit 0 ;;
    *) ;;
  esac
done
echo "The app has not connected yet. Last status: ${status:-no answer}"
echo "Check the relay log: tail $LOG"
exit 1
