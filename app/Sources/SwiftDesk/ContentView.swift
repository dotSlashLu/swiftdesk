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
        guard displays.indices.contains(frame.display),
              selectedDisplay == nil || selectedDisplay == frame.display else { return nil }
        let display = displays[frame.display]
        guard frame.displayName.isEmpty || frame.displayName == display.name else { return nil }
        return CGPoint(x: display.x, y: display.y)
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
        case physical(String)
    }

    private struct FrameFormat: Equatable {
        let width: Int
        let height: Int
        let display: Int
    }

    @EnvironmentObject private var core: CoreClient
    @EnvironmentObject private var hosts: SavedHosts
    @EnvironmentObject private var access: HostAccess
    @State private var frames = FrameSink()
    @State private var frameFormat: FrameFormat?
    @AppStorage("homePage") private var homePage = HomePage.connect
    @AppStorage("peerID") private var previousPeerID = ""
    @State private var peerID = ""
    @State private var password = ""
    @State private var forceRelay = false
    @AppStorage("rememberConnections") private var rememberHost = true
    @State private var connectionRelay = false
    @State private var showsSessionControls = false
    @State private var remoteViewSize: CGSize = .zero
    @State private var viewportTask: Task<Void, Never>?
    @State private var requestedViewport: CGSize?
    @AppStorage(AdaptiveResolution.storageKey) private var adaptiveResolution = AdaptiveResolution.standard
    /// 0 means Auto (match local display refresh rate, up to 120 Hz on ProMotion).
    @AppStorage("targetFrameRate") private var targetFrameRate = 0
    @State private var selfTestStarted = false
    @State private var selectedDisplay: DisplaySelection = .adaptive
    @Environment(\.displayScale) private var displayScale
    @Environment(\.l10n) private var l10n

    private var showsDesktop: Bool { frameFormat != nil && core.sessionID != nil }

    private var waitingForSession: Bool {
        !core.passwordRequested && core.connectionState != "error" && core.hasRemoteSession
    }

    var body: some View {
        GeometryReader { geometry in
            Group {
                if showsDesktop, let sessionID = core.sessionID {
                    RemoteDesktopView(
                        frames: frames,
                        displays: core.displays,
                        selectedDisplay: core.remoteDisplayState?.current,
                        acceptsKeyboardInput: core.sessionReady && core.remoteInputAllowed && !showsSessionControls,
                        onInput: { event in
                            guard core.sessionID == sessionID, core.sessionReady else { return false }
                            return core.sendInput(event)
                        }
                    )
                    .id(sessionID)
                    .overlay(alignment: .topLeading) {
                        if selectedDisplay == .adaptive, core.displayError != nil {
                            HStack(spacing: 10) {
                                Label(l10n("Couldn’t fit the remote screen"), systemImage: "exclamationmark.circle")
                                Button(l10n("Retry")) { retryViewport() }
                                    .disabled(core.remoteDisplayState?.screenLocked == true)
                            }
                            .font(DeskStyle.detail).padding(10).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                            .padding(12)
                        }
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
        .toolbar { windowControls }
        .onAppear {
            core.onFrame = { frame in
                frames.push(frame)
                let format = FrameFormat(width: frame.width, height: frame.height, display: frame.display)
                if format != frameFormat { frameFormat = format }
                core.noteFrame(width: frame.width, height: frame.height)
            }
            core.onSessionClosed = {
                frames.clear()
                frameFormat = nil
                showsSessionControls = false
                resetViewportRequest()
                selectedDisplay = .adaptive
            }
            core.onConnected = {
                resetViewportRequest()
                core.setFPS(effectiveTargetFPS())
                requestViewport()
            }
            if peerID.isEmpty { peerID = previousPeerID }
            if let host = hosts.host(for: peerID) { forceRelay = host.forceRelay }
            if !core.isPreview { core.connect() }
            if !core.isPreview { access.refresh() }
            if CommandLine.arguments.contains("--local-test") {
                runLocalSelfTest()
            }
        }
        .onDisappear {
            resetViewportRequest()
            core.onFrame = nil
            core.onConnected = nil
            core.onSessionClosed = nil
        }
        .onChange(of: adaptiveResolution) { _, _ in
            requestViewport()
        }
        .onChange(of: targetFrameRate) { _, _ in
            if core.sessionReady { core.setFPS(effectiveTargetFPS()) }
        }
        .onChange(of: core.connected) { _, connected in
            if connected { access.refresh() } else { access.disconnected() }
        }
        .onChange(of: core.sessionReady) { _, ready in
            if ready { rememberConnection() }
        }
        .onChange(of: core.peerHostname) { _, _ in
            if core.sessionReady { rememberConnection() }
        }
        .onChange(of: core.peerSupportsAdaptiveDisplay) { _, supported in
            if supported { retryViewport() }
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
            case .adaptive: requestViewport()
            case .primary: core.useRemotePhysicalDisplay()
            case .physical(let name): core.useRemotePhysicalDisplay(name)
            }
        }
    }

    private func beginConnection() {
        let id = SavedHosts.normalize(peerID)
        guard !id.isEmpty, core.connected else { return }
        peerID = id
        connectionRelay = forceRelay
        if core.sessionID != nil { core.closeSession() }
        core.startSession(peer: id, password: password, forceRelay: forceRelay)
    }

    private func rememberConnection() {
        password = ""
        guard rememberHost || hosts.host(for: core.peerID) != nil else { return }
        previousPeerID = core.peerID
        hosts.recordConnection(id: core.peerID, hostname: core.peerHostname, forceRelay: connectionRelay)
    }

    @ToolbarContentBuilder
    private var windowControls: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            if showsDesktop {
                Label(core.peerHostname.isEmpty ? core.peerID : core.peerHostname, systemImage: "display")
                    .labelStyle(.titleAndIcon)
                    .font(DeskStyle.body.weight(.medium))
                    .lineLimit(1)
                    .help(l10n.message(core.connectionMessage))
            } else {
                Text(l10n(homePage == .connect ? "Connect" : "This Mac"))
                    .font(DeskStyle.body.weight(.medium)).foregroundStyle(.secondary)
            }
        }
        if showsDesktop {
            ToolbarItemGroup(placement: .primaryAction) {
                if !core.remoteInputAllowed {
                    Label(l10n("View Only"), systemImage: "eye")
                        .font(DeskStyle.detail).foregroundStyle(.orange)
                        .help(l10n("Input is disabled by the remote Mac. Check its access settings under This Mac."))
                }
                Button {
                    showsSessionControls.toggle()
                } label: {
                    Label(l10n("Session Controls"), systemImage: core.lastError == nil && core.displayError == nil ? "slider.horizontal.3" : "exclamationmark.circle")
                }
                .help(l10n("Display, quality and connection details"))
                .popover(isPresented: $showsSessionControls, arrowEdge: .top) { sessionControls }

                Button {
                    core.closeSession()
                } label: {
                    Label(l10n("Disconnect"), systemImage: "rectangle.portrait.and.arrow.right")
                }
                .help(l10n("Disconnect from the remote Mac"))
            }
        }
    }

    private var sessionControls: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(l10n("Session Controls")).font(DeskStyle.sectionTitle)

            VStack(alignment: .leading, spacing: 8) {
                Picker(l10n("Remote display"), selection: $selectedDisplay) {
                    Text(l10n("Fit to window")).tag(DisplaySelection.adaptive)
                    if core.peerSupportsAdaptiveDisplay {
                        Text(l10n("Main physical display")).tag(DisplaySelection.primary)
                    }
                    ForEach(core.displays) { display in
                        if !display.name.isEmpty, display.name != core.remoteDisplayState?.virtualDisplayID {
                            Text(l10n("Display %@ · %@ × %@", String(display.id + 1), String(display.width), String(display.height)))
                                .tag(DisplaySelection.physical(display.name))
                        }
                    }
                }
                .disabled(!core.sessionReady || core.remoteDisplayState?.screenLocked == true)

                if let format = frameFormat {
                    LabeledContent(l10n("Resolution"), value: "\(format.width) × \(format.height) px")
                        .monospacedDigit()
                }
                if selectedDisplay == .adaptive {
                    AdaptiveResolutionPicker(selection: $adaptiveResolution)
                        .disabled(!core.sessionReady || !core.remoteInputAllowed)

                    Button(l10n("Fit to Window Again")) { retryViewport() }
                        .disabled(!core.sessionReady || core.remoteDisplayState?.screenLocked == true)
                }
                Picker(l10n("Frame rate"), selection: $targetFrameRate) {
                    Text(l10n("Auto (%@ fps)", String(displayRefreshRate()))).tag(0)
                    Text(l10n("%@ fps", "120")).tag(120)
                    Text(l10n("%@ fps", "60")).tag(60)
                    Text(l10n("%@ fps", "30")).tag(30)
                }
                .disabled(!core.sessionReady)
            }

            Divider()

            if !core.remoteInputAllowed {
                Label(l10n("View-only session. On the remote Mac, open This Mac and enable Accessibility & input, then reconnect."),
                      systemImage: "hand.raised")
                    .font(DeskStyle.detail).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            } else if core.sessionReady, !CGPreflightPostEventAccess() {
                Button(l10n("Allow Remote System Shortcuts…"), action: requestSystemShortcutAccess)
                    .help(l10n("Open Privacy & Security → %@.", l10n(HostAccess.inputSettingsName)))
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

    private func requestSystemShortcutAccess() {
        showsSessionControls = false
        Task { @MainActor in
            let granted = await Task.detached(priority: .userInitiated) { CGRequestPostEventAccess() }.value
            if !granted, let url = URL(string: "x-apple.systempreferences:\(HostAccess.inputSettingsPane)") {
                NSWorkspace.shared.open(url)
            }
        }
    }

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
        requestViewport()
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
    private func requestViewport() {
        guard selectedDisplay == .adaptive, core.sessionReady, let session = core.sessionID,
              let target = adaptiveResolution.viewportSize(for: remoteViewSize, displayScale: displayScale) else { return }
        guard target != requestedViewport else { return }
        requestedViewport = target
        viewportTask?.cancel()
        viewportTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, core.sessionID == session, selectedDisplay == .adaptive else { return }
            core.sendViewport(session: session, width: Int(target.width), height: Int(target.height))
        }
    }
}
