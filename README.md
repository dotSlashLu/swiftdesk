# SwiftDesk

SwiftDesk is a clean-room, Apple-native remote desktop app for macOS, iPhone, and iPad — built from scratch with **Swift, Metal, VideoToolbox, ScreenCaptureKit, AudioToolbox, CryptoKit, and Network.framework QUIC**, with **zero third-party runtime dependencies** and licensed under **Apache-2.0**.

## Architecture

- `Packages/SwiftDeskKit/` — Shared pure-Swift remote desktop engine (macOS 14+ & iOS 17+):
  - **Capture & Audio**: Native macOS `ScreenCaptureKit` (high-FPS `IOSurface` frames + built-in system audio) and `CGVirtualDisplay` adaptive Retina virtual displays.
  - **Codecs & Rendering**: Hardware `VideoToolbox` HEVC/H.264 encode & decode, zero-copy `CVMetalTextureCache` → `Metal` rendering, and `AudioToolbox` AAC-ELD low-latency stereo audio.
  - **Transport & Security**: Multiplexed `NWProtocolQUIC` (separate `.control`, `.video`, and `.audio` streams — zero head-of-line blocking), Bonjour (`_swiftdesk._udp`) zero-config LAN discovery, and mutual `CryptoKit` Ed25519 + TLS 1.3 channel-bound authentication.
- `app/` — Native macOS SwiftUI host & viewer app directly backed by `SwiftDeskKit`.
- `mobile/` — Native iOS & iPadOS SwiftUI + UIKit viewer app directly backed by `SwiftDeskKit` (App Store compatible).

## Build (Zero Homebrew Dependencies)

### macOS

```sh
make build                # Release app at build/SwiftDesk.app
make build PROFILE=debug  # Debug app
open build/SwiftDesk.app
make package              # Signed release DMG in build/
```

Run tests:

```sh
swift test --package-path Packages/SwiftDeskKit
swift test --package-path app
```

For an instant local smoke test without a second Mac or Screen Recording permission, connect to peer `mock`: SwiftDesk launches an in-process synthetic QUIC loopback host and streams real hardware-encoded HEVC video + AAC-ELD audio through the full Metal pipeline.

### iOS & iPadOS

```sh
bash mobile/build-app.sh iphonesimulator
bash mobile/build-app.sh iphoneos
```

## Connecting to Your Mac

- **Local Network (Bonjour)**: Off by default. Enable local network discovery on both devices to find nearby Macs and connect over QUIC.
- **Direct IP / Tailscale / VPN**: Enter a Mac's IP address, hostname, or MagicDNS name (default UDP QUIC port `24800`, or `host:port`).
- **Open-Source Relay (Roadmap — Phase 3)**: An optional, open-source, zero-knowledge relay (`relay/`) that anyone can self-host via Docker for internet connections behind strict NATs.

## Adaptive Remote Screen

Remote sessions support **Fit to window** / **Fit to iPad**: the host resizes a macOS `CGVirtualDisplay` in place so desktop windows and capture subscriptions survive orientation and window changes cleanly.

## License

Licensed under the [Apache License, Version 2.0](LICENSE).
