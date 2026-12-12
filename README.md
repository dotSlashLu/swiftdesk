# SwiftDesk

SwiftDesk is a native remote desktop app built on a trimmed RustDesk core. The macOS app
hosts and views remote sessions and can resize a virtual display to fit the viewer. The
[iPhone and iPad preview](mobile/README.md) connects to a Mac over Direct IP.

## Architecture

- `app/` — SwiftUI app. It never links Rust and never speaks the RustDesk wire protocol.
- `core/` — Rust core derived from RustDesk. It serves the host side and runs remote sessions,
  and exposes a local JSON + video-frame protocol over
  `~/Library/Application Support/SwiftDesk/core.sock`.
- `mobile/` — SwiftUI and UIKit viewer for iPhone and iPad. It links a standalone Rust client
  in `core/libs/mobile_client/` for the wire protocol and VP9 decoding.

## Scope

- macOS screen capture, input, clipboard, audio and file transfer.
- The macOS `CGVirtualDisplay` path: a controller asks for a display sized to its content area,
  and the host creates one, so the remote image matches the viewer's aspect ratio.
- Remote session, port forwarding and camera paths used by the RustDesk protocol.

### Removed RustDesk components

- Windows, Linux, Android and iOS host platform code and services.
- Flutter, Sciter and the plugin/UI bridge layers.
- Whiteboard, text chat and the remote terminal. Their protocol fields stay reserved.

## Build

Install the native codec dependencies from Homebrew.

```sh
brew install aom libvpx libyuv opus
make build                # Release app at build/SwiftDesk.app
make build PROFILE=debug  # Debug app
open build/SwiftDesk.app
make package              # Signed release DMG in build/
```

`make package` verifies the app and disk image signatures. Set `CODESIGN_IDENTITY`
to select a signing certificate from your keychain.

The core uses the macOS screen-recording and accessibility permissions granted to the app.
For a UI-only smoke test without a second machine or screen-recording permission, start a
session with peer ID `mock`; it streams a synthetic test pattern and follows
`session.viewport` requests.

For lock-screen keyboard setup, read [the helper guide](docs/login-helper.md).
It includes installation, read-only diagnostics, automated tests and the
remaining manual lock/unlock checks.

## Connect and remember Macs

The Connect workspace has a quick connection form and a local Saved Macs list.
Add a device by ID or address, give it a familiar name, star it, or search by
name, ID or address.
Successful connections can be remembered automatically. Each saved Mac retains
its own relay preference and last connection time. Existing last-used IDs migrate
once; removing a saved Mac does not restore it on the next launch. This list
stores device metadata, not passwords, and does not claim to detect online status.

For direct connections, enable **Settings → Network → Direct IP Access** on the
remote Mac and click **Apply**. The Connect form accepts an IP address at the
default TCP port `21118`, or an explicit address such as `192.168.1.10:21120` or
`mac.example.com:21118`. Direct connections reach the host over a network such
as a LAN or VPN, bypassing the ID server and relay. The host requires a
connection password.

## Set up this Mac as a host

Open **This Mac** to see service status separately from the access it actually has.
The same live controls are available in **Settings → Permissions**.

| Capability | Access to grant | Without it |
| --- | --- | --- |
| Show this Mac's screen | Screen Recording | No remote picture; connecting to other Macs still works. |
| Click, type and control apps | Accessibility and event-posting access | Screen sharing is view-only. |
| Type at the lock or login screen | Optional signed login helper and its separate keyboard permission | Unlocked desktop access is unaffected. |

The app does not request all permissions on startup or request Input Monitoring
for the native viewer. Each setup section explains its purpose, the effect of
skipping it, the System Settings steps, and its current runtime status. Clicking
Allow starts only that capability's request. A request is never treated as a grant.
Checks run when returning to the app and periodically while the setup is visible.
Failed checks and core disconnection clear readiness instead of retaining an old
Allowed label.

If macOS offers **Quit & Reopen**, follow its prompt. Setup location and pending
permission are saved. If a permission is enabled but not active in the running
core, **Restart Host Service…** restarts the core and reconnects the UI; remote
connections end, while saved Macs remain. The helper has its own restart action.
For optional helper installation and lock-screen limitations, see
[the helper guide](docs/login-helper.md).

## Remote system shortcuts

With the remote desktop focused, place the pointer over the remote image to use
shortcuts such as `Control+Space` for input sources and `Command+Space` for
Spotlight on the remote Mac. Its keyboard shortcut settings determine the action.
Moving the pointer off the image lets new system shortcuts go to the local Mac.

If needed, open **Session Controls → Allow Remote System Shortcuts…** and grant
SwiftDesk event access in **System Settings → Privacy & Security** on the local Mac.
If macOS asks you to quit and reopen SwiftDesk, follow its prompt.

## Adaptive remote screen

Remote sessions default to **Fit to window**. The host resizes the same virtual
display in place, including between landscape and portrait, so desktop identity
and capture subscriptions survive window changes. The CLI host services its native
main run loop to receive display configuration updates across lock and unlock.
While locked, the latest requested size is deferred until unlock. Choosing a
physical display keeps that display's original aspect ratio.

In **Session Controls → Resolution**, choose from five presets between
**Larger Text** and **More Space**. Higher presets let the remote desktop fit
more on screen while following the window's aspect ratio. The panel shows the
resolution of the current video stream. Your choice is saved and can also be
changed under **Settings → General → Adaptive Resolution**.

If an adaptive request fails, the viewer keeps a visible error and a **Retry**
action. **Session Controls → Fit to Window Again** resends the current size.
A frame from the previous screen does not clear an adaptive error, and a late
failure from an older resize does not override a newer successful request.

For a real authenticated loopback check on an unlocked host:

```sh
python3 scripts/test-adaptive-resize.py --allow-display-changes
```

This temporarily changes the host display layout and checks acknowledged video
frames at five sizes plus rapid resize requests. It sends no input events and
does not save captured pixels or connection passwords.

### UI previews

The executable's `--screenshot-home`, `--screenshot-host`,
`--screenshot-permissions`, and `--screenshot-settings` modes render deterministic
views using preview data. Add `--snapshot-dark`, `--snapshot-compact`,
`--snapshot-empty`, `--snapshot-view-only`, or `--snapshot-ready` to cover key
states, and `--snapshot-output /absolute/path.png` to choose the output. Preview
mode does not start a core, change grants, install helpers, or save example hosts.
