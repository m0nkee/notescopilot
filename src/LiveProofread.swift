import AppKit
import Carbon
import SwiftUI

enum ProofreadPreferences {
    static let enabled = "nc.proofread.enabled", hosts = "nc.proofread.hosts", review = "nc.proofread.review"
    static let allEditors = "nc.proofread.allEditors", edgeStatus = "nc.proofread.edgeStatus"
    static func apps(_ defaults: UserDefaults = .standard) -> [String] {
        defaults.stringArray(forKey: hosts) ?? ["com.apple.Notes", "com.apple.TextEdit"]
    }
    static func observes(_ id: String, in defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: allEditors) || apps(defaults).contains(id)
    }
    static func allows(_ id: String, in defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: enabled) && observes(id, in: defaults) && !SelectionScope.isPaused(in: defaults)
            && SelectionScope.passesAppList(id, in: defaults)
    }
    static func showsStatus(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: edgeStatus) == nil || defaults.bool(forKey: edgeStatus)
    }
}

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
    private var reconciliation: Task<Void, Never>?, hoverExit: Task<Void, Never>?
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
    @Published private(set) var modelAvailability = ProofreadModelAvailability.preparing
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
    private var suggestions: [Suggestion] = []
    private var geometry: [UUID: ProofreadGeometry] = [:]
    private var markPanels: [ProofreadPanel] = []
    private var card: Card?
    private var hoveredAt: CGPoint?
    private var confirmation = ProofreadConfirmation()
    private var tabReplacement: ProofreadSnapshot.Replacement?
    private var hostInteraction = 0
    private var prewriteSelection: (caret: Int, target: NSRange)?
    private var copyOnly = Set<UUID>()
    private var undo: (item: Suggestion, after: ProofreadSnapshot, automatic: Bool)?
    private let overlay = ProofreadPanel.make()
    private let summaryButton = ProofreadPanel.make()
    private let undoPanel = ProofreadPanel.make()
    @Published private(set) var status = "未开启"
    @Published private(set) var modelStatus = "未加载"
    @Published private(set) var reviewerStatus = "未启用 Qwen 复核"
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
        overlay.setAccessibilityLabel("本地校对建议")
        summaryButton.backgroundColor = .clear
        summaryButton.setAccessibilityLabel("本地校对汇总")
        undoPanel.backgroundColor = .windowBackgroundColor
        undoPanel.hasShadow = true
        undoPanel.setAccessibilityLabel("本地校对撤销")
    }

    private func scope(for app: NSRunningApplication?) -> String? {
        app.map { $0.bundleIdentifier ?? String($0.processIdentifier) }
    }

    private func mayInspect(_ app: NSRunningApplication) -> Bool {
        guard let id = scope(for: app) else { return false }
        return (ProofreadPreferences.allows(id, in: defaults) || ProofreadPreferences.showsStatus(in: defaults)) && AXIsProcessTrusted() &&
            !IsSecureEventInputEnabled() && SelectionScope.passesAppList(id, in: defaults) &&
            !SelectionAIPanel.shared.isShowingWritingPanel
    }

    private func checkGate(for app: NSRunningApplication?) -> ProofreadCheckPhase? {
        guard AXIsProcessTrusted() else { return .permissions }
        guard !IsSecureEventInputEnabled() else { return .secureInput }
        guard let id = scope(for: app) else { return .unreadable }
        guard SelectionScope.passesAppList(id, in: defaults) else { return .privacy }
        guard defaults.bool(forKey: ProofreadPreferences.enabled) else { return .disabled }
        guard !SelectionScope.isPaused(in: defaults) else { return .paused }
        guard ProofreadPreferences.observes(id, in: defaults) else { return .outsideScope }
        return nil
    }

    func checkReport(for app: NSRunningApplication?, revalidate: Bool = false) -> ProofreadCheckReport {
        if let gate = checkGate(for: app) { return ProofreadCheckReport(phase: gate) }
        let process = app?.processIdentifier
        guard let process, process == trackedApp?.processIdentifier,
              process == NSWorkspace.shared.frontmostApplication?.processIdentifier,
              !SelectionAIPanel.shared.isShowingWritingPanel,
              let host, checkStatus.binding?.process == process else { return ProofreadCheckReport(phase: .unreadable) }
        if revalidate, let phase = checkStatus.current?.phase, [.checked, .checking, .ignored].contains(phase) {
            guard let sample = lastSample, host.same(as: ProofreadHost.focused(host.app)),
                  host.composition.permitsSampling, host.textSample() == sample else {
                suspendObservation()
                return ProofreadCheckReport(phase: .unverified)
            }
        }
        let record = checkStatus.current
        var phase = record?.phase ?? checkStatus.interruption ?? .waiting
        if criticalPressure { phase = .memoryPressure }
        else if [.waiting, .settling, .checking, .unverified].contains(phase), let model = modelAvailability.checkPhase {
            phase = model
        }
        return ProofreadCheckReport(phase: phase, record: record, previous: checkStatus.previous,
                                    placementUnavailable: statusPlacementUnavailable)
    }

    func diagnostic(for app: NSRunningApplication?) -> String {
        let report = checkReport(for: app, revalidate: true)
        return [report.title, report.details].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    func checkAction(for report: ProofreadCheckReport, in app: NSRunningApplication?) -> ProofreadCheckAction? {
        switch report.phase {
        case .permissions: return .permissions
        case .paused: return .resume
        case .outsideScope: return app?.bundleIdentifier != nil ? .enableInApp : .settings
        case .disabled, .privacy, .modelUnavailable: return .settings
        case .checked:
            return report.record.map { $0.suggestions > $0.dismissed } == true && !suggestions.isEmpty ? .suggestions : .retry
        case .ignored, .noEligibleSentence: return .retry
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
            guard let id = app?.bundleIdentifier, SelectionScope.passesAppList(id, in: defaults) else { return }
            defaults.set(Array(Set(ProofreadPreferences.apps(defaults) + [id])).sorted(), forKey: ProofreadPreferences.hosts)
            configure()
        case .suggestions:
            guard let app, app.processIdentifier == host?.app.processIdentifier else { return }
            showSummary()
        case .retry:
            _ = retryCurrentSentence(for: app)
        }
    }

    func retryCurrentSentence(for app: NSRunningApplication?) -> Bool {
        guard let app, let host, app.processIdentifier == host.app.processIdentifier, allowed(host),
              !criticalPressure, modelAvailability != .downloading, confirmation.applying == nil,
              host.same(as: ProofreadHost.focused(app)) else { return false }
        let composition = host.composition
        guard composition.permitsSampling, let sample = host.textSample() else { return false }
        guard changes.observe(sample, composition: composition) == .unchanged else {
            deferReconciliation(by: ProofreadReconciliation.notificationDelay)
            return true
        }
        let outstanding = pendingAnalysis.matching(sample)
        let range = outstanding?.range ?? NSRange(location: sample.cursor, length: 0)
        let request = outstanding ?? ProofreadAnalysisRequest(sample: sample, range: range, excluded: changes.untrustedRanges)
        invalidate(reason: nil)
        lastSample = sample
        checkStatus.newVersion()
        checkStatus.setRange(range)
        check(request, in: host, onlyCurrentSentence: outstanding == nil)
        deferReconciliation(by: 0)
        return true
    }

    // The optional resource installer can publish lifecycle events here. This
    // adapter neither downloads assets nor sends any editor content.
    func updateCheckModelAvailability(_ availability: ProofreadModelAvailability) {
        modelAvailability = availability
        if availability == .downloading || availability == .unavailable { invalidate(reason: .unverified) }
        deferReconciliation(by: 0)
    }

    private func refreshCheckLayout(for editor: ProofreadEditorFocus, composition: ProofreadComposition) {
        guard ProcessInfo.processInfo.systemUptime >= layoutAfter, composition.permitsSampling,
              let frames = editor.frames() else {
            statusPanel.hide()
            statusPlacementUnavailable = composition.permitsSampling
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
        reconcile()
    }
    func start() {
        guard prefs == nil else { return }
        prefs = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.configure() }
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
        let signature = "\(on):\(review):\(ProofreadPreferences.apps(defaults)):\(defaults.bool(forKey: ProofreadPreferences.allEditors)):" +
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
                self.changes.suspend()
                self.invalidate()
                self.statusPanel.hide()
                self.deferReconciliation(by: 0.12)
            } }
            monitor = NSEvent.addGlobalMonitorForEvents(matching: [.scrollWheel, .mouseMoved, .leftMouseDragged,
                                                                   .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
                MainActor.assumeIsolated { self?.input(event) }
            }
        }
        warmID += 1
        let token = warmID
        warm?.cancel()
        if !on || !review { Task { await ProofreadReview.shared.stop() }; reviewerStatus = "未启用 Qwen 复核" }
        guard on else {
            browserAccess.update(for: nil); status = "未开启"; modelStatus = "未加载"
            Task { await engine.unload(reason: "disabled") }
            attach()
            return
        }
        modelStatus = "正在预热 MacBERT"
        modelAvailability = .preparing
        // Begin loading on the model actor while the main thread attaches AX.
        let preparation = Task.detached(priority: .userInitiated) { [engine] in
            try Task.checkCancellation()
            ProofreadTrace.record("warm", "started")
            try await engine.warm()
            ProofreadTrace.record("warm", "ready")
        }
        warm = Task {
            do {
                try await withTaskCancellationHandler { try await preparation.value } onCancel: { preparation.cancel() }
                if token == warmID, !criticalPressure {
                    modelStatus = pressureLimited ? "MacBERT · 节省内存模式" : "MacBERT · 离线就绪"
                    modelAvailability = .ready
                }
            } catch {
                ProofreadTrace.record("warm", "failed cancelled=\(Task.isCancelled)")
                if token == warmID {
                    modelStatus = error.localizedDescription
                    modelAvailability = .unavailable
                }
            }
        }
        #if NC_APP
        KeywordListener.shared.startIfNeeded()
        #endif
        if review && !pressureLimited {
            reviewerStatus = "正在校验本地权重"
            Task { await ProofreadReview.shared.prepare(); if token == warmID { reviewerStatus = await ProofreadReview.shared.status } }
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
            if self.criticalPressure { self.modelStatus = "内存不足，已暂停快检" }
            if self.pressureLimited {
                self.invalidate(reason: self.criticalPressure ? .memoryPressure : .unverified)
                Task { await ProofreadReview.shared.stop(); self.reviewerStatus = "内存紧张，已释放 Qwen" }
            } else if self.checkStatus.interruption == .memoryPressure {
                self.checkStatus.interrupt(.unverified)
            }
        }
        memory.resume()
        pressure = memory
        attach()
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
        prefs = nil; enabled = false; preferenceSignature = ""
        poll?.invalidate(); poll = nil
        warmID += 1; warm?.cancel(); idle?.cancel()
        detach(); clearMonitors(); browserAccess.update(for: nil)
        Task { await ProofreadReview.shared.stop(); await engine.unload(reason: "stopped") }
    }
    private func invalidate(reason: ProofreadCheckPhase? = .unverified) {
        revision &+= 1
        job?.cancel(); job = nil
        checkDeadline?.cancel(); checkDeadline = nil
        if let reason { checkStatus.interrupt(reason) }
        suggestions.removeAll(); geometry.removeAll(); undo = nil; copyOnly.removeAll()
        hideMarks(); summaryButton.orderOut(nil); undoPanel.orderOut(nil); closeCard()
    }

    private func detach() {
        hostInteraction &+= 1
        invalidate()
        if let observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes) }
        observer = nil; host = nil; observedField = nil
        trackedApp = nil; statusEditor = nil; statusPlacementUnavailable = false
        checkStatus.bind(nil); statusPanel.hide()
        resetObservation()
    }

    private func resetObservation() {
        changes.reset(to: nil); lastSample = nil
        pendingAnalysis.clear()
        reconciliation?.cancel(); reconciliation = nil
        schedule = ProofreadReconciliation(); layoutAfter = 0
    }
    private func attach() {
        detach()
        trackedApp = NSWorkspace.shared.frontmostApplication.flatMap { FrontmostTracker.isHost($0) ? $0 : nil }
        trackedTrust = AXIsProcessTrusted()
        guard trackedTrust else {
            ProofreadTrace.record("attach", "accessibility-unavailable")
            browserAccess.update(for: nil)
            status = "需要辅助功能权限"; return
        }
        guard let app = trackedApp, let id = scope(for: app),
              SelectionScope.passesAppList(id, in: defaults),
              ProofreadPreferences.allows(id, in: defaults) || ProofreadPreferences.showsStatus(in: defaults) else {
            ProofreadTrace.record("attach", "app-outside-enabled-scope")
            browserAccess.update(for: nil); status = "前台应用不在启用范围"; return
        }
        browserAccess.update(for: app)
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
    private func bindField(_ live: ProofreadHost) {
        let id = live.scope
        if live.same(as: host) { return }
        clearField()
        observedField = live.field
        _ = watch(live.field, kAXValueChangedNotification)
        _ = watch(live.field, kAXSelectedTextChangedNotification)
        _ = watch(live.field, kAXUIElementDestroyedNotification)
        host = live
        checkStatus.bind(ProofreadCheckBinding(process: live.app.processIdentifier))
        seedObservation(in: live)
        ProofreadTrace.record("baseline", "\(id) captured=\(lastSample != nil)")
        status = "已观察 \(ProofreadHost.knownApps[id] ?? id) 编辑器"
    }

    private func seedObservation(in host: ProofreadHost) {
        changes.reset(to: nil)
        lastSample = nil
        let state = host.composition
        guard state.permitsSampling, let sample = host.textSample() else { return }
        if changes.observe(sample, composition: state) == .unchanged {
            lastSample = sample
        }
    }

    private func clearField() {
        hostInteraction &+= 1
        invalidate(); resetObservation()
        if let observer, let observedField {
            for name in [kAXValueChangedNotification, kAXSelectedTextChangedNotification, kAXUIElementDestroyedNotification] {
                AXObserverRemoveNotification(observer, observedField, name as CFString)
            }
        }
        host = nil; observedField = nil
        checkStatus.bind(nil); statusPanel.hide()
    }

    private func input(_ event: NSEvent) {
        guard host != nil || statusEditor != nil else { return }
        switch event.type {
        case .scrollWheel:
            noteHostInteraction()
            layoutAfter = ProcessInfo.processInfo.systemUptime + 0.09
            statusPanel.hide()
            deferReconciliation(by: 0.09)
            guard !suggestions.isEmpty || undo != nil else { return }
            hideMarks(); geometry.removeAll(); summaryButton.orderOut(nil); undoPanel.orderOut(nil); closeCard()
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

    func routeKey(_ event: CGEvent) -> Bool {
        guard event.type == .keyDown, confirmation.applying == nil else { return false }
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        let target = event.getIntegerValueField(.eventTargetUnixProcessID)
        if key == 53 { statusPanel.closeDetails(); if card != nil { closeCard() } }
        defer {
            if let app = trackedApp, key != 53, target == 0 || target == Int64(app.processIdentifier) {
                statusPanel.hide()
                if confirmation.applying == nil { signalCheckInput() }
                deferReconciliation(by: ProofreadReconciliation.notificationDelay)
            }
        }
        guard let advertised = tabReplacement, confirmation.tabTarget != nil else {
            if case .inline = card, ProofreadConfirmation.isPlainTab(event) {
                ProofreadTrace.record("tab", "passed-through click-only")
                closeCard()
            }
            return false
        }
        guard let expected = confirmation.tabSuggestion(for: event, validate: { id in
            guard let item = suggestion(id), overlay.isVisible, case .inline(id, _) = card else { return false }
            let target = event.getIntegerValueField(.eventTargetUnixProcessID)
            return (target == 0 || target == Int64(item.snapshot.host.app.processIdentifier)) && hoverContainsPointer() &&
                allowed(item.snapshot.host) &&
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
        let system = AXUIElementCreateSystemWide()
        guard AXUIElementSetMessagingTimeout(system, timeout) == .success else { return false }
        defer { AXUIElementSetMessagingTimeout(system, 0) }
        func permitted(until elapsed: TimeInterval) -> Bool {
            ProcessInfo.processInfo.systemUptime < started + elapsed &&
                hostInteraction == interaction && current(token, item.snapshot.host)
        }
        guard let prepared = item.snapshot.replacement(item.edit, checkPaste: false, timeout: timeout, canRead: {
            permitted(until: 0.065)
        }), prepared.formatting == advertised.formatting, permitted(until: 0.065),
              confirmation.claim(item.id, requiresTabTarget: true) else {
            closeCard()
            ProofreadTrace.record("tab", "passed-through preflight")
            return false
        }
        // Finish the single native AX dispatch or prove a clean rollback before
        // returning from the tap. Never synthesize another Tab.
        let disposition = item.snapshot.dispatchTab(item.edit, prepared: prepared, timeout: timeout,
                                                    canWrite: { permitted(until: 0.100) },
                                                    canRestore: { permitted(until: 0.145) })
        let elapsed = (ProcessInfo.processInfo.systemUptime - started) * 1000
        ProofreadTrace.record("tab", "\(disposition) elapsed-ms=\(elapsed)")
        switch disposition {
        case .pass:
            confirmation.finish()
            closeCard()
            return false
        case .selectionUncertain:
            confirmation.finish()
            invalidate()
            status = "未写回，请在原应用检查选区"
            return true
        case .dispatched(let acknowledged):
            finishConfirmation(item, replacement: prepared, automatic: false, tabAcknowledged: acknowledged)
            return true
        }
    }

    private func changed(_ element: AXUIElement, _ name: String) {
        ProofreadTrace.record("ax-event", name)
        if [kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification, kAXUIElementDestroyedNotification].contains(name) {
            statusPanel.hide()
            if confirmation.applying != nil { noteHostInteraction(); return }
            if name == kAXUIElementDestroyedNotification, let observedField, CFEqual(observedField, element) {
                clearField()
            } else if name == kAXFocusedWindowChangedNotification || statusEditor.map({ !CFEqual($0.field, element) }) == true {
                invalidate()
            }
            deferReconciliation(by: ProofreadReconciliation.notificationDelay)
            return
        }
        guard let host, CFEqual(host.field, element) else { return }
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
            signalCheckInput()
            if !suggestions.isEmpty || undo != nil {
                if !host.composition.permitsSampling { suspendObservation() }
                else if host.textSample() != lastSample { invalidate(reason: nil) }
            }
        } else {
            if let lastSample, let caret = AXText.range(of: host.field), caret.location == lastSample.cursor, caret.length == 0 { return }
            invalidate()
        }
        deferReconciliation(by: ProofreadReconciliation.notificationDelay)
    }

    private func signalCheckInput() {
        guard let phase = checkStatus.current?.phase, phase != .settling else { return }
        checkStatus.interrupt(.unverified)
        if job != nil { invalidate(reason: nil) }
        statusPanel.hide()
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
        guard let app = foreground, let id = scope(for: app), mayInspect(app),
              let editor = ProofreadEditorFocus.focused(app) else {
            if host != nil { clearField() }
            statusEditor = nil; statusPanel.hide()
            return
        }
        if !editor.same(as: statusEditor) { statusPanel.hide() }
        statusEditor = editor
        var composition: ProofreadComposition?
        defer {
            if ProofreadPreferences.showsStatus(in: defaults) {
                let state = composition ?? ProofreadHost.composition(field: editor.field, app: app, scope: id)
                refreshCheckLayout(for: editor, composition: state)
            }
        }
        guard ProofreadPreferences.allows(id, in: defaults), let live = ProofreadHost.bound(to: editor) else {
            if host != nil { clearField() }
            return
        }
        guard allowed(live) else { suspendObservation(); return }
        if !live.same(as: host) { bindField(live) }
        let host = live
        let state = host.composition
        composition = state
        guard state.permitsSampling, let sample = host.textSample() else {
            suspendObservation(reason: state.permitsSampling ? .unreadable : .composing)
            ProofreadTrace.record("reconcile", "\(host.scope) suspended ime=\(state)")
            status = state.permitsSampling ? "无法读取已提交文字，请手动校对选区" : state.rawValue
            return
        }
        let captured = ProcessInfo.processInfo.systemUptime
        let observation = changes.observe(sample, at: captured, stableFor: ProofreadReconciliation.stabilityInterval,
                                          composition: state)
        ProofreadTrace.record("reconcile", "\(host.scope) \(observation) ime=\(state)")
        let sampleChanged = lastSample != sample
        if observation != .provisional {
            if lastSample != nil, sampleChanged { invalidate(reason: nil) }
            lastSample = sample
        }
        switch observation {
        case .unchanged:
            if sampleChanged || checkStatus.current?.phase == .settling { checkStatus.interrupt(.unverified) }
        case .provisional:
            suspendObservation(reason: .composing)
            status = "组词状态未核实，请在提交后重试或手动校对选区"
            return
        case .settle:
            if sampleChanged || checkStatus.current?.phase != .settling { checkStatus.newVersion() }
            deferReconciliation(by: max(0, changes.settlesAt - ProcessInfo.processInfo.systemUptime))
            return
        case .committed(let range):
            if sampleChanged || checkStatus.current?.phase != .settling { checkStatus.newVersion() }
            checkStatus.setRange(range)
            pendingAnalysis.record(range, in: sample, excluding: changes.untrustedRanges)
        }
        if let request = pendingAnalysis.matching(sample), job == nil {
            if criticalPressure {
                ProofreadTrace.record("sentences", "\(host.scope) memory-pressure-blocked")
            } else if checkStatus.current?.phase == .settling, modelAvailability != .downloading {
                check(request, in: host)
            }
        }
        if now >= layoutAfter { refreshLayout() }
    }

    private func suspendObservation(reason: ProofreadCheckPhase = .unverified) {
        changes.suspend()
        if !suggestions.isEmpty || undo != nil || job != nil { invalidate(reason: reason) }
        else { checkStatus.interrupt(reason) }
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
        let budget: UInt64 = modelAvailability == .ready ? 15 : 45
        let reference = ProofreadSnapshot(host: host, sentence: sentences[0], sample: sample)
        checkDeadline = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: budget * 1_000_000_000) } catch { return }
            guard let self, self.current(token, host), self.checkStatus.owns(receipt) else { return }
            guard reference.current() else { self.abandonCheck(receipt); self.invalidate(reason: nil); return }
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
                ProofreadTrace.record("feedback-store", "\(host.scope) opening")
                guard let store else {
                    ProofreadTrace.record("candidates", "\(host.scope) feedback-store-unavailable")
                    checkStatus.finish(receipt, with: .feedbackUnavailable, at: ProcessInfo.processInfo.systemUptime)
                    status = "本地反馈库不可用，已暂停自动提示"; return
                }
                ProofreadTrace.record("feedback-store", "\(host.scope) ready")
                for sentence in sentences {
                    let snap = ProofreadSnapshot(host: host, sentence: sentence, sample: sample)
                    analyses += 1
                    ProofreadTrace.record("analysis-bounds", "\(host.scope) change=\(request.range) " +
                        "sentence-offset=\(sentence.offset) sentence-length=\(sentence.text.utf16.count) " +
                        "context-length=\(sentence.context.utf16.count) excluded=\(request.excluded.count)")
                    ProofreadTrace.record("candidates", "\(host.scope) started length=\(sentence.text.utf16.count)")
                    let raw = try await engine.candidates(sentence.text)
                    ProofreadTrace.record("candidates", "\(host.scope) raw=\(raw.count)")
                    guard current(token, host), checkStatus.owns(receipt) else {
                        abandonCheck(receipt)
                        ProofreadTrace.record("candidates", "\(host.scope) revision-changed-after-inference cancelled=\(Task.isCancelled)")
                        return
                    }
                    guard snap.current() else {
                        ProofreadTrace.record("candidates", "\(host.scope) source-stale-after-inference request-retained")
                        abandonCheck(receipt)
                        return
                    }
                    modelStatus = pressureLimited ? "MacBERT · 节省内存模式" : "MacBERT · 离线就绪"
                    modelAvailability = .ready
                    var options = try store.suggestions(raw, text: sentence.text, scope: host.scope)
                    ProofreadTrace.record("candidates", "\(host.scope) eligible=\(options.count)")
                    if options.isEmpty, defaults.bool(forKey: ProofreadPreferences.review), !pressureLimited,
                       !raw.isEmpty || ["在发", "在去", "留程", "的得"].contains(where: sentence.text.contains) {
                        let reviewed = try await ProofreadReview.shared.review(sentence.text, context: sentence.context)
                        reviewerStatus = await ProofreadReview.shared.statistics
                        guard current(token, host), checkStatus.owns(receipt), snap.current() else {
                            abandonCheck(receipt); return
                        }
                        options = try store.suggestions(reviewed, text: sentence.text, scope: host.scope)
                    }
                    let previousCount = suggestions.count
                    for (edit, automatic) in options where suggestions.count < 3 {
                        let range = snap.range(edit)
                        guard !suggestions.contains(where: {
                            let other = $0.snapshot.range($0.edit)
                            return range.location < other.location + other.length && other.location < range.location + range.length
                        }) else { continue }
                        let item = Suggestion(edit: edit, snapshot: snap)
                        suggestions.append(item)
                        if automatic, suggestions.count == 1, snap.host.writable, confirm(item, automatic: true) { return }
                    }
                    let checkedRange = NSRange(location: sentence.offset, length: sentence.text.utf16.count)
                    checkStatus.record(checkedRange, suggestions: suggestions.count - previousCount, for: receipt)
                    if suggestions.count > previousCount { refreshLayout() }
                    if suggestions.count == 3 { break }
                }
                guard current(token, host), reference.current() else { abandonCheck(receipt); return }
                checkStatus.finish(receipt, with: .checked, at: ProcessInfo.processInfo.systemUptime)
                pendingAnalysis.complete(request)
            } catch {
                ProofreadTrace.record("candidates", "\(host.scope) failed cancelled=\(Task.isCancelled)")
                guard current(token, host), reference.current() else { abandonCheck(receipt); return }
                let phase: ProofreadCheckPhase
                switch error {
                case URLError.timedOut: phase = .timedOut
                case ProofreadFailure.unavailable, ProofreadFailure.mismatch:
                    modelAvailability = .unavailable
                    phase = .modelUnavailable
                case ProofreadFailure.memoryPressure: phase = .memoryPressure
                default: phase = .failed
                }
                checkStatus.finish(receipt, with: phase, at: ProcessInfo.processInfo.systemUptime)
                status = error.localizedDescription
            }
        }
    }

    private func abandonCheck(_ receipt: ProofreadCheckAttempt) {
        guard checkStatus.owns(receipt) else { return }
        checkStatus.interrupt(.unverified)
        statusPanel.hide()
    }

    private func allowed(_ host: ProofreadHost) -> Bool {
        enabled && AXIsProcessTrusted() && ProofreadPreferences.allows(host.scope, in: defaults) && !IsSecureEventInputEnabled() &&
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

    private func hideMarks() { markPanels.forEach { $0.orderOut(nil) } }

    private func tracePanel(_ panel: NSPanel, kind: String, scope: String) {
        ProofreadTrace.record("panel-geometry", "\(scope) \(kind) window=\(panel.windowNumber) " +
            "appkit-frame=\(panel.frame) screen=\(String(describing: panel.screen?.frame)) " +
            "layer=\(panel.level.rawValue) visible=\(panel.isVisible) occlusion=\(panel.occlusionState.rawValue) " +
            "alpha=\(panel.alphaValue) scale=\(panel.backingScaleFactor)")
    }

    private func refreshLayout() {
        guard let host, !suggestions.isEmpty || undo != nil else { return }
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
        guard let edge = summaryAnchor(viewport) else {
            ProofreadTrace.record("paint", "\(host.scope) summary-anchor-unavailable")
            summaryButton.orderOut(nil)
            if card == .summary { closeCard() }
            status = "无法定位，请使用所选文字本地校对"
            return
        }
        if !ProofreadPreferences.showsStatus(in: defaults) {
            let label = L10n.format("Suggestions · %d", suggestions.count)
            if (summaryButton.contentView?.subviews.first as? NSButton)?.title != label {
                summaryButton.contentView = row([], buttons: [(label, { [weak self] in self?.toggleSummary() })])
            }
            if let view = summaryButton.contentView { panel(view, at: edge, in: summaryButton) }
        }
        switch card {
        case .inline(let id, let rect):
            if case .marks(let current) = geometry[id], current.contains(rect) { break }
            closeCard()
        case .summary:
            if summaryChanged { showSummary() }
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
        card = nil; confirmation.activate(nil); tabReplacement = nil
        overlay.orderOut(nil)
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
                guard allowed(item.snapshot.host), item.snapshot.current() else { invalidate(); return }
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

    private func actions(_ item: Suggestion, writable: Bool, tab: Bool = false) -> [(String, () -> Void)] {
        return [
            (writable ? (tab ? "接受  Tab" : "接受") : "复制", { [weak self] in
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
            ("暂时忽略", { [weak self] in self?.dismiss(item) }),
            ("更多", { [weak self] in self?.more(item) })
        ]
    }

    private func show(_ item: Suggestion, at rect: CGRect) {
        closeCard()
        let prepared = writableReplacement(item)
        // Browser selection can settle after Tab has already been delivered.
        // Notes identity also needs an Apple event outside the key tap.
        let tab = prepared != nil && ProofreadConfirmation.supportsTab(in: item.snapshot.host.scope,
                                                                      hasWebArea: item.snapshot.host.page != nil)
        let view = row(difference(item.edit), buttons: actions(item, writable: prepared != nil, tab: tab))
        panel(view, at: SelectionAIPanel.screenRect(for: rect), in: overlay)
        guard overlay.isVisible else { return }
        card = .inline(item.id, rect)
        if tab { tabReplacement = prepared; confirmation.activate(item.id) }
    }

    private func toggleSummary() {
        if card == .summary { closeCard(); return }
        showSummary()
    }

    private func showSummary() {
        guard let first = suggestions.first, valid(first), let edge = summaryAnchor(first.snapshot.host.viewport()) else { invalidate(); return }
        closeCard()
        let list = NSStackView()
        list.orientation = .vertical; list.alignment = .leading; list.spacing = 1
        for item in suggestions {
            list.addArrangedSubview(row(difference(item.edit), buttons: actions(item, writable: writableReplacement(item) != nil)))
        }
        panel(list, at: summaryCardAnchor(edge), in: overlay)
        if overlay.isVisible { card = .summary }
    }

    private func copy(_ item: Suggestion) {
        guard valid(item), let range = Range(item.edit.range, in: item.snapshot.sentence.text) else { invalidate(); return }
        let text = item.snapshot.sentence.text.replacingCharacters(in: range, with: item.edit.new)
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
        dismiss(item, ignored: false)
    }

    private func dismiss(_ item: Suggestion, ignored: Bool = true) {
        let wasSummary = card == .summary
        if ignored { checkStatus.dismissSuggestion() }
        suggestions.removeAll { $0.id == item.id }
        copyOnly.remove(item.id)
        geometry.removeAll(); hideMarks(); closeCard()
        if suggestions.isEmpty { summaryButton.orderOut(nil) }
        else { refreshLayout(); if wasSummary { showSummary() } }
    }

    private func more(_ item: Suggestion) {
        guard valid(item), let edge = summaryAnchor(item.snapshot.host.viewport()) else { invalidate(); return }
        closeCard()
        let phrase = item.edit.phrase(in: item.snapshot.sentence.text)
        let view = row([], buttons: [
            ("复制修正句", { [weak self] in self?.copy(item) }),
            ("这是误报", { [weak self] in
                guard let self, self.valid(item) else { return }
                self.feedback(.falseAlarm, item.id, item.edit, item.snapshot); self.dismiss(item)
            }),
            ("保留「\(phrase)」", { [weak self] in self?.save(item, phrase, nil) }),
            ("此应用自动改「\(phrase)」", { [weak self] in self?.save(item, phrase, item.edit) }),
            ("本地再检查", { [weak self] in
                guard let self, self.valid(item) else { return }
                self.invalidate()
                SelectionAIPanel.shared.openLocalProofreading(item.snapshot.sentence.text, scope: item.snapshot.host.scope, deep: true)
            })])
        panel(view, at: summaryCardAnchor(edge), in: overlay)
        if overlay.isVisible { card = .more(item.id) }
    }

    private func save(_ item: Suggestion, _ phrase: String, _ edit: ProofreadEdit?) {
        guard valid(item) else { invalidate(); return }
        do { try store?.saveTerm(scope: item.snapshot.host.scope, phrase: phrase, edit: edit) }
        catch { status = "保存词条失败" }
        dismiss(item)
    }
    private func feedback(_ vote: ProofreadFeedbackStore.Vote, _ id: UUID, _ edit: ProofreadEdit, _ snap: ProofreadSnapshot) {
        guard let store else { return }
        do { try store.vote(vote, id: id, scope: snap.host.scope, text: snap.sentence.text, edit: edit) }
        catch { status = "记录反馈失败"; return }
        idle?.cancel()
        idle = Task {
            do {
                try await Task.sleep(nanoseconds: 3_000_000_000)
                guard !pressureLimited, let url = Bundle.main.url(forResource: "proofread-replay", withExtension: "json") else { return }
                let frozen = try JSONDecoder().decode([ProofreadReplayCase].self, from: Data(contentsOf: url))
                if try store.updatePolicy(scope: snap.host.scope, frozen: frozen) { assessment = "离线回放通过，已更新该应用的阈值" }
            } catch { }
        }
    }
    @discardableResult
    private func confirm(_ item: Suggestion, prepared: ProofreadSnapshot.Replacement? = nil,
                         automatic: Bool = false) -> Bool {
        guard confirmation.applying == nil, !copyOnly.contains(item.id),
              let replacement = prepared ?? writableReplacement(item),
              confirmation.claim(item.id) else { return false }
        finishConfirmation(item, replacement: replacement, automatic: automatic)
        return true
    }

    private func finishConfirmation(_ item: Suggestion, replacement: ProofreadSnapshot.Replacement,
                                    automatic: Bool, tabAcknowledged: Bool? = nil) {
        pendingAnalysis.clear()
        job?.cancel(); job = nil
        checkDeadline?.cancel(); checkDeadline = nil
        checkStatus.interrupt(.unverified)
        statusPanel.hide()
        let previous = suggestions
        closeCard(); hideMarks(); summaryButton.orderOut(nil); undoPanel.orderOut(nil)
        let token = revision
        let interaction = hostInteraction
        if tabAcknowledged == nil { watchSelectionBeforeDispatch(replacement, caret: item.snapshot.sample.cursor) }
        Task {
            defer { confirmation.finish(); prewriteSelection = nil }
            let snapshot = item.snapshot
            let outcome: ProofreadSnapshot.Outcome
            if let tabAcknowledged {
                if tabAcknowledged {
                    outcome = await snapshot.verifyWrite(item.edit, prepared: replacement) {
                        self.hostInteraction == interaction && self.current(token, snapshot.host) &&
                            snapshot.host.same(as: ProofreadHost.focused(snapshot.host.app)) &&
                            snapshot.host.composition.permitsSampling
                    }
                } else {
                    outcome = .uncertain
                }
            } else {
                outcome = await snapshot.apply(item.edit, prepared: replacement,
                                               ownsOperation: { self.hostInteraction == interaction },
                                               beginDispatch: { self.prewriteSelection = nil }) {
                    self.current(token, snapshot.host)
                }
            }
            let sameRevision = revision == token
            switch outcome {
            case .notWritten:
                status = "未写回，可复制修正句"
                if sameRevision {
                    if item.snapshot.current() { copyOnly.insert(item.id); refreshLayout() }
                    else { invalidate() }
                }
            case .uncertain:
                if sameRevision { invalidate() }
                status = "写回未确认，请在原应用检查"
                if sameRevision, item.snapshot.host.same(as: ProofreadHost.focused(item.snapshot.host.app)) {
                    seedObservation(in: item.snapshot.host)
                }
            case .verified(let after):
                if sameRevision { invalidate() }
                status = "写回已核验"
                if !automatic { feedback(.accepted, item.id, item.edit, item.snapshot) }
                guard sameRevision else { return }
                lastSample = after.sample; changes.adoptVerifiedWrite(after.sample)
                checkStatus.recordVerifiedWrite(NSRange(location: replacement.target.location, length: item.edit.new.utf16.count))
                undo = (item, after, automatic)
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
        } else if let edge = summaryAnchor(viewport) {
            anchor = edge
        } else {
            undoPanel.orderOut(nil)
            return
        }
        let view = undoPanel.isVisible ? undoPanel.contentView : nil
        panel(view ?? row([NSTextField(labelWithString: "已改为「\(item.edit.new)」")], buttons: [
            ("撤销本次", { [weak self] in self?.reverse(edit) })
        ]), at: anchor, in: undoPanel)
    }

    private func reverse(_ edit: ProofreadEdit) {
        guard let undo, let replacement = undo.after.replacement(edit), confirmation.claim(undo.item.id) else { return }
        let token = revision
        let interaction = hostInteraction
        watchSelectionBeforeDispatch(replacement, caret: undo.after.sample.cursor)
        closeCard()
        checkStatus.interrupt(.unverified)
        statusPanel.hide()
        Task {
            defer { confirmation.finish(); prewriteSelection = nil; if revision == token { invalidate(reason: nil) } }
            switch await undo.after.apply(edit, prepared: replacement, ownsOperation: { self.hostInteraction == interaction },
                                          beginDispatch: { self.prewriteSelection = nil },
                                          valid: { self.current(token, undo.after.host) }) {
            case .verified(let restored):
                lastSample = restored.sample; changes.adoptVerifiedWrite(restored.sample)
                if revision == token {
                    checkStatus.recordVerifiedWrite(NSRange(location: replacement.target.location, length: edit.new.utf16.count))
                }
                if !undo.automatic { feedback(.undone, undo.item.id, undo.item.edit, undo.item.snapshot) }
                status = "已核验撤销"
            case .notWritten: status = "无法安全撤销，请在原应用检查"
            case .uncertain: status = "撤销结果未确认"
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
