import AppKit
import SwiftUI

/// Normalizes full-width ASCII and Chinese/CJK IME punctuation to half-width ASCII.
/// Used as a fallback for third-party Chinese IMEs that remain active despite
/// Roman input source restrictions.
public enum PasswordInputNormalizer {
    public struct Result: Equatable {
        public let text: String
        public let cursorUTF16Offset: Int
    }

    public static func normalizeFullWidthSymbols(_ input: String) -> String {
        guard !input.isEmpty else { return input }
        var output = ""
        output.reserveCapacity(input.count)

        let scalars = Array(input.unicodeScalars)
        var i = 0
        while i < scalars.count {
            let scalar = scalars[i]
            // macOS Chinese Pinyin maps Shift+- to "——" and Shift+6 to "……".
            if i + 1 < scalars.count {
                let next = scalars[i + 1]
                if scalar == "\u{2014}" && next == "\u{2014}" {
                    output.append("_")
                    i += 2
                    continue
                }
                if scalar == "\u{2026}" && next == "\u{2026}" {
                    output.append("^")
                    i += 2
                    continue
                }
            }

            if scalar.value >= 0xFF01 && scalar.value <= 0xFF5E,
               let halfWidth = UnicodeScalar(scalar.value - 0xFEE0) {
                output.unicodeScalars.append(halfWidth)
            } else if let mapped = cjkPunctuationMap[scalar] {
                output.append(mapped)
            } else {
                output.unicodeScalars.append(scalar)
            }
            i += 1
        }
        return output
    }

    public static func normalizeFullWidthSymbols(_ input: String, cursorUTF16Offset: Int) -> Result {
        let nsInput = input as NSString
        let clampedOffset = max(0, min(cursorUTF16Offset, nsInput.length))
        let prefix = nsInput.substring(to: clampedOffset)
        let suffix = nsInput.substring(from: clampedOffset)
        let normalizedPrefix = normalizeFullWidthSymbols(prefix)
        let normalizedSuffix = normalizeFullWidthSymbols(suffix)
        return Result(
            text: normalizedPrefix + normalizedSuffix,
            cursorUTF16Offset: (normalizedPrefix as NSString).length
        )
    }

    private static let cjkPunctuationMap: [UnicodeScalar: Character] = [
        "\u{3000}": " ",   // Ideographic space
        "\u{3002}": ".",   // 。
        "\u{3001}": "\\",  // 、 (Simplified Chinese Pinyin backslash key)
        "\u{00B7}": "`",   // · (Chinese Pinyin backtick key)
        "\u{00A5}": "$",   // ¥ (Chinese Pinyin Shift+4)
        "\u{FFE5}": "$",   // ￥ (Fullwidth yen sign)
        "\u{2026}": "^",   // …
        "\u{2014}": "_",   // —
        "\u{3010}": "[",   // 【
        "\u{3011}": "]",   // 】
        "\u{300C}": "{",   // 「
        "\u{300D}": "}",   // 」
        "\u{300E}": "{",   // 『
        "\u{300F}": "}",   // 』
        "\u{300A}": "<",   // 《
        "\u{300B}": ">",   // 》
        "\u{2018}": "'",   // ‘
        "\u{2019}": "'",   // ’
        "\u{201C}": "\"",  // “
        "\u{201D}": "\"",  // ”
    ]
}

/// Password input that selects a Roman keyboard while typing and converts any
/// remaining typed full-width IME symbols to half-width ASCII. Paste and
/// macOS Password AutoFill retain the original characters.
public struct ConnectionPasswordField: NSViewRepresentable {
    public let prompt: String
    @Binding public var text: String
    public var revealed: Bool
    public var contentType: NSTextContentType?
    public var isFocused: Binding<Bool>?
    public var onSubmit: (() -> Void)?

    public init(
        prompt: String,
        text: Binding<String>,
        revealed: Bool = false,
        contentType: NSTextContentType? = .password,
        isFocused: Binding<Bool>? = nil,
        onSubmit: (() -> Void)? = nil
    ) {
        self.prompt = prompt
        self._text = text
        self.revealed = revealed
        self.contentType = contentType
        self.isFocused = isFocused
        self.onSubmit = onSubmit
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, isFocused: isFocused, onSubmit: onSubmit)
    }

    public func makeNSView(context: Context) -> ConnectionPasswordContainerView {
        let container = ConnectionPasswordContainerView(contentType: contentType)
        container.setDelegate(context.coordinator)
        container.setRevealed(revealed)
        return container
    }

    public func updateNSView(_ container: ConnectionPasswordContainerView, context: Context) {
        context.coordinator.text = $text
        context.coordinator.isFocused = isFocused
        context.coordinator.onSubmit = onSubmit

        let controlSize: NSControl.ControlSize = context.environment.controlSize == .large ? .large : .regular
        container.configure(
            prompt: prompt,
            text: text,
            revealed: revealed,
            contentType: contentType,
            controlSize: controlSize,
            isEnabled: context.environment.isEnabled
        )

        if let desiredFocus = isFocused?.wrappedValue {
            container.syncFocus(desiredFocus)
        }
    }

    public func sizeThatFits(_ proposal: ProposedViewSize, nsView: ConnectionPasswordContainerView, context: Context) -> CGSize? {
        let height = nsView.activeField.intrinsicContentSize.height
        let width = proposal.width ?? nsView.fittingSize.width
        return CGSize(width: max(0, width), height: height > 0 ? height : 24)
    }

    public final class Coordinator: NSObject, NSTextFieldDelegate {
        public var text: Binding<String>
        public var isFocused: Binding<Bool>?
        public var onSubmit: (() -> Void)?

        public init(text: Binding<String>, isFocused: Binding<Bool>?, onSubmit: (() -> Void)?) {
            self.text = text
            self.isFocused = isFocused
            self.onSubmit = onSubmit
        }

        public func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            var currentText = field.stringValue
            if shouldNormalizeTypedInput(in: field, currentEvent: NSApp?.currentEvent) {
                let editor = field.currentEditor() as? NSTextView
                let cursorOffset = editor?.selectedRange().location ?? (currentText as NSString).length
                let normalized = PasswordInputNormalizer.normalizeFullWidthSymbols(
                    currentText,
                    cursorUTF16Offset: cursorOffset
                )
                if normalized.text != currentText {
                    currentText = normalized.text
                    field.stringValue = currentText
                    editor?.selectedRange = NSRange(location: normalized.cursorUTF16Offset, length: 0)
                }
            }
            if text.wrappedValue != currentText {
                text.wrappedValue = currentText
            }
        }

        public func controlTextDidBeginEditing(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            if let editor = field.currentEditor() as? NSTextView {
                Self.disableSmartSubstitutions(on: editor)
            }
            if isFocused?.wrappedValue != true {
                DispatchQueue.main.async { [weak self] in
                    self?.isFocused?.wrappedValue = true
                }
            }
        }

        public func controlTextDidEndEditing(_ notification: Notification) {
            guard let field = notification.object as? NSTextField,
                  let container = field.superview as? ConnectionPasswordContainerView,
                  !container.isSwappingFields else { return }
            if isFocused?.wrappedValue == true {
                DispatchQueue.main.async { [weak self] in
                    self?.isFocused?.wrappedValue = false
                }
            }
        }

        public func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)), let onSubmit {
                onSubmit()
                return true
            }
            return false
        }

        public func shouldNormalizeTypedInput(in field: NSTextField, currentEvent: NSEvent?) -> Bool {
            if let editor = field.currentEditor() as? NSTextView, editor.hasMarkedText() {
                return false
            }
            guard let event = currentEvent, event.type == .keyDown else {
                // Paste via menu, context menu, or Password AutoFill does not originate from keyDown.
                return false
            }
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if modifiers.contains(.command) || modifiers.contains(.control) {
                // Preserve Cmd+V pastes and control shortcuts.
                return false
            }
            return true
        }

        public static func disableSmartSubstitutions(on editor: NSTextView) {
            editor.isAutomaticQuoteSubstitutionEnabled = false
            editor.isAutomaticDashSubstitutionEnabled = false
            editor.isAutomaticTextReplacementEnabled = false
            editor.isAutomaticSpellingCorrectionEnabled = false
            editor.isContinuousSpellCheckingEnabled = false
            editor.isAutomaticTextCompletionEnabled = false
            editor.smartInsertDeleteEnabled = false
        }
    }
}

public final class ConnectionPasswordContainerView: NSView {
    public let secureField = NSSecureTextField()
    public let plainField = NSTextField()
    public private(set) var isRevealed = false
    public private(set) var isSwappingFields = false
    private var pendingFocus = false

    public var activeField: NSTextField {
        isRevealed ? plainField : secureField
    }

    public init(contentType: NSTextContentType?) {
        super.init(frame: .zero)
        for field in [secureField, plainField] {
            Self.configureBaseField(field, contentType: contentType)
            field.translatesAutoresizingMaskIntoConstraints = false
            addSubview(field)
            NSLayoutConstraint.activate([
                field.leadingAnchor.constraint(equalTo: leadingAnchor),
                field.trailingAnchor.constraint(equalTo: trailingAnchor),
                field.topAnchor.constraint(equalTo: topAnchor),
                field.bottomAnchor.constraint(equalTo: bottomAnchor)
            ])
        }
        plainField.isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: activeField.intrinsicContentSize.height)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if pendingFocus, window != nil {
            pendingFocus = false
            focusActiveField()
        }
    }

    public func setDelegate(_ delegate: NSTextFieldDelegate) {
        secureField.delegate = delegate
        plainField.delegate = delegate
    }

    public func setRevealed(_ revealed: Bool) {
        guard revealed != isRevealed else { return }
        let outgoing = activeField
        let incoming = revealed ? plainField : secureField
        let wasFocused = isFieldFirstResponder(outgoing)
        let selection = outgoing.currentEditor()?.selectedRange

        isSwappingFields = true
        defer { isSwappingFields = false }

        incoming.stringValue = outgoing.stringValue
        isRevealed = revealed
        outgoing.isHidden = true
        incoming.isHidden = false

        if wasFocused {
            window?.makeFirstResponder(incoming)
            if let selection, let editor = incoming.currentEditor() {
                let length = (incoming.stringValue as NSString).length
                let loc = min(selection.location, length)
                let len = min(selection.length, max(0, length - loc))
                editor.selectedRange = NSRange(location: loc, length: len)
            }
        }
    }

    public func configure(
        prompt: String,
        text: String,
        revealed: Bool,
        contentType: NSTextContentType?,
        controlSize: NSControl.ControlSize,
        isEnabled: Bool
    ) {
        if revealed != isRevealed {
            setRevealed(revealed)
        }

        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize(for: controlSize))
        for field in [secureField, plainField] {
            let sizeChanged = field.controlSize != controlSize
            field.controlSize = controlSize
            field.font = font
            field.placeholderString = prompt
            field.setAccessibilityLabel(prompt)
            field.contentType = contentType
            field.isEnabled = isEnabled
            if sizeChanged {
                field.invalidateIntrinsicContentSize()
            }
        }

        let hasMarkedText = (activeField.currentEditor() as? NSTextView)?.hasMarkedText() == true
        if !hasMarkedText, activeField.stringValue != text {
            activeField.stringValue = text
        }
        let inactiveField = isRevealed ? secureField : plainField
        if inactiveField.stringValue != text {
            inactiveField.stringValue = text
        }
    }

    public func syncFocus(_ desiredFocus: Bool) {
        guard desiredFocus else {
            pendingFocus = false
            return
        }
        guard !isFieldFirstResponder(activeField) else { return }
        if window != nil {
            DispatchQueue.main.async { [weak self] in
                self?.focusActiveField()
            }
        } else {
            pendingFocus = true
        }
    }

    private func focusActiveField() {
        guard activeField.isEnabled, let window, !isFieldFirstResponder(activeField) else { return }
        window.makeFirstResponder(activeField)
    }

    private func isFieldFirstResponder(_ field: NSTextField) -> Bool {
        guard let firstResponder = window?.firstResponder else { return false }
        if firstResponder === field { return true }
        if let editor = field.currentEditor(), firstResponder === editor { return true }
        return false
    }

    private static func configureBaseField(_ field: NSTextField, contentType: NSTextContentType?) {
        field.bezelStyle = .roundedBezel
        field.isBezeled = true
        field.drawsBackground = true
        field.isEditable = true
        field.isSelectable = true
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.contentType = contentType
        (field.cell as? NSTextFieldCell)?.allowedInputSourceLocales = [NSAllRomanInputSourcesLocaleIdentifier]
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.required, for: .vertical)
    }
}
