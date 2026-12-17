import ScreenSwoopCommon
import SwiftUI

enum OnboardingChoice: Equatable {
    case connectOnly
    case shareThisMac
    case both
}

enum OnboardingPolicy {
    static let storageKey = "onboardingCompleted"

    /// Shows the first-run role picker only for brand-new installations that do not already
    /// have saved Macs, connection history, or completed host permissions.
    static func shouldShow(
        completed: Bool,
        hasSavedHosts: Bool,
        previousPeerID: String,
        hostReadyForControl: Bool
    ) -> Bool {
        !completed
            && !hasSavedHosts
            && previousPeerID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !hostReadyForControl
    }
}

struct WelcomeView: View {
    let onSelect: (OnboardingChoice) -> Void

    @Environment(\.l10n) private var l10n

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 30) {
                VStack(spacing: 14) {
                    BrandMark()
                        .frame(width: 54, height: 54)
                    VStack(spacing: 8) {
                        Text(l10n("ScreenSwoop").uppercased())
                            .font(DeskStyle.detail.weight(.semibold))
                            .tracking(1.6)
                            .foregroundStyle(DeskStyle.accent)
                        Text(l10n("How will you use ScreenSwoop on this Mac?"))
                            .font(.system(size: 28, weight: .semibold, design: .rounded))
                            .multilineTextAlignment(.center)
                            .accessibilityAddTraits(.isHeader)
                        Text(l10n("Choose a starting point. You can switch anytime."))
                            .font(DeskStyle.body)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                }

                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 18) {
                        connectCard
                        shareCard
                    }
                    .frame(maxWidth: 720)
                    .fixedSize(horizontal: false, vertical: true)
                    VStack(spacing: 14) {
                        connectCard
                        shareCard
                    }
                    .frame(maxWidth: 440)
                    .fixedSize(horizontal: false, vertical: true)
                }

                Button {
                    onSelect(.both)
                } label: {
                    Text(l10n("Both — I’ll set it up myself"))
                        .font(DeskStyle.body)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .padding(.top, 4)
            }
                .padding(.horizontal, 36)
                .padding(.vertical, 44)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height, alignment: .center)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .font(DeskStyle.body)
        .tint(DeskStyle.accent)
    }

    private var connectCard: some View {
        RoleChoiceCard(
            icon: "rectangle.connected.to.line.below",
            title: l10n("Control another Mac"),
            description: l10n("Connect to remote Macs with a device ID or IP address. No local permissions needed."),
            footnoteIcon: "pause.circle",
            footnote: l10n("Pauses incoming connections to this Mac")
        ) {
            onSelect(.connectOnly)
        }
    }

    private var shareCard: some View {
        let isBasic = AppDistribution.current.product.embeddedHostEdition == .basic
        return RoleChoiceCard(
            icon: "desktopcomputer",
            title: l10n("Share this Mac"),
            description: l10n(isBasic
                              ? "Let your other Macs or iPad view this Mac’s screen, or connect with ScreenSwoop Host for full control."
                              : "Let your other Macs or iPad view and control this Mac. Guided setup takes about a minute."),
            footnoteIcon: "checkmark.shield",
            footnote: l10n(isBasic ? "Guides you through Screen Recording & password" : "Guides you through permissions & password")
        ) {
            onSelect(.shareThisMac)
        }
    }
}

private struct RoleChoiceCard: View {
    let icon: String
    let title: String
    let description: String
    let footnoteIcon: String
    let footnote: String
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .center) {
                    Image(systemName: icon)
                        .font(.system(size: 22, weight: .medium))
                        .foregroundStyle(DeskStyle.accent)
                        .frame(width: 46, height: 46)
                        .background(DeskStyle.accent.opacity(hovered ? 0.14 : 0.09), in: RoundedRectangle(cornerRadius: 12))
                        .accessibilityHidden(true)
                    Spacer()
                    Image(systemName: "arrow.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(hovered ? DeskStyle.accent : .secondary.opacity(0.6))
                        .offset(x: hovered ? 2 : 0)
                        .accessibilityHidden(true)
                }

                VStack(alignment: .leading, spacing: 7) {
                    Text(title)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text(description)
                        .font(DeskStyle.body)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 10)

                Divider()

                Label(footnote, systemImage: footnoteIcon)
                    .font(DeskStyle.detail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(22)
            .frame(maxWidth: .infinity, minHeight: 226, alignment: .topLeading)
            .background(
                Color(nsColor: .controlBackgroundColor),
                in: RoundedRectangle(cornerRadius: 18)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18)
                    .strokeBorder(hovered ? DeskStyle.accent.opacity(0.55) : DeskStyle.border, lineWidth: hovered ? 1.5 : 1)
            )
            .shadow(color: .black.opacity(hovered ? 0.06 : 0.0), radius: 12, y: 4)
            .contentShape(RoundedRectangle(cornerRadius: 18))
        }
        .buttonStyle(.plain)
        .onHover { isHovering in
            withAnimation(.easeOut(duration: 0.15)) {
                hovered = isHovering
            }
        }
    }
}
