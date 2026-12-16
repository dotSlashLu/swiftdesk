#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 1 ]]; then
  echo "Usage: bash mobile/test-client.sh IPAD_SIMULATOR_UDID" >&2
  exit 2
fi
device="$1"
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
output="$root/build/mobile"
mkdir -p "$output"
[[ -f "$output/native-client/iphonesimulator/libswiftdesk_mobile_client.a" ]] ||
  bash mobile/build-native.sh iphonesimulator

font=/System/Library/Fonts/Supplemental/Arial.ttf
layout="drawbox=x=0:y=0:w=1200:h=50:color=0x28374F:t=fill"
layout+=",drawtext=fontfile=$font:text=ScreenSwoop Test Mac:x=28:y=16:fontsize=18:fontcolor=white"
layout+=",drawbox=x=64:y=92:w=1072:h=620:color=0x192436:t=fill"
layout+=",drawtext=fontfile=$font:text=Session Notes:x=104:y=142:fontsize=47:fontcolor=white"
layout+=",drawtext=fontfile=$font:text=Tap the field to write on the remote desktop.:x=104:y=212:fontsize=24:fontcolor=0xAABCD2"
layout+=",drawtext=fontfile=$font:text=Notes:x=104:y=580:fontsize=22:fontcolor=0xAABCD2"
layout+=",drawbox=x=104:y=616:w=992:h=66:color=0x36E6BA:t=fill"
for stage in before after; do
  if [[ "$stage" == before ]]; then content="Your notes"; else content=123; fi
  ffmpeg -hide_banner -loglevel error -y -f lavfi -i color=c=0x0F1727:s=1200x750:d=1 \
    -vf "$layout,drawtext=fontfile=$font:text=$content:x=144:y=637:fontsize=24:fontcolor=0x102A37" \
    -frames:v 1 -c:v libvpx-vp9 -pix_fmt yuv420p -f ivf "$output/test-$stage.ivf"
done

cargo build --offline --locked --manifest-path core/Cargo.toml --target-dir "$output/rust" \
  -p swiftdesk-mobile-client --example ui_test_peer
xcodegen generate --spec mobile/client.yml --project "$root/build"
"$output/rust/debug/examples/ui_test_peer" "$output/test-before.ivf" "$output/test-after.ivf" > "$output/client-test-peer.log" 2>&1 &
peer=$!
trap 'kill "$peer" 2>/dev/null || true' EXIT
for attempt in {1..30}; do
  if rg -q '^Ready$' "$output/client-test-peer.log"; then break; fi
  kill -0 "$peer"
  sleep 0.1
done
xcodebuild -project "$root/build/ScreenSwoopMobile.xcodeproj" -scheme ScreenSwoop -configuration Release \
  -destination "platform=iOS Simulator,id=$device" -derivedDataPath "$output/ClientDerivedData" \
  -resultBundlePath "$output/ScreenSwoopMobile-$(date +%Y%m%d-%H%M%S).xcresult" \
  -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO test
wait "$peer"
cat "$output/client-test-peer.log"
