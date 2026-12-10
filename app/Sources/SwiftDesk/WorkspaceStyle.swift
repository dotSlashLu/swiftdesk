import SwiftUI

enum DeskStyle {
    static let accent = Color(nsColor: NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
            return NSColor(srgbRed: 0.60, green: 0.65, blue: 1.0, alpha: 1)
        }
        return NSColor(srgbRed: 0.27, green: 0.35, blue: 0.88, alpha: 1)
    })
    static let border = Color.primary.opacity(0.075)
    static let sectionTitle = Font.system(size: 16, weight: .semibold)
    static let body = Font.system(size: 14)
    static let detail = Font.system(size: 13)
}

struct BrandMark: View {
    var body: some View {
        if let mark = AppIcons.brandMark {
            Image(nsImage: mark)
                .accessibilityHidden(true)
        }
    }
}

struct DeskCard<Content: View>: View {
    var padding: CGFloat = 22
    @ViewBuilder let content: Content

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(DeskStyle.border))
    }
}

struct StatusBadge: View {
    let title: String
    var color: Color = .secondary
    var icon: String = "circle.fill"

    var body: some View {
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

struct WorkspaceHeading: View {
    var eyebrow: String? = nil
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let eyebrow {
                Text(eyebrow.uppercased())
                    .font(DeskStyle.detail.weight(.semibold))
                    .tracking(1.6)
                    .foregroundStyle(DeskStyle.accent)
            }
            Text(title).font(.system(size: 30, weight: .semibold, design: .rounded))
                .accessibilityAddTraits(.isHeader)
            Text(subtitle).font(DeskStyle.body).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
