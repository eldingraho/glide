#!/bin/bash
# Signs with "Glide Dev" if present so macOS Accessibility permission survives rebuilds, otherwise ad-hoc.
set -euo pipefail
cd "$(dirname "$0")"
swift build -c release --arch arm64
BIN=$(swift build -c release --arch arm64 --show-bin-path)
APP=build/Glide.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/Glide" "$APP/Contents/MacOS/Glide"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
if [ -n "${GLIDE_VERSION:-}" ]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $GLIDE_VERSION" "$APP/Contents/Info.plist"
fi
if [ -n "${GLIDE_BUILD:-}" ]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $GLIDE_BUILD" "$APP/Contents/Info.plist"
fi
IDENTITY="${GLIDE_SIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ]; then
  # -v: only valid (unexpired, trusted) identities; use the SHA-1 so duplicate names can't be ambiguous.
  IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | awk '/"Glide Dev"/ {print $2; exit}')
fi
codesign --force --sign "${IDENTITY:--}" --identifier com.personal.glide "$APP"
echo "Built $APP (signed with: ${IDENTITY:-ad-hoc})"
