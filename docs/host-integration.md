# Store ↔ Standalone Host Integration & Ownership Coordination

`SwiftDeskHostIntegration` enables ScreenSwoop Direct, ScreenSwoop Store, and ScreenSwoop Host to coexist safely on the same Mac using only public, App Sandbox-compatible Apple APIs.

## 1. Shared lifecycle

`HostServiceController` owns permissions, network settings, startup, shutdown and session state in all three apps. Store and standalone Host start paused until the user enables incoming connections. Direct preserves its existing default. Changing network or relay settings cannot opt a user into sharing.

Host transitions run in sequence. Quitting defers AppKit termination until the server has stopped, display operations have finished and the desktop has been restored. Every host — Store Basic, Direct Full, and Standalone Host — acquires the same exclusive, nonblocking lease at `<TeamID>.screenswoop/host-lease.lock` inside the App Group container before listening, so concurrent starts cannot both pass peer discovery and bind. Ad-hoc builds without the App Group entitlement use `~/Library/Application Support/ScreenSwoop/full-host.lock` for Full hosts and a per-app lock for Basic hosting. The lock file remains in place when the process exits. Ownership ends when the descriptor closes, including on process death. Status discovery is advisory and is never the lock.

## 2. Discovery and local status

- The apps discover companions with NSWorkspace and NSRunningApplication. Opening a companion requires user action and a valid signature with the expected bundle and team identifiers.
- Each team-signed process listens on a Unix domain socket named for its PID inside the macOS App Group `<TeamID>.screenswoop`. Both sides check the kernel-provided peer audit token and the live signing identity. The client also matches the kernel peer PID to the discovered app and the response.
- The server sends one status snapshot, then closes the connection. No commands, passwords, tokens or private keys are exchanged over this socket. The client reads until EOF with a 64 KiB limit and a 350 ms deadline. It rejects stale, malformed or mismatched data.
- `isSharing` indicates listener ownership. For each verified query, a full host checks its own Screen Recording, Accessibility and event posting permissions without prompting. Store shows full sharing only when all three are granted and the host allows keyboard and mouse control. With screen access, it shows view-only sharing if input is disabled or event posting is unavailable. If event posting is allowed but Accessibility is missing, Store flags the missing grant. Missing permission data is shown as unknown.
- The App Group stores the Mac’s identity in `device-identity.key` (0600) and host settings in shared `UserDefaults`. Every app takes an exclusive `flock` on the container directory before creating an identity, then checks again for an existing key. If locking fails, it leaves the key on disk untouched.
- Apps use Darwin notifications, local defaults notifications and periodic checks to pick up changes to passwords, permissions and network settings. An active host restarts its listener when these settings change.
- Network forms save only the fields edited since the form was loaded. The Relay address and token share one defaults entry. Writers take the directory lock, refresh the shared defaults, check the original pair and flush the update before unlocking. On a conflict the app discards the stale submission, reloads the form and applies the latest settings to the running host. If it cannot acquire the lock, the app keeps the draft for retry.
- Missing credentials, an inaccessible socket or an unavailable peer disable live status. Ad-hoc builds cannot verify companion applications. Local sharing still observes the user's preferences and the exclusive host lease.

## 3. Store and standalone handoff

With both apps running, Store manages the verified standalone Host under **Share This Mac**, including when Host is paused. Host hides its settings window and menu while the management channel is available. It restores its own menu when Store exits. If Host is installed but stopped, the user can start it in the background from Store. Starting the process preserves its existing sharing preference.

Management uses a separate `c-<pid>` Unix socket. Only the matching signed Store can send requests to the standalone Host. Both endpoints authenticate the live peer. Each action is bound to a single process and connection with a 1 KiB request limit and a deadline. Commands are never replayed automatically. The supported actions cover incoming connections, permission prompts, temporary password operations, session disconnection, login startup, restart and quit. Host requests its own macOS grants. Store cannot grant them or send general shell, input or display commands.

Status snapshots contain no credentials. Host copies its temporary password locally when requested. Only an explicit reveal can return the active six-character temporary password over the control socket. Store hides it when the app loses focus, the view disappears or 30 seconds elapse.

Each app keeps its own `incomingEnabled` opt-in so the handoff rules above stay intact, but all apps on the Mac share one Device ID and one set of host credentials (permanent password, password mode, permissions, relay/direct/LAN settings) through the App Group.

Enabling incoming connections in Standalone starts a handoff once screen recording and input permissions are ready. Store waits for existing sessions to finish and closes admission atomically before releasing its listener. Standalone waits for verified release and then binds its configured port. Store remembers the pause only after Standalone reports that it is sharing. If Standalone cancels or fails to start, Store resumes its previous listener. A later pause in Standalone does not silently enable Basic sharing.

## 4. Host Ownership & Conflict Matrix

| Scenario | Behavior (`HostOwnershipCoordinator`) |
|---|---|
| Only Direct installed | Direct runs Full Host on configured UDP port (`24800`). |
| Only Store installed | Store provides full Client + optional Basic View-Only Host on demand. |
| Store + Standalone Host (Host active) | Store detects active verified Standalone Host, defers Basic Host startup, and shows live permissions, connections and Host controls in the same window. |
| Store + Standalone Host (Host paused/stopped) | Store can start Host in the background, resume a paused Host or use the built-in view-only mode. |
| Direct active + user launches Standalone Host on same port | Standalone Host detects UDP port collision, defers starting its listener, and displays a clear non-destructive notice (stop Direct sharing first). |
| Direct active + Standalone Host on different port | Only one full Host can share the desktop, even across different ports. |
| Store Basic active + Direct starts (same or different port) | Both apps share one Device ID. `evaluateOwnership` blocks any trusted actively-sharing peer regardless of channel or port, so Direct defers with a conflict notice instead of starting a second host that would fight over the Relay registration. Stop sharing in Store first. |
| Store Basic and Direct start concurrently (different ports) | Both race for the same App Group `host-lease.lock`; exactly one acquires the exclusive lease, the other reports that another ScreenSwoop host is using this Mac. |
| Standalone Host quits or crashes while Store is open | The peer monitor clears peer status and Store returns to standalone Share This Mac state. |
| Active remote session in progress | The switch waits until the final viewer disconnects. |
