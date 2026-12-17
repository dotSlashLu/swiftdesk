import SwiftUI

public enum DeskStyle {
    public static let accent = Color(nsColor: NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
            return NSColor(srgbRed: 0.60, green: 0.65, blue: 1.0, alpha: 1)
        }
        return NSColor(srgbRed: 0.27, green: 0.35, blue: 0.88, alpha: 1)
    })
    public static let border = Color.primary.opacity(0.075)
    public static let sectionTitle = Font.system(size: 16, weight: .semibold)
    public static let body = Font.system(size: 14)
    public static let detail = Font.system(size: 13)
}

public struct BrandMark: View {
    public init() {}
    public var body: some View {
        if let mark = AppIcons.brandMark {
            Image(nsImage: mark)
                .accessibilityHidden(true)
        }
    }
}

public struct DeskCard<Content: View>: View {
    public var padding: CGFloat
    @ViewBuilder public let content: Content

    public init(padding: CGFloat = 22, @ViewBuilder content: () -> Content) {
        self.padding = padding
        self.content = content()
    }

    public var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(DeskStyle.border))
    }
}

public struct StatusBadge: View {
    public let title: String
    public var color: Color
    public var icon: String

    public init(title: String, color: Color = .secondary, icon: String = "circle.fill") {
        self.title = title
        self.color = color
        self.icon = icon
    }

    public var body: some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: icon).font(.system(size: icon == "circle.fill" ? 6 : 10, weight: .semibold))
        }
        .font(DeskStyle.detail.weight(.medium))
        .foregroundStyle(color)
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(color.opacity(0.085), in: Capsule())
        .fixedSize()
    }
}

public struct WorkspaceHeading: View {
    public var eyebrow: String?
    public let title: String
    public let subtitle: String
    public let sketch: WorkspaceSketch

    public init(eyebrow: String? = nil, title: String, subtitle: String, sketch: WorkspaceSketch) {
        self.eyebrow = eyebrow
        self.title = title
        self.subtitle = subtitle
        self.sketch = sketch
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let eyebrow {
                Text(eyebrow.uppercased())
                    .font(DeskStyle.detail.weight(.semibold))
                    .tracking(1.6)
                    .foregroundStyle(DeskStyle.accent)
            }
            let heading = Text(title).font(.system(size: 30, weight: .semibold, design: .rounded))
                .accessibilityAddTraits(.isHeader)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    heading
                    sketch
                }
                heading
            }
            Text(subtitle).font(DeskStyle.body).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

public enum WorkspaceSketch: View {
    case connect, share

    public var body: some View {
        Path { path in
            switch self {
            case .connect: drawConnection(in: &path)
            case .share: drawSharing(in: &path)
            }
        }
        .stroke(
            LinearGradient(colors: [.blue.opacity(0.65), DeskStyle.accent, Color(red: 0.59, green: 0.47, blue: 0.97)],
                           startPoint: .leading, endPoint: .trailing),
            style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round)
        )
        .frame(width: 138, height: 36)
        .offset(y: -6)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    private func drawConnection(in path: inout Path) {
        // The cable loops back on itself and meets the left hinge.
        path.move(to: CGPoint(x: 2, y: 34))
        path.addCurve(to: CGPoint(x: 44, y: 17), control1: CGPoint(x: 19, y: 39), control2: CGPoint(x: 49, y: 29))
        path.addCurve(to: CGPoint(x: 29, y: 23), control1: CGPoint(x: 40, y: 7), control2: CGPoint(x: 24, y: 11))
        path.addCurve(to: CGPoint(x: 86, y: 35), control1: CGPoint(x: 37, y: 42), control2: CGPoint(x: 67, y: 19))

        // Screen and tapered base, drawn without lifting the pen.
        path.addLine(to: CGPoint(x: 83, y: 12))
        path.addQuadCurve(to: CGPoint(x: 87, y: 7), control: CGPoint(x: 82.5, y: 7.5))
        path.addLine(to: CGPoint(x: 121, y: 3))
        path.addQuadCurve(to: CGPoint(x: 126, y: 7), control: CGPoint(x: 125.5, y: 2.5))
        path.addLine(to: CGPoint(x: 129, y: 30))
        path.addLine(to: CGPoint(x: 79, y: 36))
        path.addQuadCurve(to: CGPoint(x: 87, y: 41), control: CGPoint(x: 80, y: 42))
        path.addLine(to: CGPoint(x: 129, y: 36))
        path.addQuadCurve(to: CGPoint(x: 136, y: 29), control: CGPoint(x: 136, y: 35))
        path.addLine(to: CGPoint(x: 129, y: 30))
    }

    private func drawSharing(in path: inout Path) {
        // Trace the display and its stand, returning to the right edge.
        path.move(to: CGPoint(x: 46, y: 23))
        path.addLine(to: CGPoint(x: 44.5, y: 8))
        path.addQuadCurve(to: CGPoint(x: 40, y: 4), control: CGPoint(x: 44, y: 3.5))
        path.addLine(to: CGPoint(x: 6, y: 7.5))
        path.addQuadCurve(to: CGPoint(x: 2, y: 12), control: CGPoint(x: 1.5, y: 8))
        path.addLine(to: CGPoint(x: 4, y: 30))
        path.addQuadCurve(to: CGPoint(x: 8.5, y: 34), control: CGPoint(x: 4.5, y: 34.5))
        path.addLine(to: CGPoint(x: 20, y: 33))
        path.addLine(to: CGPoint(x: 18, y: 41))
        path.addLine(to: CGPoint(x: 35, y: 39.5))
        path.addLine(to: CGPoint(x: 31, y: 32))
        path.addLine(to: CGPoint(x: 42, y: 31))
        path.addQuadCurve(to: CGPoint(x: 46.5, y: 27), control: CGPoint(x: 47, y: 30.5))
        path.addLine(to: CGPoint(x: 46, y: 23))

        // A loop carries the stroke out of the screen and into a paper plane.
        path.addCurve(to: CGPoint(x: 84, y: 25), control1: CGPoint(x: 60, y: 18), control2: CGPoint(x: 71, y: 37))
        path.addCurve(to: CGPoint(x: 69, y: 18), control1: CGPoint(x: 97, y: 13), control2: CGPoint(x: 74, y: 4))
        path.addCurve(to: CGPoint(x: 112, y: 23), control1: CGPoint(x: 62, y: 38), control2: CGPoint(x: 94, y: 43))
        path.addLine(to: CGPoint(x: 101, y: 18))
        path.addLine(to: CGPoint(x: 135, y: 3))
        path.addLine(to: CGPoint(x: 125, y: 35))
        path.addLine(to: CGPoint(x: 112, y: 23))
        path.addLine(to: CGPoint(x: 135, y: 3))
    }
}
