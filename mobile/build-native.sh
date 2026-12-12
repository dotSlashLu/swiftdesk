#!/usr/bin/env bash
set -euo pipefail

sdk="${1:-iphonesimulator}"
case "$sdk" in
  iphonesimulator)
    rust_target=aarch64-apple-ios-sim
    clang_target=arm64-apple-ios17.0-simulator
    ;;
  iphoneos)
    rust_target=aarch64-apple-ios
    clang_target=arm64-apple-ios17.0
    ;;
  *) echo "Usage: bash mobile/build-native.sh [iphonesimulator|iphoneos]" >&2; exit 2 ;;
esac
if [[ $# -gt 0 ]]; then shift; fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
build_dir="$root/build/mobile"
native_dir="$build_dir/native"
mkdir -p "$native_dir"

sodium_dir="$build_dir/sodium/$sdk/lib"
if [[ ! -f "$sodium_dir/libsodium.a" ]]; then
  shopt -s nullglob
  sodium_sources=("${CARGO_HOME:-$HOME/.cargo}"/registry/src/*/libsodium-sys-0.2.7/libsodium)
  if [[ ${#sodium_sources[@]} -eq 0 ]]; then
    cargo fetch --locked --target "$rust_target" --manifest-path "$root/core/Cargo.toml"
    sodium_sources=("${CARGO_HOME:-$HOME/.cargo}"/registry/src/*/libsodium-sys-0.2.7/libsodium)
  fi
  bash "$root/mobile/build-sodium.sh" "${sodium_sources[0]}" "$sdk"
fi

vpx_release=1.15.2
vpx_sha=26fcd3db88045dee380e581862a6ef106f49b74b6396ee95c2993a260b4636aa
vpx_archive="$native_dir/libvpx-$vpx_release.tar.gz"
vpx_source="$native_dir/libvpx-$vpx_release"
vpx_build="$native_dir/vp9-$vpx_release-$sdk"
if [[ ! -d "$vpx_source" ]]; then
  if [[ ! -f "$vpx_archive" ]]; then
    curl --fail --silent --show-error --location \
      "https://codeload.github.com/webmproject/libvpx/tar.gz/refs/tags/v$vpx_release" \
      --output "$vpx_archive.part"
    mv "$vpx_archive.part" "$vpx_archive"
  fi
  printf '%s  %s\n' "$vpx_sha" "$vpx_archive" | shasum -a 256 -c
  tar -xzf "$vpx_archive" -C "$native_dir"
fi

if [[ ! -f "$vpx_build/libvpx.a" ]]; then
  sdk_path="$(xcrun --sdk "$sdk" --show-sdk-path)"
  clang="$(xcrun --sdk "$sdk" --find clang)"
  clang_flags="-target $clang_target -isysroot $sdk_path"
  mkdir -p "$vpx_build"
  (
    cd "$vpx_build"
    CC="$clang" LD="$clang" LDFLAGS="$clang_flags" "$vpx_source/configure" \
      --target=generic-gnu --disable-examples --disable-tools --disable-docs --disable-unit-tests \
      --disable-webm-io --disable-libyuv --disable-vp8 --disable-vp9-encoder \
      --size-limit=8192x8192 --extra-cflags="$clang_flags"
    make -j 6 libvpx.a
  )
fi

SODIUM_LIB_DIR="$sodium_dir" IPHONEOS_DEPLOYMENT_TARGET=17.0 \
  SWIFTDESK_VPX_INCLUDE="$vpx_source" SWIFTDESK_VPX_LIB="$vpx_build" \
  cargo build --locked --manifest-path "$root/core/Cargo.toml" -p swiftdesk-mobile-client \
  --target-dir "$build_dir/rust" --target "$rust_target" --profile mobile -j 6 "$@"

native_product="$build_dir/native-client/$sdk"
mkdir -p "$native_product"
cp "$build_dir/rust/$rust_target/mobile/libswiftdesk_mobile_client.a" "$native_product/"
