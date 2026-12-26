import AppKit
import Combine
import SwiftUI

/// Owns only edited text once its writing session has ended. No selection,
/// model, browser capability, or request survives in a recovery window.
@MainActor
final class LocalDraftRecovery {
    static let shared = LocalDraftRecovery()
    private var windows: [RecoveredDraftWindow] = []
    private var locked: Bool
    private var subscriptions: Set<AnyCancellable> = []

    private init() {
        locked = Self.screenIsLocked
        let workspace = NSWorkspace.shared.notificationCenter
        let screen = DistributedNotificationCenter.default()
        workspace.publisher(for: NSWorkspace.willSleepNotification)
            .merge(with: workspace.publisher(for: NSWorkspace.sessionDidResignActiveNotification),
                   screen.publisher(for: .init("com.apple.screenIsLocked")))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.conceal() }.store(in: &subscriptions)
        screen.publisher(for: .init("com.apple.screenIsUnlocked"))
            .merge(with: workspace.publisher(for: NSWorkspace.sessionDidBecomeActiveNotification),
                   workspace.publisher(for: NSWorkspace.didWakeNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                if !Self.screenIsLocked { self?.locked = false }
            }.store(in: &subscriptions)
    }

    var hasDrafts: Bool { !windows.isEmpty }

    func keep(_ draft: String, concealed: Bool = false, onDiscard: (() -> Void)? = nil) {
        if concealed || Self.screenIsLocked { conceal() }
        let window = RecoveredDraftWindow(draft)
        windows.append(window)
        window.onDiscard = { [weak self, weak window] in
            self?.windows.removeAll { $0 === window }
            onDiscard?()
        }
        guard NSApp.activationPolicy() != .prohibited else { return }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() && !locked {
            window.window?.makeKeyAndOrderFront(nil)
        }
        else if !locked { window.window?.orderBack(nil) }
    }

    func show() {
        guard !locked, !Self.screenIsLocked, !windows.isEmpty else { return }
        NSApp.activate(ignoringOtherApps: true)
        for window in windows { window.window?.makeKeyAndOrderFront(nil) }
    }

    private func conceal() {
        locked = true
        for window in windows { window.window?.orderOut(nil) }
    }

    private static var screenIsLocked: Bool {
        let state = CGSessionCopyCurrentDictionary() as? [String: Any]
        return state?["CGSSessionScreenIsLocked"] as? Bool == true
    }

    #if NC_APP_TEST
    var lastWindowForTests: RecoveredDraftWindow? { windows.last }
    #endif
}

@MainActor
final class RecoveredDraftWindow: NSWindowController, NSWindowDelegate, ObservableObject {
    @Published var text: String
    @Published var confirmingDiscard = false
    @Published var copied = false
    var onDiscard: (() -> Void)?

    init(_ text: String) {
        self.text = text
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 440, height: 365),
                            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init(window: panel)
        panel.title = L10n.text("Retained Draft")
        panel.minSize = NSSize(width: 320, height: 260)
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.delegate = self
        panel.contentView = NSHostingView(rootView: RecoveryView(draft: self))
        panel.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        confirmingDiscard = true
        return false
    }

    func copy(to board: NSPasteboard = .general) {
        board.clearContents()
        copied = board.setString(text, forType: .string)
    }

    func discard() {
        text = ""
        window?.contentView = nil
        close()
        onDiscard?()
    }
}

private struct RecoveryView: View {
    @ObservedObject var draft: RecoveredDraftWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.text("The writing session ended. You can edit or copy your draft here."))
                .font(.callout)
            TextEditor(text: $draft.text)
                .font(.body)
                .accessibilityLabel(L10n.text("Draft Text"))
            if draft.confirmingDiscard {
                Text(L10n.text("Discard your edited draft?")).font(.caption)
                HStack {
                    Button(L10n.text("Cancel")) { draft.confirmingDiscard = false }
                    Spacer()
                    Button(L10n.text("Discard Draft"), role: .destructive, action: draft.discard)
                }
            } else {
                Text(L10n.text(draft.copied ? "Copied draft." : "Copied text can be shared by Universal Clipboard or clipboard tools."))
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button(L10n.text("Discard Draft")) { draft.confirmingDiscard = true }
                    Spacer()
                    Button(L10n.text("Copy Draft")) { draft.copy() }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(14)
        .buttonStyle(.bordered)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}
