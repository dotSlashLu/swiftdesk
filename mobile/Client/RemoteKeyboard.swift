import UIKit

/// A local editing buffer for UIKit's input methods. Only committed changes in
/// this buffer are applied to the remote field.
final class RemoteTextView: UITextView, UITextViewDelegate {
    var onText: ((String) -> Void)?
    var onKey: ((UInt16) -> Void)?
    var onEnd: (() -> Void)?
    private var committed = ""
    private var commitScheduled = false

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 1, height: 1), textContainer: nil)
        backgroundColor = .clear
        textColor = .clear
        tintColor = .clear
        accessibilityElementsHidden = true
        autocapitalizationType = .none
        autocorrectionType = .no
        spellCheckingType = .no
        inlinePredictionType = .no
        smartQuotesType = .no
        smartDashesType = .no
        delegate = self
    }

    required init?(coder: NSCoder) { nil }

    func resetDraft(secure: Bool) {
        committed = ""
        text = ""
        isSecureTextEntry = secure
    }

    override func unmarkText() {
        super.unmarkText()
        scheduleCommit()
    }

    override func deleteBackward() {
        if text.isEmpty, markedTextRange == nil {
            onKey?(51)
        } else {
            super.deleteBackward()
        }
    }

    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        guard markedTextRange == nil else { return true }
        if text == "\n" || text == "\t" {
            commitIfReady()
            onKey?(text == "\n" ? 36 : 48)
            return false
        }
        return true
    }

    func textViewDidChange(_ textView: UITextView) { scheduleCommit() }
    func textViewDidEndEditing(_ textView: UITextView) { onEnd?() }

    private func scheduleCommit() {
        guard !commitScheduled else { return }
        commitScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.commitScheduled = false
            self.commitIfReady()
        }
    }

    private func commitIfReady() {
        guard markedTextRange == nil, let current = text, current != committed else { return }
        let prefix = zip(committed, current).prefix(while: { $0.0 == $0.1 }).count
        for _ in 0..<(committed.count - prefix) { onKey?(51) }
        let inserted = current.dropFirst(prefix)
        if !inserted.isEmpty { onText?(String(inserted)) }
        committed = current
        if committed.count > 128 { resetDraft(secure: isSecureTextEntry) }
    }
}

enum MacHardwareKeyboard {
    // UIKit reports USB HID usages. The Mac host's Map mode expects Quartz key codes.
    private static let letters: [UInt16] = [0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46,
                                             45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6]
    private static let numberRow: [UInt16] = [18, 19, 20, 21, 23, 22, 26, 28, 25, 29]
    private static let keys: [Int: UInt16] = [
        40: 36, 41: 53, 42: 51, 43: 48, 44: 49, 45: 27, 46: 24, 47: 33, 48: 30, 49: 42,
        50: 10, 51: 41, 52: 39, 53: 50, 54: 43, 55: 47, 56: 44, 57: 57,
        58: 122, 59: 120, 60: 99, 61: 118, 62: 96, 63: 97, 64: 98, 65: 100,
        66: 101, 67: 109, 68: 103, 69: 111, 73: 114, 74: 115, 75: 116, 76: 117,
        77: 119, 78: 121, 79: 124, 80: 123, 81: 125, 82: 126, 83: 71,
        84: 75, 85: 67, 86: 78, 87: 69, 88: 76, 89: 83, 90: 84, 91: 85,
        92: 86, 93: 87, 94: 88, 95: 89, 96: 91, 97: 92, 98: 82, 99: 65, 100: 10, 103: 81,
        224: 59, 225: 56, 226: 58, 227: 55, 228: 62, 229: 60, 230: 61, 231: 54,
    ]

    static func keyCode(_ usage: UIKeyboardHIDUsage) -> UInt16? {
        let code = usage.rawValue
        if (4...29).contains(code) { return letters[code - 4] }
        if (30...39).contains(code) { return numberRow[code - 30] }
        return keys[code]
    }

    static func modifiers(_ flags: UIKeyModifierFlags) -> UInt8 {
        let bits: [UIKeyModifierFlags] = [.shift, .control, .alternate, .command, .alphaShift]
        return bits.enumerated().reduce(into: 0) { mask, bit in
            if flags.contains(bit.element) { mask |= 1 << bit.offset }
        }
    }
}
