import SwiftUI

struct ChromeFieldSettingsView: View {
    private let registration: ChromeFieldRegistration
    private let modelStatus: String?
    @State private var status: ChromeFieldRegistration.Status
    @State private var failed = false

    init(registration: ChromeFieldRegistration = .init(), modelStatus: String? = nil) {
        self.registration = registration
        self.modelStatus = modelStatus
        _status = State(initialValue: registration.status())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.text(statusText)).font(.callout)
            if status.state == .noRelease {
                Text(L10n.text("External dependency: Publish the extension on Chrome Web Store and embed its verified 32-character ID as NCChromeWebStoreExtensionID before enabling official Chrome connections. Without the extension, Chrome Accessibility skips search fields and cannot verify Chinese Pinyin composition."))
                    .font(.caption).foregroundStyle(.orange)
            }
            if let modelStatus, !modelStatus.isEmpty {
                Text(L10n.format("Local proofreading model: %@", modelStatus))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text(L10n.text("The connection applies to this macOS user. Click the Chrome extension on a page, then press Control–Shift–E in a field to enable local proofreading there."))
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                if let url = registration.storeURL {
                    Button(L10n.text("Open Chrome Web Store")) {
                        NSWorkspace.shared.open(url)
                    }
                }
                if status.state == .off || status.state == .repair {
                    Button(L10n.text(status.state == .repair ? "Repair Chrome Connection" : "Enable Chrome Connection")) {
                        update { try registration.enable() }
                    }
                }
                if status.canDisconnect {
                    Button(L10n.text("Disconnect Chrome")) {
                        update { try registration.disconnect() }
                    }
                }
                Button(L10n.text("Refresh")) { update {} }
            }
            if failed {
                Text(L10n.text("Could not change the Chrome connection. Check the status and try again."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if status.canDisconnect {
                Text(L10n.text("Before deleting NotesCopilot, disconnect here. You can remove the extension separately in Chrome."))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .onAppear { status = registration.status() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            status = registration.status()
        }
    }

    private func update(_ operation: () throws -> Void) {
        do { try operation(); failed = false }
        catch { failed = true }
        status = registration.status()
    }

    private var statusText: String {
        switch status.state {
        case .noRelease: return "Chrome connection unavailable. A verified Chrome Web Store release is required."
        case .installApp: return "Copy NotesCopilot to a writable Applications folder and open that copy."
        case .off: return "Chrome connection is off. Install the extension from the Chrome Web Store, then enable the connection here."
        case .connected: return "Local connection is enabled. Check that the extension is installed and enabled in Chrome."
        case .repair: return "NotesCopilot was updated or moved. Repair the connection to use this installed copy."
        case .conflict: return "Another Chrome host registration uses this name. Review it before enabling the connection."
        case .unavailable: return "The Chrome host registration folder is unavailable. Check its location and permissions."
        }
    }
}
