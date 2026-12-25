#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="Methamphetamine"
APP_DEST="/Applications/${APP_NAME}.app"
AGENT_LABEL="com.supersquare.methamphetamine"
AGENT_PLIST="$HOME/Library/LaunchAgents/${AGENT_LABEL}.plist"
DAEMON_BIN="/usr/local/libexec/methamphetamined"
DAEMON_PLIST="/Library/LaunchDaemons/com.supersquare.methamphetamine.daemon.plist"
FORCE_DAEMON=0

for arg in "$@"; do
  case "$arg" in
    --user) APP_DEST="$HOME/Applications/${APP_NAME}.app" ;;
    --force-daemon) FORCE_DAEMON=1 ;;
  esac
done

if [[ -d "$DIR/${APP_NAME}.app" && -f "$DIR/methamphetamined" ]]; then
  APP_SRC="$DIR/${APP_NAME}.app"
  DAEMON_SRC="$DIR/methamphetamined"
else
  "$DIR/build.sh"
  APP_SRC="$DIR/build/${APP_NAME}.app"
  DAEMON_SRC="$DIR/build/methamphetamined"
fi

UID_NUM="$(id -u)"
launchctl bootout "gui/${UID_NUM}/${AGENT_LABEL}" 2>/dev/null || true
pkill -x "$APP_NAME" 2>/dev/null || true

echo "Installing app to $APP_DEST..."
mkdir -p "$(dirname "$APP_DEST")"
rm -rf "$APP_DEST"
cp -R "$APP_SRC" "$APP_DEST"

NEED_DAEMON=1
if [[ "$FORCE_DAEMON" -eq 0 && -f "$DAEMON_BIN" && -f "$DAEMON_PLIST" && -S /var/run/methamphetamine.sock ]]; then
  if cmp -s "$DAEMON_SRC" "$DAEMON_BIN" && cmp -s "$DIR/com.supersquare.methamphetamine.daemon.plist" "$DAEMON_PLIST"; then
    NEED_DAEMON=0
  fi
fi

if [[ "$NEED_DAEMON" -eq 1 ]]; then
  echo "Installing root helper (requires sudo)..."
  sudo bash -c "
    set -euo pipefail
    launchctl bootout system '$DAEMON_PLIST' 2>/dev/null || true
    launchctl bootout system /Library/LaunchDaemons/dev.gandan.lidawake.plist 2>/dev/null || true
    rm -f /Library/LaunchDaemons/dev.gandan.lidawake.plist /usr/local/libexec/lidawake.sh

    install -d -o root -g wheel -m 0755 /usr/local/libexec
    install -o root -g wheel -m 0755 '$DAEMON_SRC' '$DAEMON_BIN'
    install -o root -g wheel -m 0644 '$DIR/com.supersquare.methamphetamine.daemon.plist' '$DAEMON_PLIST'
    launchctl bootstrap system '$DAEMON_PLIST'
  "

  for _ in {1..20}; do
    [[ -S /var/run/methamphetamine.sock ]] && break
    sleep 0.1
  done
else
  echo "Root helper already up to date."
fi

echo "Installing LaunchAgent..."
mkdir -p "$(dirname "$AGENT_PLIST")"
cat > "$AGENT_PLIST" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${AGENT_LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>${APP_DEST}/Contents/MacOS/${APP_NAME}</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <dict>
    <key>SuccessfulExit</key>
    <false/>
  </dict>
  <key>ProcessType</key>
  <string>Interactive</string>
</dict>
</plist>
EOF

for _ in {1..50}; do
  launchctl print "gui/${UID_NUM}/${AGENT_LABEL}" >/dev/null 2>&1 || break
  sleep 0.1
done
launchctl bootstrap "gui/${UID_NUM}" "$AGENT_PLIST"

echo "Done! ${APP_NAME} is running in your menu bar and will start at login."
