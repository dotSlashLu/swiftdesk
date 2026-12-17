# ScreenSwoop Multi-Channel Distribution Architecture

ScreenSwoop uses a single clean-room Apache-2.0 codebase to produce **three macOS distribution artifacts** across **two distribution channels**, plus the **iOS / iPadOS Mobile client**, with compile-time module isolation enforced by Swift Package Manager and XcodeGen.

## 1. Distribution Artifacts

| Artifact | Channel | App Sandbox | Bundle ID (Default) | Client | Embedded Host | Private APIs |
|---|---|---|---|---|---|---|
| **ScreenSwoop Direct** | Website / GitHub Releases (Developer ID + Notarization) | No (Hardened Runtime) | `xyz.pan1c.remote` | Full | Full Host | Isolated in `SwiftDeskHostFull` |
| **ScreenSwoop Store** | Mac App Store | **Yes** | `xyz.pan1c.remote.store` (configurable) | Full (incl. remote adaptive Retina) | Basic Host (View-only) | **None** |
| **ScreenSwoop Host** | Website / GitHub Releases (Developer ID + Notarization) | No (Hardened Runtime) | `xyz.pan1c.remote.host` | None | Full Host (Menu bar) | Isolated in `SwiftDeskHostFull` |
| **ScreenSwoop Mobile** | iOS / iPadOS App Store | **Yes** | `xyz.pan1c.remote` | Full (incl. remote adaptive Retina) | None | **None** |

## 2. Module Dependency Graph (Compile-Time Isolation)

```mermaid
flowchart TD
    Core["SwiftDeskCore (Public APIs only)"]
    Client["SwiftDeskClient"]
    HostCore["SwiftDeskHostCore (HostRuntime + SwiftDeskHost)"]
    HostBasic["SwiftDeskHostBasic (Public ScreenCaptureKit)"]
    HostFull["SwiftDeskHostFull (CGVirtualDisplay, InputInjector, LockScreen)"]
    HostInt["SwiftDeskHostIntegration (NSWorkspace, SecStaticCode, App Group IPC)"]

    CommonUI["ScreenSwoopCommon (Host UI, Localization, Styles)"]
    ClientUI["SwiftDesk (Client + Shared Workspace UI)"]

    Direct["ScreenSwoop Direct"]
    Store["ScreenSwoop Store (Sandbox)"]
    HostApp["ScreenSwoop Host (Menu Bar)"]
    Mobile["ScreenSwoop Mobile (iOS/iPadOS)"]

    Client --> Core
    HostCore --> Core
    HostBasic --> Core
    HostBasic --> HostCore
    HostFull --> Core
    HostFull --> HostCore
    HostFull --> HostBasic
    HostInt --> Core
    HostInt --> HostCore

    CommonUI --> Core
    CommonUI --> HostCore
    CommonUI --> HostInt
    ClientUI --> CommonUI
    ClientUI --> Client

    Direct --> ClientUI
    Direct --> HostFull

    Store --> ClientUI
    Store --> HostBasic

    HostApp --> CommonUI
    HostApp --> HostFull

    Mobile --> Core
    Mobile --> Client
```

**Hard compile-time guarantees:**
- `ScreenSwoop Store` and `ScreenSwoop Mobile` **never** depend on `SwiftDeskHostFull` or `ScreenSwoopDirect`.
- `ScreenSwoop Host` **never** depends on `SwiftDeskClient`.
- `SwiftDeskCore` creates ephemeral identities in memory using the public [SecIdentityCreate API](https://developer.apple.com/documentation/security/secidentitycreate(_:_:_:)). No keychain is created or queried for session TLS.

## 3. Feature Matrix

| Capability | Direct | Store | Standalone Host |
|---|---|---|---|
| Full remote Client (QUIC + Relay E2EE) | Yes | Yes | No |
| Metal zero-copy rendering | Yes | Yes | No |
| Remote adaptive Retina & HiDPI (connecting to Full Host) | Yes | Yes | No |
| Basic local screen sharing (`ScreenCaptureKit`) | Yes | Yes (view-only) | Yes |
| Local system audio capture | Yes | Yes (degrades to video-only if unavailable) | Yes |
| Local adaptive virtual display (`CGVirtualDisplay`) | Yes | No | Yes |
| Local dynamic resolution & HiDPI | Yes | No | Yes |
| Local keyboard & mouse injection (`CGEvent`) | Yes | No | Yes |
| Local window relocation & restoration (`AXUIElement`) | Yes | No | Yes |
| Local physical display disabling (`CGSConfigureDisplayEnabled`) | Yes | No | Yes |
| Local lock-screen handling & disconnect lock | Yes | No | Yes |
| Clipboard & file transfer | Yes | Text/image clipboard (view-only host) | Yes |
| Self-hosted zero-knowledge Relay | Yes | Yes | Yes |
| App Sandbox | No | Yes | No |
| Hardened Runtime + Developer ID Notarization | Yes | Mac App Store signed | Yes |

## 4. Five-Layer Host Capability Model & Negotiation

`HostCapabilities` (in `SwiftDeskCore`) cleanly separates:
1. **Build capabilities** (`HostEdition`: `.full`, `.basic`, `.synthetic`)
2. **OS / environment availability** (runtime checks for `CGVirtualDisplay`, `CGSConfigureDisplayEnabled`, `SACLockScreenImmediate` with graceful fallback to physical displays if future macOS drops them)
3. **User-granted permissions** (`HostPermissionState`: Screen Recording, Accessibility, PostEvent)
4. **User-configured policy** (`HostPolicy`: per-feature toggles)
5. **Negotiated session capabilities** (intersected with client's `SessionPreferences` and returned in `ServerAuthResult.hostCapabilities` and `SessionPreferences.hostCapabilities`, optional for backward compatibility)

The host server (`SwiftDeskHost`) is always the authoritative enforcement point:
- Basic Host rejects `viewportResize` with `accepted = false`.
- Read-only / Basic Host drops all inbound `RemoteInputEvent` messages.
- Unauthorized clipboard and bulk file transfers are dropped on the server.
- macOS Client and Mobile Client both update their UI directly from `ConnectedSessionInfo.hostCapabilities`.

## 5. Bundle ID, Identity & Data Isolation Strategy

- **Shared per-Mac identity & host credentials**: All three team-signed macOS apps share the App Group `<TeamID>.screenswoop`: one `device-identity.key` (0600) for the Mac's Device ID, plus a shared `UserDefaults` domain for host credentials and network settings (permanent password, password mode, permissions, relay/direct/LAN settings). `incomingEnabled` stays per-app so Store ↔ Host handoff semantics are unchanged. One device identity means saved remote favorites, Bonjour filtering, and Relay registration stay stable no matter which app is hosting.
- **Direct** (`xyz.pan1c.remote`): Keeps its log path, `UserDefaults`, Keychain service `xyz.pan1c.remote.connection`, and macOS TCC grants unchanged; host settings live in the shared App Group domain.
- **Store** (`xyz.pan1c.remote.store`, overridable via `STORE_BUNDLE_ID`): Runs inside its App Sandbox container (`~/Library/Containers/<bundle-id>/Data/...`) with isolated Keychain service `xyz.pan1c.remote.store.connection`. Using `.store` by default allows Direct and Store to coexist cleanly on the same Mac. If Mac + iOS Universal Purchase is enabled in App Store Connect later, `STORE_BUNDLE_ID=xyz.pan1c.remote` can be supplied at archive time.
- **Standalone Host** (`xyz.pan1c.remote.host`, overridable via `HOST_BUNDLE_ID`): Keeps its own logs, permissions, and TCC grants, while joining the same App Group identity and shared host settings. Ad-hoc builds without the App Group entitlement use a per-app fallback identity and settings file.
- **Relay collision safety**: `HostOwnershipCoordinator.evaluateOwnership` blocks any second trusted host that is already sharing (Direct, Standalone Host, or Store Basic, on the same or a different port), all hosts — including Store Basic — acquire the same exclusive App Group `host-lease.lock` so concurrent starts serialize, Store ↔ Host handoff serializes Basic vs Full, and the Relay replaces an existing registration when the same verified `device_id` reconnects. Ad-hoc builds without the App Group fall back to `full-host.lock` / per-app locks. Private keys remain 0600 inside the protected App Group container and are never written to world-readable locations.

## 6. Commercialization Extension Boundaries

`SwiftDeskCore/Capabilities/DistributionChannel.swift` defines minimal, clean extension boundaries without premature payment/account scaffolding:
- `DistributionChannel` (build channel)
- `ProductCapabilities` (channel-level packaging traits)
- `PurchaseEntitlements` (future mobile/managed-relay entitlements; defaults to `.freeAndSelfHosted`)
- `RelayServiceProvider` (`SelfHostedRelayProvider` implemented today; future managed relay plugs in cleanly)

Local direct QUIC connections and self-hosted Relays never depend on accounts, subscriptions, or commercial entitlements.
