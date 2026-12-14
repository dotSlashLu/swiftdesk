import SwiftUI

struct MobileSettingsView: View {
    @ObservedObject var prefs: MobilePreferences
    @Environment(\.dismiss) private var dismiss
    @State private var showKey = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Discover Macs on Local Network", isOn: $prefs.lanDiscoveryEnabled)
                    Picker("Network", selection: $prefs.server.useCustomServer) {
                        Text("Direct IP Only").tag(false)
                        Text("Self-Hosted").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))

                    if prefs.server.useCustomServer {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("SwiftDesk Relay Server")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            TextField("relay.example.com", text: $prefs.server.relayServer)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .keyboardType(.URL)
                                .font(.body.monospaced())
                        }
                        .padding(.vertical, 2)

                        VStack(alignment: .leading, spacing: 6) {
                            Text("Access Token (optional)")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            HStack {
                                Group {
                                    if showKey {
                                        TextField("SWIFTDESK_RELAY_TOKEN", text: $prefs.server.publicKey)
                                    } else {
                                        SecureField("SWIFTDESK_RELAY_TOKEN", text: $prefs.server.publicKey)
                                    }
                                }
                                .keyboardType(.asciiCapable)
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
                            Text("Direct IP mode connects over LAN or VPN without any third-party relay. Switch to Self-Hosted to configure your own server.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        } icon: {
                            Image(systemName: "network")
                                .foregroundStyle(MobileTheme.accent)
                        }
                        .padding(.vertical, 4)
                    }
                } header: {
                    Text("SwiftDesk Relay")
                } footer: {
                    if prefs.server.useCustomServer {
                        Text("Enter a domain like relay.example.com (uses wss:// on port 443) or ws://host:port for local testing. All video, audio, and input remain end-to-end encrypted.")
                    }
                }

                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Fit to Window Scale")
                            .font(.subheadline.weight(.medium))
                        MobileAdaptiveResolutionPicker(selection: $prefs.adaptiveResolution)
                    }
                    .padding(.vertical, 4)

                    Picker("Retina HiDPI", selection: $prefs.hiDPIMode) {
                        ForEach(MobileHiDPIMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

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

                    Toggle("Enable Remote Audio by Default", isOn: $prefs.defaultAudioEnabled)

                    Toggle("Auto-Fit Screen on Connect", isOn: $prefs.autoFitOnConnect)
                } header: {
                    Text("Display & Stream Defaults")
                } footer: {
                    Text("You can also adjust audio, resolution scale, frame rate, and image quality live during any session.")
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
