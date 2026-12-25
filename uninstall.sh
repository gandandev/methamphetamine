#!/usr/bin/env bash
set -euo pipefail

APP_NAME="Methamphetamine"
AGENT_LABEL="com.supersquare.methamphetamine"
AGENT_PLIST="$HOME/Library/LaunchAgents/${AGENT_LABEL}.plist"
DAEMON_BIN="/usr/local/libexec/methamphetamined"
DAEMON_PLIST="/Library/LaunchDaemons/com.supersquare.methamphetamine.daemon.plist"

echo "Stopping ${APP_NAME}..."
UID_NUM="$(id -u)"
launchctl bootout "gui/${UID_NUM}/${AGENT_LABEL}" 2>/dev/null || true
rm -f "$AGENT_PLIST"
pkill -x "$APP_NAME" 2>/dev/null || true

echo "Removing root helper and restoring macOS sleep (requires sudo)..."
sudo bash -c "
  set -euo pipefail
  launchctl bootout system '$DAEMON_PLIST' 2>/dev/null || true
  launchctl bootout system /Library/LaunchDaemons/dev.gandan.lidawake.plist 2>/dev/null || true
  rm -f '$DAEMON_PLIST' '$DAEMON_BIN' /var/run/methamphetamine.sock
  rm -f /Library/LaunchDaemons/dev.gandan.lidawake.plist /usr/local/libexec/lidawake.sh
  pmset -a disablesleep 0
"

rm -rf "/Applications/${APP_NAME}.app" "$HOME/Applications/${APP_NAME}.app"
echo "Uninstalled cleanly. Normal macOS sleep is restored."
