# ScreenSwoop · 随屏

ScreenSwoop is a clean-room, Apple-native remote desktop app for macOS, iPhone, and iPad — built from scratch with **Swift, Metal, VideoToolbox, ScreenCaptureKit, AudioToolbox, CryptoKit, and Network.framework QUIC**, with **zero third-party runtime dependencies** and licensed under **Apache-2.0**.

## Multi-Channel Distribution Architecture

ScreenSwoop builds **three macOS products** plus **iOS / iPadOS Mobile** from one repository with strict compile-time module isolation:

- **ScreenSwoop Direct** (`build/direct/ScreenSwoop.app`): Complete Client + Full Host (adaptive Retina virtual displays, remote keyboard/mouse injection, window relocation, lock-screen handling, audio, clipboard, file transfer), Developer ID signed & Apple notarized.
- **ScreenSwoop Store** (`build/store/ScreenSwoop.app` / `ScreenSwoopStore.xcarchive`): Mac App Store edition running in **App Sandbox** with 100% Apple public APIs — full remote Client (including remote adaptive Retina when connecting to a Full Host) + built-in view-only Basic Host (`ScreenCaptureKit`), and single-window management of an independently installed ScreenSwoop Host.
- **ScreenSwoop Host** (`build/host/ScreenSwoop Host.app`): Standalone menu bar Full Host (Developer ID signed & Apple notarized) that runs independently with its own process and permissions, while sharing the Mac's Device ID and host credentials with ScreenSwoop through the team-scoped App Group.
- **ScreenSwoop Mobile** (`mobile/`): iOS 17+ / iPadOS 17+ SwiftUI + Metal viewer (depends only on `SwiftDeskCore` + `SwiftDeskClient`).

### Modular Core (`Packages/SwiftDeskKit`)

- `SwiftDeskCore` — Protocol, wire codec, Ed25519 + TLS 1.3 security, QUIC & zero-knowledge Relay transport, hardware VideoToolbox/AudioToolbox codecs, Metal renderer, and capability models (100% public APIs).
- `SwiftDeskClient` — Client session engine with true remote capability negotiation.
- `SwiftDeskHostCore` — Runtime-agnostic host session server (`SwiftDeskHost`) with authoritative server-side capability enforcement and `HostRuntime` protocols.
- `SwiftDeskHostBasic` — App Sandbox-safe public `ScreenCaptureKit` host runtime (view-only sharing).
- `SwiftDeskHostFull` — Full macOS host (`CGVirtualDisplay`, `CGSConfigureDisplayEnabled`, `WindowRelocator`, `InputInjector`, `LockScreenController`, `CursorMonitor`). Compile-time excluded from Store and Mobile.
- `SwiftDeskHostIntegration` — Public app discovery (`NSWorkspace`), code-signature verification (`SecStaticCode`), read-only App Group status, authenticated Store-to-Host controls, and host ownership coordination.

See detailed guides in:
- [docs/distribution-architecture.md](docs/distribution-architecture.md)
- [docs/build-and-release.md](docs/build-and-release.md)
- [docs/app-store-compliance.md](docs/app-store-compliance.md)
- [docs/host-integration.md](docs/host-integration.md)

## Build (Zero Third-Party Runtime Dependencies)

### macOS

```sh
# Direct (default backward-compatible targets)
make build                 # alias for make build-direct -> build/direct/ScreenSwoop.app (symlinked at build/ScreenSwoop.app)
make build PROFILE=debug   # Debug Direct build
make package               # alias for make package-direct -> signed DMG in build/direct/
make notarize              # alias for make notarize-direct -> notarized DMG in build/direct/

# Mac App Store (App Sandbox + XcodeGen + xcodebuild)
make build-store           # -> build/store/ScreenSwoop.app
make archive-store         # -> build/store/ScreenSwoopStore.xcarchive
make audit-store           # automated private-API, dependency, entitlement & sandbox audit

# Standalone Full Host (menu bar app)
make build-host            # -> build/host/ScreenSwoop Host.app
make package-host          # -> signed DMG in build/host/
make notarize-host         # -> notarized DMG in build/host/

# Run all SwiftDeskKit + macOS app tests
make test
```

For an instant local smoke test without a second Mac or Screen Recording permission, connect to peer `mock`: ScreenSwoop launches an in-process synthetic QUIC loopback host and streams real hardware-encoded HEVC video + AAC-ELD audio through the full Metal pipeline.

### iOS & iPadOS

```sh
bash mobile/build-app.sh iphonesimulator
bash mobile/build-app.sh iphoneos
```

## Connecting to Your Mac

- **Local Network (Bonjour)**: Off by default. Enable local network discovery on both devices to find nearby Macs and connect over QUIC.
- **Direct IP / Tailscale / VPN**: Enter a Mac's IP address, hostname, or MagicDNS name (default UDP QUIC port `24800`, or `host:port`).
- **[ScreenSwoop Relay](relay/README.md)**: Configure the same server and access token on both devices, then connect using the Mac’s device ID. Use WSS for internet connections.

## Adaptive Remote Screen

When connected to a Full Host (Direct or Standalone Host), remote sessions from Direct, Store, and Mobile all support **Fit to window** / **Fit to iPad**: the remote host resizes a macOS `CGVirtualDisplay` in place so desktop windows and capture subscriptions survive orientation and window changes cleanly. When connected to a Basic Host (Store built-in sharing), clients automatically adapt UI controls to physical display view-only mode.

## License

Licensed under the [Apache License, Version 2.0](LICENSE).
