import SwiftUI

enum AdaptiveResolution: String, CaseIterable {
    // Keep the stored values for the original Low, Balanced and High options.
    case largerText = "low"
    case largeText
    case standard = "balanced"
    case smallText
    case moreSpace = "high"

    static let storageKey = "bandwidthProfile"
    static let defaultPreset = Self.largeText

    // Logical widths of the five macOS HiDPI presets used by the 4K reference display.
    private var referenceWidth: CGFloat {
        switch self {
        case .largerText: 1504
        case .largeText: 1920
        case .standard: 2304
        case .smallText: 2560
        case .moreSpace: 3008
        }
    }

    func viewportSize(for viewport: CGSize) -> CGSize? {
        guard viewport.width.isFinite, viewport.height.isFinite,
              viewport.width > 1, viewport.height > 1 else { return nil }
        // Keep the fourth preset at 2048 points and match the reference's relative steps.
        let normalizedWidth = 2048 * referenceWidth / Self.smallText.referenceWidth
        let longestSideInPoints = (normalizedWidth / 2).rounded() * 2
        let longest = max(viewport.width, viewport.height)
        let scale = longestSideInPoints / longest
        return CGSize(width: (viewport.width * scale).rounded(), height: (viewport.height * scale).rounded())
    }

    fileprivate var title: String {
        switch self {
        case .largerText: "Larger Text"
        case .largeText: "Large Text"
        case .standard: "Standard"
        case .smallText: "Small Text"
        case .moreSpace: "More Space"
        }
    }

    fileprivate var previewFontSize: CGFloat {
        15 * Self.smallText.referenceWidth / referenceWidth
    }
}

struct AdaptiveResolutionPicker: View {
    @Binding var selection: AdaptiveResolution
    @Environment(\.l10n) private var l10n

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                ForEach(AdaptiveResolution.allCases, id: \.self) { option in
                    let selected = option == selection
                    Button {
                        selection = option
                    } label: {
                        let shape = RoundedRectangle(cornerRadius: 7)
                        VStack(spacing: 0) {
                            Capsule()
                                .fill(.quaternary)
                                .frame(width: 14, height: 2)
                                .padding(.top, 5)
                            Text(l10n("Aa"))
                                .font(.system(size: option.previewFontSize, weight: .medium))
                                .frame(maxHeight: .infinity)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .background(selected ? Color.accentColor.opacity(0.14) : Color(nsColor: .controlBackgroundColor),
                                    in: shape)
                        .overlay {
                            shape.strokeBorder(selected ? Color.accentColor : Color.secondary.opacity(0.3),
                                               lineWidth: selected ? 2 : 1)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(l10n(option.title))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .help(l10n(option.title))
                }
            }
            HStack {
                Text(l10n("Larger Text"))
                Spacer()
                Text(l10n("More Space"))
            }
            .font(DeskStyle.detail)
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
        }
        .frame(maxWidth: 300)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(l10n("Adaptive resolution"))
    }
}

enum RetinaSharpness: String, CaseIterable, Identifiable {
    case auto
    case on
    case off

    static let storageKey = "adaptiveRetinaMode"

    var id: String { rawValue }

    var rpcValue: String { rawValue }

    var title: String {
        switch self {
        case .auto: "Auto"
        case .on: "On"
        case .off: "Off"
        }
    }
}

enum StreamImageQuality: String, CaseIterable, Identifiable {
    case best
    case balanced
    case low

    static let storageKey = "streamImageQuality"

    var id: String { rawValue }

    var rpcValue: String { rawValue }

    var title: String {
        switch self {
        case .best: "Best"
        case .balanced: "Balanced"
        case .low: "Data Saver"
        }
    }
}
