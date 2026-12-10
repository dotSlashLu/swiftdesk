#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 2 ]]; then
  echo "Usage: bash mobile/verify-rust.sh <libsodium-1.0.18-source-directory> <aarch64-apple-ios|aarch64-apple-ios-sim> [cargo build options]" >&2
  exit 2
fi

source_dir="$(cd "$1" && pwd)"
rust_target="$2"
shift 2
case "$rust_target" in
  aarch64-apple-ios)
    sdk=iphoneos
    clang_target=arm64-apple-ios17.0
    ;;
  aarch64-apple-ios-sim)
    sdk=iphonesimulator
    clang_target=arm64-apple-ios17.0-simulator
    ;;
  *)
    echo "Unsupported iOS target: $rust_target" >&2
    exit 2
    ;;
esac

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
build_dir="$repo_root/build/mobile"
sodium_build="$build_dir/sodium-build/$sdk"
sodium_prefix="$build_dir/sodium/$sdk"
sdk_path="$(xcrun --sdk "$sdk" --show-sdk-path)"
clang="$(xcrun --sdk "$sdk" --find clang)"

# Build the source bundled with libsodium-sys 0.2.7 for this SDK, then use its
# supported SODIUM_LIB_DIR override to select the resulting static archive.
mkdir -p "$sodium_build"
(
  cd "$sodium_build"
  # Distinct Autoconf triplets keep configure from running iOS executables on macOS.
  CC="$clang" CFLAGS="-O2 -target $clang_target -isysroot $sdk_path" \
    "$source_dir/configure" --build=aarch64-apple-darwin --host=aarch64-apple-darwin10 \
    --prefix="$sodium_prefix" --disable-shared --disable-pie --disable-dependency-tracking
  make -j 6 install
)

SODIUM_LIB_DIR="$sodium_prefix/lib" IPHONEOS_DEPLOYMENT_TARGET=17.0 \
  cargo build --locked --manifest-path "$repo_root/core/Cargo.toml" \
  --target-dir "$build_dir/rust" --target "$rust_target" \
  -p base -p hbb_common --features hbb_common/webrtc "$@"
