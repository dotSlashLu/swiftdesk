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
    ;;
  aarch64-apple-ios-sim)
    sdk=iphonesimulator
    ;;
  *)
    echo "Unsupported iOS target: $rust_target" >&2
    exit 2
    ;;
esac

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
build_dir="$repo_root/build/mobile"
sodium_prefix="$build_dir/sodium/$sdk"
bash "$repo_root/mobile/build-sodium.sh" "$source_dir" "$sdk"

SODIUM_LIB_DIR="$sodium_prefix/lib" IPHONEOS_DEPLOYMENT_TARGET=17.0 \
  cargo build --locked --manifest-path "$repo_root/core/Cargo.toml" \
  --target-dir "$build_dir/rust" --target "$rust_target" \
  -p base -p hbb_common --features hbb_common/webrtc "$@"
