#!/usr/bin/env bash
# Stop and remove the F1 home relay LaunchAgent on this Mac.
# The relay key (~/.ssh/f1tracker_relay) is kept; delete it by hand if you no longer need it,
# and remove its line ending in "f1tracker-relay" from ~/.ssh/authorized_keys on the VM.
set -euo pipefail
LABEL="com.f1tracker.relay"
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist"
echo "Relay stopped and removed."
