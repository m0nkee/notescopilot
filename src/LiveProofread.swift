import AppKit
import Carbon
import Combine
import SwiftUI

final class ProofreadPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    static func make() -> ProofreadPanel {
        let panel = ProofreadPanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        return panel
    }
}

private final class ProofreadUnderlineView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.systemRed.withAlphaComponent(0.85).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 1, yRadius: 1).fill()
        ProofreadTrace.record("paint", "underline-draw")
    }
}

@MainActor
final class LiveProofreadController: ObservableObject {
    static let shared = LiveProofreadController()
    private let defaults: UserDefaults
    private let engine: LocalProofreader
    private let clock: () -> TimeInterval
    private var store: ProofreadFeedbackStore? { injectedStore ?? ProofreadFeedbackStore.standard }
    private let injectedStore: ProofreadFeedbackStore?
    private struct Suggestion {
        var id = UUID()
        let edit: ProofreadEdit
        let snapshot: ProofreadSnapshot
    }
    private enum Card: Equatable { case inline(UUID, CGRect), summary, more(UUID) }

    private var revision = 0
    private var job: Task<Void, Never>?, warm: Task<Void, Never>?, idle: Task<Void, Never>?
    private var reconciliation: Task<Void, Never>?, hoverExit: Task<Void, Never>?
    private var notification: NSObjectProtocol?, prefs: NSObjectProtocol?, inputSource: NSObjectProtocol?
    private var observer: AXObserver?, host: ProofreadHost?, observedField: AXUIElement?
    private var monitor: Any?, poll: Timer?, pressure: DispatchSourceMemoryPressure?
    private var preferenceSignature = "", layoutAfter = TimeInterval.zero
    private var schedule = ProofreadReconciliation()
    private var changes = ProofreadTextChanges()
    private var pendingAnalysis = ProofreadPendingAnalysis()
    private var notesInput = ProofreadNotesInput()
    private struct NotesMenu {
        let element: AXUIElement
        let opened: TimeInterval
        var closes: TimeInterval?
        var pressedItem: AXUIElement?
    }
    private var notesMenu: NotesMenu?
    private var lastSample: ProofreadTextSample?
    private let browserAccess = BrowserSelectionAccess()
    private var checkStatus = ProofreadCheckStatus()
    private var checkDeadline: Task<Void, Never>?
    private var modelObserver: AnyCancellable?
    private var modelIssue: String?
    @Published private(set) var modelAvailability = ProofreadModelAvailability.preparing
    @Published private(set) var modelDownloadProgress: Double?
    private var trackedApp: NSRunningApplication?, trackedTrust = false
    private let chromeOwnership = ChromeFieldFallback<ProofreadHost>(matches: { $0.same(as: $1) })
    private var statusEditor: ProofreadEditorFocus?
    private var statusPlacementUnavailable = false
    private var sentenceRequest: SentenceRequest?
    private lazy var statusPanel: ProofreadStatusPanel = ProofreadStatusPanel(
        toggle: { [weak self] in self?.toggleCheckDetails() }, perform: { [weak self] action, target in
            guard let self else { return }
            self.statusPanel.closeDetails()
            if action == .retry {
                ProofreadTrace.record("manual-sentence", "edge action")
                if let target { _ = self.requestSentence(at: target) }
                else { ProofreadTrace.record("manual-sentence", "edge no-target") }
            } else {
                self.performCheckAction(action, for: self.trackedApp)
            }
        }
    )
    private var enabled = false, pressureLimited = false, criticalPressure = false
    private var warmID = 0
    private var pressureSequence = 0
    private var pressureUpdate: Task<Void, Never>?
    private var modelUnload: Task<Void, Never>?
    private var suggestions: [Suggestion] = []
    private var geometry: [UUID: ProofreadGeometry] = [:]
    private var markPanels: [ProofreadPanel] = []
    private var card: Card?
    private var cardVersion = 0
    private var keyboardSelection = ProofreadKeyboardSelection()
    private var hoveredAt: CGPoint?
    private var keepInlineForSelection = false
    private var confirmation = ProofreadConfirmation()
    private var hostInteraction = 0
    private var undoHistory: [(item: Suggestion, after: ProofreadSnapshot, formatting: NSDictionary)] = []
    private var undo: (item: Suggestion, after: ProofreadSnapshot, formatting: NSDictionary)? { undoHistory.last }
    private let overlay = ProofreadPanel.make()
    private let summaryButton = ProofreadPanel.make()
    private let undoPanel = ProofreadPanel.make()
    @Published private(set) var inputEvent: ProofreadInputEvent?
    @Published private(set) var status = ProofreadCheckPhase.disabled.title
    @Published private(set) var modelStatus = L10n.text("Local model is unloaded")
    @Published private(set) var reviewerStatus = L10n.text("Qwen review is off")
    @Published private(set) var assessment = ""
    var openCheckSettings: (() -> Void)?
    private(set) var analyses = 0
    var overlayWindow: NSWindow? { overlay.isVisible ? overlay : nil }

    init(defaults: UserDefaults = .standard, engine: LocalProofreader = .shared, store: ProofreadFeedbackStore? = nil,
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.defaults = defaults
        self.engine = engine
        self.clock = clock
        injectedStore = store
        overlay.backgroundColor = .windowBackgroundColor
        overlay.hasShadow = true
        overlay.setAccessibilityLabel(L10n.text("Local proofreading suggestions"))
        summaryButton.backgroundColor = .clear
        summaryButton.setAccessibilityLabel(L10n.text("Local proofreading"))
        undoPanel.backgroundColor = .windowBackgroundColor
        undoPanel.hasShadow = true
        undoPanel.setAccessibilityLabel(L10n.text("Undo local correction"))
    }

    private func scope(for app: NSRunningApplication?) -> String? {
        app.map(ProofreadHost.identity)
    }

    private func mayInspect(_ app: NSRunningApplication) -> Bool {
        guard let id = scope(for: app) else { return false }
        return (ProofreadPreferences.allows(id, in: defaults) || ProofreadPreferences.showsStatus(in: defaults)) && AXIsProcessTrusted() &&
            !IsSecureEventInputEnabled() && SelectionScope.passesAppList(id, in: defaults) &&
            !SelectionAIPanel.shared.isShowingWritingPanel
    }

    private func checkGate(for app: NSRunningApplication?) -> ProofreadCheckPhase? {
        guard let id = scope(for: app) else { return .unreadable }
        guard SelectionScope.passesAppList(id, in: defaults) else { return .privacy }
        if let reason = ProofreadPreferences.denial(id, in: defaults) { return ProofreadCheckPhase(pause: reason) }
        guard AXIsProcessTrusted() else { return .permissions }
        guard !IsSecureEventInputEnabled() else { return .secureInput }
        return nil
    }

    func checkReport(for app: NSRunningApplication?, revalidate: Bool = false, duringStatusMenu: Bool = false) -> ProofreadCheckReport {
        if let gate = checkGate(for: app) { return ProofreadCheckReport(phase: gate) }
        let process = app?.processIdentifier
        let foreground = NSWorkspace.shared.frontmostApplication
        guard let process, process == trackedApp?.processIdentifier,
              process == foreground?.processIdentifier || (duringStatusMenu && !revalidate && isTransientMenuFocus(foreground)),
              !SelectionAIPanel.shared.isShowingWritingPanel else { return ProofreadCheckReport(phase: .unreadable) }
        if let host, checkStatus.binding?.process == process {
            if host.isNotesObservation, notesInput.hasPendingChange,
               [.checked, .checking, .ignored].contains(checkStatus.current?.phase) {
                return ProofreadCheckReport(phase: .unverified)
            }
            if revalidate, let phase = checkStatus.current?.phase, [.checked, .checking, .ignored].contains(phase) {
                var pause: ProofreadInputPause?
                guard host.same(as: ProofreadHost.focused(host.app, onPause: { pause = $0 }, canRead: { allowed(host) })),
                      let sample = lastSample else {
                    clearField()
                    if let pause { reportPause(pause) }
                    return ProofreadCheckReport(phase: pause.flatMap(ProofreadCheckPhase.init(pause:)) ?? .unverified)
                }
                let state = host.compositionState(canRead: { allowed(host) })
                guard state == .committed else {
                    pauseForComposition(state)
                    return ProofreadCheckReport(phase: checkStatus.interruption ?? .compositionUnknown)
                }
                let observed = host.textSample(onPause: { pause = $0 }, canRead: { allowed(host) })
                guard (host.isNotesObservation ? observed == sample : observed?.sameText(as: sample) == true),
                      host.compositionState(canRead: { allowed(host) }) == .committed else {
                    rejectStaleSample(in: host, pause: pause)
                    return ProofreadCheckReport(phase: pause.flatMap(ProofreadCheckPhase.init(pause:)) ?? .unverified)
                }
            }
        } else {
            if let app, let phase = checkStatus.interruption, [.safariFieldAdapter, .safariFieldHandoff].contains(phase) {
                // The cached pause outlives the host cleared during handoff.
                // Re-read structural identity before attributing it to this field.
                let pid = app.processIdentifier
                guard chromeOwnership.browserReservesEditor(pid: pid),
                      let focused = ProofreadHost.focused(app, canRead: { mayInspect(app) }),
                      usesSafariFieldOwnership(focused) else { return ProofreadCheckReport(phase: .waiting) }
                return ProofreadCheckReport(phase: ProofreadCheckPhase(pause: safariOwnershipPause(focused)) ?? .waiting)
            }
            return ProofreadCheckReport(phase: checkStatus.interruption ?? .unreadable)
        }
        let record = checkStatus.current
        var phase = record?.phase ?? checkStatus.interruption ?? .waiting
        let followUp = phase == .notesModelRetry
        if criticalPressure { phase = .memoryPressure }
        else if [.waiting, .settling, .checking, .unverified, .modelUnavailable, .notesModelRetry].contains(phase),
                let model = modelAvailability.checkPhase {
            phase = model
        }
        return ProofreadCheckReport(phase: phase, record: record, previous: checkStatus.previous,
                                    placementUnavailable: statusPlacementUnavailable, downloadProgress: modelDownloadProgress,
                                    modelIssue: modelIssue, manualModelFollowUp: followUp)
    }

    func diagnostic(for app: NSRunningApplication?) -> String {
        let report = checkReport(for: app, revalidate: true)
        return [report.title, report.details].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    func checkAction(for report: ProofreadCheckReport, in app: NSRunningApplication?) -> ProofreadCheckAction? {
        switch report.phase {
        case .permissions: return .permissions
        case .paused: return .resume
        case .outsideScope: return app != nil ? .enableInApp : .settings
        case .disabled, .privacy, .modelUnavailable: return .settings
        case .checked:
            return report.record.map { $0.suggestions > $0.dismissed } == true && !suggestions.isEmpty ? .suggestions : .retry
        case .ignored, .noEligibleSentence: return .retry
        case .unverified where !suggestions.isEmpty: return .suggestions
        case .unreadable where inputEvent == .paused(.textUnavailable) && host?.isNotesObservation != true: return .checkSelection
        default: return report.phase.allowsSentenceCheck ? .retry : nil
        }
    }

    func performCheckAction(_ action: ProofreadCheckAction, for app: NSRunningApplication?) {
        switch action {
        case .permissions: NotesBridge.shared.openAccessibilityPrefs()
        case .settings: openCheckSettings?()
        case .resume:
            defaults.set(false, forKey: SelectionScope.pausedKey)
            configure()
        case .enableInApp:
            guard let id = scope(for: app), SelectionScope.passesAppList(id, in: defaults) else { return }
            defaults.set(Array(Set(ProofreadPreferences.apps(defaults) + [id])).sorted(), forKey: ProofreadPreferences.hosts)
            configure()
        case .suggestions:
            guard let app, app.processIdentifier == host?.app.processIdentifier else { return }
            showSummary()
        case .retry:
            _ = retryCurrentSentence(for: app)
        case .checkSelection:
            guard let host, host.app.processIdentifier == app?.processIdentifier else { return }
            checkSelection(in: host)
        }
    }

    struct SentenceTarget {
        let host: ProofreadHost
        let binding: ProofreadCheckBinding
        let revision: Int
    }

    struct SentenceRequest {
        let id = UUID()
        let target: SentenceTarget
        let deadline: TimeInterval
        let deadlineState: ProofreadSentenceDeadline
        let viaMenu: Bool
    }

    func prepareSentenceRequest(_ target: SentenceTarget, viaMenu: Bool = true) -> SentenceRequest? {
        guard ownsSentenceTarget(target), sentenceRequest == nil else { return nil }
        if !target.host.isNotesObservation,
           !checkReport(for: target.host.app).phase.allowsSentenceCheck { return nil }
        let deadline = clock() + 0.4
        let request = SentenceRequest(target: target, deadline: deadline,
                                      deadlineState: ProofreadSentenceDeadline(deadline: deadline), viaMenu: viaMenu)
        sentenceRequest = request
        return request
    }

    func finishSentenceRequest(_ request: SentenceRequest) {
        guard sentenceRequest?.id == request.id else { return }
        sentenceRequest = nil
        deferReconciliation(by: 0)
    }

    func sentenceTarget(for app: NSRunningApplication?, verifyFocus: Bool = false) -> SentenceTarget? {
        guard let app, let host, app.processIdentifier == host.app.processIdentifier,
              let binding = checkStatus.binding else { return nil }
        if verifyFocus {
            let front = NSWorkspace.shared.frontmostApplication
            if front?.processIdentifier == app.processIdentifier {
                guard allowed(host) else { return nil }
                // The status menu can trigger a brief AX handoff. For Notes
                // revalidate the existing binding after the menu closes.
                if !host.isNotesObservation {
                    guard host.same(as: ProofreadHost.focused(app, canRead: { allowed(host) })) else { return nil }
                }
            } else {
                guard isTransientMenuFocus(front), !host.isNotesObservation || host.notesDocument != nil else { return nil }
            }
        }
        return SentenceTarget(host: host, binding: binding, revision: revision)
    }

    private func ownsSentenceTarget(_ target: SentenceTarget) -> Bool {
        checkStatus.binding == target.binding && revision == target.revision && target.host.same(as: host)
    }

    private func isTransientMenuFocus(_ app: NSRunningApplication?) -> Bool {
        app == nil || app?.processIdentifier == ProcessInfo.processInfo.processIdentifier ||
            ["com.apple.systemuiserver", "com.apple.controlcenter"].contains(app?.bundleIdentifier ?? "")
    }

    func runSentenceRequest(_ request: SentenceRequest) async {
        // The menu delegate calls this after closing its menu. A cold edge
        // action also uses the request lifetime, with no focus-gap allowance.
        defer { finishSentenceRequest(request) }
        let target = request.target
        let host = target.host
        let entry = request.viaMenu ? "menu" : "edge"
        var deadlineState = request.deadlineState
        func currentRequest() -> Bool {
            !Task.isCancelled && sentenceRequest?.id == request.id && ownsSentenceTarget(target) &&
                clock() < request.deadline
        }
        func canVerify() -> Bool { currentRequest() && allowed(host) }
        var waitingForModel = false
        while currentRequest() {
            let front = NSWorkspace.shared.frontmostApplication
            if front?.processIdentifier == host.app.processIdentifier {
                guard canVerify(), job == nil, confirmation.applying == nil else {
                    ProofreadTrace.record("manual-sentence", "\(entry) blocked phase=\(checkReport(for: host.app).phase.rawValue)")
                    return
                }
                if !host.isNotesObservation {
                    guard checkReport(for: host.app).phase.allowsSentenceCheck else { return }
                    _ = retryCurrentSentence(at: target, deadline: request.deadline, retainedRequest: currentRequest)
                    return
                }
                var pause: ProofreadInputPause?
                guard let result = host.notesMenuFocus(endingBy: request.deadline, onPause: { pause = $0 },
                                                       canRead: canVerify) else {
                    if ownsSentenceTarget(target) { reportManualNotesStop(pause ?? .focusUnavailable) }
                    return
                }
                if result == .confirmed {
                    if modelAvailability == .ready {
                        guard deadlineState.modelReady(at: clock()),
                              deadlineState.authorizeBodyRead(at: clock()) else {
                            if deadlineState.state == .expired, ownsSentenceTarget(target) {
                                reportManualNotesStop(.notesModelRetry)
                            }
                            return
                        }
                        _ = retryCurrentSentence(at: target, deadline: request.deadline, retainedRequest: currentRequest)
                        return
                    }
                    guard mayPrepareModel else { return }
                    if waitingForModel, warm == nil {
                        if ownsSentenceTarget(target) { reportManualNotesStop(.modelUnavailable) }
                        return
                    }
                }
                let composition = host.compositionState(canRead: canVerify)
                guard currentRequest() else { break }
                guard allowed(host) else { reportManualNotesStop(.focusUnavailable); return }
                guard composition == .committed else {
                    if ownsSentenceTarget(target) {
                        reportManualNotesStop(composition == .composing ? .compositionActive : .compositionUnverifiable)
                    }
                    return
                }
                if result == .pending {
                    guard request.viaMenu, !waitingForModel else { reportManualNotesStop(.focusUnavailable); return }
                    ProofreadTrace.record("menu-sentence", "notes-focus-pending")
                } else if !waitingForModel {
                    guard canVerify() else { break }
                    ProofreadTrace.record("manual-sentence", "local model requested")
                    prepareModel(localOnly: true)
                    waitingForModel = true
                    // A field with no document reference cannot authorize a
                    // delayed body read after model preparation.
                    if host.notesDocument == nil { reportManualNotesStop(.notesModelRetry); return }
                }
            } else if !request.viaMenu || waitingForModel || !isTransientMenuFocus(front) ||
                        host.isNotesObservation && host.notesDocument == nil {
                if host.isNotesObservation, ownsSentenceTarget(target) { reportManualNotesStop(.focusUnavailable) }
                return
            }
            let remaining = request.deadline - clock()
            guard remaining > 0 else { break }
            do { try await Task.sleep(nanoseconds: UInt64(min(remaining, 0.020) * 1_000_000_000)) }
            catch { return }
        }
        if host.isNotesObservation {
            ProofreadTrace.record("manual-sentence", "\(entry) ended owned=\(ownsSentenceTarget(target))")
            if !Task.isCancelled, ownsSentenceTarget(target), deadlineState.expire(at: clock()) || clock() >= request.deadline {
                reportManualNotesStop(waitingForModel ? .notesModelRetry : .editorTimedOut)
            }
        }
    }

    func retryCurrentSentence(for app: NSRunningApplication?) -> Bool {
        guard let target = sentenceTarget(for: app) else { return false }
        return requestSentence(at: target)
    }

    private func requestSentence(at target: SentenceTarget) -> Bool {
        guard sentenceRequest == nil else {
            ProofreadTrace.record("manual-sentence", "duplicate request")
            return false
        }
        if target.host.isNotesObservation, modelAvailability != .ready {
            guard let request = prepareSentenceRequest(target, viaMenu: false) else {
                ProofreadTrace.record("manual-sentence", "edge target invalid")
                return false
            }
            Task { await runSentenceRequest(request) }
            return true
        }
        return retryCurrentSentence(at: target)
    }

    private func retryCurrentSentence(at target: SentenceTarget, deadline: TimeInterval? = nil,
                                      retainedRequest: () -> Bool = { true }) -> Bool {
        let host = target.host
        let deadline = deadline ?? (host.isNotesObservation ? clock() + 0.4 : nil)
        func permitted() -> Bool {
            retainedRequest() && ownsSentenceTarget(target) && allowed(host) &&
                (deadline.map { clock() < $0 } ?? true)
        }
        var pause: ProofreadInputPause?
        guard permitted(), !criticalPressure, modelAvailability == .ready,
              confirmation.applying == nil, job == nil else {
            ProofreadTrace.record("manual-sentence", "start rejected owned=\(ownsSentenceTarget(target)) phase=\(checkReport(for: host.app).phase.rawValue)")
            return false
        }
        if !host.isNotesObservation {
            guard host.same(as: ProofreadHost.focused(host.app, onPause: { pause = $0 }, canRead: permitted)) else {
                if retainedRequest(), ownsSentenceTarget(target) { rejectStaleSample(in: host, pause: pause) }
                return false
            }
            let state = host.compositionState(canRead: permitted)
            guard state == .committed else {
                if retainedRequest(), ownsSentenceTarget(target) { pauseForComposition(state) }
                return false
            }
        }
        ProofreadTrace.record("manual-sentence", "snapshot begin")
        guard let sample = host.textSample(endingBy: deadline, onPause: { pause = $0 }, canRead: permitted),
              permitted(), host.isNotesObservation || host.compositionState(canRead: permitted) == .committed else {
            if host.isNotesObservation, ownsSentenceTarget(target) { reportManualNotesStop(pause ?? .focusUnavailable) }
            else if retainedRequest(), ownsSentenceTarget(target) { rejectStaleSample(in: host, pause: pause) }
            return false
        }
        ProofreadTrace.record("manual-sentence", "snapshot verified")
        if !host.isNotesObservation, let baseline = lastSample,
           !sample.sameText(as: baseline) || checkStatus.current?.phase == .settling {
            deferReconciliation(by: ProofreadReconciliation.notificationDelay)
            return true
        }
        let outstanding = host.isNotesObservation ? nil : pendingAnalysis.matching(sample)
        let range = outstanding?.range ?? NSRange(location: sample.cursor, length: 0)
        let request = outstanding ?? ProofreadAnalysisRequest(sample: sample, range: range, excluded: changes.untrustedRanges)
        invalidate(reason: nil)
        changes.reset(to: sample)
        lastSample = sample
        if host.isNotesObservation {
            pendingAnalysis.clear()
            notesInput.reset(to: .init(selection: NSRange(location: sample.cursor, length: sample.selectionLength ?? 0),
                                       length: sample.length))
            notesMenu = nil
        }
        checkStatus.newVersion()
        checkStatus.setRange(range)
        check(request, in: host, onlyCurrentSentence: outstanding == nil)
        deferReconciliation(by: 0)
        return true
    }

    private func reportManualNotesStop(_ reason: ProofreadInputPause) {
        let phase: ProofreadCheckPhase
        switch reason {
        case .focusUnavailable, .noEditableField: phase = .notesFocusUnverified
        case .textUnavailable: phase = .notesSentenceUnreadable
        default: phase = ProofreadCheckPhase(pause: reason) ?? .unreadable
        }
        reportManualNotesStop(phase)
    }

    private func reportManualNotesStop(_ phase: ProofreadCheckPhase) {
        ProofreadTrace.record("manual-sentence", "stopped phase=\(phase.rawValue)")
        resetNotesSession(reason: phase)
        status = (phase == .notesModelRetry ? modelAvailability.checkPhase ?? phase : phase).title
        deferReconciliation(by: 0)
    }

    func updateCheckModelAvailability(_ availability: ProofreadModelAvailability, downloadProgress: Double? = nil,
                                      issue: String? = nil) {
        let changed = availability != modelAvailability
        let wasReady = modelAvailability == .ready
        let status = issue ?? availability.checkPhase?.title
            ?? L10n.text(pressureLimited ? "MacBERT · Reduced memory" : "MacBERT · Ready offline")
        let progress = availability == .downloading
            ? downloadProgress.flatMap { $0.isFinite ? min(1, max(0, $0)) : nil } : nil
        guard changed || progress != modelDownloadProgress || status != modelStatus else { return }
        modelAvailability = availability
        if checkStatus.interruption == .notesModelRetry {
            self.status = (availability.checkPhase ?? .notesModelRetry).title
        }
        modelStatus = status
        modelDownloadProgress = progress
        modelIssue = issue
        if changed, wasReady { invalidate(reason: .unverified) }
        if changed, availability == .ready,
           checkStatus.interruption == .unverified || checkStatus.current?.phase == .modelUnavailable {
            if let sample = lastSample, let request = pendingAnalysis.matching(sample) {
                checkStatus.newVersion()
                checkStatus.setRange(request.range)
            } else if checkStatus.current?.phase == .modelUnavailable {
                checkStatus.interrupt(.unverified)
            }
        }
        deferReconciliation(by: 0)
    }

    private func resourcePhaseChanged(_ phase: ProofreadModelPhase) {
        guard mayPrepareModel else { return }
        switch phase {
        case .available where modelAvailability == .ready: return
        case .downloading:
            updateCheckModelAvailability(.downloading, downloadProgress: phase.downloadProgress)
        case .failed, .missing:
            updateCheckModelAvailability(.unavailable, issue: phase.message)
        default:
            updateCheckModelAvailability(ProofreadModelAvailability(resourcePhase: phase))
        }
    }

    private func refreshCheckLayout(for editor: ProofreadEditorFocus, composition: ProofreadComposition) {
        let chromeCompositionUnknown = composition == .unknown &&
            ProofreadFieldPolicy.usesChromeFieldAdapter(bundleID: ProofreadHost.identity(editor.app), webArea: editor.page != nil)
        guard (composition == .committed || chromeCompositionUnknown),
              ProcessInfo.processInfo.systemUptime >= layoutAfter else {
            statusPanel.hide()
            return
        }
        guard let frames = editor.frames(), !frames.viewport.isEmpty, !frames.viewport.isInfinite else {
            statusPanel.hide()
            statusPlacementUnavailable = true
            return
        }
        if editor.app.bundleIdentifier == NotesBridge.notesBundleID {
            var pause: ProofreadInputPause?
            let readDocument = ProofreadPreferences.allows(NotesBridge.notesBundleID, in: defaults)
            guard editor.same(as: ProofreadHost.focusedEditor(editor.app, checkNotesDocument: readDocument,
                        onPause: { pause = $0 }, canRead: { mayInspect(editor.app) })) else {
                rejectFocusedEditor(pause ?? .focusUnavailable)
                return
            }
        }
        statusPlacementUnavailable = false
        let report = checkReport(for: editor.app)
        let action = checkAction(for: report, in: editor.app)
        let target = action == .retry ? sentenceTarget(for: editor.app) : nil
        statusPlacementUnavailable = !statusPanel.render(report, action: action, sentenceTarget: target,
            editor: SelectionAIPanel.screenRect(for: frames.viewport), window: SelectionAIPanel.screenRect(for: frames.window))
    }

    private func toggleCheckDetails() {
        closeCard()
        statusPanel.toggleDetails()
        deferReconciliation(by: 0)
    }
    func start() {
        guard prefs == nil else { return }
        prefs = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.configure() }
        }
        modelObserver = ProofreadModelDelivery.shared.$phase.sink { [weak self] phase in
            MainActor.assumeIsolated { self?.resourcePhaseChanged(phase) }
        }
        configure()
        let timer = Timer(timeInterval: 0.28, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconcile() }
        }
        RunLoop.main.add(timer, forMode: .common)
        poll = timer
    }
    private func configure() {
        let on = defaults.bool(forKey: ProofreadPreferences.enabled), review = defaults.bool(forKey: ProofreadPreferences.review)
        let signature = "\(on):\(review):\(ProofreadPreferences.scope(defaults)):\(ProofreadPreferences.apps(defaults)):" +
            "\(ProofreadPreferences.showsStatus(in: defaults)):\(SelectionScope.isPaused(in: defaults)):" +
            "\(SelectionScope.privacyMode(in: defaults)):\(SelectionScope.privacyApps(in: defaults))"
        guard signature != preferenceSignature else { return }
        preferenceSignature = signature
        detach(); clearMonitors()
        enabled = on
        ProofreadTrace.record("preferences", "enabled=\(on) selected-host-count=\(ProofreadPreferences.apps(defaults).count)")
        if on || ProofreadPreferences.showsStatus(in: defaults) {
            notification = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.attach() } }
            inputSource = DistributedNotificationCenter.default().addObserver(
                forName: .init(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil, queue: .main
            ) { [weak self] _ in MainActor.assumeIsolated {
                guard let self else { return }
                self.noteHostInteraction()
                if self.host?.isNotesObservation == true { self.resetNotesSession() }
                else { self.suspendObservation() }
                self.deferReconciliation(by: 0.12)
            } }
            monitor = NSEvent.addGlobalMonitorForEvents(matching: [.scrollWheel, .mouseMoved, .leftMouseDragged,
                                                                   .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
                MainActor.assumeIsolated { self?.input(event) }
            }
        }
        if !on || !review { Task { await ProofreadReview.shared.stop() }; reviewerStatus = L10n.text("Qwen review is off") }
        if !ProofreadPreferences.isEffective(in: defaults) { suspendModel(reason: "preferences") }
        guard on else {
            reportPause(.disabled)
            browserAccess.update(for: nil); status = ProofreadCheckPhase.disabled.title
            attach()
            return
        }
        #if NC_APP
        KeywordListener.shared.startIfNeeded()
        #endif
        if review && !pressureLimited {
            reviewerStatus = L10n.text("Verifying local review weights")
            Task {
                await ProofreadReview.shared.prepare()
                let prepared = await ProofreadReview.shared.status
                if enabled, defaults.bool(forKey: ProofreadPreferences.review), !pressureLimited { reviewerStatus = prepared }
            }
        }
        let memory = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical, .normal], queue: .main)
        memory.setEventHandler { [weak self] in
            guard let self else { return }
            let flags = memory.data
            let mode: LocalProofreader.Pressure = flags.contains(.critical) ? .critical :
                flags.contains(.warning) ? .warning : .normal
            self.pressureSequence += 1
            let sequence = self.pressureSequence
            ProofreadTrace.record("model-pressure", "observed sequence=\(sequence) mode=\(mode) flags=\(flags.rawValue)")
            self.pressureLimited = mode != .normal
            self.criticalPressure = mode == .critical
            let previous = self.pressureUpdate
            self.pressureUpdate = Task { [engine = self.engine] in
                await previous?.value
                await engine.setPressure(mode, sequence: sequence)
            }
            if self.criticalPressure {
                if self.job != nil || !self.suggestions.isEmpty || self.undo != nil {
                    self.invalidate(reason: .memoryPressure)
                }
                self.reportPause(.memoryPressure)
                self.suspendModel(reason: "critical-pressure", message: ProofreadCheckPhase.memoryPressure.title)
            } else if self.modelAvailability == .ready {
                self.updateCheckModelAvailability(.ready)
            }
            if self.pressureLimited {
                Task { await ProofreadReview.shared.stop(); self.reviewerStatus = L10n.text("Qwen paused under memory pressure") }
            }
            self.deferReconciliation(by: 0)
        }
        memory.resume()
        pressure = memory
        attach()
    }

    private var mayPrepareModel: Bool {
        enabled && ProofreadPreferences.isEffective(in: defaults) && AXIsProcessTrusted() && !criticalPressure
    }

    func retryModel() {
        guard mayPrepareModel, warm == nil else { return }
        ProofreadModelDelivery.shared.allowRetry()
        prepareModel()
    }

    private func suspendModel(reason: String, message: String = L10n.text("Local model is unloaded")) {
        warmID &+= 1
        warm?.cancel(); warm = nil
        updateCheckModelAvailability(.preparing, issue: message)
        let previous = modelUnload
        modelUnload = Task { [engine] in
            await previous?.value
            await engine.unload(reason: reason)
        }
    }

    private func prepareModel(localOnly: Bool = false) {
        guard mayPrepareModel, warm == nil else { return }
        warmID += 1
        let token = warmID
        resourcePhaseChanged(ProofreadModelDelivery.shared.phase)
        warm = Task {
            defer { if token == warmID { warm = nil } }
            await modelUnload?.value
            await pressureUpdate?.value
            do {
                try Task.checkCancellation()
                if localOnly { try await engine.prepareLocal() }
                else { try await engine.warm() }
                guard token == warmID, mayPrepareModel, !Task.isCancelled else { return }
                updateCheckModelAvailability(.ready)
                if localOnly { ProofreadTrace.record("manual-sentence", "local model ready") }
            } catch {
                guard token == warmID, mayPrepareModel, !Task.isCancelled else { return }
                if case ProofreadFailure.memoryPressure = error {
                    updateCheckModelAvailability(.preparing, issue: ProofreadCheckPhase.memoryPressure.title)
                } else {
                    updateCheckModelAvailability(.unavailable, issue: error.localizedDescription)
                    if localOnly { ProofreadTrace.record("manual-sentence", "local model unavailable") }
                }
            }
        }
    }
    private func clearMonitors() {
        if let notification { NSWorkspace.shared.notificationCenter.removeObserver(notification) }
        if let monitor { NSEvent.removeMonitor(monitor) }
        if let inputSource { DistributedNotificationCenter.default().removeObserver(inputSource) }
        pressure?.setEventHandler {}; pressure?.cancel(); pressure = nil
        notification = nil; monitor = nil; inputSource = nil
    }
    func stop() {
        if let prefs { NotificationCenter.default.removeObserver(prefs) }
        prefs = nil; modelObserver = nil; enabled = false; preferenceSignature = ""
        poll?.invalidate(); poll = nil
        suspendModel(reason: "stopped"); idle?.cancel()
        detach(); clearMonitors(); browserAccess.update(for: nil)
        Task { await ProofreadReview.shared.stop() }
    }
    private func invalidate(reason: ProofreadCheckPhase? = .unverified) {
        revision &+= 1
        job?.cancel(); job = nil
        checkDeadline?.cancel(); checkDeadline = nil
        if let reason { checkStatus.interrupt(reason) }
        suggestions.removeAll(); geometry.removeAll(); undoHistory.removeAll()
        hideMarks(); summaryButton.orderOut(nil); undoPanel.orderOut(nil); closeCard()
    }

    private func detach() {
        hostInteraction &+= 1
        invalidate()
        if let observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes) }
        observer = nil; host = nil; observedField = nil
        chromeOwnership.release()
        trackedApp = nil; statusEditor = nil; statusPlacementUnavailable = false
        checkStatus.bind(nil); inputEvent = nil; statusPanel.hide()
        resetObservation()
    }

    private func resetObservation() {
        changes.reset(to: nil); lastSample = nil
        pendingAnalysis.clear()
        notesInput.reset()
        notesMenu = nil
        reconciliation?.cancel(); reconciliation = nil
        schedule = ProofreadReconciliation(); layoutAfter = 0
    }

    private func publishInput(_ event: ProofreadInputEvent, requestedRange: NSRange? = nil) {
        checkStatus.observeInput(event, requestedRange: requestedRange)
        if case .paused = event, inputEvent == event { return }
        inputEvent = event
        switch event {
        case .paused(let reason): ProofreadTrace.record("input-pause", reason.rawValue)
        case .committed(let length): ProofreadTrace.record("input-commit", "utf16-length=\(length)")
        }
    }

    private func reportPause(_ reason: ProofreadInputPause) { publishInput(.paused(reason)) }

    private func pauseForComposition(_ state: ProofreadComposition) {
        if state != .composing, host?.isNotesObservation == true { resetNotesSession() }
        suspendObservation(reason: state == .composing ? .composing : .compositionUnknown)
        reportPause(state == .composing ? .compositionActive : .compositionUnverifiable)
        status = L10n.text(state == .composing ? "Waiting for the input method to commit." :
            "The input method’s composition state is unavailable.")
    }

    private func attach() {
        detach()
        trackedApp = NSWorkspace.shared.frontmostApplication.flatMap { FrontmostTracker.isHost($0) ? $0 : nil }
        trackedTrust = AXIsProcessTrusted()
        guard trackedTrust else {
            if warm != nil || modelAvailability == .ready { suspendModel(reason: "permissions") }
            reportPause(.accessibilityUnavailable)
            ProofreadTrace.record("attach", "accessibility-unavailable")
            browserAccess.update(for: nil)
            status = L10n.text("Accessibility permission is required."); return
        }
        guard let app = trackedApp, let id = scope(for: app),
              SelectionScope.passesAppList(id, in: defaults),
              ProofreadPreferences.allows(id, in: defaults) || ProofreadPreferences.showsStatus(in: defaults) else {
            if let id = scope(for: trackedApp), let reason = ProofreadPreferences.denial(id, in: defaults) {
                reportPause(reason)
            }
            ProofreadTrace.record("attach", "app-outside-enabled-scope")
            browserAccess.update(for: nil); status = L10n.text("Live proofreading is paused or excluded here."); return
        }
        if !IsSecureEventInputEnabled() { browserAccess.update(for: app) }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.12)
        var created: AXObserver?
        let callback: AXObserverCallback = { _, node, name, ref in
            guard let ref else { return }
            let controller = Unmanaged<LiveProofreadController>.fromOpaque(ref).takeUnretainedValue()
            MainActor.assumeIsolated { controller.changed(node, name as String) }
        }
        let observerStatus = AXObserverCreate(app.processIdentifier, callback, &created)
        ProofreadTrace.record("attach", "\(id) observer-status=\(observerStatus.rawValue)")
        if observerStatus == .success, let created {
            observer = created
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .commonModes)
            _ = watch(element, kAXFocusedUIElementChangedNotification)
            _ = watch(element, kAXFocusedWindowChangedNotification)
            if id == NotesBridge.notesBundleID {
                for name in [kAXSelectedChildrenChangedNotification, kAXMenuOpenedNotification,
                             kAXMenuClosedNotification, kAXMenuItemSelectedNotification] {
                    _ = watch(element, name)
                }
            }
        }
        reconcile()
    }
    private func watch(_ element: AXUIElement, _ name: String) -> Bool {
        guard let observer else { return false }
        let result = AXObserverAddNotification(observer, element, name as CFString, Unmanaged.passUnretained(self).toOpaque())
        ProofreadTrace.record("ax-watch", "\(name) status=\(result.rawValue)")
        return result == .success || result == .notificationAlreadyRegistered
    }
    private var fieldNotifications: [String] {
        [kAXValueChangedNotification, kAXSelectedTextChangedNotification, kAXUIElementDestroyedNotification, kAXLayoutChangedNotification]
    }

    private var windowNotifications: [String] { [kAXMovedNotification, kAXResizedNotification, kAXLayoutChangedNotification] }

    private func windowNotifications(for host: ProofreadHost) -> [String] {
        guard host.isNotesObservation else { return windowNotifications }
        return windowNotifications + [kAXTitleChangedNotification, kAXWindowMiniaturizedNotification, kAXUIElementDestroyedNotification]
    }

    private func bindField(_ live: ProofreadHost) {
        clearField()
        observedField = live.field
        fieldNotifications.forEach { _ = watch(live.field, $0) }
        windowNotifications(for: live).forEach { _ = watch(live.window, $0) }
        host = live
        checkStatus.bind(ProofreadCheckBinding(process: live.app.processIdentifier))
    }

    private func seedObservation(in host: ProofreadHost) {
        changes.reset(to: nil)
        lastSample = nil
        let state = host.composition
        guard state == .committed, let sample = host.textSample(canRead: { allowed(host) }),
              host.composition == .committed else { return }
        if changes.observe(sample, composition: state) == .unchanged {
            lastSample = sample
        }
    }

    private func clearField() {
        hostInteraction &+= 1
        invalidate(); resetObservation()
        if let observer, let observedField {
            for name in fieldNotifications {
                AXObserverRemoveNotification(observer, observedField, name as CFString)
            }
        }
        if let observer, let host {
            for name in windowNotifications(for: host) { AXObserverRemoveNotification(observer, host.window, name as CFString) }
        }
        host = nil; observedField = nil
        checkStatus.bind(nil); inputEvent = nil; statusPanel.hide()
    }

    private func input(_ event: NSEvent) {
        guard host != nil || statusEditor != nil else { return }
        if host?.isNotesObservation == true, [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type) {
            if notesMenu == nil {
                notesInput.reset(to: notesInput.baseline)
                invalidate()
                statusPanel.hide()
            }
            deferReconciliation(by: ProofreadReconciliation.notificationDelay)
            return
        }
        switch event.type {
        case .scrollWheel:
            noteHostInteraction()
            deferLayout()
        case .leftMouseDragged:
            noteHostInteraction()
            statusPanel.hide()
        case .mouseMoved:
            updateHover()
        case .leftMouseDown:
            noteHostInteraction()
            if case .inline(_, let rect) = card, markContainsPointer(rect, at: event.locationInWindow) {
                keepInlineForSelection = true
                hoverExit?.cancel(); hoverExit = nil
            } else if case .inline = card {
                closeCard()
            }
            statusPanel.hide()
            deferReconciliation(by: ProofreadReconciliation.notificationDelay)
        default:
            noteHostInteraction()
            closeCard()
            statusPanel.hide()
            deferReconciliation(by: ProofreadReconciliation.notificationDelay)
        }
    }

    func noteHostInteraction() {
        if confirmation.applying != nil {
            hostInteraction &+= 1
        }
    }

    func noteNotesMenuPress(_ event: CGEvent) {
        guard let host, host.isNotesObservation, let menu = notesMenu, menu.closes == nil,
              event.type == .leftMouseDown, allowed(host) else { return }
        let pid = event.getIntegerValueField(.eventTargetUnixProcessID)
        guard pid == 0 || pid == Int64(host.app.processIdentifier) else { return }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.05
        notesMenu?.pressedItem = ProofreadNotesAX.system.pressedMenuItem(at: event.location, in: menu.element,
            canRead: { allowed(host) && ProcessInfo.processInfo.systemUptime < deadline })
    }

    func noteNativeKey(_ event: CGEvent) {
        if let host, host.isNotesObservation {
            let pid = event.getIntegerValueField(.eventTargetUnixProcessID)
            guard (pid == 0 || pid == Int64(host.app.processIdentifier)), allowed(host) else { return }
            let key = event.getIntegerValueField(.keyboardEventKeycode)
            let flags = event.flags
            let layoutCharacter = flags.contains(.maskCommand)
                ? HostShortcutInputSource.characterInCurrentLayout(CGKeyCode(clamping: key),
                    keyboardType: UInt32(clamping: event.getIntegerValueField(.keyboardEventKeyboardType)))?.lowercased()
                : nil
            // Navigation, menu shortcuts, and focus changes can replace the
            // note occupying this AX field without creating a different view.
            let characterKey = (0...51).contains(key) && key != kVK_Tab
            let editing = !flags.contains(.maskControl) && (flags.contains(.maskCommand)
                ? !flags.contains(.maskAlternate) && !flags.contains(.maskShift) && ["v", "x"].contains(layoutCharacter ?? "")
                : characterKey || key == kVK_ANSI_KeypadEnter || key == kVK_ForwardDelete)
            if notesMenu == nil {
                if editing, host.notesDocument != nil, !notesInput.sawValueChange {
                    notesInput.establish(.key, at: ProcessInfo.processInfo.systemUptime)
                    invalidate(reason: .unverified)
                } else if !editing {
                    resetNotesSession()
                }
            }
            return
        }
        guard confirmation.applying == nil, !suggestions.isEmpty || undo != nil else { return }
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        // Navigation can supply the selection required by a live suggestion.
        if [53, 115, 116, 119, 121, 123, 124, 125, 126].contains(key) { return }
        if event.flags.contains(.maskCommand),
           let character = HostShortcutInputSource.characterInCurrentLayout(CGKeyCode(clamping: key),
               keyboardType: UInt32(clamping: event.getIntegerValueField(.keyboardEventKeyboardType)))?.lowercased(),
           ["a", "c"].contains(character) { return }
        invalidate(reason: nil)
    }

    private func deferLayout() {
        guard statusEditor != nil || !suggestions.isEmpty || undo != nil || summaryButton.isVisible else { return }
        layoutAfter = ProcessInfo.processInfo.systemUptime + 0.09
        statusPanel.hide()
        hideMarks(); geometry.removeAll(); summaryButton.orderOut(nil); undoPanel.orderOut(nil); closeCard()
        deferReconciliation(by: 0.09)
    }

    func routeKey(_ event: CGEvent) -> Bool {
        guard event.type == .keyDown, confirmation.applying == nil else { return false }
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        let targetPID = event.getIntegerValueField(.eventTargetUnixProcessID)
        if key == 53 { closeCard() }
        if key == 53 || key == 48 { statusPanel.closeDetails() }
        defer {
            if let app = trackedApp, key != 53, targetPID == 0 || targetPID == Int64(app.processIdentifier) {
                statusPanel.hide()
                deferReconciliation(by: ProofreadReconciliation.notificationDelay)
            }
        }
        guard InputFieldBridge.hasHostBoundWriteTransaction,
              ProofreadConfirmation.isPlainTab(event), case .inline = card,
              let item = keyboardSuggestion else { return false }
        let host = item.snapshot.host
        guard !host.isNotesObservation else { return false }
        guard ProofreadConfirmation.supportsTab(in: host.scope, hasWebArea: host.page != nil),
              targetPID == 0 || targetPID == Int64(host.app.processIdentifier),
              HostShortcutInputSource.current == .layout, let inputID = HostShortcutInputSource.currentID else { return false }
        let timeout: Float = 0.012
        let system = AXUIElementCreateSystemWide()
        guard AXUIElementSetMessagingTimeout(system, timeout) == .success else { return false }
        defer { AXUIElementSetMessagingTimeout(system, 0) }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.085
        let token = revision
        let version = cardVersion
        func sameLayout() -> Bool {
            HostShortcutInputSource.current == .layout && HostShortcutInputSource.currentID == inputID
        }
        func permitted() -> Bool {
            ProcessInfo.processInfo.systemUptime < deadline && cardVersion == version && current(token, host) && sameLayout()
        }
        guard permitted(), ResultWriteClaim.begin() else { return false }
        guard confirmation.claim(item.id), let prepared = item.snapshot.dispatchNative(item.edit,
                                                                                        timeout: timeout, permitted: permitted) else {
            confirmation.finish()
            ResultWriteClaim.end()
            return false
        }
        finishConfirmation(item, replacement: prepared, alreadyDispatched: true, isEventValid: sameLayout)
        return true
    }

    private var keyboardSuggestion: Suggestion? {
        guard overlay.isVisible else { return nil }
        switch card {
        case .inline(let id, _): return keepInlineForSelection || hoverContainsPointer() ? suggestion(id) : nil
        case .more(let id): return suggestion(id)
        case .summary:
            guard keyboardSelection.rows == suggestions.map(\.id) else { return nil }
            return keyboardSelection.selected.flatMap(suggestion)
        case nil: return nil
        }
    }

    var hasOpenSuggestionCard: Bool { overlay.isVisible && card != nil }

    func routeSuggestionListKey(row: Int?, in app: NSRunningApplication,
                                isEventValid: @escaping () -> Bool) -> Bool {
        guard confirmation.applying == nil else { return false }
        let rows = suggestions.map(\.id)
        let id: UUID?
        if let row {
            guard card == .summary, overlay.isVisible else { return false }
            id = keyboardSelection.row(at: row, in: rows)
        } else {
            id = rows.first
        }
        // Opening a list checks its binding without arming the first row.
        guard let id, let item = suggestion(id), canRouteKeyboard(for: item, in: app, isEventValid: isEventValid) else {
            return false
        }
        let version = cardVersion
        Task { @MainActor in
            guard self.cardVersion == version, self.suggestions.map(\.id) == rows, isEventValid(),
                  self.valid(item), isEventValid() else { return }
            self.statusPanel.closeDetails()
            self.showSummary(selected: row == nil ? nil : id)
        }
        return true
    }

    private func canRouteKeyboard(for item: Suggestion, in app: NSRunningApplication, isEventValid: () -> Bool) -> Bool {
        let host = item.snapshot.host
        guard host.app.processIdentifier == app.processIdentifier, allowed(host) else { return false }
        let system = AXUIElementCreateSystemWide()
        let timeout: Float = 0.012
        guard AXUIElementSetMessagingTimeout(system, timeout) == .success else { return false }
        defer { AXUIElementSetMessagingTimeout(system, 0) }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.065
        func permitted() -> Bool { isEventValid() && ProcessInfo.processInfo.systemUptime < deadline }
        // Full verification is repeated off the tap before showing a shortcut result.
        if host.isNotesObservation { return permitted() }
        guard host.editorFocus.same(as: ProofreadHost.focusedEditor(app, applicationTimeout: timeout, canRead: permitted)),
              host.compositionState(canRead: permitted) == .committed,
              host.textSample(canRead: permitted)?.sameText(as: item.snapshot.sample) == true,
              host.compositionState(canRead: permitted) == .committed else { return false }
        return permitted()
    }

    func routeResultKey(_ action: ResultWriteAction, in app: NSRunningApplication,
                        isEventValid: @escaping () -> Bool) -> Bool {
        guard InputFieldBridge.hasHostBoundWriteTransaction,
              confirmation.applying == nil, let item = keyboardSuggestion,
              !item.snapshot.host.isNotesObservation,
              canRouteKeyboard(for: item, in: app, isEventValid: isEventValid) else { return false }
        if action == .replace {
            let host = item.snapshot.host
            let target = item.snapshot.range(item.edit)
            guard host.selectedRange == NSRange(location: target.location, length: target.length) else {
                status = L10n.text("Select the marked original text to replace it, or copy the suggestion.")
                return true
            }
        }
        let token = revision
        let version = cardVersion
        Task { @MainActor in
            guard self.revision == token, self.cardVersion == version, self.keyboardSuggestion?.id == item.id,
                  isEventValid(), self.valid(item), isEventValid() else { return }
            if action == .insert { self.insertSuggestion(item, isEventValid: isEventValid) }
            else if !self.confirm(item, isEventValid: isEventValid), isEventValid() {
                self.status = L10n.text("The selection or its formatting could not be verified. Copy the suggestion instead.")
            }
        }
        return true
    }

    private func changed(_ element: AXUIElement, _ name: String) {
        ProofreadTrace.record("ax-event", name)
        if let host, host.isNotesObservation {
            let now = ProcessInfo.processInfo.systemUptime
            if [kAXMenuOpenedNotification, kAXMenuClosedNotification, kAXMenuItemSelectedNotification].contains(name) {
                handleNotesMenu(element, name, in: host, at: now)
                return
            }
            let focus = [kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification,
                         kAXSelectedChildrenChangedNotification].contains(name)
            if name == kAXFocusedUIElementChangedNotification, let menu = notesMenu,
               menu.closes == nil, ProofreadNotesAX.system.isMenuFocus(element, in: menu.element, canRead: { allowed(host) }) {
                return
            }
            let lifetime = (CFEqual(host.window, element) || CFEqual(host.field, element)) &&
                [kAXUIElementDestroyedNotification, kAXWindowMiniaturizedNotification, kAXTitleChangedNotification].contains(name)
            if focus || lifetime {
                clearField()
                reportPause(.focusUnavailable)
                deferReconciliation(by: ProofreadReconciliation.notificationDelay)
                return
            }
            if CFEqual(host.field, element), [kAXValueChangedNotification, kAXSelectedTextChangedNotification].contains(name) {
                if let request = sentenceRequest { finishSentenceRequest(request) }
                if name == kAXValueChangedNotification { notesInput.valueChanged() }
                else {
                    notesInput.selectionChanged()
                    if !notesInput.sawValueChange { invalidate() }
                }
                hideMarks()
                closeCard()
                summaryButton.orderOut(nil)
                statusPanel.hide()
                if host.notesDocument == nil {
                    resetNotesSession(reason: .notesDocumentUnverified)
                }
                deferReconciliation(by: ProofreadReconciliation.notificationDelay)
                return
            }
        }
        if [kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification, kAXUIElementDestroyedNotification].contains(name) {
            if name == kAXUIElementDestroyedNotification, let observedField, CFEqual(observedField, element) {
                clearField()
            } else {
                hostInteraction &+= 1
                invalidate()
                deferLayout()
            }
            deferReconciliation(by: ProofreadReconciliation.notificationDelay)
            return
        }
        if [kAXLayoutChangedNotification, kAXMovedNotification, kAXResizedNotification].contains(name) {
            if let host, CFEqual(host.window, element) || CFEqual(host.field, element) { deferLayout() }
            return
        }
        guard let host, CFEqual(host.field, element) else { return }
        guard confirmation.applying == nil else { return }
        if name == kAXValueChangedNotification {
            changes.reportValueChange()
            if let lastSample, !suggestions.isEmpty || undo != nil {
                guard host.same(as: ProofreadHost.focused(host.app, canRead: { allowed(host) })),
                      host.textSample(canRead: { allowed(host) })?.sameText(as: lastSample) == true else {
                    invalidate(reason: nil)
                    deferReconciliation(by: ProofreadReconciliation.notificationDelay)
                    return
                }
            }
        }
        // Selecting in the same field is how the user authorizes a replacement.
        // Keep the card available until the text or the binding actually changes.
        deferReconciliation(by: ProofreadReconciliation.notificationDelay)
    }

    private func handleNotesMenu(_ element: AXUIElement, _ name: String, in host: ProofreadHost, at now: TimeInterval) {
        guard host.notesDocument != nil, allowed(host) else { return }
        switch name {
        case kAXMenuOpenedNotification:
            guard notesInput.baseline != nil, !notesInput.sawValueChange, notesMenu == nil else { return }
            notesInput.reset(to: notesInput.baseline)
            notesMenu = NotesMenu(element: element, opened: now)
            invalidate()
            statusPanel.hide()
            deferReconciliation(by: 8)
        case kAXMenuClosedNotification:
            guard let menu = notesMenu, CFEqual(menu.element, element) else { return }
            notesMenu?.closes = now
            deferReconciliation(by: ProofreadReconciliation.notificationDelay)
        case kAXMenuItemSelectedNotification:
            guard let menu = notesMenu, now < menu.opened + 8,
                  let pressedItem = menu.pressedItem, CFEqual(pressedItem, element),
                  menu.closes.map({ now - $0 <= ProofreadReconciliation.notificationDelay }) ?? true else { return }
            let deadline = now + 0.07
            guard ProofreadNotesAX.system.acceptsPasteItem(element, in: menu.element,
                    application: AXUIElementCreateApplication(host.app.processIdentifier),
                    canRead: { allowed(host) && ProcessInfo.processInfo.systemUptime < deadline }) else { return }
            notesInput.establish(.menuPaste, at: now)
            notesMenu?.pressedItem = nil
            deferReconciliation(by: ProofreadReconciliation.notificationDelay)
        default: break
        }
    }

    private func deferReconciliation(by delay: TimeInterval) {
        guard schedule.schedule(at: ProcessInfo.processInfo.systemUptime, after: delay), let deadline = schedule.deadline else { return }
        ProofreadTrace.record("deadline", "scheduled uptime-ms=\(deadline * 1000)")
        reconciliation?.cancel()
        reconciliation = Task { [weak self] in
            let remaining = max(0, deadline - ProcessInfo.processInfo.systemUptime)
            do { try await Task.sleep(nanoseconds: UInt64((remaining * 1_000_000_000).rounded(.up))) } catch { return }
            guard !Task.isCancelled else { return }
            self?.reconciliation = nil
            self?.reconcile(trigger: "deadline")
        }
    }

    private func reconcile(trigger: String = "watchdog") {
        guard enabled || ProofreadPreferences.showsStatus(in: defaults) else { return }
        if let request = sentenceRequest {
            let front = NSWorkspace.shared.frontmostApplication
            if request.target.host.isNotesObservation {
                if ownsSentenceTarget(request.target), ProcessInfo.processInfo.systemUptime < request.deadline,
                   AXIsProcessTrusted() == trackedTrust,
                   front?.processIdentifier == request.target.host.app.processIdentifier || isTransientMenuFocus(front) {
                    return
                }
                finishSentenceRequest(request)
            }
        }
        let foreground = NSWorkspace.shared.frontmostApplication.flatMap { FrontmostTracker.isHost($0) ? $0 : nil }
        if foreground?.processIdentifier != trackedApp?.processIdentifier || AXIsProcessTrusted() != trackedTrust {
            attach()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard confirmation.applying == nil else {
            ProofreadTrace.record("reconcile-start", "\(trigger) write-in-progress")
            return
        }
        let deadline = schedule.deadline
        guard chromeOwnership.mustYield || schedule.isDue(at: now) else { return }
        ProofreadTrace.record("reconcile-start", "\(trigger) deadline-ms=\(deadline.map { $0 * 1000 } ?? 0)")
        reconciliation?.cancel(); reconciliation = nil
        guard let app = foreground, let id = scope(for: app) else {
            rejectFocusedEditor(.focusUnavailable)
            return
        }
        guard mayInspect(app) else {
            let reason: ProofreadInputPause
            if !trackedTrust { reason = .accessibilityUnavailable }
            else if !SelectionScope.passesAppList(id, in: defaults) { reason = .privacyExcluded }
            else if IsSecureEventInputEnabled() { reason = .privateField }
            else { reason = ProofreadPreferences.denial(id, in: defaults) ?? .writingPanel }
            rejectFocusedEditor(reason)
            return
        }
        if let menu = notesMenu, menu.closes == nil, now < menu.opened + 8 { return }
        notesMenu = nil
        browserAccess.update(for: app)
        var pause = ProofreadInputPause.focusUnavailable
        guard let editor = ProofreadHost.focusedEditor(app, checkNotesDocument: ProofreadPreferences.allows(id, in: defaults),
                                                      onPause: { pause = $0 }, canRead: { mayInspect(app) }) else {
            rejectFocusedEditor(pause)
            return
        }
        if !editor.same(as: statusEditor) {
            statusPanel.hide()
            statusPlacementUnavailable = false
        }
        statusEditor = editor
        if let denial = ProofreadPreferences.denial(id, in: defaults) {
            if host != nil { clearField() }
            chromeOwnership.release()
            reportPause(denial)
            // The badge can offer enable/resume using structural metadata only.
            if ProofreadPreferences.showsStatus(in: defaults) {
                refreshCheckLayout(for: editor, composition: ProofreadHost.composition(of: editor, canRead: { mayInspect(app) }))
            }
            return
        }
        guard let host = ProofreadHost.bound(to: editor, onPause: { pause = $0 }, canRead: { mayInspect(app) }) else {
            rejectFocusedEditor(pause)
            return
        }
        if usesBrowserFieldOwnership(host) {
            let safari = usesSafariFieldOwnership(host)
            guard chromeOwnership.claim(pid: app.processIdentifier, focus: host, rememberExtensionOptOut: !safari) else {
                rejectFocusedEditor(safari ? safariOwnershipPause(host) : .chromeFieldAdapter)
                return
            }
        } else { chromeOwnership.release() }
        guard allowed(host) else {
            rejectFocusedEditor(.focusUnavailable)
            return
        }
        if !host.same(as: self.host) { bindField(host) }
        if host.isNotesObservation { reconcileNotes(in: host, editor: editor, at: now); return }
        let state = host.compositionState(canRead: { allowed(host) })
        guard state == .committed else {
            pauseForComposition(state)
            if state == .unknown, ProofreadPreferences.showsStatus(in: defaults),
               ProofreadFieldPolicy.usesChromeFieldAdapter(bundleID: host.scope, webArea: host.page != nil) {
                refreshCheckLayout(for: editor, composition: state)
            }
            return
        }
        let sample = host.textSample(canRead: { allowed(host) })
        let afterCapture = host.compositionState(canRead: { allowed(host) })
        guard afterCapture == .committed else {
            pauseForComposition(afterCapture)
            return
        }
        defer {
            if ProofreadPreferences.showsStatus(in: defaults), confirmation.applying == nil {
                refreshCheckLayout(for: editor, composition: afterCapture)
            }
        }
        guard let sample else {
            suspendObservation(reason: .unreadable)
            reportPause(.textUnavailable)
            status = L10n.text("Committed text is unavailable. Select text for a manual check.")
            if !ProofreadPreferences.showsStatus(in: defaults) || statusPlacementUnavailable { showManualHint(in: host) }
            return
        }
        if modelAvailability == .preparing || modelAvailability == .loading ||
           modelAvailability == .unavailable && ProofreadModelDelivery.shared.phase == .missing {
            prepareModel()
        }
        if case .paused(let previous) = inputEvent, previous != .geometryUnavailable,
           previous != .memoryPressure || !criticalPressure {
            inputEvent = nil
            checkStatus.clearInterruption()
            status = L10n.format("Watching the focused editor in %@.", host.app.localizedName ?? host.scope)
        }
        if suggestions.isEmpty { summaryButton.orderOut(nil) }
        guard let previous = lastSample else {
            changes.reset(to: sample)
            lastSample = sample
            ProofreadTrace.record("baseline", "\(host.scope) captured=true")
            status = L10n.format("Watching the focused editor in %@.", host.app.localizedName ?? host.scope)
            return
        }
        let captured = ProcessInfo.processInfo.systemUptime
        let observation = changes.observe(sample, at: captured, stableFor: ProofreadReconciliation.stabilityInterval,
                                          composition: state)
        ProofreadTrace.record("reconcile", "\(host.scope) \(observation) ime=\(state)")
        let textChanged = !previous.sameText(as: sample)
        if observation != .provisional {
            if textChanged { invalidate(reason: nil) }
            lastSample = sample
        }
        switch observation {
        case .unchanged:
            if textChanged || (checkStatus.current?.phase == .settling && checkStatus.current?.changedRange == nil) {
                checkStatus.interrupt(.unverified)
            }
        case .provisional:
            pauseForComposition(.unknown)
            return
        case .settle:
            if textChanged || checkStatus.current?.phase != .settling { checkStatus.newVersion() }
            deferReconciliation(by: max(0, changes.settlesAt - ProcessInfo.processInfo.systemUptime))
            return
        case .committed(let range):
            pendingAnalysis.record(range, in: sample, excluding: changes.untrustedRanges)
            publishInput(.committed(utf16Length: range.length), requestedRange: pendingAnalysis.matching(sample)?.range)
        }
        if job == nil, checkStatus.current?.phase == .settling, let request = pendingAnalysis.matching(sample) {
            if !criticalPressure, modelAvailability == .ready { check(request, in: host) }
        }
        if now >= layoutAfter { refreshLayout() }
    }

    private func reconcileNotes(in host: ProofreadHost, editor: ProofreadEditorFocus, at now: TimeInterval) {
        var markedRange: NSRange?
        let state = host.compositionState(onMarkedText: { markedRange = $0 }, canRead: { allowed(host) })
        guard state == .committed else {
            if state == .composing, host.notesDocument != nil,
               let markedRange, markedRange.location == notesInput.baseline?.selection.location {
                notesInput.establish(.markedText, at: now)
            }
            pauseForComposition(state)
            return
        }
        defer {
            if ProofreadPreferences.showsStatus(in: defaults) { refreshCheckLayout(for: editor, composition: state) }
        }
        if host.notesDocument == nil {
            // Manual refresh has its own revision and validates the observed
            // body before publishing. No watchdog reads from this binding.
            if checkStatus.current == nil,
               [nil, .unverified, .composing, .compositionUnknown].contains(checkStatus.interruption) {
                checkStatus.interrupt(.notesDocumentUnverified)
            }
            return
        }
        var pause: ProofreadInputPause?
        guard let extent = host.notesExtent(onPause: { pause = $0 }, canRead: { allowed(host) }) else {
            rejectStaleSample(in: host, pause: pause)
            return
        }
        let previousExtent = notesInput.baseline
        switch notesInput.observe(extent, at: ProcessInfo.processInfo.systemUptime,
                                  settlingFor: ProofreadReconciliation.stabilityInterval) {
        case .idle: break
        case .wait(let at):
            if checkStatus.current?.phase != .settling { checkStatus.newVersion() }
            deferReconciliation(by: max(0, at - ProcessInfo.processInfo.systemUptime))
            return
        case .reselected:
            resetNotesSession(to: extent)
            return
        case .unverified:
            // A delayed duplicate value notification can follow a completed
            // receipt. Compare only a previously authorized sample in the
            // same document, and never start a second check for it.
            if previousExtent == extent, let previous = lastSample,
               [.checking, .checked, .ignored].contains(checkStatus.current?.phase),
               host.textSample(onPause: { pause = $0 }, canRead: { allowed(host) }) == previous {
                break
            }
            if let pause { rejectStaleSample(in: host, pause: pause) }
            else { resetNotesSession(reason: .notesEditUnverified, to: extent) }
            return
        case .commit(let range, let source):
            // A same-length update can be either a content replacement or
            // a notification for a style/no-op change. Require a preimage.
            let previous = lastSample
            guard previousExtent?.length != extent.length || previous.map({ previousExtent?.matches($0) == true }) == true
            else { resetNotesSession(reason: .notesEditUnverified, to: extent); return }
            guard let sample = host.textSample(onPause: { pause = $0 }, canRead: { allowed(host) }),
                  extent.matches(sample), previous?.sameText(as: sample) != true else {
                if let pause { rejectStaleSample(in: host, pause: pause) }
                else { resetNotesSession(reason: .notesEditUnverified, to: extent) }
                return
            }
            invalidate(reason: nil)
            lastSample = sample
            pendingAnalysis.record(range, in: sample)
            publishInput(.committed(utf16Length: range.length), requestedRange: pendingAnalysis.matching(sample)?.range)
            ProofreadTrace.record("notes-edit", "\(source.rawValue) range=\(range)")
        }
        if modelAvailability == .preparing || modelAvailability == .loading ||
           modelAvailability == .unavailable && ProofreadModelDelivery.shared.phase == .missing { prepareModel() }
        if job == nil, checkStatus.current?.phase == .settling, let sample = lastSample,
           let request = pendingAnalysis.matching(sample), !criticalPressure, modelAvailability == .ready {
            check(request, in: host)
        }
        if now >= layoutAfter { refreshLayout() }
    }

    private func rejectFocusedEditor(_ reason: ProofreadInputPause) {
        if host != nil { clearField() }
        statusEditor = nil
        statusPanel.hide()
        chromeOwnership.release()
        reportPause(reason)
        if let phase = ProofreadCheckPhase(pause: reason) { status = phase.title }
    }

    private func resetNotesSession(reason: ProofreadCheckPhase = .unverified, to extent: ProofreadNotesAX.Extent? = nil) {
        guard let host, host.isNotesObservation else { return }
        invalidate()
        resetObservation()
        notesInput.reset(to: extent)
        checkStatus.bind(ProofreadCheckBinding(process: host.app.processIdentifier))
        checkStatus.interrupt(reason)
        inputEvent = nil
        statusPanel.hide()
    }

    private func rejectStaleSample(in host: ProofreadHost, pause: ProofreadInputPause?) {
        guard host.isNotesObservation else { suspendObservation(); return }
        switch pause {
        case .compositionActive: pauseForComposition(.composing)
        case .compositionUnverifiable: pauseForComposition(.unknown)
        case .textUnavailable:
            resetNotesSession()
            reportPause(.textUnavailable)
            status = ProofreadCheckPhase.unreadable.title
        case .some(let reason): rejectFocusedEditor(reason)
        case nil: resetNotesSession()
        }
    }

    private func suspendObservation(reason: ProofreadCheckPhase = .unverified) {
        changes.suspend()
        if !suggestions.isEmpty || undo != nil || job != nil { invalidate(reason: reason) }
        else { checkStatus.interrupt(reason) }
        summaryButton.orderOut(nil)
        statusPanel.hide()
    }

    private func check(_ request: ProofreadAnalysisRequest, in host: ProofreadHost, onlyCurrentSentence: Bool = false) {
        let sample = request.sample
        let changed = request.sentences
        let visible = changed.count > 1 ? host.visibleCharacters : nil
        let sorted = changed.sorted { lhs, rhs in
            func priority(_ sentence: ProofreadSentence) -> (Int, Int) {
                let end = sentence.offset + sentence.text.utf16.count
                let extent = NSRange(location: sentence.offset, length: end - sentence.offset)
                let atCaret = (sentence.offset...end).contains(sample.cursor)
                let onScreen = visible.map { NSIntersectionRange($0, extent).length > 0 } ?? false
                return (atCaret ? 0 : onScreen ? 1 : 2, min(abs(sample.cursor - end), abs(sample.cursor - sentence.offset)))
            }
            return priority(lhs) < priority(rhs)
        }
        let sentences = Array(sorted.prefix(onlyCurrentSentence ? 1 : 4))
        ProofreadTrace.record("sentences", "\(host.scope) count=\(sentences.count) visible-range=\(visible != nil)")
        let started = ProcessInfo.processInfo.systemUptime
        guard let receipt = checkStatus.begin(eligible: onlyCurrentSentence ? sentences.count : changed.count, at: started) else {
            pendingAnalysis.complete(request)
            return
        }
        let token = revision
        let reference = ProofreadSnapshot(host: host, sentence: sentences[0], sample: sample)
        checkDeadline = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 15_000_000_000) } catch { return }
            guard let self, self.current(token, host), self.checkStatus.owns(receipt) else { return }
            var pause: ProofreadInputPause?
            guard reference.verifiedSample(requireSameSelection: host.isNotesObservation, onPause: { pause = $0 },
                                           canRead: { self.current(token, host) }) != nil else {
                self.abandonCheck(receipt, pause: pause)
                return
            }
            self.checkStatus.finish(receipt, with: .timedOut, at: ProcessInfo.processInfo.systemUptime)
            self.invalidate(reason: nil)
            self.deferReconciliation(by: 0)
        }
        job = Task {
            defer {
                if revision == token {
                    job = nil
                    checkDeadline?.cancel(); checkDeadline = nil
                    deferReconciliation(by: 0)
                }
            }
            do {
                var pause: ProofreadInputPause?
                @MainActor func verifiedSample(_ snapshot: ProofreadSnapshot) -> ProofreadTextSample? {
                    guard checkStatus.owns(receipt) else { return nil }
                    return snapshot.verifiedSample(requireSameSelection: host.isNotesObservation, onPause: { pause = $0 },
                                                   canRead: { current(token, host) })
                }
                let feedbackStore = host.isNotesObservation ? nil : store
                guard host.isNotesObservation || feedbackStore != nil else {
                    ProofreadTrace.record("candidates", "\(host.scope) feedback-store-unavailable")
                    checkStatus.finish(receipt, with: .feedbackUnavailable, at: ProcessInfo.processInfo.systemUptime)
                    status = ProofreadCheckPhase.feedbackUnavailable.title
                    return
                }
                for sentence in sentences {
                    let snap = ProofreadSnapshot(host: host, sentence: sentence, sample: sample)
                    guard verifiedSample(snap) != nil else {
                        if host.isNotesObservation {
                            ProofreadTrace.record("notes-receipt", "before-model rejected reason=\(pause?.rawValue ?? "changed")")
                        }
                        abandonCheck(receipt, pause: pause)
                        return
                    }
                    analyses += 1
                    ProofreadTrace.record("analysis-bounds", "\(host.scope) change=\(request.range) " +
                        "sentence-offset=\(sentence.offset) sentence-length=\(sentence.text.utf16.count) " +
                        "context-length=\(sentence.context.utf16.count) excluded=\(request.excluded.count)")
                    ProofreadTrace.record("candidates", "\(host.scope) started length=\(sentence.text.utf16.count)")
                    let raw = try await engine.candidates(sentence.text, usage: .live)
                    ProofreadTrace.record("candidates", "\(host.scope) raw=\(raw.count)")
                    guard var observed = verifiedSample(snap) else {
                        if host.isNotesObservation {
                            ProofreadTrace.record("notes-receipt", "after-model rejected reason=\(pause?.rawValue ?? "changed")")
                        }
                        ProofreadTrace.record("candidates", "\(host.scope) source-stale-after-inference request-retained")
                        abandonCheck(receipt, pause: pause)
                        return
                    }
                    var options = try feedbackStore?.suggestions(raw, text: sentence.text, scope: host.scope).map(\.0)
                        ?? ProofreadNotesInput.suggestions(raw, in: sentence.text)
                    ProofreadTrace.record("candidates", "\(host.scope) eligible=\(options.count)")
                    if let feedbackStore, options.isEmpty, defaults.bool(forKey: ProofreadPreferences.review), !pressureLimited,
                       !raw.isEmpty || ["在发", "在去", "留程", "的得"].contains(where: sentence.text.contains) {
                        do {
                            let reviewed = try await ProofreadReview.shared.review(sentence.text, context: sentence.context)
                            let statistics = await ProofreadReview.shared.statistics
                            guard let refreshed = verifiedSample(snap) else { abandonCheck(receipt); return }
                            observed = refreshed
                            reviewerStatus = statistics
                            options = try feedbackStore.suggestions(reviewed, text: sentence.text, scope: host.scope).map(\.0)
                        } catch {
                            // Optional review cannot withdraw an already verified fast check.
                            guard let refreshed = verifiedSample(snap) else { abandonCheck(receipt); return }
                            observed = refreshed
                            reviewerStatus = error.localizedDescription
                        }
                    }
                    let previousCount = suggestions.count
                    for edit in options where suggestions.count < ProofreadKeyboardSelection.rowKeys.count {
                        let range = snap.range(edit)
                        guard !suggestions.contains(where: {
                            let other = $0.snapshot.range($0.edit)
                            return range.location < other.location + other.length && other.location < range.location + range.length
                        }) else { continue }
                        let item = Suggestion(edit: edit,
                            snapshot: ProofreadSnapshot(host: host, sentence: sentence, sample: observed))
                        suggestions.append(item)
                    }
                    let checkedRange = NSRange(location: sentence.offset, length: sentence.text.utf16.count)
                    checkStatus.record(checkedRange, suggestions: suggestions.count - previousCount, for: receipt)
                    if suggestions.count > previousCount, !host.isNotesObservation { refreshLayout() }
                    if suggestions.count == ProofreadKeyboardSelection.rowKeys.count { break }
                }
                @MainActor func finish() -> Bool {
                    guard checkStatus.finish(receipt, with: .checked, at: ProcessInfo.processInfo.systemUptime) else { return false }
                    pendingAnalysis.complete(request)
                    if host.isNotesObservation { ProofreadTrace.record("notes-receipt", "published") }
                    return true
                }
                if host.isNotesObservation, !suggestions.isEmpty {
                    // The last Notes verification follows the glyph AX reads.
                    // Publish the receipt only once that verification succeeds.
                    refreshLayout(beforeRendering: finish)
                    guard checkStatus.owns(receipt) else { return }
                }
                guard verifiedSample(reference) != nil else { abandonCheck(receipt, pause: pause); return }
                _ = finish()
            } catch {
                ProofreadTrace.record("candidates", "\(host.scope) failed cancelled=\(Task.isCancelled)")
                var pause: ProofreadInputPause?
                guard checkStatus.owns(receipt),
                      reference.verifiedSample(requireSameSelection: host.isNotesObservation, onPause: { pause = $0 },
                                               canRead: { current(token, host) }) != nil else {
                    abandonCheck(receipt, pause: pause)
                    return
                }
                let phase: ProofreadCheckPhase
                switch error {
                case URLError.timedOut: phase = .timedOut
                case ProofreadFailure.unavailable, ProofreadFailure.mismatch, is ProofreadModelFailure: phase = .modelUnavailable
                case ProofreadFailure.memoryPressure: phase = .memoryPressure
                default: phase = .failed
                }
                checkStatus.finish(receipt, with: phase, at: ProcessInfo.processInfo.systemUptime)
                if host.isNotesObservation { invalidate(reason: nil) }
                if phase == .modelUnavailable { updateCheckModelAvailability(.unavailable, issue: error.localizedDescription) }
                status = error.localizedDescription
            }
        }
    }

    private func abandonCheck(_ receipt: ProofreadCheckAttempt, pause: ProofreadInputPause? = nil) {
        guard checkStatus.owns(receipt) else { return }
        if let host, host.isNotesObservation { rejectStaleSample(in: host, pause: pause) }
        else { invalidate(reason: .unverified) }
        statusPanel.hide()
        deferReconciliation(by: 0)
    }

    private func usesSafariFieldOwnership(_ host: ProofreadHost) -> Bool {
        ProofreadFieldPolicy.usesSafariFieldAdapter(bundleID: host.scope, webArea: host.page != nil,
            configured: Bundle.main.object(forInfoDictionaryKey: "NCSafariFieldAppGroup") != nil)
    }

    private func safariOwnershipPause(_ host: ProofreadHost) -> ProofreadInputPause {
        ProofreadSafariOwnership.shared.pause(lease: chromeOwnership.activeLease(pid: host.app.processIdentifier), host: host)
    }

    private func usesBrowserFieldOwnership(_ host: ProofreadHost) -> Bool {
        ProofreadFieldPolicy.usesChromeFieldAdapter(bundleID: host.scope, webArea: host.page != nil) ||
            usesSafariFieldOwnership(host)
    }

    private func allowed(_ host: ProofreadHost) -> Bool {
        enabled && AXIsProcessTrusted() && ProofreadPreferences.allows(host.scope, in: defaults) && !IsSecureEventInputEnabled() &&
            !host.app.isTerminated &&
            NSWorkspace.shared.frontmostApplication?.processIdentifier == host.app.processIdentifier &&
            !SelectionAIPanel.shared.isShowingWritingPanel &&
            (!usesBrowserFieldOwnership(host) || chromeOwnership.mayContinue(pid: host.app.processIdentifier))
    }
    private func current(_ token: Int, _ host: ProofreadHost) -> Bool {
        !Task.isCancelled && revision == token && allowed(host)
    }

    private func suggestion(_ id: UUID) -> Suggestion? { suggestions.first { $0.id == id } }

    private func panel(_ view: NSView, at anchor: CGRect, in window: ProofreadPanel) {
        let size = view.fittingSize
        guard let screen = NSScreen.screens.first(where: { $0.frame.intersects(anchor) }) else { window.orderOut(nil); return }
        let origin = SelectionAIPanel.origin(for: size, near: anchor, within: screen.visibleFrame)
        if window.contentView !== view { window.contentView = view }
        let frame = NSRect(origin: origin, size: size)
        if window.frame != frame { window.setFrame(frame, display: true) }
        if !window.isVisible { window.orderFrontRegardless() }
        window.displayIfNeeded()
    }

    private func row(_ labels: [NSTextField], buttons: [(String, () -> Void)]) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .horizontal; stack.spacing = 7
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
        labels.forEach { stack.addArrangedSubview($0) }
        buttons.forEach { stack.addArrangedSubview(ProofreadButton(title: $0.0, perform: $0.1)) }
        return stack
    }

    private func difference(_ edit: ProofreadEdit) -> [NSTextField] {
        let old = NSTextField(labelWithString: "")
        old.attributedStringValue = NSAttributedString(string: edit.old, attributes: [
            .strikethroughStyle: NSUnderlineStyle.single.rawValue, .foregroundColor: NSColor.secondaryLabelColor
        ])
        let arrow = NSTextField(labelWithString: "→")
        arrow.textColor = .secondaryLabelColor
        let new = NSTextField(labelWithString: edit.new)
        new.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        return [old, arrow, new]
    }

    private func suggestionView(_ item: Suggestion, replacement: ProofreadSnapshot.Replacement?,
                                insertable: Bool, keyboard: Bool, tab: Bool = false,
                                rowKey: String? = nil, selected: Bool = false) -> NSView {
        let view = NSStackView()
        view.orientation = .vertical; view.alignment = .leading; view.spacing = 1
        var labels = difference(item.edit)
        if let rowKey {
            let hint = ResultWriteAction.modifierHint + rowKey
            let label = NSTextField(labelWithString: selected ? L10n.format("Selected · %@", hint) : hint)
            label.textColor = selected ? .controlAccentColor : .secondaryLabelColor
            labels.insert(label, at: 0)
        }
        view.addArrangedSubview(row(labels, buttons: actions(item, replaceable: replacement != nil, insertable: insertable, keyboard: keyboard)))
        let help: String?
        if tab {
            help = L10n.format("Select the marked original, then press Tab or %@.", ResultWriteAction.replace.hint)
        } else if replacement != nil && keyboard {
            help = L10n.format("Select the marked original, then press %@.", ResultWriteAction.replace.hint)
        } else if replacement != nil {
            help = L10n.text("Select the marked original, then click Replace marked text.")
        } else {
            help = L10n.text("Replacement is unavailable for this field or formatting. You can copy the suggestion.")
        }
        if let help { view.addArrangedSubview(row([NSTextField(wrappingLabelWithString: help)], buttons: [])) }
        if insertable, InputFieldBridge.hasHostBoundWriteTransaction, (item.snapshot.host.selectedRange?.length ?? 0) > 0 {
            let hint = L10n.format(ResultWriteAction.selectionEndHelp, ResultWriteAction.insert.hint)
            view.addArrangedSubview(row([NSTextField(wrappingLabelWithString: hint)], buttons: []))
        }
        let reason: String
        switch item.edit.source {
        case "搭配": reason = "A more common word combination in this context."
        case "保存的自动改法": reason = "Matches a correction you saved for this app."
        case "Qwen": reason = "Suggested by the on-device second check."
        default: reason = "The on-device checker found a likely typo in context."
        }
        let label = NSTextField(labelWithString: L10n.text(reason))
        label.textColor = .secondaryLabelColor
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        let caption = NSStackView(views: [label])
        caption.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 6, right: 8)
        view.addArrangedSubview(caption)
        return view
    }

    private func showManualHint(in host: ProofreadHost) {
        guard let edge = summaryAnchor(host.viewport() ?? host.windowViewport) else { return }
        panel(row([], buttons: [(L10n.text("Check selected text"), { [weak self] in
            self?.checkSelection(in: host)
        })]), at: edge, in: summaryButton)
    }

    private func checkSelection(in host: ProofreadHost) {
        guard !host.isNotesObservation, allowed(host), host.same(as: self.host) else { return }
        guard let text = ProofreadManual.selection(in: host.app) else {
            status = L10n.text("Select 1–160 characters of ordinary text for a manual check.")
            return
        }
        invalidate()
        statusPanel.hide()
        SelectionAIPanel.shared.openLocalProofreading(text, scope: host.scope, deep: false,
                                                    target: ProofreadManual.writeTarget(in: host.app, matching: text))
    }

    private func hideMarks() { markPanels.forEach { $0.orderOut(nil) } }

    private func tracePanel(_ panel: NSPanel, kind: String, scope: String) {
        ProofreadTrace.record("panel-geometry", "\(scope) \(kind) window=\(panel.windowNumber) " +
            "appkit-frame=\(panel.frame) screen=\(String(describing: panel.screen?.frame)) " +
            "layer=\(panel.level.rawValue) visible=\(panel.isVisible) occlusion=\(panel.occlusionState.rawValue) " +
            "alpha=\(panel.alphaValue) scale=\(panel.backingScaleFactor)")
    }

    private func refreshLayout(beforeRendering: (() -> Bool)? = nil) {
        guard let host, allowed(host), !suggestions.isEmpty || undo != nil else { return }
        if host.isNotesObservation, checkStatus.current?.phase == .checking, beforeRendering == nil { return }
        guard ProcessInfo.processInfo.systemUptime >= layoutAfter else {
            ProofreadTrace.record("visibility", "\(host.scope) layout-deferred-during-scroll")
            return
        }
        ProofreadTrace.record("layout", "\(host.scope) started")
        let viewport = host.viewport()
        let visible = host.visibleCharacters
        if let undo { showUndo(undo.item, after: undo.after, visible: visible, viewport: viewport) }
        guard !suggestions.isEmpty else { return }
        let layout = Dictionary(uniqueKeysWithValues: suggestions.map { item in
            (item.id, item.snapshot.geometry(item.edit, visible: visible, viewport: viewport))
        })
        if host.isNotesObservation, let first = suggestions.first, !valid(first) { return }
        if let beforeRendering, !beforeRendering() { return }
        let moved = layout != geometry
        let summaryChanged = Set(layout.keys) != Set(geometry.keys)
        geometry = layout
        if moved || markPanels.allSatisfy({ !$0.isVisible }) {
            ProofreadTrace.record("layout-geometry", "\(host.scope) pid=\(host.app.processIdentifier) " +
                "field=\(CFHash(host.field)) window=\(CFHash(host.window)) viewport=\(String(describing: viewport)) " +
                "visible-range=\(String(describing: visible))")
            ProofreadTrace.record("visibility", "\(host.scope) viewport=\(viewport != nil) visible-range=\(visible != nil) " +
                "marks=\(layout.values.filter { if case .marks = $0 { return true }; return false }.count) " +
                "offscreen=\(layout.values.filter { $0 == .offscreen }.count) unavailable=\(layout.values.filter { $0 == .unavailable }.count)")
            let rects = suggestions.flatMap { item -> [CGRect] in
                if case .marks(let rects) = layout[item.id] { return rects }
                return []
            }
            while markPanels.count < rects.count {
                let mark = ProofreadPanel.make()
                mark.ignoresMouseEvents = true
                mark.backgroundColor = .clear
                mark.isOpaque = false
                mark.contentView = ProofreadUnderlineView()
                markPanels.append(mark)
            }
            for (index, mark) in markPanels.enumerated() {
                guard index < rects.count else { mark.orderOut(nil); continue }
                let text = SelectionAIPanel.screenRect(for: rects[index])
                let frame = CGRect(x: text.minX, y: text.minY, width: text.width, height: 2)
                guard NSScreen.screens.contains(where: { $0.frame.intersects(frame) }) else { mark.orderOut(nil); continue }
                if mark.frame != frame { mark.setFrame(frame, display: true) }
                if !mark.isVisible {
                    mark.orderFrontRegardless()
                    mark.displayIfNeeded()
                    ProofreadTrace.record("paint", "\(host.scope) underline-ordered visible=\(mark.isVisible)")
                }
                tracePanel(mark, kind: "underline", scope: host.scope)
            }
        }
        guard let edge = summaryAnchor(viewport ?? host.windowViewport) else {
            ProofreadTrace.record("paint", "\(host.scope) summary-anchor-unavailable")
            summaryButton.orderOut(nil)
            if card == .summary { closeCard() }
            reportPause(.geometryUnavailable)
            status = L10n.text("The editor location is unavailable. Select text for a manual check.")
            return
        }
        if inputEvent == .paused(.geometryUnavailable) { inputEvent = nil }
        if statusPanel.badgeFrame != nil, checkAction(for: checkReport(for: host.app), in: host.app) == .suggestions {
            summaryButton.orderOut(nil)
        } else {
            let label = L10n.format("Proofreading (%d)", suggestions.count)
            if (summaryButton.contentView as? NSStackView)?.arrangedSubviews.compactMap({ $0 as? NSButton }).first?.title != label {
                summaryButton.contentView = row([], buttons: [(label, { [weak self] in self?.toggleSummary() })])
            }
            if let view = summaryButton.contentView { panel(view, at: edge, in: summaryButton) }
        }
        switch card {
        case .inline(let id, let rect):
            if case .marks(let current) = geometry[id], current.contains(rect) { break }
            closeCard()
        case .summary:
            if summaryChanged || keyboardSelection.rows != suggestions.map(\.id) { showSummary() }
            else if let view = overlay.contentView { panel(view, at: summaryCardAnchor(edge), in: overlay) }
        case .more:
            if let view = overlay.contentView { panel(view, at: summaryCardAnchor(edge), in: overlay) }
        case nil: break
        }
        if card != nil { updateHover() }
        ProofreadTrace.record("layout", "\(host.scope) finished")
    }

    private func summaryAnchor(_ viewport: CGRect?) -> CGRect? {
        guard let viewport, !viewport.isEmpty, !viewport.isNull else { return nil }
        let field = SelectionAIPanel.screenRect(for: viewport)
        guard let screen = NSScreen.screens.first(where: { $0.visibleFrame.intersects(field) }) else { return nil }
        let x = field.maxX + 75 <= screen.visibleFrame.maxX ? field.maxX + 4 : field.maxX - 65
        return CGRect(x: x, y: min(field.maxY, screen.visibleFrame.maxY) - 12, width: 1, height: 1)
    }

    private func summaryCardAnchor(_ edge: CGRect) -> CGRect {
        if let frame = statusPanel.badgeFrame { return CGRect(x: frame.minX, y: frame.minY - 1, width: 1, height: 1) }
        return CGRect(x: edge.minX, y: (summaryButton.isVisible ? summaryButton.frame.minY : edge.minY) - 1, width: 1, height: 1)
    }

    private func closeCard() {
        hoverExit?.cancel(); hoverExit = nil
        if case .inline = card { hoveredAt = NSEvent.mouseLocation }
        cardVersion &+= 1
        card = nil
        keepInlineForSelection = false
        keyboardSelection = ProofreadKeyboardSelection()
        overlay.orderOut(nil)
        overlay.ignoresMouseEvents = false
    }

    private func markContainsPointer(_ rect: CGRect, at point: CGPoint = NSEvent.mouseLocation) -> Bool {
        SelectionAIPanel.screenRect(for: rect).insetBy(dx: -2, dy: -3).contains(point)
    }

    private func hoverContainsPointer() -> Bool {
        guard case .inline(_, let rect) = card else { return false }
        return markContainsPointer(rect) || overlay.frame.insetBy(dx: -2, dy: -5).contains(NSEvent.mouseLocation)
    }

    private func updateHover() {
        guard confirmation.applying == nil, card != .summary, !keepInlineForSelection, !statusPanel.isOpen else { return }
        if case .more = card { return }
        if hoverContainsPointer() { hoverExit?.cancel(); hoverExit = nil; return }
        if hoveredAt == NSEvent.mouseLocation { return }
        for item in suggestions {
            if case .marks(let rects) = geometry[item.id], let rect = rects.first(where: { markContainsPointer($0) }) {
                let host = item.snapshot.host
                guard valid(item) else { return }
                guard case .marks(let current) = item.snapshot.geometry(item.edit, visible: host.visibleCharacters, viewport: host.viewport()),
                      current.contains(rect) else { deferLayout(); return }
                show(item, at: rect)
                return
            }
        }
        if card != nil && hoverExit == nil {
            hoverExit = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: 160_000_000) } catch { return }
                if self?.hoverContainsPointer() == false { self?.closeCard() }
            }
        }
    }

    private func valid(_ item: Suggestion) -> Bool {
        let host = item.snapshot.host
        guard confirmation.applying == nil, suggestion(item.id) != nil else { return false }
        var pause: ProofreadInputPause?
        guard allowed(host), item.snapshot.verifiedSample(requireSameSelection: host.isNotesObservation,
                onPause: { pause = $0 }, canRead: { allowed(host) }) != nil else {
            if host.isNotesObservation { rejectStaleSample(in: host, pause: pause) }
            else { invalidate() }
            return false
        }
        return true
    }

    private func writableReplacement(_ item: Suggestion, forPresentation: Bool = false) -> ProofreadSnapshot.Replacement? {
        guard let replacement = item.snapshot.replacement(item.edit, forPresentation: forPresentation),
              !replacement.usesPaste || InputFieldBridge.canPaste(in: item.snapshot.host.app) else { return nil }
        return replacement
    }

    private func actions(_ item: Suggestion, replaceable: Bool, insertable: Bool,
                         keyboard: Bool) -> [(String, () -> Void)] {
        var buttons: [(String, () -> Void)] = [(L10n.text("Copy replacement"), { [weak self] in self?.copy(item) })]
        if replaceable {
            let title = L10n.text("Replace marked text")
            buttons.insert((title, { [weak self] in
                guard let self, self.valid(item) else { self?.invalidate(); return }
                if !self.confirm(item) {
                    self.status = L10n.text("Select the marked original text to replace it, or copy the suggestion.")
                }
            }), at: 0)
        }
        if insertable && InputFieldBridge.hasHostBoundWriteTransaction {
            buttons.append((keyboard ? ResultWriteAction.insert.labeledHint : L10n.text("Insert"),
                            { [weak self] in self?.insertSuggestion(item) }))
        }
        buttons.append((L10n.text("Ignore once"), { [weak self] in self?.dismiss(item) }))
        if !item.snapshot.host.isNotesObservation {
            buttons.append((L10n.text("More options"), { [weak self] in self?.more(item) }))
        }
        return buttons
    }

    private func insertSuggestion(_ item: Suggestion, isEventValid: @escaping () -> Bool = { true }) {
        let host = item.snapshot.host
        guard !host.isNotesObservation, InputFieldBridge.hasHostBoundWriteTransaction, isEventValid(), valid(item) else { return }
        guard host.selectedRange?.length == 0 else {
            status = L10n.format(ResultWriteAction.selectionEndHelp, ResultWriteAction.insert.hint)
            return
        }
        guard let target = InstructionInsertionTarget.capture(in: host.app), CFEqual(target.fieldElement, host.field),
              host.same(as: ProofreadHost.focused(host.app)) else {
            if isEventValid() { status = L10n.text(ResultWriteAction.unavailable) }
            return
        }
        guard isEventValid(), confirmation.claim(item.id) else { return }
        let token = revision
        let interaction = hostInteraction
        let ownsWrite = { self.current(token, host) && self.hostInteraction == interaction && isEventValid() }
        closeCard()
        Task { @MainActor in
            defer {
                confirmation.finish()
                deferReconciliation(by: 0)
            }
            let outcome = await target.write(.insert, text: item.edit.new, isValid: ownsWrite)
            guard revision == token else { return }
            invalidate()
            if host.same(as: ProofreadHost.focused(host.app)) { seedObservation(in: host) }
            status = outcome.message ?? L10n.text("Insertion verified. Use Undo in the original app.")
        }
    }

    private func show(_ item: Suggestion, at rect: CGRect) {
        closeCard()
        let replacement = writableReplacement(item, forPresentation: true)
        let keyboard = KeywordListener.shared.isRunning
        let tab = replacement?.usesPaste == false && keyboard && HostShortcutInputSource.current == .layout &&
            ProofreadConfirmation.supportsTab(in: item.snapshot.host.scope, hasWebArea: item.snapshot.host.page != nil)
        let view = suggestionView(item, replacement: replacement,
                                  insertable: !item.snapshot.host.isNotesObservation &&
                                    InputFieldBridge.canWriteAtSelection(in: item.snapshot.host.app, field: item.snapshot.host.field),
                                  keyboard: keyboard, tab: tab)
        panel(view, at: SelectionAIPanel.screenRect(for: rect), in: overlay)
        if overlay.isVisible { card = .inline(item.id, rect) }
    }

    private func toggleSummary() {
        if card == .summary { closeCard(); return }
        showSummary()
    }

    private func showSummary(selected: UUID? = nil) {
        guard let first = suggestions.first, valid(first) else { return }
        guard
              let edge = summaryAnchor(first.snapshot.host.viewport() ?? first.snapshot.host.windowViewport) else { invalidate(); return }
        closeCard()
        let keyboard = KeywordListener.shared.isRunning
        var selection = ProofreadKeyboardSelection(rows: suggestions.map(\.id))
        if let selected { selection.select(selected) }
        let list = NSStackView()
        list.orientation = .vertical; list.alignment = .leading; list.spacing = 1
        for (index, item) in suggestions.enumerated() {
            let replacement = writableReplacement(item, forPresentation: true)
            let rowKey = keyboard && suggestions.count > 1 ? ProofreadKeyboardSelection.rowKeys[index] : nil
            list.addArrangedSubview(suggestionView(item, replacement: replacement,
                                                     insertable: !item.snapshot.host.isNotesObservation &&
                                                        InputFieldBridge.canWriteAtSelection(in: item.snapshot.host.app, field: item.snapshot.host.field),
                                                     keyboard: keyboard && selection.selected == item.id,
                                                     rowKey: rowKey, selected: selection.explicitRow == item.id))
        }
        panel(list, at: summaryCardAnchor(edge), in: overlay)
        if overlay.isVisible {
            card = .summary
            keyboardSelection = selection
        }
    }

    private func copy(_ item: Suggestion, correctedSentence: Bool = false) {
        guard valid(item) else { return }
        guard let range = Range(item.edit.range, in: item.snapshot.sentence.text) else { invalidate(); return }
        let text = correctedSentence ? item.snapshot.sentence.text.replacingCharacters(in: range, with: item.edit.new) : item.edit.new
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
        closeCard()
    }

    private func dismiss(_ item: Suggestion) {
        guard suggestion(item.id) != nil else { return }
        if item.snapshot.host.isNotesObservation, !valid(item) { return }
        let wasSummary = card == .summary
        checkStatus.dismissSuggestion()
        suggestions.removeAll { $0.id == item.id }
        geometry.removeAll(); hideMarks(); closeCard()
        if suggestions.isEmpty { summaryButton.orderOut(nil) }
        else { refreshLayout(); if wasSummary { showSummary() } }
    }

    private func more(_ item: Suggestion) {
        guard !item.snapshot.host.isNotesObservation, valid(item),
              let edge = summaryAnchor(item.snapshot.host.viewport() ?? item.snapshot.host.windowViewport) else { return }
        closeCard()
        let phrase = item.edit.phrase(in: item.snapshot.sentence.text)
        let keyboard = KeywordListener.shared.isRunning
        let writes = suggestionView(item, replacement: writableReplacement(item, forPresentation: true),
                                    insertable: InputFieldBridge.canWriteAtSelection(in: item.snapshot.host.app, field: item.snapshot.host.field),
                                    keyboard: keyboard)
        let details = row([], buttons: [
            (L10n.text("Copy corrected sentence"), { [weak self] in self?.copy(item, correctedSentence: true) }),
            (L10n.text("Report false alarm"), { [weak self] in
                guard let self, self.valid(item) else { return }
                self.feedback(.falseAlarm, item.id, item.edit, item.snapshot); self.dismiss(item)
            }),
            (L10n.format("Protect “%@” in this app", item.edit.old), { [weak self] in self?.save(item, item.edit.old, nil) }),
            (L10n.format("Save correction for “%@” in this app", phrase), { [weak self] in self?.save(item, phrase, item.edit) }),
            (L10n.text("Check again locally"), { [weak self] in
                guard let self, self.valid(item) else { return }
                let sentence = item.snapshot.sentence
                let span = NSRange(location: sentence.offset, length: sentence.text.utf16.count)
                let target = InstructionInsertionTarget.capture(in: item.snapshot.host.app, anchor: span, matching: sentence.text)
                self.invalidate()
                SelectionAIPanel.shared.openLocalProofreading(sentence.text, scope: item.snapshot.host.scope, deep: true, target: target)
            })])
        let view = NSStackView(views: [writes, details])
        view.orientation = .vertical
        view.alignment = .leading
        panel(view, at: summaryCardAnchor(edge), in: overlay)
        if overlay.isVisible { card = .more(item.id) }
    }

    private func save(_ item: Suggestion, _ phrase: String, _ edit: ProofreadEdit?) {
        guard !item.snapshot.host.isNotesObservation, valid(item) else { return }
        do { try store?.saveTerm(scope: item.snapshot.host.scope, phrase: phrase, edit: edit) }
        catch { status = L10n.text("Could not save the dictionary entry.") }
        dismiss(item)
    }
    private func feedback(_ vote: ProofreadFeedbackStore.Vote, _ id: UUID, _ edit: ProofreadEdit, _ snap: ProofreadSnapshot) {
        guard !snap.host.isNotesObservation, let store else { return }
        do { try store.vote(vote, id: id, scope: snap.host.scope, text: snap.sentence.text, edit: edit) }
        catch { status = L10n.text("Could not record feedback."); return }
        idle?.cancel()
        idle = Task {
            do {
                try await Task.sleep(nanoseconds: 3_000_000_000)
                guard !pressureLimited, let url = Bundle.main.url(forResource: "proofread-replay", withExtension: "json") else { return }
                let frozen = try JSONDecoder().decode([ProofreadReplayCase].self, from: Data(contentsOf: url))
                if try store.updatePolicy(scope: snap.host.scope, frozen: frozen) {
                    assessment = L10n.text("Offline replay passed. This app’s suggestion threshold was updated.")
                }
            } catch { }
        }
    }
    @discardableResult
    private func confirm(_ item: Suggestion, isEventValid: @escaping () -> Bool = { true }) -> Bool {
        guard isEventValid(), confirmation.applying == nil, let replacement = writableReplacement(item),
              isEventValid(), confirmation.claim(item.id) else { return false }
        finishConfirmation(item, replacement: replacement, isEventValid: isEventValid)
        return true
    }

    private func finishConfirmation(_ item: Suggestion, replacement: ProofreadSnapshot.Replacement,
                                    alreadyDispatched: Bool = false, isEventValid: @escaping () -> Bool) {
        pendingAnalysis.clear()
        job?.cancel(); job = nil
        checkDeadline?.cancel(); checkDeadline = nil
        checkStatus.interrupt(.unverified)
        statusPanel.hide()
        let previous = suggestions
        let previousUndo = undoHistory
        closeCard(); hideMarks(); summaryButton.orderOut(nil); undoPanel.orderOut(nil)
        let token = revision
        let interaction = hostInteraction
        Task {
            defer {
                if alreadyDispatched { ResultWriteClaim.end() }
                confirmation.finish()
            }
            let snapshot = item.snapshot
            let valid = { self.hostInteraction == interaction && isEventValid() && self.current(token, snapshot.host) }
            let outcome = alreadyDispatched ? snapshot.verifyWrite(item.edit, prepared: replacement, valid: valid)
                : await snapshot.apply(item.edit, prepared: replacement, valid: valid)
            let sameRevision = revision == token
            switch outcome {
            case .notWritten:
                status = L10n.text("No correction was sent. You can copy the corrected sentence.")
                if sameRevision {
                    if item.snapshot.verifiedSample(requireSameSelection: false) != nil { refreshLayout() }
                    else { invalidate() }
                }
            case .uncertain:
                if sameRevision { invalidate() }
                status = L10n.text("The correction could not be verified. Check the original app.")
                if sameRevision, item.snapshot.host.same(as: ProofreadHost.focused(item.snapshot.host.app)) {
                    seedObservation(in: item.snapshot.host)
                }
            case .verified(let after):
                if sameRevision { invalidate() }
                status = L10n.text("Correction verified.")
                feedback(.accepted, item.id, item.edit, item.snapshot)
                guard sameRevision else { return }
                lastSample = after.sample; changes.adoptVerifiedWrite(after.sample)
                if previousUndo.last?.after.sample.sameText(as: snapshot.sample) == true { undoHistory = Array(previousUndo.suffix(4)) }
                undoHistory.append((item, after, replacement.formatting))
                checkStatus.recordVerifiedWrite(NSRange(location: replacement.target.location, length: item.edit.new.utf16.count))
                suggestions = previous.compactMap { option in
                    guard option.id != item.id,
                          let revised = option.snapshot.sentence.rebasing(option.edit, after: item.edit,
                                                                         in: item.snapshot.sentence, updated: after.sentence) else { return nil }
                    let offset = revised.sentence.offset - after.sample.offset
                    guard offset >= 0, let range = Range(NSRange(location: offset, length: revised.sentence.text.utf16.count), in: after.sample.text),
                          after.sample.text[range].utf16.elementsEqual(revised.sentence.text.utf16) else { return nil }
                    return Suggestion(id: option.id, edit: revised.edit,
                                      snapshot: ProofreadSnapshot(host: after.host, sentence: revised.sentence, sample: after.sample))
                }
                refreshLayout()
            }
        }
    }

    private func showUndo(_ item: Suggestion, after: ProofreadSnapshot, visible: NSRange?, viewport: CGRect?) {
        guard InputFieldBridge.hasHostBoundWriteTransaction else { undoPanel.orderOut(nil); return }
        let edit = ProofreadEdit(old: item.edit.new, new: item.edit.old,
                                 range: NSRange(location: item.edit.range.location, length: item.edit.new.utf16.count),
                                 confidence: 1, source: item.edit.source)
        let anchor: CGRect
        if case .marks(let rects) = after.geometry(edit, visible: visible, viewport: viewport), let rect = rects.first {
            anchor = SelectionAIPanel.screenRect(for: rect)
        } else if let edge = summaryAnchor(viewport ?? after.host.windowViewport) {
            anchor = edge
        } else {
            undoPanel.orderOut(nil)
            return
        }
        let view = undoPanel.isVisible ? undoPanel.contentView : nil
        let title = L10n.format("Select “%@”, then click Undo correction.", item.edit.new)
        panel(view ?? row([NSTextField(labelWithString: title)], buttons: [
            (L10n.text("Undo correction"), { [weak self] in self?.reverse(edit) })
        ]), at: anchor, in: undoPanel)
    }

    private func reverse(_ edit: ProofreadEdit) {
        guard let undo, let replacement = undo.after.replacement(edit), replacement.formatting == undo.formatting,
              confirmation.claim(undo.item.id) else {
            status = L10n.text("Select the exact corrected text in the original field to undo it.")
            return
        }
        let token = revision
        let interaction = hostInteraction
        closeCard()
        checkStatus.interrupt(.unverified)
        pendingAnalysis.clear()
        statusPanel.hide()
        Task {
            defer { confirmation.finish() }
            let previousUndo = undoHistory.dropLast()
            let valid = {
                self.hostInteraction == interaction && self.current(token, undo.after.host)
            }
            switch await undo.after.apply(edit, prepared: replacement, valid: valid) {
            case .verified(let restored):
                guard revision == token else { return }
                invalidate()
                lastSample = restored.sample; changes.adoptVerifiedWrite(restored.sample)
                checkStatus.recordVerifiedWrite(NSRange(location: replacement.target.location, length: edit.new.utf16.count))
                feedback(.undone, undo.item.id, undo.item.edit, undo.item.snapshot)
                status = L10n.text("Undo verified.")
                if previousUndo.last?.after.sample.sameText(as: restored.sample) == true { undoHistory = Array(previousUndo); refreshLayout() }
            case .notWritten:
                if revision == token { invalidate() }
                status = L10n.text("Undo could not be applied safely. Check the original app.")
            case .uncertain:
                if revision == token { invalidate() }
                status = L10n.text("Undo could not be verified. Check the original app.")
            }
        }
    }
}

final class ProofreadButton: NSButton {
    private let invoke: () -> Void
    init(title: String, perform: @escaping () -> Void) {
        invoke = perform
        super.init(frame: .zero)
        self.title = title; bezelStyle = .rounded; controlSize = .small
        target = self; action = #selector(pressed)
        setAccessibilityLabel(title)
    }
    required init?(coder: NSCoder) { nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    @objc private func pressed() { invoke() }
}
