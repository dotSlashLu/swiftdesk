import Combine
import GameController
import SwiftUI
import UIKit

struct RemoteDesktopSurface: UIViewControllerRepresentable {
    let session: MobileSession
    let prefs: MobilePreferences

    func makeUIViewController(context: Context) -> RemoteDesktopController {
        RemoteDesktopController(session: session, prefs: prefs)
    }

    func updateUIViewController(_ controller: RemoteDesktopController, context: Context) {}
}

@MainActor
final class RemoteDesktopController: UIViewController, UIGestureRecognizerDelegate {
    private let session: MobileSession
    private let prefs: MobilePreferences
    private let canvas = UIView()
    private let imageLayer = CALayer()
    private let textInput = RemoteTextView()
    private let hostname = UILabel()
    private let status = UILabel()
    private let loader = UIActivityIndicatorView(style: .large)
    private let keyboardButton = UIButton(configuration: .plain())
    private let screensButton = UIButton(configuration: .plain())
    private let audioButton = UIButton(configuration: .plain())
    private let inputModeButton = UIButton(configuration: .plain())
    private let controlsButton = UIButton(configuration: .plain())
    private let collapseButton = UIButton(configuration: .plain())
    private let cursorLayer = RemoteCursorLayer()
    private let lightHaptic = UIImpactFeedbackGenerator(style: .light)
    private let selectionHaptic = UISelectionFeedbackGenerator()
    private let floatingPill = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterialDark))
    private let expandedStack = UIStackView()
    private let toolbarDetails = UIStackView()
    private let compactStack = UIStackView()
    private let compactDot = UIView()
    private let compactLabel = UILabel()
    private var pillCenterX: NSLayoutConstraint?
    private var pillTop: NSLayoutConstraint?
    private var pillBottom: NSLayoutConstraint?
    private var pillPinnedToBottom = false
    private var pillDragStartX: CGFloat = 0
    private var pillCollapsed = false
    private var autoCollapseTask: Task<Void, Never>?
    private var autoFitTriggered = false
    private let displayBanner = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterialDark))
    private var bannerTop: NSLayoutConstraint?
    private let bannerSpinner = UIActivityIndicatorView(style: .medium)
    private let bannerIcon = UIImageView(image: UIImage(systemName: "exclamationmark.triangle.fill"))
    private let bannerMessage = UILabel()
    private let bannerRetryButton = UIButton(configuration: .tinted())
    private let bannerCopyButton = UIButton(configuration: .plain())
    private let bannerDismissButton = UIButton(configuration: .plain())
    private let reconnectBackdrop = UIView()
    private let reconnectCard = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterialDark))
    private let reconnectSpinner = UIActivityIndicatorView(style: .medium)
    private let reconnectIcon = UIImageView(image: UIImage(systemName: "wifi.exclamationmark"))
    private let reconnectTitle = UILabel()
    private let reconnectSubtitle = UILabel()
    private let reconnectRetryButton = UIButton(configuration: .filled())
    private let reconnectDisconnectButton = UIButton(configuration: .tinted())
    private var subscriptions = Set<AnyCancellable>()
    private var copiedNoticeTask: Task<Void, Never>?

    private enum TwoFingerIntent {
        case undecided, scrollOrPan, zoom
    }

    private var frame: MobileFrame?
    private var viewport: RemoteViewport?
    private var zoom: CGFloat = 1
    private var pan = CGPoint.zero
    private var pinchZoom: CGFloat = 1
    private var pinchBaselineScale: CGFloat = 1
    private var twoFingerIntent: TwoFingerIntent = .undecided
    private var twoFingerStartTravel = CGPoint.zero
    private weak var twoFingerPanGesture: UIPanGestureRecognizer?
    private weak var twoFingerPinchGesture: UIPinchGestureRecognizer?
    private var panStart = CGPoint.zero
    private var dragPoint: CGPoint?
    private var virtualCursor: CGPoint?
    private var trackpadLastLocation: CGPoint?
    private var trackpadHoldingButton = false
    private var scrollRemainder = CGPoint.zero
    private var heldKeys: [UIKeyboardHIDUsage: UInt16] = [:]
    private var lastTap: CGPoint?
    private var focusedField: CGRect?
    private var caret: CGRect?
    private var secureField = false
    private var lockScreenTyping = false
    private var didOpenLockScreenKeyboard = false
    private var lastDisplayLocked = false
    private var request: UInt64 = 0
    private var lastFocusResponse: UInt64 = 0
    private var autoKeyboardTap: (point: CGPoint, firstRequest: UInt64, deadline: ContinuousClock.Instant)?
    private var focusAfterInput: Task<Void, Never>?
    private var focusWhileEditing: Task<Void, Never>?
    private var fitResizeTask: Task<Void, Never>?
    private var requestedViewport: CGSize?
    private var requestedHiDPI: MobileHiDPIMode?

    init(session: MobileSession, prefs: MobilePreferences) {
        self.session = session
        self.prefs = prefs
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }
    override var canBecomeFirstResponder: Bool { true }
    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        canvas.backgroundColor = .black
        canvas.clipsToBounds = true
        canvas.translatesAutoresizingMaskIntoConstraints = false
        canvas.accessibilityIdentifier = "session.desktop"
        canvas.isAccessibilityElement = true
        canvas.accessibilityLabel = "Remote desktop"
        canvas.layer.addSublayer(imageLayer)
        canvas.layer.addSublayer(cursorLayer)
        view.addSubview(canvas)

        NSLayoutConstraint.activate([
            canvas.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            canvas.topAnchor.constraint(equalTo: view.topAnchor),
            canvas.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        loader.translatesAutoresizingMaskIntoConstraints = false
        canvas.addSubview(loader)
        NSLayoutConstraint.activate([loader.centerXAnchor.constraint(equalTo: canvas.centerXAnchor),
                                     loader.centerYAnchor.constraint(equalTo: canvas.centerYAnchor)])
        installFloatingPill()
        installDisplayBanner()
        installReconnectOverlay()
        installKeyboard()
        installGestures()
        bindSession()
        NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)
            .sink { [weak self] _ in
                self?.releaseHeldInput()
            }
            .store(in: &subscriptions)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !textInput.isFirstResponder { becomeFirstResponder() }
        openLockScreenKeyboardIfNeeded()
        scheduleAutoCollapse()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        releaseHeldInput()
        focusAfterInput?.cancel()
        focusWhileEditing?.cancel()
        fitResizeTask?.cancel()
        copiedNoticeTask?.cancel()
        autoCollapseTask?.cancel()
        textInput.resignFirstResponder()
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        let safe = view.safeAreaInsets
        let width = view.bounds.width - safe.left - safe.right
        // Keep all seven actions reachable before allocating room to the host name.
        let compact = width < 420
        if toolbarDetails.isHidden != compact { toolbarDetails.isHidden = compact }
        if #available(iOS 26, *), traitCollection.userInterfaceIdiom == .pad {
            // In a narrow window the disconnect button can sit under the window controls.
            let top = width < 560 ? max(8, 52 - safe.top) : 8
            pillTop?.constant = top
            bannerTop?.constant = top + 52
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        clampPillHorizontalOffset()
        scheduleFitResize()
        guard let frame else { return }
        let keyboard = view.convert(view.keyboardLayoutGuide.layoutFrame, to: canvas)
        var visibleDesktop = canvas.bounds
        if lockScreenTyping, textInput.isFirstResponder, keyboard.height > view.safeAreaInsets.bottom,
           keyboard.width >= visibleDesktop.width * 0.8, keyboard.minY > visibleDesktop.minY,
           keyboard.maxY >= visibleDesktop.maxY - view.safeAreaInsets.bottom {
            visibleDesktop.size.height = min(visibleDesktop.height, keyboard.minY - visibleDesktop.minY)
        }
        let anchor = lastTap.map { CGRect(x: $0.x - 6, y: $0.y - 8, width: 12, height: 16) }
        viewport = RemoteViewport(desktopSize: frame.desktopSize,
                                  viewport: visibleDesktop, focus: focusedField ?? anchor, keyboard: keyboard,
                                  zoom: zoom, pan: pan, caret: caret ?? anchor)
        if let viewport { imageLayer.frame = viewport.imageRect }
        updateCursorOverlay()
    }

    private func installFloatingPill() {
        floatingPill.translatesAutoresizingMaskIntoConstraints = false
        floatingPill.overrideUserInterfaceStyle = .dark
        floatingPill.tintAdjustmentMode = .normal
        floatingPill.layer.cornerRadius = 21
        floatingPill.layer.cornerCurve = .continuous
        floatingPill.clipsToBounds = true
        floatingPill.layer.borderWidth = 1
        floatingPill.layer.borderColor = UIColor.white.withAlphaComponent(0.16).cgColor

        hostname.textColor = .white
        hostname.font = .systemFont(ofSize: 13, weight: .semibold)
        hostname.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        status.textColor = UIColor.white.withAlphaComponent(0.68)
        status.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let titleStack = UIStackView(arrangedSubviews: [hostname, status])
        titleStack.axis = .vertical
        titleStack.spacing = 0
        titleStack.isUserInteractionEnabled = false

        let close = UIButton(configuration: .plain(), primaryAction: UIAction { [weak self] _ in
            self?.releaseHeldInput()
            self?.session.close()
        })
        pillButton(close, icon: "xmark", title: "Disconnect", id: "session.close", tint: .systemRed)
        pillButton(screensButton, icon: "display.2", title: "Displays", id: "session.displays")
        screensButton.showsMenuAsPrimaryAction = true
        pillButton(audioButton, icon: "speaker.wave.2", title: "Remote Audio", id: "session.audio")
        audioButton.addAction(UIAction { [weak self] _ in self?.toggleSessionAudio() }, for: .touchUpInside)
        pillButton(inputModeButton, icon: prefs.inputMode.icon, title: "Input Mode", id: "session.inputMode")
        inputModeButton.addAction(UIAction { [weak self] _ in self?.toggleInputMode() }, for: .touchUpInside)
        pillButton(controlsButton, icon: "slider.horizontal.3", title: "Session Controls", id: "session.controls")
        controlsButton.addAction(UIAction { [weak self] _ in self?.presentSessionControls() }, for: .touchUpInside)
        pillButton(keyboardButton, icon: "keyboard", title: "Keyboard", id: "session.keyboard")
        keyboardButton.addAction(UIAction { [weak self] _ in
            self?.toggleKeyboard()
            self?.scheduleAutoCollapse()
        }, for: .touchUpInside)
        pillButton(collapseButton, icon: "chevron.up", title: "Hide Toolbar", id: "session.collapse", tint: UIColor.white.withAlphaComponent(0.65))
        collapseButton.addAction(UIAction { [weak self] _ in self?.setPillCollapsed(true, animated: true) }, for: .touchUpInside)

        let divider = UIView()
        divider.backgroundColor = UIColor.white.withAlphaComponent(0.14)
        divider.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            divider.widthAnchor.constraint(equalToConstant: 1),
            divider.heightAnchor.constraint(equalToConstant: 18),
        ])

        toolbarDetails.alignment = .center
        toolbarDetails.spacing = 10
        toolbarDetails.addArrangedSubview(titleStack)
        toolbarDetails.addArrangedSubview(divider)
        expandedStack.axis = .horizontal
        expandedStack.alignment = .center
        expandedStack.spacing = 4
        expandedStack.translatesAutoresizingMaskIntoConstraints = false
        for subview in [close, toolbarDetails, screensButton, audioButton, inputModeButton, controlsButton, keyboardButton, collapseButton] {
            expandedStack.addArrangedSubview(subview)
        }
        expandedStack.setCustomSpacing(6, after: toolbarDetails)
        updateInputModeUI()
        updateAudioButtonUI()

        compactDot.backgroundColor = .systemGreen
        compactDot.layer.cornerRadius = 3.5
        compactDot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            compactDot.widthAnchor.constraint(equalToConstant: 7),
            compactDot.heightAnchor.constraint(equalToConstant: 7),
        ])
        let compactIcon = UIImageView(image: UIImage(systemName: "slider.horizontal.3",
                                                     withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)))
        compactIcon.tintColor = UIColor.white.withAlphaComponent(0.9)
        compactLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        compactLabel.textColor = UIColor.white.withAlphaComponent(0.85)

        compactStack.axis = .horizontal
        compactStack.alignment = .center
        compactStack.spacing = 6
        compactStack.translatesAutoresizingMaskIntoConstraints = false
        compactStack.isHidden = true
        compactStack.addArrangedSubview(compactDot)
        compactStack.addArrangedSubview(compactIcon)
        compactStack.addArrangedSubview(compactLabel)

        let container = UIStackView(arrangedSubviews: [expandedStack, compactStack])
        container.axis = .horizontal
        container.alignment = .center
        container.translatesAutoresizingMaskIntoConstraints = false
        floatingPill.contentView.addSubview(container)
        view.addSubview(floatingPill)

        let safe = view.safeAreaLayoutGuide
        let centerX = floatingPill.centerXAnchor.constraint(equalTo: view.centerXAnchor)
        centerX.priority = .defaultHigh
        let top = floatingPill.topAnchor.constraint(equalTo: safe.topAnchor, constant: 8)
        let bottom = floatingPill.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -8)
        bottom.isActive = false
        pillCenterX = centerX
        pillTop = top
        pillBottom = bottom

        NSLayoutConstraint.activate([
            container.leadingAnchor.constraint(equalTo: floatingPill.contentView.leadingAnchor, constant: 10),
            container.trailingAnchor.constraint(equalTo: floatingPill.contentView.trailingAnchor, constant: -10),
            container.topAnchor.constraint(equalTo: floatingPill.contentView.topAnchor, constant: 4),
            container.bottomAnchor.constraint(equalTo: floatingPill.contentView.bottomAnchor, constant: -4),
            centerX,
            top,
            floatingPill.leadingAnchor.constraint(greaterThanOrEqualTo: safe.leadingAnchor, constant: 10),
            floatingPill.trailingAnchor.constraint(lessThanOrEqualTo: safe.trailingAnchor, constant: -10),
        ])

        let tapCompact = UITapGestureRecognizer(target: self, action: #selector(handlePillTap))
        compactStack.isUserInteractionEnabled = true
        compactStack.addGestureRecognizer(tapCompact)
        let dragPill = UIPanGestureRecognizer(target: self, action: #selector(handlePillDrag))
        dragPill.cancelsTouchesInView = false
        floatingPill.addGestureRecognizer(dragPill)
    }

    private func pillButton(_ button: UIButton, icon: String, title: String, id: String, tint: UIColor = .white) {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: icon, withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold))
        config.baseForegroundColor = tint
        config.contentInsets = NSDirectionalEdgeInsets(top: 7, leading: 8, bottom: 7, trailing: 8)
        button.configuration = config
        button.widthAnchor.constraint(greaterThanOrEqualToConstant: 36).isActive = true
        button.heightAnchor.constraint(equalToConstant: 34).isActive = true
        button.accessibilityLabel = title
        button.accessibilityIdentifier = id
    }

    @objc private func handlePillTap() {
        if pillCollapsed {
            setPillCollapsed(false, animated: true)
            scheduleAutoCollapse()
        }
    }

    @objc private func handlePillDrag(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began:
            autoCollapseTask?.cancel()
            pillDragStartX = pillCenterX?.constant ?? 0
        case .changed:
            let translation = gesture.translation(in: view)
            pillCenterX?.constant = clampedPillOffset(pillDragStartX + translation.x)
            let location = gesture.location(in: view)
            let shouldPinBottom = location.y > view.bounds.midY
            if shouldPinBottom != pillPinnedToBottom {
                pillPinnedToBottom = shouldPinBottom
                pillTop?.isActive = !shouldPinBottom
                pillBottom?.isActive = shouldPinBottom
                collapseButton.configuration?.image = UIImage(
                    systemName: shouldPinBottom ? "chevron.down" : "chevron.up",
                    withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
                )
                UIView.animate(withDuration: 0.28, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0.3) {
                    self.view.layoutIfNeeded()
                }
            }
        case .ended, .cancelled:
            if !pillCollapsed { scheduleAutoCollapse() }
        default:
            break
        }
    }

    private func clampedPillOffset(_ proposed: CGFloat) -> CGFloat {
        let halfPill = max(60, floatingPill.bounds.width / 2)
        let limit = max(0, view.bounds.width / 2 - halfPill - 12)
        return min(limit, max(-limit, proposed))
    }

    private func clampPillHorizontalOffset() {
        guard let pillCenterX else { return }
        pillCenterX.constant = clampedPillOffset(pillCenterX.constant)
    }

    private func setPillCollapsed(_ collapsed: Bool, animated: Bool) {
        guard pillCollapsed != collapsed else { return }
        pillCollapsed = collapsed
        let apply = {
            self.expandedStack.isHidden = collapsed
            self.compactStack.isHidden = !collapsed
            self.floatingPill.alpha = collapsed ? 0.56 : 0.96
            self.floatingPill.layer.cornerRadius = collapsed ? 15 : 21
            self.view.layoutIfNeeded()
        }
        if animated {
            UIView.animate(withDuration: 0.28, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0.2, animations: apply)
        } else {
            apply()
        }
    }

    private func scheduleAutoCollapse() {
        autoCollapseTask?.cancel()
        guard session.phase == .viewing, presentedViewController == nil else { return }
        autoCollapseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled, let self, self.session.phase == .viewing,
                  self.presentedViewController == nil, self.session.displayChange == .idle else { return }
            self.setPillCollapsed(true, animated: true)
        }
    }

    private func presentSessionControls() {
        autoCollapseTask?.cancel()
        let view = SessionControlsView(
            session: session,
            prefs: prefs,
            onFit: { [weak self] in
                guard let self, let size = self.fitViewport else { return }
                self.fitResizeTask?.cancel()
                if !self.session.displayLayout.isFitted { self.prepareDisplaySwitch() }
                self.requestFit(size, reason: "controls")
            },
            onSelectDisplay: { [weak self] display in
                self?.prepareDisplaySwitch()
                self?.session.selectDisplay(display)
            },
            onDisconnect: { [weak self] in
                self?.releaseHeldInput()
                self?.session.close()
            }
        )
        .onDisappear { [weak self] in
            self?.scheduleAutoCollapse()
        }
        let host = UIHostingController(rootView: view)
        host.view.backgroundColor = MobileTheme.backgroundColor
        if UIDevice.current.userInterfaceIdiom == .pad {
            host.modalPresentationStyle = .popover
            host.preferredContentSize = CGSize(width: 390, height: 560)
            if let popover = host.popoverPresentationController {
                popover.sourceView = controlsButton
                popover.sourceRect = controlsButton.bounds
                popover.permittedArrowDirections = [.up, .down]
                popover.backgroundColor = MobileTheme.backgroundColor
            }
        } else {
            host.modalPresentationStyle = .pageSheet
            if let sheet = host.sheetPresentationController {
                sheet.detents = [.medium(), .large()]
                sheet.prefersGrabberVisible = true
            }
        }
        present(host, animated: true)
    }

    private func installDisplayBanner() {
        displayBanner.translatesAutoresizingMaskIntoConstraints = false
        displayBanner.layer.cornerRadius = 14
        displayBanner.layer.cornerCurve = .continuous
        displayBanner.clipsToBounds = true
        displayBanner.layer.borderWidth = 1
        displayBanner.layer.borderColor = UIColor.white.withAlphaComponent(0.14).cgColor
        displayBanner.isHidden = true
        displayBanner.accessibilityIdentifier = "session.displayBanner"

        bannerSpinner.color = .white
        bannerSpinner.hidesWhenStopped = true

        bannerIcon.tintColor = .systemOrange
        bannerIcon.contentMode = .scaleAspectFit
        bannerIcon.setContentHuggingPriority(.required, for: .horizontal)

        bannerMessage.textColor = .white
        bannerMessage.font = .preferredFont(forTextStyle: .footnote)
        bannerMessage.numberOfLines = 3
        bannerMessage.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        var retryConfig = UIButton.Configuration.tinted()
        retryConfig.title = "Retry"
        retryConfig.baseForegroundColor = .white
        retryConfig.baseBackgroundColor = UIColor(red: 0.20, green: 0.53, blue: 0.84, alpha: 1)
        retryConfig.buttonSize = .small
        retryConfig.cornerStyle = .capsule
        bannerRetryButton.configuration = retryConfig
        bannerRetryButton.accessibilityIdentifier = "session.displayBanner.retry"
        bannerRetryButton.addAction(UIAction { [weak self] _ in self?.retryLastDisplayAction() }, for: .touchUpInside)

        var copyConfig = UIButton.Configuration.plain()
        copyConfig.title = "Copy Log"
        copyConfig.baseForegroundColor = UIColor(red: 0.72, green: 0.84, blue: 0.98, alpha: 1)
        copyConfig.buttonSize = .small
        bannerCopyButton.configuration = copyConfig
        bannerCopyButton.accessibilityIdentifier = "session.displayBanner.copyLog"
        bannerCopyButton.addAction(UIAction { [weak self] _ in self?.copyDiagnostics(fromBanner: true) }, for: .touchUpInside)

        var dismissConfig = UIButton.Configuration.plain()
        dismissConfig.image = UIImage(systemName: "xmark")
        dismissConfig.baseForegroundColor = UIColor.white.withAlphaComponent(0.7)
        dismissConfig.buttonSize = .small
        bannerDismissButton.configuration = dismissConfig
        bannerDismissButton.accessibilityLabel = "Dismiss"
        bannerDismissButton.addAction(UIAction { [weak self] _ in self?.session.dismissDisplayError() }, for: .touchUpInside)

        let row = UIStackView(arrangedSubviews: [
            bannerSpinner, bannerIcon, bannerMessage, bannerRetryButton, bannerCopyButton, bannerDismissButton,
        ])
        row.alignment = .center
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        displayBanner.contentView.addSubview(row)
        canvas.addSubview(displayBanner)
        let top = displayBanner.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 60)
        bannerTop = top
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: displayBanner.contentView.leadingAnchor, constant: 14),
            row.trailingAnchor.constraint(equalTo: displayBanner.contentView.trailingAnchor, constant: -10),
            row.topAnchor.constraint(equalTo: displayBanner.contentView.topAnchor, constant: 8),
            row.bottomAnchor.constraint(equalTo: displayBanner.contentView.bottomAnchor, constant: -8),
            top,
            displayBanner.centerXAnchor.constraint(equalTo: canvas.centerXAnchor),
            displayBanner.leadingAnchor.constraint(greaterThanOrEqualTo: canvas.leadingAnchor, constant: 16),
            displayBanner.trailingAnchor.constraint(lessThanOrEqualTo: canvas.trailingAnchor, constant: -16),
        ])
    }

    private func installReconnectOverlay() {
        reconnectBackdrop.translatesAutoresizingMaskIntoConstraints = false
        reconnectBackdrop.backgroundColor = UIColor.black.withAlphaComponent(0.46)
        reconnectBackdrop.isHidden = true
        reconnectBackdrop.alpha = 0
        reconnectBackdrop.accessibilityIdentifier = "session.reconnectOverlay"

        reconnectCard.translatesAutoresizingMaskIntoConstraints = false
        reconnectCard.overrideUserInterfaceStyle = .dark
        reconnectCard.layer.cornerRadius = 22
        reconnectCard.layer.cornerCurve = .continuous
        reconnectCard.clipsToBounds = true
        reconnectCard.layer.borderWidth = 1
        reconnectCard.layer.borderColor = UIColor.white.withAlphaComponent(0.14).cgColor

        reconnectSpinner.color = .white
        reconnectSpinner.hidesWhenStopped = true

        reconnectIcon.tintColor = .systemOrange
        reconnectIcon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 22, weight: .semibold)
        reconnectIcon.contentMode = .scaleAspectFit
        reconnectIcon.isHidden = true

        reconnectTitle.textColor = .white
        reconnectTitle.font = .systemFont(ofSize: 16, weight: .semibold)
        reconnectTitle.textAlignment = .center
        reconnectTitle.numberOfLines = 2

        reconnectSubtitle.textColor = UIColor.white.withAlphaComponent(0.68)
        reconnectSubtitle.font = .systemFont(ofSize: 13, weight: .regular)
        reconnectSubtitle.textAlignment = .center
        reconnectSubtitle.numberOfLines = 3

        var retryConfig = UIButton.Configuration.filled()
        retryConfig.title = "Reconnect"
        retryConfig.baseBackgroundColor = UIColor(red: 0.30, green: 0.44, blue: 0.96, alpha: 1)
        retryConfig.baseForegroundColor = .white
        retryConfig.cornerStyle = .medium
        retryConfig.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 18, bottom: 10, trailing: 18)
        reconnectRetryButton.configuration = retryConfig
        reconnectRetryButton.accessibilityIdentifier = "session.reconnect.retry"
        reconnectRetryButton.addAction(UIAction { [weak self] _ in
            self?.session.reconnectInPlace(manual: true)
        }, for: .touchUpInside)

        var disconnectConfig = UIButton.Configuration.tinted()
        disconnectConfig.title = "Disconnect"
        disconnectConfig.baseBackgroundColor = UIColor.white.withAlphaComponent(0.14)
        disconnectConfig.baseForegroundColor = .white
        disconnectConfig.cornerStyle = .medium
        disconnectConfig.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 18, bottom: 10, trailing: 18)
        reconnectDisconnectButton.configuration = disconnectConfig
        reconnectDisconnectButton.accessibilityIdentifier = "session.reconnect.disconnect"
        reconnectDisconnectButton.addAction(UIAction { [weak self] _ in
            self?.releaseHeldInput()
            self?.session.close()
        }, for: .touchUpInside)

        let buttons = UIStackView(arrangedSubviews: [reconnectRetryButton, reconnectDisconnectButton])
        buttons.axis = .horizontal
        buttons.spacing = 10
        buttons.distribution = .fillEqually

        let header = UIStackView(arrangedSubviews: [reconnectSpinner, reconnectIcon])
        header.axis = .horizontal
        header.alignment = .center

        let stack = UIStackView(arrangedSubviews: [header, reconnectTitle, reconnectSubtitle, buttons])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 10
        stack.setCustomSpacing(16, after: reconnectSubtitle)
        stack.translatesAutoresizingMaskIntoConstraints = false

        reconnectCard.contentView.addSubview(stack)
        reconnectBackdrop.addSubview(reconnectCard)
        view.addSubview(reconnectBackdrop)

        NSLayoutConstraint.activate([
            reconnectBackdrop.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            reconnectBackdrop.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            reconnectBackdrop.topAnchor.constraint(equalTo: view.topAnchor),
            reconnectBackdrop.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            reconnectCard.centerXAnchor.constraint(equalTo: reconnectBackdrop.centerXAnchor),
            reconnectCard.centerYAnchor.constraint(equalTo: reconnectBackdrop.centerYAnchor),
            reconnectCard.widthAnchor.constraint(lessThanOrEqualToConstant: 330),
            reconnectCard.widthAnchor.constraint(greaterThanOrEqualToConstant: 250),
            reconnectCard.leadingAnchor.constraint(greaterThanOrEqualTo: reconnectBackdrop.leadingAnchor, constant: 24),
            reconnectCard.trailingAnchor.constraint(lessThanOrEqualTo: reconnectBackdrop.trailingAnchor, constant: -24),

            stack.leadingAnchor.constraint(equalTo: reconnectCard.contentView.leadingAnchor, constant: 22),
            stack.trailingAnchor.constraint(equalTo: reconnectCard.contentView.trailingAnchor, constant: -22),
            stack.topAnchor.constraint(equalTo: reconnectCard.contentView.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: reconnectCard.contentView.bottomAnchor, constant: -18),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
    }

    private func updateReconnectOverlay(for phase: MobileSession.Phase) {
        let hostLabel = session.name.isEmpty ? "Mac" : session.name
        let shouldShow: Bool
        switch phase {
        case .suspended, .reconnecting:
            shouldShow = true
            reconnectIcon.isHidden = true
            reconnectSpinner.startAnimating()
            reconnectTitle.text = "Reconnecting to \(hostLabel)…"
            reconnectSubtitle.text = "Restoring your Mac session"
            reconnectRetryButton.isHidden = true
            var disconnectConfig = reconnectDisconnectButton.configuration
            disconnectConfig?.title = "Disconnect"
            reconnectDisconnectButton.configuration = disconnectConfig
        case .awaitingFrame where frame != nil:
            shouldShow = true
            reconnectIcon.isHidden = true
            reconnectSpinner.startAnimating()
            reconnectTitle.text = "Reconnecting to \(hostLabel)…"
            reconnectSubtitle.text = "Waiting for picture…"
            reconnectRetryButton.isHidden = true
            var disconnectConfig = reconnectDisconnectButton.configuration
            disconnectConfig?.title = "Disconnect"
            reconnectDisconnectButton.configuration = disconnectConfig
        case .reconnectFailed(let message):
            shouldShow = true
            reconnectSpinner.stopAnimating()
            reconnectIcon.isHidden = false
            reconnectTitle.text = session.canReconnect ? "Connection Paused" : "Session Ended"
            reconnectSubtitle.text = message
            reconnectRetryButton.isHidden = !session.canReconnect
            var disconnectConfig = reconnectDisconnectButton.configuration
            disconnectConfig?.title = session.canReconnect ? "Disconnect" : "Back to Connect"
            reconnectDisconnectButton.configuration = disconnectConfig
        default:
            shouldShow = false
            reconnectSpinner.stopAnimating()
        }

        if shouldShow {
            if reconnectBackdrop.isHidden {
                reconnectBackdrop.isHidden = false
                UIView.animate(withDuration: 0.2) {
                    self.reconnectBackdrop.alpha = 1
                }
            } else {
                reconnectBackdrop.alpha = 1
            }
        } else if !reconnectBackdrop.isHidden {
            UIView.animate(withDuration: 0.2, animations: {
                self.reconnectBackdrop.alpha = 0
            }, completion: { _ in
                if self.session.phase == .viewing {
                    self.reconnectBackdrop.isHidden = true
                }
            })
        }
    }

    private func updateDisplayBanner(_ change: MobileSession.DisplayChange) {
        switch change {
        case .idle:
            bannerSpinner.stopAnimating()
            displayBanner.isHidden = true
        case .waiting:
            bannerIcon.isHidden = true
            bannerRetryButton.isHidden = true
            bannerCopyButton.isHidden = true
            bannerDismissButton.isHidden = true
            bannerSpinner.startAnimating()
            if case .fit = session.lastDisplayAction {
                bannerMessage.text = "Fitting Mac screen to iPad…"
            } else {
                bannerMessage.text = "Switching Mac display…"
            }
            displayBanner.isHidden = false
        case .failed(let message):
            bannerSpinner.stopAnimating()
            bannerIcon.isHidden = false
            bannerRetryButton.isHidden = session.lastDisplayAction == nil
            bannerCopyButton.isHidden = false
            bannerDismissButton.isHidden = false
            bannerMessage.text = message
            displayBanner.isHidden = false
        }
    }

    private func retryLastDisplayAction() {
        guard let action = session.lastDisplayAction else { return }
        switch action {
        case .fit(let previousSize):
            let target = fitViewport ?? previousSize
            fitResizeTask?.cancel()
            if !session.displayLayout.isFitted { prepareDisplaySwitch() }
            requestFit(target, reason: "retry")
        case .physical(let display):
            prepareDisplaySwitch()
            session.selectDisplay(display)
        }
    }

    private func copyDiagnostics(fromBanner: Bool) {
        UIPasteboard.general.string = session.diagnosticReport()
        guard fromBanner else { return }
        copiedNoticeTask?.cancel()
        var config = bannerCopyButton.configuration
        config?.title = "Copied"
        bannerCopyButton.configuration = config
        copiedNoticeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled, let self else { return }
            var reset = self.bannerCopyButton.configuration
            reset?.title = "Copy Log"
            self.bannerCopyButton.configuration = reset
        }
    }

    private func installKeyboard() {
        let guide = view.keyboardLayoutGuide
        guide.followsUndockedKeyboard = true
        let tracker = UIView()
        tracker.translatesAutoresizingMaskIntoConstraints = false
        tracker.isUserInteractionEnabled = false
        view.addSubview(tracker)
        NSLayoutConstraint.activate([
            tracker.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            tracker.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            tracker.topAnchor.constraint(equalTo: guide.topAnchor),
            tracker.bottomAnchor.constraint(equalTo: guide.bottomAnchor),
        ])

        textInput.onText = { [weak self] text in
            guard let self else { return }
            guard textInput.isFirstResponder else { return }
            session.text(text, lockScreenOnly: lockScreenTyping)
        }
        textInput.onKey = { [weak self] code in self?.editingKey(code) }
        textInput.onEnd = { [weak self] in
            guard let self else { return }
            focusWhileEditing?.cancel()
            keyboardButton.isSelected = false
            if lockScreenTyping {
                textInput.resetDraft(secure: secureField)
                lockScreenTyping = false
                view.setNeedsLayout()
            }
        }
        let tools = UIToolbar()
        func key(_ title: String, _ code: UInt16) -> UIBarButtonItem {
            let item = UIBarButtonItem(title: title, primaryAction: UIAction { [weak self] _ in self?.editingKey(code) })
            item.accessibilityIdentifier = "session.editingKey.\(code)"
            return item
        }
        tools.items = [key("Esc", 53), key("Tab", 48), key("←", 123), key("↑", 126), key("↓", 125), key("→", 124),
                       .flexibleSpace(), UIBarButtonItem(title: "Done", primaryAction: UIAction { [weak self] _ in self?.hideKeyboard() })]
        tools.sizeToFit()
        textInput.inputAccessoryView = tools
        view.insertSubview(textInput, belowSubview: canvas)
    }

    private func installGestures() {
        let touches = [NSNumber(value: UITouch.TouchType.direct.rawValue), NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        let pointer = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        let tap = UITapGestureRecognizer(target: self, action: #selector(touchTapped))
        tap.allowedTouchTypes = touches
        canvas.addGestureRecognizer(tap)
        let twoFingerTap = UITapGestureRecognizer(target: self, action: #selector(twoFingerTapped))
        twoFingerTap.numberOfTouchesRequired = 2
        twoFingerTap.allowedTouchTypes = touches
        canvas.addGestureRecognizer(twoFingerTap)
        let mouseTap = UITapGestureRecognizer(target: self, action: #selector(pointerTapped))
        mouseTap.allowedTouchTypes = pointer
        mouseTap.buttonMaskRequired = .primary
        canvas.addGestureRecognizer(mouseTap)
        let secondary = UITapGestureRecognizer(target: self, action: #selector(rightClicked))
        secondary.allowedTouchTypes = pointer
        secondary.buttonMaskRequired = .secondary
        canvas.addGestureRecognizer(secondary)
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(longPressed))
        hold.allowedTouchTypes = touches
        hold.minimumPressDuration = 0.35
        hold.allowableMovement = 14
        canvas.addGestureRecognizer(hold)
        let drag = UIPanGestureRecognizer(target: self, action: #selector(dragged))
        drag.maximumNumberOfTouches = 1
        drag.allowedTouchTypes = touches
        canvas.addGestureRecognizer(drag)
        let pointerDrag = UIPanGestureRecognizer(target: self, action: #selector(pointerDragged))
        pointerDrag.maximumNumberOfTouches = 1
        pointerDrag.allowedTouchTypes = pointer
        canvas.addGestureRecognizer(pointerDrag)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned))
        pan.minimumNumberOfTouches = 2
        pan.maximumNumberOfTouches = 2
        pan.allowedTouchTypes = touches
        pan.delegate = self
        twoFingerPanGesture = pan
        canvas.addGestureRecognizer(pan)
        let wheel = UIPanGestureRecognizer(target: self, action: #selector(wheeled))
        wheel.allowedScrollTypesMask = .all
        wheel.allowedTouchTypes = []
        canvas.addGestureRecognizer(wheel)
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched))
        pinch.delegate = self
        twoFingerPinchGesture = pinch
        canvas.addGestureRecognizer(pinch)
        canvas.addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hovered)))
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        (gestureRecognizer is UIPinchGestureRecognizer && (other as? UIPanGestureRecognizer)?.minimumNumberOfTouches == 2) ||
        (other is UIPinchGestureRecognizer && (gestureRecognizer as? UIPanGestureRecognizer)?.minimumNumberOfTouches == 2)
    }

    private func bindSession() {
        session.frames.sink { [weak self] in self?.display($0) }.store(in: &subscriptions)
        session.focus.sink { [weak self] in self?.updateFocus($0) }.store(in: &subscriptions)
        session.$name.sink { [weak self] in self?.hostname.text = $0 }.store(in: &subscriptions)
        session.$phase.combineLatest(session.$inputAllowed).sink { [weak self] phase, allowed in
            guard let self else { return }
            keyboardButton.isEnabled = phase == .viewing && allowed
            if phase == .awaitingFrame && frame == nil {
                loader.startAnimating()
                setPillCollapsed(false, animated: false)
            } else {
                loader.stopAnimating()
            }
            if phase == .suspended || phase == .reconnecting {
                autoCollapseTask?.cancel()
                releaseHeldInput()
                hideKeyboard()
                didOpenLockScreenKeyboard = false
                autoFitTriggered = false
            } else if case .reconnectFailed = phase {
                autoCollapseTask?.cancel()
                releaseHeldInput()
                hideKeyboard()
            }
            if !allowed { hideKeyboard() }
            if phase == .viewing {
                scheduleAutoCollapse()
                triggerAutoFitIfNeeded()
            }
            updateReconnectOverlay(for: phase)
            updateCursorOverlay()
        }.store(in: &subscriptions)
        session.$displayLayout.combineLatest(session.$displayChange, session.$phase, session.$inputAllowed)
            .sink { [weak self] layout, change, phase, input in
                guard let self else { return }
                let wasLocked = lastDisplayLocked
                lastDisplayLocked = layout.locked
                if layout.locked {
                    autoFitTriggered = false
                    if !wasLocked { releaseHeldInput(lockScreenOnly: true) }
                    if textInput.isFirstResponder, !lockScreenTyping {
                        lockScreenTyping = true
                        textInput.resetDraft(secure: true)
                        textInput.reloadInputViews()
                    }
                    DispatchQueue.main.async { [weak self] in
                        self?.openLockScreenKeyboardIfNeeded()
                    }
                } else {
                    didOpenLockScreenKeyboard = false
                    if wasLocked { releaseHeldInput(lockScreenOnly: true) }
                    if lockScreenTyping { hideKeyboard() }
                }
                updateDisplayMenu(layout, change: change, phase: phase, input: input)
                if phase == .viewing, !layout.locked { triggerAutoFitIfNeeded() }
                view.setNeedsLayout()
            }.store(in: &subscriptions)
        session.$liveFPS.combineLatest(session.$rttMs, session.$transport, session.$secured)
            .sink { [weak self] fps, rtt, _, _ in
                guard let self else { return }
                compactLabel.text = fps > 0 ? "\(fps)fps" : ""
                compactDot.backgroundColor = session.phase == .viewing ? .systemGreen : .systemOrange
                if session.displayChange == .idle, session.phase == .viewing {
                    updateStatusLine(fps: fps, rtt: rtt)
                }
            }.store(in: &subscriptions)
        session.$audioEnabled.combineLatest(session.$audioAllowed)
            .sink { [weak self] _, _ in
                self?.updateAudioButtonUI()
            }.store(in: &subscriptions)
        prefs.$adaptiveResolution.dropFirst().sink { [weak self] _ in
            self?.scheduleFitResize(immediate: true)
        }.store(in: &subscriptions)
        prefs.$hiDPIMode.dropFirst().sink { [weak self] _ in
            self?.scheduleFitResize(immediate: true)
        }.store(in: &subscriptions)
        prefs.$targetFPS.combineLatest(prefs.$imageQuality).dropFirst().sink { [weak self] _, quality in
            guard let self else { return }
            self.session.updateStreamOptions(fps: self.prefs.effectiveFPS, quality: quality)
        }.store(in: &subscriptions)
        prefs.$inputMode.sink { [weak self] _ in
            guard let self else { return }
            self.releaseHeldInput()
            self.updateInputModeUI()
            self.ensureVirtualCursor()
            self.updateCursorOverlay()
            if self.prefs.inputMode == .trackpad, let cursor = self.globalCursorPoint() {
                self.session.mouse(cursor, kind: 0, button: 0)
            }
        }.store(in: &subscriptions)
        if let frame = session.latestFrame { display(frame) }
    }

    private func toggleSessionAudio() {
        guard session.audioAllowed else { return }
        selectionHaptic.selectionChanged()
        session.setAudioEnabled(!session.audioEnabled)
        scheduleAutoCollapse()
    }

    private func updateAudioButtonUI() {
        let active = session.audioAllowed && session.audioEnabled
        var config = audioButton.configuration ?? .plain()
        config.image = UIImage(
            systemName: active ? "speaker.wave.2" : "speaker.slash",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
        )
        config.baseForegroundColor = session.audioAllowed
            ? (active ? .white : UIColor.white.withAlphaComponent(0.55))
            : UIColor.systemOrange.withAlphaComponent(0.65)
        audioButton.configuration = config
        audioButton.isEnabled = session.audioAllowed
        audioButton.accessibilityLabel = !session.audioAllowed
            ? "Audio Disabled"
            : (active ? "Mute Audio" : "Unmute Audio")
    }

    private func toggleInputMode() {
        selectionHaptic.selectionChanged()
        prefs.inputMode = prefs.inputMode == .touch ? .trackpad : .touch
        scheduleAutoCollapse()
    }

    private func updateInputModeUI() {
        let isMouse = prefs.inputMode == .trackpad
        var config = inputModeButton.configuration ?? .plain()
        config.image = UIImage(
            systemName: prefs.inputMode.icon,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
        )
        config.baseForegroundColor = isMouse ? UIColor(red: 0.56, green: 0.72, blue: 1, alpha: 1) : .white
        config.background.backgroundColor = isMouse ? UIColor(red: 0.30, green: 0.44, blue: 0.96, alpha: 0.28) : .clear
        config.background.cornerRadius = 12
        inputModeButton.configuration = config
        inputModeButton.accessibilityLabel = isMouse ? "Mouse Mode" : "Touch Mode"
    }

    private func triggerAutoFitIfNeeded() {
        guard prefs.autoFitOnConnect, !autoFitTriggered, session.phase == .viewing,
              session.fitAvailable, session.inputAllowed, !session.displayLayout.isFitted,
              !session.displayLayout.locked, session.displayChange == .idle,
              let size = fitViewport else { return }
        autoFitTriggered = true
        requestFit(size, reason: "autoFit")
    }

    private func updateStatusLine(fps: Int, rtt: Int?) {
        let layout = session.displayLayout
        let base: String
        if layout.deferred { base = "Fit applies after unlock" }
        else if !session.inputAllowed { base = "View Only" }
        else if layout.locked { base = "Mac Locked" }
        else if layout.isFitted { base = "Fit to Window" }
        else { base = session.transport }

        var parts = [base]
        if fps > 0 { parts.append("\(fps) fps") }
        if let rtt { parts.append("\(rtt) ms") }
        status.text = parts.joined(separator: " · ")
    }

    private func updateDisplayMenu(_ layout: RemoteDisplayLayout, change: MobileSession.DisplayChange,
                                   phase: MobileSession.Phase, input: Bool) {
        if !layout.isFitted {
            requestedViewport = nil
            requestedHiDPI = nil
        } else if change == .idle, requestedViewport == nil, let active = layout.activeDisplay {
            requestedViewport = active.logicalSize
            requestedHiDPI = prefs.hiDPIMode
        }
        updateDisplayBanner(change)

        let screens = layout.physicalDisplays
        screensButton.isHidden = !session.supportsAdaptiveDisplay && screens.count < 2
        screensButton.isEnabled = phase == .viewing && change != .waiting
        switch change {
        case .waiting: status.text = "Changing display…"
        case .failed(let message): status.text = message
        case .idle:
            if phase == .reconnecting || phase == .suspended { status.text = "Reconnecting…" }
            else if case .reconnectFailed = phase { status.text = "Paused" }
            else if phase == .awaitingFrame { status.text = "Waiting for picture…" }
            else if layout.deferred { status.text = "Fit applies after unlock" }
            else if !input { status.text = "View Only" }
            else if layout.locked { status.text = "Mac Locked" }
            else if layout.isFitted { status.text = "Fit to Window" }
            else {
                updateStatusLine(fps: session.liveFPS, rtt: session.rttMs)
            }
        }

        var actions: [UIMenuElement] = []
        if session.supportsAdaptiveDisplay {
            let hint = session.fitAvailable ? nil : String(localized: "Update ScreenSwoop on the Mac")
            let enabled = session.fitAvailable && input && !layout.locked
            actions.append(UIAction(title: "Fit to Window", subtitle: hint,
                                    image: UIImage(systemName: "arrow.up.left.and.arrow.down.right"),
                                    identifier: UIAction.Identifier("session.fit"),
                                    attributes: enabled ? [] : .disabled,
                                    state: layout.isFitted ? .on : .off) { [weak self] _ in
                guard let self, let size = fitViewport else { return }
                fitResizeTask?.cancel()
                if !layout.isFitted { prepareDisplaySwitch() }
                requestFit(size, reason: "menu")
            })
        }
        if layout.isFitted && screens.isEmpty {
            actions.append(UIAction(title: "Main Physical Display", attributes: layout.locked ? .disabled : []) { [weak self] _ in
                self?.prepareDisplaySwitch()
                self?.session.selectDisplay(nil)
            })
        }
        actions += screens.map { display in
            UIAction(title: display.title, attributes: layout.locked ? .disabled : [],
                     state: display.id == layout.current ? .on : .off) { [weak self] _ in
                self?.prepareDisplaySwitch()
                self?.session.selectDisplay(display)
            }
        }
        let copyLog = UIAction(title: "Copy Debug Log", image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
            self?.copyDiagnostics(fromBanner: false)
        }
        actions.append(UIMenu(title: "", options: .displayInline, children: [copyLog]))
        screensButton.menu = UIMenu(title: "Remote displays", children: actions)
    }

    private var fitViewport: CGSize? {
        prefs.adaptiveResolution.viewportSize(for: canvas.bounds.size, displayScale: traitCollection.displayScale)
    }

    private func prepareDisplaySwitch() {
        fitResizeTask?.cancel()
        releaseHeldInput()
        hideKeyboard()
        zoom = 1
        pan = .zero
    }

    private func requestFit(_ size: CGSize, reason: String = "resize") {
        releaseHeldInput()
        let bounds = canvas.bounds.size
        let scale = max(1, traitCollection.displayScale)
        let physicalSize = CGSize(
            width: (bounds.width * scale).rounded(),
            height: (bounds.height * scale).rounded()
        )
        let hidpi = prefs.hiDPIMode
        session.recordDiagnostic(
            "requestFit reason=\(reason) preset=\(prefs.adaptiveResolution.rawValue) hidpi=\(hidpi.title) target=\(Int(size.width))x\(Int(size.height)) canvas=\(Int(bounds.width))x\(Int(bounds.height)) scale=\(scale)"
        )
        if session.fit(to: size, hidpi: hidpi, clientScale: scale, clientPhysicalSize: physicalSize) {
            requestedViewport = size
            requestedHiDPI = hidpi
        }
    }

    private func scheduleFitResize(immediate: Bool = false) {
        let layout = session.displayLayout
        let hidpi = prefs.hiDPIMode
        guard layout.isFitted, !layout.locked, session.fitAvailable, session.acceptingInput,
              session.displayChange != .waiting, let size = fitViewport,
              size != requestedViewport || hidpi != requestedHiDPI else {
            fitResizeTask?.cancel()
            return
        }
        fitResizeTask?.cancel()
        fitResizeTask = Task { @MainActor [weak self] in
            if !immediate {
                try? await Task.sleep(for: .milliseconds(350))
            }
            guard !Task.isCancelled, let self, session.displayLayout.isFitted,
                  fitViewport == size, prefs.hiDPIMode == hidpi else { return }
            requestFit(size, reason: immediate ? "preset" : "layout")
        }
    }

    private func display(_ incoming: MobileFrame) {
        let changedDisplay = frame?.display != incoming.display || frame?.origin != incoming.origin
        let changedGeometry = frame?.displayRevision != incoming.displayRevision
        if changedGeometry {
            lastTap = nil
            focusedField = nil
            caret = nil
            autoKeyboardTap = nil
            lastFocusResponse = request &+ 1
            focusAfterInput?.cancel()
            if let cur = virtualCursor {
                virtualCursor = CGPoint(
                    x: max(0, min(incoming.desktopSize.width - 1, cur.x)),
                    y: max(0, min(incoming.desktopSize.height - 1, cur.y))
                )
            }
        }
        if changedDisplay {
            zoom = 1
            pan = .zero
            virtualCursor = CGPoint(x: incoming.desktopSize.width / 2, y: incoming.desktopSize.height / 2)
        }
        let changedSize = frame?.desktopSize != incoming.desktopSize
        frame = incoming
        ensureVirtualCursor()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = incoming.image
        if changedGeometry || changedSize { view.setNeedsLayout(); view.layoutIfNeeded() }
        updateCursorOverlay()
        CATransaction.commit()
        openLockScreenKeyboardIfNeeded()
        if changedGeometry { triggerAutoFitIfNeeded() }
    }

    private func ensureVirtualCursor() {
        guard let frame else { return }
        if let existing = virtualCursor {
            virtualCursor = CGPoint(
                x: max(0, min(frame.desktopSize.width - 1, existing.x)),
                y: max(0, min(frame.desktopSize.height - 1, existing.y))
            )
        } else if let lastTap {
            virtualCursor = lastTap
        } else {
            virtualCursor = CGPoint(x: frame.desktopSize.width / 2, y: frame.desktopSize.height / 2)
        }
    }

    private func globalCursorPoint() -> CGPoint? {
        guard let frame, session.canTargetDisplay, frame.displayRevision == session.displayLayout.revision else { return nil }
        ensureVirtualCursor()
        guard let local = virtualCursor else { return nil }
        return CGPoint(x: local.x + frame.origin.x, y: local.y + frame.origin.y)
    }

    private func updateCursorOverlay() {
        guard prefs.inputMode == .trackpad, session.phase == .viewing,
              let viewport, let local = virtualCursor else {
            cursorLayer.isHidden = true
            return
        }
        let viewPoint = CGPoint(
            x: viewport.imageRect.minX + local.x * viewport.scale,
            y: viewport.imageRect.minY + local.y * viewport.scale
        )
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursorLayer.isHidden = false
        cursorLayer.position = viewPoint
        cursorLayer.setDragging(trackpadHoldingButton)
        CATransaction.commit()
    }

    private func moveVirtualCursor(byViewDelta delta: CGPoint, velocity: CGPoint = .zero) -> CGPoint? {
        guard let frame, let viewport, session.canTargetDisplay,
              frame.displayRevision == session.displayLayout.revision else { return nil }
        ensureVirtualCursor()
        guard let current = virtualCursor else { return nil }
        let speed = hypot(velocity.x, velocity.y)
        let accel = 1.0 + min(0.95, speed / 950.0)
        let factor = (CGFloat(prefs.cursorSpeed) * accel) / max(0.05, viewport.scale)
        let nextLocal = CGPoint(
            x: max(0, min(frame.desktopSize.width - 1, current.x + delta.x * factor)),
            y: max(0, min(frame.desktopSize.height - 1, current.y + delta.y * factor))
        )
        virtualCursor = nextLocal

        // Keep cursor in view while zoomed in by gently panning the viewport at edges.
        if zoom > 1 {
            let screenPt = CGPoint(
                x: viewport.imageRect.minX + nextLocal.x * viewport.scale,
                y: viewport.imageRect.minY + nextLocal.y * viewport.scale
            )
            let margin: CGFloat = 36
            var panShift = CGPoint.zero
            if screenPt.x < canvas.bounds.minX + margin { panShift.x = (canvas.bounds.minX + margin) - screenPt.x }
            else if screenPt.x > canvas.bounds.maxX - margin { panShift.x = (canvas.bounds.maxX - margin) - screenPt.x }
            if screenPt.y < canvas.bounds.minY + margin { panShift.y = (canvas.bounds.minY + margin) - screenPt.y }
            else if screenPt.y > canvas.bounds.maxY - margin { panShift.y = (canvas.bounds.maxY - margin) - screenPt.y }
            if panShift != .zero {
                pan.x += panShift.x
                pan.y += panShift.y
                view.setNeedsLayout()
            }
        }
        updateCursorOverlay()
        return CGPoint(x: nextLocal.x + frame.origin.x, y: nextLocal.y + frame.origin.y)
    }

    private func point(_ location: CGPoint, clamp: Bool = false) -> CGPoint? {
        guard let frame, session.canTargetDisplay, frame.displayRevision == session.displayLayout.revision,
              let local = viewport?.remotePoint(at: location, clamp: clamp) else { return nil }
        return CGPoint(x: local.x + frame.origin.x, y: local.y + frame.origin.y)
    }

    @objc private func touchTapped(_ gesture: UITapGestureRecognizer) {
        if prefs.inputMode == .trackpad {
            trackpadClick(button: 1, modifiers: MacHardwareKeyboard.modifiers(gesture.modifierFlags), mayOpenKeyboard: true)
            return
        }
        click(gesture, mayOpenKeyboard: true)
    }

    @objc private func twoFingerTapped(_ gesture: UITapGestureRecognizer) {
        let modifiers = MacHardwareKeyboard.modifiers(gesture.modifierFlags)
        if prefs.inputMode == .trackpad {
            lightHaptic.impactOccurred()
            trackpadClick(button: 2, modifiers: modifiers, mayOpenKeyboard: false)
        } else if let point = point(gesture.location(in: canvas)) {
            lightHaptic.impactOccurred()
            session.click(point, button: 2, modifiers: modifiers)
        }
    }

    @objc private func pointerTapped(_ gesture: UITapGestureRecognizer) { click(gesture, mayOpenKeyboard: false) }

    private func trackpadClick(button: Int32, modifiers: UInt8, mayOpenKeyboard: Bool) {
        guard let global = globalCursorPoint(), let remote = virtualCursor, session.acceptingInput else { return }
        session.click(global, button: button, modifiers: modifiers)
        cursorLayer.pulse(secondary: button == 2)
        guard button == 1 else { return }
        lastTap = remote
        textInput.resetDraft(secure: secureField || lockScreenTyping)
        if !textInput.isFirstResponder { becomeFirstResponder() }
        if mayOpenKeyboard, GCKeyboard.coalesced == nil {
            autoKeyboardTap = (remote, request &+ 1, .now.advanced(by: .milliseconds(850)))
        } else {
            autoKeyboardTap = nil
        }
        scheduleFocusAfterInput()
        if textInput.isFirstResponder { view.setNeedsLayout() }
    }

    private func click(_ gesture: UIGestureRecognizer, mayOpenKeyboard: Bool) {
        let location = gesture.location(in: canvas)
        guard let point = point(location), session.acceptingInput else { return }
        session.click(point, button: 1, modifiers: MacHardwareKeyboard.modifiers(gesture.modifierFlags))
        guard let remote = viewport?.remotePoint(at: location) else { return }
        virtualCursor = remote
        lastTap = remote
        textInput.resetDraft(secure: secureField || lockScreenTyping)
        if !textInput.isFirstResponder { becomeFirstResponder() }
        if mayOpenKeyboard, GCKeyboard.coalesced == nil {
            autoKeyboardTap = (remote, request &+ 1, .now.advanced(by: .milliseconds(850)))
        } else {
            autoKeyboardTap = nil
        }
        scheduleFocusAfterInput()
        if textInput.isFirstResponder { view.setNeedsLayout() }
    }

    @objc private func rightClicked(_ gesture: UIGestureRecognizer) {
        guard gesture.state == .began || gesture is UITapGestureRecognizer,
              let point = point(gesture.location(in: canvas)) else { return }
        session.click(point, button: 2, modifiers: MacHardwareKeyboard.modifiers(gesture.modifierFlags))
    }

    @objc private func longPressed(_ gesture: UILongPressGestureRecognizer) {
        let modifiers = MacHardwareKeyboard.modifiers(gesture.modifierFlags)
        if prefs.inputMode == .touch {
            if gesture.state == .began, let point = point(gesture.location(in: canvas)) {
                lightHaptic.impactOccurred()
                session.click(point, button: 2, modifiers: modifiers)
            }
            return
        }
        // Trackpad / Mouse mode: long-press + slide performs left-button drag.
        let location = gesture.location(in: canvas)
        switch gesture.state {
        case .began:
            if let start = globalCursorPoint(), session.acceptingInput {
                lightHaptic.impactOccurred()
                trackpadHoldingButton = true
                trackpadLastLocation = location
                dragPoint = start
                session.mouse(start, kind: 0, button: 0, modifiers: modifiers)
                session.mouse(start, kind: 1, button: 1, modifiers: modifiers)
                updateCursorOverlay()
            }
        case .changed:
            guard trackpadHoldingButton, let prev = trackpadLastLocation else { return }
            let delta = CGPoint(x: location.x - prev.x, y: location.y - prev.y)
            trackpadLastLocation = location
            if let next = moveVirtualCursor(byViewDelta: delta) {
                dragPoint = next
                session.mouse(next, kind: 0, button: 1, modifiers: modifiers)
            }
        case .ended, .cancelled, .failed:
            if trackpadHoldingButton, let last = dragPoint ?? globalCursorPoint() {
                session.mouse(last, kind: 2, button: 1, modifiers: modifiers)
            }
            trackpadHoldingButton = false
            trackpadLastLocation = nil
            dragPoint = nil
            updateCursorOverlay()
        default:
            break
        }
    }

    @objc private func hovered(_ gesture: UIHoverGestureRecognizer) {
        let location = gesture.location(in: canvas)
        if let local = viewport?.remotePoint(at: location) {
            virtualCursor = local
        }
        if let point = point(location) {
            session.mouse(point, kind: 0, button: 0, modifiers: MacHardwareKeyboard.modifiers(gesture.modifierFlags))
        }
    }

    @objc private func pointerDragged(_ gesture: UIPanGestureRecognizer) {
        directDrag(gesture)
    }

    @objc private func dragged(_ gesture: UIPanGestureRecognizer) {
        let location = gesture.location(in: canvas)
        let modifiers = MacHardwareKeyboard.modifiers(gesture.modifierFlags)
        if prefs.inputMode == .trackpad {
            switch gesture.state {
            case .began:
                trackpadLastLocation = location
            case .changed:
                let delta = gesture.translation(in: canvas)
                gesture.setTranslation(.zero, in: canvas)
                let velocity = gesture.velocity(in: canvas)
                if let next = moveVirtualCursor(byViewDelta: delta, velocity: velocity) {
                    session.mouse(next, kind: 0, button: 0, modifiers: modifiers)
                }
            case .ended, .cancelled, .failed:
                trackpadLastLocation = nil
            default:
                break
            }
            return
        }
        directDrag(gesture)
    }

    private func directDrag(_ gesture: UIPanGestureRecognizer) {
        let location = gesture.location(in: canvas)
        let modifiers = MacHardwareKeyboard.modifiers(gesture.modifierFlags)
        switch gesture.state {
        case .began:
            let offset = gesture.translation(in: canvas)
            if let start = point(CGPoint(x: location.x - offset.x, y: location.y - offset.y)) {
                dragPoint = start
                session.mouse(start, kind: 0, button: 0, modifiers: modifiers)
                session.mouse(start, kind: 1, button: 1, modifiers: modifiers)
            }
        case .changed:
            if dragPoint != nil, let next = point(location, clamp: true) {
                dragPoint = next
                session.mouse(next, kind: 0, button: 1, modifiers: modifiers)
            }
        case .ended, .cancelled, .failed:
            if let last = dragPoint { session.mouse(last, kind: 2, button: 1, modifiers: modifiers) }
            dragPoint = nil
        default:
            break
        }
    }

    private func resetTwoFingerIntentIfIdle() {
        let panActive = twoFingerPanGesture.map { $0.state == .began || $0.state == .changed } ?? false
        let pinchActive = twoFingerPinchGesture.map { $0.state == .began || $0.state == .changed } ?? false
        if !panActive && !pinchActive {
            twoFingerIntent = .undecided
            twoFingerStartTravel = .zero
        }
    }

    @objc private func pinched(_ gesture: UIPinchGestureRecognizer) {
        switch gesture.state {
        case .began:
            pinchZoom = zoom
            pinchBaselineScale = 1
        case .changed:
            if twoFingerIntent == .scrollOrPan { return }
            let threshold: CGFloat = zoom > 1.02 ? 0.10 : 0.14
            if twoFingerIntent == .undecided {
                guard abs(gesture.scale - 1.0) >= threshold else { return }
                twoFingerIntent = .zoom
                pinchZoom = zoom
                pinchBaselineScale = max(0.2, gesture.scale)
            }
            let relativeScale = gesture.scale / max(0.2, pinchBaselineScale)
            zoom = max(1, min(4, pinchZoom * relativeScale))
            if zoom <= 1.01 {
                zoom = 1
                pan = .zero
            }
            view.setNeedsLayout()
        case .ended, .cancelled, .failed:
            if twoFingerIntent == .zoom && zoom < 1.05 {
                zoom = 1
                pan = .zero
                view.setNeedsLayout()
            }
            resetTwoFingerIntentIfIdle()
        default:
            break
        }
    }

    @objc private func panned(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began:
            panStart = pan
            twoFingerStartTravel = .zero
            scrollRemainder = .zero
            if zoom <= 1 {
                if prefs.inputMode == .trackpad {
                    if let cursor = globalCursorPoint() { session.mouse(cursor, kind: 0, button: 0) }
                } else if let point = point(gesture.location(in: canvas)) {
                    session.mouse(point, kind: 0, button: 0)
                }
            }
        case .changed:
            if twoFingerIntent == .zoom {
                gesture.setTranslation(.zero, in: canvas)
                return
            }
            if twoFingerIntent == .undecided {
                let offset = gesture.translation(in: canvas)
                let travel = hypot(offset.x, offset.y)
                let pinchDrift = abs((twoFingerPinchGesture?.scale ?? 1.0) - 1.0)
                if travel >= 12 && pinchDrift < 0.12 {
                    twoFingerIntent = .scrollOrPan
                    panStart = pan
                } else {
                    return
                }
            }
            if zoom <= 1 {
                emitScroll(from: gesture)
            } else {
                let offset = gesture.translation(in: canvas)
                pan = CGPoint(x: panStart.x + offset.x, y: panStart.y + offset.y)
                view.setNeedsLayout()
            }
        case .ended, .cancelled, .failed:
            resetTwoFingerIntentIfIdle()
        default:
            break
        }
    }

    @objc private func wheeled(_ gesture: UIPanGestureRecognizer) {
        if gesture.state == .began {
            scrollRemainder = .zero
            if prefs.inputMode == .trackpad {
                if let cursor = globalCursorPoint() { session.mouse(cursor, kind: 0, button: 0) }
            } else if let point = point(gesture.location(in: canvas)) {
                session.mouse(point, kind: 0, button: 0)
            }
        }
        emitScroll(from: gesture)
    }

    private func emitScroll(from gesture: UIPanGestureRecognizer) {
        let offset = gesture.translation(in: canvas)
        gesture.setTranslation(.zero, in: canvas)
        let velocity = gesture.velocity(in: canvas)
        let speed = hypot(velocity.x, velocity.y)
        let viewScale = viewport?.scale ?? 1.0
        // Map iPad screen points to calm, Mac-trackpad-like pixel scroll deltas with gentle
        // velocity acceleration (macOS HID scroll injection already feels responsive at ~0.7-1.2x).
        let baseScale = min(1.2, max(0.65, 0.55 / max(0.35, viewScale)))
        let accel = 1.0 + min(0.8, speed / 1200.0)
        let multiplier = baseScale * accel

        scrollRemainder.x += offset.x * multiplier
        scrollRemainder.y += offset.y * multiplier
        let dx = Int32(scrollRemainder.x.rounded(.towardZero))
        let dy = Int32(scrollRemainder.y.rounded(.towardZero))
        if dx != 0 || dy != 0 {
            scrollRemainder.x -= CGFloat(dx)
            scrollRemainder.y -= CGFloat(dy)
            session.scroll(dx: dx, dy: dy, modifiers: MacHardwareKeyboard.modifiers(gesture.modifierFlags))
        }
    }

    private func editingKey(_ code: UInt16) {
        guard textInput.isFirstResponder else { return }
        session.tapKey(code, lockScreenOnly: lockScreenTyping)
        if code != 51 {
            textInput.resetDraft(secure: secureField || lockScreenTyping)
            scheduleFocusAfterInput()
        }
    }

    private func toggleKeyboard() {
        autoKeyboardTap = nil
        if textInput.isFirstResponder { hideKeyboard() } else { showKeyboard() }
    }

    private func showKeyboard() {
        guard session.acceptingInput, !textInput.isFirstResponder else { return }
        if session.displayLayout.locked, !session.canTargetDisplay { return }
        releaseHeldInput()
        textInput.resetDraft(secure: secureField || session.displayLayout.locked)
        guard textInput.becomeFirstResponder() else { return }
        lockScreenTyping = session.displayLayout.locked
        if lockScreenTyping {
            session.focusLoginField()
            didOpenLockScreenKeyboard = true
        }
        keyboardButton.isSelected = true
        guard session.supportsFocus else { return }
        focusWhileEditing?.cancel()
        focusWhileEditing = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled, self?.textInput.isFirstResponder == true else { return }
                self?.queryFocus()
            }
        }
    }

    private func openLockScreenKeyboardIfNeeded() {
        guard session.displayLayout.locked, !didOpenLockScreenKeyboard, session.canTargetDisplay,
              frame?.displayRevision == session.displayLayout.revision,
              view.window?.isKeyWindow == true else { return }
        zoom = 1
        pan = .zero
        lastTap = nil
        if textInput.isFirstResponder {
            session.focusLoginField()
            didOpenLockScreenKeyboard = true
        } else {
            showKeyboard()
        }
        view.setNeedsLayout()
    }

    private func hideKeyboard() {
        autoKeyboardTap = nil
        focusWhileEditing?.cancel()
        if lockScreenTyping {
            textInput.resetDraft(secure: secureField)
            lockScreenTyping = false
            view.setNeedsLayout()
        }
        if textInput.isFirstResponder {
            textInput.resignFirstResponder()
            becomeFirstResponder()
        }
    }

    private func scheduleFocusAfterInput() {
        guard session.supportsFocus else { return }
        focusAfterInput?.cancel()
        focusAfterInput = Task { @MainActor [weak self] in
            for delay in [130, 200] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard !Task.isCancelled else { return }
                self?.queryFocus()
                if self?.autoKeyboardTap == nil { return }
            }
        }
    }

    private func queryFocus() {
        guard let frame else { return }
        request &+= 1
        session.requestFocus(request, display: frame.display)
    }

    private func updateFocus(_ focus: RemoteFocus) {
        guard !lockScreenTyping, frame?.display == focus.display, focus.request >= lastFocusResponse else { return }
        lastFocusResponse = focus.request
        let changed = focusedField != focus.field || caret != focus.caret
        focusedField = focus.field
        caret = focus.caret
        if secureField != focus.secure {
            secureField = focus.secure
            textInput.resetDraft(secure: secureField || lockScreenTyping)
        }
        if let tap = autoKeyboardTap, focus.request >= tap.firstRequest {
            if tap.deadline < .now {
                autoKeyboardTap = nil
            } else if focus.field?.insetBy(dx: -4, dy: -4).contains(tap.point) == true {
                autoKeyboardTap = nil
                showKeyboard()
            }
        }
        if changed, textInput.isFirstResponder { view.setNeedsLayout() }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let unhandled = presses.filter { press in
            guard !textInput.isFirstResponder, session.canTargetDisplay, let key = press.key,
                  let code = MacHardwareKeyboard.keyCode(key.keyCode) else { return true }
            heldKeys[key.keyCode] = code
            session.key(code, down: true, modifiers: MacHardwareKeyboard.modifiers(key.modifierFlags))
            return false
        }
        if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let unhandled = presses.filter { press in
            guard let key = press.key, let code = heldKeys.removeValue(forKey: key.keyCode) else { return true }
            session.key(code, down: false, modifiers: MacHardwareKeyboard.modifiers(key.modifierFlags))
            return false
        }
        if !unhandled.isEmpty { super.pressesEnded(unhandled, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        releaseHeldInput()
        super.pressesCancelled(presses, with: event)
    }

    private func releaseHeldInput(lockScreenOnly: Bool = false) {
        if let last = dragPoint { session.mouse(last, kind: 2, button: 1) }
        dragPoint = nil
        trackpadHoldingButton = false
        trackpadLastLocation = nil
        updateCursorOverlay()
        for code in heldKeys.values { session.key(code, down: false, modifiers: 0, lockScreenOnly: lockScreenOnly) }
        heldKeys.removeAll()
    }
}

/// Crisp macOS-style vector pointer rendered locally at 60/120 Hz for Mouse Mode.
/// Tip hotspot sits at (0, 0) so `position` maps directly to the remote click point.
private final class RemoteCursorLayer: CALayer {
    private let arrow = CAShapeLayer()
    private let dragHalo = CAShapeLayer()
    private let clickRing = CAShapeLayer()

    override init() {
        super.init()
        setup()
    }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    required init?(coder: NSCoder) { nil }

    private func setup() {
        bounds = .zero
        anchorPoint = .zero
        zPosition = 50
        isHidden = true

        // Dragging halo centered on hotspot (0, 0).
        dragHalo.path = UIBezierPath(ovalIn: CGRect(x: -11, y: -11, width: 22, height: 22)).cgPath
        dragHalo.fillColor = UIColor(red: 0.36, green: 0.52, blue: 1.0, alpha: 0.22).cgColor
        dragHalo.strokeColor = UIColor(red: 0.56, green: 0.72, blue: 1.0, alpha: 0.85).cgColor
        dragHalo.lineWidth = 1.5
        dragHalo.isHidden = true
        addSublayer(dragHalo)

        // Click feedback pulse ring.
        clickRing.path = UIBezierPath(ovalIn: CGRect(x: -10, y: -10, width: 20, height: 20)).cgPath
        clickRing.fillColor = UIColor.clear.cgColor
        clickRing.strokeColor = UIColor.white.cgColor
        clickRing.lineWidth = 2
        clickRing.opacity = 0
        addSublayer(clickRing)

        // Classic macOS arrow pointer with hotspot at (0, 0).
        let path = UIBezierPath()
        path.move(to: CGPoint(x: 0, y: 0))
        path.addLine(to: CGPoint(x: 0, y: 19))
        path.addLine(to: CGPoint(x: 4.5, y: 15))
        path.addLine(to: CGPoint(x: 8.2, y: 22.5))
        path.addLine(to: CGPoint(x: 11.1, y: 21.1))
        path.addLine(to: CGPoint(x: 7.4, y: 13.7))
        path.addLine(to: CGPoint(x: 13.5, y: 13.7))
        path.close()

        arrow.path = path.cgPath
        arrow.fillColor = UIColor.black.cgColor
        arrow.strokeColor = UIColor.white.cgColor
        arrow.lineWidth = 1.4
        arrow.lineJoin = .round
        arrow.shadowColor = UIColor.black.cgColor
        arrow.shadowOpacity = 0.45
        arrow.shadowRadius = 2.5
        arrow.shadowOffset = CGSize(width: 0, height: 1.5)
        addSublayer(arrow)
    }

    func setDragging(_ dragging: Bool) {
        dragHalo.isHidden = !dragging
    }

    func pulse(secondary: Bool) {
        clickRing.removeAllAnimations()
        clickRing.strokeColor = (secondary ? UIColor.systemOrange : UIColor(red: 0.56, green: 0.72, blue: 1.0, alpha: 1)).cgColor
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.4
        scale.toValue = 1.65
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.9
        fade.toValue = 0.0
        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = 0.24
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        clickRing.add(group, forKey: "pulse")
    }
}
