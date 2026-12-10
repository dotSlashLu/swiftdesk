#!/usr/bin/env bash
# Builds SwiftDesk.app or packages it in a signed disk image.
#
#   scripts/build-app.sh [debug|release] [--dmg]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROFILE="${1:-debug}"
MODE="${2:-}"
BUILD_DIR="$ROOT/build"
APP_RESOURCES="$ROOT/app/Sources/SwiftDesk/Resources"
BUNDLE_ID="com.swiftdesk.app"
VERSION="0.1.0"

usage() {
  echo "usage: $0 [debug|release] [--dmg]" >&2
  exit 2
}

case "$PROFILE" in
  debug)   CARGO_FLAGS=(); SWIFT_FLAGS=() ;;
  release) CARGO_FLAGS=(--release); SWIFT_FLAGS=(-c release) ;;
  *) usage ;;
esac
[[ $# -le 2 && ( -z "$MODE" || "$MODE" == --dmg ) ]] || usage

# Use a stable identity when available so macOS can recognize existing privacy grants.
IDENTITY="${CODESIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" ]]; then
  IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null)" || IDENTITIES=""
  IDENTITY="$(awk -F '"' '
    NF > 1 && !first { first = $2 }
    $2 ~ /^Developer ID Application:/ && !distribution { distribution = $2 }
    END { print distribution ? distribution : first }
  ' <<< "$IDENTITIES")"
fi
if [[ "$MODE" == --dmg && ( -z "$IDENTITY" || "$IDENTITY" == - ) ]]; then
  echo "A signed DMG requires a signing certificate in your keychain. Select one with CODESIGN_IDENTITY." >&2
  exit 1
fi
if [[ -z "$IDENTITY" ]]; then
  echo "warning: using ad-hoc signing. macOS privacy grants may reset after a rebuild." >&2
  IDENTITY=-
fi

if [[ "$MODE" == --dmg ]]; then
  mkdir -p "$BUILD_DIR"
  STAGING_DIR="$(mktemp -d "$BUILD_DIR/.swiftdesk-dmg.XXXXXX")"
  trap 'rm -rf "$STAGING_DIR"' EXIT
  APP="$STAGING_DIR/volume/SwiftDesk.app"
else
  APP="$BUILD_DIR/SwiftDesk.app"
fi

echo "==> building core ($PROFILE)"
cargo build --manifest-path "$ROOT/core/Cargo.toml" --bin swiftdesk-core ${CARGO_FLAGS[@]+"${CARGO_FLAGS[@]}"}

echo "==> building app ($PROFILE)"
swift build --package-path "$ROOT/app" ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"}
SWIFT_BIN="$(swift build --package-path "$ROOT/app" ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"} --show-bin-path)/SwiftDesk"

echo "==> assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$SWIFT_BIN" "$APP/Contents/MacOS/SwiftDesk"
cp "$ROOT/core/target/$PROFILE/swiftdesk-core" "$APP/Contents/MacOS/swiftdesk-core"
cp "$ROOT/scripts/install-login-helper.sh" "$APP/Contents/Resources/install-login-helper.sh"
cp "$ROOT/core/LICENCE" "$APP/Contents/Resources/LICENCE"
cp "$APP_RESOURCES/AppIcon.icns" "$APP_RESOURCES/BrandMark.pdf" "$APP_RESOURCES/MenuBarIcon.pdf" \
   "$APP/Contents/Resources/"
cp -R "$APP_RESOURCES/"*.lproj "$APP/Contents/Resources/"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>SwiftDesk</string>
  <key>CFBundleDisplayName</key><string>SwiftDesk</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleExecutable</key><string>SwiftDesk</string>
  <key>CFBundleIconFile</key><string>AppIcon.icns</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSScreenCaptureUsageDescription</key>
  <string>SwiftDesk shares this Mac's screen with a remote viewer you authorize.</string>
  <key>NSAppleEventsUsageDescription</key>
  <string>SwiftDesk uses Apple events to manage its helper service.</string>
</dict>
</plist>
PLIST

xattr -cr "$APP" 2>/dev/null || true
echo "==> signing SwiftDesk.app"
codesign --force --identifier com.swiftdesk.core --sign "$IDENTITY" "$APP/Contents/MacOS/swiftdesk-core"
codesign --force --sign "$IDENTITY" "$APP"
codesign --verify --deep --strict "$APP"

if [[ "$MODE" == --dmg ]]; then
  ARCH="$(lipo -archs "$APP/Contents/MacOS/SwiftDesk")"
  CORE_ARCH="$(lipo -archs "$APP/Contents/MacOS/swiftdesk-core")"
  if [[ "$ARCH" != "$CORE_ARCH" ]]; then
    echo "SwiftDesk and its core have different architectures ($ARCH and $CORE_ARCH)." >&2
    exit 1
  fi
  NAME="SwiftDesk-$VERSION-${ARCH// /-}-signed.dmg"
  IMAGE="$STAGING_DIR/$NAME"
  ln -s /Applications "$STAGING_DIR/volume/Applications"
  echo "==> creating $NAME"
  hdiutil create -fs HFS+ -format UDZO -volname SwiftDesk -srcfolder "$STAGING_DIR/volume" "$IMAGE"
  codesign --sign "$IDENTITY" --identifier "$BUNDLE_ID.dmg" "$IMAGE"
  codesign --verify --strict "$IMAGE"
  hdiutil verify "$IMAGE"
  mv -f "$IMAGE" "$BUILD_DIR/$NAME"
  echo "==> done: $BUILD_DIR/$NAME"
  exit 0
fi

echo "==> done: $APP"
