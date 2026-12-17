import AppKit
import SwiftUI

/// Holds the newest decoded frame and delivers it directly to the Metal renderer.
/// Avoids publishing every frame through SwiftUI state so 60–120 Hz video never
/// triggers view-tree diffing or `updateNSView`.
final class FrameSink {
    private(set) var seq: UInt32 = 0
    private(set) var latest: VideoFrame?
    var onDirectFrame: ((VideoFrame?) -> Void)?

    func push(_ frame: VideoFrame) {
        latest = frame
        seq = frame.seq
        onDirectFrame?(frame)
    }

    func clear() {
        latest = nil
        seq = 0
        onDirectFrame?(nil)
    }

    static func desktopOrigin(for frame: VideoFrame, displays: [PeerDisplay], selectedDisplay: Int?) -> CGPoint? {
        guard frame.width > 0, frame.height > 0 else { return nil }
        if let display = displays.first(where: { $0.id == frame.display }),
           selectedDisplay == nil || selectedDisplay == frame.display {
            if frame.displayName.isEmpty || frame.displayName == display.name {
                return CGPoint(x: display.x, y: display.y)
            }
        }
        // SwiftDeskKit normalizes pointer events relative to the streamed frame bounds,
        // so fall back to (0, 0) if the display list was empty (e.g. waking from display sleep)
        // or after switching to an adaptive virtual display.
        return .zero
    }

    func desktopOrigin(displays: [PeerDisplay], selectedDisplay: Int?) -> CGPoint? {
        guard let frame = latest else { return nil }
        return Self.desktopOrigin(for: frame, displays: displays, selectedDisplay: selectedDisplay)
    }
}

struct ContentView: View {
    private enum DisplaySelection: Hashable {
        case adaptive
        case primary
        case physical(UInt32)
    }

    private struct FrameFormat: Equatable {
        let width: Int
        let height: Int
        let display: Int
    }

    private struct ViewportRequest: Equatable {
        let size: CGSize
        let hidpi: RetinaSharpness
        let scalePct: Int
        let physicalWidth: Int
        let physicalHeight: Int
    }

    @EnvironmentObject private var core: CoreClient
    @EnvironmentObject private var hosts: SavedHosts
    @EnvironmentObject private var access: HostAccess
    @EnvironmentObject private var windowChrome: WindowChromeState
    @StateObject private var topBar = SessionTopBarController()
    @StateObject private var clipboard = ClipboardBridge()
    @State private var frames = FrameSink()
    @State private var cursors = CursorSink()
    @State private var frameFormat: FrameFormat?
    @AppStorage("homePage") private var homePage = HomePage.connect
    @AppStorage(OnboardingPolicy.storageKey) private var onboardingCompleted = false
    @AppStorage("peerID") private var previousPeerID = ""
    @State private var peerID = ""
    @State private var password = ""
    @State private var forceRelay = false
    @AppStorage("rememberConnections") private var rememberHost = true
    @State private var connectionRelay = false
    @State private var showsSessionControls = false
    @State private var remoteViewSize: CGSize = .zero
    @State private var viewportTask: Task<Void, Never>?
    @State private var requestedViewport: ViewportRequest?
    @AppStorage(AdaptiveResolution.storageKey) private var adaptiveResolution = AdaptiveResolution.defaultPreset
    @AppStorage(RetinaSharpness.storageKey) private var retinaSharpness = RetinaSharpness.auto
    @AppStorage(StreamImageQuality.storageKey) private var imageQuality = StreamImageQuality.balanced
    @AppStorage(RemoteAudioPreference.storageKey) private var defaultRemoteAudioEnabled = RemoteAudioPreference.defaultValue
    @AppStorage(ClipboardSyncMode.storageKey) private var defaultClipboardMode = ClipboardSyncMode.defaultValue
    @AppStorage(ClipboardFileSyncPreference.storageKey) private var defaultClipboardFileSync = ClipboardFileSyncPreference.defaultValue
    /// 0 means Auto (match local display refresh rate, up to 120 Hz on ProMotion).
    @AppStorage("targetFrameRate") private var targetFrameRate = 0
    @State private var selfTestStarted = false
    @State private var selectedDisplay: DisplaySelection = .adaptive
    @State private var systemShortcutsCaptured = SystemShortcutCaptureAccess.canAttemptEventTap
    @Environment(\.displayScale) private var displayScale
    @Environment(\.l10n) private var l10n

    private var showsDesktop: Bool { frameFormat != nil && core.sessionID != nil }

    private var showsWelcome: Bool {
        !CommandLine.arguments.contains("--local-test")
            && OnboardingPolicy.shouldShow(
                completed: onboardingCompleted,
                hasSavedHosts: !hosts.hosts.isEmpty,
                previousPeerID: previousPeerID,
                hostReadyForControl: access.snapshot?.readyForControl == true
            )
    }

    private var sessionTitle: String {
        let host = core.peerHostname.isEmpty ? core.peerID : core.peerHostname
        guard let display = core.displays.first(where: { $0.id == core.remoteDisplayState?.current }),
              core.displays.count > 1 else { return host }
        let title = display.isVirtual ? l10n("Fit to window") : display.isPrimary ? l10n("Main physical display") : display.name
        return "\(host) · \(title)"
    }

    private var waitingForSession: Bool {
        !core.passwordRequested && core.connectionState != "error" && core.connectionState != "failed" && core.hasRemoteSession
    }

    var body: some View {
        GeometryReader { geometry in
            Group {
                if showsDesktop, let sessionID = core.sessionID {
                    RemoteDesktopView(
                        frames: frames,
                        cursors: cursors,
                        displays: core.displays,
                        selectedDisplay: core.remoteDisplayState?.current,
                        acceptsKeyboardInput: core.sessionReady && core.remoteInputAllowed && !showsSessionControls,
                        isTopBarVisible: topBar.isVisible,
                        onTopTriggerZoneChange: { hovering in
                            topBar.setTriggerZoneHover(hovering)
                        },
                        onCanvasInteraction: {
                            topBar.dismissImmediatelyIfUnpinned()
                        },
                        onFocusChange: { focused in
                            clipboard.setWindowFocused(focused)
                        },
                        onWillPaste: {
                            clipboard.prepareForRemotePaste()
                        },
                        onDropFiles: { clipboard.dropFiles($0) },
                        onPasteAsKeystrokes: {
                            clipboard.pasteLocalTextAsKeystrokes()
                        },
                        onSystemShortcutCaptureChange: { captured in
                            systemShortcutsCaptured = captured
                        },
                        onInput: { event in
                            guard core.sessionID == sessionID, core.sessionReady else { return false }
                            return core.sendInput(event)
                        },
                        topBar: {
                            VStack(spacing: 6) {
                                SessionTopBar(
                                    controller: topBar,
                                    hostTitle: sessionTitle,
                                    connectionHelp: l10n.message(core.connectionMessage),
                                    isSessionReady: core.sessionReady,
                                    isFullScreen: windowChrome.isFullScreen,
                                    remoteInputAllowed: core.remoteInputAllowed,
                                    remoteAudioAllowed: core.remoteAudioAllowed,
                                    sessionAudioEnabled: core.sessionAudioEnabled,
                                    audioTitle: audioToolbarTitle,
                                    audioHelp: audioToolbarHelp,
                                    hasAlert: core.lastError != nil || core.displayError != nil,
                                    showsSessionControls: $showsSessionControls,
                                    onToggleAudio: { core.setSessionAudioEnabled(!core.sessionAudioEnabled) },
                                    onCloseWindow: { windowChrome.closeWindow() },
                                    onMinimize: { windowChrome.minimize() },
                                    onToggleFullScreen: { windowChrome.toggleFullScreen() },
                                    onDisconnect: { core.closeSession() },
                                    popoverContent: { sessionControls }
                                )
                                clipboardHUD
                            }
                            .environment(\.l10n, l10n)
                            .tint(DeskStyle.accent)
                        },
                        leadingOverlay: {
                            if selectedDisplay == .adaptive, core.displayError != nil {
                                HStack(spacing: 10) {
                                    Label(l10n("Couldn’t fit the remote screen"), systemImage: "exclamationmark.circle")
                                    Button(l10n("Retry")) { retryViewport() }
                                        .disabled(core.remoteDisplayState?.screenLocked == true)
                                }
                                .font(DeskStyle.detail).padding(10).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                                .padding(12)
                                .environment(\.l10n, l10n)
                            }
                        }
                    )
                    .id(sessionID)
                } else if showsWelcome {
                    WelcomeView { choice in
                        handleOnboardingChoice(choice)
                    }
                } else {
                    HomeView(
                        page: $homePage,
                        waitingForSession: waitingForSession,
                        peerID: $peerID,
                        password: $password,
                        forceRelay: $forceRelay,
                        rememberHost: $rememberHost,
                        connect: beginConnection
                    )
                }
            }
            .onChange(of: geometry.size, initial: true) { _, size in
                remoteViewSize = size
                requestViewport()
            }
        }
        .frame(minWidth: showsDesktop ? 380 : 800, minHeight: showsDesktop ? 260 : 560)
        .ignoresSafeArea(.all, edges: showsDesktop ? .all : [])
        .toolbarBackground(showsDesktop ? .hidden : .automatic, for: .windowToolbar)
        .toolbar { windowControls }
        .onChange(of: showsDesktop, initial: true) { _, connected in
            windowChrome.isImmersive = connected
            if connected {
                topBar.peek()
            } else {
                topBar.reset()
            }
        }
        .onAppear {
            core.onFrame = { frame in
                frames.push(frame)
                let format = FrameFormat(width: frame.width, height: frame.height, display: frame.display)
                if format != frameFormat { frameFormat = format }
                core.noteFrame(width: frame.width, height: frame.height)
            }
            core.onCursorData = { data in
                cursors.apply(data: data)
            }
            core.onCursorID = { id in
                cursors.select(id: id)
            }
            core.onSessionClosed = {
                clipboard.detach()
                frames.clear()
                cursors.reset()
                frameFormat = nil
                showsSessionControls = false
                resetViewportRequest()
                selectedDisplay = .adaptive
            }
            core.onConnected = {
                resetViewportRequest()
                core.setFPS(effectiveTargetFPS())
                core.setImageQuality(imageQuality)
                clipboard.attach(to: core)
                if core.peerSupportsAdaptiveDisplay {
                    selectedDisplay = .adaptive
                    requestViewport(immediate: true)
                } else {
                    selectedDisplay = .primary
                }
            }
            if peerID.isEmpty { peerID = previousPeerID }
            if let host = hosts.host(for: peerID) { forceRelay = host.forceRelay }
            if !onboardingCompleted, (!hosts.hosts.isEmpty || !previousPeerID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                onboardingCompleted = true
            }
            if !core.isPreview { core.connect() }
            if !core.isPreview { access.refresh() }
            #if DEBUG
            if CommandLine.arguments.contains("--local-test") {
                runLocalSelfTest()
            }
            #endif
        }
        .onDisappear {
            resetViewportRequest()
            clipboard.detach()
            core.onFrame = nil
            core.onCursorData = nil
            core.onCursorID = nil
            core.onConnected = nil
            core.onSessionClosed = nil
        }
        .onChange(of: adaptiveResolution) { _, _ in
            requestViewport(immediate: true)
        }
        .onChange(of: retinaSharpness) { _, _ in
            requestViewport(immediate: true)
        }
        .onChange(of: imageQuality) { _, quality in
            if core.sessionReady { core.setImageQuality(quality) }
        }
        .onChange(of: targetFrameRate) { _, _ in
            if core.sessionReady { core.setFPS(effectiveTargetFPS()) }
        }
        .onChange(of: core.connected) { _, connected in
            if connected { access.refresh() } else { access.disconnected() }
        }
        .onChange(of: access.snapshot) { _, snapshot in
            if !onboardingCompleted, snapshot?.readyForControl == true {
                onboardingCompleted = true
            }
        }
        .onChange(of: core.sessionReady) { _, ready in
            if ready { rememberConnection() }
        }
        .onChange(of: core.peerHostname) { _, _ in
            if core.sessionReady { rememberConnection() }
        }
        .onChange(of: core.peerSupportsAdaptiveDisplay) { _, supported in
            if supported {
                retryViewport()
            } else if selectedDisplay == .adaptive {
                selectedDisplay = .primary
            }
        }
        .onChange(of: core.displayError) { _, error in
            // A failed request is eligible for the next resize or an explicit retry.
            if error != nil { requestedViewport = nil }
        }
        .onChange(of: displayScale) { _, _ in requestViewport() }
        .onChange(of: selectedDisplay) { _, selection in
            resetViewportRequest()
            guard core.sessionReady else { return }
            switch selection {
            case .adaptive: requestViewport(immediate: true)
            case .primary: core.useRemotePhysicalDisplay()
            case .physical(let id): core.useRemotePhysicalDisplay(id)
            }
        }
    }

    private func handleOnboardingChoice(_ choice: OnboardingChoice) {
        onboardingCompleted = true
        switch choice {
        case .connectOnly:
            homePage = .connect
            core.setIncomingEnabled(false)
        case .shareThisMac:
            homePage = .host
            core.setIncomingEnabled(true)
            access.expanded = .screenRecording
        case .both:
            homePage = .connect
        }
    }

    private func beginConnection() {
        let id = SavedHosts.normalize(peerID)
        guard !id.isEmpty, core.connected else { return }
        peerID = id
        connectionRelay = forceRelay
        if core.sessionID != nil { core.closeSession() }
        core.startSession(
            peer: id,
            password: password,
            rememberPassword: rememberHost,
            useSavedPassword: rememberHost || hosts.host(for: id) != nil,
            forceRelay: forceRelay,
            audioEnabled: defaultRemoteAudioEnabled,
            clipboardMode: defaultClipboardMode,
            fileCopyPaste: defaultClipboardFileSync,
            imageQuality: imageQuality,
            targetFPS: effectiveTargetFPS()
        )
    }

    private func rememberConnection() {
        password = ""
        guard rememberHost || hosts.host(for: core.peerID) != nil else { return }
        previousPeerID = core.peerID
        hosts.recordConnection(id: core.peerID, hostname: core.peerHostname, forceRelay: connectionRelay)
    }

    @ToolbarContentBuilder
    private var windowControls: some ToolbarContent {
        if !showsDesktop, !showsWelcome {
            ToolbarItem(placement: .principal) {
                Text(l10n(homePage == .connect ? "Connect" : "Share This Mac"))
                    .font(DeskStyle.body.weight(.medium)).foregroundStyle(.secondary)
            }
        }
    }

    private var sessionControls: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(l10n("Session Controls")).font(DeskStyle.sectionTitle)

            VStack(alignment: .leading, spacing: 8) {
                Picker(l10n("Remote display"), selection: $selectedDisplay) {
                    if core.peerSupportsAdaptiveDisplay {
                        Text(l10n("Fit to window")).tag(DisplaySelection.adaptive)
                    }
                    Text(l10n("Main physical display")).tag(DisplaySelection.primary)
                    if core.peerSupportsDisplaySwitching {
                        ForEach(core.displays) { display in
                            if !display.isVirtual && !display.isPrimary {
                                Text("\(display.name) · \(display.width) × \(display.height)")
                                    .tag(DisplaySelection.physical(display.displayID))
                            }
                        }
                    }
                }
                .disabled(!core.sessionReady || core.remoteDisplayState?.screenLocked == true)

                if !core.peerSupportsAdaptiveDisplay {
                    Label(l10n("Adaptive display is not supported by this host."), systemImage: "display")
                        .font(DeskStyle.detail)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let format = frameFormat {
                    let isRetina = core.displays.contains { $0.id == format.display && $0.scale > 1.5 }
                    let resolutionText = isRetina
                        ? l10n("%@ × %@ px · Retina", String(format.width), String(format.height))
                        : "\(format.width) × \(format.height) px"
                    LabeledContent(l10n("Resolution"), value: resolutionText)
                        .monospacedDigit()
                }
                if selectedDisplay == .adaptive, core.peerSupportsAdaptiveDisplay {
                    AdaptiveResolutionPicker(selection: $adaptiveResolution)
                        .disabled(!core.sessionReady || !core.remoteInputAllowed)

                    if core.peerSupportsHiDPI {
                        Picker(l10n("Retina HiDPI"), selection: $retinaSharpness) {
                            ForEach(RetinaSharpness.allCases) { mode in
                                Text(l10n(mode.title)).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .disabled(!core.sessionReady || !core.remoteInputAllowed || core.remoteDisplayState?.screenLocked == true)
                        .help(l10n("Automatically uses crisp 2× Retina rendering on Retina screens when bandwidth and host load allow."))
                    }

                    Button(l10n("Fit to Window Again")) { retryViewport() }
                        .disabled(!core.sessionReady || core.remoteDisplayState?.screenLocked == true)
                }
                Picker(l10n("Image quality"), selection: $imageQuality) {
                    ForEach(StreamImageQuality.allCases) { quality in
                        Text(l10n(quality.title)).tag(quality)
                    }
                }
                .disabled(!core.sessionReady)

                Picker(l10n("Frame rate"), selection: $targetFrameRate) {
                    Text(l10n("Auto (%@ fps)", String(displayRefreshRate()))).tag(0)
                    Text(l10n("%@ fps", "120")).tag(120)
                    Text(l10n("%@ fps", "60")).tag(60)
                    Text(l10n("%@ fps", "30")).tag(30)
                }
                .disabled(!core.sessionReady)

                Toggle(
                    l10n("Remote audio"),
                    isOn: Binding(
                        get: { core.remoteAudioAllowed && core.sessionAudioEnabled },
                        set: { core.setSessionAudioEnabled($0) }
                    )
                )
                .toggleStyle(.switch)
                .disabled(!core.sessionReady || !core.remoteAudioAllowed)
                if !core.remoteAudioAllowed {
                    Label(l10n("Audio is disabled by the remote Mac."), systemImage: "speaker.slash")
                        .font(DeskStyle.detail)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Picker(
                    l10n("Clipboard"),
                    selection: Binding(
                        get: { core.remoteClipboardAllowed ? core.clipboardMode : .off },
                        set: { mode in
                            defaultClipboardMode = mode
                            core.setSessionClipboard(mode: mode, fileSync: core.clipboardFileSyncEnabled)
                            clipboard.onClipboardModeChanged()
                        }
                    )
                ) {
                    ForEach(ClipboardSyncMode.allCases) { mode in
                        Text(l10n(mode.shortTitle)).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(!core.sessionReady || !core.remoteClipboardAllowed)
                .help(l10n("Auto syncs while this window is focused and skips password-manager secrets."))

                Toggle(
                    l10n("Sync copied files"),
                    isOn: Binding(
                        get: { core.clipboardMode.isEnabled && core.remoteFileTransferAllowed && core.clipboardFileSyncEnabled },
                        set: { enabled in
                            defaultClipboardFileSync = enabled
                            core.setSessionClipboard(mode: core.clipboardMode, fileSync: enabled)
                            clipboard.onClipboardModeChanged()
                        }
                    )
                )
                .toggleStyle(.switch)
                .disabled(!core.sessionReady || !core.clipboardMode.isEnabled || !core.remoteFileTransferAllowed)

                if !core.remoteClipboardAllowed {
                    Label(l10n("Clipboard is disabled by the remote Mac."), systemImage: "doc.on.clipboard")
                        .font(DeskStyle.detail)
                        .foregroundStyle(.secondary)
                } else if !core.remoteFileTransferAllowed {
                    Label(l10n("File transfer is disabled by the remote Mac."), systemImage: "folder.badge.minus")
                        .font(DeskStyle.detail)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 8) {
                    Button {
                        showsSessionControls = false
                        clipboard.sendLocalClipboardNow(allowSensitive: true)
                    } label: {
                        Label(l10n("Send Clipboard"), systemImage: "arrow.up.doc")
                    }
                    .disabled(!core.sessionReady || !core.remoteInputAllowed || !core.remoteClipboardAllowed || !core.clipboardMode.isEnabled)
                    .help(l10n("Push your current local clipboard to the remote Mac immediately"))

                    Button {
                        showsSessionControls = false
                        clipboard.pasteLocalTextAsKeystrokes()
                    } label: {
                        Label(l10n("Type Clipboard"), systemImage: "keyboard")
                    }
                    .disabled(!core.sessionReady || !core.remoteInputAllowed)
                    .help(l10n("Type local clipboard text as keystrokes (⇧⌃⌘V). Works on lock screens and paste-blocked fields."))
                }
            }

            Divider()

            if !core.remoteInputAllowed {
                Label(
                    core.peerHostEdition == .basic
                        ? l10n("View-only session. The remote Mac is using ScreenSwoop’s basic screen sharing.")
                        : l10n("View-only session. On the remote Mac, open Share This Mac and enable Accessibility & input, then reconnect."),
                    systemImage: "hand.raised"
                )
                    .font(DeskStyle.detail).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            } else if core.sessionReady, core.profile.product.supportsSystemShortcutEventTap, !systemShortcutsCaptured {
                VStack(alignment: .leading, spacing: 6) {
                    Text(l10n("System shortcuts like ⌃Space and ⌘Space currently stay on this Mac. Allow access to forward them to the remote Mac."))
                        .font(DeskStyle.detail)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(l10n("Allow Remote System Shortcuts…"), action: requestSystemShortcutAccess)
                        .help(l10n("Open Privacy & Security → %@.", l10n(HostAccess.inputSettingsName)))
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(l10n.message(core.connectionMessage))
                    .fontWeight(.medium)
                if let format = frameFormat {
                    let quality = core.sessionQuality.description(for: format.display, l10n: l10n)
                    if !quality.isEmpty {
                        Text(quality)
                            .font(DeskStyle.detail.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .help(l10n("Codec, decoded frames per second, receive rate and session probe delay"))
                    }
                }
                if core.remoteDisplayState?.deferred == true {
                    Label(l10n("Display changes apply after the host unlocks."), systemImage: "lock")
                        .font(DeskStyle.detail)
                        .foregroundStyle(.secondary)
                } else if core.remoteDisplayState?.screenLocked == true {
                    Label(l10n("Host screen locked"), systemImage: "lock")
                        .font(DeskStyle.detail)
                        .foregroundStyle(.secondary)
                } else if core.remoteDisplayState?.physicalDisplaysDisabled == true {
                    Text(l10n("Physical displays are disabled on the host."))
                        .font(DeskStyle.detail)
                        .foregroundStyle(.secondary)
                }
                if let error = core.lastError, !error.isEmpty {
                    Text(l10n.message(error))
                        .font(DeskStyle.detail)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
                if let error = core.displayError, !error.isEmpty {
                    Text(l10n.message(error)).font(DeskStyle.detail).foregroundStyle(.orange).textSelection(.enabled)
                }
            }
        }
        .padding(16)
        .frame(width: 332)
        .font(DeskStyle.body)
    }

    @ViewBuilder
    private var clipboardHUD: some View {
        if let progress = clipboard.fileProgress, progress.active {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.doc")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(DeskStyle.accent)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(progress.currentFile.isEmpty
                             ? l10n("Copying files from remote Mac…")
                             : progress.currentFile)
                            .font(.system(size: 11.5, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 180, alignment: .leading)
                        Text("\(Int((progress.percent * 100).rounded()))%")
                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    ProgressView(value: progress.percent, total: 1.0)
                        .progressViewStyle(.linear)
                        .frame(width: 210)
                }
                Button {
                    clipboard.cancelActiveFilePaste()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help(l10n("Cancel file copy"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75))
            .shadow(color: .black.opacity(0.24), radius: 10, y: 4)
            .transition(.move(edge: .top).combined(with: .opacity))
        } else if let notice = clipboard.notice {
            HStack(spacing: 8) {
                switch notice {
                case .sensitiveBlocked:
                    Image(systemName: "lock.shield")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.orange)
                    Text(l10n("Protected secret wasn’t synced"))
                        .font(.system(size: 12, weight: .medium))
                    Button(l10n("Send Once")) {
                        clipboard.sendLocalClipboardNow(allowSensitive: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    Button {
                        clipboard.dismissNotice()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                case .oversized(let megabytes):
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.orange)
                    Text(l10n("Clipboard item too large (%@ MB · 16 MB limit)", String(megabytes)))
                        .font(.system(size: 12, weight: .medium))
                case .filesReady:
                    Image(systemName: "doc.on.clipboard")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(DeskStyle.accent)
                    Text(l10n("Files copied on remote Mac · Press ⌘V in Finder"))
                        .font(.system(size: 12, weight: .medium))
                case .filesSent(let count):
                    Image(systemName: "arrow.up.doc")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(DeskStyle.accent)
                    Text(count == 1
                         ? l10n("File ready to paste on remote Mac")
                         : l10n("%@ files ready to paste on remote Mac", String(count)))
                        .font(.system(size: 12, weight: .medium))
                case .sentOnce:
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.green)
                    Text(l10n("Sent to remote clipboard"))
                        .font(.system(size: 12, weight: .medium))
                case .pastedKeystrokes:
                    Image(systemName: "keyboard")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(DeskStyle.accent)
                    Text(l10n("Typed clipboard text"))
                        .font(.system(size: 12, weight: .medium))
                case .filePasteFailed(let message):
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.red)
                    Text(message)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75))
            .shadow(color: .black.opacity(0.24), radius: 10, y: 4)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    private var audioToolbarTitle: String {
        if !core.remoteAudioAllowed { return "Audio Disabled" }
        return core.sessionAudioEnabled ? "Mute Audio" : "Unmute Audio"
    }

    private var audioToolbarHelp: String {
        if !core.remoteAudioAllowed {
            return "Audio is disabled by the remote Mac. Check its access settings under Share This Mac."
        }
        return core.sessionAudioEnabled
            ? "Mute remote audio for this session"
            : "Enable remote audio for this session"
    }

    private func requestSystemShortcutAccess() {
        showsSessionControls = false
        Task { @MainActor in
            let granted = await Task.detached(priority: .userInitiated) {
                SystemShortcutCaptureAccess.requestAccess()
            }.value
            if granted {
                systemShortcutsCaptured = SystemShortcutCaptureAccess.canAttemptEventTap
            } else if let url = URL(string: "x-apple.systempreferences:\(HostAccess.inputSettingsPane)") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    #if DEBUG
    private func runLocalSelfTest() {
        guard !selfTestStarted else { return }
        selfTestStarted = true
        Task { @MainActor in
            for _ in 0..<80 {
                if core.connected && core.status != nil { break }
                try? await Task.sleep(for: .milliseconds(250))
            }
            peerID = "127.0.0.1"
            password = ""
            forceRelay = false
            selectedDisplay = .adaptive
            core.startSession(peer: peerID, password: password, forceRelay: false)

            var waited = 0.0
            while frames.latest == nil && waited < 25 {
                try? await Task.sleep(for: .milliseconds(250))
                waited += 0.25
            }
            try? await Task.sleep(for: .milliseconds(800))

            let cursorBefore = CGEvent(source: nil)?.location ?? .zero
            core.sendInput([
                "type": "mouse_move",
                "x": Int(remoteOrigin.x) + 100,
                "y": Int(remoteOrigin.y) + 100,
            ])
            try? await Task.sleep(for: .milliseconds(600))
            let cursorAfter = CGEvent(source: nil)?.location ?? .zero

            let originX = Int(remoteOrigin.x)
            let originY = Int(remoteOrigin.y)
            core.sendInput([
                "type": "mouse_button", "button": "right", "down": true,
                "x": originX + 200, "y": originY + 200,
            ])
            core.sendInput([
                "type": "mouse_button", "button": "right", "down": false,
                "x": originX + 200, "y": originY + 200,
            ])
            core.sendInput([
                "type": "mouse_button", "button": "left", "down": true,
                "x": originX + 300, "y": originY + 300,
            ])
            core.sendInput([
                "type": "mouse_move", "button": "left", "down": true,
                "x": originX + 500, "y": originY + 300,
            ])
            core.sendInput([
                "type": "mouse_button", "button": "left", "down": false,
                "x": originX + 500, "y": originY + 300,
            ])
            try? await Task.sleep(for: .milliseconds(900))
            if let frame = frames.latest {
                writeFramePNG(frame, to: "/tmp/swiftdesk-selftest-after.png")
            }

            var report = "state=\(core.connectionState)\n"
            report += "cursorBefore=\(cursorBefore.x),\(cursorBefore.y)\n"
            report += "cursorAfter=\(cursorAfter.x),\(cursorAfter.y)\n"
            report += "displayOrigin=\(remoteOrigin.x),\(remoteOrigin.y)\n"
            report += "error=\(core.lastError ?? "nil")\n"
            if let frame = frames.latest {
                report += "frame=\(frame.width)x\(frame.height) stride=\(frame.stride) bytes=\(frame.data.count) seq=\(frame.seq)\n"
                writeFramePNG(frame, to: "/tmp/swiftdesk-selftest.png")
            } else {
                report += "frame=nil\n"
            }
            report += "\nlog:\n" + core.logLines.suffix(40).joined(separator: "\n")
            try? report.write(to: URL(fileURLWithPath: "/tmp/swiftdesk-selftest.txt"), atomically: true, encoding: .utf8)
            NSApp.terminate(nil)
        }
    }

    private func writeFramePNG(_ frame: VideoFrame, to path: String) {
        guard let image = frame.makeImage(shouldInterpolate: false) else { return }
        let rep = NSBitmapImageRep(cgImage: image)
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: path))
        }
    }
    #endif

    private var remoteOrigin: CGPoint {
        frames.desktopOrigin(displays: core.displays, selectedDisplay: core.remoteDisplayState?.current) ?? .zero
    }

    private func resetViewportRequest() {
        viewportTask?.cancel()
        viewportTask = nil
        requestedViewport = nil
    }

    private func retryViewport() {
        resetViewportRequest()
        requestViewport(immediate: true)
    }

    private func displayRefreshRate() -> Int {
        let hz = NSApp.keyWindow?.screen?.maximumFramesPerSecond
            ?? NSScreen.main?.maximumFramesPerSecond
            ?? 60
        return max(30, min(120, hz))
    }

    private func effectiveTargetFPS() -> Int {
        targetFrameRate > 0 ? max(1, min(120, targetFrameRate)) : displayRefreshRate()
    }

    /// Debounce window drags before asking the peer to change its virtual display's mode.
    /// Explicit switches (selecting Fit, Retry, resolution preset, initial connect) fire immediately.
    private func requestViewport(immediate: Bool = false) {
        guard selectedDisplay == .adaptive, core.peerSupportsAdaptiveDisplay, core.sessionReady, let session = core.sessionID,
              let target = adaptiveResolution.viewportSize(for: remoteViewSize) else { return }
        let scale = max(1, displayScale)
        let physSize = CGSize(
            width: (remoteViewSize.width * scale).rounded(),
            height: (remoteViewSize.height * scale).rounded()
        )
        let request = ViewportRequest(
            size: target,
            hidpi: retinaSharpness,
            scalePct: Int((scale * 100).rounded()),
            physicalWidth: Int(physSize.width),
            physicalHeight: Int(physSize.height)
        )
        guard request != requestedViewport else { return }
        requestedViewport = request
        viewportTask?.cancel()
        if immediate {
            viewportTask = nil
            core.sendViewport(
                session: session,
                width: Int(target.width),
                height: Int(target.height),
                hidpi: retinaSharpness,
                clientScale: scale,
                clientPhysicalSize: physSize
            )
            return
        }
        viewportTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, core.sessionID == session, selectedDisplay == .adaptive else { return }
            core.sendViewport(
                session: session,
                width: Int(target.width),
                height: Int(target.height),
                hidpi: retinaSharpness,
                clientScale: scale,
                clientPhysicalSize: physSize
            )
        }
    }
}
