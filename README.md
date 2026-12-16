# ScreenSwoop · 随屏

ScreenSwoop is a clean-room, Apple-native remote desktop app for macOS, iPhone, and iPad — built from scratch with **Swift, Metal, VideoToolbox, ScreenCaptureKit, AudioToolbox, CryptoKit, and Network.framework QUIC**, with **zero third-party runtime dependencies** and licensed under **Apache-2.0**.

## Architecture

- `Packages/SwiftDeskKit/` — Shared pure-Swift remote desktop engine (macOS 14+ & iOS 17+):
  - **Capture & Audio**: Native macOS `ScreenCaptureKit` (high-FPS `IOSurface` frames + built-in system audio) and `CGVirtualDisplay` adaptive Retina virtual displays.
  - **Codecs & Rendering**: Hardware `VideoToolbox` HEVC/H.264 encode & decode, zero-copy `CVMetalTextureCache` → `Metal` rendering, and `AudioToolbox` AAC-ELD low-latency stereo audio.
  - **Transport & Security**: Multiplexed `NWProtocolQUIC` (separate control, video, audio and bulk streams), Bonjour (`_swiftdesk._udp`) zero-config LAN discovery, and mutual `CryptoKit` Ed25519 + TLS 1.3 channel-bound authentication.
- `app/` — Native macOS SwiftUI host & viewer app directly backed by `SwiftDeskKit`.
- `mobile/` — Native iOS & iPadOS SwiftUI + UIKit viewer app directly backed by `SwiftDeskKit` (App Store compatible).

## Build (Zero Homebrew Dependencies)

### macOS

```sh
make build                # Release app at build/ScreenSwoop.app
make build PROFILE=debug  # Debug app
open build/ScreenSwoop.app
make package              # Signed release DMG in build/
```

Run tests:

```sh
swift test --package-path Packages/SwiftDeskKit
swift test --package-path app
```

For an instant local smoke test without a second Mac or Screen Recording permission, connect to peer `mock`: ScreenSwoop launches an in-process synthetic QUIC loopback host and streams real hardware-encoded HEVC video + AAC-ELD audio through the full Metal pipeline.

#### macOS distribution outside the App Store

Install a [Developer ID Application signing identity](https://developer.apple.com/help/account/certificates/create-developer-id-certificates/) (certificate and private key). Save your [Apple notarization credentials](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow/) in Keychain once. Use your Apple Account, Developer Team ID, and an [app-specific password](https://support.apple.com/en-us/102654) when prompted.

```sh
xcrun notarytool store-credentials SwiftDesk
make notarize
```

`make notarize` signs ScreenSwoop with the hardened runtime and a secure timestamp, submits the signed DMG to Apple, and writes `build/ScreenSwoop-*-notarized-*.dmg` after attaching and validating the ticket. Use `NOTARY_PROFILE` to select a different Keychain profile and `CODESIGN_IDENTITY` to select a signing identity when several are available.

### iOS & iPadOS

```sh
bash mobile/build-app.sh iphonesimulator
bash mobile/build-app.sh iphoneos
```

## Connecting to Your Mac

- **Local Network (Bonjour)**: Off by default. Enable local network discovery on both devices to find nearby Macs and connect over QUIC.
- **Direct IP / Tailscale / VPN**: Enter a Mac's IP address, hostname, or MagicDNS name (default UDP QUIC port `24800`, or `host:port`).
- **[ScreenSwoop Relay](relay/README.md)**: Configure the same server and access token on both devices, then connect using the Mac’s device ID. Use WSS for internet connections.

## Session controls

The selected quality and frame rate are ceilings. The host reduces quality and then FPS on video queue drops, prolonged sends or increased round-trip time. Recovery takes one step per four stable seconds.

On macOS, allow clipboard and file transfer on the host and enable file sync in the viewer. Copy files in Finder and paste in the remote window, or drag files into the window to paste in the focused remote app. Remote Command-C also returns files to the viewer. Transfers accept up to 256 regular files with distinct names and 16 GiB per batch. Folders and symlinks are excluded. Each batch is staged in a private temporary directory and published to the clipboard after SHA-256 verification.

## Adaptive Remote Screen

Remote sessions support **Fit to window** / **Fit to iPad**: the host resizes a macOS `CGVirtualDisplay` in place so desktop windows and capture subscriptions survive orientation and window changes cleanly.

## License

Licensed under the [Apache License, Version 2.0](LICENSE).
