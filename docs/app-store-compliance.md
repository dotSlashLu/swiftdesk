# Mac App Store Compliance & App Review Notes

## 1. Guideline Mapping

- **2.4.5 (Mac Apps & App Sandbox)**:
  - `ScreenSwoop Store` runs strictly inside macOS App Sandbox with minimal entitlements (`com.apple.security.app-sandbox`, `com.apple.security.network.client`, `com.apple.security.network.server`, and a team-scoped `com.apple.security.application-groups` entitlement for local status plus the shared on-device Device ID and host settings in team-signed builds).
  - Self-contained single `.app` bundle with all `.lproj` localizations and assets inside `Contents/Resources`.
  - Never installs files in shared locations, never spawns `/bin/sh` or external helper processes, never requests root privileges, and never auto-launches at login without explicit user opt-in via `SMAppService.mainApp`.
- **2.5.1 (Public APIs Only)**:
  - Compile-time target isolation guarantees `SwiftDeskHostFull` is never built or linked into `ScreenSwoop Store` or `ScreenSwoop Mobile`.
  - `SwiftDeskCore`, `SwiftDeskClient`, `SwiftDeskHostCore`, `SwiftDeskHostBasic`, and `SwiftDeskHostIntegration` contain zero private frameworks (`SkyLight`, `login.framework`), zero `CGVirtualDisplay`, zero `CGSConfigureDisplayEnabled`, zero `SACLockScreenImmediate`, and zero `dlopen`/`dlsym`/`NSClassFromString`/`NSSelectorFromString`.
- **2.5.2 (No Downloaded / Dynamic Executable Code)**:
  - The Store app never downloads, extracts, installs, or dynamically loads plugins, dylibs, or executable helpers. Library Validation remains enabled.
- **4.2.3 (Standalone Value)**:
  - `ScreenSwoop Store` works completely standalone immediately after installation:
    1. Full-featured remote desktop Client (QUIC + E2EE Relay + Metal hardware decode + remote adaptive Retina when connecting to a capable host).
    2. Built-in public-API Basic Host (`ScreenCaptureKit` + `VideoToolbox` + `Network.framework`) providing real view-only screen sharing with optional audio and clipboard sync.
    3. Built-in local `mock` loopback peer for instant self-testing without needing a second Mac.
- **4.2.7 (Remote Desktop Clients)**:
  - Connects exclusively to user-owned Macs over user-authorized LAN/VPN QUIC or a user-configured self-hosted zero-knowledge Relay.
  - All remote software executes entirely on the remote host Mac; the client displays rendered video and forwards input only when authorized by the host.
  - No storefront UI, no third-party software catalog, and no external purchase flows.

## 2. Automated Audit (`make audit-store`)

`scripts/audit-store.sh` inspects:
1. SwiftPM (`swift package dump-package`) and XcodeGen (`app/project.yml`, `mobile/client.yml`) dependency graphs for zero `SwiftDeskHostFull` leakage.
2. `Info.plist` validity (`plutil -lint`) and `LSApplicationCategoryType`.
3. `codesign --verify --deep --strict` and verified App Sandbox entitlements (rejecting any forbidden entitlements such as `disable-library-validation` or temporary sandbox exceptions).
4. `otool -L` across every Mach-O binary inside the `.app` bundle (zero `PrivateFrameworks`).
5. `nm` + `strings` + source scan for private symbols, Full Host classes, `_dlopen`, and `/bin/sh`.
6. Bundle cleanliness (no unexpected nested helpers, plugins, or XPC bundles).

> **Important**: Passing `make audit-store` is an automated engineering defense, not a guarantee of Apple App Review approval.

## 3. Known Limitations & Review Risks

- **App Sandbox Basic Host is View-Only**: macOS App Sandbox blocks `CGEvent.post(tap: .cghidEventTap)` and `AXUIElement` cross-app control, and Mac App Store disallows `CGVirtualDisplay`. Store's built-in host therefore transparently advertises and enforces read-only screen sharing.
- **System Shortcut Interception (`CGEventTap`) Disabled in Store**: Store's client disables local global `CGEventTap` interception (so macOS system shortcuts like `⌘Space` remain local), while standard in-window keyboard shortcuts continue to work normally.
- **External Host Mention (Guideline 2.4.5 / 2.5.2 / 4.2.3)**: Store never forces installation of ScreenSwoop Host, never downloads it, and never renders a broken or gated UI without it. The "Learn More…" link in Share This Mac points to documentation explaining the standalone host option; reviewers should be made aware of this transparently via App Review Notes.
- **ScreenCaptureKit Audio in Sandbox**: System audio capture via `ScreenCaptureKit` requires the user to grant Screen & System Audio Recording permission in macOS System Settings. If unavailable, `PublicScreenCaptureSource` degrades cleanly to video-only sharing.

## 4. App Review Notes (English Draft)

```text
Dear Apple App Review Team,

Thank you for reviewing ScreenSwoop.

Overview:
ScreenSwoop is an open-source (Apache-2.0), Apple-native remote desktop application built with Swift, Metal, VideoToolbox, AudioToolbox, ScreenCaptureKit, CryptoKit, and Network.framework QUIC. It connects exclusively to user-owned Macs (Guideline 4.2.7).

Standalone Functionality (Mac App Store Version):
1. Remote Desktop Client: Connects directly over LAN/VPN (QUIC) or via a user's self-hosted relay to any user-owned Mac running ScreenSwoop. Supports hardware HEVC/H.264 decoding, Metal rendering, audio playback, clipboard sync, and remote display selection/adaptive resolution when supported by the remote host.
2. Built-in Basic Screen Sharing (View-Only Host): Using only public ScreenCaptureKit, VideoToolbox, and Network.framework APIs inside App Sandbox, users can share this Mac's screen in view-only mode (with optional audio and clipboard sync) after granting standard macOS Screen Recording permission.

Quick Testing Without a Second Mac:
1. Open ScreenSwoop and choose "Control another Mac" (or open the Connect tab).
2. Enter "mock" in the Device ID / IP address field and click Connect.
3. ScreenSwoop starts an in-process synthetic QUIC loopback stream and displays live hardware-encoded HEVC video and audio through the full Metal pipeline, demonstrating client connectivity, session controls, and display resizing with zero external setup.

Relationship with Optional Standalone "ScreenSwoop Host":
Because Mac App Store sandboxing and public APIs do not permit global input injection or virtual display creation on the local Mac, users who additionally want full incoming keyboard/mouse control on a host Mac may independently install our separate, Developer ID-signed and notarized "ScreenSwoop Host" application outside the Mac App Store.
- ScreenSwoop (Mac App Store) does NOT require ScreenSwoop Host, does NOT download or install it, and does NOT load external code or plugins.
- If the user has independently installed ScreenSwoop Host, ScreenSwoop uses only public NSWorkspace and Security.framework (SecStaticCode) APIs to detect whether the verified app is running, reads a status snapshot over a Unix socket in our App Group after checking the live code signatures on both ends, and provides an "Open ScreenSwoop Host" button so the user can manage it directly.
- ScreenSwoop never executes commands through ScreenSwoop Host and never delegates sandbox-restricted operations to it. So that the same Mac presents one Device ID whether sharing is handled by Store's built-in Basic Host or by ScreenSwoop Host, the two apps (when signed by the same team) share only the on-device Device ID and host configuration — permanent connection password, password mode, permission toggles, and relay/direct-connection settings — inside the team-scoped App Group container. Both apps remain self-contained, the incoming-connections toggle stays per-app, and Store's sandbox-restricted operations are unaffected.

Thank you!
```

## 5. Manual Verification Checklist (Before Submission)

- [ ] Launch `build/store/ScreenSwoop.app` on a clean macOS 14+ user account and verify App Sandbox container creation (`~/Library/Containers/<bundle-id>/Data`).
- [ ] Connect to `mock` peer from Store app; verify live Metal video, audio, and Session Controls.
- [ ] Grant Screen Recording permission to Store app in System Settings, enable "Allow incoming connections", and connect from another Mac or iPad; verify view-only sharing works and input events/virtual display resize are cleanly rejected/disabled.
- [ ] Connect from Store app to a second Mac running ScreenSwoop Direct or Standalone Host; verify full remote control and adaptive Retina `Fit to window` work end-to-end.
- [ ] Launch Standalone Host (`build/host/ScreenSwoop Host.app`) alongside Store with both signed by the same team. Verify both show the same Device ID and share the permanent password/host settings. Enable incoming connections in Host and verify Store detects it, avoids UDP port 24800 conflict, displays verified live status, and opens Host Settings when clicked.
- [ ] Test Standalone Host Launch at Login toggle (`SMAppService.mainApp`) and verify menu bar persistence after closing settings window.
- [ ] Test Direct (`build/direct/ScreenSwoop.app`) upgrade over an existing Direct install; verify existing Device ID, Saved Macs, Keychain passwords, and virtual display restoration after session disconnect.
- [ ] Archive Store with real `Apple Distribution` certificate & Provisioning Profile via `make archive-store` and run Xcode Organizer "Validate App".
