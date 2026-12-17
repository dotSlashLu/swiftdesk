#!/usr/bin/env bash
# Builds ScreenSwoop Direct (.app) or packages it in a signed/notarized DMG.
#
#   scripts/build-app.sh [debug|release] [--dmg|--notarize]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROFILE="${1:-debug}"
MODE="${2:-}"
BUILD_DIR="$ROOT/build/direct"
LEGACY_BUILD_DIR="$ROOT/build"
APP_RESOURCES="$ROOT/app/Sources/ScreenSwoopCommon/Resources"
BUNDLE_ID="${DIRECT_BUNDLE_ID:-xyz.pan1c.remote}"
VERSION="${VERSION:-0.1.0}"
BUILD_NUMBER="${BUILD_NUMBER:-$(date +%Y%m%d.%H%M)}"

usage() {
  echo "usage: $0 [debug|release] [--dmg|--notarize]" >&2
  exit 2
}

case "$PROFILE" in
  debug)   SWIFT_FLAGS=() ;;
  release) SWIFT_FLAGS=(-c release) ;;
  *) usage ;;
esac
[[ $# -le 2 ]] || usage
case "$MODE" in
  ''|--dmg|--notarize) ;;
  *) usage ;;
esac

IDENTITY="${CODESIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" ]]; then
  IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null)" || IDENTITIES=""
  IDENTITY="$(awk -F '"' -v mode="$MODE" '
    NF > 1 && !first { first = $2 }
    $2 ~ /^Developer ID Application:/ && !distribution { distribution = $2 }
    END { if (distribution) print distribution; else if (mode != "--notarize") print first }
  ' <<< "$IDENTITIES")"
fi
if [[ "$MODE" == --notarize && ( -z "$IDENTITY" || "$IDENTITY" == - ) ]]; then
  echo "Notarization requires a Developer ID Application signing identity (certificate and private key)." >&2
  echo "Install the identity in your keychain or select it with CODESIGN_IDENTITY." >&2
  exit 1
fi
if [[ "$MODE" == --dmg && ( -z "$IDENTITY" || "$IDENTITY" == - ) ]]; then
  echo "A signed DMG requires a signing certificate in your keychain. Select one with CODESIGN_IDENTITY." >&2
  exit 1
fi
if [[ -z "$IDENTITY" ]]; then
  echo "warning: using ad-hoc signing. macOS privacy grants may reset after a rebuild." >&2
  IDENTITY=-
fi

mkdir -p "$BUILD_DIR"
if [[ -n "$MODE" ]]; then
  STAGING_DIR="$(mktemp -d "$BUILD_DIR/.screenswoop-dmg.XXXXXX")"
  trap 'rm -rf "$STAGING_DIR"' EXIT
  APP="$STAGING_DIR/volume/ScreenSwoop.app"
else
  APP="$BUILD_DIR/ScreenSwoop.app"
fi

echo "==> building ScreenSwoop Direct ($PROFILE)"
swift build --package-path "$ROOT/app" --product ScreenSwoop ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"}
SWIFT_BIN="$(swift build --package-path "$ROOT/app" --product ScreenSwoop ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"} --show-bin-path)/ScreenSwoop"

echo "==> assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$SWIFT_BIN" "$APP/Contents/MacOS/ScreenSwoop"
cp "$ROOT/LICENSE" "$APP/Contents/Resources/LICENSE"
cp "$APP_RESOURCES/AppIcon.icns" "$APP_RESOURCES/BrandMark.pdf" "$APP_RESOURCES/MenuBarIcon.pdf" \
   "$APP/Contents/Resources/"
cp -R "$APP_RESOURCES/"*.lproj "$APP/Contents/Resources/"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>ScreenSwoop</string>
  <key>CFBundleDisplayName</key><string>ScreenSwoop</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleExecutable</key><string>ScreenSwoop</string>
  <key>CFBundleIconFile</key><string>AppIcon.icns</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSScreenCaptureUsageDescription</key>
  <string>ScreenSwoop shares this Mac's screen with a remote viewer you authorize.</string>
  <key>NSLocalNetworkUsageDescription</key>
  <string>ScreenSwoop discovers and connects to Macs on your local network over QUIC.</string>
  <key>NSBonjourServices</key>
  <array>
    <string>_swiftdesk._udp</string>
  </array>
</dict>
</plist>
PLIST

xattr -cr "$APP" 2>/dev/null || true
echo "==> signing ScreenSwoop.app (Direct)"
SIGN_FLAGS=()
VERIFY_FLAGS=()
if [[ "$IDENTITY" != - ]]; then
  if [[ "$MODE" == --notarize ]]; then
    SIGN_FLAGS=(--timestamp)
    VERIFY_FLAGS=(-R '=anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists')
  fi
  source "$ROOT/scripts/sign-distribution.sh"
  sign_distribution_app "$ROOT/app/Configs/Direct.entitlements"
else
  codesign --force --sign "$IDENTITY" "$APP"
fi
codesign --verify --deep --strict ${VERIFY_FLAGS[@]+"${VERIFY_FLAGS[@]}"} "$APP"

if [[ -n "$MODE" ]]; then
  ARCH="$(lipo -archs "$APP/Contents/MacOS/ScreenSwoop")"
  LABEL=signed
  if [[ "$MODE" == --notarize ]]; then
    LABEL=notarized
  fi
  NAME="ScreenSwoop-Direct-$VERSION-${ARCH// /-}-$LABEL-$BUILD_NUMBER.dmg"
  IMAGE="$STAGING_DIR/$NAME"
  ln -s /Applications "$STAGING_DIR/volume/Applications"
  echo "==> creating $NAME"
  hdiutil create -fs HFS+ -format UDZO -volname ScreenSwoop -srcfolder "$STAGING_DIR/volume" "$IMAGE"
  codesign --sign "$IDENTITY" --identifier "$BUNDLE_ID.dmg" ${SIGN_FLAGS[@]+"${SIGN_FLAGS[@]}"} "$IMAGE"
  codesign --verify --strict ${VERIFY_FLAGS[@]+"${VERIFY_FLAGS[@]}"} "$IMAGE"
  hdiutil verify "$IMAGE"
  if [[ "$MODE" == --notarize ]]; then
    NOTARY_PROFILE="${NOTARY_PROFILE:-SwiftDesk}"
    NOTARY_RESULT="$STAGING_DIR/notary-result.json"
    echo "==> submitting $NAME to Apple for notarization"
    if xcrun notarytool submit "$IMAGE" --keychain-profile "$NOTARY_PROFILE" \
      --wait --output-format json > "$NOTARY_RESULT"; then
      STATUS="$(plutil -extract status raw -o - "$NOTARY_RESULT" 2>/dev/null)" || STATUS=""
    else
      STATUS=""
    fi
    cat "$NOTARY_RESULT"
    if [[ "$STATUS" != Accepted ]]; then
      echo "Apple notarization did not complete successfully." >&2
      SUBMISSION_ID="$(plutil -extract id raw -o - "$NOTARY_RESULT" 2>/dev/null)" || SUBMISSION_ID=""
      if [[ -n "$SUBMISSION_ID" ]]; then
        xcrun notarytool log "$SUBMISSION_ID" --keychain-profile "$NOTARY_PROFILE" >&2 || true
      fi
      exit 1
    fi
    xcrun stapler staple "$IMAGE"
    xcrun stapler validate "$IMAGE"
  fi
  mv -f "$IMAGE" "$BUILD_DIR/$NAME"
  echo "==> done: $BUILD_DIR/$NAME"
  exit 0
fi

# Maintain backward-compatible path build/ScreenSwoop.app -> build/direct/ScreenSwoop.app
rm -rf "$LEGACY_BUILD_DIR/ScreenSwoop.app"
ln -s "direct/ScreenSwoop.app" "$LEGACY_BUILD_DIR/ScreenSwoop.app"
echo "==> done: $APP"
