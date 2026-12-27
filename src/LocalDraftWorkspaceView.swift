import SwiftUI

struct LocalMemorySettingsButton: View {
    @State private var showing = false
    @AppStorage(LocalDraftSession.featureKey) private var draftEnabled = true

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(L10n.text("Show Skills & Memory in Writing Tools"), isOn: $draftEnabled)
            LocalMemoryAutomationSettings()
            Button(L10n.text("Manage Local Memory…")) { showing = true }
                .accessibilityIdentifier("localMemory.manage")
        }
        .sheet(isPresented: $showing) {
            LocalMemoryManager { showing = false }
        }
        .onChange(of: draftEnabled) { enabled in
            if !enabled {
                DistributedNotificationCenter.default().postNotificationName(LocalDraftSession.featureDisabled,
                    object: nil, userInfo: nil, deliverImmediately: true)
            }
        }
    }
}

private struct LocalMemoryManager: View {
    @StateObject private var session = LocalDraftSession()
    var close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L10n.text("Local Memory")).font(.headline)
                Spacer()
                Button(L10n.text("Done"), action: close)
            }
            LocalDraftWorkspaceView(session: session, close: close)
        }
        .padding(16)
        .frame(width: 490, height: 450)
        .onDisappear { session.dispose() }
    }
}

struct LocalDraftWorkspaceView: View {
    @ObservedObject var session: LocalDraftSession
    var close: () -> Void
    var canOpenModelSettings = true
    var snippetToSave: String? = nil
    @State private var details = false
    @State private var reviewDetails = false
    @State private var memoryCategory: LocalMemoryScope?
    @FocusState private var memorySearchFocused: Bool
    @ObservedObject private var automation = LocalMemoryAutomation.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if session.hiddenForPrivacy {
                Text(L10n.text("Local Memory is hidden while the Mac is locked."))
                Button(L10n.text("Show Local Memory"), action: session.unlockMemory)
            } else {
                GeometryReader { viewport in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            if !session.isManager && !session.isCopilotPicker {
                                if session.isReviewing {
                                    review(editorHeight: max(120, viewport.size.height - 116))
                                } else {
                                    materials
                                }
                            }
                            if !session.isReviewing { memory }
                        }
                        .padding(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                if let confirmation = session.confirmation {
                    confirm(confirmation)
                }
                if let status = session.status {
                    Text(status).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("localDraft.status")
                }
                if let usage = session.memoryUsage {
                    Text(usage).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("copilotMemory.used")
                }
                if !session.isManager, !session.isCopilotPicker, session.confirmation == nil { actions }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .controlSize(.small)
        .onChange(of: details) { if $0 { session.refreshContext() } }
        .onChange(of: reviewDetails) { if $0 { session.refreshContext() } }
        .onChange(of: session.snapshot != nil) {
            if $0 && session.isCopilotPicker { memorySearchFocused = true }
        }
    }

    private var materials: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: session.original ?? "")
                .lineLimit(2).font(.callout).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Picker(L10n.text("Skill"), selection: Binding(get: { session.skill?.id }, set: session.chooseSkill)) {
                Text(L10n.text("Handwritten Request")).tag(nil as LocalDraftSkill.ID?)
                ForEach(session.skills) { skill in
                    Text(skill.id == .replyV1 ? L10n.format("%@ · Built-in", L10n.text("Draft a Reply"))
                         : L10n.format("%@ · Custom", skill.label))
                        .tag(Optional(skill.id))
                }
            }
            .accessibilityIdentifier("localDraft.skill")
            if session.skill?.isUsable == false {
                Text(LocalDraftError.invalidSkill.localizedDescription).font(.caption).foregroundStyle(.secondary)
            }
            LocalDraftInstructionField(text: Binding(get: { session.instruction }, set: session.updateInstruction),
                                       placeholder: L10n.text(session.skill == nil ? "This Request" : "Additional Request (Optional)"))
            if !session.instruction.isEmpty {
                count(session.instruction, characters: 300, bytes: 1536)
            }
            if session.targets.isEmpty {
                Text(L10n.text("No supported local model is configured. You can still manage and copy snippets."))
                    .font(.caption).foregroundStyle(.secondary)
                if canOpenModelSettings {
                    Button(L10n.text("View Model Settings")) {
                        NotificationCenter.default.post(name: LocalDraftSession.openModelSettings, object: nil)
                    }
                } else {
                    Text(L10n.text("Open NotesCopilot → Settings → Model to configure a local model."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Picker(L10n.text("Local Model"), selection: Binding(get: { session.target?.id }, set: session.chooseTarget)) {
                    Text(L10n.text("Choose a Local Model")).tag(nil as UUID?)
                    ForEach(session.targets) { target in
                        Text(verbatim: target.label).tag(Optional(target.id))
                    }
                }
                .accessibilityIdentifier("localDraft.target")
                if let target = session.target {
                    Text(verbatim: target.address).font(.caption).foregroundStyle(.secondary)
                    Toggle(L10n.text("I confirmed this service and model run offline"),
                           isOn: Binding(get: { session.offlineConfirmed }, set: session.confirmOffline))
                        .accessibilityIdentifier("localDraft.offline")
                    if automation.referenceEnabled || automation.learningEnabled {
                        Toggle(L10n.text("Pause Automatic Memory for This Action"), isOn: $session.skipAutomaticMemory)
                            .accessibilityIdentifier("copilotMemory.pause")
                    }
                }
            }
            DisclosureGroup(L10n.format("Materials · %lld of 2 snippets", Int64(session.requestedRecords.count)),
                            isExpanded: $details) {
                materialDetails(session.materials, target: (session.frozenPlan?.target ?? session.target))
            }
            Divider()
        }
    }

    private func materialDetails(_ materials: LocalDraftPlan.Materials, target: LocalDraftTarget?) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            if let target { detail(L10n.text("Local Model"), target.label + " · " + target.address) }
            detail(L10n.text("Fixed Instruction"), LocalDraftPlan.system)
            if let skill = materials.skill { detail(L10n.text("Skill"), skill) }
            if let instruction = materials.instruction { detail(L10n.text("This Request"), instruction) }
            detail(L10n.text("Selected Text"), materials.selection)
            ForEach(Array((materials.memory ?? []).enumerated()), id: \.offset) { _, snippet in
                detail(L10n.text("Memory Snippet"), snippet)
            }
        }
        .padding(.vertical, 5)
        .textSelection(.enabled)
    }

    private func detail(_ label: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: text).font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var memory: some View {
        let canShowSuggestions = session.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && session.editor == nil
        let suggested = canShowSuggestions ? session.suggestions : []
        let suggestedIDs = Set(suggested.map(\.id))
        let visible = session.visibleRecords.filter { memoryCategory == nil || $0.scope == memoryCategory }
        let browse = visible.filter { !suggestedIDs.contains($0.id) }
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(L10n.text("Local Memory")).font(.subheadline.weight(.semibold))
                if let snapshot = session.snapshot {
                    Text(L10n.format("%lld of 100", Int64(snapshot.items.count)))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(L10n.text(session.isManager && snippetToSave == nil ? "Add Snippet" : "Remember This Text")) {
                    session.beginEdit(startingWith: snippetToSave)
                }
                .accessibilityIdentifier("localMemory.add")
                .disabled(session.snapshot == nil || session.memoryBusy || session.editor != nil)
            }
            if let editor = session.editor { memoryEditor(editor) }
            if let error = session.memoryError {
                Text(error).font(.caption).foregroundStyle(.secondary)
                Button(L10n.text("Reload Memory"), action: session.reloadMemory)
            } else if session.snapshot == nil {
                ProgressView().controlSize(.small)
            }
            if let snapshot = session.snapshot {
                TextField(L10n.text("Search Snippets"), text: $session.query)
                    .focused($memorySearchFocused)
                    .accessibilityIdentifier("localMemory.search")
                if session.isManager {
                    Picker(L10n.text("Memory Category"), selection: $memoryCategory) {
                        Text(L10n.text("All Snippets")).tag(nil as LocalMemoryScope?)
                        ForEach(LocalMemoryScope.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
                    }.accessibilityIdentifier("localMemory.categoryFilter")
                }
                if canShowSuggestions && !session.isManager && !session.selectionChanged &&
                    (!suggested.isEmpty || !session.instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                    HStack {
                        if !suggested.isEmpty {
                            Text(L10n.text("Suggested Snippets")).font(.callout.weight(.semibold))
                                .accessibilityIdentifier("localMemory.suggestions")
                        } else if session.didRecallIntent {
                            Text(L10n.text("No strong matches. Search or browse below."))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 4)
                        if !session.isCopilotPicker && !session.instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Button(L10n.text("Suggest for This Request"), action: session.suggestForIntent)
                                .accessibilityIdentifier("localMemory.suggest")
                        }
                    }
                }
                if !session.isManager && !session.checked.isEmpty {
                    HStack {
                        Text(session.checked.count == 2 ? L10n.text("Two selected. Deselect one to choose another.")
                             : L10n.text("Selected snippets stay visible while searching."))
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        Button(L10n.text("Clear Selection"), action: session.clearChecks)
                    }
                }
                if visible.isEmpty {
                    Text(snapshot.items.isEmpty ? L10n.text("No snippets saved yet.") : L10n.text("No matching snippets."))
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(suggested) { suggestion in
                    recordRow(suggestion.record, reason: L10n.format("%@ · Shared terms · %@",
                        suggestion.source.title, suggestion.terms.joined(separator: " · ")))
                }
                if !suggested.isEmpty && !browse.isEmpty { Divider() }
                ForEach(browse) { record in recordRow(record) }
                if session.isManager && (!snapshot.items.isEmpty || automation.learningEnabled) {
                    Button(L10n.text("Clear All Snippets…"), action: session.requestClearMemory)
                        .disabled(session.memoryBusy)
                }
                if !snapshot.items.isEmpty {
                    Text(L10n.text("Copied text can be shared by Universal Clipboard or clipboard tools."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func recordRow(_ record: LocalMemoryRecord, reason: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if session.isManager {
                recordLabel(record, reason: reason)
            } else {
                Toggle(isOn: Binding(get: { session.checked.contains(record.id) }, set: { _ in session.toggle(record.id) })) {
                    recordLabel(record, reason: reason)
                }
                .toggleStyle(.checkbox)
                .disabled(session.memoryExcluded || (session.checked.count == 2 && !session.checked.contains(record.id)))
            }
            Menu {
                Button(L10n.text("Copy Snippet")) {
                    session.copy(record.text, message: L10n.text("Copied snippet."))
                }
                Button(L10n.text("Edit")) { session.beginEdit(record) }
                Button(L10n.text("Delete…"), role: .destructive) { session.confirmation = .delete(record) }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(L10n.format("Manage snippet: %@", record.text))
            .disabled(session.memoryBusy || session.editor != nil)
        }
        .padding(6)
        .background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
    }

    private func recordLabel(_ record: LocalMemoryRecord, reason: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: record.text).frame(maxWidth: .infinity, alignment: .leading)
            let origin = L10n.text(record.wasLearned ? "Learned from My Request" : "Saved Manually")
            let revision = record.wasManuallyRevised ? L10n.text("Edited Manually") : nil
            Text([record.scope.title, record.context?.project, origin, revision, reason].compactMap { $0 }.joined(separator: " · "))
                .font(.caption2).foregroundStyle(.secondary)
            if record.wasLearned && record.scope != .privateOnly && !LocalMemoryExtraction.permitsRecall(record) {
                Text(L10n.text("Available by manual selection only.")).font(.caption2).foregroundStyle(.secondary)
            }
            if let date = record.context?.validThrough {
                Text(L10n.format("Applies through %@", date.formatted(date: .abbreviated, time: .omitted)))
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private func memoryEditor(_ editor: LocalDraftSession.Editor) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if let duplicate = session.duplicate, session.editorIsCurrent {
                comparison(duplicate, editing: editor.record != nil)
            } else {
                Text(L10n.text(editor.record == nil ? "New Snippet" : "Edit Snippet")).font(.callout.weight(.semibold))
                if editor.rebased, let record = editor.record {
                    detail(L10n.text("Latest Saved Snippet"), record.text)
                }
                TextEditor(text: Binding(get: { session.editor?.text ?? "" }, set: session.updateEditorText))
                    .font(.body).frame(minHeight: 72, idealHeight: 98, maxHeight: 145)
                    .accessibilityLabel(L10n.text("Memory Snippet"))
                    .disabled(session.memoryBusy)
                count(editor.text, characters: 160, bytes: 768)
                Picker(L10n.text("Memory Category"), selection: Binding(get: { editor.scope }, set: session.updateEditorScope)) {
                    ForEach(LocalMemoryScope.allCases, id: \.self) { Text($0.title).tag($0) }
                }.accessibilityIdentifier("localMemory.scope")
                if editor.scope == .situational {
                    TextField(L10n.text("Project Name (Optional)"), text: Binding(get: { editor.project }, set: {
                        session.updateEditorContext(project: $0)
                    })).accessibilityIdentifier("localMemory.project")
                    Toggle(L10n.text("Set an End Date"), isOn: Binding(get: { editor.validThrough != nil }, set: { enabled in
                        session.updateEditorContext(through: enabled ? .now : nil)
                    }))
                    if let date = editor.validThrough {
                        DatePicker(L10n.text("Applies Through"), selection: Binding(get: { date }, set: {
                            session.updateEditorContext(through: $0)
                        }), displayedComponents: .date)
                    }
                }
                Text(L10n.text(editor.scope == .privateOnly ? "Private snippets require confirmation every time." :
                                "This category can be used automatically at an approved destination."))
                    .font(.caption).foregroundStyle(.secondary)
                Text(L10n.text(editor.record == nil
                               ? "Save one short phrase. Saving leaves it unchecked."
                               : "Saving clears this snippet’s selection in open drafts."))
                    .font(.caption).foregroundStyle(.secondary)
                if session.snapshot != nil && !session.editorIsCurrent && session.memoryError == nil {
                    Text(LocalMemoryError.conflict.localizedDescription).font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button(L10n.text("Cancel"), action: session.cancelEditor)
                    Spacer(minLength: 0)
                    if session.snapshot != nil && !session.editorIsCurrent {
                        Button(L10n.text("Use Latest Revision"), action: session.retryEditorOnLatest)
                    }
                    Button(L10n.text("Save Snippet"), action: session.saveEditor)
                        .disabled(!session.editorIsCurrent)
                        .accessibilityIdentifier("localMemory.save")
                }
                .disabled(session.memoryBusy)
            }
        }
        .padding(8)
        .background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
    }

    private func comparison(_ duplicate: LocalMemoryMatching.Duplicate, editing: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L10n.text(duplicate.exact ? "This snippet is already saved." : "A similar snippet is already saved."))
                .font(.callout.weight(.semibold))
                .accessibilityIdentifier("localMemory.comparison")
            detail(L10n.text("Saved Snippet"), duplicate.record.text)
            if !duplicate.exact {
                detail(L10n.text("Proposed Snippet"), duplicate.proposal)
                Text(L10n.text(editing
                    ? "Updating the saved snippet replaces its text and clears its selection. The snippet you started editing stays as it was."
                    : "Updating the saved snippet replaces its text and clears its selection in open drafts."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            ViewThatFits(in: .horizontal) {
                HStack {
                    comparisonNavigation(duplicate)
                    if !duplicate.exact { comparisonUpdates }
                }
                VStack(alignment: .leading, spacing: 5) {
                    HStack { comparisonNavigation(duplicate) }
                    if !duplicate.exact { HStack { comparisonUpdates } }
                }
            }
        }
        .disabled(session.memoryBusy)
    }

    @ViewBuilder
    private func comparisonNavigation(_ duplicate: LocalMemoryMatching.Duplicate) -> some View {
        Button(L10n.text("Back to Editing"), action: session.cancelComparison)
        Button(L10n.text(session.isManager ? "Copy Saved Snippet" : "Select Saved Snippet")) { session.useExistingSnippet() }
            .disabled(!session.isManager && (session.selectionChanged ||
                (session.checked.count == 2 && !session.checked.contains(duplicate.record.id))))
    }

    private var comparisonUpdates: some View {
        HStack {
            Button(L10n.text("Keep Both"), action: session.keepBothSnippets)
            Button(L10n.text("Update Saved Snippet"), action: session.updateExistingSnippet)
        }
    }

    private func count(_ text: String, characters: Int, bytes: Int) -> some View {
        Text(L10n.format("%lld/%lld characters · %lld/%lld UTF-8 bytes",
                         Int64(text.count), Int64(characters), Int64(text.utf8.count), Int64(bytes)))
            .font(.caption).monospacedDigit()
            .foregroundStyle(text.count > characters || text.utf8.count > bytes ? Color.red : Color.secondary)
    }

    private func review(editorHeight: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker(L10n.text("Review"), selection: $session.review) {
                ForEach(LocalDraftSession.Review.allCases, id: \.self) { mode in Text(mode.title).tag(mode) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel(L10n.text("Review"))
            switch session.review {
            case .preview, .original:
                Text(verbatim: session.review == .original ? (session.reviewPlan?.materials.selection ?? "") : (session.draft ?? ""))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            case .edit:
                TextEditor(text: Binding(get: { session.draft ?? "" }, set: session.editDraft))
                    .font(.body).frame(height: editorHeight)
                    .accessibilityLabel(L10n.text("Draft Text"))
            case .changes:
                if let lines = SelectionDiff.lines(original: session.reviewPlan?.materials.selection ?? "",
                                                   result: session.draft ?? "") {
                    ForEach(lines) { line in
                        let sign = line.kind == .added ? "+ " : line.kind == .removed ? "− " : "  "
                        Text(verbatim: sign + line.text).textSelection(.enabled)
                            .foregroundStyle(line.kind == .removed ? Color.red : line.kind == .added ? Color.green : Color.primary)
                            .accessibilityLabel(Text(verbatim: line.text))
                            .accessibilityValue(L10n.text(line.kind == .removed ? "Removed" : line.kind == .added ? "Added" : "Unchanged"))
                    }
                } else {
                    Text(L10n.text("Draft too long for a line-by-line comparison (over 1,000 lines)."))
                        .font(.callout)
                    HStack {
                        Button(L10n.text("Original Selection")) { session.review = .original }
                        Button(L10n.text("Preview")) { session.review = .preview }
                    }
                }
            }
            if let plan = session.reviewPlan {
                DisclosureGroup(L10n.text("Sources Used"), isExpanded: $reviewDetails) {
                    materialDetails(plan.materials, target: plan.target)
                }
            }
            Text(L10n.text("Copied text can be shared by Universal Clipboard or clipboard tools."))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            HStack {
                if session.running {
                    ProgressView().controlSize(.small)
                    Text(L10n.text(session.longWait ? "Still waiting for the local model…" : "Generating locally…"))
                        .font(.caption).lineLimit(2)
                    Spacer(minLength: 0)
                    Button(L10n.text("Stop"), action: session.stop)
                } else if session.isReviewing {
                    Button(L10n.text("Adjust Materials")) { session.changeReview(false) }
                    Spacer(minLength: 0)
                    Button(L10n.text(session.review == .original ? "Copy Original" : "Copy Draft")) {
                        let original = session.review == .original
                        session.copy(original ? (session.reviewPlan?.materials.selection ?? "") : (session.draft ?? ""),
                                     message: L10n.text(original ? "Copied original." : "Copied draft."))
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    if session.draft != nil {
                        Button(L10n.text("Back to Draft")) { session.changeReview(true) }
                    }
                    Spacer(minLength: 0)
                    Button(L10n.text(session.draft == nil ? "Generate Locally" : "Generate Another Draft"),
                           action: session.requestDraft)
                        .buttonStyle(.borderedProminent)
                        .disabled(session.target == nil || !session.offlineConfirmed || session.selectionChanged ||
                                  session.editor != nil || session.memoryBusy)
                        .accessibilityIdentifier("localDraft.generate")
                }
            }
        }
    }

    private func confirm(_ confirmation: LocalDraftSession.Confirmation) -> some View {
        let question: String
        let action: String
        switch confirmation {
        case .replaceDraft:
            question = L10n.text("Replace your edited draft if generation succeeds?")
            action = L10n.text("Generate Locally")
        case .discardDraft:
            question = L10n.text("Discard your edited draft?")
            action = L10n.text("Discard Draft")
        case .delete(let record):
            question = L10n.format("Delete this snippet? %@", record.text)
            action = L10n.text("Delete")
        case .clear(let count, _):
            question = count == 0 ? L10n.text("Reset the empty library and cancel pending learning?") :
                L10n.format("Permanently remove all %lld snippets from Local Memory?", Int64(count))
            action = L10n.text("Clear All Snippets")
        }
        return VStack(alignment: .leading, spacing: 5) {
            Text(question).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(L10n.text("Cancel")) { session.confirmation = nil }
                Spacer()
                Button(action, role: confirmation == .replaceDraft ? nil : .destructive) {
                    session.acceptConfirmation(close: close)
                }
            }
        }
        .padding(8)
        .background(.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
    }
}

private struct LocalDraftInstructionField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = Field(string: text)
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.controlSize = .small
        field.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        field.delegate = context.coordinator
        field.identifier = .init("localDraft.instruction")
        field.setAccessibilityIdentifier("localDraft.instruction")
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        field.placeholderString = placeholder
        field.setAccessibilityLabel(placeholder)
        if field.currentEditor() == nil, field.stringValue != text { field.stringValue = text }
    }

    private final class Field: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            (window as? SelectionKeyPanel)?.localDraftInstruction = self
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: LocalDraftInstructionField
        init(_ parent: LocalDraftInstructionField) { self.parent = parent }
        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }
    }
}
