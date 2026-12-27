import AppKit
import Carbon
import Accessibility
import SwiftUI

// MARK: 快捷动作定义

struct SelectionQuickAction: Equatable {
    enum Group: CaseIterable {
        case edit, read

        var title: String {
            switch self {
            case .edit: return L10n.text("Edit")
            case .read: return L10n.text("Read")
            }
        }
    }

    let name: String
    let titleKey: String
    let group: Group
    let shortcut: String?
    let instruction: WritingInstruction

    var displayName: String { L10n.text(titleKey) }
}

/// 快捷加工清单：指令要求「只输出加工后的文本」，保证替换动作可直接落笔
let selectionQuickActions: [SelectionQuickAction] = [
    .init(name: "校对", titleKey: "Proofread", group: .edit, shortcut: "p", instruction: "请只修正错别字、语法和标点，保留原意、段落与语气。输出完整校对稿，无需改动时返回原文。"),
    .init(name: "润色", titleKey: "Polish", group: .edit, shortcut: "r", instruction: "请润色以下文字，使其更通顺、专业，保持原意与格式。只输出润色后的文本，不要解释。"),
    .init(name: "精简", titleKey: "Shorten", group: .edit, shortcut: "c", instruction: "请把以下内容压缩得更简洁，保留核心信息。只输出精简后的文本。"),
    .init(name: "总结", titleKey: "Summarize", group: .read, shortcut: "s", instruction: "请用简洁的要点总结以下内容的核心信息。只输出总结内容。"),
    .init(name: "翻译", titleKey: "Translate", group: .read, shortcut: "t", instruction: .translate),
    .init(name: "解释", titleKey: "Explain", group: .read, shortcut: "e", instruction: "请简要解释以下内容的关键概念与逻辑。"),
]

enum SelectionReviewKey: String {
    case copy = "c", back = "b", generate = "g", append = "a", replace = "r", insert = "i", followUp = "f"
}

enum WritingSelection {
    case notes(NotesBridge.SelectionSnapshot)
    case input(InputFieldSelection)
    case readOnlyNotes(String)
    case service(String)
    case chrome(String)
    case instruction

    var text: String {
        switch self {
        case .notes(let snapshot): return snapshot.text
        case .input(let snapshot): return snapshot.text
        case .service(let text), .readOnlyNotes(let text), .chrome(let text): return text
        case .instruction: return ""
        }
    }

    var notesSnapshot: NotesBridge.SelectionSnapshot? {
        if case .notes(let snapshot) = self { return snapshot }
        return nil
    }
}

// MARK: Notes 原生格式菜单

struct NotesFormatItem: Equatable {
    let menuTitle: String   // Notes「格式」菜单的准确标题（AXPress 用）
    let label: String       // 按钮短标签
}

enum NotesFormatButton {
    /// 从 Notes 菜单枚举结果构造按钮清单：仅保留实际存在的项，按 canonical 顺序
    nonisolated static func items(presenting titles: [String]) -> [NotesFormatItem] {
        let set = Set(titles)
        return NotesBridge.formatMenuItems
            .filter { NotesBridge.formatMenuTitles(for: $0.menu).contains { set.contains($0) } }
            .map { NotesFormatItem(menuTitle: $0.menu, label: $0.label) }
    }
}

// MARK: 状态机（纯逻辑，可单测）

enum SelAIState: Equatable {
    case idle
    case watching(sig: String, stable: Int)
    case shown(sig: String)

    enum StepAction: Equatable { case none, hide, show }

    /// 轮询步进 reducer：
    /// - currentSig == nil（非 Notes / 无选中 / 选区塌陷）→ 隐藏并回 idle
    /// - idle → 开始观察新选区
    /// - watching 同选区 → 稳定计数 +1，达阈值（2）→ show
    /// - watching 换选区 → 重开计数
    /// - shown 选区变化 → 隐藏 + 重新观察（用户换选了别处，重新去抖弹出）
    static func step(_ s: SelAIState, currentSig: String?) -> (state: SelAIState, action: StepAction) {
        guard let sig = currentSig else {
            return s == .idle ? (.idle, .none) : (.idle, .hide)
        }
        switch s {
        case .idle:
            return (.watching(sig: sig, stable: 1), .none)
        case .watching(let old, let n):
            if old == sig {
                let n2 = n + 1
                return n2 >= 2 ? (.shown(sig: sig), .show) : (.watching(sig: sig, stable: n2), .none)
            }
            return (.watching(sig: sig, stable: 1), .none)
        case .shown(let shown):
            if shown == sig { return (s, .none) }
            return (.watching(sig: sig, stable: 1), .hide)
        }
    }
}

/// A stable signature still needs a matching control and range to place a launcher.
struct SelectionPollingState {
    private(set) var state: SelAIState = .idle
    private var failedSignature: String?
    private var nextSnapshotAttempt: Date?

    init(shownSignature: String? = nil) {
        if let shownSignature { state = .shown(sig: shownSignature) }
    }

    mutating func poll(currentSig: String?, now: Date, prepareShow: () -> Bool) -> SelAIState.StepAction {
        if currentSig != failedSignature {
            failedSignature = nil
            nextSnapshotAttempt = nil
        }
        if let deadline = nextSnapshotAttempt, now < deadline { return .none }
        let (next, action) = SelAIState.step(state, currentSig: currentSig)
        if action == .show, !prepareShow() {
            if let currentSig {
                state = .watching(sig: currentSig, stable: 1)
                failedSignature = currentSig
                // Back off on transient AX failures while tracking the same range.
                nextSnapshotAttempt = now.addingTimeInterval(1)
            }
            return .none
        }
        state = next
        if action == .show {
            failedSignature = nil
            nextSnapshotAttempt = nil
        }
        return action
    }
}

// MARK: - 轮询 watcher

@MainActor
final class SelectionWatcher {
    static let shared = SelectionWatcher()
    private var timer: Timer?
    private var polling = SelectionPollingState()
    private let panel: SelectionAIPanel
    private let defaults: UserDefaults
    private let frontmost: () -> NSRunningApplication?
    private let browserAccess = BrowserSelectionAccess()

    init(panel: SelectionAIPanel? = nil, defaults: UserDefaults = .standard,
         frontmost: @escaping () -> NSRunningApplication? = { NSWorkspace.shared.frontmostApplication }) {
        self.panel = panel ?? .shared
        self.defaults = defaults
        self.frontmost = frontmost
    }

    var isRunning: Bool { timer != nil }

    func startIfNeeded() {
        guard timer == nil, SelectionScope.isEnabled(in: defaults) else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        NCLog.log("选区写作工具已启动")
    }

    func stop() {
        timer?.invalidate(); timer = nil
        browserAccess.update(for: nil)
        polling = SelectionPollingState()
        if !panel.isServiceSession { panel.hide() }
    }

    func scopeDidChange() {
        polling = SelectionPollingState()
        if !SelectionScope.allowsGlobalSelection(in: defaults) { browserAccess.update(for: nil) }
        if !panel.isSourceAllowed { panel.hide() }
    }

    private func poll() {
        guard SelectionScope.isEnabled(in: defaults) else { return }
        if !panel.isSourceAllowed { scopeDidChange() }
        if panel.writing || (panel.hasOpenedSelection && (panel.phase == .working || panel.phase == .review || panel.isComposingFollowUp)) {
            return
        }
        if panel.isStandaloneSession || panel.isServiceSession
            || (panel.hasOpenedSelection && !panel.isInputSession && panel.panelIsKey) {
            polling = SelectionPollingState()
            return
        }
        let front = frontmost()
        if front?.processIdentifier == ProcessInfo.processInfo.processIdentifier && panel.hasOpenedSelection { return }
        let inNotes = front?.bundleIdentifier == NotesBridge.notesBundleID
        var anchor: TextSelectionAnchor?
        if front?.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            browserAccess.update(for: SelectionScope.allowsApplication(front, in: defaults) && !inNotes && AXIsProcessTrusted() ? front : nil)
        }
        if let front, !inNotes, SelectionScope.allowsApplication(front, in: defaults) {
            // A pause halfway through a drag is not a finished selection.
            if NSEvent.pressedMouseButtons & 1 != 0 { return }
            // Hit-testing an app directly looks through other windows. Once the
            // tool has keyboard focus, Chromium can expose the same document
            // selection on a different AX node behind our menu.
            anchor = InputFieldBridge.anchor(in: front, allowPointerLookup: !panel.containsPointer)
        }
        let sig = inNotes ? NotesBridge.shared.selectionSignature() : anchor?.signature
        if panel.isWaitingAfterDismissal(in: front, candidate: anchor) {
            polling = SelectionPollingState()
            return
        }
        if let excerpt = panel.launcherExcerpt {
            if sig == excerpt.anchor.signature {
                polling = SelectionPollingState(shownSignature: excerpt.anchor.signature)
                return
            }
            if InputFieldBridge.isInSourceContext(excerpt, front: front) {
                if sig == nil || panel.containsPointer {
                    // Ignore an empty AX sample and discard any half-observed replacement.
                    polling = SelectionPollingState(shownSignature: excerpt.anchor.signature)
                    return
                }
            } else {
                panel.hide()
                polling = SelectionPollingState()
            }
        }
        // A renderer may lose focus as the tool opens. Keep its captured excerpt until
        // the user closes it or another nonempty selection survives the debounce.
        if panel.hasOpenedSelection && !panel.isObservingNewSelection(sig, candidate: anchor) {
            polling = SelectionPollingState()
            return
        }
        let action = polling.poll(currentSig: sig, now: Date()) {
            if inNotes {
                anchor = NotesBridge.shared.selectionAnchor()
            } else if var input = anchor {
                input.bounds = input.extent.bounds(in: input.element)
                anchor = input
            }
            guard let anchor, sig == anchor.signature else { return false }
            return true
        }
        switch action {
        case .show:
            if let anchor {
                panel.showLauncher(at: anchor) { [weak self] in self?.polling = SelectionPollingState() }
            }
        case .hide:
            if !panel.hasOpenedSelection && panel.launcherExcerpt == nil { panel.hide() }
        case .none:
            break
        }
    }
}

struct SelectionDiffLine: Identifiable, Equatable {
    enum Kind { case same, removed, added }
    let id = UUID()
    let kind: Kind
    let text: String
}

enum SelectionDiff {
    static func lines(original: String, result: String, limit: Int = 1000) -> [SelectionDiffLine]? {
        func split(_ text: String) -> [Substring] {
            text.isEmpty ? [] : text.split(maxSplits: limit, omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        }
        let left = split(original)
        let right = split(result)
        guard left.count <= limit, right.count <= limit else { return nil }
        var table = [[Int]](repeating: [Int](repeating: 0, count: right.count + 1), count: left.count + 1)
        for i in stride(from: left.count - 1, through: 0, by: -1) {
            for j in stride(from: right.count - 1, through: 0, by: -1) {
                table[i][j] = left[i] == right[j] ? table[i + 1][j + 1] + 1
                    : max(table[i + 1][j], table[i][j + 1])
            }
        }
        var lines: [SelectionDiffLine] = []
        var i = 0, j = 0
        while i < left.count && j < right.count {
            if left[i] == right[j] {
                lines.append(SelectionDiffLine(kind: .same, text: String(left[i])))
                i += 1; j += 1
            } else if table[i + 1][j] >= table[i][j + 1] {
                lines.append(SelectionDiffLine(kind: .removed, text: String(left[i])))
                i += 1
            } else {
                lines.append(SelectionDiffLine(kind: .added, text: String(right[j])))
                j += 1
            }
        }
        while i < left.count { lines.append(SelectionDiffLine(kind: .removed, text: String(left[i]))); i += 1 }
        while j < right.count { lines.append(SelectionDiffLine(kind: .added, text: String(right[j]))); j += 1 }
        return lines
    }
}

// MARK: - 悬浮面板（非激活，hover 风格）

/// 请求状态与选区一起失效；迟到的完成和错误均不能更新新选区。
@MainActor
final class SelectionAIRequest {
    typealias Completion = (String, String) async throws -> String
    typealias ConversationCompletion = (String, String, [ChatMessageRecord]) async throws -> String

    private struct Prompt {
        let instruction: String
        var recallIntent: String? = nil
        var history: [ChatMessageRecord]
        /// 最终发给模型的用户消息；追问时用于把完整首轮任务放进历史。
        let user: String
        /// 首轮把当前选区放进最终消息，追问则只放进历史，避免重复附带原文。
        let wrapsContext: Bool
    }

    private enum DisplaySubmission { case newTool, followUp, regeneration }
    private var earlierTurns: [ConversationTurn] = []
    private var answeredReplayFenced = false
    private var answeredTurn: ConversationTurn?
    private var pendingQuestion: String?
    private(set) var displaySession = UUID()

    private var reviewedTurn: ConversationTurn? {
        guard var turn = answeredTurn else { return nil }
        turn.answer = resultText
        return turn
    }

    var displayEarlierTurns: [ConversationTurn] {
        guard busy, pendingQuestion != nil, let reviewedTurn else { return earlierTurns }
        return earlierTurns + [reviewedTurn]
    }

    var displayQuestion: String? { busy && pendingQuestion != nil ? pendingQuestion : answeredTurn?.question }
    var displayAnswer: String { busy && pendingQuestion != nil ? "" : resultText }
    var displayEditedDrafts: [String] { busy && pendingQuestion != nil ? [] : answeredTurn?.editedDrafts ?? [] }

    typealias ReferenceCompletion = (String, String, [ChatMessageRecord], ExplainReference) async throws -> String
    private let complete: ReferenceCompletion?
    private var submittedPrompt: Prompt?
    private var answeredPrompt: Prompt?
    private var answeredConfiguration: AIRequestConfiguration?
    private var answeredAutomaticApproval: UUID?
    private(set) var resultMayContainMemory = false
    private(set) var lastRunWasPrivate = false
    private(set) var memoryUsage: String?
    private(set) var regenerationDraft: String?
    var regenerationInstruction: String? { submittedPrompt?.instruction }
    var regenerationHistory: [ChatMessageRecord] {
        let configuration = try? AIRequestConfiguration.current()
        guard complete != nil || answeredConfiguration == configuration else { return [] }
        guard let prompt = submittedPrompt else { return [] }
        return replayable(prompt.history, for: configuration, intent: prompt.recallIntent ?? prompt.instruction)
    }
    private var requestID: UUID?
    private let learningOwner = UUID()
    private var writeOperationID: UUID?
    private(set) var selection: WritingSelection?
    var snapshot: NotesBridge.SelectionSnapshot? { selection?.notesSnapshot }
    private(set) var resultText = ""
    private(set) var generatedText = ""
    private(set) var busy = false
    private(set) var lastError: String?
    private(set) var needsConfiguration = false
    private(set) var sentReference = ExplainReference()
    private(set) var task: Task<Void, Never>?
    var onChange: (() -> Void)?

    init(referenceCompletion: ReferenceCompletion? = nil) { complete = referenceCompletion }

    convenience init(conversationCompletion: @escaping ConversationCompletion) {
        self.init(referenceCompletion: { prompt, text, history, _ in try await conversationCompletion(prompt, text, history) })
    }

    convenience init(complete: @escaping Completion) {
        self.init(conversationCompletion: { instruction, context, _ in try await complete(instruction, context) })
    }

    func select(_ selection: WritingSelection) {
        cancel()
        self.selection = selection
    }

    func cancel() {
        writeOperationID = nil
        stopGeneration()
        selection = nil
        submittedPrompt = nil
        answeredPrompt = nil
        answeredConfiguration = nil
        answeredAutomaticApproval = nil
        resultMayContainMemory = false
        lastRunWasPrivate = false
        memoryUsage = nil
        regenerationDraft = nil
        earlierTurns = []
        answeredTurn = nil
        pendingQuestion = nil
        displaySession = UUID()
        resultText = ""
        generatedText = ""
        sentReference = .init()
        lastError = nil
        needsConfiguration = false
        busy = false
    }

    func stopGeneration() {
        LocalMemoryAutomation.shared.cancelLearning(owner: learningOwner)
        requestID = nil
        task?.cancel()
        task = nil
        busy = false
    }

    func historyForFollowUp(for instruction: String = "") -> [ChatMessageRecord] {
        let configuration = try? AIRequestConfiguration.current()
        guard !resultMayContainMemory,
              complete != nil || answeredConfiguration == configuration else { return [] }
        return replayable(followUpHistory, for: configuration, intent: instruction)
    }

    private var followUpHistory: [ChatMessageRecord] {
        guard let answeredPrompt else { return [] }
        let pair = [ChatMessageRecord(role: "user", content: answeredPrompt.user, automaticApproval: answeredAutomaticApproval),
                    ChatMessageRecord(role: "assistant", content: resultText, automaticApproval: answeredAutomaticApproval)]
        let turn = answeredReplayFenced ? pair.map { $0.fencingAutomaticReplay() } : pair
        return Array((answeredPrompt.history + turn).suffix(ChatEngine.historyMessageLimit))
    }

    var priorDraftRequiresReview: Bool {
        guard !resultMayContainMemory else { return true }
        guard let answeredAutomaticApproval else { return false }
        let configuration = try? AIRequestConfiguration.current()
        return answeredConfiguration != configuration || configuration.flatMap(LocalMemoryAutomation.shared.approval) != answeredAutomaticApproval
    }

    func priorDraftRequiresReview(for instruction: String) -> Bool {
        guard !LocalMemoryAutomation.blocksMemorySelection(instruction) else { return false }
        return priorDraftRequiresReview || (answeredAutomaticApproval != nil &&
            LocalMemoryAutomation.refersToEarlierDraft(instruction) &&
            (answeredReplayFenced || !LocalMemoryAutomation.allowsDerivedHistory(instruction, in: followUpHistory)))
    }

    private func replayable(_ history: [ChatMessageRecord], for configuration: AIRequestConfiguration?, intent: String) -> [ChatMessageRecord] {
        let approval = configuration.flatMap(LocalMemoryAutomation.shared.approval)
        return LocalMemoryAutomation.replayableHistory(history, approval: approval, intent: intent)
    }

    func run(instruction: String, followUp: Bool = false, memory: CopilotMemoryPermit? = nil,
             allowAutomaticMemory: Bool = true, authored: Bool = false, recallIntent: String? = nil,
             isCurrent: @escaping () -> Bool = { true }, automaticSourceIsCurrent: @escaping () -> Bool = { true },
             reference: @escaping () throws -> ExplainReference = { .init() }) {
        let intent = recallIntent ?? instruction
        let history = followUp ? historyForFollowUp() : []
        let effective = followUp ? historyForFollowUp(for: intent) : []
        let wrapsContext = !followUp || effective.isEmpty || history != effective || !LocalMemoryAutomation.allowsDerivedHistory(intent)
        let user = AIService.selectionUserMessage(instruction: instruction,
                                                  context: wrapsContext ? (selection?.text ?? "") : "")
        submit(Prompt(instruction: instruction, recallIntent: recallIntent, history: history, user: user, wrapsContext: wrapsContext),
               display: followUp ? .followUp : .newTool, memory: memory, allowAutomaticMemory: allowAutomaticMemory,
               authored: authored, isCurrent: isCurrent, automaticSourceIsCurrent: automaticSourceIsCurrent, reference: reference)
    }

    func restoreAnsweredSubmission() {
        submittedPrompt = answeredPrompt
        lastError = nil
    }

    func regenerate(memory: CopilotMemoryPermit? = nil, isCurrent: @escaping () -> Bool = { true },
                    reference: @escaping () throws -> ExplainReference = { .init() }) {
        if let submittedPrompt {
            let sameDestination = complete != nil || answeredConfiguration == (try? AIRequestConfiguration.current())
            let prompt = sameDestination ? submittedPrompt :
                Prompt(instruction: submittedPrompt.instruction, history: [],
                       user: AIService.selectionUserMessage(instruction: submittedPrompt.instruction, context: selection?.text ?? ""),
                       wrapsContext: true)
            submit(prompt, display: answeredPrompt == nil ? .newTool : .regeneration,
                   memory: memory, allowAutomaticMemory: false, authored: false, isCurrent: isCurrent, reference: reference)
        }
    }

    private func submit(_ prompt: Prompt, display: DisplaySubmission, memory: CopilotMemoryPermit?,
                        allowAutomaticMemory: Bool, authored: Bool,
                        isCurrent: @escaping () -> Bool, automaticSourceIsCurrent: @escaping () -> Bool = { true },
                        reference: @escaping () throws -> ExplainReference) {
        guard let selection else { return }
        let recallIntent = prompt.recallIntent ?? prompt.instruction
        let onlyCurrent = LocalMemoryAutomation.onlyCurrentMaterials(recallIntent)
        let memory = LocalMemoryAutomation.blocksMemorySelection(recallIntent) ? nil : memory
        lastRunWasPrivate = memory != nil
        memoryUsage = nil
        submittedPrompt = prompt
        pendingQuestion = display == .followUp ? prompt.instruction : nil
        writeOperationID = nil
        requestID = nil
        task?.cancel()
        task = nil
        lastError = nil
        needsConfiguration = false
        let configuration: AIRequestConfiguration?
        do {
            configuration = complete == nil || memory != nil ? try AIRequestConfiguration.current() : nil
        } catch {
            busy = false
            lastError = error.localizedDescription
            needsConfiguration = true
            onChange?()
            return
        }
        let id = UUID()
        requestID = id
        busy = true
        onChange?()
        task = Task { @MainActor [weak self] in
            do {
                guard let self, !Task.isCancelled, self.requestID == id else { return }
                let automation = LocalMemoryAutomation.shared
                let ticket = await automation.beginLearning(
                    authored && allowAutomaticMemory && self.complete == nil ? prompt.instruction : nil, owner: self.learningOwner)
                let matches = memory == nil && allowAutomaticMemory ? await automation.automatic(
                    intent: recallIntent, source: selection.text, configuration: configuration,
                    hasPreviousDraft: self.replayable(prompt.history, for: configuration, intent: recallIntent).contains { $0.role == "assistant" },
                    configuredWritingTask: prompt.recallIntent != nil) : []
                let snippets = try await memory?.prepare(for: configuration) {
                    self.requestID == id && isCurrent()
                } ?? matches.map(\.record.text)
                guard self.requestID == id, !Task.isCancelled else { return }
                guard isCurrent() else { throw CopilotMemoryError.changed }
                let approval = configuration.flatMap(automation.approval)
                if !matches.isEmpty && (!automaticSourceIsCurrent() || approval == nil) {
                    throw CopilotMemoryError.changed
                }
                let context = prompt.wrapsContext ? selection.text : ""
                let fields = onlyCurrent ? ExplainReference() : try reference()
                var history = self.replayable(prompt.history, for: configuration, intent: recallIntent)
                let inheritedAutomatic = history.contains { $0.automaticApproval != nil }
                let ordinaryApproval = memory == nil && (!matches.isEmpty || inheritedAutomatic) ? approval : nil
                if let draft = memory?.previousDraft {
                    history.append(.init(role: "assistant", content: draft))
                }
                var retained = prompt
                if LocalMemoryAutomation.fencesConflictingHistory(recallIntent, in: prompt.history.filter { $0.canReplay(under: approval) }) {
                    retained.history = prompt.history.map { $0.fencingAutomaticReplay() }
                    self.submittedPrompt = retained
                    self.answeredReplayFenced = self.answeredAutomaticApproval != nil
                    if var previous = self.answeredPrompt {
                        previous.history = previous.history.map { $0.fencingAutomaticReplay() }
                        self.answeredPrompt = previous
                    }
                }
                let text: String
                if let complete = self.complete {
                    text = try await complete(prompt.instruction, context, history, fields)
                } else {
                    self.memoryUsage = automation.recordUsage(matches, manual: memory?.records.count ?? 0)
                    text = try await AIService.complete(instruction: prompt.instruction, context: context,
                        contextKind: .selection, configuration: configuration, history: history,
                        reference: fields, memory: snippets, protectPrivateDraft: memory != nil || ordinaryApproval != nil)
                }
                guard !Task.isCancelled, self.requestID == id else { return }
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw APIError(status: -2, message: L10n.text("The model returned no text. Try again."))
                }
                automation.learnAfterSuccess(ticket)
                switch display {
                case .newTool:
                    self.earlierTurns = []
                    self.answeredTurn = ConversationTurn(question: nil, answer: text)
                    self.displaySession = UUID()
                case .followUp:
                    if let previous = self.reviewedTurn { self.earlierTurns.append(previous) }
                    self.answeredTurn = ConversationTurn(question: prompt.instruction, answer: text)
                case .regeneration:
                    if self.resultEdited, !self.resultText.isEmpty, self.resultText != text,
                       self.answeredTurn?.editedDrafts.last != self.resultText {
                        self.answeredTurn?.editedDrafts.append(self.resultText)
                    }
                }
                self.pendingQuestion = nil
                self.answeredPrompt = retained
                self.answeredConfiguration = configuration
                self.answeredAutomaticApproval = ordinaryApproval
                self.answeredReplayFenced = false
                self.resultMayContainMemory = self.lastRunWasPrivate
                self.regenerationDraft = memory?.previousDraft
                self.sentReference = fields
                self.resultText = text
                self.generatedText = text
                self.busy = false
                self.task = nil
                self.onChange?()
            } catch {
                guard let self, !Task.isCancelled, self.requestID == id else { return }
                self.lastError = error.localizedDescription
                self.busy = false
                self.task = nil
                self.onChange?()
            }
        }
    }

    /// 手动编辑会立即使旧的写入操作失效，写入前仍会校验选区未变化。
    func keepEditedDraftForCopy(_ text: String) {
        cancel()
        resultText = text
    }

    func editResult(_ text: String) {
        guard !busy, resultText != text else { return }
        writeOperationID = nil
        resultText = text
    }

    var resultEdited: Bool { !generatedText.isEmpty && resultText != generatedText }

    /// 写入失败不消耗结果；关闭面板或切换请求后，迟到的写入回调不影响新结果。
    func writeResult(using writer: (NotesBridge.SelectionSnapshot, String, @escaping () -> Bool, @escaping (String?) -> Void) -> Void,
                     completion: @escaping (String?) -> Void) {
        guard let snapshot, !busy, !resultText.isEmpty else { return }
        let result = resultText
        let id = UUID()
        writeOperationID = id
        let valid: () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.writeOperationID == id && self.snapshot?.matches(snapshot) == true
                && self.resultText == result && !self.busy
        }
        writer(snapshot, result, valid) { [weak self] error in
            guard let self, valid() else { return }
            self.writeOperationID = nil
            self.lastError = error
            completion(error)
        }
    }
}

@MainActor
final class SelectionAIPanel: NSObject, ObservableObject, NSWindowDelegate {
    enum Phase { case launcher, menu, working, review, unavailable }
    enum ReviewMode: String {
        case preview = "p", edit = "e", original = "o", changes = "d"
    }

    static let shared = SelectionAIPanel()
    private let notes: NotesBridge
    private let request: SelectionAIRequest
    let conversationScroll = ConversationScrollState()
    private let formatTitles: () -> [String]
    private let defaults: UserDefaults
    private var panel: SelectionKeyPanel?
    private let copilotMemory = CopilotMemoryPanel()
    @Published var reviewMemoryOnNextAction = false
    @Published var skipAutomaticMemory = false
    var memoryUsage: String? { request.memoryUsage }
    private var reviewingCopilotMemory = false
    @Published private(set) var localDraft: LocalDraftSession?
    private var closeWritingToolsWithLocalDraft = false
    private(set) var returnedFromLocalDraft = false
    private var localDraftDisabledObserver: NSObjectProtocol?
    private var endIndependentDraft: (() -> Void)?
    var forwardBrowserLocalDraft: ((String) -> Bool)?
    var canOpenLocalDraftModelSettings = true
    #if NC_APP_TEST
    /// Let the native fixture inspect the mounted panel without activating a host or taking the keyboard.
    var presentOffscreen: ((SelectionKeyPanel) -> Void)?
    var makeLocalDraftForTests: ((String) -> LocalDraftSession)?
    var keepLocalDraftForTests: ((String, Bool) -> Void)?
    var keepOrdinaryDraftForTests: ((String, Bool) -> Void)?
    func localDraftKeyForTests(_ event: NSEvent) -> Bool { handleLocalDraftKey(event) }
    #endif
    private var userSize: NSSize?
    private var keepingConversationFrame = false
    private var userMoved = false
    private var anchor: TextSelectionAnchor?
    private(set) var launcherExcerpt: InputFieldSelection?
    private var hostInputMonitor: Any?
    private var waitingForSourceGesture = false
    private var dismissedSource: (pid: pid_t, window: AXUIElement?, inputCount: UInt64)?
    private var placement = NSRect.zero
    private var returnApplication: NSRunningApplication?
    private var instructionSource: NSRunningApplication?
    private struct ChromeTarget {
        let safari: Bool
        let selected: Bool
        let canUseSource: () -> Bool
        let submit: (ResultWriteAction, String, @escaping () -> Bool) -> Bool
        let cancel: () -> Void
        let sourceLost: () -> Void
    }

    private(set) var isDetachedBrowserReview = false
    @Published private(set) var confirmingDetachedDiscard = false
    private var detachedReviewClosed: (() -> Void)?
    private var chromeTarget: ChromeTarget?
    private var insertionTarget: InstructionInsertionTarget?
    private var manualTarget = false
    private var resultVersion = UUID()
    private var sessionID = UUID()
    private(set) var action: SelectionQuickAction?
    private(set) var formats: [NotesFormatItem] = []
    @Published private(set) var phase: Phase = .launcher
    @Published private(set) var status = ""
    @Published private(set) var writing = false
    @Published private(set) var staleSelection = false
    @Published private(set) var reviewMode: ReviewMode = .preview
    @Published private(set) var isComposingFollowUp = false
    private(set) var isRunningFollowUp = false
    private var followUpText = ""
    private var toolInstruction = ""
    private var reviewedMode: ReviewMode = .preview
    private var reviewedAction: SelectionQuickAction?
    private var reviewScrollPositions: [NSPoint] = []
    private(set) var returnedFromFollowUp = false
    private struct GenerationIntent {
        let action: SelectionQuickAction
        let followUp: Bool
        let destination: String
        let profileIdentity: String?
        var reference: ExplainReference
    }
    private var requestedGeneration: GenerationIntent?
    private var reviewedGeneration: GenerationIntent?
    var hasPreviousDraft: Bool { reviewedAction != nil && (!result.isEmpty || resultEdited) }
    var modelDestination: String { AIRequestConfiguration.destination(for: Config.activeProfile) }
    private var explainCapture: ExplainCapture?
    @Published private(set) var explainAvailable = ExplainReference()
    @Published private(set) var explainOptions = ExplainOptions()
    @Published private(set) var explainExpanded = false
    @Published private(set) var explainSaved = false
    @Published private(set) var explainSent = ExplainReference()
    @Published private(set) var sentDestination = ""
    private(set) var hasSentExplain = false
    #if NC_APP_TEST
    func installExplainCaptureForTests(_ capture: ExplainCapture) {
        explainCapture = capture
        refreshExplain()
    }
    #endif
    var canRememberExplain: Bool { explainCapture?.bundleID != nil }
    var explainPreview: ExplainReference { explainAvailable.choosing(explainOptions) }

    func toggleExplainPreview() {
        if !explainExpanded { refreshExplain() }
        explainExpanded.toggle()
    }

    func setExplainOption(_ key: WritableKeyPath<ExplainOptions, Bool>, _ value: Bool) {
        explainOptions[keyPath: key] = value
        explainSaved = false
        refreshExplain()
    }

    func rememberExplain() {
        guard let id = explainCapture?.bundleID else { return }
        explainOptions.save(for: id, in: defaults)
        explainSaved = true
    }

    private func refreshExplain() {
        let live = explainCapture?.verified() ?? .init()
        if live != explainAvailable { explainAvailable = live }
    }

    func updateOpenExplainPreview() {
        if phase == .menu && (explainExpanded || !explainPreview.fields.isEmpty) { refreshExplain() }
    }

    @Published var customInstruction = ""

    init(request: SelectionAIRequest? = nil, notes: NotesBridge = .shared, defaults: UserDefaults = .standard,
         formatTitles: (() -> [String])? = nil) {
        self.request = request ?? SelectionAIRequest()
        self.notes = notes
        self.defaults = defaults
        self.formatTitles = formatTitles ?? notes.supportedFormatTitles
        super.init()
        self.request.onChange = { [weak self] in self?.requestDidChange() }
    }

    var isShowingWritingPanel: Bool { panel?.isVisible == true && phase != .launcher }
    var panelIsKey: Bool { panel?.isKeyWindow == true }
    var hasMarkedText: Bool { panel?.hasMarkedText == true }
    var isServiceSession: Bool {
        if case .service = request.selection { return true }
        return false
    }
    var isInputSession: Bool {
        if case .input = anchor?.source { return true }
        return false
    }
    var isStandaloneSession: Bool {
        if case .instruction = request.selection { return true }
        return false
    }
    var isChromeSession: Bool { chromeTarget != nil }
    var isSafariFieldSession: Bool { chromeTarget?.safari == true }
    var browserFieldReviewHint: String {
        switch (isSafariFieldSession, hasReplacementTarget) {
        case (true, true): return L10n.text("Safari field · I or A appends · R replaces · Undo in Safari")
        case (true, false): return L10n.text("Safari field · I inserts at the original cursor · Undo in Safari")
        case (false, true): return L10n.text("Chrome field · I or A appends · R replaces · Undo in Chrome")
        case (false, false): return L10n.text("Chrome field · I inserts at the original cursor · Undo in Chrome")
        }
    }
    var canAppendInChrome: Bool { chromeTarget?.selected == true && canInsert }

    var isSourceAllowed: Bool {
        if let chromeTarget { return chromeTarget.canUseSource() }
        if let instructionSource { return allowsHost(instructionSource) }
        if case .input(let host) = anchor?.source { return allowsHost(host.application) }
        return true
    }

    private func allowsHost(_ app: NSRunningApplication) -> Bool {
        guard SelectionScope.isEnabled(in: defaults), !app.isTerminated,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return false }
        return SelectionScope.allowsResultWrite(in: app, defaults: defaults)
    }

    var sourceName: String? {
        switch request.selection {
        case .notes, .readOnlyNotes: return "Notes"
        case .input(let field): return field.host.application.localizedName ?? L10n.text("Text Field")
        case .service: return L10n.text("Services Selection")
        case .chrome: return isSafariFieldSession ? "Safari" : "Chrome"
        case .instruction, nil: return nil
        }
    }
    var hasOpenedSelection: Bool { anchor != nil && phase != .launcher }
    var containsPointer: Bool { panel?.isVisible == true && panel?.frame.contains(NSEvent.mouseLocation) == true }
    func isObservingNewSelection(_ signature: String?, candidate: TextSelectionAnchor?) -> Bool {
        guard let signature, signature != anchor?.signature else { return false }
        // Chromium can republish a selection on a read-only ancestor when
        // the menu takes focus, including selections made in a chat composer.
        if waitingForSourceGesture, case .input(let original) = request.selection,
           case .input(let next) = candidate?.source,
           next.application.processIdentifier == original.host.application.processIdentifier,
           CFEqual(next.window, original.host.window),
           original.fieldValue == nil || !next.editable { return false }
        return true
    }
    var original: String { request.selection?.text ?? "" }
    var result: String { request.resultText }
    var displayEarlierTurns: [ConversationTurn] { request.displayEarlierTurns }
    var displayQuestion: String? { request.displayQuestion }
    var displayAnswer: String { request.displayAnswer }
    var displayEditedDrafts: [String] { request.displayEditedDrafts }
    var displaySession: UUID { request.displaySession }
    var resultEdited: Bool { request.resultEdited }
    var resultMayContainMemory: Bool { request.priorDraftRequiresReview }
    var reviewModes: [ReviewMode] {
        guard phase == .review, isDetachedBrowserReview || !result.isEmpty || resultEdited else { return [] }
        return original.isEmpty || result.isEmpty ? [.preview, .edit] : [.preview, .edit, .original, .changes]
    }

    @discardableResult
    func selectReviewMode(_ mode: ReviewMode) -> Bool {
        guard !writing, reviewModes.contains(mode) else { return false }
        // End editing before the next key event, even if SwiftUI hasn't removed the editor yet.
        if reviewMode == .edit && mode != .edit { panel?.makeFirstResponder(nil) }
        reviewMode = (mode == .changes || mode == .original) && reviewMode == mode ? .preview : mode
        if mode == .edit {
            panel?.cancelEditing = { [weak self] in self?.escape() }
            panel?.focusResultEditor()
        } else { panel?.cancelEditing = nil }
        return true
    }
    var diffLines: [SelectionDiffLine]? { SelectionDiff.lines(original: original, result: result) }
    var needsConfiguration: Bool { request.needsConfiguration }
    var hasNotesTarget: Bool { request.snapshot != nil }
    var hasReplacementTarget: Bool {
        chromeTarget?.selected == true || insertionTarget?.canReplace == true || (notes.hasInjectedWriteback && hasNotesTarget)
    }
    private var permitsWriteTarget: Bool {
        if let chromeTarget { return chromeTarget.canUseSource() }
        if let target = insertionTarget {
            return SelectionScope.allowsResultWrite(in: target.application, defaults: defaults,
                                                    requiresGlobalScope: !manualTarget)
        }
        return notes.hasInjectedWriteback && hasNotesTarget
    }
    private var hasWritableResult: Bool {
        (phase == .review || (phase == .menu && isComposingFollowUp)) &&
            !writing && (!isChromeSession || request.lastError == nil) &&
            !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            (reviewMode == .preview || reviewMode == .edit) && !IsSecureEventInputEnabled()
    }
    var canWrite: Bool {
        hasWritableResult && showsWriteControls && hasReplacementTarget && permitsWriteTarget && !staleSelection
    }

    func showLauncher(at anchor: TextSelectionAnchor, onNewDrag: @escaping () -> Void = {}) {
        guard canSwitchSelection() else { return }
        if case .input(let host) = anchor.source, !allowsHost(host.application) { return }
        prepareLauncher(at: anchor, onNewDrag: onNewDrag)
        present(.launcher)
    }

    private func prepareLauncher(at anchor: TextSelectionAnchor, onNewDrag: @escaping () -> Void = {}) {
        preserveReviewsBeforeLeavingLocalDraft()
        resetSession()
        self.anchor = anchor
        placement = Self.screenRect(for: anchor.bounds)
        if case .input = anchor.source {
            launcherExcerpt = InputFieldBridge.launcherExcerpt(anchor)
            // AppKit delivers the panel's own click locally. Only a new host
            // interaction ends the pending excerpt; pointer travel and mouse-up do not.
            hostInputMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel]) { [weak self] event in
                guard let self else { return }
                if event.type == .leftMouseDown && self.containsPointer { return }
                if self.phase != .launcher {
                    if self.waitingForSourceGesture,
                       event.type == .leftMouseDown || event.type == .keyDown,
                       case .input(let original) = self.request.selection,
                       NSWorkspace.shared.frontmostApplication?.processIdentifier == original.host.application.processIdentifier {
                        self.waitingForSourceGesture = false
                    }
                    return
                }
                if event.type == .scrollWheel && !event.momentumPhase.isEmpty { return }
                self.hide()
                if event.type == .leftMouseDown { onNewDrag() }
            }
        }
    }

    @objc func openTools() {
        guard let anchor else { return }
        if case .notes = anchor.source, let front = NSWorkspace.shared.frontmostApplication,
           front.bundleIdentifier == NotesBridge.notesBundleID, !allowsHost(front) { hide(); return }
        let selection: WritingSelection
        switch anchor.source {
        case .notes:
            if notes.canIdentifyNoteWithoutPrompt, let snapshot = notes.readSelectionSnapshot(allowInactiveNotes: true),
               anchor.matches(snapshot.element, snapshot.range) {
                selection = .notes(snapshot)
            } else if let current = notes.selectionAnchor(), current.signature == anchor.signature,
                      CFEqual(current.element, anchor.element), current.extent.identity == anchor.extent.identity,
                      let text = current.extent.text(in: current.element), !text.isEmpty {
                selection = .readOnlyNotes(text)
            } else {
                status = notes.accessIssue?.message ?? L10n.text("Couldn’t verify this selection. Select the text again in Notes.")
                present(.unavailable, focus: true)
                return
            }
        case .input:
            guard isSourceAllowed else { hide(); return }
            guard let field = InputFieldBridge.openSelection(anchor, excerpt: launcherExcerpt) else {
                status = L10n.text("Couldn’t read the selection. Select the text again in the original app.")
                present(.unavailable, focus: true)
                return
            }
            selection = .input(field)
        }
        guard !selection.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            status = L10n.text("The selection is blank. Select the text you want to work with.")
            present(.unavailable, focus: true)
            return
        }
        showMenu(for: selection)
    }

    private func showMenu(for selection: WritingSelection) {
        request.select(selection)
        if let app = NSWorkspace.shared.frontmostApplication, SelectionScope.allowsResultWrite(in: app, defaults: defaults) {
            switch selection {
            case .notes(let target): insertionTarget = InstructionInsertionTarget.capture(in: app, notesSelection: target)
            case .input(let target):
                if target.fieldValue != nil { insertionTarget = InstructionInsertionTarget.capture(in: app, selection: target) }
            default: break
            }
        }
        switch selection {
        case .input(let field):
            explainCapture = ExplainCapture.capture(app: field.host.application, window: field.host.window,
                                                   anchor: field.anchor, selected: field.text)
        case .notes(let snap):
            if let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier == NotesBridge.notesBundleID,
               let window = AXText.element(snap.element, kAXWindowAttribute), let anchor {
                explainCapture = ExplainCapture.capture(app: app, window: window, anchor: anchor,
                                                       selected: snap.text, noteID: snap.noteID, notes: notes)
            }
        case .readOnlyNotes(let text):
            if let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier == NotesBridge.notesBundleID,
               let anchor, let window = AXText.element(anchor.element, kAXWindowAttribute) {
                explainCapture = ExplainCapture.capture(app: app, window: window, anchor: anchor, selected: text)
            }
        default: explainCapture = nil
        }
        explainAvailable = explainCapture?.original ?? .init()
        explainOptions = .saved(for: explainCapture?.bundleID, in: defaults)
        if case .input = selection { waitingForSourceGesture = true }
        if case .notes = selection { formats = NotesFormatButton.items(presenting: formatTitles()) }
        status = ""
        present(.menu, focus: true)
    }

    func openStandaloneInstruction(returningTo app: NSRunningApplication? = nil) {
        guard canSwitchSelection() else { return }
        resetSession()
        instructionSource = app
        insertionTarget = app.flatMap {
            SelectionScope.allowsResultWrite(in: $0, defaults: defaults) ? InstructionInsertionTarget.capture(in: $0) : nil
        }
        request.select(.instruction)
        placement = Self.screenRect(for: nil)
        present(.menu, focus: true)
    }

    /// A Services request can reuse a verified live launcher. A pasteboard alone has no write target.
    @objc(openSelectionWritingTools:userData:error:)
    func openSelectionWritingTools(_ pasteboard: NSPasteboard, userData: String?,
                                   error: AutoreleasingUnsafeMutablePointer<NSString?>?) {
        guard canSwitchSelection() else { return }
        let source = NSWorkspace.shared.frontmostApplication
        let secureFocus = source.flatMap { app -> AXUIElement? in
            guard AXIsProcessTrusted(), app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
            return AXText.element(AXUIElementCreateApplication(app.processIdentifier), kAXFocusedUIElementAttribute)
        }.map(AXText.isProtected) == true
        guard !IsSecureEventInputEnabled(), !secureFocus,
              source.map({ SelectionScope.passesAppList($0.bundleIdentifier ?? $0.localizedName ?? String($0.processIdentifier), in: defaults) }) != false,
              let text = pasteboard.string(forType: .string),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            error?.pointee = L10n.text("Select the text you want to work with first.") as NSString
            return
        }
        error?.pointee = nil
        // Bind only the selection already observed in the frontmost source. Never
        // search another document for text that happens to match the pasteboard.
        if phase == .launcher, let anchor, let front = NSWorkspace.shared.frontmostApplication {
            let target: WritingSelection?
            switch anchor.source {
            case .input(let host):
                if front.processIdentifier == host.application.processIdentifier,
                   SelectionScope.allowsApplication(front, in: defaults),
                   let field = InputFieldBridge.capture(anchor), field.fieldValue != nil {
                    target = .input(field)
                } else { target = nil }
            case .notes:
                if front.bundleIdentifier == NotesBridge.notesBundleID, notes.canIdentifyNoteWithoutPrompt,
                   let snap = notes.readSelectionSnapshot(), anchor.matches(snap.element, snap.range) {
                    target = .notes(snap)
                } else { target = nil }
            }
            if let target, target.text.utf16.elementsEqual(text.utf16) {
                showMenu(for: target)
                return
            }
        }
        resetSession()
        request.select(.service(text))
        placement = Self.screenRect(for: nil)
        present(.menu, focus: true)
    }

    func openChromeField(_ text: String, selected: Bool, safari: Bool = false,
                         canUseSource: @escaping () -> Bool,
                         submit: @escaping (ResultWriteAction, String, @escaping () -> Bool) -> Bool,
                         sourceLost: (() -> Void)? = nil,
                         cancel: @escaping () -> Void) {
        guard canSwitchSelection() else { cancel(); return }
        resetSession()
        chromeTarget = ChromeTarget(safari: safari, selected: selected,
                                    canUseSource: canUseSource, submit: submit, cancel: cancel,
                                    sourceLost: sourceLost ?? cancel)
        placement = Self.screenRect(for: nil)
        showMenu(for: selected ? .chrome(text) : .instruction)
    }

    private func removeLocalDraftDisabledObserver() {
        if let localDraftDisabledObserver {
            DistributedNotificationCenter.default().removeObserver(localDraftDisabledObserver)
            self.localDraftDisabledObserver = nil
        }
    }

    private func resetSession() {
        copilotMemory.cancel()
        reviewMemoryOnNextAction = false
        skipAutomaticMemory = false
        isDetachedBrowserReview = false
        confirmingDetachedDiscard = false
        let detachedReviewClosed = self.detachedReviewClosed
        self.detachedReviewClosed = nil
        removeLocalDraftDisabledObserver()
        localDraft?.dispose()
        localDraft = nil
        closeWritingToolsWithLocalDraft = false
        returnedFromLocalDraft = false
        chromeTarget = nil
        userSize = nil
        keepingConversationFrame = false
        userMoved = false
        if let hostInputMonitor { NSEvent.removeMonitor(hostInputMonitor) }
        hostInputMonitor = nil
        launcherExcerpt = nil
        waitingForSourceGesture = false
        explainCapture = nil
        explainAvailable = .init()
        explainOptions = .init()
        explainExpanded = false
        explainSaved = false
        explainSent = .init()
        sentDestination = ""
        hasSentExplain = false
        reviewScrollPositions = []
        returnedFromFollowUp = false
        sessionID = UUID()
        request.cancel()
        anchor = nil
        returnApplication = nil
        instructionSource = nil
        insertionTarget = nil
        manualTarget = false
        resultVersion = UUID()
        formats = []
        action = nil
        reviewedAction = nil
        requestedGeneration = nil
        reviewedGeneration = nil
        isRunningFollowUp = false
        followUpText = ""
        toolInstruction = ""
        reviewedMode = .preview
        status = ""
        writing = false
        staleSelection = false
        reviewMode = .preview
        isComposingFollowUp = false
        customInstruction = ""
        detachedReviewClosed?()
    }

    func canReceiveHostShortcut(in app: NSRunningApplication, requiresCompositionCheck: Bool = false) -> Bool {
        guard !writing, !IsSecureEventInputEnabled(), phase == .launcher || panel?.isVisible != true, allowsHost(app),
              AXIsProcessTrusted(), NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else { return false }
        let application = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.03)
        if requiresCompositionCheck && AXText.chineseCandidateWindowIsAbsent(in: application) != true { return false }
        var value: CFTypeRef?
        let focus = AXUIElementCopyAttributeValue(application, kAXFocusedUIElementAttribute as CFString, &value)
        guard let field = InputFieldBridge.focusedElement(in: app, application: application, appFocus: (focus, value)) else {
            return !requiresCompositionCheck && (focus == .noValue || focus == .attributeUnsupported)
        }
        guard !AXText.isProtected(field) else { return false }
        if !requiresCompositionCheck { return !AXText.isComposing(field) }

        switch AXText.markedTextState(field) {
        case .empty:
            return true
        case .unavailable:
            // Built-in Chinese input methods show candidates while composing in
            // standard controls, which often omit the marked-range attribute.
            // A custom or unidentified editor may have invisible composition.
            let role = AXText.attribute(field, kAXRoleAttribute) as? String
            return [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, kAXStaticTextRole,
                    kAXButtonRole, kAXWindowRole, kAXApplicationRole].contains(role ?? "")
        case .composing, .unknown:
            return false
        }
    }

    func openFromHostShortcut(in app: NSRunningApplication, requiresCompositionCheck: Bool = false,
                              onUnavailable: @escaping () -> Void = {}) -> Bool {
        guard canReceiveHostShortcut(in: app, requiresCompositionCheck: requiresCompositionCheck) else { return false }
        // Resolve the live selection and focus the panel outside the event tap.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.canReceiveHostShortcut(in: app, requiresCompositionCheck: requiresCompositionCheck) else {
                onUnavailable()
                return
            }
            var current: TextSelectionAnchor?
            if app.bundleIdentifier == NotesBridge.notesBundleID {
                current = self.notes.selectionAnchor()
            } else if var input = InputFieldBridge.anchor(in: app) {
                input.bounds = input.extent.bounds(in: input.element)
                current = input
            }
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else { onUnavailable(); return }
            if let current {
                self.prepareLauncher(at: current)
                self.openTools()
            } else {
                self.openStandaloneInstruction(returningTo: app)
            }
        }
        return true
    }

    private static var hostInputCount: UInt64 {
        [.leftMouseDown, .rightMouseDown, .keyDown].reduce(UInt64(0)) {
            $0 + UInt64(CGEventSource.counterForEventType(.combinedSessionState, eventType: $1))
        }
    }

    // Closing a tool leaves the source selection intact. Wait for the next
    // gesture before offering it again; retain no excerpt while dismissed.
    func dismiss() {
        if isDetachedBrowserReview {
            confirmingDetachedDiscard = true
            return
        }
        if let localDraft {
            closeWritingToolsWithLocalDraft = true
            localDraft.closeRequested(close: completeLocalDraftClose)
            return
        }
        if let chromeTarget { chromeTarget.cancel(); return }
        var source: (pid_t, AXUIElement?, UInt64)?
        if let anchor {
            switch anchor.source {
            case .input(let host): source = (host.application.processIdentifier, host.window, Self.hostInputCount)
            case .notes:
                var pid: pid_t = 0
                if AXUIElementGetPid(anchor.element, &pid) == .success { source = (pid, nil, Self.hostInputCount) }
            }
        }
        hide()
        dismissedSource = source
    }

    func cancelDetachedDiscard() {
        guard confirmingDetachedDiscard else { return }
        confirmingDetachedDiscard = false
        if reviewMode == .edit { panel?.focusResultEditor() }
    }

    func discardDetachedDraft() {
        guard isDetachedBrowserReview, confirmingDetachedDiscard else { return }
        hide()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === panel, isDetachedBrowserReview else { return true }
        dismiss()
        return false
    }

    func isWaitingAfterDismissal(in front: NSRunningApplication?, candidate: TextSelectionAnchor?) -> Bool {
        guard let dismissed = dismissedSource else { return false }
        if front?.processIdentifier == ProcessInfo.processInfo.processIdentifier { return true }
        let sameWindow: Bool
        if case .input(let host) = candidate?.source, let window = dismissed.window {
            sameWindow = CFEqual(host.window, window)
        } else { sameWindow = true }
        if sameWindow && front?.processIdentifier == dismissed.pid && Self.hostInputCount == dismissed.inputCount { return true }
        dismissedSource = nil
        return false
    }

    func hide() {
        dismissedSource = nil
        let restore = panelIsKey && !isChromeSession ? returnApplication : nil
        preserveReviewsBeforeLeavingLocalDraft()
        resetSession()
        panel?.orderOut(nil)
        panel?.contentView = nil
        if let restore, !restore.isTerminated,
           NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier {
            restore.activate()
        }
    }

    var canEnterLocalDraft: Bool {
        phase == .menu && localDraft == nil && !request.busy && !writing &&
            !isComposingFollowUp && !isStandaloneSession && !original.isEmpty &&
            defaults.object(forKey: LocalDraftSession.featureKey) as? Bool != false
    }

    func openLocalDraft() {
        guard canEnterLocalDraft, isSourceAllowed, !hasMarkedText else { return }
        returnedFromLocalDraft = false
        if let forwardBrowserLocalDraft {
            if forwardBrowserLocalDraft(original) {
                if resultEdited { chromeTarget?.sourceLost() }
                else { dismiss() }
            } else { status = L10n.text("Couldn’t open the local draft window. Try again.") }
            return
        }
        installLocalDraft()
        present(.menu)
        panel?.makeFirstResponder(nil)
    }

    func openIndependentLocalDraft(_ text: String, finish: @escaping () -> Void) {
        request.select(.service(text))
        placement = Self.screenRect(for: nil)
        endIndependentDraft = finish
        canOpenLocalDraftModelSettings = false
        installLocalDraft()
        present(.menu, focus: true)
    }

    var hasEditedLocalDraft: Bool { localDraft?.dirty == true }

    private func installLocalDraft() {
        let session: LocalDraftSession
        #if NC_APP_TEST
        if let makeLocalDraftForTests {
            session = makeLocalDraftForTests(original)
        } else {
            session = makeLocalDraftSession()
        }
        #else
        session = makeLocalDraftSession()
        #endif
        localDraft = session
        localDraftDisabledObserver = DistributedNotificationCenter.default().addObserver(
            forName: LocalDraftSession.featureDisabled, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.suspendLocalDraft() } }
    }

    private func makeLocalDraftSession() -> LocalDraftSession {
        LocalDraftSession(original: original, privacyLock: { [weak self] in self?.suspendLocalDraft(concealed: true) })
    }

    func suspendLocalDraft(concealed: Bool = false) {
        guard localDraft != nil else { return }
        if concealed {
            preserveReviewsBeforeLeavingLocalDraft(concealed: true)
            // Prevent a second recovery after the concealed copies have been retained.
            localDraft = nil
            let chromeCancel = chromeTarget?.cancel
            hide()
            chromeCancel?()
            endIndependentDraft?()
        } else if let chromeTarget {
            chromeTarget.sourceLost()
        } else if endIndependentDraft != nil || localDraft?.selectionChanged == true {
            hide()
            endIndependentDraft?()
        } else {
            preserveEditedLocalDraft()
            completeLocalDraftClose()
        }
    }

    private func preserveReviewsBeforeLeavingLocalDraft(concealed: Bool = false) {
        guard localDraft != nil else { return }
        preserveOrdinaryDraft(concealed: concealed)
        preserveEditedLocalDraft(concealed: concealed)
    }

    private func preserveOrdinaryDraft(concealed: Bool = false) {
        guard resultEdited, ResultWriteAction.hasOutput(result) else { return }
        #if NC_APP_TEST
        if let keepOrdinaryDraftForTests { keepOrdinaryDraftForTests(result, concealed); return }
        #endif
        LocalDraftRecovery.shared.keep(result, concealed: concealed)
    }

    private func preserveEditedLocalDraft(concealed: Bool = false) {
        guard let localDraft else { return }
        if localDraft.isReviewing, localDraft.review == .edit, let editor = panel?.firstResponder as? NSTextView,
           editor === panel?.resultEditor, !editor.hasMarkedText() {
            localDraft.editDraft(editor.string)
        }
        guard localDraft.dirty, let text = localDraft.draft else { return }
        localDraft.dispose()
        #if NC_APP_TEST
        if let keepLocalDraftForTests { keepLocalDraftForTests(text, concealed); return }
        #endif
        LocalDraftRecovery.shared.keep(text, concealed: concealed, onDiscard: endIndependentDraft)
        endIndependentDraft = nil
    }

    func closeLocalDraft() {
        closeWritingToolsWithLocalDraft = false
        localDraft?.closeRequested(close: completeLocalDraftClose)
    }

    func completeLocalDraftClose() {
        guard let localDraft else { return }
        let closeTools = closeWritingToolsWithLocalDraft || localDraft.selectionChanged
        removeLocalDraftDisabledObserver()
        localDraft.dispose()
        self.localDraft = nil
        closeWritingToolsWithLocalDraft = false
        if let finish = endIndependentDraft {
            endIndependentDraft = nil
            hide()
            finish()
        } else if closeTools {
            preserveOrdinaryDraft()
            dismiss()
        } else if hasPreviousDraft { returnToDraft() }
        else {
            returnedFromLocalDraft = true
            present(.menu)
        }
    }

    private func canSwitchSelection() -> Bool {
        guard let localDraft, localDraft.dirty else { return true }
        if !localDraft.selectionChanged { localDraft.invalidateSelection() }
        return false
    }

    private func handleLocalDraftKey(_ event: NSEvent) -> Bool {
        guard let panel, let localDraft, !panel.hasMarkedText else { return false }
        let modifiers = event.modifierFlags.intersection(ResultWriteAction.relevantModifiers)
        let enter = event.keyCode == 36 || event.keyCode == 76
        let escape = event.keyCode == 53 && modifiers.isEmpty
        guard escape || (enter && modifiers == .command &&
                  panel.localDraftInstruction?.currentEditor() != nil &&
                  panel.localDraftInstruction?.currentEditor() === panel.firstResponder) else { return false }
        let application = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        guard AXText.permitsWriting(input: .current, hasNoMarkedText: true,
                                    candidateWindowIsAbsent: AXText.chineseCandidateWindowIsAbsent(in: application))
        else { return false }
        if !escape { localDraft.requestDraft() }
        else if localDraft.confirmation != nil { localDraft.confirmation = nil }
        else if localDraft.running { localDraft.stop() }
        else if panel.firstResponder is NSTextView { panel.makeFirstResponder(nil) }
        else if localDraft.duplicate != nil && localDraft.editorIsCurrent { localDraft.cancelComparison() }
        else if localDraft.editor != nil { localDraft.cancelEditor() }
        else if localDraft.isReviewing { localDraft.changeReview(false) }
        else { closeLocalDraft() }
        return true
    }

    /// The browser may revoke its field binding while the user is editing. Keep
    /// only the review draft in memory, with no source, pending response or write route.
    @discardableResult
    func keepEditedBrowserReview(onClose: (() -> Void)? = nil) -> Bool {
        guard isChromeSession, resultEdited else { return false }
        preserveEditedLocalDraft()
        let text = result
        let mode = reviewMode
        let size = panel?.frame.size
        resetSession()
        isDetachedBrowserReview = true
        detachedReviewClosed = onClose
        request.keepEditedDraftForCopy(text)
        userSize = size
        reviewMode = mode == .edit ? .edit : .preview
        present(.review)
        return true
    }

    private func markStale() {
        staleSelection = true
        status = L10n.text("The original selection changed. You can still copy the result.")
    }

    func run(_ action: SelectionQuickAction) {
        guard localDraft == nil, !writing, !request.busy, request.selection != nil, !reviewingCopilotMemory else { return }
        guard isSourceAllowed else { hide(); return }
        submit(action, instruction: action.instruction.prompt(for: original), followUp: isComposingFollowUp)
    }

    private func memorySourceIsCurrent() -> Bool {
        guard isSourceAllowed, !staleSelection else { return false }
        switch request.selection {
        case .notes(let target): return notes.readNotesSnapshot().map(target.matches) == true
        case .input(let target):
            if InputFieldBridge.isCurrent(target) || InputFieldBridge.selectionSurvivesFocusHandoff(target) { return true }
            return InputFieldBridge.readOnlySelectionSurvivesMemoryReview(target)
        case .readOnlyNotes(let text):
            guard let anchor, let live = notes.selectionAnchor(allowInactiveNotes: true),
                  CFEqual(anchor.element, live.element), anchor.extent.identity == live.extent.identity else { return false }
            return live.extent.text(in: live.element)?.utf16.elementsEqual(text.utf16) == true
        case .instruction:
            return insertionTarget.map { $0.isCurrentForReview(panelIsKey: panelIsKey) } ?? true
        case .service, .chrome: return true
        case nil: return false
        }
    }

    private func chooseMemory(instruction: String, reference: ExplainReference, previousDraft: String?,
                              history: [ChatMessageRecord], includeSource: Bool = true,
                              perform: @escaping (CopilotMemoryPermit?, @escaping () -> Bool) -> Void) {
        guard let configuration = try? AIRequestConfiguration.current() else {
            status = L10n.text("No model configured")
            return
        }
        let session = sessionID
        let version = resultVersion
        let draftInstruction = customInstruction
        let phase = self.phase
        let mode = isComposingFollowUp
        let options = explainOptions
        let currentOnly = LocalMemoryAutomation.onlyCurrentMaterials(instruction)
        let memoryExcluded = LocalMemoryAutomation.blocksMemorySelection(instruction)
        let valid: () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.sessionID == session && self.resultVersion == version && self.memorySourceIsCurrent()
                && self.customInstruction == draftInstruction && self.explainOptions == options
                && self.validatedReference(reference) == reference
                && (try? AIRequestConfiguration.current()) == configuration
                && history.allSatisfy { $0.canReplay(under: LocalMemoryAutomation.shared.approval(for: configuration)) }
        }
        var details = reference.fields.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
        details += history.map { ($0.role == "assistant" ? "AI response" : "My task", $0.content) }
        reviewingCopilotMemory = true
        copilotMemory.show(.init(task: instruction, source: includeSource ? original : "", details: details,
                                 configuration: configuration, snippetToSave: original,
                                 previousDraft: previousDraft, currentOnly: currentOnly,
                                 memoryExcluded: memoryExcluded), parent: panel,
                           preserveExternalFocus: isInputSession || instructionSource != nil) { [weak self] decision in
            guard let self else { return }
            self.reviewingCopilotMemory = false
            if case .cancelled = decision { return }
            guard self.phase == phase, self.isComposingFollowUp == mode, valid(),
                  (try? AIRequestConfiguration.current()) == configuration else {
                self.status = CopilotMemoryError.changed.localizedDescription
                return
            }
            switch decision {
            case .withMemory(let permit): perform(permit, valid)
            case .withoutMemory: perform(nil, valid)
            case .cancelled: break
            }
        }
    }

    func manageCopilotMemory() {
        guard !reviewingCopilotMemory, !request.busy, isSourceAllowed else { return }
        let text = result.isEmpty ? original : result
        reviewingCopilotMemory = true
        copilotMemory.show(.init(task: "", source: "", configuration: nil,
                                 snippetToSave: text.isEmpty ? nil : text), parent: panel, manage: true,
                           preserveExternalFocus: isInputSession || instructionSource != nil) { [weak self] _ in
            self?.reviewingCopilotMemory = false
        }
    }

    private func submit(_ action: SelectionQuickAction, instruction: String, followUp: Bool, authored: Bool = false) {
        let reviewDraft = followUp && request.priorDraftRequiresReview(for: instruction)
        let currentOnly = LocalMemoryAutomation.onlyCurrentMaterials(instruction)
        let shouldReview = reviewMemoryOnNextAction || reviewDraft
        reviewMemoryOnNextAction = false
        let allowAutomatic = !skipAutomaticMemory
        skipAutomaticMemory = false
        if shouldReview {
            let reference = !currentOnly && action.titleKey == "Explain" && !isStandaloneSession ? explainPreview : .init()
            let history = followUp ? request.historyForFollowUp(for: instruction) : []
            chooseMemory(instruction: instruction, reference: reference,
                         previousDraft: reviewDraft ? result : nil,
                         history: history, includeSource: !followUp || history.isEmpty || history != request.historyForFollowUp() ||
                            !LocalMemoryAutomation.allowsDerivedHistory(instruction)) {
                [weak self] permit, valid in
                self?.send(action, instruction: instruction, followUp: followUp, memory: permit,
                           allowAutomaticMemory: allowAutomatic && permit != nil, authored: authored, isCurrent: valid)
            }
        } else {
            send(action, instruction: instruction, followUp: followUp, allowAutomaticMemory: allowAutomatic, authored: authored)
        }
    }

    private func send(_ action: SelectionQuickAction, instruction: String, followUp: Bool,
                      memory: CopilotMemoryPermit? = nil, allowAutomaticMemory: Bool, authored: Bool,
                      isCurrent: @escaping () -> Bool = { true }) {
        if phase == .review { captureDraftView() }
        returnedFromLocalDraft = false
        returnedFromFollowUp = false
        if followUp { followUpText = customInstruction }
        else { toolInstruction = customInstruction }
        isComposingFollowUp = false
        isRunningFollowUp = followUp
        self.action = action
        if explaining { refreshExplain() }
        let reference = explaining ? explainPreview : .init()
        requestedGeneration = GenerationIntent(action: action, followUp: followUp,
                                               destination: modelDestination,
                                               profileIdentity: try? AIRequestConfiguration.current().profileIdentity,
                                               reference: reference)
        status = ""
        explainExpanded = false
        present(.working)
        let session = sessionID
        request.run(instruction: instruction, followUp: followUp, memory: memory, allowAutomaticMemory: allowAutomaticMemory,
                    authored: authored, recallIntent: authored ? nil : action.name, isCurrent: isCurrent, automaticSourceIsCurrent: { [weak self] in
                        self?.sessionID == session && self?.memorySourceIsCurrent() == true
                    }) { [weak self] in
            guard let self, self.sessionID == session else { throw CopilotMemoryError.changed }
            return self.validatedReference(reference)
        }
    }

    var explaining: Bool { action?.titleKey == "Explain" && !isStandaloneSession }

    private func validatedReference(_ reference: ExplainReference) -> ExplainReference {
        guard !reference.fields.isEmpty else { return reference }
        refreshExplain()
        return reference.verified(against: explainAvailable)
    }

    private func restoreReviewedGeneration() {
        request.restoreAnsweredSubmission()
        requestedGeneration = reviewedGeneration
        action = reviewedAction
    }

    func runCustom() {
        let instruction = customInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard localDraft == nil, !instruction.isEmpty, !writing, !request.busy, !reviewingCopilotMemory, request.selection != nil,
              panel?.hasMarkedText != true else { return }
        guard isSourceAllowed else { hide(); return }
        if isComposingFollowUp, let reviewedAction {
            submit(reviewedAction, instruction: instruction, followUp: true, authored: true)
        } else {
            submit(.init(name: "自定义", titleKey: "Custom Prompt", group: .edit, shortcut: nil, instruction: .text(instruction)),
                   instruction: instruction, followUp: false, authored: true)
        }
    }

    func performToolKey(_ key: String) -> Bool {
        guard localDraft == nil, !confirmingDetachedDiscard else { return false }
        switch phase {
        case .menu:
            if key == SelectionKeyPanel.instructionKey { return panel?.focusInstruction() == true }
            guard !isStandaloneSession,
                  let action = selectionQuickActions.first(where: { $0.shortcut == key }) else { return false }
            run(action)
        case .review:
            if let mode = ReviewMode(rawValue: key) { return selectReviewMode(mode) }
            guard !writing, let key = SelectionReviewKey(rawValue: key) else { return false }
            switch key {
            case .back: chooseAnotherTool()
            case .generate:
                guard action != nil else { return false }
                regenerate()
            case .followUp:
                guard canFollowUp else { return false }
                beginFollowUp()
            case .insert:
                return performResultKey(.insert)
            case .append:
                if isChromeSession && !canAppendInChrome { return false }
                return performResultKey(.insert)
            case .copy:
                guard !result.isEmpty else { return false }
                copyPreview()
            case .replace: return performResultKey(.replace)
            }
        default: return false
        }
        return true
    }

    func chooseAnotherTool() {
        guard phase == .review, !writing, request.selection != nil else { return }
        captureDraftView()
        returnedFromLocalDraft = false
        returnedFromFollowUp = false
        explainExpanded = false
        refreshExplain()
        status = ""
        customInstruction = toolInstruction
        isComposingFollowUp = false
        present(.menu)
    }

    private func captureDraftView() {
        reviewedMode = reviewMode
        reviewScrollPositions = panel?.reviewScrollPositions ?? []
    }

    private func restoreDraftView() {
        let session = sessionID
        let mode = reviewMode
        let positions = reviewScrollPositions
        DispatchQueue.main.async { [weak self] in
            guard let self, self.sessionID == session, self.phase == .review, self.reviewMode == mode else { return }
            self.panel?.restoreReviewScroll(positions)
        }
    }

    func returnToDraft() {
        guard localDraft == nil, hasPreviousDraft else { return }
        if phase == .menu {
            if isComposingFollowUp {
                followUpText = customInstruction
                returnedFromFollowUp = true
            } else {
                toolInstruction = customInstruction
            }
        }
        isComposingFollowUp = false
        restoreReviewedGeneration()
        if status.isEmpty && resultEdited { status = L10n.text("Result edited") }
        reviewMode = reviewedMode
        present(.review, focus: true)
        restoreDraftView()
    }

    func stopGeneration() {
        guard phase == .working, hasPreviousDraft else { return }
        request.stopGeneration()
        returnedFromFollowUp = isRunningFollowUp
        isRunningFollowUp = false
        status = L10n.text("Stopped. Your previous draft is still available.")
        returnToDraft()
        announceStatus()
    }

    private func escape() {
        if confirmingDetachedDiscard { cancelDetachedDiscard() }
        else if localDraft != nil { closeLocalDraft() }
        else if phase == .working && hasPreviousDraft { stopGeneration() }
        else if phase == .menu && hasPreviousDraft { returnToDraft() }
        else if phase == .review && reviewMode == .edit { selectReviewMode(.preview) }
        else { dismiss() }
    }

    private func requestDidChange() {
        guard !request.busy, request.selection != nil else { return }
        guard isSourceAllowed else { hide(); return }
        if request.lastError == nil {
            if isRunningFollowUp { followUpText = "" }
            reviewedAction = action
            hasSentExplain = explaining
            explainSent = request.sentReference
            sentDestination = requestedGeneration?.destination ?? modelDestination
            reviewedGeneration = requestedGeneration
            reviewedGeneration?.reference = explainSent
            requestedGeneration = reviewedGeneration
            reviewMode = .preview
        } else if hasPreviousDraft {
            returnedFromFollowUp = isRunningFollowUp
            action = reviewedAction
            reviewMode = reviewedMode
        }
        isRunningFollowUp = false
        let failure = request.lastError
        status = failure.map {
            result.isEmpty ? $0 : L10n.format("The previous result is still available. %@", $0)
        } ?? (!result.isEmpty && !showsWriteControls
              ? L10n.text(hasInsertionTarget ? ResultWriteAction.manualWrite : ResultWriteAction.unavailable) : "")
        resultVersion = UUID()
        if showsWriteControls && !result.isEmpty && request.lastError == nil {
            let targetStale: Bool
            if let target = insertionTarget, target.hasInvalidated {
                targetStale = true
            } else {
                switch request.selection {
                case .notes(let target): targetStale = notes.readNotesSnapshot().map(target.matches) != true
                case .input(let target):
                    targetStale = !InputFieldBridge.isCurrent(target)
                        && !(panelIsKey && InputFieldBridge.selectionSurvivesFocusHandoff(target))
                case .instruction, .service:
                    targetStale = insertionTarget.map { !$0.isCurrentForReview(panelIsKey: panelIsKey) } ?? false
                default: targetStale = false
                }
            }
            if staleSelection || targetStale { markStale() }
        }
        if failure != nil && hasPreviousDraft { restoreReviewedGeneration() }
        present(.review)
        if failure != nil && hasPreviousDraft { restoreDraftView() }
    }

    func updateResult(_ text: String) {
        guard phase == .review, !writing, result != text else { return }
        objectWillChange.send()
        request.editResult(text)
        resultVersion = UUID()
        if !isDetachedBrowserReview && !staleSelection {
            status = request.resultEdited ? L10n.text("Result edited") : ""
        }
    }

    func beginFollowUp() {
        guard canFollowUp else { return }
        customInstruction = followUpText
        captureDraftView()
        returnedFromFollowUp = false
        status = ""
        isComposingFollowUp = true
        present(.menu, focus: true)
    }

    func cancelFollowUp() {
        guard phase == .menu, isComposingFollowUp, !writing else { return }
        returnToDraft()
    }

    func regenerate() {
        guard localDraft == nil, phase == .review, !writing, !reviewingCopilotMemory, let generation = requestedGeneration else { return }
        guard isSourceAllowed else { hide(); return }
        let reference = generation.reference
        let profileMatches = generation.profileIdentity == (try? AIRequestConfiguration.current().profileIdentity)
        guard validatedReference(reference) == reference, reference.fields.isEmpty || profileMatches else {
            chooseAnotherTool()
            explainExpanded = true
            status = L10n.text("Explain reference or destination changed. Review the materials and choose Explain again.")
            return
        }
        let previous = request.regenerationDraft
        let currentOnly = LocalMemoryAutomation.onlyCurrentMaterials(request.regenerationInstruction ?? "")
        let memoryExcluded = LocalMemoryAutomation.blocksMemorySelection(request.regenerationInstruction ?? "")
        let shouldReview = reviewMemoryOnNextAction || (!memoryExcluded && (request.lastRunWasPrivate || request.resultMayContainMemory))
        reviewMemoryOnNextAction = false
        skipAutomaticMemory = false
        if shouldReview {
            chooseMemory(instruction: request.regenerationInstruction ?? generation.action.instruction.prompt(for: original),
                         reference: currentOnly ? .init() : reference, previousDraft: memoryExcluded ? nil : previous,
                         history: request.regenerationHistory) {
                [weak self] permit, valid in
                self?.sendRegeneration(generation, memory: permit, isCurrent: valid)
            }
        } else {
            sendRegeneration(generation)
        }
    }

    private func sendRegeneration(_ generation: GenerationIntent, memory: CopilotMemoryPermit? = nil,
                                  isCurrent: @escaping () -> Bool = { true }) {
        let reference = generation.reference
        captureDraftView()
        returnedFromFollowUp = false
        action = generation.action
        requestedGeneration = GenerationIntent(action: generation.action, followUp: generation.followUp,
                                               destination: modelDestination,
                                               profileIdentity: try? AIRequestConfiguration.current().profileIdentity,
                                               reference: reference)
        isRunningFollowUp = generation.followUp
        status = ""
        explainExpanded = false
        present(.working)
        request.regenerate(memory: memory, isCurrent: isCurrent) { [weak self] in
            guard let self, self.validatedReference(reference) == reference else {
                throw APIError(status: -4, message: L10n.text("Explain reference changed. Review the available materials and choose Explain again."))
            }
            return reference
        }
    }

    var hasInsertionTarget: Bool { isChromeSession || insertionTarget != nil || (notes.hasInjectedWriteback && hasNotesTarget) }
    var showsWriteControls: Bool {
        isChromeSession || (insertionTarget != nil && InputFieldBridge.hasHostBoundWriteTransaction) || (notes.hasInjectedWriteback && hasNotesTarget)
    }
    var insertHint: String {
        if let chromeTarget {
            if chromeTarget.safari {
                return L10n.text(chromeTarget.selected ? "Insert after the original selection in Safari." : "Insert at the original cursor in Safari.")
            }
            return L10n.text(chromeTarget.selected ? "Insert after the original selection in Chrome." : "Insert at the original cursor in Chrome.")
        }
        return insertionTarget?.originallySelected == true
            ? L10n.format(ResultWriteAction.selectionEndHelp, ResultWriteAction.insert.hint)
            : ResultWriteAction.insert.labeledHint
    }
    var canInsert: Bool {
        hasWritableResult && showsWriteControls && permitsWriteTarget && !staleSelection
    }
    var modifiedWriteHints: [String] {
        guard insertionTarget != nil, InputFieldBridge.hasHostBoundWriteTransaction else { return [] }
        return [(canInsert, ResultWriteAction.insert), (canWrite, .replace)].compactMap { allowed, action in
            allowed ? action.labeledHint : nil
        }
    }
    var canFollowUp: Bool {
        phase == .review && !writing && !result.isEmpty && action != nil
    }

    @discardableResult
    func performResultKey(_ intent: ResultWriteAction, isEventValid: @escaping () -> Bool = { true }) -> Bool {
        guard localDraft == nil, (intent == .insert ? canInsert : canWrite), isEventValid(), panel?.hasMarkedText != true else { return false }
        if let chromeTarget {
            let expectedPhase = phase
            let expectedFollowUp = isComposingFollowUp
            guard expectedPhase == .review || (expectedPhase == .menu && expectedFollowUp),
                  isEventValid(), panel?.hasMarkedText != true else { return false }
            let session = sessionID
            let version = resultVersion
            let text = result
            let isCurrent: () -> Bool = { [weak self] in
                guard let self, self.sessionID == session, self.resultVersion == version,
                      self.phase == expectedPhase, self.isComposingFollowUp == expectedFollowUp,
                      self.isSourceAllowed, !self.request.busy, self.panel?.hasMarkedText != true else { return false }
                return self.result.utf16.elementsEqual(text.utf16)
            }
            writing = chromeTarget.submit(intent, text, isCurrent)
            if !writing, isSourceAllowed {
                status = L10n.text(chromeTarget.safari ? "Safari could not use this result. You can still copy it." :
                                   "Chrome could not use this result. You can still copy it.")
            }
            return writing
        }
        writeResult(intent, isEventValid: isEventValid)
        return true
    }

    func routeHostResult(_ intent: ResultWriteAction, in app: NSRunningApplication,
                         isEventValid: @escaping () -> Bool) -> Bool {
        guard isShowingWritingPanel, !panelIsKey, (intent == .insert ? canInsert : canWrite),
              let target = insertionTarget, target.application.processIdentifier == app.processIdentifier,
              target.canRouteHostShortcut() else { return false }
        let version = resultVersion
        let session = sessionID
        Task { @MainActor in
            guard self.resultVersion == version, self.sessionID == session, isEventValid() else { return }
            self.performResultKey(intent, isEventValid: isEventValid)
        }
        return true
    }

    func insertResult() { _ = performResultKey(.insert) }

    private func writeResult(_ intent: ResultWriteAction, isEventValid: @escaping () -> Bool) {
        guard let target = insertionTarget else {
            writeInjectedNotesResult(intent)
            return
        }
        let session = sessionID
        let version = resultVersion
        let before = phase
        let text = result
        let html = target.application.bundleIdentifier == NotesBridge.notesBundleID
            ? MarkdownDocument.selectionHTML(text) : nil
        writing = true
        status = ""
        panel?.orderOut(nil)
        Task { @MainActor in
            let outcome = await target.write(intent, text: text, html: html) {
                self.sessionID == session && self.resultVersion == version && self.writing &&
                    self.permitsWriteTarget && isEventValid()
            }
            guard self.sessionID == session else { return }
            self.writing = false
            switch outcome {
            case .needsSelectionEnd, .manual:
                self.status = outcome.message ?? ""
                self.present(before)
            case .failed(let error):
                self.staleSelection = true
                self.status = L10n.format("%@ You can still copy the result.", error)
                self.present(before)
            case .written:
                self.hide()
            }
        }
    }

    func copyPreview(to pb: NSPasteboard = .general) {
        copy(original: reviewMode == .original, to: pb)
    }

    func copy(original copyingOriginal: Bool, to pb: NSPasteboard = .general) {
        let text = copyingOriginal ? original : result
        guard localDraft == nil, phase == .review, !writing, !text.isEmpty else { return }
        pb.clearContents()
        if pb.setString(text, forType: .string) {
            status = copyingOriginal ? L10n.text("Original selection copied") : L10n.text("Result copied")
        } else {
            status = L10n.text("Couldn’t copy. Try again.")
        }
        announceStatus()
    }

    private func announceStatus() {
        guard let panel, panel.isVisible else { return }
        NSAccessibility.post(element: panel, notification: .announcementRequested, userInfo: [
            .announcement: status, .priority: NSAccessibilityPriorityLevel.medium.rawValue
        ])
    }

    func writeResult(append: Bool) {
        _ = performResultKey(append ? .insert : .replace)
    }

    private func writeInjectedNotesResult(_ intent: ResultWriteAction) {
        guard notes.hasInjectedWriteback else { return }
        writing = true
        status = ""
        request.writeResult(using: { target, text, valid, completed in
            guard let range = intent.range(at: target.range, in: target.documentText) else {
                completed(L10n.text(ResultWriteAction.selectFirst)); return
            }
            self.notes.writeWhenNotesActive(in: target, text: text, range: range, html: MarkdownDocument.selectionHTML(text),
                                            isOperationValid: valid, completion: completed)
        }) { [weak self] error in
            guard let self else { return }
            self.writing = false
            guard let error else { self.hide(); return }
            if let snapshot = self.request.snapshot, self.notes.readNotesSnapshot().map(snapshot.matches) != true {
                self.markStale()
            } else {
                self.status = L10n.format("%@ Try writing again or copy the result.", error)
            }
            self.present(.review)
        }
    }

    func applyFormat(_ item: NotesFormatItem) {
        guard let target = request.snapshot, phase == .menu else { return }
        let session = sessionID
        notes.withNotesTargetActive(in: target, isOperationValid: {
            self.sessionID == session && self.phase == .menu && self.request.snapshot?.matches(target) == true
        }) { error in
            guard self.sessionID == session, self.phase == .menu, self.request.snapshot?.matches(target) == true else { return }
            self.status = error ?? self.notes.applyFormat(item.menuTitle) ?? ""
            self.present(.menu)
        }
    }

    // A key panel can receive Escape directly. For the passive chip in Notes the
    // existing Notes keyboard listener can dismiss it without activating the app.
    func dismissFromHost() -> Bool {
        guard panel?.isVisible == true, let anchor, !SlashSuggestPanel.isIMEComposing else { return false }
        switch anchor.source {
        case .notes: guard NotesBridge.isFrontmostNotes() else { return false }
        case .input(let host):
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == host.application.processIdentifier else { return false }
        }
        escape()
        return true
    }

    private func present(_ phase: Phase, focus: Bool = false) {
        let keepFrame = (phase == .working && hasPreviousDraft) || (phase == .menu && isComposingFollowUp)
        let preserveConversationFrame = keepFrame ||
            (keepingConversationFrame && (self.phase == .working || phase == .review))
        keepingConversationFrame = keepFrame
        if phase != .launcher { launcherExcerpt = nil }
        self.phase = phase
        let window: SelectionKeyPanel
        if let panel {
            window = panel
        } else {
            let style: NSWindow.StyleMask = isChromeSession ? [.borderless, .resizable] : [.borderless, .nonactivatingPanel]
            window = SelectionKeyPanel(contentRect: .zero, styleMask: style,
                                       backing: .buffered, defer: false)
            window.backgroundColor = .clear
            window.isOpaque = false
            window.hasShadow = true
            window.level = .floating
            window.hidesOnDeactivate = false
            window.isReleasedWhenClosed = false
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            window.delegate = self
            window.dismiss = { [weak self] in self?.escape() }
            window.performToolKey = { [weak self] key in self?.performToolKey(key) == true }
            window.performResultKey = { [weak self] intent in self?.performResultKey(intent) == true }
            panel = window
        }

        window.localDraftKey = localDraft == nil ? nil : { [weak self] event in self?.handleLocalDraftKey(event) == true }
        layout(window, preserveConversationFrame: preserveConversationFrame)
        window.title = SelectionLauncherButton.displayName
        window.acceptsKeyboard = phase != .launcher
        if (phase == .review && reviewMode == .edit) || phase == .menu || phase == .working {
            window.cancelEditing = { [weak self] in self?.escape() }
        } else {
            window.cancelEditing = nil
        }
        #if NC_APP_TEST
        if let presentOffscreen { presentOffscreen(window); return }
        #endif
        if focus {
            if let front = NSWorkspace.shared.frontmostApplication,
               front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                returnApplication = front
            }
            // Keep the host's field editor and selection active while reviewing external text.
            if !isInputSession && insertionTarget == nil { NSApp.activate(ignoringOtherApps: true) }
            window.makeKeyAndOrderFront(nil)
        } else {
            window.orderFront(nil)
        }
        if phase == .menu {
            if isStandaloneSession || isComposingFollowUp {
                if !window.focusInstruction() {
                    let session = sessionID
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.sessionID == session, self.phase == .menu else { return }
                        _ = self.panel?.focusInstruction()
                    }
                }
            } else {
                // Start in command mode even if AppKit initially chose the text field.
                window.makeFirstResponder(nil)
            }
        } else if phase == .review && reviewMode == .edit {
            window.focusResultEditor()
        }
    }

    private func layout(_ window: SelectionKeyPanel, preserveConversationFrame: Bool = false) {
        let previous = window.frame
        let anchorScreen = NSScreen.screens.first { $0.frame.contains(NSPoint(x: placement.midX, y: placement.midY)) }
        let keepPosition = userMoved || userSize != nil
        let screen = (keepPosition ? window.screen : anchorScreen) ?? NSScreen.main
        let isTool = phase != .launcher
        var style: NSWindow.StyleMask = isChromeSession ? [.borderless] : [.borderless, .nonactivatingPanel]
        if isTool { style.insert(.resizable) }
        if window.styleMask != style { window.styleMask = style }
        window.isMovableByWindowBackground = isTool
        updateSizeLimits(window, on: screen)

        let content: NSView
        if localDraft != nil {
            let width = min(userSize?.width ?? 440, window.maxSize.width)
            let height = min(max(userSize?.height ?? 550, 390), window.maxSize.height)
            content = toolContent(idealWidth: width, preserving: NSSize(width: width, height: height))
        } else if isTool {
            let keepLiveFrame = window.inLiveResize || (previous.width > 0 &&
                (preserveConversationFrame || (phase == .working && window.isVisible)))
            let width = min(phase == .review ? 600 : 340, window.maxSize.width)
            content = toolContent(idealWidth: width, preserving: keepLiveFrame ? previous.size : userSize)
        } else {
            let showsDoubleM = KeywordListener.shared.isRunning && HostShortcutInputSource.current != .unsupported
            content = SelectionLauncherButton(target: self, action: #selector(openTools), showsDoubleM: showsDoubleM)
        }
        let size = NSSize(width: max(content.frame.width, window.minSize.width),
                          height: max(content.frame.height, window.minSize.height))
        window.contentView = content
        var origin = NSPoint(x: previous.minX, y: previous.maxY - size.height)
        if !keepPosition, let bounds = screen?.visibleFrame {
            origin = Self.origin(for: size, near: placement, within: bounds)
        }
        setFrame(NSRect(origin: origin, size: size), on: window, within: screen)
    }

    private func toolContent(idealWidth: CGFloat, preserving size: NSSize?) -> NSView {
        var view = SelectionToolsView(model: self, idealWidth: idealWidth, measuring: size == nil)
        let host = NSHostingView(rootView: view)
        let container = NSView(frame: NSRect(origin: .zero, size: size ?? host.fittingSize))
        host.sizingOptions = []
        if view.measuring {
            view.measuring = false
            host.rootView = view
        }
        // A hosting view installed directly as window content rewrites AppKit's min/max sizes at layout.
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)
        return container
    }

    private func updateSizeLimits(_ window: NSWindow, on screen: NSScreen?) {
        let available = screen?.visibleFrame.size ?? NSSize(width: CGFloat.greatestFiniteMagnitude,
                                                            height: CGFloat.greatestFiniteMagnitude)
        let minHeight: CGFloat
        switch phase {
        case .menu where isStandaloneSession && isComposingFollowUp: minHeight = 124
        case .menu, .working: minHeight = isStandaloneSession ? 64 : 180
        case .review where !reviewModes.isEmpty: minHeight = isStandaloneSession ? 124 : 180
        default: minHeight = 64
        }
        window.maxSize = available
        window.minSize = phase == .launcher ? .zero : NSSize(width: min(320, available.width), height: min(minHeight, available.height))
    }

    private func setFrame(_ proposed: NSRect, on window: NSWindow, within screen: NSScreen?) {
        var frame = proposed
        if let bounds = screen?.visibleFrame {
            frame.size.width = min(frame.width, bounds.width)
            frame.size.height = min(frame.height, bounds.height)
            frame.origin.x = min(max(frame.minX, bounds.minX), bounds.maxX - frame.width)
            frame.origin.y = min(max(frame.minY, bounds.minY), bounds.maxY - frame.height)
        }
        if window.frame != frame { window.setFrame(frame, display: true) }
    }

    func windowWillStartLiveResize(_ notification: Notification) {
        guard let panel else { return }
        userSize = panel.frame.size
        updateSizeLimits(panel, on: panel.screen)
    }

    func windowWillMove(_ notification: Notification) {
        if phase != .launcher { userMoved = true }
    }

    func windowDidResignKey(_ notification: Notification) {
        if !writing, localDraft == nil, !reviewingCopilotMemory { chromeTarget?.sourceLost() }
    }

    func windowWillClose(_ notification: Notification) {
        hide()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        localDraft?.refreshContext()
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        guard let panel, userSize != nil else { return }
        setFrame(panel.frame, on: panel, within: panel.screen)
        userSize = panel.frame.size
    }

    func windowDidChangeScreen(_ notification: Notification) {
        guard let panel, let screen = panel.screen else { return }
        updateSizeLimits(panel, on: screen)
        if panel.frame.width > panel.maxSize.width || panel.frame.height > panel.maxSize.height {
            setFrame(panel.frame, on: panel, within: screen)
        }
    }

    static func screenRect(for quartz: CGRect?) -> NSRect {
        if let quartz, !quartz.isEmpty, let primary = NSScreen.screens.first {
            return CGRect(x: quartz.minX, y: primary.frame.maxY - quartz.maxY, width: quartz.width, height: quartz.height)
        }
        return CGRect(origin: NSEvent.mouseLocation, size: .zero)
    }

    static func origin(for size: CGSize, near anchor: CGRect, within visible: CGRect) -> CGPoint {
        let bounds = visible.insetBy(dx: 4, dy: 4)
        let below = anchor.minY - size.height - 4
        let y = below >= bounds.minY ? below : anchor.maxY + 4
        return CGPoint(x: max(bounds.minX, min(anchor.minX, bounds.maxX - size.width)),
                       y: max(bounds.minY, min(y, bounds.maxY - size.height)))
    }
}
