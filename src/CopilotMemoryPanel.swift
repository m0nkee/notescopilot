import AppKit
import SwiftUI

@MainActor
final class CopilotMemoryPanel: NSObject, NSWindowDelegate {
    enum Decision {
        case cancelled, withoutMemory, withMemory(CopilotMemoryPermit)
    }

    struct Materials {
        let task: String
        let source: String
        var details: [(String, String)] = []
        let configuration: AIRequestConfiguration?
        var snippetToSave: String? = nil
        var previousDraft: String? = nil
        var currentOnly = false
        var memoryExcluded = false

        var allowsSnippets: Bool { !currentOnly && !memoryExcluded }
    }

    private struct Content: View {
        @ObservedObject var session: LocalDraftSession
        let materials: Materials
        let manage: Bool
        let finish: (Decision) -> Void
        let confirm: (Bool) -> Void
        @State private var inspect = false
        @State private var includePrevious = false

        var body: some View {
            VStack(alignment: .leading, spacing: 10) {
                if !manage {
                    destination
                    Text(scope).font(.caption).foregroundStyle(.secondary)
                    DisclosureGroup(L10n.text("Inspect Request Materials"), isExpanded: $inspect) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 7) {
                                material("Writing task", materials.task)
                                if !materials.source.isEmpty { material("Source Text", materials.source) }
                                if let prompt = materials.configuration?.systemPrompt, !prompt.isEmpty {
                                    material("Fixed Instruction", prompt)
                                }
                                ForEach(materials.details.indices, id: \.self) { index in
                                    material(materials.details[index].0, materials.details[index].1)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.frame(maxHeight: 140)
                    }
                    Text(L10n.text(materials.currentOnly ? "This task uses only the current materials. The previous conversation and memory will be skipped." :
                                   materials.memoryExcluded ? "This task asks to skip saved memory. Only the ordinary conversation shown here can be included." :
                                   materials.configuration == nil ? "Choose up to two snippets to insert as text." :
                                   "Choose up to two snippets for this request. The reply stays out of saved history and future requests."))
                        .font(.caption).foregroundStyle(.secondary)
                    if let previousDraft = materials.previousDraft {
                        Toggle(L10n.text("Send the Previous Draft"), isOn: $includePrevious)
                            .accessibilityIdentifier("copilotMemory.previous")
                        Text(L10n.text("The previous draft may repeat private snippets. Review it before sharing."))
                            .font(.caption.bold()).foregroundStyle(.orange)
                        ScrollView {
                            Text(verbatim: previousDraft).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }.frame(height: 75)
                    }
                }
                if materials.allowsSnippets {
                    LocalDraftWorkspaceView(session: session, close: { finish(.cancelled) }, canOpenModelSettings: false,
                                            snippetToSave: materials.snippetToSave)
                }
                if !manage && !session.pickedRecords.isEmpty && !session.hiddenForPrivacy {
                    Text(L10n.text("Snippets for This Request")).font(.caption.bold())
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(session.pickedRecords) { Text(verbatim: $0.text).font(.callout).textSelection(.enabled) }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(height: session.pickedRecords.count == 1 ? 45 : 78)
                    .accessibilityIdentifier("copilotMemory.review")
                }
                ViewThatFits(in: .horizontal) {
                    HStack { cancelButton; withoutMemoryButton; sendButton }
                    VStack(alignment: .leading, spacing: 7) {
                        HStack { cancelButton; withoutMemoryButton }
                        sendButton
                    }
                }
            }
            .padding(16)
            .accessibilityIdentifier("copilotMemory.panel")
        }

        private var cancelButton: some View {
            Button(L10n.text(manage ? "Done" : "Cancel")) { finish(.cancelled) }
                .keyboardShortcut(.cancelAction)
        }

        @ViewBuilder private var withoutMemoryButton: some View {
            if !manage {
                Button(L10n.text(materials.previousDraft == nil ? "Continue Without Memory" : "Skip Previous Draft and Memory")) {
                    finish(.withoutMemory)
                }
                .accessibilityIdentifier("copilotMemory.without")
            }
        }

        @ViewBuilder private var sendButton: some View {
            if !manage && materials.allowsSnippets {
                Button(L10n.text(materials.configuration == nil ? "Insert with Memory" :
                                     (session.pickedRecords.isEmpty ? "Send with Previous Draft" : "Send with Memory"))) {
                    confirm(includePrevious)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: .command)
                .accessibilityIdentifier("copilotMemory.confirm")
                .disabled((session.pickedRecords.isEmpty && !includePrevious) || session.memoryBusy ||
                          session.editor != nil || session.confirmation != nil || session.hiddenForPrivacy ||
                          (session.memoryError != nil && !session.pickedRecords.isEmpty))
            }
        }

        private var scope: String {
            var labels = [L10n.text("Writing task")]
            if let prompt = materials.configuration?.systemPrompt, !prompt.isEmpty {
                labels.append(L10n.text("Fixed Instruction"))
            }
            if !materials.source.isEmpty { labels.append(L10n.format("Source · %lld characters", materials.source.count)) }
            for (kind, _) in materials.details {
                let label = L10n.text(kind)
                if !labels.contains(label) { labels.append(label) }
            }
            return labels.joined(separator: " · ")
        }

        private func material(_ title: String, _ value: String) -> some View {
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.text(title)).font(.caption.bold())
                Text(verbatim: value).textSelection(.enabled)
            }
        }

        @ViewBuilder private var destination: some View {
            if let configuration = materials.configuration {
                let host = URL(string: configuration.baseURL)?.host ?? ""
                Text(verbatim: configuration.model).font(.headline)
                Text(verbatim: CopilotMemoryTransport.destination(configuration))
                    .font(.caption).textSelection(.enabled)
                if AIRequestConfiguration.isLoopback(host) {
                    Text(L10n.text("The address is on this Mac. The service may forward the request."))
                        .font(.caption.bold()).foregroundStyle(.orange)
                } else {
                    Label(L10n.text(!materials.allowsSnippets ? "This sends the displayed request materials to a service outside this Mac." :
                                    "This sends the selected snippets and request materials to a service outside this Mac."),
                          systemImage: "exclamationmark.triangle")
                        .font(.caption.bold()).foregroundStyle(.orange)
                }
            } else {
                Text(L10n.text("Insert text on this Mac")).font(.headline)
            }
        }
    }

    private var panel: NSPanel?
    private var completion: ((Decision) -> Void)?
    private var session: LocalDraftSession?
    private weak var parent: NSWindow?
    private var parentObserver: NSObjectProtocol?

    #if NC_APP_TEST
    struct TestPresentation {
        let window: NSWindow
        let session: LocalDraftSession
        let materials: Materials
        let confirm: (Bool) -> Void
        let withoutMemory: () -> Void
        let cancel: () -> Void
    }
    static var testStore: LocalMemoryStore?
    static var presentOffscreen: ((TestPresentation) -> Void)?
    static var chooseDirectAction: (() -> NSApplication.ModalResponse)?
    #endif

    func show(_ materials: Materials, parent: NSWindow? = nil, manage: Bool = false,
              preserveExternalFocus: Bool = false,
              store: LocalMemoryStore = .shared, completion: @escaping (Decision) -> Void) {
        cancel()
        self.completion = completion
        self.parent = parent ?? NSApp.keyWindow
        #if NC_APP_TEST
        let store = Self.testStore ?? store
        #endif
        let session = LocalDraftSession(original: manage ? nil : materials.source, store: store,
                                        copilotIntent: manage ? nil : materials.task,
                                        browseMemory: materials.allowsSnippets,
                                        privacyLock: { [weak self] in self?.cancel() })
        self.session = session
        var style: NSWindow.StyleMask = [.titled, .closable, .resizable]
        if preserveExternalFocus { style.insert(.nonactivatingPanel) }
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 590),
                            styleMask: style, backing: .buffered, defer: false)
        panel.title = L10n.text(manage ? "Manage Local Memory…" : "Use Local Memory")
        panel.identifier = NSUserInterfaceItemIdentifier("copilotMemory")
        panel.minSize = NSSize(width: 350, height: 510)
        panel.level = .modalPanel
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        let confirm: (Bool) -> Void = { [weak self, weak session] includePrevious in
            guard materials.allowsSnippets, let self, let session, self.session === session,
                  !session.memoryBusy, session.editor == nil, session.confirmation == nil,
                  !session.hiddenForPrivacy else { return }
            let records = session.pickedRecords
            let previous = includePrevious ? materials.previousDraft : nil
            guard (session.memoryError == nil || records.isEmpty), !records.isEmpty || previous != nil else { return }
            self.finish(.withMemory(.init(records: records, configuration: materials.configuration,
                                          store: store, previousDraft: previous)))
        }
        panel.contentView = NSHostingView(rootView: Content(session: session, materials: materials,
                                                            manage: manage, finish: { [weak self] in self?.finish($0) },
                                                            confirm: confirm))
        self.panel = panel
        if let parent = self.parent {
            parentObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
                                                                     object: parent, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.cancel() }
            }
        }
        #if NC_APP_TEST
        if let present = Self.presentOffscreen {
            present(.init(window: panel, session: session, materials: materials, confirm: confirm,
                          withoutMemory: { [weak self, weak session] in
                              if let self, self.session === session { self.finish(.withoutMemory) }
                          }, cancel: { [weak self, weak session] in
                              if let self, self.session === session { self.cancel() }
                          }))
            return
        }
        #endif
        panel.center()
        if !preserveExternalFocus { NSApp.activate(ignoringOtherApps: true) }
        panel.makeKeyAndOrderFront(nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { cancel(); return false }
    func windowDidResignKey(_ notification: Notification) { cancel() }

    func cancel() { finish(.cancelled) }

    private func finish(_ decision: Decision) {
        guard let completion else { return }
        self.completion = nil
        if let parentObserver { NotificationCenter.default.removeObserver(parentObserver) }
        parentObserver = nil
        let restoreFocus = panel?.isKeyWindow == true
        panel?.delegate = nil
        panel?.close()
        panel = nil
        session?.dispose()
        session = nil
        if restoreFocus, parent?.isVisible == true { parent?.makeKey() }
        completion(decision)
    }

    /// A direct command keeps its original host transaction until the user decides.
    static let pauseAutomatic = NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertThirdButtonReturn.rawValue + 1)

    static func directAction(title: String, details: String, automaticMemory: Bool = false,
                             manualMemory: Bool = true) -> NSApplication.ModalResponse {
        #if NC_APP_TEST
        if let decision = chooseDirectAction { return decision() }
        #endif
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = automaticMemory ? details + "\n" +
            L10n.text("Approved global or relevant memory can be included automatically.") : details
        alert.addButton(withTitle: L10n.text("Continue"))
        if manualMemory { alert.addButton(withTitle: L10n.text("Use Local Memory…")) }
        alert.addButton(withTitle: L10n.text("Cancel")).keyEquivalent = "\u{1b}"
        if automaticMemory { alert.addButton(withTitle: L10n.text("Continue Without Memory")) }
        let decision = alert.runModal()
        if !manualMemory && decision == .alertSecondButtonReturn { return .alertThirdButtonReturn }
        return decision
    }
}
