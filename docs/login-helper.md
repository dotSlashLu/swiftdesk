# macOS lock-screen keyboard helper

The Swift viewer sends macOS virtual keycodes, complete modifier snapshots and
both key-down and key-up events. The RPC adapter selects RustDesk `Map` mode.
The headless core routes raw events synchronously on its input receiver thread,
before any AppKit main-queue dispatch. It does not run an AppKit main loop, so
deferring these events to that queue would silently prevent all injection.
Unlocked input uses the local Quartz backend. When the host is locked, lacks
input permission, or has no foreground GUI context, it selects the session
helper. Once selected, that route remains until disconnect so a key held across
unlock keeps the same state table.

The helper posts **raw Quartz keyboard events** with an explicit private event
source and explicit flags. It does not generate or retain a login password.
It cannot guarantee that the login window consumes a posted event.

## Build and install on the controlled Mac

```sh
scripts/build-app.sh
sudo scripts/install-login-helper.sh "$PWD/build/SwiftDesk.app"
scripts/install-login-helper.sh --check
```

The installer stages a root-owned, signed core executable at
`/Library/PrivilegedHelperTools/com.swiftdesk.loginhelper` and installs
`/Library/LaunchAgents/com.swiftdesk.loginhelper.plist`. It loads live Aqua
sessions and an existing LoginWindow domain; future sessions load the plist at
login. It does not install a system LaunchDaemon, restart the Mac, or change its
lock state. The controller and controlled Mac both need the new Swift/core build.
Restart the SwiftDesk app/core normally before trying a new connection; an
already running core continues using its old code.

On the unlocked host, open **This Mac → Lock-screen keyboard** (also available
in **Settings → Permissions**). Choose **Set Up Helper…** to review what it
installs, then **Install Helper…**. macOS asks for administrator approval; the
app uses the same signed installer shown above. Installing is optional and
does not grant keyboard permission automatically.

Once installed, choose **Allow Keyboard Input…**. The current desktop session's
helper asks macOS for permission to post keyboard events. Approve it in System
Settings and return to SwiftDesk; the app checks again automatically. **Allowed**
means the installed helper's permission check passed. **Not reachable** means
it could not be verified in the current session, even if its files are installed.
Use **Helper maintenance → Reinstall Helper…** after an ad-hoc rebuild or to
update an older helper that cannot request permission in the app.

Use **Open Settings…** to manage access manually. In macOS 27.0–27.2
choose **Privacy & Security → Device Control and Data Access**. On earlier
releases choose **Accessibility**. In macOS 27.3 the permissions split, and the
keyboard permission is under **System & App Protection Override**. Where the
pane offers a file picker, use Command-Shift-G to add
`/Library/PrivilegedHelperTools/com.swiftdesk.loginhelper`.

If the running helper still reports that it needs permission after you enable
it in System Settings, choose **Restart Helper** under its setup steps or
**Helper maintenance**, then **Check again**. This restarts only the current
desktop session's helper. The equivalent terminal commands are:

```sh
launchctl kickstart -k "gui/$(id -u)/com.swiftdesk.loginhelper"
scripts/install-login-helper.sh --check
```

Use `helper.status.accessibility` and `helper.status.post_event_access` in the
diagnostic output to check the running agent. The separate `injector` object
describes the diagnostic command, which may have different permissions. A
successful temporary test does not grant access to the installed helper;
always rerun `--check` against the installed process after installation.

The helper and core authenticate each other using code-signing requirements.
An ad-hoc rebuild changes that requirement: rebuild the app and reinstall the
helper together. A running client with an older ad-hoc signature is rejected.
A stable signing identity avoids changing requirements on every rebuild.

## Diagnostics without typing or locking

```sh
build/SwiftDesk.app/Contents/MacOS/swiftdesk-core --login-helper-diagnose
scripts/install-login-helper.sh --check
log show --last 10m --style compact --predicate 'subsystem == "com.swiftdesk.input"'
```

Diagnostics report the process UID, audit session, graphical/console state,
lock state, Accessibility/PostEvent checks, protocol ACK and event count. They
construct sample events for inspection but **never post them**. `ready: true`
means that a foreground helper is reachable and its permission preflight
passes; it is not proof of successful password entry. Exit status is nonzero
when that readiness check fails. An ACK for a key means only "posted to Quartz".
Logs contain state and failure metadata, not keycodes or password text.

Each session has its own socket:
`/tmp/swiftdesk-input-<uid>-<audit-session>/keyboard.sock`. A file lock prevents
a duplicate helper from removing a live socket. Both sides authenticate the
kernel's socket peer audit token. A root LoginWindow helper can accept signed
user cores; an Aqua helper accepts its own user or root. Only a helper whose
current session is on the console can be selected, and it checks again before
posting each key.

Input uses one persistent connection with request IDs and ACKs. Events are
serialized; status-only connections cannot reset another connection's keys.
Disconnect and graceful shutdown release held keys. After a lost ACK, a key is
not automatically replayed, because that could duplicate a password character.
If the helper is unavailable, the host attempts the same raw event locally and
logs the degraded route and its permission/session status.

## Automated checks

```sh
cargo test --manifest-path core/Cargo.toml --lib login_helper -- --test-threads=1
cargo test --manifest-path core/Cargo.toml --lib rpc::input::tests
cargo test --manifest-path core/Cargo.toml --lib mac_dispatch_tests
swift test --package-path app
python3 scripts/test-login-helper.py build/SwiftDesk.app/Contents/MacOS/swiftdesk-core
python3 scripts/test-login-helper.py --launchd build/SwiftDesk.app/Contents/MacOS/swiftdesk-core
```

Run the native checks from a GUI login session, with the shell allowed to access
WindowServer. A sandbox or SSH/system context may prevent Quartz event-source
creation. The Python integration test launches its own temporary helper,
checks signed-core status handshakes, rejects a foreign executable, verifies
that duplicate startup preserves the socket, and terminates its own helper.
It sends **no input events**. It requires that this session not already have a
helper running; use `--login-helper-diagnose` to inspect an installed one instead.
The `--launchd` variant temporarily loads an Aqua LaunchAgent in the current
user's GUI domain, verifies the responding helper's PID and audit session,
checks its input permission preflight, and unloads the job. This tests launchd's
actual execution context and TCC attribution without sudo or typing. It also
requires that no helper already serve this session. It can run while the
current user's screen is locked; a passing preflight does not establish that
the password field received an event or that the installed helper has permission.
The unit tests use a recording backend for injection and inspect native event
properties without posting them.

## Remaining manual acceptance check

When someone can operate the controlled Mac, test an existing user's ordinary
lock screen first: connect using the new client, focus the password field,
check lowercase/uppercase/digits/symbols, Backspace, and Return with the user's
own password. Also check disconnect while a modifier is held and reconnect.
Then separately test logout/login and fast user switching. FileVault preboot
unlock is a different environment from the running macOS login window.
