import SwiftUI

struct LocalMemoryAutomationSettings: View {
    @ObservedObject private var automation = LocalMemoryAutomation.shared
    @State private var port = ""
    @State private var model = ""
    @State private var check: Task<Void, Never>?
    @State private var modelStatus: String?
    @State private var authorization: AIRequestConfiguration?
    @State private var showAuthorization = false
    @State private var languages: [String]?
    @State private var isExpanded: Bool

    init(expanded: Bool = false, availableLanguages: [String]? = nil) {
        _isExpanded = State(initialValue: expanded)
        _languages = State(initialValue: availableLanguages)
    }

    var body: some View {
        DisclosureGroup(L10n.text("Automatic Memory Settings"), isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 8) {
                learning
                Divider()
                reference
            }.padding(.top, 6)
        }
        .onAppear {
            port = String(automation.configuredPort)
            model = automation.configuredModel
        }
        .task(id: isExpanded) {
            if isExpanded, languages == nil { languages = await automation.recall.supportedLanguages() }
        }
        .onDisappear { check?.cancel(); check = nil }
    }

    private var learning: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(L10n.text("Local Learning")).font(.subheadline.bold())
            Text(L10n.text("After a successful request, the app checks your own instruction for a lasting writing preference. Only eligible text reaches Ollama. Selected text, notes, attachments and replies are excluded."))
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                TextField(L10n.text("Installed Ollama Model"), text: $model)
                    .accessibilityIdentifier("localMemory.extractModel")
                TextField(L10n.text("Port"), text: $port)
                    .frame(width: 60).accessibilityIdentifier("localMemory.extractPort")
            }.disabled(automation.learningEnabled || check != nil)
            Text(L10n.format("Learning address: 127.0.0.1:%@", port))
                .font(.caption2).foregroundStyle(.secondary)
            if automation.learningEnabled {
                Button(L10n.text("Turn Off Local Learning")) { automation.setLearning(nil) }
            } else {
                Button(L10n.text("Check Installed Model and Enable Learning"), action: enableLearning)
                    .disabled(check != nil || currentModel == nil)
                    .accessibilityIdentifier("localMemory.enableLearning")
            }
            if let status = modelStatus ?? automation.learningStatus {
                Text(status).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var reference: some View {
        VStack(alignment: .leading, spacing: 5) {
            Toggle(L10n.text("Automatically Use Global and Relevant Memory"),
                   isOn: Binding(get: { automation.referenceEnabled }, set: automation.setReference))
                .accessibilityIdentifier("localMemory.enableReference")
            Text(L10n.text("Private snippets require confirmation every time. Automatic use is available for confirmed offline drafts and model destinations you approve here."))
                .font(.caption).foregroundStyle(.secondary)
            if let languages {
                Text(languages.isEmpty ? L10n.text("Recall uses keywords on this Mac.") :
                    L10n.format("On-device sentence vectors: %@. Keyword fallback is available.", languages.joined(separator: ", ")))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if automation.referenceEnabled {
                if let address = automation.destination?.dropFirst().first,
                   let name = automation.destination?.last {
                    Text(verbatim: "\(name) · \(address)").font(.caption).textSelection(.enabled)
                    Button(L10n.text("Revoke Destination Approval")) { automation.authorize(nil) }
                }
                Button(L10n.text("Review Approval for Current Model…")) {
                    authorization = try? AIRequestConfiguration.current()
                    showAuthorization = true
                }.accessibilityIdentifier("localMemory.reviewDestination")
                    .disabled((try? AIRequestConfiguration.current()) == nil)
            }
            if let usage = automation.lastUsage { Text(usage).font(.caption).foregroundStyle(.secondary) }
        }
        .alert(L10n.text("Approve Automatic Memory for This Destination?"), isPresented: $showAuthorization,
               presenting: authorization) { configuration in
            Button(L10n.text("Approve Destination")) {
                if (try? AIRequestConfiguration.current()) == configuration { automation.authorize(configuration) }
            }
            Button(L10n.text("Cancel"), role: .cancel) {}
        } message: { configuration in
            Text(L10n.format("Future requests can automatically send up to two non-private snippets to %@ (%@). The service may be outside this Mac. You can revoke approval here.",
                             configuration.model, CopilotMemoryTransport.destination(configuration)))
        }
    }

    private var currentModel: LocalMemoryOllama? {
        Int(port).flatMap { LocalMemoryOllama(port: $0, model: model.trimmingCharacters(in: .whitespaces)) }
    }

    private func enableLearning() {
        guard let target = currentModel else { return }
        modelStatus = L10n.text("Checking installed local model…")
        check = Task {
            defer { check = nil }
            do {
                try await target.installed()
                try Task.checkCancellation()
                automation.setLearning(target)
                modelStatus = nil
            } catch {
                if !Task.isCancelled { modelStatus = L10n.text("The installed local model could not be verified.") }
            }
        }
    }
}
