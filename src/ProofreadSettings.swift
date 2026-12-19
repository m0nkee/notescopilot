import SwiftUI
import Carbon

@MainActor
enum ProofreadManual {
    static func writeTarget(in app: NSRunningApplication, matching text: String) -> InstructionInsertionTarget? {
        guard SelectionScope.allowsResultWrite(in: app, requiresGlobalScope: false) else { return nil }
        return InstructionInsertionTarget.capture(in: app, matchingSelection: text)
    }

    static func selection(in app: NSRunningApplication) -> String? {
        guard SelectionScope.allowsResultWrite(in: app, requiresGlobalScope: false),
              let host = ProofreadHost.focused(app, forManualSelection: true),
              host.composition == .committed, !IsSecureEventInputEnabled() else { return nil }
        let text: String
        if let range = host.selectedRange {
            guard (1...640).contains(range.length),
                  let selected = AXText.attribute(host.field, kAXSelectedTextAttribute) as? String,
                  selected.utf16.count == range.length, host.selectedRange == range else { return nil }
            text = selected
        } else {
            guard let raw = AXText.attribute(host.field, "AXSelectedTextMarkerRange"),
                  CFGetTypeID(raw) == AXTextMarkerRangeGetTypeID(),
                  let length = (AXText.parameter(host.field, "AXLengthForTextMarkerRange", raw) as? NSNumber)?.intValue,
                  (1...640).contains(length),
                  let selected = AXText.parameter(host.field, "AXStringForTextMarkerRange", raw) as? String,
                  selected.utf16.count == length,
                  let after = AXText.attribute(host.field, "AXSelectedTextMarkerRange"), CFEqual(after, raw) else { return nil }
            text = selected
        }
        guard (1...160).contains(text.count),
              host.same(as: ProofreadHost.focused(app, forManualSelection: true)),
              host.composition == .committed else { return nil }
        return text
    }

    static func edits(_ text: String, scope: String, deep: Bool = false) async throws -> [ProofreadEdit] {
        let raw = try await LocalProofreader.shared.candidates(text)
        guard let store = ProofreadFeedbackStore.standard else { throw ProofreadFeedbackStore.StoreError.sqlite }
        var edits = try store.suggestions(raw, text: text, scope: scope).map(\.0)
        if deep && UserDefaults.standard.bool(forKey: ProofreadPreferences.review),
           let extra = try? await ProofreadReview.shared.review(text, manual: true) {
            // The generative reviewer has no calibrated CSC probability. It may
            // supplement the fast pass but cannot displace a corroborated edit.
            for (edit, _) in try store.suggestions(extra, text: text, scope: scope)
                where !edits.contains(where: { NSIntersectionRange($0.range, edit.range).length > 0 }) {
                edits.append(edit)
            }
        }
        try Task.checkCancellation()
        return edits
    }

    static func result(_ text: String, scope: String, deep: Bool) async throws -> String {
        let edits = try await edits(text, scope: scope, deep: deep).sorted { $0.range.location > $1.range.location }
        let result = NSMutableString(string: text)
        for e in edits { result.replaceCharacters(in: e.range, with: e.new) }
        return result as String
    }
}

struct ProofreadSettingsView: View {
    @ObservedObject private var live = LiveProofreadController.shared
    @ObservedObject private var modelDelivery = ProofreadModelDelivery.shared
    @AppStorage(ProofreadPreferences.enabled) private var enabled = false
    @AppStorage(ProofreadPreferences.review) private var review = false
    @AppStorage(ProofreadPreferences.edgeStatus) private var edgeStatus = true
    @State private var liveScope = ProofreadPreferences.scope()
    @State private var hosts = ProofreadPreferences.apps()
    @State private var newHost = ""
    @State private var expanded = false
    @State private var clearAlert = false
    @State private var terms: [ProofreadFeedbackStore.Term] = []
    @State private var examples: [(Int, String)] = []
    @State private var scope = "com.apple.Notes"
    @State private var word = ""
    @State private var original = ""
    @State private var target = ""
    @State private var message = ""
    @State private var modelImportMessage = ""
    @State private var currentThreshold = ProofreadFeedbackStore.initialThreshold
    private var store: ProofreadFeedbackStore? { ProofreadFeedbackStore.standard }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(L10n.text("Enable Live Proofreading"), isOn: $enabled).toggleStyle(.switch)
            Text(L10n.text("Checks committed Chinese text on this Mac. Live proofreading may wait for more context before suggesting a homophone. For a manual check, select text and choose Proofread Selected Text Locally (Preview) from the status menu."))
                .font(.caption).foregroundStyle(.secondary)
            if case .downloading = modelDelivery.phase {
                if let progress = modelDelivery.phase.downloadProgress {
                    ProgressView(modelDelivery.phase.message, value: progress)
                } else {
                    ProgressView(ProofreadCheckPhase.downloading.title)
                }
            } else {
                Text(modelDelivery.phase.message).font(.caption).textSelection(.enabled)
            }
            HStack {
                if live.modelAvailability == .unavailable, ProofreadPreferences.isEffective(), AXIsProcessTrusted() {
                    Button(L10n.text("Retry Model Preparation")) { live.retryModel() }
                }
                switch modelDelivery.phase {
                case .idle, .missing, .failed:
                    Button(L10n.text("Import Local Model…")) { importModel() }
                default: EmptyView()
                }
            }
            if !modelImportMessage.isEmpty { Text(modelImportMessage).font(.caption).textSelection(.enabled) }
            Toggle(L10n.text("Show proofreading status beside editors"), isOn: $edgeStatus)
            Text(L10n.text("Click the icon beside the editor or choose Check Current App in the NotesCopilot menu to see what was checked."))
                .font(.caption).foregroundStyle(.secondary)
            if enabled {
                Text(L10n.text("When suggestions are available, press ⌃⇧⌘P to show them. Press the shortcut beside a row to select it."))
                    .font(.caption).foregroundStyle(.secondary)
                Picker(L10n.text("Apps for Live Proofreading"), selection: $liveScope) {
                    Text(L10n.text("All eligible apps")).tag(ProofreadPreferences.Scope.global)
                    Text(L10n.text("Selected apps")).tag(ProofreadPreferences.Scope.selected)
                }
                .onChange(of: liveScope) { UserDefaults.standard.set($0.rawValue, forKey: ProofreadPreferences.scopeKey) }
                Text(L10n.text("Pause and app privacy exclusions still apply. Secure, sensitive, search, and address fields are skipped."))
                    .font(.caption).foregroundStyle(.secondary)
                if liveScope == .selected {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), alignment: .leading)], alignment: .leading) {
                        ForEach(appIDs, id: \.self) { id in
                            Toggle(appName(id), isOn: Binding(get: { hosts.contains(id) }, set: { on in
                                hosts.removeAll { $0 == id }
                                if on { hosts.append(id) }
                                UserDefaults.standard.set(hosts, forKey: ProofreadPreferences.hosts)
                            }))
                        }
                    }
                    HStack {
                        TextField(L10n.text("App bundle identifier"), text: $newHost)
                        Button(L10n.text("Add app")) {
                            let id = newHost.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !id.isEmpty, !hosts.contains(id) else { return }
                            hosts.append(id)
                            UserDefaults.standard.set(hosts, forKey: ProofreadPreferences.hosts)
                            newHost = ""
                        }.disabled(newHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                Toggle(L10n.text("Review with a Verified Local Qwen3.5 9B Model"), isOn: $review)
                let engineStatus = live.modelAvailability == .downloading || live.modelStatus == modelDelivery.phase.message
                    ? "" : live.modelStatus
                Text([engineStatus, live.status, live.reviewerStatus, live.assessment]
                    .filter { !$0.isEmpty }.joined(separator: "\n"))
                    .font(.caption).textSelection(.enabled)
            }
            DisclosureGroup(L10n.text("Dictionary, Replay, and Learning History"), isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 7) {
                    Picker(L10n.text("Application Scope"), selection: $scope) {
                        Text(L10n.text("All Apps")).tag("*")
                        ForEach(appIDs, id: \.self) { id in Text(appName(id)).tag(id) }
                    }
                    HStack {
                        TextField(L10n.text("Word or phrase to protect"), text: $word)
                        Button(L10n.text("Protect")) { perform { try store?.saveTerm(scope: scope, phrase: word); word = "" } }.disabled(word.isEmpty)
                    }
                    ForEach(terms) { t in
                        HStack {
                            Text("\(appName(t.scope)) · \(t.phrase)" + (t.kind == "auto" ? " → \(t.new)" : L10n.text(" (protected)")))
                            Spacer(); Button(L10n.text("Delete")) { perform { try store?.removeTerm(t.id) } }
                        }
                    }
                    if scope != "*" {
                        Text(L10n.format("Current suggestion threshold %.2f", currentThreshold)).font(.caption)
                        Text(L10n.text("Save Replay Example stores the original text. Use a separate sample and leave the expected result identical for a correct sentence.")).font(.caption)
                        TextField(L10n.text("Original replay sentence"), text: $original)
                        TextField(L10n.text("Expected correction"), text: $target)
                        HStack {
                            Button(L10n.text("Save Replay Example")) {
                                let text = original, expected = target, app = scope
                                Task {
                                    do {
                                        let raw = try await LocalProofreader.shared.candidates(text)
                                        let words = try store?.terms(scope: app).filter { $0.kind == "protect" }.map(\.phrase) ?? []
                                        let choices = ProofreadProtection.filter(raw, text: text, words: words)
                                        try store?.saveExample(scope: app, original: text, target: expected, choices: choices)
                                        original = ""; target = ""; refresh()
                                    } catch { message = error.localizedDescription }
                                }
                            }.disabled(original.isEmpty || target.isEmpty)
                            Button(L10n.text("Roll Back This App’s Threshold")) { perform { try store?.rollback(scope: scope) } }
                        }
                    }
                    ForEach(examples, id: \.0) { example in
                        HStack { Text(example.1).lineLimit(1); Spacer(); Button(L10n.text("Delete Example")) { perform { try store?.removeExample(example.0) } } }
                    }
                    Button(L10n.text("Clear Local Learning Data…")) { clearAlert = true }
                    if !message.isEmpty { Text(message).font(.caption) }
                }.padding(.top, 6)
            }.onChange(of: expanded) { if $0 { refresh() } }.onChange(of: scope) { _ in refresh() }
        }.onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            hosts = ProofreadPreferences.apps()
            liveScope = ProofreadPreferences.scope()
        }
        .alert(L10n.text("Clear the dictionary, feedback, and replay examples?"), isPresented: $clearAlert) {
            Button(L10n.text("Cancel"), role: .cancel) {}
            Button(L10n.text("Clear"), role: .destructive) { perform { try store?.clear() } }
        }
    }

    private func importModel() {
        let panel = NSOpenPanel()
        panel.title = L10n.text("Import Local Model…")
        panel.message = L10n.text("Choose a proofreading model archive, an older NotesCopilot app or installer, or a ProofreadModel folder.")
        panel.canChooseDirectories = true
        panel.treatsFilePackagesAsDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            modelImportMessage = ""
            Task {
                do { try await modelDelivery.importLocal(url) }
                catch { modelImportMessage = error.localizedDescription }
            }
        }
    }
    private var appIDs: [String] {
        Set(ProofreadHost.knownApps.keys).union(hosts).union(terms.map(\.scope).filter { $0 != "*" }).sorted()
    }

    private func appName(_ id: String) -> String {
        ProofreadHost.knownApps[id].map(L10n.text) ?? id
    }

    private func refresh() {
        do {
            terms = try store?.terms() ?? []
            examples = try store?.recordedExamples() ?? []
            currentThreshold = try store?.threshold(scope: scope) ?? ProofreadFeedbackStore.initialThreshold
        }
        catch { message = error.localizedDescription }
    }
    private func perform(_ action: () throws -> Void) {
        do { try action(); message = ""; refresh() } catch { message = error.localizedDescription }
    }
}
