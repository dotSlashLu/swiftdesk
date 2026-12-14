import SwiftUI
import UIKit

@main
struct MobileProbeApp: App {
    var body: some Scene {
        WindowGroup {
            KeyboardProbe().ignoresSafeArea()
        }
    }
}

private struct KeyboardProbe: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> KeyboardProbeController {
        KeyboardProbeController()
    }

    func updateUIViewController(_ controller: KeyboardProbeController, context: Context) {}
}

private final class KeyboardTextView: UITextView {
    var didUnmarkText: (() -> Void)?

    override func unmarkText() {
        super.unmarkText()
        didUnmarkText?()
    }
}

final class KeyboardProbeController: UIViewController, UITextViewDelegate {
    private let canvas = UIView()
    private let desktopImage = UIImageView()
    private let textInput = KeyboardTextView()
    private var fieldElements: [DemoField: UIAccessibilityElement] = [:]
    private var viewport: RemoteViewport?
    private var focus: DemoField?
    private var values: [DemoField: String] = [:]

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.06, green: 0.09, blue: 0.15, alpha: 1)

        let title = UILabel()
        title.text = "Remote desktop"
        title.font = .preferredFont(forTextStyle: .headline)
        title.textColor = .white

        var configuration = UIButton.Configuration.gray()
        configuration.title = "Keyboard"
        configuration.image = UIImage(systemName: "keyboard")
        configuration.imagePadding = 6
        configuration.baseForegroundColor = .white
        let keyboardButton = UIButton(configuration: configuration)
        keyboardButton.accessibilityIdentifier = "remote.keyboard"
        keyboardButton.addTarget(self, action: #selector(toggleKeyboard), for: .touchUpInside)

        let toolbar = UIStackView(arrangedSubviews: [title, UIView(), keyboardButton])
        toolbar.alignment = .center
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(toolbar)

        canvas.translatesAutoresizingMaskIntoConstraints = false
        canvas.clipsToBounds = true
        canvas.addSubview(desktopImage)
        canvas.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapDesktop)))
        view.addSubview(canvas)
        for field in DemoField.allCases {
            let element = UIAccessibilityElement(accessibilityContainer: canvas)
            element.accessibilityIdentifier = "remote.field.\(field.rawValue)"
            element.accessibilityLabel = field.label
            element.accessibilityTraits = .button
            fieldElements[field] = element
        }
        canvas.accessibilityElements = DemoField.allCases.compactMap { fieldElements[$0] }

        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            toolbar.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 16),
            toolbar.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -16),
            toolbar.topAnchor.constraint(equalTo: safe.topAnchor),
            toolbar.heightAnchor.constraint(equalToConstant: 48),
            canvas.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
            canvas.topAnchor.constraint(equalTo: toolbar.bottomAnchor),
            canvas.bottomAnchor.constraint(equalTo: safe.bottomAnchor),
        ])

        // Pin a view to the guide so keyboard motion drives layout while the canvas keeps its size.
        let guide = view.keyboardLayoutGuide
        guide.followsUndockedKeyboard = true
        let keyboardTracker = UIView()
        keyboardTracker.translatesAutoresizingMaskIntoConstraints = false
        keyboardTracker.isUserInteractionEnabled = false
        view.addSubview(keyboardTracker)
        NSLayoutConstraint.activate([
            keyboardTracker.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            keyboardTracker.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            keyboardTracker.topAnchor.constraint(equalTo: guide.topAnchor),
            keyboardTracker.bottomAnchor.constraint(equalTo: guide.bottomAnchor),
        ])

        // The mock host paints committed text into the frame. The local text view owns composition.
        textInput.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        textInput.backgroundColor = .clear
        textInput.textColor = .clear
        textInput.tintColor = .clear
        textInput.accessibilityElementsHidden = true
        textInput.autocapitalizationType = .none
        textInput.autocorrectionType = .no
        textInput.spellCheckingType = .no
        textInput.inlinePredictionType = .no
        textInput.delegate = self
        textInput.didUnmarkText = { [weak self] in self?.commitTextIfReady() }
        let accessory = UIToolbar()
        let tab = UIBarButtonItem(title: "Tab", style: .plain, target: self, action: #selector(moveFocus))
        tab.accessibilityIdentifier = "remote.tab"
        accessory.items = [tab, .flexibleSpace()]
        accessory.sizeToFit()
        textInput.inputAccessoryView = accessory
        view.insertSubview(textInput, belowSubview: canvas)
        redrawDesktop()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let keyboard = view.convert(view.keyboardLayoutGuide.layoutFrame, to: canvas)
        viewport = RemoteViewport(desktopSize: DemoDesktop.size, viewport: canvas.bounds, focus: focus?.rect, keyboard: keyboard)
        guard let viewport else { return }
        desktopImage.frame = viewport.imageRect
        for (field, element) in fieldElements {
            element.accessibilityFrameInContainerSpace = viewport.viewRect(for: field.rect).intersection(canvas.bounds)
        }
    }

    @objc private func tapDesktop(_ gesture: UITapGestureRecognizer) {
        guard let point = viewport?.remotePoint(at: gesture.location(in: canvas)),
              let field = DemoField.allCases.first(where: { $0.rect.contains(point) }) else { return }
        setFocus(field)
        textInput.becomeFirstResponder()
    }

    @objc private func toggleKeyboard() {
        if textInput.isFirstResponder {
            textInput.resignFirstResponder()
        } else {
            if focus == nil { setFocus(.title) }
            textInput.becomeFirstResponder()
        }
    }

    @objc private func moveFocus() {
        setFocus(focus?.next ?? .title)
    }

    private func setFocus(_ field: DemoField) {
        guard focus != field else { return }
        focus = field
        textInput.text = values[field, default: ""]
        redrawDesktop()
        view.setNeedsLayout()
    }

    func textViewDidChange(_ textView: UITextView) {
        commitTextIfReady()
    }

    private func commitTextIfReady() {
        guard let focus, textInput.markedTextRange == nil else { return }
        let text = textInput.text ?? ""
        guard values[focus, default: ""] != text else { return }
        values[focus] = text
        redrawDesktop()
    }

    private func redrawDesktop() {
        desktopImage.image = DemoDesktop.render(values: values, focus: focus)
        for (field, element) in fieldElements {
            element.accessibilityValue = values[field] ?? ""
            element.accessibilityTraits = field == focus ? [.button, .selected] : .button
        }
    }
}
