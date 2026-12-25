#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
OUT="$DIR/build"
APP="$OUT/Methamphetamine.app"
CONTENTS="$APP/Contents"
MACOS="$CONTENTS/MacOS"
RESOURCES="$CONTENTS/Resources"

rm -rf "$OUT"
mkdir -p "$MACOS" "$RESOURCES"

echo "Compiling Methamphetamine (Swift 6)..."
xcrun swiftc \
  -O \
  -swift-version 6 \
  -warnings-as-errors \
  -framework AppKit \
  -framework CoreGraphics \
  -framework IOKit \
  -lsqlite3 \
  "$DIR/main.swift" -o "$MACOS/Methamphetamine"

echo "Compiling methamphetamined (Swift 6)..."
xcrun swiftc \
  -O \
  -swift-version 6 \
  -warnings-as-errors \
  -framework Foundation \
  -framework IOKit \
  -framework SystemConfiguration \
  "$DIR/daemon.swift" -o "$OUT/methamphetamined"

cp "$DIR/Info.plist" "$CONTENTS/Info.plist"

if [[ -d "$DIR/Assets/AppIcon.icon" ]] && command -v xcrun >/dev/null 2>&1; then
  ICON_TMP="$(mktemp -d)"
  if xcrun actool "$DIR/Assets/AppIcon.icon" \
    --compile "$RESOURCES" \
    --platform macosx \
    --target-device mac \
    --minimum-deployment-target 26.0 \
    --app-icon AppIcon \
    --output-partial-info-plist "$ICON_TMP/partial.plist" \
    --errors --warnings --output-format human-readable-text >/dev/null 2>&1; then
    echo "Compiled Liquid Glass AppIcon.icon (Assets.car + AppIcon.icns)."
  else
    echo "actool does not support .icon on this SDK; using AppIcon.icns fallback."
  fi
  rm -rf "$ICON_TMP"
fi

if [[ ! -f "$RESOURCES/AppIcon.icns" && -f "$DIR/Assets/AppIcon.icns" ]]; then
  cp "$DIR/Assets/AppIcon.icns" "$RESOURCES/AppIcon.icns"
fi

IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk '/Apple Development/ { print $2; exit }' || true)"
codesign --force --sign "${IDENTITY:--}" "$APP"

echo "Built (signed with ${IDENTITY:-ad-hoc}):"
ls -lh "$MACOS/Methamphetamine" "$OUT/methamphetamined"
