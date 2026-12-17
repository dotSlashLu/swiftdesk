// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import AppKit
import ServiceManagement
import SwiftUI

public struct LaunchAtLoginToggle: View {
    public let title: String
    public let service: SMAppService?
    @Environment(\.l10n) private var l10n
    @State private var status: SMAppService.Status = .notRegistered
    @State private var errorMessage: String?

    public init(title: String = "Open ScreenSwoop at login", service: SMAppService?) {
        self.title = title
        self.service = service
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(l10n(title), isOn: Binding(
                get: { status == .enabled },
                set: setEnabled
            ))
            .toggleStyle(.switch)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onAppear(perform: refresh)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                refresh()
            }

            if status == .requiresApproval {
                Button(l10n("Manage in System Settings…"), action: SMAppService.openSystemSettingsLoginItems)
                    .buttonStyle(.link)
                    .font(DeskStyle.detail)
            } else if let errorMessage {
                Text(l10n("Couldn’t update the login item. %@", errorMessage))
                    .font(DeskStyle.detail)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func refresh() {
        status = service?.status ?? .notRegistered
        errorMessage = nil
    }

    private func setEnabled(_ enabled: Bool) {
        guard let service else { return }
        refresh()
        guard enabled != (status == .enabled) else { return }
        if status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
            return
        }
        do {
            if enabled {
                try service.register()
            } else {
                try service.unregister()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        status = service.status
    }
}
