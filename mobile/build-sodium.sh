#!/usr/bin/env bash
set -euo pipefail

source_dir="$(cd "$1" && pwd)"
sdk="$2"
case "$sdk" in
  iphoneos) clang_target=arm64-apple-ios17.0 ;;
  iphonesimulator) clang_target=arm64-apple-ios17.0-simulator ;;
  *) echo "Unsupported SDK $sdk" >&2; exit 2 ;;
esac

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
prefix="$root/build/mobile/sodium/$sdk"
if [[ -f "$prefix/lib/libsodium.a" ]]; then
  exit 0
fi

build_dir="$root/build/mobile/sodium-build/$sdk"
sdk_path="$(xcrun --sdk "$sdk" --show-sdk-path)"
clang="$(xcrun --sdk "$sdk" --find clang)"
mkdir -p "$build_dir"
cd "$build_dir"
# Distinct Autoconf triplets keep configure from running iOS executables on macOS.
CC="$clang" CFLAGS="-O2 -target $clang_target -isysroot $sdk_path" \
  "$source_dir/configure" --build=aarch64-apple-darwin --host=aarch64-apple-darwin10 \
  --prefix="$prefix" --disable-shared --disable-pie --disable-dependency-tracking
make -j 6 install
