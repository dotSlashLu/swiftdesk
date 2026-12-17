#!/usr/bin/env bash
# Builds or archives ScreenSwoop Store (Mac App Store, App Sandbox, Xcode application target).
#
#   scripts/build-store.sh [debug|release] [--archive]
#
# Configurable signing & bundle overrides (no hardcoded credentials):
#   STORE_BUNDLE_ID                 (default: xyz.pan1c.remote.store)
#   DEVELOPMENT_TEAM                (optional Apple Developer Team ID)
#   CODE_SIGN_IDENTITY              (optional signing identity; defaults to ad-hoc "-" locally)
#   PROVISIONING_PROFILE_SPECIFIER  (optional Mac App Store provisioning profile name/UUID)
#   CODE_SIGN_STYLE                 (Manual or Automatic)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROFILE="${1:-release}"
MODE="${2:-}"
STORE_DIR="$ROOT/build/store"
PROJ_DIR="$ROOT/app"
DERIVED_DIR="$STORE_DIR/DerivedData"
ARCHIVE_PATH="$STORE_DIR/ScreenSwoopStore.xcarchive"
STORE_BUNDLE_ID="${STORE_BUNDLE_ID:-xyz.pan1c.remote.store}"
VERSION="${VERSION:-0.1.0}"
BUILD_NUMBER="${BUILD_NUMBER:-$(date +%Y%m%d%H%M)}"

usage() {
  echo "usage: $0 [debug|release] [--archive]" >&2
  exit 2
}

case "$PROFILE" in
  debug)   CONFIG="Debug" ;;
  release) CONFIG="Release" ;;
  *) usage ;;
esac
[[ $# -le 2 ]] || usage
case "$MODE" in
  ''|--archive) ;;
  *) usage ;;
esac

mkdir -p "$STORE_DIR"

echo "==> generating Mac App Store Xcode project via XcodeGen"
xcodegen generate --spec "$PROJ_DIR/project.yml" --project "$STORE_DIR"
XCODEPROJ="$STORE_DIR/ScreenSwoopStore.xcodeproj"

XCODE_SETTINGS=(
  "PRODUCT_BUNDLE_IDENTIFIER=$STORE_BUNDLE_ID"
  "MARKETING_VERSION=$VERSION"
  "CURRENT_PROJECT_VERSION=$BUILD_NUMBER"
)

if [[ -n "${DEVELOPMENT_TEAM:-}" ]]; then
  XCODE_SETTINGS+=("DEVELOPMENT_TEAM=$DEVELOPMENT_TEAM")
  if [[ -n "${CODE_SIGN_STYLE:-}" ]]; then
    XCODE_SETTINGS+=("CODE_SIGN_STYLE=$CODE_SIGN_STYLE")
  fi
  if [[ -n "${CODE_SIGN_IDENTITY:-}" ]]; then
    XCODE_SETTINGS+=("CODE_SIGN_IDENTITY=$CODE_SIGN_IDENTITY")
  fi
  if [[ -n "${PROVISIONING_PROFILE_SPECIFIER:-}" ]]; then
    XCODE_SETTINGS+=("PROVISIONING_PROFILE_SPECIFIER=$PROVISIONING_PROFILE_SPECIFIER")
  fi
else
  echo "info: DEVELOPMENT_TEAM not set; building locally with ad-hoc App Sandbox signature (set DEVELOPMENT_TEAM and provisioning settings for App Store upload)."
  # An ad-hoc build cannot claim a team-scoped App Group.
  plutil -convert xml1 -o "$STORE_DIR/Local.entitlements" "$PROJ_DIR/Configs/Store.entitlements"
  /usr/libexec/PlistBuddy -c 'Delete :com.apple.security.application-groups' "$STORE_DIR/Local.entitlements"
  XCODE_SETTINGS+=(
    "CODE_SIGN_ENTITLEMENTS=$STORE_DIR/Local.entitlements"
    "CODE_SIGN_STYLE=Manual"
    "CODE_SIGN_IDENTITY=-"
    "DEVELOPMENT_TEAM="
    "PROVISIONING_PROFILE_SPECIFIER="
  )
fi

if [[ "$MODE" == --archive ]]; then
  echo "==> archiving ScreenSwoop Store ($CONFIG) -> $ARCHIVE_PATH"
  rm -rf "$ARCHIVE_PATH"
  xcodebuild \
    -project "$XCODEPROJ" \
    -scheme ScreenSwoopStore \
    -configuration "$CONFIG" \
    -destination "generic/platform=macOS" \
    -derivedDataPath "$DERIVED_DIR" \
    -archivePath "$ARCHIVE_PATH" \
    "${XCODE_SETTINGS[@]}" \
    archive

  # Copy the archived .app to build/store/ScreenSwoop.app for consistent local verification & audit
  ARCHIVED_APP="$ARCHIVE_PATH/Products/Applications/ScreenSwoop.app"
  if [[ -d "$ARCHIVED_APP" ]]; then
    rm -rf "$STORE_DIR/ScreenSwoop.app"
    cp -R "$ARCHIVED_APP" "$STORE_DIR/ScreenSwoop.app"
  fi
  echo "==> done archive: $ARCHIVE_PATH"
  echo "==> archived app: $STORE_DIR/ScreenSwoop.app"
else
  echo "==> building ScreenSwoop Store ($CONFIG)"
  xcodebuild \
    -project "$XCODEPROJ" \
    -scheme ScreenSwoopStore \
    -configuration "$CONFIG" \
    -destination "platform=macOS" \
    -derivedDataPath "$DERIVED_DIR" \
    "${XCODE_SETTINGS[@]}" \
    build

  BUILT_APP="$DERIVED_DIR/Build/Products/$CONFIG/ScreenSwoop.app"
  if [[ ! -d "$BUILT_APP" ]]; then
    echo "error: expected built app at $BUILT_APP" >&2
    exit 1
  fi
  rm -rf "$STORE_DIR/ScreenSwoop.app"
  cp -R "$BUILT_APP" "$STORE_DIR/ScreenSwoop.app"
  echo "==> done: $STORE_DIR/ScreenSwoop.app"
fi
