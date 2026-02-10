#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

if ! command -v xcodegen >/dev/null 2>&1; then
  echo "xcodegen is required. Install with: brew install xcodegen"
  exit 1
fi

./scripts/bump-build.sh

xcodegen

xcodebuild -project ScreenRedactorPro.xcodeproj \
  -scheme ScreenRedactorPro \
  -configuration Release \
  -destination "platform=macOS,arch=arm64" \
  -derivedDataPath Build

APP_SRC="Build/Build/Products/Release/ScreenRedactorPro.app"
APP_DST="dist/ScreenRedactorPro.app"
rm -rf "$APP_DST"
ditto "$APP_SRC" "$APP_DST"

# Ensure dist bundle Info.plist matches source version values.
SRC_PLIST="Sources/ScreenRedactorPro/Info.plist"
DIST_PLIST="$APP_DST/Contents/Info.plist"
SRC_BUILD="$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$SRC_PLIST")"
SRC_MARKETING="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$SRC_PLIST")"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${SRC_BUILD}" \
  -c "Set :CFBundleShortVersionString ${SRC_MARKETING}" \
  "$DIST_PLIST"

# Validate executable path and ensure it is runnable.
EXEC_NAME="$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$DIST_PLIST")"
EXEC_PATH="$APP_DST/Contents/MacOS/$EXEC_NAME"
if [ ! -f "$EXEC_PATH" ]; then
  echo "Error: bundle executable is missing at $EXEC_PATH"
  exit 1
fi
chmod +x "$EXEC_PATH" 2>/dev/null || true

# Clear provenance/quarantine xattrs that can confuse LaunchServices/Gatekeeper for local builds.
xattr -dr com.apple.provenance "$APP_DST" 2>/dev/null || true
xattr -dr com.apple.quarantine "$APP_DST" 2>/dev/null || true

# Sign the bundle so TCC permissions stick to the correct bundle identifier.
# Use a real signing identity to keep permissions stable across builds.
SIGN_IDENTITY="${CODESIGN_IDENTITY:--}"
if [ "$SIGN_IDENTITY" = "-" ]; then
  echo "Warning: ad-hoc signing. macOS may re-prompt permissions after each build."
  echo "Set CODESIGN_IDENTITY to a real identity to keep permissions stable."
fi
codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_DST"

# Hard guard: verify the signature is bound to Info.plist + bundle id.
SIGN_INFO="$(codesign -dv --verbose=4 "$APP_DST" 2>&1)"
echo "$SIGN_INFO" | grep -q "Identifier=com.onlyshow.screenredactorpro" || {
  echo "codesign verify failed: missing bundle identifier"
  exit 1
}
echo "$SIGN_INFO" | grep -q "Info.plist entries=" || {
  echo "codesign verify failed: Info.plist not bound"
  exit 1
}

# Refresh LaunchServices registration to avoid stale cache for local bundles.
/System/Library/Frameworks/CoreServices.framework/Versions/Current/Frameworks/LaunchServices.framework/Versions/Current/Support/lsregister \
  -f -R -trusted "$APP_DST" >/dev/null 2>&1 || true
