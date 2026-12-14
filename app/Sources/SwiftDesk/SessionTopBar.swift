import AppKit
import SwiftUI

enum SessionTopBarTrigger {
    /// Narrow top-center reveal strip while hidden so moving to the remote Mac's
    /// Apple/app menus (left) or Control Center/Clock (right) never triggers the bar.
    static let triggerHeight: CGFloat = 10
    static let triggerHalfWidth: CGFloat = 120
    /// Generous active zone around the revealed pill so moving across buttons never flickers.
    static let activeHeight: CGFloat = 58
    static let activeHalfWidth: CGFloat = 240

    static func isInTriggerZone(
        distanceFromTop: CGFloat,
        x: CGFloat,
        width: CGFloat,
        isBarVisible: Bool
    ) -> Bool {
        guard width > 0, distanceFromTop >= 0 else { return false }
        let maxTop = isBarVisible ? activeHeight : triggerHeight
        guard distanceFromTop <= maxTop else { return false }
        let halfWidth = isBarVisible
            ? min(activeHalfWidth, width * 0.45)
            : min(triggerHalfWidth, width * 0.35)
        return abs(x - width / 2) <= halfWidth
    }
}

@MainActor
final class SessionTopBarController: ObservableObject {
    @Published private(set) var isVisible = false
    @Published var isPinned = false {
        didSet {
            guard oldValue != isPinned else { return }
            if isPinned {
                cancelAllTasks()
                isVisible = true
            } else {
                reevaluateVisibility()
            }
        }
    }

    var isPopoverOpen = false {
        didSet {
            guard oldValue != isPopoverOpen else { return }
            if isPopoverOpen {
                cancelAllTasks()
                isVisible = true
            } else {
                reevaluateVisibility()
            }
        }
    }

    var isDraggingWindow = false {
        didSet {
            guard oldValue != isDraggingWindow else { return }
            if isDraggingWindow {
                cancelHideTasks()
                isVisible = true
            } else {
                reevaluateVisibility()
            }
        }
    }

    private let revealDelay: Duration
    private let hideDelay: Duration
    private let peekDuration: Duration
    private var isHoveringTriggerZone = false
    private var isHoveringPill = false
    private var isPeeking = false
    private var revealTask: Task<Void, Never>?
    private var hideTask: Task<Void, Never>?
    private var peekTask: Task<Void, Never>?

    init(
        revealDelay: Duration = .milliseconds(90),
        hideDelay: Duration = .milliseconds(420),
        peekDuration: Duration = .seconds(3.0)
    ) {
        self.revealDelay = revealDelay
        self.hideDelay = hideDelay
        self.peekDuration = peekDuration
    }

    private var mustStayVisible: Bool {
        isPinned || isPopoverOpen || isDraggingWindow || isHoveringPill || isHoveringTriggerZone
    }

    func revealNow() {
        cancelAllTasks()
        isPeeking = false
        isVisible = true
    }

    func peek() {
        cancelAllTasks()
        isPeeking = true
        isVisible = true
        guard !isPinned else { return }
        peekTask = Task { [weak self, peekDuration] in
            try? await Task.sleep(for: peekDuration)
            guard !Task.isCancelled, let self else { return }
            self.isPeeking = false
            self.reevaluateVisibility()
        }
    }

    func setTriggerZoneHover(_ hovering: Bool) {
        guard isHoveringTriggerZone != hovering else { return }
        isHoveringTriggerZone = hovering
        if hovering {
            cancelHideTasks()
            guard !isVisible else { return }
            revealTask?.cancel()
            revealTask = Task { [weak self, revealDelay] in
                try? await Task.sleep(for: revealDelay)
                guard !Task.isCancelled, let self, self.isHoveringTriggerZone else { return }
                self.isVisible = true
            }
        } else {
            revealTask?.cancel()
            revealTask = nil
            reevaluateVisibility()
        }
    }

    func setPillHover(_ hovering: Bool) {
        guard isHoveringPill != hovering else { return }
        isHoveringPill = hovering
        if hovering {
            cancelHideTasks()
            revealTask?.cancel()
            revealTask = nil
            isVisible = true
        } else {
            reevaluateVisibility()
        }
    }

    func dismissImmediatelyIfUnpinned() {
        guard isVisible, !isPinned, !isPopoverOpen, !isDraggingWindow, !isHoveringPill else { return }
        cancelAllTasks()
        isPeeking = false
        isHoveringTriggerZone = false
        isVisible = false
    }

    func reset() {
        cancelAllTasks()
        isPeeking = false
        isHoveringTriggerZone = false
        isHoveringPill = false
        isDraggingWindow = false
        isPopoverOpen = false
        isVisible = isPinned
    }

    private func reevaluateVisibility() {
        if mustStayVisible {
            cancelHideTasks()
            isVisible = true
            return
        }
        guard !isPeeking, isVisible else { return }
        hideTask?.cancel()
        hideTask = Task { [weak self, hideDelay] in
            try? await Task.sleep(for: hideDelay)
            guard !Task.isCancelled, let self, !self.mustStayVisible, !self.isPeeking else { return }
            self.isVisible = false
        }
    }

    private func cancelHideTasks() {
        hideTask?.cancel()
        hideTask = nil
    }

    private func cancelAllTasks() {
        revealTask?.cancel()
        revealTask = nil
        hideTask?.cancel()
        hideTask = nil
        peekTask?.cancel()
        peekTask = nil
    }
}

struct SessionTopBar<PopoverContent: View>: View {
    @ObservedObject var controller: SessionTopBarController
    let hostTitle: String
    let connectionHelp: String
    let isSessionReady: Bool
    let isFullScreen: Bool
    let remoteInputAllowed: Bool
    let remoteAudioAllowed: Bool
    let sessionAudioEnabled: Bool
    let audioTitle: String
    let audioHelp: String
    let hasAlert: Bool
    @Binding var showsSessionControls: Bool
    let onToggleAudio: () -> Void
    let onCloseWindow: () -> Void
    let onMinimize: () -> Void
    let onToggleFullScreen: () -> Void
    let onDisconnect: () -> Void
    @ViewBuilder let popoverContent: () -> PopoverContent

    @Environment(\.l10n) private var l10n

    private var statusColor: Color {
        if hasAlert || !remoteInputAllowed { return .orange }
        return isSessionReady ? .green : .secondary
    }

    var body: some View {
        return Group {
            if controller.isVisible {
                floatingPill
                    .padding(.top, 10)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
            } else {
                edgeGrabber
                    .transition(.opacity)
            }
        }
        .fixedSize()
        .animation(.spring(response: 0.26, dampingFraction: 0.86), value: controller.isVisible)
        .onChange(of: showsSessionControls, initial: true) { _, open in
            controller.isPopoverOpen = open
        }
    }

    private var edgeGrabber: some View {
        let content = Image(systemName: "ellipsis")
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(hasAlert || !remoteInputAllowed ? Color.orange : Color.primary.opacity(0.75))
            .frame(width: 52, height: 14)
            .background(.regularMaterial, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(
                        hasAlert || !remoteInputAllowed
                            ? Color.orange.opacity(0.45)
                            : Color.primary.opacity(0.18),
                        lineWidth: 0.75
                    )
            )
            .shadow(color: .black.opacity(0.28), radius: 5, y: 2)
            .padding(.horizontal, 10)
            .padding(.top, 3)
            .padding(.bottom, 6)
            .contentShape(Rectangle())

        return Group {
            if isFullScreen {
                Button {
                    controller.revealNow()
                } label: {
                    content
                }
                .buttonStyle(.plain)
            } else {
                content
                    .overlay {
                        WindowDragHandle(
                            toolTip: l10n("Session Controls"),
                            onDragStateChanged: { dragging in
                                controller.isDraggingWindow = dragging
                            },
                            onClick: {
                                controller.revealNow()
                            }
                        )
                    }
            }
        }
        .onHover { hovering in
            if !hovering || NSEvent.pressedMouseButtons == 0 {
                controller.setTriggerZoneHover(hovering)
            }
        }
        .accessibilityLabel(l10n("Session Controls"))
        .help(l10n("Session Controls"))
    }

    private var floatingPill: some View {
        HStack(spacing: 4) {
            if !isFullScreen {
                TrafficLightControls(
                    onClose: onCloseWindow,
                    onMinimize: onMinimize,
                    onFullScreen: onToggleFullScreen
                )
                .padding(.leading, 4)

                pillDivider
            }

            hostBadge
                .padding(.leading, isFullScreen ? 4 : 0)
                .padding(.trailing, 2)

            pillDivider

            SessionBarIconButton(
                systemImage: remoteAudioAllowed && sessionAudioEnabled ? "speaker.wave.2" : "speaker.slash",
                label: l10n(audioTitle),
                help: l10n(audioHelp),
                isDisabled: !isSessionReady || !remoteAudioAllowed,
                action: onToggleAudio
            )

            SessionBarIconButton(
                systemImage: hasAlert ? "exclamationmark.circle" : "slider.horizontal.3",
                label: l10n("Session Controls"),
                help: l10n("Display, quality and connection details"),
                tint: hasAlert ? .orange : nil,
                isActive: showsSessionControls,
                action: { showsSessionControls.toggle() }
            )
            .popover(isPresented: $showsSessionControls, arrowEdge: .bottom) {
                popoverContent()
            }

            SessionBarIconButton(
                systemImage: controller.isPinned ? "pin.fill" : "pin",
                label: l10n(controller.isPinned ? "Unpin Control Bar" : "Pin Control Bar"),
                help: l10n(controller.isPinned
                    ? "Auto-hide the control bar when not hovering the top edge"
                    : "Keep the control bar visible"),
                tint: controller.isPinned ? DeskStyle.accent : nil,
                isActive: controller.isPinned,
                action: { controller.isPinned.toggle() }
            )

            if isFullScreen {
                SessionBarIconButton(
                    systemImage: "arrow.down.right.and.arrow.up.left",
                    label: l10n("Exit Full Screen"),
                    help: l10n("Exit Full Screen"),
                    action: onToggleFullScreen
                )
            }

            SessionBarIconButton(
                systemImage: "rectangle.portrait.and.arrow.right",
                label: l10n("Disconnect"),
                help: l10n("Disconnect from the remote Mac"),
                hoverTint: .red,
                action: onDisconnect
            )
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.regularMaterial, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.28), radius: 14, y: 6)
        .contentShape(Capsule())
        .gesture(
            DragGesture(minimumDistance: 3)
                .onChanged { _ in
                    guard !isFullScreen,
                          !controller.isDraggingWindow,
                          let event = NSApp.currentEvent,
                          let window = event.window ?? NSApp.keyWindow else { return }
                    controller.isDraggingWindow = true
                    window.performDrag(with: event)
                    controller.isDraggingWindow = false
                }
        )
        .onHover { hovering in
            controller.setPillHover(hovering)
        }
    }

    private var pillDivider: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.14))
            .frame(width: 1, height: 14)
            .padding(.horizontal, 2)
    }

    private var hostBadge: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusColor)
                .frame(width: 6, height: 6)
            Text(hostTitle)
                .font(.system(size: 12.5, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 160, alignment: .leading)
            if !remoteInputAllowed {
                Label(l10n("View Only"), systemImage: "eye")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.orange.opacity(0.14), in: Capsule())
                    .help(l10n("Input is disabled by the remote Mac. Check its access settings under Share This Mac."))
            }
        }
        .padding(.horizontal, 6)
        .frame(minHeight: 26)
        .contentShape(Rectangle())
        .overlay {
            if !isFullScreen {
                WindowDragHandle(
                    toolTip: connectionHelp,
                    onDragStateChanged: { dragging in
                        controller.isDraggingWindow = dragging
                    }
                )
            }
        }
        .help(connectionHelp)
    }
}

private struct TrafficLightControls: View {
    let onClose: () -> Void
    let onMinimize: () -> Void
    let onFullScreen: () -> Void

    @State private var isHovered = false
    @Environment(\.l10n) private var l10n

    var body: some View {
        HStack(spacing: 6) {
            trafficButton(
                color: Color(red: 1.0, green: 0.37, blue: 0.34),
                symbol: "xmark",
                label: l10n("Close"),
                action: onClose
            )
            trafficButton(
                color: Color(red: 1.0, green: 0.74, blue: 0.18),
                symbol: "minus",
                label: l10n("Minimize window"),
                action: onMinimize
            )
            trafficButton(
                color: Color(red: 0.16, green: 0.78, blue: 0.25),
                symbol: "arrow.up.left.and.arrow.down.right",
                label: l10n("Enter Full Screen"),
                action: onFullScreen
            )
        }
        .padding(.horizontal, 2)
        .onHover { hovering in
            isHovered = hovering
        }
    }

    private func trafficButton(color: Color, symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(color)
                    .overlay(Circle().strokeBorder(Color.black.opacity(0.16), lineWidth: 0.5))
                if isHovered {
                    Image(systemName: symbol)
                        .font(.system(size: 6.5, weight: .bold))
                        .foregroundStyle(Color.black.opacity(0.65))
                }
            }
            .frame(width: 12, height: 12)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .help(label)
    }
}

private struct SessionBarIconButton: View {
    let systemImage: String
    let label: String
    let help: String
    var tint: Color? = nil
    var hoverTint: Color? = nil
    var isActive = false
    var isDisabled = false
    let action: () -> Void

    @State private var isHovered = false

    private var foreground: Color {
        if isDisabled { return .secondary.opacity(0.45) }
        if isHovered, let hoverTint { return hoverTint }
        if let tint { return tint }
        return .primary
    }

    private var background: Color {
        if isDisabled { return .clear }
        if isHovered {
            return (hoverTint ?? .primary).opacity(hoverTint != nil ? 0.14 : 0.11)
        }
        if isActive {
            return (tint ?? .primary).opacity(0.12)
        }
        return .clear
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(foreground)
                .frame(width: 26, height: 26)
                .background(background, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { hovering in
            isHovered = hovering
        }
        .accessibilityLabel(label)
        .help(help)
    }
}

private struct WindowDragHandle: NSViewRepresentable {
    var toolTip: String? = nil
    let onDragStateChanged: (Bool) -> Void
    var onClick: (() -> Void)? = nil

    func makeNSView(context: Context) -> DragView {
        let view = DragView()
        view.toolTip = toolTip
        view.onDragStateChanged = onDragStateChanged
        view.onClick = onClick
        return view
    }

    func updateNSView(_ view: DragView, context: Context) {
        view.toolTip = toolTip
        view.onDragStateChanged = onDragStateChanged
        view.onClick = onClick
    }

    final class DragView: NSView {
        var onDragStateChanged: ((Bool) -> Void)?
        var onClick: (() -> Void)?

        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard let window else {
                super.mouseDown(with: event)
                return
            }
            if event.clickCount == 2 {
                window.performZoom(nil)
                return
            }
            guard let onClick else {
                onDragStateChanged?(true)
                window.performDrag(with: event)
                onDragStateChanged?(false)
                return
            }
            let start = event.locationInWindow
            var moved = false
            while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
                if next.type == .leftMouseUp {
                    break
                }
                if hypot(next.locationInWindow.x - start.x, next.locationInWindow.y - start.y) >= 3 {
                    moved = true
                    onDragStateChanged?(true)
                    window.performDrag(with: event)
                    onDragStateChanged?(false)
                    break
                }
            }
            if !moved {
                onClick()
            }
        }
    }
}
