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
    private var reconciliation: Task<Void, Never>?, hoverExit: Task<Void, Never>?, tabFailure: Task<Void, Never>?
    private var notification: NSObjectProtocol?, prefs: NSObjectProtocol?, inputSource: NSObjectProtocol?
    private var observer: AXObserver?, host: ProofreadHost?, observedField: AXUIElement?
    private var monitor: Any?, poll: Timer?, pressure: DispatchSourceMemoryPressure?
    private var preferenceSignature = "", layoutAfter = TimeInterval.zero
    private var schedule = ProofreadReconciliation()
    private var changes = ProofreadTextChanges()
    private var pendingAnalysis = ProofreadPendingAnalysis()
    private var lastSample: ProofreadTextSample?
    private let browserAccess = BrowserSelectionAccess()
    private var checkStatus = ProofreadCheckStatus()
    private var checkDeadline: Task<Void, Never>?
    private var modelObserver: AnyCancellable?
    private var modelIssue: String?
    @Published private(set) var modelAvailability = ProofreadModelAvailability.preparing
    @Published private(set) var modelDownloadProgress: Double?
    private var trackedApp: NSRunningApplication?, trackedTrust = false
    private var statusEditor: ProofreadEditorFocus?
    private var statusPlacementUnavailable = false
    private lazy var statusPanel: ProofreadStatusPanel = ProofreadStatusPanel(
        toggle: { [weak self] in self?.toggleCheckDetails() }, perform: { [weak self] action in
            guard let self else { return }
            self.statusPanel.closeDetails()
            self.performCheckAction(action, for: self.trackedApp)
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
    private var keyboardWritableRows = Set<UUID>()
    private var hoveredAt: CGPoint?
    private var confirmation = ProofreadConfirmation()
    private var tabReplacement: ProofreadSnapshot.Replacement?
    private var tabSelections: [ProofreadTabSelection] = []
    private var tabMouseDragged = false
    private lazy var tabFailurePanel = ProofreadPanel.make()
    #if NC_APP_TEST
    struct TabRecoveryFixture {
        let app: NSRunningApplication
        let focus: () -> ProofreadEditorFocus?
        let documentMatches: () -> Bool?
        let range: () -> NSRange?
        let selectedText: () -> String?
        let restore: (ProofreadTabSelection) -> ProofreadTabSelection.Restore
        let hint: () -> Void
        var position: ((CGPoint) -> Int?)? = nil
    }
    var tabRecoveryFixture: TabRecoveryFixture?
    var tabAttemptFixture: ((CGEvent) -> Bool)?
    func expireTabFixture() { invalidate() }
    #endif
    private var hostInteraction = 0
    private var prewriteSelection: (caret: Int, target: NSRange)?
    private var copyOnly = Set<UUID>()
    private var undoHistory: [(item: Suggestion, after: ProofreadSnapshot, automatic: Bool)] = []
    private var undo: (item: Suggestion, after: ProofreadSnapshot, automatic: Bool)? { undoHistory.last }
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

    init(defaults: UserDefaults = .standard, engine: LocalProofreader = .shared, store: ProofreadFeedbackStore? = nil) {
        self.defaults = defaults
        self.engine = engine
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

    func checkReport(for app: NSRunningApplication?, revalidate: Bool = false) -> ProofreadCheckReport {
        if let gate = checkGate(for: app) { return ProofreadCheckReport(phase: gate) }
        let process = app?.processIdentifier
        guard let process, process == trackedApp?.processIdentifier,
              process == NSWorkspace.shared.frontmostApplication?.processIdentifier,
              !SelectionAIPanel.shared.isShowingWritingPanel else { return ProofreadCheckReport(phase: .unreadable) }
        if let host, checkStatus.binding?.process == process {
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
                guard host.textSample(canRead: { allowed(host) })?.sameText(as: sample) == true,
                      host.compositionState(canRead: { allowed(host) }) == .committed else {
                    suspendObservation()
                    return ProofreadCheckReport(phase: .unverified)
                }
            }
        } else {
            return ProofreadCheckReport(phase: checkStatus.interruption ?? .unreadable)
        }
        let record = checkStatus.current
        var phase = record?.phase ?? checkStatus.interruption ?? .waiting
        if criticalPressure { phase = .memoryPressure }
        else if [.waiting, .settling, .checking, .unverified, .modelUnavailable].contains(phase),
                let model = modelAvailability.checkPhase {
            phase = model
        }
        return ProofreadCheckReport(phase: phase, record: record, previous: checkStatus.previous,
                                    placementUnavailable: statusPlacementUnavailable, downloadProgress: modelDownloadProgress,
                                    modelIssue: modelIssue)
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
        case .unreadable where inputEvent == .paused(.textUnavailable): return .checkSelection
        default: return report.phase.retryable ? .retry : nil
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

    func retryCurrentSentence(for app: NSRunningApplication?) -> Bool {
        guard let app, let host, app.processIdentifier == host.app.processIdentifier, allowed(host),
              !criticalPressure, modelAvailability == .ready, confirmation.applying == nil, job == nil,
              host.same(as: ProofreadHost.focused(app, canRead: { allowed(host) })) else { return false }
        guard host.compositionState(canRead: { allowed(host) }) == .committed,
              let sample = host.textSample(canRead: { allowed(host) }),
              host.compositionState(canRead: { allowed(host) }) == .committed else { return false }
        if let baseline = lastSample, !sample.sameText(as: baseline) || checkStatus.current?.phase == .settling {
            deferReconciliation(by: ProofreadReconciliation.notificationDelay)
            return true
        }
        let outstanding = pendingAnalysis.matching(sample)
        let range = outstanding?.range ?? NSRange(location: sample.cursor, length: 0)
        let request = outstanding ?? ProofreadAnalysisRequest(sample: sample, range: range, excluded: changes.untrustedRanges)
        invalidate(reason: nil)
        changes.reset(to: sample)
        lastSample = sample
        checkStatus.newVersion()
        checkStatus.setRange(range)
        check(request, in: host, onlyCurrentSentence: outstanding == nil)
        deferReconciliation(by: 0)
        return true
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
        guard composition == .committed, ProcessInfo.processInfo.systemUptime >= layoutAfter else {
            statusPanel.hide()
            return
        }
        guard let frames = editor.frames(), !frames.viewport.isEmpty, !frames.viewport.isInfinite else {
            statusPanel.hide()
            statusPlacementUnavailable = true
            return
        }
        statusPlacementUnavailable = false
        let report = checkReport(for: editor.app)
        statusPlacementUnavailable = !statusPanel.render(report, action: checkAction(for: report, in: editor.app),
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
                self.relinquishTabRestoration()
                self.suspendObservation()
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

    private func prepareModel() {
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
                try await engine.warm()
                guard token == warmID, mayPrepareModel, !Task.isCancelled else { return }
                updateCheckModelAvailability(.ready)
            } catch {
                guard token == warmID, mayPrepareModel, !Task.isCancelled else { return }
                if case ProofreadFailure.memoryPressure = error {
                    updateCheckModelAvailability(.preparing, issue: ProofreadCheckPhase.memoryPressure.title)
                } else {
                    updateCheckModelAvailability(.unavailable, issue: error.localizedDescription)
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
        suggestions.removeAll(); geometry.removeAll(); undoHistory.removeAll(); copyOnly.removeAll()
        hideMarks(); summaryButton.orderOut(nil); undoPanel.orderOut(nil); closeCard()
    }

    private func detach() {
        hostInteraction &+= 1
        relinquishTabRestoration()
        tabFailure?.cancel(); tabFailure = nil
        tabFailurePanel.orderOut(nil)
        invalidate()
        if let observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes) }
        observer = nil; host = nil; observedField = nil
        trackedApp = nil; statusEditor = nil; statusPlacementUnavailable = false
        checkStatus.bind(nil); inputEvent = nil; statusPanel.hide()
        resetObservation()
    }

    private func resetObservation() {
        changes.reset(to: nil); lastSample = nil
        pendingAnalysis.clear()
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

    private func bindField(_ live: ProofreadHost) {
        clearField()
        observedField = live.field
        fieldNotifications.forEach { _ = watch(live.field, $0) }
        windowNotifications.forEach { _ = watch(live.window, $0) }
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
        relinquishTabRestoration()
        invalidate(); resetObservation()
        if let observer, let observedField {
            for name in fieldNotifications {
                AXObserverRemoveNotification(observer, observedField, name as CFString)
            }
        }
        if let observer, let host {
            for name in windowNotifications { AXObserverRemoveNotification(observer, host.window, name as CFString) }
        }
        host = nil; observedField = nil
        checkStatus.bind(nil); inputEvent = nil; statusPanel.hide()
    }

    private func input(_ event: NSEvent) {
        guard host != nil || statusEditor != nil else { return }
        switch event.type {
        case .scrollWheel:
            noteHostInteraction()
            deferLayout()
        case .leftMouseDragged:
            noteHostInteraction()
            statusPanel.hide()
        case .mouseMoved:
            updateHover()
        default:
            // Panel clicks are local events. A host click closes any active card;
            // AX observes whether it moved the caret, switched fields or committed text.
            noteHostInteraction()
            closeCard()
            statusPanel.hide()
            deferReconciliation(by: ProofreadReconciliation.notificationDelay)
        }
    }

    func noteHostInteraction() {
        if confirmation.applying != nil { hostInteraction &+= 1 }
    }

    private func deferLayout() {
        guard statusEditor != nil || !suggestions.isEmpty || undo != nil || summaryButton.isVisible else { return }
        layoutAfter = ProcessInfo.processInfo.systemUptime + 0.09
        statusPanel.hide()
        hideMarks(); geometry.removeAll(); summaryButton.orderOut(nil); undoPanel.orderOut(nil); closeCard()
        deferReconciliation(by: 0.09)
    }

    func rememberTabSelection(_ selection: ProofreadTabSelection) {
        tabSelections.removeAll { previous in
            previous.host.app.isTerminated || (previous.host.same(as: selection.host) && previous.target == selection.target &&
                (selection.writtenRange == nil || previous.writtenRange != nil))
        }
        for index in tabSelections.indices where tabSelections[index].host.same(as: selection.host) {
            tabSelections[index].relinquishRestoration()
        }
        tabSelections.append(selection)
    }

    func relinquishTabRestoration() {
        tabMouseDragged = false
        for index in tabSelections.indices { tabSelections[index].relinquishRestoration() }
    }

    private func beginTabPositioning(targetPID: Int64, selecting: Bool, at point: CGPoint? = nil) {
        _ = recoverTabSelection(targetPID: targetPID, check: .positioning(selecting: selecting), pointer: point)
        for index in tabSelections.indices where !tabSelections[index].isPositioning {
            tabSelections[index].relinquishRestoration()
        }
    }

    func beforeTabRecoveryInput(_ event: CGEvent) {
        guard !tabSelections.isEmpty else { return }
        let pid = event.getIntegerValueField(.eventTargetUnixProcessID)
        switch event.type {
        case .leftMouseDown:
            tabMouseDragged = false
            beginTabPositioning(targetPID: pid, selecting: event.flags.contains(.maskShift) ||
                                event.getIntegerValueField(.mouseEventClickState) > 1, at: event.location)
        case .leftMouseDragged:
            tabMouseDragged = true
        case .leftMouseUp:
            if tabMouseDragged {
                _ = recoverTabSelection(targetPID: pid, check: .drag(endingAt: nil), pointer: event.location)
            }
            tabMouseDragged = false
        case .rightMouseDown, .otherMouseDown:
            relinquishTabRestoration()
        case .keyDown where event.getIntegerValueField(.keyboardEventKeycode) != 48:
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            if [115, 116, 119, 121, 123, 124, 125, 126].contains(code) {
                beginTabPositioning(targetPID: pid, selecting: event.flags.contains(.maskShift))
            } else {
                // Let the host handle the key after removing any selection
                // we can still prove we own.
                if code != 53, tabSelections.contains(where: { $0.canRestore }) {
                    _ = recoverTabSelection(targetPID: pid)
                }
                relinquishTabRestoration()
                for index in tabSelections.indices { tabSelections[index].forgetUserSelection() }
            }
        default: break
        }
    }

    // Nil means there is no claim on this focused editor. A recovered editor
    // receives the physical Tab without starting another proofreading write.
    private func recoverTabSelection(targetPID: Int64 = 0, showHint: Bool = false,
                                     check: ProofreadTabSelection.Check = .passive,
                                     takeOverID: UUID? = nil, pointer: CGPoint? = nil) -> ProofreadTabSelection.Decision? {
        guard !tabSelections.isEmpty else { return nil }
        tabSelections.removeAll { $0.host.app.isTerminated }
        let takeOverHost = takeOverID.flatMap { id in tabSelections.first(where: { $0.id == id })?.host }
        if takeOverID != nil, takeOverHost == nil { return nil }
        #if NC_APP_TEST
        let fixture = tabRecoveryFixture
        let app = fixture?.app ?? NSWorkspace.shared.frontmostApplication
        #else
        let app = NSWorkspace.shared.frontmostApplication
        #endif
        guard let app, targetPID == 0 || targetPID == Int64(app.processIdentifier) else {
            relinquishTabRestoration()
            return nil
        }
        guard tabSelections.contains(where: { $0.host.app.processIdentifier == app.processIdentifier }) else {
            relinquishTabRestoration()
            return nil
        }
        let timeout: Float = 0.012
        let deadline = ProcessInfo.processInfo.systemUptime + 0.068
        let system = AXUIElementCreateSystemWide()
        guard AXUIElementSetMessagingTimeout(system, timeout) == .success else {
            relinquishTabRestoration()
            return nil
        }
        defer { AXUIElementSetMessagingTimeout(system, 0) }
        func permitted() -> Bool {
            ProcessInfo.processInfo.systemUptime < deadline
                && AXIsProcessTrusted() && !IsSecureEventInputEnabled()
                && SelectionScope.passesAppList(ProofreadHost.identity(app), in: defaults)
                && NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier
        }
        let focus: ProofreadEditorFocus?
        #if NC_APP_TEST
        if let fixture { focus = fixture.focus() }
        else { focus = ProofreadHost.focusedTabEditor(app, timeout: timeout, permitted: permitted) }
        #else
        focus = ProofreadHost.focusedTabEditor(app, timeout: timeout, permitted: permitted)
        #endif
        // A focus change ends permission to restore, but the original field
        // may still carry our selection when the user returns.
        for index in tabSelections.indices where !tabSelections[index].host.editorFocus.same(as: focus) {
            tabSelections[index].relinquishRestoration()
        }
        var restored = false
        var observed = false
        var protected: ProofreadTabSelection?
        var readbacks: [String?: (documentMatches: Bool?, range: NSRange?)] = [:]
        for index in tabSelections.indices.reversed() where tabSelections[index].host.editorFocus.same(as: focus) {
            var pending = tabSelections[index]
            if let takeOverHost, !pending.host.same(as: takeOverHost) { continue }
            func verifiedRange(_ range: () -> NSRange?, selectedText: () -> String?) -> NSRange? {
                guard let current = range() else { return nil }
                if current.length != 0 { return current }
                // AX can report the caret before its selected-text readback
                // agrees. A contradictory read cannot restore native Tab.
                return selectedText() == "" && range() == current ? current : nil
            }
            func readSelection() -> (Bool?, NSRange?) {
            #if NC_APP_TEST
                if let fixture { return (fixture.documentMatches(), verifiedRange(fixture.range, selectedText: fixture.selectedText)) }
            #endif
                guard permitted() else { return (nil, nil) }
                let documentMatches = pending.host.tabDocumentMatches()
                guard documentMatches == true else { return (documentMatches, nil) }
                return (documentMatches, verifiedRange({ permitted() ? pending.host.selectedRange : nil },
                    selectedText: { permitted() ? pending.host.tabSelectedText() : nil }))
            }
            let (documentMatches, range) = readbacks[pending.host.document] ?? readSelection()
            readbacks[pending.host.document] = (documentMatches, range)
            if documentMatches == false {
                tabSelections[index].relinquishRestoration()
                continue
            }
            if takeOverID != nil, documentMatches != true { continue }
            observed = true
            var verifiedCheck = check
            func position(_ point: CGPoint) -> Int? {
                guard documentMatches == true else { return nil }
                #if NC_APP_TEST
                if let fixture { return fixture.position?(point) }
                #endif
                return permitted() ? pending.host.tabPosition(at: point, system: system) : nil
            }
            if let pointer {
                switch check {
                case .positioning(let selecting, _):
                    let anchor = position(pointer)
                    let inTarget = anchor.map { $0 >= pending.target.location && $0 <= NSMaxRange(pending.target) } == true
                    verifiedCheck = .positioning(selecting: selecting && inTarget, anchor: anchor)
                case .drag:
                    verifiedCheck = .drag(endingAt: position(pointer))
                default: break
                }
            }
            let decision = pending.resolve(documentMatches == true ? range : nil, check: verifiedCheck) { selection in
                guard confirmation.applying == nil, ResultWriteClaim.begin() else { return .notDispatched }
                defer { ResultWriteClaim.end() }
                #if NC_APP_TEST
                if let fixture { return fixture.restore(selection) }
                #endif
                return selection.restoreCaret(timeout: timeout, permitted: { permitted() && self.allowed(selection.host) })
            }
            tabSelections[index] = pending
            if decision == .protect, protected == nil { protected = pending }
            if decision == .restored {
                restored = true
                readbacks[pending.host.document] = (true, pending.caret)
            }
            ProofreadTrace.record("tab-recovery", "scoped decision=\(decision) range-readable=\(range != nil)")
        }
        if let protected {
            if showHint { showTabFailure(protected) }
            return .protect
        }
        if observed, let tabFailure {
            tabFailure.cancel()
            self.tabFailure = nil
            tabFailurePanel.orderOut(nil)
        }
        return restored ? .restored : nil
    }

    func routeKey(_ event: CGEvent) -> Bool {
        if ProofreadConfirmation.isUnmodifiedTab(event),
           let recovery = recoverTabSelection(targetPID: event.getIntegerValueField(.eventTargetUnixProcessID), showHint: true, check: .tab) {
            return recovery == .protect
        }
        #if NC_APP_TEST
        if let tabAttemptFixture { return tabAttemptFixture(event) }
        #endif
        guard event.type == .keyDown, confirmation.applying == nil else { return false }
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        let target = event.getIntegerValueField(.eventTargetUnixProcessID)
        if key == 53 || card == .summary { closeCard() }
        if key == 53 || key == 48 { statusPanel.closeDetails() }
        defer {
            if let app = trackedApp, key != 53, target == 0 || target == Int64(app.processIdentifier) {
                statusPanel.hide()
                deferReconciliation(by: ProofreadReconciliation.notificationDelay)
            }
        }
        guard ProofreadConfirmation.isPlainTab(event) else { return false }
        guard let advertised = tabReplacement, confirmation.tabTarget != nil else {
            if card != nil {
                ProofreadTrace.record("tab", "passed-through click-only")
                closeCard()
            }
            return false
        }
        guard let expected = confirmation.tabSuggestion(for: event, validate: { id in
            guard let item = suggestion(id), overlay.isVisible, case .inline(id, _) = card else { return false }
            let target = event.getIntegerValueField(.eventTargetUnixProcessID)
            return (target == 0 || target == Int64(item.snapshot.host.app.processIdentifier)) && hoverContainsPointer() &&
                allowed(item.snapshot.host) && HostShortcutInputSource.current == .layout &&
                ProofreadConfirmation.supportsTab(in: item.snapshot.host.scope, hasWebArea: item.snapshot.host.page != nil)
        }), let item = suggestion(expected), !copyOnly.contains(item.id) else {
            closeCard()
            ProofreadTrace.record("tab", "passed-through")
            return false
        }
        let started = ProcessInfo.processInfo.systemUptime
        let timeout: Float = 0.012
        let token = revision
        let interaction = hostInteraction
        let version = cardVersion
        guard let inputSourceID = HostShortcutInputSource.currentID else { closeCard(); return false }
        func sameKeyboardLayout() -> Bool {
            HostShortcutInputSource.current == .layout && HostShortcutInputSource.currentID == inputSourceID
        }
        let system = AXUIElementCreateSystemWide()
        guard AXUIElementSetMessagingTimeout(system, timeout) == .success else { return false }
        defer { AXUIElementSetMessagingTimeout(system, 0) }
        func permitted(until elapsed: TimeInterval) -> Bool {
            ProcessInfo.processInfo.systemUptime < started + elapsed &&
                hostInteraction == interaction && cardVersion == version && current(token, item.snapshot.host) &&
                sameKeyboardLayout()
        }
        guard let prepared = item.snapshot.replacement(item.edit, checkPaste: false, timeout: timeout, canRead: {
            permitted(until: 0.065)
        }), prepared.formatting == advertised.formatting, permitted(until: 0.065),
              ResultWriteClaim.begin() else {
            closeCard()
            ProofreadTrace.record("tab", "passed-through preflight")
            return false
        }
        guard confirmation.claim(item.id, requiresTabTarget: true) else {
            ResultWriteClaim.end()
            closeCard()
            return false
        }
        // Finish the single native AX dispatch or prove a clean rollback before
        // returning from the tap. Never synthesize another Tab.
        var pending = ProofreadTabSelection(host: item.snapshot.host, sample: item.snapshot.sample,
                                           target: prepared.target, inputSource: inputSourceID, anchor: overlay.frame)
        let disposition = item.snapshot.dispatchTab(item.edit, prepared: prepared, timeout: timeout, recovery: &pending,
                                                    canWrite: { permitted(until: 0.100) },
                                                    canRestore: { permitted(until: 0.145) })
        let elapsed = (ProcessInfo.processInfo.systemUptime - started) * 1000
        ProofreadTrace.record("tab", "\(disposition) elapsed-ms=\(elapsed)")
        switch disposition {
        case .pass:
            if pending.caretRestored { rememberTabSelection(pending) }
            ResultWriteClaim.end()
            confirmation.finish()
            closeCard()
        case .selectionUncertain:
            ResultWriteClaim.end()
            confirmation.finish()
            invalidate()
            rememberTabSelection(pending)
            showTabFailure(pending)
        case .dispatched(let acknowledged):
            pending.writtenRange = NSRange(location: prepared.target.location, length: item.edit.new.utf16.count)
            pending.sawTarget = true
            rememberTabSelection(pending)
            finishConfirmation(item, replacement: prepared, automatic: false, tab: (pending.id, acknowledged),
                               isEventValid: sameKeyboardLayout)
        }
        return disposition.consumesOriginalPress
    }

    private var keyboardSuggestion: Suggestion? {
        guard overlay.isVisible else { return nil }
        switch card {
        case .inline(let id, _): return hoverContainsPointer() ? suggestion(id) : nil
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
        // Full document identity (including the Notes Apple event) is checked off the tap.
        guard host.editorFocus.same(as: ProofreadHost.focusedEditor(app, applicationTimeout: timeout, canRead: permitted)),
              host.compositionState(canRead: permitted) == .committed,
              host.textSample(canRead: permitted) == item.snapshot.sample,
              host.compositionState(canRead: permitted) == .committed else { return false }
        return permitted()
    }

    func routeResultKey(_ action: ResultWriteAction, in app: NSRunningApplication,
                        isEventValid: @escaping () -> Bool) -> Bool {
        guard confirmation.applying == nil, let item = keyboardSuggestion, keyboardWritableRows.contains(item.id),
              !copyOnly.contains(item.id), canRouteKeyboard(for: item, in: app, isEventValid: isEventValid) else { return false }
        let token = revision
        let version = cardVersion
        Task { @MainActor in
            guard self.revision == token, self.cardVersion == version, self.keyboardSuggestion?.id == item.id,
                  isEventValid(), self.valid(item), isEventValid() else { return }
            if action == .insert { self.insertSuggestion(item, isEventValid: isEventValid) }
            else if !self.confirm(item, isEventValid: isEventValid), isEventValid(), self.cardVersion == version {
                self.status = L10n.text(ResultWriteAction.unavailable)
                self.copyOnly.insert(item.id)
                if case .inline(_, let anchor) = self.card { self.show(item, at: anchor) }
                else { self.showSummary() }
            }
        }
        return true
    }

    private func changed(_ element: AXUIElement, _ name: String) {
        ProofreadTrace.record("ax-event", name)
        if [kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification, kAXUIElementDestroyedNotification].contains(name) {
            relinquishTabRestoration()
            tabFailurePanel.orderOut(nil)
            if name == kAXUIElementDestroyedNotification {
                tabSelections.removeAll { CFEqual($0.host.field, element) || CFEqual($0.host.window, element) }
            }
            if name == kAXUIElementDestroyedNotification, let observedField, CFEqual(observedField, element) {
                clearField()
            } else {
                noteHostInteraction()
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
        if name == kAXSelectedTextChangedNotification, confirmation.applying == nil,
           tabSelections.contains(where: { $0.host.same(as: host) }) {
            _ = recoverTabSelection(showHint: true)
        }
        if confirmation.applying != nil {
            if name == kAXSelectedTextChangedNotification, let claim = prewriteSelection {
                // Read each reported move while waiting for our own selection.
                // Loss of evidence also ends the claim.
                if let selection = AXText.range(of: host.field),
                   (selection.location == claim.caret && selection.length == 0) ||
                   (selection.location == claim.target.location && selection.length == claim.target.length) { return }
                ProofreadTrace.record("selection", "\(host.scope) external-selection-or-unverifiable")
                noteHostInteraction()
            }
            return
        }
        if name == kAXValueChangedNotification {
            changes.reportValueChange()
            for index in tabSelections.indices where tabSelections[index].host.same(as: host) {
                tabSelections[index].mayRestore = false
            }
        }
        deferLayout()
        deferReconciliation(by: ProofreadReconciliation.notificationDelay)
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
        if confirmation.applying == nil, tabSelections.contains(where: { $0.canRestore }) {
            _ = recoverTabSelection()
        }
        guard enabled || ProofreadPreferences.showsStatus(in: defaults) else { return }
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
        guard schedule.isDue(at: now) else { return }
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
        browserAccess.update(for: app)
        var pause = ProofreadInputPause.focusUnavailable
        guard let editor = ProofreadHost.focusedEditor(app, onPause: { pause = $0 }, canRead: { mayInspect(app) }) else {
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
            reportPause(denial)
            // The badge can offer enable/resume using structural metadata only.
            if ProofreadPreferences.showsStatus(in: defaults) {
                refreshCheckLayout(for: editor, composition: ProofreadHost.composition(of: editor, canRead: { mayInspect(app) }))
            }
            return
        }
        guard let host = ProofreadHost.bound(to: editor, onPause: { pause = $0 }, canRead: { mayInspect(app) }),
              allowed(host) else {
            rejectFocusedEditor(pause)
            return
        }
        if !host.same(as: self.host) { bindField(host) }
        let state = host.compositionState(canRead: { allowed(host) })
        guard state == .committed else {
            pauseForComposition(state)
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
            else if previous != sample { updateSelection(in: sample) }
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

    private func rejectFocusedEditor(_ reason: ProofreadInputPause) {
        if host != nil { clearField() }
        statusEditor = nil
        statusPanel.hide()
        reportPause(reason)
        if reason == .privateField {
            status = L10n.text("Live proofreading skips secure, sensitive, search, and address fields.")
        }
    }

    private func updateSelection(in sample: ProofreadTextSample) {
        suggestions = suggestions.map { item in
            Suggestion(id: item.id, edit: item.edit,
                       snapshot: ProofreadSnapshot(host: item.snapshot.host, sentence: item.snapshot.sentence, sample: sample))
        }
        undoHistory.removeAll()
        undoPanel.orderOut(nil)
        closeCard()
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
            guard reference.verifiedSample(requireSameSelection: false, canRead: { self.current(token, host) }) != nil else {
                self.abandonCheck(receipt)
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
                @MainActor func verifiedSample(_ snapshot: ProofreadSnapshot) -> ProofreadTextSample? {
                    guard checkStatus.owns(receipt) else { return nil }
                    return snapshot.verifiedSample(requireSameSelection: false, canRead: { current(token, host) })
                }
                ProofreadTrace.record("feedback-store", "\(host.scope) opening")
                guard let store else {
                    ProofreadTrace.record("candidates", "\(host.scope) feedback-store-unavailable")
                    checkStatus.finish(receipt, with: .feedbackUnavailable, at: ProcessInfo.processInfo.systemUptime)
                    status = ProofreadCheckPhase.feedbackUnavailable.title
                    return
                }
                ProofreadTrace.record("feedback-store", "\(host.scope) ready")
                for sentence in sentences {
                    let snap = ProofreadSnapshot(host: host, sentence: sentence, sample: sample)
                    guard verifiedSample(snap) != nil else { abandonCheck(receipt); return }
                    analyses += 1
                    ProofreadTrace.record("analysis-bounds", "\(host.scope) change=\(request.range) " +
                        "sentence-offset=\(sentence.offset) sentence-length=\(sentence.text.utf16.count) " +
                        "context-length=\(sentence.context.utf16.count) excluded=\(request.excluded.count)")
                    ProofreadTrace.record("candidates", "\(host.scope) started length=\(sentence.text.utf16.count)")
                    let raw = try await engine.candidates(sentence.text, usage: .live)
                    ProofreadTrace.record("candidates", "\(host.scope) raw=\(raw.count)")
                    guard var observed = verifiedSample(snap) else {
                        ProofreadTrace.record("candidates", "\(host.scope) source-stale-after-inference request-retained")
                        abandonCheck(receipt)
                        return
                    }
                    var options = try store.suggestions(raw, text: sentence.text, scope: host.scope)
                    ProofreadTrace.record("candidates", "\(host.scope) eligible=\(options.count)")
                    if options.isEmpty, defaults.bool(forKey: ProofreadPreferences.review), !pressureLimited,
                       !raw.isEmpty || ["在发", "在去", "留程", "的得"].contains(where: sentence.text.contains) {
                        do {
                            let reviewed = try await ProofreadReview.shared.review(sentence.text, context: sentence.context)
                            let statistics = await ProofreadReview.shared.statistics
                            guard let refreshed = verifiedSample(snap) else { abandonCheck(receipt); return }
                            observed = refreshed
                            reviewerStatus = statistics
                            options = try store.suggestions(reviewed, text: sentence.text, scope: host.scope)
                        } catch {
                            // Optional review cannot withdraw an already verified fast check.
                            guard let refreshed = verifiedSample(snap) else { abandonCheck(receipt); return }
                            observed = refreshed
                            reviewerStatus = error.localizedDescription
                        }
                    }
                    let previousCount = suggestions.count
                    var automaticItem: Suggestion?
                    for (edit, automatic) in options where suggestions.count < ProofreadKeyboardSelection.rowKeys.count {
                        let range = snap.range(edit)
                        guard !suggestions.contains(where: {
                            let other = $0.snapshot.range($0.edit)
                            return range.location < other.location + other.length && other.location < range.location + range.length
                        }) else { continue }
                        let item = Suggestion(edit: edit,
                            snapshot: ProofreadSnapshot(host: host, sentence: sentence, sample: observed))
                        suggestions.append(item)
                        if automatic, suggestions.count == 1 { automaticItem = item }
                    }
                    let checkedRange = NSRange(location: sentence.offset, length: sentence.text.utf16.count)
                    checkStatus.record(checkedRange, suggestions: suggestions.count - previousCount, for: receipt)
                    if let automaticItem, snap.host.writable, confirm(automaticItem, automatic: true) { return }
                    if suggestions.count > previousCount { refreshLayout() }
                    if suggestions.count == ProofreadKeyboardSelection.rowKeys.count { break }
                }
                guard verifiedSample(reference) != nil else { abandonCheck(receipt); return }
                checkStatus.finish(receipt, with: .checked, at: ProcessInfo.processInfo.systemUptime)
                pendingAnalysis.complete(request)
            } catch {
                ProofreadTrace.record("candidates", "\(host.scope) failed cancelled=\(Task.isCancelled)")
                guard checkStatus.owns(receipt),
                      reference.verifiedSample(requireSameSelection: false, canRead: { current(token, host) }) != nil else {
                    abandonCheck(receipt)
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
                if phase == .modelUnavailable { updateCheckModelAvailability(.unavailable, issue: error.localizedDescription) }
                status = error.localizedDescription
            }
        }
    }

    private func abandonCheck(_ receipt: ProofreadCheckAttempt) {
        guard checkStatus.owns(receipt) else { return }
        invalidate(reason: .unverified)
        statusPanel.hide()
        deferReconciliation(by: 0)
    }

    private func allowed(_ host: ProofreadHost) -> Bool {
        enabled && AXIsProcessTrusted() && ProofreadPreferences.allows(host.scope, in: defaults) && !IsSecureEventInputEnabled() &&
            SelectionScope.allowsResultWrite(in: host.app, defaults: defaults, requiresGlobalScope: false) &&
            NSWorkspace.shared.frontmostApplication?.processIdentifier == host.app.processIdentifier &&
            !SelectionAIPanel.shared.isShowingWritingPanel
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

    private func suggestionView(_ item: Suggestion, writable: Bool, keyboard: Bool, tab: Bool = false,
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
        view.addArrangedSubview(row(labels, buttons: actions(item, writable: writable, keyboard: keyboard, tab: tab)))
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
        guard allowed(host), host.same(as: self.host) else { return }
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

    private func refreshLayout() {
        guard let host, allowed(host), !suggestions.isEmpty || undo != nil else { return }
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
        card = nil; confirmation.activate(nil); tabReplacement = nil
        keyboardSelection = ProofreadKeyboardSelection()
        keyboardWritableRows.removeAll()
        overlay.orderOut(nil)
        overlay.ignoresMouseEvents = false
    }

    private func showTabFailure(_ selection: ProofreadTabSelection) {
        let message = L10n.text("Tab was stopped. Click in the original text to move the caret before typing, deleting or pasting. If you have set the selection yourself, choose Resume Tab.")
        status = message
        #if NC_APP_TEST
        if let tabRecoveryFixture { tabRecoveryFixture.hint(); return }
        #endif
        // Render outside the event tap, where an AX or window-server delay
        // cannot affect the decision to consume the physical press.
        tabFailure?.cancel()
        tabFailure = Task { [weak self] in
            guard let self, !Task.isCancelled, self.tabSelectionIsFocused(selection) else { return }
            let label = NSTextField(wrappingLabelWithString: message)
            label.preferredMaxLayoutWidth = 300
            let view = self.row([label], buttons: [(L10n.text("Resume Tab"), { [weak self] in
                self?.releaseTabSelection(selection)
            })])
            self.panel(view, at: selection.anchor, in: self.tabFailurePanel)
            do { try await Task.sleep(nanoseconds: 8_000_000_000) } catch { return }
            self.tabFailurePanel.orderOut(nil)
        }
    }

    private func tabSelectionIsFocused(_ selection: ProofreadTabSelection) -> Bool {
        guard tabSelections.contains(where: { $0.id == selection.id }) else { return false }
        #if NC_APP_TEST
        if let fixture = tabRecoveryFixture {
            return selection.host.editorFocus.same(as: fixture.focus()) && fixture.documentMatches() != false
        }
        #endif
        let host = selection.host
        func permitted() -> Bool {
            AXIsProcessTrusted() && !IsSecureEventInputEnabled() && SelectionScope.passesAppList(host.scope, in: defaults)
        }
        return permitted() && host.editorFocus.same(as: ProofreadHost.focusedEditor(host.app, applicationTimeout: 0.012,
                                                                                   canRead: permitted))
            && host.tabDocumentMatches() != false
    }

    func releaseTabSelection(_ selection: ProofreadTabSelection) {
        guard tabSelectionIsFocused(selection) else { return }
        _ = recoverTabSelection(check: .takeOver, takeOverID: selection.id)
    }

    private func markContainsPointer(_ rect: CGRect) -> Bool {
        SelectionAIPanel.screenRect(for: rect).insetBy(dx: -2, dy: -3).contains(NSEvent.mouseLocation)
    }

    private func hoverContainsPointer() -> Bool {
        guard case .inline(_, let rect) = card else { return false }
        return markContainsPointer(rect) || overlay.frame.insetBy(dx: -2, dy: -5).contains(NSEvent.mouseLocation)
    }

    private func updateHover() {
        guard confirmation.applying == nil, card != .summary, !statusPanel.isOpen else { return }
        if case .more = card { return }
        if hoverContainsPointer() { hoverExit?.cancel(); hoverExit = nil; return }
        if hoveredAt == NSEvent.mouseLocation { return }
        for item in suggestions {
            if case .marks(let rects) = geometry[item.id], let rect = rects.first(where: markContainsPointer) {
                let host = item.snapshot.host
                guard allowed(host), item.snapshot.current() else { invalidate(); return }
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
        confirmation.applying == nil && suggestion(item.id) != nil && allowed(item.snapshot.host) && item.snapshot.current()
    }

    private func writableReplacement(_ item: Suggestion) -> ProofreadSnapshot.Replacement? {
        guard !copyOnly.contains(item.id) else { return nil }
        return item.snapshot.replacement(item.edit)
    }

    private func replacementLabel(keyboard: Bool, tab: Bool = false) -> String {
        let title = L10n.text("Replace marked text")
        let label = keyboard ? "\(title) \(ResultWriteAction.replace.hint)" : title
        return tab ? L10n.format("%@ · Tab", label) : label
    }

    private func actions(_ item: Suggestion, writable: Bool, keyboard: Bool, tab: Bool) -> [(String, () -> Void)] {
        var buttons: [(String, () -> Void)] = [
            (writable ? replacementLabel(keyboard: keyboard, tab: tab) : L10n.text("Copy"), { [weak self] in
                guard let self, self.valid(item) else { self?.invalidate(); return }
                if writable {
                    if !self.confirm(item) {
                        self.copyOnly.insert(item.id)
                        if case .inline(_, let anchor) = self.card { self.show(item, at: anchor) }
                        else { self.showSummary() }
                    }
                } else {
                    self.copy(item)
                }
            }),
        ]
        if writable {
            buttons.append((keyboard ? ResultWriteAction.insert.labeledHint : L10n.text("Insert"),
                            { [weak self] in self?.insertSuggestion(item) }))
        }
        buttons.append((L10n.text("Ignore once"), { [weak self] in self?.dismiss(item) }))
        buttons.append((L10n.text("More options"), { [weak self] in self?.more(item) }))
        return buttons
    }

    private func insertSuggestion(_ item: Suggestion, isEventValid: @escaping () -> Bool = { true }) {
        let host = item.snapshot.host
        guard isEventValid(), valid(item), writableReplacement(item) != nil else { return }
        guard let target = InstructionInsertionTarget.capture(in: host.app), CFEqual(target.fieldElement, host.field),
              item.snapshot.current() else {
            guard isEventValid() else { return }
            status = L10n.text(ResultWriteAction.unavailable)
            copyOnly.insert(item.id)
            if case .inline(_, let anchor) = card { show(item, at: anchor) }
            else { showSummary() }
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
            let error = await target.write(.insert, text: item.edit.new, isValid: ownsWrite)
            guard revision == token else { return }
            invalidate()
            if host.same(as: ProofreadHost.focused(host.app)) { seedObservation(in: host) }
            status = error ?? L10n.text("Insertion verified. Use Undo in the original app.")
        }
    }

    private func show(_ item: Suggestion, at rect: CGRect) {
        closeCard()
        let prepared = writableReplacement(item)
        let keyboard = KeywordListener.shared.isRunning
        let tab = prepared != nil && keyboard && HostShortcutInputSource.current == .layout &&
            item.snapshot.host.composition == .committed &&
            ProofreadConfirmation.supportsTab(in: item.snapshot.host.scope, hasWebArea: item.snapshot.host.page != nil)
        let view = suggestionView(item, writable: prepared != nil, keyboard: keyboard, tab: tab)
        panel(view, at: SelectionAIPanel.screenRect(for: rect), in: overlay)
        guard overlay.isVisible else { return }
        card = .inline(item.id, rect)
        if prepared != nil { keyboardWritableRows.insert(item.id) }
        if tab { tabReplacement = prepared; confirmation.activate(item.id) }
    }

    private func toggleSummary() {
        if card == .summary { closeCard(); return }
        showSummary()
    }

    private func showSummary(selected: UUID? = nil) {
        guard let first = suggestions.first, valid(first),
              let edge = summaryAnchor(first.snapshot.host.viewport() ?? first.snapshot.host.windowViewport) else { invalidate(); return }
        closeCard()
        let keyboard = KeywordListener.shared.isRunning
        var selection = ProofreadKeyboardSelection(rows: suggestions.map(\.id))
        if let selected { selection.select(selected) }
        let list = NSStackView()
        list.orientation = .vertical; list.alignment = .leading; list.spacing = 1
        for (index, item) in suggestions.enumerated() {
            let writable = writableReplacement(item) != nil
            if writable { keyboardWritableRows.insert(item.id) }
            let rowKey = keyboard && suggestions.count > 1 ? ProofreadKeyboardSelection.rowKeys[index] : nil
            list.addArrangedSubview(suggestionView(item, writable: writable, keyboard: keyboard && selection.selected == item.id,
                                                     rowKey: rowKey, selected: selection.explicitRow == item.id))
        }
        panel(list, at: summaryCardAnchor(edge), in: overlay)
        if overlay.isVisible {
            card = .summary
            keyboardSelection = selection
        }
    }

    private func copy(_ item: Suggestion) {
        guard valid(item), let range = Range(item.edit.range, in: item.snapshot.sentence.text) else { invalidate(); return }
        let text = item.snapshot.sentence.text.replacingCharacters(in: range, with: item.edit.new)
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
        closeCard()
    }

    private func dismiss(_ item: Suggestion) {
        guard suggestion(item.id) != nil else { return }
        let wasSummary = card == .summary
        checkStatus.dismissSuggestion()
        suggestions.removeAll { $0.id == item.id }
        copyOnly.remove(item.id)
        geometry.removeAll(); hideMarks(); closeCard()
        if suggestions.isEmpty { summaryButton.orderOut(nil) }
        else { refreshLayout(); if wasSummary { showSummary() } }
    }

    private func more(_ item: Suggestion) {
        guard valid(item), let edge = summaryAnchor(item.snapshot.host.viewport() ?? item.snapshot.host.windowViewport) else { invalidate(); return }
        closeCard()
        let phrase = item.edit.phrase(in: item.snapshot.sentence.text)
        let keyboard = KeywordListener.shared.isRunning
        let writeActions: [(String, () -> Void)] = writableReplacement(item) == nil ? [] : [
            (keyboard ? ResultWriteAction.insert.labeledHint : L10n.text("Insert"), { [weak self] in self?.insertSuggestion(item) }),
            (replacementLabel(keyboard: keyboard), { [weak self] in _ = self?.confirm(item) })
        ]
        let details = row([], buttons: [
            (L10n.text("Copy corrected sentence"), { [weak self] in self?.copy(item) }),
            (L10n.text("Report false alarm"), { [weak self] in
                guard let self, self.valid(item) else { return }
                self.feedback(.falseAlarm, item.id, item.edit, item.snapshot); self.dismiss(item)
            }),
            (L10n.format("Protect “%@” in this app", item.edit.old), { [weak self] in self?.save(item, item.edit.old, nil) }),
            (L10n.format("Auto-correct “%@” in this app", phrase), { [weak self] in self?.save(item, phrase, item.edit) }),
            (L10n.text("Check again locally"), { [weak self] in
                guard let self, self.valid(item) else { return }
                let sentence = item.snapshot.sentence
                let span = NSRange(location: sentence.offset, length: sentence.text.utf16.count)
                let target = InstructionInsertionTarget.capture(in: item.snapshot.host.app, anchor: span, matching: sentence.text)
                self.invalidate()
                SelectionAIPanel.shared.openLocalProofreading(sentence.text, scope: item.snapshot.host.scope, deep: true, target: target)
            })])
        let view = NSStackView(views: writeActions.isEmpty ? [details] : [row([], buttons: writeActions), details])
        view.orientation = .vertical
        view.alignment = .leading
        panel(view, at: summaryCardAnchor(edge), in: overlay)
        if overlay.isVisible {
            card = .more(item.id)
            if !writeActions.isEmpty { keyboardWritableRows.insert(item.id) }
        }
    }

    private func save(_ item: Suggestion, _ phrase: String, _ edit: ProofreadEdit?) {
        guard valid(item) else { invalidate(); return }
        do { try store?.saveTerm(scope: item.snapshot.host.scope, phrase: phrase, edit: edit) }
        catch { status = L10n.text("Could not save the dictionary entry.") }
        dismiss(item)
    }
    private func feedback(_ vote: ProofreadFeedbackStore.Vote, _ id: UUID, _ edit: ProofreadEdit, _ snap: ProofreadSnapshot) {
        guard let store else { return }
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
    private func confirm(_ item: Suggestion, prepared: ProofreadSnapshot.Replacement? = nil,
                         automatic: Bool = false, isEventValid: @escaping () -> Bool = { true }) -> Bool {
        guard isEventValid(), confirmation.applying == nil, !copyOnly.contains(item.id),
              let replacement = prepared ?? writableReplacement(item),
              isEventValid(), confirmation.claim(item.id) else { return false }
        finishConfirmation(item, replacement: replacement, automatic: automatic, isEventValid: isEventValid)
        return true
    }

    private func finishConfirmation(_ item: Suggestion, replacement: ProofreadSnapshot.Replacement,
                                    automatic: Bool, tab: (id: UUID, acknowledged: Bool)? = nil,
                                    isEventValid: @escaping () -> Bool = { true }) {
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
        if tab == nil { watchSelectionBeforeDispatch(replacement, caret: item.snapshot.sample.cursor) }
        Task {
            defer {
                if tab != nil { ResultWriteClaim.end() }
                confirmation.finish(); prewriteSelection = nil
            }
            let snapshot = item.snapshot
            let outcome: ProofreadSnapshot.Outcome
            if let tab {
                ProofreadTrace.record("write", "tab-acknowledged=\(tab.acknowledged)")
                outcome = await snapshot.verifyWrite(item.edit, prepared: replacement) {
                    self.hostInteraction == interaction && isEventValid() && self.current(token, snapshot.host) &&
                        snapshot.host.same(as: ProofreadHost.focused(snapshot.host.app)) &&
                        snapshot.host.composition == .committed && isEventValid()
                }
            } else {
                outcome = await snapshot.apply(item.edit, prepared: replacement,
                                               ownsOperation: { self.hostInteraction == interaction && isEventValid() },
                                               beginDispatch: { self.prewriteSelection = nil }) {
                    self.current(token, snapshot.host) && isEventValid()
                }
            }
            let sameRevision = revision == token
            switch outcome {
            case .notWritten:
                status = L10n.text("No correction was sent. You can copy the corrected sentence.")
                if sameRevision {
                    if item.snapshot.current() {
                        if isEventValid() { copyOnly.insert(item.id) }
                        refreshLayout()
                    }
                    else { invalidate() }
                }
            case .uncertain:
                if sameRevision { invalidate() }
                status = L10n.text("The correction could not be verified. Check the original app.")
                if sameRevision, item.snapshot.host.same(as: ProofreadHost.focused(item.snapshot.host.app)) {
                    seedObservation(in: item.snapshot.host)
                }
            case .verified(let after):
                if let tab, tab.acknowledged { tabSelections.removeAll { $0.id == tab.id && $0.selectionAcknowledged } }
                if sameRevision { invalidate() }
                status = L10n.text("Correction verified.")
                if !automatic { feedback(.accepted, item.id, item.edit, item.snapshot) }
                guard sameRevision else { return }
                lastSample = after.sample; changes.adoptVerifiedWrite(after.sample)
                if previousUndo.last?.after.sample == snapshot.sample { undoHistory = Array(previousUndo.suffix(4)) }
                undoHistory.append((item, after, automatic))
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

    private func watchSelectionBeforeDispatch(_ replacement: ProofreadSnapshot.Replacement, caret: Int) {
        prewriteSelection = (caret, NSRange(location: replacement.target.location, length: replacement.target.length))
    }

    private func showUndo(_ item: Suggestion, after: ProofreadSnapshot, visible: NSRange?, viewport: CGRect?) {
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
        panel(view ?? row([NSTextField(labelWithString: L10n.format("Changed to “%@”", item.edit.new))], buttons: [
            (L10n.text("Undo correction"), { [weak self] in self?.reverse(edit) })
        ]), at: anchor, in: undoPanel)
    }

    private func reverse(_ edit: ProofreadEdit) {
        guard let undo, let replacement = undo.after.replacement(edit), confirmation.claim(undo.item.id) else { return }
        let token = revision
        let interaction = hostInteraction
        watchSelectionBeforeDispatch(replacement, caret: undo.after.sample.cursor)
        closeCard()
        checkStatus.interrupt(.unverified)
        pendingAnalysis.clear()
        statusPanel.hide()
        Task {
            defer { confirmation.finish(); prewriteSelection = nil }
            let previousUndo = undoHistory.dropLast()
            switch await undo.after.apply(edit, prepared: replacement, ownsOperation: { self.hostInteraction == interaction },
                                          beginDispatch: { self.prewriteSelection = nil },
                                          valid: { self.current(token, undo.after.host) }) {
            case .verified(let restored):
                guard revision == token else { return }
                invalidate()
                lastSample = restored.sample; changes.adoptVerifiedWrite(restored.sample)
                checkStatus.recordVerifiedWrite(NSRange(location: replacement.target.location, length: edit.new.utf16.count))
                if !undo.automatic { feedback(.undone, undo.item.id, undo.item.edit, undo.item.snapshot) }
                status = L10n.text("Undo verified.")
                if previousUndo.last?.after.sample == restored.sample { undoHistory = Array(previousUndo); refreshLayout() }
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
