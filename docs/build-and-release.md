# Building, Packaging, Archiving, and Releasing ScreenSwoop

All macOS build outputs use isolated subdirectories under `build/` so artifacts never overwrite each other:
- `build/direct/` — ScreenSwoop Direct `.app` and signed/notarized DMGs (`build/ScreenSwoop.app` symlink preserved for backward compatibility)
- `build/store/` — Generated `ScreenSwoopStore.xcodeproj`, `ScreenSwoop.app`, and `ScreenSwoopStore.xcarchive`
- `build/host/` — Standalone `ScreenSwoop Host.app` and signed/notarized DMGs
- `build/mobile/` — iOS / iPadOS `ScreenSwoopMobile` DerivedData

No signing identities, Team IDs, Provisioning Profiles, passwords, or notarization credentials are hardcoded anywhere in the repository.

## 1. Quick Commands

```sh
# Run all SwiftDeskKit + macOS app unit & integration tests
make test

# Build individual macOS products (Release by default; pass PROFILE=debug for Debug)
make build-direct          # alias: make build
make build-store
make build-host

# Formal Mac App Store archive (xcodebuild archive)
make archive-store

# Run automated Mac App Store compliance audit on build/store/ScreenSwoop.app
make audit-store

# Package signed DMGs (requires Developer ID / signing cert in Keychain)
make package-direct        # alias: make package
make package-host

# Sign with Hardened Runtime, notarize with Apple, staple, and verify
make notarize-direct       # alias: make notarize
make notarize-host

# Build iOS / iPadOS Release
bash mobile/build-app.sh iphonesimulator
bash mobile/build-app.sh iphoneos
```

## 2. ScreenSwoop Direct (Developer ID + Notarization)

1. Install a **Developer ID Application** certificate in Keychain.
2. Store notarization credentials once:
   ```sh
   xcrun notarytool store-credentials SwiftDesk
   ```
3. Build, package, and notarize:
   ```sh
   make notarize-direct
   # Optional overrides:
   CODESIGN_IDENTITY="Developer ID Application: ..." NOTARY_PROFILE=SwiftDesk VERSION=0.2.0 make notarize-direct
   ```
Outputs: `build/direct/ScreenSwoop-Direct-<version>-<arch>-notarized-<build>.dmg`.

## 3. ScreenSwoop Host (Standalone Menu Bar App — Developer ID + Notarization)

Uses the exact same signing and notarization pipeline with independent Bundle ID (`xyz.pan1c.remote.host`, `LSUIElement = true`):

```sh
make build-host
make package-host
make notarize-host
```
Outputs:
- `build/host/ScreenSwoop Host.app`
- `build/host/ScreenSwoop-Host-<version>-<arch>-notarized-<build>.dmg`

Users install by dragging `ScreenSwoop Host.app` into `/Applications` and uninstall simply by quitting from the menu bar and moving `ScreenSwoop Host.app` to Trash.

## 4. ScreenSwoop Store (Mac App Store — App Sandbox + Xcode Archive)

Generated cleanly from `app/project.yml` via XcodeGen (requiring zero committed `.xcodeproj` noise).

### Local Verification Build (No Distribution Certificate Required)

```sh
make build-store
make archive-store
make audit-store
```

When `DEVELOPMENT_TEAM` is not set, `scripts/build-store.sh` performs a local ad-hoc App Sandbox signed build/archive so CI and contributors can build, launch inside a real macOS App Sandbox container, and run `make audit-store`.

### Signed local integration test

Run `scripts/test-host-status.sh` with a Developer ID Application signing identity to test a sandboxed Store client and a separate signed Host status and control service. This test uses temporary bundles and synthetic status. It does not start a remote session, require screen recording or contact the notary service. Override the signing identity with `CODESIGN_IDENTITY`.

The three signed products share the macOS [team-prefixed App Group](https://developer.apple.com/documentation/xcode/accessing-app-group-containers) `<TeamID>.screenswoop` for status and authenticated Host controls, the shared per-Mac device identity (`device-identity.key`), and shared host credentials/network settings. Direct and Host derive the team from their signing identity. The Store target uses `DEVELOPMENT_TEAM`. Ad-hoc builds omit the group and use a per-app fallback identity and settings file. Their embedded client and host functions remain available.

### Formal Mac App Store Archive (With Provisioning Profile & Distribution Certificate)

Supply your signing parameters via environment variables:

```sh
DEVELOPMENT_TEAM="YOURTEAMID" \
STORE_BUNDLE_ID="xyz.pan1c.remote.store" \
CODE_SIGN_STYLE="Manual" \
CODE_SIGN_IDENTITY="Apple Distribution" \
PROVISIONING_PROFILE_SPECIFIER="ScreenSwoop Mac App Store" \
VERSION="0.1.0" \
BUILD_NUMBER="10" \
make archive-store
```

Then validate `build/store/ScreenSwoopStore.xcarchive` in Xcode Organizer or via `xcrun altool` / `xcodebuild -exportArchive` before submitting. Always run `make audit-store` against the archived `.app` prior to upload.
