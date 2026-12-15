import SwiftUI

enum MobileTheme {
    static let backgroundColor = UIColor { traits in
        UIColor(white: traits.userInterfaceStyle == .dark ? 0.10 : 0.96, alpha: 1)
    }
    static let background = Color(uiColor: backgroundColor)
    static let cardFill = Color(uiColor: UIColor { traits in
        UIColor(white: traits.userInterfaceStyle == .dark ? 0.16 : 1, alpha: 1)
    })
    static let cardBorder = Color.primary.opacity(0.075)
    static let fieldFill = Color.primary.opacity(0.045)

    // Keep white button labels legible while matching the Mac's adaptive accent.
    static let action = Color(red: 0.27, green: 0.35, blue: 0.88)
    static let accent = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.60, green: 0.65, blue: 1, alpha: 1)
            : UIColor(action)
    })
    static let selection = accent.opacity(0.10)
}

extension View {
    func deskCard() -> some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        return background(MobileTheme.cardFill, in: shape)
            .overlay(shape.strokeBorder(MobileTheme.cardBorder))
    }

    func deskField(focused: Bool = false) -> some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        return padding(.horizontal, 13)
            .frame(minHeight: 48)
            .background(MobileTheme.fieldFill, in: shape)
            .overlay(shape.strokeBorder(focused ? MobileTheme.accent : MobileTheme.cardBorder))
    }
}

// A single stroke joins the phone to the same tilted MacBook as the Mac heading.
struct MobileConnectionSketch: View {
    var body: some View {
        Path { path in
            path.move(to: CGPoint(x: 21, y: 24))
            path.addLine(to: CGPoint(x: 23, y: 11))
            path.addQuadCurve(to: CGPoint(x: 20, y: 7), control: CGPoint(x: 23.5, y: 7.5))
            path.addLine(to: CGPoint(x: 9, y: 5.5))
            path.addQuadCurve(to: CGPoint(x: 5, y: 9), control: CGPoint(x: 5.5, y: 5))
            path.addLine(to: CGPoint(x: 2, y: 30))
            path.addQuadCurve(to: CGPoint(x: 5, y: 34), control: CGPoint(x: 1.5, y: 33.5))
            path.addLine(to: CGPoint(x: 16, y: 35.5))
            path.addQuadCurve(to: CGPoint(x: 20, y: 32), control: CGPoint(x: 19.5, y: 36))
            path.addLine(to: CGPoint(x: 21, y: 24))

            path.addCurve(to: CGPoint(x: 52, y: 16), control1: CGPoint(x: 30, y: 33), control2: CGPoint(x: 56, y: 27))
            path.addCurve(to: CGPoint(x: 40, y: 21), control1: CGPoint(x: 49, y: 8), control2: CGPoint(x: 36, y: 11))
            path.addCurve(to: CGPoint(x: 70, y: 31), control1: CGPoint(x: 46, y: 36), control2: CGPoint(x: 60, y: 24))

            path.addLine(to: CGPoint(x: 67.5, y: 11))
            path.addQuadCurve(to: CGPoint(x: 71, y: 7), control: CGPoint(x: 67, y: 7.5))
            path.addLine(to: CGPoint(x: 100, y: 3.5))
            path.addQuadCurve(to: CGPoint(x: 104, y: 7), control: CGPoint(x: 103.5, y: 3))
            path.addLine(to: CGPoint(x: 106.5, y: 27))
            path.addLine(to: CGPoint(x: 64, y: 32))
            path.addQuadCurve(to: CGPoint(x: 71, y: 36), control: CGPoint(x: 65, y: 37))
            path.addLine(to: CGPoint(x: 106, y: 32))
            path.addQuadCurve(to: CGPoint(x: 112, y: 26.5), control: CGPoint(x: 112, y: 31))
            path.addLine(to: CGPoint(x: 106.5, y: 27))
        }
        .stroke(
            LinearGradient(colors: [.blue.opacity(0.7), MobileTheme.accent, Color(red: 0.59, green: 0.47, blue: 0.97)],
                           startPoint: .leading, endPoint: .trailing),
            style: StrokeStyle(lineWidth: 1.9, lineCap: .round, lineJoin: .round)
        )
        .frame(width: 114, height: 38)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}
