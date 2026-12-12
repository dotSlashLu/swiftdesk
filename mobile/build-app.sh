#!/usr/bin/env bash
set -euo pipefail

sdk="${1:-iphonesimulator}"
case "$sdk" in
  iphonesimulator)
    destination='generic/platform=iOS Simulator'
    signing=(CODE_SIGNING_ALLOWED=NO)
    ;;
  iphoneos)
    destination='generic/platform=iOS'
    signing=()
    ;;
  *) echo "Usage: bash mobile/build-app.sh [iphonesimulator|iphoneos] [Xcode build settings]" >&2; exit 2 ;;
esac
if [[ $# -gt 0 ]]; then shift; fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
output="$root/build/mobile"
bash mobile/build-native.sh "$sdk"
xcodegen generate --spec mobile/client.yml --project "$output"
xcodebuild -project "$output/SwiftDeskMobile.xcodeproj" -scheme SwiftDesk -configuration Release \
  -destination "$destination" -derivedDataPath "$output/ClientDerivedData" \
  ${signing[@]+"${signing[@]}"} "$@" build
