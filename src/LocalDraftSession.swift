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
        case replaceDraft, discardDraft, delete(LocalMemoryRecord), clear(count: Int, revision: UUID)
    }

    struct Editor {
        let record: LocalMemoryRecord?
        let expected: UUID?
        var text: String
    }

    static let featureKey = "nc.localDraft.enabled"
    static let openModelSettings = Notification.Name("nc.openLocalDraftModelSettings")
    static let featureDisabled = Notification.Name("nc.localDraft.featureDisabled")
    private static let memoryChanged = Notification.Name("nc.localMemoryCommitted")

    let isManager: Bool
    private let store: LocalMemoryStore
    private let skillsSource: () -> [LocalDraftSkill]
    private let targetsSource: () -> [LocalDraftTarget]
    private let generate: (LocalDraftPlan) async throws -> String
    private var subscriptions: Set<AnyCancellable> = []
    private var request: Task<Void, Never>?
    private var pendingID: UUID?
    private var lifetime = UUID()
    private var memoryLoadID = UUID()
    private var snooze = false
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
    @Published var query = ""
    @Published var review: Review = .preview
    @Published var editor: Editor?
    @Published var confirmation: Confirmation?

    init(original: String? = nil, store: LocalMemoryStore = .shared,
         skills: (() -> [LocalDraftSkill])? = nil, targets: (() -> [LocalDraftTarget])? = nil,
         generate: @escaping (LocalDraftPlan) async throws -> String = LocalDraftClient.generate,
         privacyLock: (() -> Void)? = nil) {
        self.original = original
        isManager = original == nil
        self.store = store
        skillsSource = skills ?? Self.availableSkills
        targetsSource = targets ?? Self.availableTargets
        self.generate = generate
        let center = NotificationCenter.default
        center.publisher(for: Self.memoryChanged)
            .sink { [weak self] event in
                guard let self, (event.object as? LocalDraftSession) !== self,
                      let affected = event.userInfo?["ids"] as? Set<UUID> else { return }
                self.invalidateRecords(affected)
                self.reloadMemory()
            }.store(in: &subscriptions)
        if !isManager {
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
        refreshOptions()
        reloadMemory()
    }

    var pickedRecords: [LocalMemoryRecord] { snapshot?.items.filter { checked.contains($0.id) } ?? [] }

    var visibleRecords: [LocalMemoryRecord] {
        pickedRecords + (snapshot?.items.filter { !checked.contains($0.id) && $0.matches(query) } ?? [])
    }

    var materials: LocalDraftPlan.Materials {
        frozenPlan?.materials ?? LocalDraftPlan.Materials(
            skill: skill?.instruction, selection: original ?? "",
            instruction: instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? nil : instruction.trimmingCharacters(in: .whitespacesAndNewlines),
            memory: pickedRecords.isEmpty ? nil : pickedRecords.map(\.text))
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
                self.memoryError = error.localizedDescription
            }
        }
    }

    func refreshContext() {
        refreshOptions()
        reloadMemory()
    }

    private func install(_ latest: LocalMemorySnapshot) {
        let latestByID = Dictionary(uniqueKeysWithValues: latest.items.map { ($0.id, $0.revision) })
        let previous = snapshot?.items ?? []
        invalidateRecords(Set(previous.filter { latestByID[$0.id] != $0.revision }.map(\.id)))
        snapshot = latest
        memoryError = nil
    }

    private func invalidateRecords(_ ids: Set<UUID>) {
        let pickedChanged = !checked.isDisjoint(with: ids)
        let reviewChanged = reviewPlan?.records.contains { ids.contains($0.id) } ?? false
        if pickedChanged { checked.subtract(ids) }
        if pickedChanged || reviewChanged { invalidate() }
    }

    func beginEdit(_ record: LocalMemoryRecord? = nil) {
        guard !memoryBusy, let snapshot else { return }
        editor = Editor(record: record, expected: snapshot.revision, text: record?.text ?? original ?? "")
        confirmation = nil
    }

    func saveEditor() {
        guard let editor else { return }
        let change = editor.record.map { LocalMemoryChange.edit($0.id, editor.text) } ?? .add(editor.text)
        commit(change, expected: editor.expected, affected: Set([editor.record?.id].compactMap { $0 }))
    }

    func retryEditorOnLatest() {
        guard let editor, let snapshot else { return }
        let latest = snapshot.items.first { $0.id == editor.record?.id }
        guard editor.record == nil || latest != nil else {
            memoryError = L10n.text("This snippet was deleted. Copy your changes or start a new snippet.")
            return
        }
        self.editor = Editor(record: latest, expected: snapshot.revision, text: editor.text)
        memoryError = nil
    }

    private func commit(_ change: LocalMemoryChange, expected: UUID?, affected: Set<UUID>) {
        guard !memoryBusy, !hiddenForPrivacy else { return }
        memoryBusy = true
        memoryLoadID = UUID()
        let lifetime = lifetime
        Task { [weak self, store] in
            do {
                let latest = try await store.commit(change, expected: expected)
                NotificationCenter.default.post(name: Self.memoryChanged, object: self, userInfo: ["ids": affected])
                guard let self, self.lifetime == lifetime else { return }
                self.memoryBusy = false
                self.install(latest)
                self.editor = nil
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
            guard checked.count < 2, snapshot?.items.contains(where: { $0.id == id }) == true else { return }
            checked.insert(id)
        }
        materialsChanged()
    }

    func clearChecks() {
        checked.removeAll()
        materialsChanged()
    }

    func chooseSkill(_ id: LocalDraftSkill.ID?) {
        skill = skills.first { $0.id == id }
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
        materialsChanged()
    }

    private func refreshOptions() {
        guard !isManager, !hiddenForPrivacy else { return }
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
        if skillChanged { skill = nil }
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
                                          records: pickedRecords, target: target)
            start(plan)
        } catch {
            status = error.localizedDescription
        }
    }

    private func start(_ plan: LocalDraftPlan) {
        let id = UUID()
        pendingID = id
        frozenPlan = plan
        isReviewing = false
        running = true
        longWait = false
        status = nil
        request = Task { [weak self, store, generate] in
            let waiting = Task { [weak self] in
                try await Task.sleep(for: .seconds(10))
                if self?.pendingID == id { self?.longWait = true }
            }
            defer { waiting.cancel() }
            do {
                guard try await Self.recordsAreCurrent(plan, in: store) else { throw LocalDraftError.staleMaterials }
                guard let self, self.pendingID == id, !Task.isCancelled,
                      self.validateOptions(currentSkills: self.skillsSource(), currentTargets: self.targetsSource()) else { return }
                let generated = try await generate(plan)
                guard self.pendingID == id, !Task.isCancelled else { return }
                guard try await Self.recordsAreCurrent(plan, in: store) else { throw LocalDraftError.staleMaterials }
                guard self.pendingID == id, !Task.isCancelled,
                      self.validateOptions(currentSkills: self.skillsSource(), currentTargets: self.targetsSource()) else { return }
                self.stop()
                self.reviewPlan = plan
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
        return snapshot.items.filter { item in plan.records.contains(where: { $0.id == item.id }) } == plan.records
    }

    func stop() {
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
        guard let snapshot, let revision = snapshot.revision, !snapshot.items.isEmpty else { return }
        confirmation = .clear(count: snapshot.items.count, revision: revision)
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
        confirmation = nil
        memoryBusy = false
        status = nil
        memoryError = nil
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
