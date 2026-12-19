import AppKit
import Carbon
import SwiftUI

private final class ProofreadPanel: NSPanel {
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
    private var undoHistory: [(item: Suggestion, after: ProofreadSnapshot, automatic: Bool)] = []
    private var undo: (item: Suggestion, after: ProofreadSnapshot, automatic: Bool)? { undoHistory.last }
    private let overlay = ProofreadPanel.make()
    private let summaryButton = ProofreadPanel.make()
    private let undoPanel = ProofreadPanel.make()
    @Published private(set) var inputEvent: ProofreadInputEvent?
    @Published private(set) var status = "未开启"
    @Published private(set) var modelStatus = "未加载"
    @Published private(set) var reviewerStatus = "未启用 Qwen 复核"
    @Published private(set) var assessment = ""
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
    func diagnostic(for app: NSRunningApplication?) -> String {
        var lines = ["本地实时校对 · " + modelStatus, reviewerStatus]
        guard let app else { return (lines + [status]).joined(separator: "\n") }
        guard ProofreadPreferences.allows(ProofreadHost.identity(app), in: defaults) else {
            return (lines + [L10n.text("Live proofreading is paused or excluded here.")]).joined(separator: "\n")
        }
        guard let live = ProofreadHost.focused(app) else {
            return (lines + ["焦点、编辑权限或文档身份未核实，可用「所选文字本地校对」。"]).joined(separator: "\n")
        }
        let state = live.composition
        lines += [state.rawValue, live.writable ? "写回时复核原文、光标和文档身份" : "仅提供复制", status]
        return lines.joined(separator: "\n")
    }
    func start() {
        guard prefs == nil else { return }
        prefs = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.configure() }
        }
        configure()
    }
    private func configure() {
        let on = defaults.bool(forKey: ProofreadPreferences.enabled), review = defaults.bool(forKey: ProofreadPreferences.review)
        let signature = "\(on):\(review):\(ProofreadPreferences.scope(defaults)):\(ProofreadPreferences.apps(defaults)):\(SelectionScope.isPaused(in: defaults)):\(SelectionScope.privacyMode(in: defaults)):\(SelectionScope.privacyApps(in: defaults))"
        guard signature != preferenceSignature else { return }
        preferenceSignature = signature
        if enabled { detach(); clearMonitors() }
        enabled = on
        ProofreadTrace.record("preferences", "enabled=\(on) selected-host-count=\(ProofreadPreferences.apps(defaults).count)")
        warmID += 1
        let token = warmID
        warm?.cancel()
        if !on || !review { Task { await ProofreadReview.shared.stop() }; reviewerStatus = "未启用 Qwen 复核" }
        guard on else {
            reportPause(.disabled)
            browserAccess.update(for: nil); status = "未开启"; modelStatus = "未加载"
            Task { await engine.unload(reason: "disabled") }
            return
        }
        modelStatus = "正在预热 MacBERT"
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
                }
            } catch {
                ProofreadTrace.record("warm", "failed cancelled=\(Task.isCancelled)")
                if token == warmID { modelStatus = error.localizedDescription }
            }
        }
        #if NC_APP
        KeywordListener.shared.startIfNeeded()
        #endif
        if review && !pressureLimited {
            reviewerStatus = "正在校验本地权重"
            Task { await ProofreadReview.shared.prepare(); if token == warmID { reviewerStatus = await ProofreadReview.shared.status } }
        }
        notification = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.attach() }
        }
        inputSource = DistributedNotificationCenter.default().addObserver(
            forName: .init(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.noteHostInteraction()
                self.suspendObservation()
                self.deferReconciliation(by: 0.12)
            }
        }
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.scrollWheel, .mouseMoved, .leftMouseDragged,
                                                               .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.input(event) }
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
                self.invalidate()
                Task { await ProofreadReview.shared.stop(); self.reviewerStatus = "内存紧张，已释放 Qwen" }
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
        warmID += 1; warm?.cancel(); idle?.cancel()
        detach(); clearMonitors(); browserAccess.update(for: nil)
        Task { await ProofreadReview.shared.stop(); await engine.unload(reason: "stopped") }
    }
    private func invalidate() {
        revision &+= 1
        job?.cancel(); job = nil
        suggestions.removeAll(); geometry.removeAll(); undoHistory.removeAll(); copyOnly.removeAll()
        hideMarks(); summaryButton.orderOut(nil); undoPanel.orderOut(nil); closeCard()
    }

    private func detach() {
        hostInteraction &+= 1
        invalidate()
        if let observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes) }
        observer = nil; host = nil; observedField = nil
        poll?.invalidate(); poll = nil
        resetObservation()
    }

    private func resetObservation() {
        changes.reset(to: nil); lastSample = nil
        pendingAnalysis.clear()
        reconciliation?.cancel(); reconciliation = nil
        schedule = ProofreadReconciliation(); layoutAfter = 0
    }

    private func reportPause(_ reason: ProofreadInputPause) {
        let event = ProofreadInputEvent.paused(reason)
        guard inputEvent != event else { return }
        inputEvent = event
        ProofreadTrace.record("input-pause", reason.rawValue)
    }

    private func attach() {
        detach()
        guard enabled else { return }
        guard AXIsProcessTrusted() else {
            reportPause(.accessibilityUnavailable)
            ProofreadTrace.record("attach", "accessibility-unavailable")
            browserAccess.update(for: nil); status = L10n.text("Accessibility permission is required."); return
        }
        guard let app = NSWorkspace.shared.frontmostApplication else {
            reportPause(.focusUnavailable)
            browserAccess.update(for: nil); return
        }
        let id = ProofreadHost.identity(app)
        if let reason = ProofreadPreferences.denial(id, in: defaults) {
            reportPause(reason)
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
        bindField()
        // A renderer may expose its first editor after activation, or provide
        // no AX notifications. Keep the watchdog attached to the application.
        let timer = Timer(timeInterval: 0.28, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconcile() }
        }
        RunLoop.main.add(timer, forMode: .common)
        poll = timer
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

    private func bindField(_ live: ProofreadHost? = nil) {
        guard let app = NSWorkspace.shared.frontmostApplication,
              ProofreadPreferences.allows(ProofreadHost.identity(app), in: defaults) else { return }
        if !IsSecureEventInputEnabled() { browserAccess.update(for: app) }
        guard let live = live ?? ProofreadHost.focused(app, onPause: { reportPause($0) }) else {
            if inputEvent == .paused(.privateField) {
                status = L10n.text("Live proofreading skips secure, sensitive, search, and address fields.")
            } else {
                status = L10n.text("No editable field is available. Select text for a manual check.")
            }
            return
        }
        if live.same(as: host) { return }
        clearField()
        observedField = live.field
        fieldNotifications.forEach { _ = watch(live.field, $0) }
        windowNotifications.forEach { _ = watch(live.window, $0) }
        host = live
        inputEvent = nil
        seedObservation(in: live)
        ProofreadTrace.record("baseline", "\(live.scope) captured=\(lastSample != nil)")
        if lastSample != nil { status = L10n.format("Watching the focused editor in %@.", app.localizedName ?? live.scope) }
        deferReconciliation(by: ProofreadReconciliation.notificationDelay)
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
            for name in windowNotifications { AXObserverRemoveNotification(observer, host.window, name as CFString) }
        }
        host = nil; observedField = nil
    }

    private func input(_ event: NSEvent) {
        guard host != nil else { return }
        switch event.type {
        case .scrollWheel:
            noteHostInteraction()
            deferLayout()
        case .leftMouseDragged:
            noteHostInteraction()
            updateHover()
        case .mouseMoved:
            updateHover()
        default:
            // Panel clicks are local events. A host click closes any active card;
            // AX observes whether it moved the caret, switched fields or committed text.
            noteHostInteraction()
            closeCard()
        }
    }

    func noteHostInteraction() {
        if confirmation.applying != nil { hostInteraction &+= 1 }
    }

    private func deferLayout() {
        guard !suggestions.isEmpty || undo != nil || summaryButton.isVisible else { return }
        layoutAfter = ProcessInfo.processInfo.systemUptime + 0.09
        hideMarks(); geometry.removeAll(); summaryButton.orderOut(nil); undoPanel.orderOut(nil); closeCard()
        deferReconciliation(by: 0.09)
    }

    func routeKey(_ event: CGEvent) -> Bool {
        guard event.type == .keyDown, confirmation.applying == nil else { return false }
        if event.getIntegerValueField(.keyboardEventKeycode) == 53, card != nil { closeCard() }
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
            status = L10n.text("No correction was sent. Check the selection in the original app.")
            return false
        case .dispatched(let acknowledged):
            finishConfirmation(item, replacement: prepared, automatic: false, tabAcknowledged: acknowledged)
            return true
        }
    }

    private func changed(_ element: AXUIElement, _ name: String) {
        ProofreadTrace.record("ax-event", name)
        if [kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification, kAXUIElementDestroyedNotification].contains(name) {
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
        let now = ProcessInfo.processInfo.systemUptime
        guard confirmation.applying == nil else {
            ProofreadTrace.record("reconcile-start", "\(trigger) write-in-progress")
            return
        }
        let deadline = schedule.deadline
        guard schedule.isDue(at: now) else { return }
        ProofreadTrace.record("reconcile-start", "\(trigger) deadline-ms=\(deadline.map { $0 * 1000 } ?? 0)")
        reconciliation?.cancel(); reconciliation = nil
        guard let host else { bindField(); return }
        guard allowed(host) else {
            let reason = ProofreadPreferences.denial(host.scope, in: defaults) ??
                (IsSecureEventInputEnabled() ? .privateField : SelectionAIPanel.shared.isShowingWritingPanel ? .writingPanel : .focusUnavailable)
            reportPause(reason)
            if reason == .privateField { clearField() }
            else { suspendObservation() }
            return
        }
        guard let live = ProofreadHost.focused(host.app, onPause: { reportPause($0) }, canRead: { allowed(host) }) else {
            clearField()
            return
        }
        guard host.same(as: live) else { bindField(live); return }
        let input = HostShortcutInputSource.current
        let state = host.compositionState(input: input)
        guard state == .committed else {
            suspendObservation()
            ProofreadTrace.record("reconcile", "\(host.scope) suspended ime=\(state)")
            reportPause(state == .composing ? .compositionActive : .compositionUnverifiable)
            status = L10n.text(state == .composing ? "Waiting for the input method to commit." :
                "The input method’s composition state is unavailable.")
            return
        }
        let sample = host.textSample(canRead: { allowed(host) })
        let afterCapture = host.composition
        guard afterCapture == .committed else {
            suspendObservation()
            reportPause(afterCapture == .composing ? .compositionActive : .compositionUnverifiable)
            status = L10n.text(afterCapture == .composing ? "Waiting for the input method to commit." :
                "The input method’s composition state is unavailable.")
            return
        }
        guard let sample else {
            suspendObservation()
            reportPause(.textUnavailable)
            status = L10n.text("Committed text is unavailable. Select text for a manual check.")
            showManualHint(in: host)
            return
        }
        if case .paused(let previous) = inputEvent, previous != .geometryUnavailable,
           previous != .memoryPressure || !criticalPressure {
            inputEvent = nil
            status = L10n.format("Watching the focused editor in %@.", host.app.localizedName ?? host.scope)
        }
        if suggestions.isEmpty { summaryButton.orderOut(nil) }
        guard lastSample != nil else {
            changes.reset(to: sample)
            lastSample = sample
            return
        }
        let captured = ProcessInfo.processInfo.systemUptime
        let observation = changes.observe(sample, at: captured, stableFor: ProofreadReconciliation.stabilityInterval,
                                          composition: state)
        ProofreadTrace.record("reconcile", "\(host.scope) \(observation) ime=\(state)")
        if observation != .provisional {
            if let lastSample, lastSample != sample { invalidate() }
            lastSample = sample
        }
        switch observation {
        case .unchanged: break
        case .provisional:
            suspendObservation()
            reportPause(.compositionUnverifiable)
            status = L10n.text("The input method’s composition state is unavailable.")
            return
        case .settle:
            deferReconciliation(by: max(0, changes.settlesAt - ProcessInfo.processInfo.systemUptime))
            return
        case .committed(let range):
            inputEvent = .committed(utf16Length: range.length)
            ProofreadTrace.record("input-commit", "utf16-length=\(range.length)")
            pendingAnalysis.record(range, in: sample, excluding: changes.untrustedRanges)
        }
        if let request = pendingAnalysis.matching(sample), job == nil {
            if !criticalPressure { check(request, in: host) }
            else { reportPause(.memoryPressure) }
        }
        if now >= layoutAfter { refreshLayout() }
    }

    private func suspendObservation() {
        changes.suspend()
        if !suggestions.isEmpty || undo != nil || job != nil { invalidate() }
        summaryButton.orderOut(nil)
    }

    private func check(_ request: ProofreadAnalysisRequest, in host: ProofreadHost) {
        let sample = request.sample
        let changed = request.sentences
        let visible = changed.count > 1 ? host.visibleCharacters : nil
        let sentences = changed.sorted { lhs, rhs in
            func priority(_ sentence: ProofreadSentence) -> (Int, Int) {
                let end = sentence.offset + sentence.text.utf16.count
                let extent = NSRange(location: sentence.offset, length: end - sentence.offset)
                let atCaret = (sentence.offset...end).contains(sample.cursor)
                let onScreen = visible.map { NSIntersectionRange($0, extent).length > 0 } ?? false
                return (atCaret ? 0 : onScreen ? 1 : 2, min(abs(sample.cursor - end), abs(sample.cursor - sentence.offset)))
            }
            return priority(lhs) < priority(rhs)
        }
        ProofreadTrace.record("sentences", "\(host.scope) count=\(sentences.count) visible-range=\(visible != nil)")
        guard !sentences.isEmpty else { pendingAnalysis.complete(request); return }
        let token = revision
        job = Task {
            defer { if revision == token { job = nil } }
            do {
                ProofreadTrace.record("feedback-store", "\(host.scope) opening")
                guard let store else {
                    ProofreadTrace.record("candidates", "\(host.scope) feedback-store-unavailable")
                    pendingAnalysis.complete(request)
                    status = "本地反馈库不可用，已暂停自动提示"; return
                }
                ProofreadTrace.record("feedback-store", "\(host.scope) ready")
                for sentence in sentences.prefix(4) {
                    let snap = ProofreadSnapshot(host: host, sentence: sentence, sample: sample)
                    analyses += 1
                    ProofreadTrace.record("analysis-bounds", "\(host.scope) change=\(request.range) " +
                        "sentence-offset=\(sentence.offset) sentence-length=\(sentence.text.utf16.count) " +
                        "context-length=\(sentence.context.utf16.count) excluded=\(request.excluded.count)")
                    ProofreadTrace.record("candidates", "\(host.scope) started length=\(sentence.text.utf16.count)")
                    let raw = try await engine.candidates(sentence.text)
                    ProofreadTrace.record("candidates", "\(host.scope) raw=\(raw.count)")
                    guard current(token, host) else {
                        ProofreadTrace.record("candidates", "\(host.scope) revision-changed-after-inference cancelled=\(Task.isCancelled)")
                        return
                    }
                    guard snap.current() else {
                        ProofreadTrace.record("candidates", "\(host.scope) source-stale-after-inference request-retained")
                        return
                    }
                    modelStatus = pressureLimited ? "MacBERT · 节省内存模式" : "MacBERT · 离线就绪"
                    var options = try store.suggestions(raw, text: sentence.text, scope: host.scope)
                    ProofreadTrace.record("candidates", "\(host.scope) eligible=\(options.count)")
                    if options.isEmpty, defaults.bool(forKey: ProofreadPreferences.review), !pressureLimited,
                       !raw.isEmpty || ["在发", "在去", "留程", "的得"].contains(where: sentence.text.contains) {
                        let reviewed = try await ProofreadReview.shared.review(sentence.text, context: sentence.context)
                        reviewerStatus = await ProofreadReview.shared.statistics
                        guard current(token, host), snap.current() else { return }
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
                    if suggestions.count > previousCount { refreshLayout() }
                    if suggestions.count == 3 { break }
                }
                pendingAnalysis.complete(request)
            } catch {
                ProofreadTrace.record("candidates", "\(host.scope) failed cancelled=\(Task.isCancelled)")
                if revision == token && !Task.isCancelled {
                    pendingAnalysis.complete(request)
                    status = error.localizedDescription
                }
            }
        }
    }

    private func allowed(_ host: ProofreadHost) -> Bool {
        enabled && ProofreadPreferences.allows(host.scope, in: defaults) && !IsSecureEventInputEnabled() &&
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

    private func suggestionView(_ item: Suggestion, writable: Bool, tab: Bool = false) -> NSView {
        let view = NSStackView()
        view.orientation = .vertical; view.alignment = .leading; view.spacing = 1
        view.addArrangedSubview(row(difference(item.edit), buttons: actions(item, writable: writable, tab: tab)))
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
            guard let self, self.allowed(host), host.same(as: self.host) else { return }
            guard let text = ProofreadManual.selection(in: host.app) else {
                self.status = L10n.text("Select 1–160 characters of ordinary text for a manual check.")
                return
            }
            self.invalidate()
            SelectionAIPanel.shared.openLocalProofreading(text, scope: host.scope, deep: false)
        })]), at: edge, in: summaryButton)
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
        let label = L10n.format("Proofreading (%d)", suggestions.count)
        if (summaryButton.contentView as? NSStackView)?.arrangedSubviews.compactMap({ $0 as? NSButton }).first?.title != label {
            summaryButton.contentView = row([], buttons: [(label, { [weak self] in self?.toggleSummary() })])
        }
        if let view = summaryButton.contentView {
            let wasVisible = summaryButton.isVisible
            panel(view, at: edge, in: summaryButton)
            if !wasVisible { ProofreadTrace.record("paint", "\(host.scope) summary-ordered visible=\(summaryButton.isVisible)") }
            if moved || !wasVisible { tracePanel(summaryButton, kind: "summary", scope: host.scope) }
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
        CGRect(x: edge.minX, y: summaryButton.frame.minY - 1, width: 1, height: 1)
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
        guard confirmation.applying == nil, card != .summary else { return }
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

    private func actions(_ item: Suggestion, writable: Bool, tab: Bool = false) -> [(String, () -> Void)] {
        return [
            (L10n.text(writable ? (tab ? "Apply (Tab)" : "Apply") : "Copy"), { [weak self] in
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
            (L10n.text("Ignore once"), { [weak self] in self?.dismiss(item) }),
            (L10n.text("More options"), { [weak self] in self?.more(item) })
        ]
    }

    private func show(_ item: Suggestion, at rect: CGRect) {
        closeCard()
        let prepared = writableReplacement(item)
        // Browser selection can settle after Tab has already been delivered.
        // Notes identity also needs an Apple event outside the key tap.
        #if NC_APP
        let tapAvailable = KeywordListener.shared.isRunning
        #else
        let tapAvailable = false
        #endif
        let tab = prepared != nil && tapAvailable && HostShortcutInputSource.current == .layout &&
            item.snapshot.host.composition == .committed &&
            ProofreadConfirmation.supportsTab(in: item.snapshot.host.scope, hasWebArea: item.snapshot.host.page != nil)
        let view = suggestionView(item, writable: prepared != nil, tab: tab)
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
        guard let first = suggestions.first, valid(first),
              let edge = summaryAnchor(first.snapshot.host.viewport() ?? first.snapshot.host.windowViewport) else { invalidate(); return }
        closeCard()
        let list = NSStackView()
        list.orientation = .vertical; list.alignment = .leading; list.spacing = 1
        for item in suggestions {
            list.addArrangedSubview(suggestionView(item, writable: writableReplacement(item) != nil))
        }
        panel(list, at: summaryCardAnchor(edge), in: overlay)
        if overlay.isVisible { card = .summary }
    }

    private func copy(_ item: Suggestion) {
        guard valid(item), let range = Range(item.edit.range, in: item.snapshot.sentence.text) else { invalidate(); return }
        let text = item.snapshot.sentence.text.replacingCharacters(in: range, with: item.edit.new)
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
        dismiss(item)
    }

    private func dismiss(_ item: Suggestion) {
        let wasSummary = card == .summary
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
        let view = row([], buttons: [
            (L10n.text("Copy corrected sentence"), { [weak self] in self?.copy(item) }),
            (L10n.text("Report false alarm"), { [weak self] in
                guard let self, self.valid(item) else { return }
                self.feedback(.falseAlarm, item.id, item.edit, item.snapshot); self.dismiss(item)
            }),
            (L10n.format("Protect “%@” in this app", item.edit.old), { [weak self] in self?.save(item, item.edit.old, nil) }),
            (L10n.format("Auto-correct “%@” in this app", phrase), { [weak self] in self?.save(item, phrase, item.edit) }),
            (L10n.text("Check again locally"), { [weak self] in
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
        let previous = suggestions
        let previousUndo = undoHistory
        closeCard(); hideMarks(); summaryButton.orderOut(nil); undoPanel.orderOut(nil)
        let token = revision
        let interaction = hostInteraction
        if tabAcknowledged == nil { watchSelectionBeforeDispatch(replacement, caret: item.snapshot.sample.cursor) }
        Task {
            defer { confirmation.finish(); prewriteSelection = nil }
            let snapshot = item.snapshot
            let outcome: ProofreadSnapshot.Outcome
            if let tabAcknowledged {
                ProofreadTrace.record("write", "tab-acknowledged=\(tabAcknowledged)")
                outcome = await snapshot.verifyWrite(item.edit, prepared: replacement) {
                    self.hostInteraction == interaction && self.current(token, snapshot.host) &&
                        snapshot.host.same(as: ProofreadHost.focused(snapshot.host.app)) &&
                        snapshot.host.composition == .committed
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
                status = L10n.text("No correction was sent. You can copy the corrected sentence.")
                if sameRevision {
                    if item.snapshot.current() { copyOnly.insert(item.id); refreshLayout() }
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
                if !automatic { feedback(.accepted, item.id, item.edit, item.snapshot) }
                guard sameRevision else { return }
                lastSample = after.sample; changes.adoptVerifiedWrite(after.sample)
                if previousUndo.last?.after.sample == snapshot.sample { undoHistory = Array(previousUndo.suffix(4)) }
                undoHistory.append((item, after, automatic))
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

private final class ProofreadButton: NSButton {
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
