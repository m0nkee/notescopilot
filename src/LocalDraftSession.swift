import AppKit
import Combine
import Foundation

@MainActor
final class LocalDraftSession: ObservableObject {
    enum Review: String, CaseIterable {
        case preview, edit, original, changes

        var title: String {
            switch self {
            case .preview: return L10n.text("Preview")
            case .edit: return L10n.text("Edit")
            case .original: return L10n.text("Original Selection")
            case .changes: return L10n.text("Changes")
            }
        }
    }

    enum Confirmation: Equatable {
        case replaceDraft, discardDraft, delete(LocalMemoryRecord), clear(count: Int, revision: UUID?)
    }

    struct Editor {
        let record: LocalMemoryRecord?
        let expected: UUID?
        var text: String
        var scope: LocalMemoryScope
        var project: String
        var validThrough: Date?
        var rebased = false
    }

    static let featureKey = "nc.localDraft.enabled"
    static let openModelSettings = Notification.Name("nc.openLocalDraftModelSettings")
    static let featureDisabled = Notification.Name("nc.localDraft.featureDisabled")
    private static let memoryChanged = LocalMemoryAutomation.memoryChanged

    let isManager: Bool
    let isCopilotPicker: Bool
    private let store: LocalMemoryStore
    private let skillsSource: () -> [LocalDraftSkill]
    private let targetsSource: () -> [LocalDraftTarget]
    private let generate: (LocalDraftPlan) async throws -> String
    private var subscriptions: Set<AnyCancellable> = []
    private var request: Task<Void, Never>?
    private let learningOwner = UUID()
    private var pendingID: UUID?
    private var lifetime = UUID()
    private var memoryLoadID = UUID()
    private var snooze = false
    private var matchingLibrary: LocalMemoryMatching.Library?
    private var recallIntent: String?
    @Published private var contextSuggestions: [LocalMemoryMatching.Suggestion] = []
    @Published private var intentSuggestions: [LocalMemoryMatching.Suggestion]?
    @Published private(set) var original: String?
    @Published private(set) var selectionChanged = false
    @Published private(set) var snapshot: LocalMemorySnapshot?
    @Published private(set) var memoryError: String?
    @Published private(set) var memoryBusy = false
    @Published private(set) var checked: Set<UUID> = []
    @Published private(set) var skills: [LocalDraftSkill] = []
    @Published private(set) var targets: [LocalDraftTarget] = []
    @Published private(set) var skill: LocalDraftSkill?
    @Published private(set) var target: LocalDraftTarget?
    @Published private(set) var offlineConfirmed = false
    @Published private(set) var instruction = ""
    @Published private(set) var frozenPlan: LocalDraftPlan?
    @Published private(set) var reviewPlan: LocalDraftPlan?
    @Published private(set) var draft: String?
    @Published private(set) var dirty = false
    @Published private(set) var running = false
    @Published private(set) var longWait = false
    @Published private(set) var isReviewing = false
    @Published private(set) var hiddenForPrivacy = false
    @Published private(set) var status: String?
    @Published private(set) var memoryUsage: String?
    @Published var skipAutomaticMemory = false
    @Published var query = ""
    @Published var review: Review = .preview
    @Published private(set) var editor: Editor?
    @Published private(set) var duplicate: LocalMemoryMatching.Duplicate?
    @Published var confirmation: Confirmation?

    init(original: String? = nil, store: LocalMemoryStore = .shared,
         copilotIntent: String? = nil,
         browseMemory: Bool = true,
         skills: (() -> [LocalDraftSkill])? = nil, targets: (() -> [LocalDraftTarget])? = nil,
         generate: @escaping (LocalDraftPlan) async throws -> String = LocalDraftClient.generate,
         privacyLock: (() -> Void)? = nil) {
        self.original = original
        isManager = original == nil
        isCopilotPicker = copilotIntent != nil
        self.store = store
        skillsSource = skills ?? Self.availableSkills
        targetsSource = targets ?? Self.availableTargets
        self.generate = generate
        if let copilotIntent {
            instruction = copilotIntent
            recallIntent = copilotIntent
        }
        let center = NotificationCenter.default
        center.publisher(for: Self.memoryChanged)
            .sink { [weak self] event in
                guard browseMemory, let self, (event.object as? LocalDraftSession) !== self,
                      let affected = event.userInfo?["ids"] as? Set<UUID> else { return }
                self.invalidateRecords(affected)
                self.reloadMemory()
            }.store(in: &subscriptions)
        if !isManager && !isCopilotPicker {
            center.publisher(for: ProfileStore.changedNotification)
                .merge(with: center.publisher(for: UserDefaults.didChangeNotification))
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.refreshOptions() }.store(in: &subscriptions)
        }
        let system = NSWorkspace.shared.notificationCenter
        let screen = DistributedNotificationCenter.default()
        system.publisher(for: NSWorkspace.willSleepNotification)
            .merge(with: system.publisher(for: NSWorkspace.sessionDidResignActiveNotification),
                   screen.publisher(for: .init("com.apple.screenIsLocked")))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                if let privacyLock { privacyLock() } else { self?.suspend() }
            }.store(in: &subscriptions)
        system.publisher(for: NSWorkspace.sessionDidBecomeActiveNotification)
            .merge(with: system.publisher(for: NSWorkspace.didWakeNotification),
                   screen.publisher(for: .init("com.apple.screenIsUnlocked")))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.snooze = false }.store(in: &subscriptions)
        if !isCopilotPicker { refreshOptions() }
        if browseMemory { reloadMemory() } else { snapshot = .empty }
    }

    var pickedRecords: [LocalMemoryRecord] { snapshot?.items.filter { checked.contains($0.id) } ?? [] }
    var memoryExcluded: Bool { !isCopilotPicker && LocalMemoryAutomation.blocksMemorySelection(instruction) }
    var requestedRecords: [LocalMemoryRecord] { memoryExcluded ? [] : pickedRecords }

    var visibleRecords: [LocalMemoryRecord] {
        pickedRecords + (matchingLibrary?.search(query).filter { !checked.contains($0.id) } ?? [])
    }

    var suggestions: [LocalMemoryMatching.Suggestion] { intentSuggestions ?? contextSuggestions }
    var didRecallIntent: Bool { recallIntent != nil }
    private var recallSkill: String? { skill.map { "\($0.label) \($0.instruction)" } }

    func suggestForIntent() {
        guard !isManager, !hiddenForPrivacy, !selectionChanged, let original, let matchingLibrary,
              !instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        recallIntent = instruction
        intentSuggestions = matchingLibrary.suggest(selection: original, intent: instruction, skill: recallSkill)
    }

    private func refreshSuggestions() {
        guard !isManager, !hiddenForPrivacy, !selectionChanged, let original, let matchingLibrary else {
            contextSuggestions = []
            intentSuggestions = nil
            return
        }
        contextSuggestions = matchingLibrary.suggest(selection: original, intent: nil, skill: recallSkill)
        if let recallIntent {
            intentSuggestions = matchingLibrary.suggest(selection: original, intent: recallIntent, skill: recallSkill)
        }
    }

    var materials: LocalDraftPlan.Materials {
        frozenPlan?.materials ?? LocalDraftPlan.Materials(
            skill: skill?.instruction, selection: original ?? "",
            instruction: instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? nil : instruction.trimmingCharacters(in: .whitespacesAndNewlines),
            memory: requestedRecords.isEmpty ? nil : requestedRecords.map(\.text))
    }

    func reloadMemory() {
        guard !hiddenForPrivacy else { return }
        let id = UUID()
        memoryLoadID = id
        Task { [weak self, store] in
            do {
                let latest = try await store.snapshot()
                guard let self, self.memoryLoadID == id else { return }
                self.install(latest)
            } catch {
                guard let self, self.memoryLoadID == id else { return }
                self.invalidateRecords(self.checked)
                self.snapshot = nil
                self.matchingLibrary = nil
                self.duplicate = nil
                self.refreshSuggestions()
                self.memoryError = error.localizedDescription
            }
        }
    }

    func refreshContext() {
        refreshOptions()
        reloadMemory()
    }

    private func install(_ latest: LocalMemorySnapshot) {
        let changed = snapshot != latest
        let latestByID = Dictionary(uniqueKeysWithValues: latest.items.map { ($0.id, $0.revision) })
        let previous = snapshot?.items ?? []
        invalidateRecords(Set(previous.filter { latestByID[$0.id] != $0.revision }.map(\.id)))
        snapshot = latest
        memoryError = nil
        if changed {
            matchingLibrary = LocalMemoryMatching.Library(latest.items)
            refreshSuggestions()
        }
    }

    private func invalidateRecords(_ ids: Set<UUID>) {
        let pickedChanged = !checked.isDisjoint(with: ids)
        let reviewChanged = reviewPlan?.records.contains { ids.contains($0.id) } ?? false
        let requestChanged = frozenPlan?.records.contains { ids.contains($0.id) } ?? false
        if pickedChanged { checked.subtract(ids) }
        if pickedChanged || reviewChanged || requestChanged { invalidate() }
    }

    func beginEdit(_ record: LocalMemoryRecord? = nil, startingWith text: String? = nil) {
        guard !memoryBusy, let snapshot else { return }
        editor = Editor(record: record, expected: snapshot.revision, text: text ?? record?.text ?? original ?? "",
                        scope: record?.scope ?? .privateOnly, project: record?.context?.project ?? "",
                        validThrough: record?.context?.validThrough)
        duplicate = nil
        confirmation = nil
    }

    func updateEditorText(_ text: String) {
        guard !memoryBusy, editor?.text != text else { return }
        editor?.text = text
        duplicate = nil
    }

    func updateEditorScope(_ scope: LocalMemoryScope) {
        guard !memoryBusy else { return }
        editor?.scope = scope
        duplicate = nil
    }

    func updateEditorContext(project: String? = nil, through date: Date? = nil) {
        guard !memoryBusy else { return }
        if let project { editor?.project = project } else { editor?.validThrough = date }
        duplicate = nil
    }

    func cancelEditor() {
        guard !memoryBusy else { return }
        editor = nil
        duplicate = nil
        if snapshot != nil { memoryError = nil }
    }

    func cancelComparison() {
        guard !memoryBusy else { return }
        duplicate = nil
    }

    var editorIsCurrent: Bool {
        guard let editor, let snapshot else { return false }
        return editor.expected == snapshot.revision
    }

    func saveEditor() {
        guard !memoryBusy, !hiddenForPrivacy, let editor, let snapshot else { return }
        guard editorIsCurrent else {
            memoryError = LocalMemoryError.conflict.localizedDescription
            return
        }
        do {
            let proposal = try LocalMemoryRecord.normalized(editor.text)
            let context = try Self.context(for: editor)
            if let record = editor.record, record.text == proposal, record.scope == editor.scope, record.context == context {
                cancelEditor()
                return
            }
            let comparable = snapshot.items.filter { $0.scope == editor.scope && $0.context == context }
            if proposal != editor.record?.text,
               let duplicate = LocalMemoryMatching.duplicate(of: proposal, in: comparable, excluding: editor.record?.id) {
                self.duplicate = duplicate
                memoryError = nil
                return
            }
            try persistEditor(editor)
        } catch {
            memoryError = error.localizedDescription
        }
    }

    private static func context(for editor: Editor) throws -> LocalMemoryContext? {
        guard editor.scope == .situational else { return nil }
        let project = editor.project.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !project.isEmpty || editor.validThrough != nil else { return nil }
        guard let context = LocalMemoryContext(project: project, validThrough: editor.validThrough) else {
            throw LocalMemoryError.invalidContext
        }
        return context
    }

    private func persistEditor(_ editor: Editor) throws {
        let context = try Self.context(for: editor)
        let change = editor.record.map { LocalMemoryChange.edit($0.id, editor.text, scope: editor.scope, context: context) }
            ?? .add(editor.text, scope: editor.scope, context: context)
        commit(change, expected: editor.expected, affected: Set([editor.record?.id].compactMap { $0 }))
    }

    func keepBothSnippets() {
        guard let duplicate, !duplicate.exact, let editor, editorIsCurrent else { return }
        do { try persistEditor(editor) } catch { memoryError = error.localizedDescription }
    }

    func updateExistingSnippet() {
        guard let duplicate, !duplicate.exact, let editor, editorIsCurrent else { return }
        commit(.edit(duplicate.record.id, duplicate.proposal), expected: editor.expected, affected: [duplicate.record.id])
    }

    func useExistingSnippet(to clipboard: NSPasteboard = .general) {
        guard !hiddenForPrivacy, !memoryBusy, let duplicate, let editor, editorIsCurrent,
              isManager || (!selectionChanged && (checked.count < 2 || checked.contains(duplicate.record.id))) else { return }
        memoryBusy = true
        let lifetime = lifetime
        let loadID = memoryLoadID
        Task { [weak self, store] in
            do {
                let latest = try await store.snapshot()
                guard let self, self.lifetime == lifetime else { return }
                self.memoryBusy = false
                guard self.memoryLoadID == loadID, latest.revision == editor.expected,
                      latest.items.contains(duplicate.record), self.editorIsCurrent else {
                    if self.memoryLoadID == loadID { self.install(latest) }
                    self.memoryError = LocalMemoryError.conflict.localizedDescription
                    return
                }
                if self.isManager {
                    self.copy(duplicate.record.text, message: L10n.text("Copied snippet."), to: clipboard)
                } else if !self.selectionChanged && !self.checked.contains(duplicate.record.id) {
                    self.toggle(duplicate.record.id)
                }
                self.duplicate = nil
            } catch {
                guard let self, self.lifetime == lifetime else { return }
                self.memoryBusy = false
                self.memoryError = error.localizedDescription
            }
        }
    }

    func retryEditorOnLatest() {
        guard !memoryBusy, let editor, let snapshot else { return }
        let latest = snapshot.items.first { $0.id == editor.record?.id }
        guard editor.record == nil || latest != nil else {
            memoryError = L10n.text("This snippet was deleted. Copy your changes or start a new snippet.")
            return
        }
        self.editor = Editor(record: latest, expected: snapshot.revision, text: editor.text, scope: editor.scope,
                             project: editor.project, validThrough: editor.validThrough, rebased: true)
        duplicate = nil
        memoryError = nil
    }

    private func commit(_ change: LocalMemoryChange, expected: UUID?, affected: Set<UUID>) {
        guard !memoryBusy, !hiddenForPrivacy else { return }
        LocalMemoryAutomation.shared.cancelLearning()
        memoryBusy = true
        memoryLoadID = UUID()
        let lifetime = lifetime
        Task { [weak self, store] in
            do {
                let latest = try await store.commit(change, expected: expected)
                LocalMemoryAutomation.shared.fenceEarlierDrafts()
                if case .clear = change {
                    LocalMemoryAutomation.shared.cancelLearning()
                } else {
                    LocalMemoryAutomation.shared.scheduleTidying(store: store)
                }
                NotificationCenter.default.post(name: Self.memoryChanged, object: self, userInfo: ["ids": affected])
                guard let self, self.lifetime == lifetime else { return }
                self.memoryBusy = false
                self.install(latest)
                self.cancelEditor()
            } catch {
                guard let self, self.lifetime == lifetime else { return }
                self.memoryBusy = false
                if error as? LocalMemoryError == .conflict, let latest = try? await store.snapshot() {
                    guard self.lifetime == lifetime else { return }
                    self.install(latest)
                }
                self.memoryError = error.localizedDescription
            }
        }
    }

    func toggle(_ id: UUID) {
        if checked.contains(id) {
            checked.remove(id)
        } else {
            guard !memoryExcluded, checked.count < 2, snapshot?.items.contains(where: { $0.id == id }) == true else { return }
            checked.insert(id)
        }
        materialsChanged()
    }

    func clearChecks() {
        checked.removeAll()
        materialsChanged()
    }

    func chooseSkill(_ id: LocalDraftSkill.ID?) {
        guard skill?.id != id else { return }
        skill = skills.first { $0.id == id }
        refreshSuggestions()
        materialsChanged()
    }

    func chooseTarget(_ id: UUID?) {
        target = targets.first { $0.id == id }
        offlineConfirmed = false
        materialsChanged()
    }

    func confirmOffline(_ confirmed: Bool) {
        offlineConfirmed = confirmed
        materialsChanged()
    }

    func updateInstruction(_ text: String) {
        instruction = text
        if let appliedIntent = recallIntent, appliedIntent != text {
            recallIntent = nil
            intentSuggestions = nil
        }
        materialsChanged()
    }

    private func refreshOptions() {
        guard !isManager, !isCopilotPicker, !hiddenForPrivacy else { return }
        let newSkills = skillsSource()
        let newTargets = targetsSource()
        if newSkills != skills { skills = newSkills }
        if newTargets != targets { targets = newTargets }
        _ = validateOptions(currentSkills: newSkills, currentTargets: newTargets)
    }

    private func validateOptions(currentSkills: [LocalDraftSkill], currentTargets: [LocalDraftTarget]) -> Bool {
        // The built-in instruction is stable across a display language switch.
        let skillChanged = skill.map { selected in
            !currentSkills.contains {
                $0.id == selected.id && $0.instruction == selected.instruction &&
                    ($0.id == .replyV1 || $0.label == selected.label)
            }
        } ?? false
        let targetChanged = target.map { !currentTargets.contains($0) } ?? false
        if skillChanged {
            skill = nil
            refreshSuggestions()
        }
        if targetChanged { target = nil; offlineConfirmed = false }
        if skillChanged || targetChanged { invalidate(); return false }
        return true
    }

    private func materialsChanged() {
        if running || draft != nil { invalidate() } else { status = nil }
    }

    private func invalidate() {
        stop()
        if confirmation == .replaceDraft { confirmation = nil }
        status = LocalDraftError.staleMaterials.localizedDescription
    }

    func invalidateSelection() {
        selectionChanged = true
        recallIntent = nil
        refreshSuggestions()
        checked.removeAll()
        stop()
        if confirmation == .replaceDraft { confirmation = nil }
        status = L10n.text("The original selection changed. Reopen Skills & Memory for the new selection.")
    }

    func requestDraft() {
        guard !running, !selectionChanged, !memoryBusy, editor == nil, confirmation == nil, !hiddenForPrivacy else { return }
        if dirty { confirmation = .replaceDraft } else { beginRequest() }
    }

    private func beginRequest() {
        guard !running, !selectionChanged, let original else { return }
        guard validateOptions(currentSkills: skillsSource(), currentTargets: targetsSource()) else { return }
        do {
            guard let target, offlineConfirmed else { throw LocalDraftError.invalidTarget }
            let plan = try LocalDraftPlan(selection: original, skill: skill, instruction: instruction,
                                          records: requestedRecords, target: target)
            start(plan)
        } catch {
            status = error.localizedDescription
        }
    }

    private func start(_ plan: LocalDraftPlan) {
        let id = UUID()
        pendingID = id
        frozenPlan = plan
        checked.removeAll()
        isReviewing = false
        running = true
        longWait = false
        status = nil
        memoryUsage = nil
        let allowAutomatic = !skipAutomaticMemory
        let owner = learningOwner
        skipAutomaticMemory = false
        request = Task { [weak self, store, generate] in
            let waiting = Task { [weak self] in
                try await Task.sleep(for: .seconds(10))
                if self?.pendingID == id { self?.longWait = true }
            }
            defer { waiting.cancel() }
            do {
                let automation = LocalMemoryAutomation.shared
                let ticket = await automation.beginLearning(allowAutomatic ? plan.materials.instruction : nil, owner: owner, store: store)
                let matches = allowAutomatic && plan.records.isEmpty ? await automation.automatic(
                    intent: plan.materials.instruction ?? plan.materials.skill ?? "", source: plan.materials.selection,
                    configuration: nil, offlineDraft: true, store: store, configuredWritingTask: plan.materials.skill != nil) : []
                let actual = matches.isEmpty ? plan : try LocalDraftPlan(selection: plan.materials.selection,
                    skill: self?.skill, instruction: plan.materials.instruction ?? "", records: matches.map(\.record),
                    target: plan.target, automaticSnippets: matches.map(\.text))
                guard try await Self.recordsAreCurrent(actual, in: store) else { throw LocalDraftError.staleMaterials }
                guard let self, self.pendingID == id, !Task.isCancelled,
                      self.validateOptions(currentSkills: self.skillsSource(), currentTargets: self.targetsSource()) else { return }
                if !matches.isEmpty && !automation.referenceEnabled { throw LocalDraftError.staleMaterials }
                self.frozenPlan = actual
                self.memoryUsage = automation.recordUsage(matches, manual: plan.records.count)
                let generated = try await generate(actual)
                guard self.pendingID == id, !Task.isCancelled else { return }
                guard try await Self.recordsAreCurrent(actual, in: store) else { throw LocalDraftError.staleMaterials }
                guard self.pendingID == id, !Task.isCancelled,
                      self.validateOptions(currentSkills: self.skillsSource(), currentTargets: self.targetsSource()) else { return }
                self.stop()
                automation.learnAfterSuccess(ticket)
                self.reviewPlan = actual
                self.draft = generated
                self.dirty = false
                self.isReviewing = true
                self.review = .preview
            } catch {
                guard let self, self.pendingID == id else { return }
                self.stop()
                self.status = error.localizedDescription
                self.reloadMemory()
            }
        }
    }

    private static func recordsAreCurrent(_ plan: LocalDraftPlan, in store: LocalMemoryStore) async throws -> Bool {
        guard !plan.records.isEmpty else { return true }
        let snapshot = try await store.snapshot()
        return plan.records.allSatisfy(snapshot.items.contains)
    }

    func stop() {
        LocalMemoryAutomation.shared.cancelLearning(owner: learningOwner)
        pendingID = nil
        running = false
        longWait = false
        frozenPlan = nil
        request?.cancel()
        request = nil
    }

    func editDraft(_ text: String) {
        guard draft != text else { return }
        draft = text
        dirty = true
    }

    func changeReview(_ reviewing: Bool) {
        isReviewing = reviewing
        confirmation = nil
    }

    func closeRequested(close: () -> Void) {
        if dirty { confirmation = .discardDraft }
        else { dispose(); close() }
    }

    func requestClearMemory() {
        guard let snapshot else { return }
        confirmation = .clear(count: snapshot.items.count, revision: snapshot.revision)
    }

    func acceptConfirmation(close: () -> Void) {
        let action = confirmation
        confirmation = nil
        switch action {
        case .replaceDraft: beginRequest()
        case .discardDraft: dispose(); close()
        case .delete(let record):
            guard let snapshot, snapshot.items.contains(record) else { invalidate(); return }
            commit(.delete(record.id), expected: snapshot.revision, affected: [record.id])
        case .clear(_, let revision):
            guard let snapshot, snapshot.revision == revision else {
                memoryError = LocalMemoryError.conflict.localizedDescription
                return
            }
            commit(.clear, expected: revision, affected: Set(snapshot.items.map(\.id)))
        case nil: break
        }
    }

    func copy(_ text: String, message: String, to clipboard: NSPasteboard = .general) {
        guard !hiddenForPrivacy else { return }
        clipboard.clearContents()
        if clipboard.setString(text, forType: .string) { status = message }
    }

    func dispose() {
        lifetime = UUID()
        memoryLoadID = UUID()
        stop()
        original = nil
        snapshot = nil
        matchingLibrary = nil
        checked.removeAll()
        skill = nil
        target = nil
        offlineConfirmed = false
        instruction = ""
        draft = nil
        reviewPlan = nil
        dirty = false
        isReviewing = false
        query = ""
        editor = nil
        duplicate = nil
        recallIntent = nil
        refreshSuggestions()
        confirmation = nil
        memoryBusy = false
        status = nil
        memoryError = nil
        memoryUsage = nil
    }

    private func suspend() {
        hiddenForPrivacy = true
        snooze = true
        dispose()
    }

    func unlockMemory() {
        guard !snooze else { return }
        hiddenForPrivacy = false
        reloadMemory()
    }

    private static func availableSkills() -> [LocalDraftSkill] {
        let commands = CustomAICommandStore.commands
        return [.reply] + commands.compactMap { command in
            guard command.enabled, commands.filter({ $0.id == command.id }).count == 1,
                  CustomAICommand.hasValidName(command.name, existing: commands, excludingID: command.id) else { return nil }
            return LocalDraftSkill(id: .custom(command.id), label: command.name, instruction: command.prompt)
        }
    }

    private static func availableTargets() -> [LocalDraftTarget] {
        Config.profiles.compactMap { profile in
            LocalDraftTarget(id: profile.id, baseURL: profile.baseURL, model: profile.model, hasKey: !profile.apiKey.isEmpty)
        }
    }
}
