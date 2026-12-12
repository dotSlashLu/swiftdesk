import SwiftUI

struct MobileSettingsView: View {
    @ObservedObject var prefs: MobilePreferences
    @Environment(\.dismiss) private var dismiss
    @State private var showKey = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Network", selection: $prefs.server.useCustomServer) {
                        Text("Official RustDesk").tag(false)
                        Text("Self-Hosted").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))

                    if prefs.server.useCustomServer {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("ID Server (hbbs)")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            TextField("hbbs.example.com", text: $prefs.server.rendezvousServer)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .keyboardType(.URL)
                                .font(.body.monospaced())
                        }
                        .padding(.vertical, 2)

                        VStack(alignment: .leading, spacing: 6) {
                            Text("Relay Server (hbbr, optional)")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            TextField("Same host on port 21117", text: $prefs.server.relayServer)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .keyboardType(.URL)
                                .font(.body.monospaced())
                        }
                        .padding(.vertical, 2)

                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Public Key")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                if !prefs.server.publicKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    Label(prefs.server.keyIsValid ? "Valid 32-byte key" : "Invalid base64 key",
                                          systemImage: prefs.server.keyIsValid ? "checkmark.shield.fill" : "exclamationmark.triangle.fill")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(prefs.server.keyIsValid ? .green : .orange)
                                }
                            }
                            HStack {
                                Group {
                                    if showKey {
                                        TextField("Base64 key from id_ed25519.pub", text: $prefs.server.publicKey)
                                    } else {
                                        SecureField("Base64 key from id_ed25519.pub", text: $prefs.server.publicKey)
                                    }
                                }
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.body.monospaced())
                                Button {
                                    showKey.toggle()
                                } label: {
                                    Image(systemName: showKey ? "eye.slash" : "eye")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 2)
                    } else {
                        Label {
                            Text("Uses RustDesk’s public ID & Relay servers with end-to-end encryption for 9-digit Mac IDs. Direct IP addresses always connect directly over LAN or VPN.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        } icon: {
                            Image(systemName: "globe")
                                .foregroundStyle(MobileTheme.accent)
                        }
                        .padding(.vertical, 4)
                    }
                } header: {
                    Text("ID & Relay Server")
                } footer: {
                    if prefs.server.useCustomServer {
                        Text("Default ports: 21116 for ID server, 21117 for Relay server. Enter host:port to override.")
                    }
                }

                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Fit to Window Scale")
                            .font(.subheadline.weight(.medium))
                        MobileAdaptiveResolutionPicker(selection: $prefs.adaptiveResolution)
                    }
                    .padding(.vertical, 4)

                    Picker("Frame Rate", selection: $prefs.targetFPS) {
                        Text(prefs.autoFPSLabel).tag(Int32(0))
                        Text("120 fps").tag(Int32(120))
                        Text("60 fps").tag(Int32(60))
                        Text("30 fps").tag(Int32(30))
                        Text("15 fps").tag(Int32(15))
                    }

                    Picker("Image Quality", selection: $prefs.imageQuality) {
                        ForEach(MobileImageQuality.allCases) { quality in
                            Text("\(quality.title) — \(quality.subtitle)").tag(quality)
                        }
                    }

                    Toggle("Auto-Fit Screen on Connect", isOn: $prefs.autoFitOnConnect)
                } header: {
                    Text("Display & Stream Defaults")
                } footer: {
                    Text("You can also adjust resolution scale, frame rate, and image quality live during any session.")
                }

                Section {
                    Picker("Control Mode", selection: $prefs.inputMode) {
                        ForEach(MobileInputMode.allCases) { mode in
                            Label(mode.title, systemImage: mode.icon).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

                    if prefs.inputMode == .trackpad {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Cursor Speed")
                                    .font(.subheadline)
                                Spacer()
                                Text(String(format: "%.2f×", prefs.cursorSpeed))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Slider(value: $prefs.cursorSpeed, in: 0.5...2.5, step: 0.05)
                        }
                        .padding(.vertical, 2)
                    }
                } header: {
                    Text("Input & Cursor")
                } footer: {
                    Text(prefs.inputMode.summary)
                }

                Section {
                    Toggle("Remember Connected Macs", isOn: $prefs.rememberHosts)
                } header: {
                    Text("History")
                }
            }
            .navigationTitle("Settings")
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
}
