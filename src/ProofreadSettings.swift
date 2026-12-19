import SwiftUI
import Carbon

@MainActor
enum ProofreadManual {
    static func selection(in app: NSRunningApplication) -> String? {
        guard AXIsProcessTrusted(), !IsSecureEventInputEnabled(), let id = app.bundleIdentifier,
              SelectionScope.passesAppList(id), NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else { return nil }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        guard let field = InputFieldBridge.focusedElement(in: app, application: ax), !AXText.isProtected(field) else { return nil }
        if ["com.apple.Safari", "com.google.Chrome"].contains(id) && ExplainCapture.webArea(of: field) == nil { return nil }
        if let range = AXText.range(of: field), !(1...640).contains(range.length) { return nil }
        guard let text = AXText.attribute(field, kAXSelectedTextAttribute) as? String, (1...160).contains(text.count) else { return nil }
        return text
    }

    static func result(_ text: String, scope: String, deep: Bool) async throws -> String {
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
        edits.sort { $0.range.location > $1.range.location }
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
    @State private var hosts = ProofreadPreferences.apps()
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
            Text(L10n.text("Checks committed Chinese text on this Mac. Suggestions can be incorrect or missing. For a manual check, select text and choose Proofread Selected Text Locally (Preview) from the status menu."))
                .font(.caption).foregroundStyle(.secondary)
            Text(modelDelivery.phase.message).font(.caption).textSelection(.enabled)
            HStack {
                if case .failed = modelDelivery.phase, ProofreadPreferences.isEffective(), AXIsProcessTrusted() {
                    Button(L10n.text("Retry Model Download")) { live.retryModel() }
                }
                switch modelDelivery.phase {
                case .idle, .missing, .failed:
                    Button(L10n.text("Import Local Model…")) { importModel() }
                default: EmptyView()
                }
            }
            if !modelImportMessage.isEmpty { Text(modelImportMessage).font(.caption).textSelection(.enabled) }
            if enabled {
                Text(L10n.text("Hover over an underline to review the suggestion. In TextEdit, press Tab to apply it only if the card shows Tab. In Chrome and Safari, click Apply (接受) when offered. Tab still moves focus as usual in those browsers. Use the proofreading button beside the editor to see all suggestions."))
                    .font(.caption).foregroundStyle(.secondary)
                Text(L10n.text("Apps for Live Proofreading")).font(.headline)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), alignment: .leading)], alignment: .leading) {
                    ForEach(ProofreadHost.knownApps.keys.sorted(), id: \.self) { id in
                        Toggle(ProofreadHost.knownApps[id] ?? id, isOn: Binding(get: { hosts.contains(id) }, set: { on in
                            hosts.removeAll { $0 == id }
                            if on { hosts.append(id) }
                            UserDefaults.standard.set(hosts, forKey: ProofreadPreferences.hosts)
                        }))
                    }
                }
                Toggle(L10n.text("Review with a Verified Local Qwen3.5 9B Model"), isOn: $review)
                Text([live.modelStatus, live.status, live.reviewerStatus, live.assessment].filter { !$0.isEmpty }.joined(separator: "\n"))
                    .font(.caption).textSelection(.enabled)
            }
            DisclosureGroup("词表、回放与撤销学习", isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 7) {
                    Picker("应用范围", selection: $scope) {
                        Text("全部应用").tag("*")
                        ForEach(ProofreadHost.knownApps.keys.sorted(), id: \.self) { id in Text(ProofreadHost.knownApps[id] ?? id).tag(id) }
                    }
                    HStack {
                        TextField("保留的词或搭配", text: $word)
                        Button("保留") { perform { try store?.saveTerm(scope: scope, phrase: word); word = "" } }.disabled(word.isEmpty)
                    }
                    ForEach(terms) { t in
                        HStack {
                            Text("\(ProofreadHost.knownApps[t.scope] ?? t.scope) · \(t.phrase)" + (t.kind == "auto" ? " → \(t.new)" : "（保护）"))
                            Spacer(); Button("删除") { perform { try store?.removeTerm(t.id) } }
                        }
                    }
                    if scope != "*" {
                        Text("当前提示阈值 " + String(format: "%.2f", currentThreshold)).font(.caption)
                        Text("独立回放例句仅在点「收藏」后保存原文。填写单独准备的句子，正确句可原样填写。").font(.caption)
                        TextField("回放原句", text: $original)
                        TextField("期望校对稿", text: $target)
                        HStack {
                            Button("收藏回放例句") {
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
                            Button("回退该应用阈值") { perform { try store?.rollback(scope: scope) } }
                        }
                    }
                    ForEach(examples, id: \.0) { example in
                        HStack { Text(example.1).lineLimit(1); Spacer(); Button("删除例句") { perform { try store?.removeExample(example.0) } } }
                    }
                    Button("清空本地学习记录…") { clearAlert = true }
                    if !message.isEmpty { Text(message).font(.caption) }
                }.padding(.top, 6)
            }.onChange(of: expanded) { if $0 { refresh() } }.onChange(of: scope) { _ in refresh() }
        }.alert("清空词表、反馈和回放例句？", isPresented: $clearAlert) {
            Button("取消", role: .cancel) {}
            Button("清空", role: .destructive) { perform { try store?.clear() } }
        }
    }

    private func importModel() {
        let panel = NSOpenPanel()
        panel.title = L10n.text("Import Local Model…")
        panel.message = L10n.text("Choose a proofreading model archive, a verified older NotesCopilot installer, or a ProofreadModel folder.")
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
