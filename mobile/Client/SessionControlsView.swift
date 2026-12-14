import SwiftUI
import UIKit

struct SessionControlsView: View {
    static let surfaceUIColor = UIColor(red: 0.08, green: 0.10, blue: 0.14, alpha: 1)

    @ObservedObject var session: MobileSession
    @ObservedObject var prefs: MobilePreferences
    let onFit: () -> Void
    let onSelectDisplay: (RemoteDisplay?) -> Void
    let onDisconnect: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var copiedLog = false

    private var frameResolutionText: String? {
        guard let frame = session.latestFrame else { return nil }
        let base = "\(Int(frame.desktopSize.width)) × \(Int(frame.desktopSize.height))"
        if session.displayLayout.activeDisplay?.isRetina == true {
            return "\(base) · 2×"
        }
        return base
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    connectionHeaderCard
                    inputModeSection
                    displaySection
                    streamSection
                    actionsSection
                }
                .padding(18)
            }
            .background(Color(Self.surfaceUIColor).ignoresSafeArea())
            .navigationTitle("Session Controls")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
        .preferredColorScheme(.dark)
        .environment(\.colorScheme, .dark)
        .tint(MobileTheme.accent)
    }

    private var connectionHeaderCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: session.secured ? "lock.shield.fill" : "display")
                    .font(.title3)
                    .foregroundStyle(session.secured ? .green : MobileTheme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.name.isEmpty ? "Remote Mac" : session.name)
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Text(session.transport)
                        if session.secured {
                            Text("· E2EE")
                                .foregroundStyle(.green)
                        }
                        if !session.inputAllowed {
                            Text("· View Only")
                                .foregroundStyle(.orange)
                        }
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                }
                Spacer()
            }

            HStack(spacing: 8) {
                if let res = frameResolutionText {
                    telemetryChip(icon: "aspectratio", text: res)
                }
                telemetryChip(icon: "speedometer", text: "\(session.liveFPS) fps")
                if let rtt = session.rttMs {
                    telemetryChip(icon: "waveform.path.ecg", text: "\(rtt) ms")
                }
            }
        }
        .padding(14)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.white.opacity(0.10)))
    }

    private func telemetryChip(icon: String, text: String) -> some View {
        Label(text, systemImage: icon)
            .font(.caption.weight(.medium).monospacedDigit())
            .foregroundStyle(.white.opacity(0.88))
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Color.black.opacity(0.28), in: Capsule())
    }

    private var inputModeSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Input Mode")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)

            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    ForEach(MobileInputMode.allCases) { mode in
                        let selected = prefs.inputMode == mode
                        Button {
                            withAnimation(.snappy(duration: 0.18)) { prefs.inputMode = mode }
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: mode.icon)
                                    .font(.subheadline.weight(.semibold))
                                Text(mode.title)
                                    .font(.subheadline.weight(.semibold))
                            }
                            .foregroundStyle(selected ? .white : .white.opacity(0.8))
                            .frame(maxWidth: .infinity)
                            .frame(height: 38)
                            .background(selected ? MobileTheme.accentStrong : Color.white.opacity(0.06),
                                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }

                if prefs.inputMode == .trackpad {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Cursor Speed")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(String(format: "%.2f×", prefs.cursorSpeed))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $prefs.cursorSpeed, in: 0.5...2.5, step: 0.05)
                    }

                    Text("Slide to move · Tap to click · 2-finger tap for right-click · Press & slide to drag · 2-finger slide to scroll")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Tap directly on the screen to click, press & hold for right-click, or drag with one finger.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(14)
            .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.white.opacity(0.10)))
        }
    }

    private var displaySection: some View {
        let layout = session.displayLayout
        let screens = layout.physicalDisplays
        let busy = session.displayChange == .waiting
        return VStack(alignment: .leading, spacing: 12) {
            Text("Remote Display")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)

            VStack(spacing: 10) {
                if session.supportsAdaptiveDisplay {
                    let canFit = session.fitAvailable && session.inputAllowed && !layout.locked && !busy
                    Button {
                        onFit()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(layout.isFitted ? MobileTheme.accent : .white)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Fit to Window")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                Text(session.fitAvailable ? "Match Mac display to iPad screen" : "Update SwiftDesk on the Mac")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if layout.isFitted {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(MobileTheme.accent)
                            }
                        }
                        .padding(12)
                        .background(layout.isFitted ? MobileTheme.accentStrong.opacity(0.22) : Color.white.opacity(0.05),
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(layout.isFitted ? MobileTheme.accent.opacity(0.6) : Color.white.opacity(0.08))
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(!canFit)
                    .opacity(canFit ? 1 : 0.45)

                    if layout.isFitted {
                        VStack(alignment: .leading, spacing: 10) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Display Scale")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                MobileAdaptiveResolutionPicker(selection: $prefs.adaptiveResolution)
                                    .disabled(!session.inputAllowed || layout.locked || busy)
                            }

                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text("Retina HiDPI")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    if layout.activeDisplay?.isRetina == true {
                                        Text("2× Active")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(MobileTheme.accent)
                                    }
                                }
                                HStack(spacing: 6) {
                                    ForEach(MobileHiDPIMode.allCases) { mode in
                                        let selected = prefs.hiDPIMode == mode
                                        Button {
                                            withAnimation(.snappy(duration: 0.18)) { prefs.hiDPIMode = mode }
                                        } label: {
                                            Text(mode.title)
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(selected ? .white : .secondary)
                                                .frame(maxWidth: .infinity)
                                                .frame(height: 32)
                                                .background(selected ? MobileTheme.accentStrong : Color.white.opacity(0.06),
                                                            in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .disabled(!session.inputAllowed || layout.locked || busy)
                            }
                        }
                        .padding(.horizontal, 2)
                        .padding(.top, 2)
                    }
                }

                if layout.isFitted && screens.isEmpty {
                    physicalButton(title: "Main Physical Display", subtitle: "Return to Mac’s physical screen", selected: false, disabled: layout.locked || busy) {
                        onSelectDisplay(nil)
                    }
                }
                ForEach(screens) { display in
                    physicalButton(
                        title: display.title,
                        subtitle: "\(display.width) × \(display.height)",
                        selected: display.id == layout.current && !layout.isFitted,
                        disabled: layout.locked || busy
                    ) {
                        onSelectDisplay(display)
                    }
                }

                if layout.deferred {
                    Label("Fit applies automatically after the Mac is unlocked.", systemImage: "lock")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if layout.locked {
                    Label("Host screen is locked; display switching is temporarily disabled.", systemImage: "lock")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(14)
            .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.white.opacity(0.10)))
        }
    }

    private func physicalButton(title: String, subtitle: String, selected: Bool, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: "display")
                    .foregroundStyle(selected ? MobileTheme.accent : .secondary)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                    Text(subtitle)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(MobileTheme.accent)
                }
            }
            .padding(11)
            .background(selected ? MobileTheme.accentStrong.opacity(0.18) : Color.white.opacity(0.04),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
    }

    private var streamSection: some View {
        let fpsChoices: [(Int32, String)] = [(0, "Auto"), (120, "120"), (60, "60"), (30, "30"), (15, "15")]
        return VStack(alignment: .leading, spacing: 12) {
            Text("Stream Quality & Frame Rate")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)

            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Target Frame Rate")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white)
                        Spacer()
                        Text(prefs.targetFPS == 0 ? prefs.autoFPSLabel : "\(prefs.targetFPS) fps")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 6) {
                        ForEach(fpsChoices, id: \.0) { value, label in
                            let selected = prefs.targetFPS == value
                            Button {
                                withAnimation(.snappy(duration: 0.18)) { prefs.targetFPS = value }
                            } label: {
                                Text(label)
                                    .font(.caption.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(selected ? .white : .secondary)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 34)
                                    .background(selected ? MobileTheme.accentStrong : Color.white.opacity(0.06),
                                                in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                Divider().overlay(Color.white.opacity(0.08))

                VStack(alignment: .leading, spacing: 8) {
                    Text("Image Quality")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                    HStack(spacing: 6) {
                        ForEach(MobileImageQuality.allCases) { option in
                            let selected = prefs.imageQuality == option
                            Button {
                                withAnimation(.snappy(duration: 0.18)) { prefs.imageQuality = option }
                            } label: {
                                VStack(spacing: 2) {
                                    Text(option.title)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(selected ? .white : .white.opacity(0.85))
                                    Text(option.subtitle)
                                        .font(.system(size: 10))
                                        .foregroundStyle(selected ? .white.opacity(0.85) : .secondary)
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 9)
                                .padding(.horizontal, 4)
                                .background(selected ? MobileTheme.accentStrong : Color.white.opacity(0.06),
                                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                Divider().overlay(Color.white.opacity(0.08))

                VStack(alignment: .leading, spacing: 6) {
                    Toggle(isOn: Binding(
                        get: { session.audioAllowed && session.audioEnabled },
                        set: { session.setAudioEnabled($0) }
                    )) {
                        Label("Remote Audio", systemImage: session.audioAllowed && session.audioEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white)
                    }
                    .disabled(!session.audioAllowed)

                    if !session.audioAllowed {
                        Text("Audio is disabled on the remote Mac.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Changes audio for this session only.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(14)
            .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.white.opacity(0.10)))
        }
    }

    private var actionsSection: some View {
        VStack(spacing: 10) {
            Button {
                UIPasteboard.general.string = session.diagnosticReport()
                copiedLog = true
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1.5))
                    copiedLog = false
                }
            } label: {
                HStack {
                    Label(copiedLog ? "Debug Log Copied" : "Copy Display & Session Debug Log",
                          systemImage: copiedLog ? "checkmark.circle.fill" : "doc.on.doc")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(copiedLog ? .green : .white)
                    Spacer()
                }
                .padding(13)
                .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)

            Button(role: .destructive) {
                dismiss()
                onDisconnect()
            } label: {
                Label("Disconnect", systemImage: "rectangle.portrait.and.arrow.right")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity)
                    .padding(13)
                    .background(Color.red.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
        }
    }
}
