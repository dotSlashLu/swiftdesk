#!/usr/bin/env bash
# Run a local, signed sandbox-to-host status exchange with no screen capture.
set -euo pipefail
cd "$(dirname "$0")/.."
IDENTITY="${CODESIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F '"' '/Developer ID Application:/ && !id {id=$2} END {print id}')}"
: "${IDENTITY:?Set CODESIGN_IDENTITY to a team signing identity}"
SIGN_FLAGS=(--timestamp=none)
source scripts/sign-distribution.sh
mkdir -p build
BUILD_DIR="$(mktemp -d "$PWD/build/status-test.XXXXXXXX")"
trap 'rm -r "$BUILD_DIR"' EXIT
package=Packages/SwiftDeskKit
swift build --package-path "$package" --target SwiftDeskHostIntegration
products="$(swift build --package-path "$package" --show-bin-path)"
objects=()
for module in SwiftDeskCore SwiftDeskHostCore SwiftDeskHostIntegration; do
  if [[ -f "$products/$module.o" ]]; then
    objects+=("$products/$module.o")
  else
    objects+=("$products/$module.build/"*.swift.o)
  fi
done
swiftc -parse-as-library -I "$products" scripts/HostStatusProbe.swift "${objects[@]}" -o "$BUILD_DIR/Probe"
for kind in Host Store; do
  APP="$BUILD_DIR/$kind.app"
  mkdir -p "$APP/Contents/MacOS"
  cp "$BUILD_DIR/Probe" "$APP/Contents/MacOS/Probe"
  plist="$APP/Contents/Info.plist"
  plutil -create xml1 "$plist"
  plutil -insert CFBundleIdentifier -string "xyz.pan1c.screenswoopchecks.$(echo "$kind" | tr '[:upper:]' '[:lower:]')" "$plist"
  plutil -insert CFBundleExecutable -string Probe "$plist"
  plutil -insert CFBundlePackageType -string APPL "$plist"
  plutil -insert LSBackgroundOnly -bool true "$plist"
  sign_distribution_app "app/Configs/$kind.entitlements"
done
"$BUILD_DIR/Host.app/Contents/MacOS/Probe" &
pid=$!
"$BUILD_DIR/Store.app/Contents/MacOS/Probe" "$pid"
wait "$pid"
