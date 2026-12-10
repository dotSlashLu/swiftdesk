# SwiftDesk mobile client feasibility

`SwiftDeskMobileProbe` drives a synthetic remote frame from a native iOS keyboard. Tap **Notes** near the bottom of the frame. The system keyboard opens and the canvas moves the field into view at its current scale. Use **Tab** above the keyboard to change fields and **Keyboard** to dismiss it.

## Run the iPad checks

From the repository root, generate the Xcode project and select an available iPad simulator. The project uses XcodeGen and an iOS 17 deployment target.

```sh
mkdir -p build/mobile
xcodegen generate --spec mobile/project.yml --project build/mobile
xcrun simctl list devices available
xcodebuild -project build/mobile/SwiftDeskMobileProbe.xcodeproj \
  -scheme SwiftDeskMobileProbe -destination 'platform=iOS Simulator,id=IPAD_UDID' \
  -derivedDataPath build/mobile/DerivedData -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO test
```

The tests use the on-screen keys to check entry, backspace, focus changes, and viewport restoration. Select the Simplified Chinese Pinyin keyboard in its Chinese input mode for the candidate selection test. That test checks that `ni` stays on the iPad and selecting `你` updates the mock field.

## Build the shared Rust modules

Install `aarch64-apple-ios` and `aarch64-apple-ios-sim` for the Rust toolchain used for the probe. The repository lockfile selects `libsodium-sys` 0.2.7. Pass the `libsodium` subdirectory from that package's Cargo registry source, or a libsodium 1.0.18 source distribution.

```sh
bash mobile/verify-rust.sh /path/to/libsodium aarch64-apple-ios-sim
bash mobile/verify-rust.sh /path/to/libsodium aarch64-apple-ios
```

The script builds a static libsodium archive for the selected SDK and passes it to the shared `base` and `hbb_common` build with WebRTC enabled. Artifacts go under `build/mobile`.

The keyboard probe uses synthetic focus and video data. The remaining integration check is to build and link the Rust remote-session client, obtain a frame from an authenticated SwiftDesk session, and drive keyboard avoidance from the Mac host's accessibility geometry.
