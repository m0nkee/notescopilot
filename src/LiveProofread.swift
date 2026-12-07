import AppKit
import Carbon
import SwiftUI

enum ProofreadPreferences {
    static let enabled = "nc.proofread.enabled", hosts = "nc.proofread.hosts", review = "nc.proofread.review"
    static func apps(_ defaults: UserDefaults = .standard) -> [String] {
        defaults.stringArray(forKey: hosts) ?? ["com.apple.Notes", "com.apple.TextEdit"]
    }
    static func allows(_ id: String, in defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: enabled) && apps(defaults).contains(id) && !SelectionScope.isPaused(in: defaults)
            && SelectionScope.passesAppList(id, in: defaults)
    }
}

private final class ProofreadPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class LiveProofreadController: ObservableObject {
    static let shared = LiveProofreadController()
    private let defaults: UserDefaults
    private let engine: LocalProofreader
    private var store: ProofreadFeedbackStore? { injectedStore ?? ProofreadFeedbackStore.standard }
    private let injectedStore: ProofreadFeedbackStore?
    private var revision = 0
    private var job: Task<Void, Never>?, warm: Task<Void, Never>?, idle: Task<Void, Never>?
    private var notification: NSObjectProtocol?, prefs: NSObjectProtocol?
    private var observer: AXObserver?, host: ProofreadHost?, appElement: AXUIElement?, observedField: AXUIElement?
    private var monitor: Any?, guardTimer: Timer?, pressure: DispatchSourceMemoryPressure?
    private var preferenceSignature = "", pendingValue = false, sawComposition = false, commitWitness = false
    private let browserAccess = BrowserSelectionAccess()
    private var applying = false, enabled = false, pressureLimited = false, criticalPressure = false
    private var warmID = 0
    private var visible: (id: UUID, edit: ProofreadEdit, snap: ProofreadSnapshot)?
    private var undo: (id: UUID, edit: ProofreadEdit, before: ProofreadSnapshot, after: ProofreadSnapshot, automatic: Bool)?
    private let overlay = ProofreadPanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless],
                                         backing: .buffered, defer: true)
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
        overlay.level = .floating
        overlay.hidesOnDeactivate = false
        overlay.isReleasedWhenClosed = false
        overlay.isFloatingPanel = true
        overlay.becomesKeyOnlyIfNeeded = true
        overlay.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        overlay.backgroundColor = .windowBackgroundColor
        overlay.hasShadow = true
        overlay.setAccessibilityLabel("本地校对建议")
    }
    func diagnostic(for app: NSRunningApplication?) -> String {
        var lines = ["本地实时校对 · " + modelStatus, reviewerStatus]
        guard let app, let id = app.bundleIdentifier else { return (lines + [status]).joined(separator: "\n") }
        guard ProofreadPreferences.allows(id, in: defaults) else { return (lines + ["该应用未启用或已暂停"]).joined(separator: "\n") }
        guard let live = ProofreadHost.focused(app) else {
            return (lines + ["焦点、编辑权限或文档身份未核实，可用「所选文字本地校对」。"]).joined(separator: "\n")
        }
        let state = live.composition(observedCommit: live.same(as: host) && commitWitness)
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
        let signature = "\(on):\(review):\(ProofreadPreferences.apps(defaults)):\(SelectionScope.isPaused(in: defaults)):\(SelectionScope.privacyMode(in: defaults)):\(SelectionScope.privacyApps(in: defaults))"
        guard signature != preferenceSignature else { return }
        preferenceSignature = signature
        if enabled { detach(); clearMonitors() }
        enabled = on
        warmID += 1
        let token = warmID
        warm?.cancel()
        if !on || !review { Task { await ProofreadReview.shared.stop() }; reviewerStatus = "未启用 Qwen 复核" }
        guard on else { browserAccess.update(for: nil); status = "未开启"; modelStatus = "未加载"; Task { await engine.unload() }; return }
        modelStatus = "正在预热 MacBERT"
        warm = Task {
            do { try await engine.warm(); if token == warmID { modelStatus = "MacBERT · 离线就绪" } }
            catch { if token == warmID { modelStatus = error.localizedDescription } }
        }
        if review && !pressureLimited {
            reviewerStatus = "正在校验本地权重"
            Task { await ProofreadReview.shared.prepare(); if token == warmID { reviewerStatus = await ProofreadReview.shared.status } }
        }
        notification = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.attach() }
        }
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .scrollWheel, .leftMouseDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.input(event) }
        }
        let memory = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical, .normal], queue: .main)
        memory.setEventHandler { [weak self] in
            guard let self else { return }
            self.pressureLimited = !memory.data.contains(.normal)
            self.criticalPressure = memory.data.contains(.critical)
            let limited = self.pressureLimited
            Task { await self.engine.setMemoryLimited(limited) }
            if self.criticalPressure { Task { await self.engine.unload() }; self.modelStatus = "内存不足，已暂停快检" }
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
        pressure?.setEventHandler {}; pressure?.cancel(); pressure = nil
        notification = nil; monitor = nil
    }
    func stop() {
        if let prefs { NotificationCenter.default.removeObserver(prefs) }
        prefs = nil; enabled = false; preferenceSignature = ""
        warmID += 1; warm?.cancel(); idle?.cancel()
        detach(); clearMonitors(); browserAccess.update(for: nil)
        Task { await ProofreadReview.shared.stop(); await engine.unload() }
    }
    private func invalidate() {
        revision &+= 1
        job?.cancel(); job = nil
        pendingValue = false
        visible = nil; undo = nil
        guardTimer?.invalidate(); guardTimer = nil
        overlay.orderOut(nil)
    }
    private func detach() {
        invalidate()
        if let observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes) }
        observer = nil; appElement = nil; host = nil; observedField = nil; sawComposition = false; commitWitness = false
    }
    private func attach() {
        detach()
        guard enabled, AXIsProcessTrusted() else { status = "需要辅助功能权限"; return }
        guard let app = NSWorkspace.shared.frontmostApplication, let id = app.bundleIdentifier,
              ProofreadPreferences.allows(id, in: defaults) else { browserAccess.update(for: nil); status = "前台应用不在启用范围"; return }
        browserAccess.update(for: app)
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.12)
        var created: AXObserver?
        let callback: AXObserverCallback = { _, node, name, ref in
            guard let ref else { return }
            let controller = Unmanaged<LiveProofreadController>.fromOpaque(ref).takeUnretainedValue()
            MainActor.assumeIsolated { controller.changed(node, name as String) }
        }
        guard AXObserverCreate(app.processIdentifier, callback, &created) == .success, let created else {
            status = "不支持焦点通知，请手动校对选区"; return
        }
        observer = created; appElement = element
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .commonModes)
        _ = watch(element, kAXFocusedUIElementChangedNotification)
        _ = watch(element, kAXFocusedWindowChangedNotification)
        bindField()
        if host == nil {
            // Electron and Chromium publish their renderer asynchronously after the AX request.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self, self.enabled, self.host == nil, self.observer === created,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else { return }
                self.bindField()
            }
        }
    }
    private func watch(_ element: AXUIElement, _ name: String) -> Bool {
        guard let observer else { return false }
        let result = AXObserverAddNotification(observer, element, name as CFString, Unmanaged.passUnretained(self).toOpaque())
        return result == .success || result == .notificationAlreadyRegistered
    }
    private func bindField() {
        invalidate()
        if let observer, let observedField {
            for n in [kAXValueChangedNotification, kAXSelectedTextChangedNotification, kAXUIElementDestroyedNotification] {
                AXObserverRemoveNotification(observer, observedField, n as CFString)
            }
        }
        host = nil; observedField = nil; sawComposition = false; commitWitness = false
        guard let app = NSWorkspace.shared.frontmostApplication, let id = app.bundleIdentifier,
              ProofreadPreferences.allows(id, in: defaults), let live = ProofreadHost.focused(app) else {
            status = "未发现可校对的焦点编辑器，请手动选择正文"; return
        }
        observedField = live.field
        guard watch(live.field, kAXValueChangedNotification), watch(live.field, kAXSelectedTextChangedNotification) else {
            status = "控件未提供文本或光标通知，请手动校对选区"; return
        }
        _ = watch(live.field, kAXUIElementDestroyedNotification)
        host = live; status = "已观察 \(ProofreadHost.knownApps[id] ?? id) 编辑器"
    }
    private func input(_ event: NSEvent) {
        guard let host else { return }
        let wasComposing = sawComposition || host.composition == .composing
        invalidate()
        commitWitness = false
        guard event.type == .keyDown, event.keyCode != 53 else { sawComposition = false; return }
        sawComposition = wasComposing
        // The global key callback and the host AX commit notification may arrive in
        // either order. A witnessed candidate selection needs one final settled read.
        let commitKeys: Set<UInt16> = [49, 36, 76, 18, 19, 20, 21, 22, 23, 25, 26, 28, 29]
        if wasComposing && commitKeys.contains(event.keyCode) { schedule(host) }
    }
    private func changed(_ element: AXUIElement, _ name: String) {
        if [kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification, kAXUIElementDestroyedNotification].contains(name) {
            if name != kAXUIElementDestroyedNotification, let host, host.same(as: ProofreadHost.focused(host.app)) { return }
            bindField(); return
        }
        guard let host, CFEqual(host.field, element), !applying else { return }
        if let undo, undo.after.current(observedCommit: commitWitness) { return }
        let shouldCheck = pendingValue || name == kAXValueChangedNotification
        invalidate()
        guard shouldCheck, allowed(host) else { return }
        if host.composition == .composing { sawComposition = true; status = "组词中" }
        schedule(host)
    }
    private func schedule(_ host: ProofreadHost) {
        job?.cancel()
        pendingValue = true
        let token = revision
        // A witnessed Pinyin candidate commit supplies a stronger boundary than an
        // ordinary typing pause. Keep the longer debounce for other AX edits.
        let delay: UInt64 = sawComposition || commitWitness ? 105_000_000 : 260_000_000
        job = Task {
            do {
                try await Task.sleep(nanoseconds: delay)
                guard current(token, host), !criticalPressure else { return }
                pendingValue = false
                guard host.same(as: ProofreadHost.focused(host.app)) else { bindField(); return }
                let state = host.composition(observedCommit: commitWitness || sawComposition)
                if state == .committed && sawComposition { commitWitness = true; sawComposition = false }
                status = state.rawValue
                guard state == .committed, let snap = host.snapshot(observedCommit: commitWitness) else { return }
                analyses += 1
                let raw = try await engine.candidates(snap.sentence.text)
                guard current(token, host), snap.current(observedCommit: commitWitness) else { return }
                guard let store else { status = "本地反馈库不可用，已暂停自动提示"; return }
                modelStatus = pressureLimited ? "MacBERT · 节省内存模式" : "MacBERT · 离线就绪"
                let options = try store.suggestions(raw, text: snap.sentence.text, scope: host.scope)
                if let first = options.first {
                    await present(first, snapshot: snap, token: token)
                } else if defaults.bool(forKey: ProofreadPreferences.review), !pressureLimited,
                          !raw.isEmpty || ["在发", "在去", "留程", "的得"].contains(where: snap.sentence.text.contains) {
                    let reviewed: [ProofreadEdit]
                    do { reviewed = try await ProofreadReview.shared.review(snap.sentence.text, context: snap.sentence.context) }
                    catch {
                        if current(token, host) { reviewerStatus = await ProofreadReview.shared.statistics }
                        throw error
                    }
                    reviewerStatus = await ProofreadReview.shared.statistics
                    guard current(token, host), snap.current(observedCommit: commitWitness) else { return }
                    if let first = try store.suggestions(reviewed, text: snap.sentence.text, scope: host.scope).first {
                        await present(first, snapshot: snap, token: token)
                    }
                }
            } catch { if revision == token && !Task.isCancelled { status = error.localizedDescription } }
        }
    }
    private func present(_ option: (ProofreadEdit, Bool), snapshot snap: ProofreadSnapshot, token: Int) async {
        let (edit, automatic) = option
        guard current(token, snap.host) else { return }
        show(edit, snap)
        if automatic && snap.host.writable { await apply(automatic: true) }
    }
    private func allowed(_ host: ProofreadHost) -> Bool {
        enabled && ProofreadPreferences.allows(host.scope, in: defaults) && !IsSecureEventInputEnabled() &&
            NSWorkspace.shared.frontmostApplication?.processIdentifier == host.app.processIdentifier &&
            !SelectionAIPanel.shared.isShowingWritingPanel
    }
    private func current(_ token: Int, _ host: ProofreadHost) -> Bool {
        !Task.isCancelled && revision == token && allowed(host)
    }
    private func panel(_ text: String, at rect: CGRect, buttons: [(String, () -> Void)]) {
        let stack = NSStackView()
        stack.orientation = .horizontal; stack.spacing = 6; stack.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
        stack.addArrangedSubview(NSTextField(labelWithString: text))
        for (title, action) in buttons {
            let button = ProofreadButton(title: title, perform: action)
            stack.addArrangedSubview(button)
        }
        let size = stack.fittingSize
        let anchor = SelectionAIPanel.screenRect(for: rect)
        guard let screen = NSScreen.screens.first(where: { $0.frame.intersects(anchor) }) else { invalidate(); return }
        let origin = SelectionAIPanel.origin(for: size, near: anchor, within: screen.visibleFrame)
        overlay.contentView = stack
        overlay.setFrame(NSRect(origin: origin, size: size), display: true)
        overlay.orderFrontRegardless()
        overlay.displayIfNeeded()
    }
    private func guardOverlay(_ snap: ProofreadSnapshot, _ edit: ProofreadEdit) {
        guardTimer?.invalidate()
        let original = snap.bounds(edit)
        guardTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.applying else { return }
                if !self.allowed(snap.host) || !snap.current(observedCommit: self.commitWitness) {
                    self.invalidate(); self.status = "焦点、笔记或光标已改变"
                } else if snap.bounds(edit) != original {
                    self.invalidate(); self.status = "文字位置已改变"
                }
            }
        }
    }
    private func show(_ edit: ProofreadEdit, _ snap: ProofreadSnapshot) {
        guard let rect = snap.bounds(edit) else { status = "无法定位，请手动校对选区"; return }
        let id = UUID()
        visible = (id, edit, snap)
        let commit = snap.host.writable
        panel("\(edit.old) → \(edit.new)", at: rect, buttons: [
            (commit ? "接受" : "复制", { [weak self] in
                guard let self, self.visible?.id == id else { return }
                if commit { Task { if self.visible?.id == id { await self.apply(automatic: false) } } }
                else if snap.current(observedCommit: self.commitWitness) {
                    NSPasteboard.general.clearContents(); NSPasteboard.general.setString(edit.new, forType: .string); self.invalidate()
                }
            }), ("忽略", { [weak self] in if self?.visible?.id == id { self?.invalidate() } }), ("更多", { [weak self] in if self?.visible?.id == id { self?.more() } })])
        guardOverlay(snap, edit)
    }
    private func more() {
        guard let item = visible, item.snap.current(observedCommit: commitWitness), let rect = item.snap.bounds(item.edit) else { invalidate(); return }
        let phrase = item.edit.phrase(in: item.snap.sentence.text)
        panel("", at: rect, buttons: [
            ("这是误报", { [weak self] in
                guard let self, self.visible?.id == item.id, item.snap.current(observedCommit: self.commitWitness) else { return }
                self.feedback(.falseAlarm, item.id, item.edit, item.snap); self.invalidate()
            }),
            ("保留「\(phrase)」", { [weak self] in self?.save(item.snap, phrase, nil) }),
            ("此应用自动改「\(phrase)」", { [weak self] in self?.save(item.snap, phrase, item.edit) }),
            ("本地再检查", { [weak self] in
                guard let self, item.snap.current(observedCommit: self.commitWitness) else { return }
                self.invalidate()
                SelectionAIPanel.shared.openLocalProofreading(item.snap.sentence.text, scope: item.snap.host.scope, deep: true)
            })])
    }
    private func save(_ snap: ProofreadSnapshot, _ phrase: String, _ edit: ProofreadEdit?) {
        defer { invalidate() }
        guard snap.current(observedCommit: commitWitness) else { return }
        do { try store?.saveTerm(scope: snap.host.scope, phrase: phrase, edit: edit) }
        catch { status = "保存词条失败" }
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
    private func apply(automatic: Bool) async {
        guard !applying, let item = visible else { return }
        applying = true
        defer { applying = false }
        let token = revision
        let outcome = await item.snap.apply(item.edit, observedCommit: commitWitness) { self.current(token, item.snap.host) }
        invalidate()
        switch outcome {
        case .stale: status = "原文或光标已变动，建议已取消"
        case .uncertain: status = "写回未确认，请在原应用检查"
        case .verified(let after):
            status = "写回已核验"
            if !automatic { feedback(.accepted, item.id, item.edit, item.snap) }
            undo = (item.id, item.edit, item.snap, after, automatic)
            let reverse = ProofreadEdit(old: item.edit.new, new: item.edit.old,
                range: NSRange(location: item.edit.range.location, length: item.edit.new.utf16.count), confidence: 1, source: item.edit.source)
            if let rect = after.bounds(reverse) {
                panel("已改为「\(item.edit.new)」", at: rect, buttons: [("撤销本次", { [weak self] in Task { await self?.reverse(reverse) } })])
                guardOverlay(after, reverse)
            }
        }
    }
    private func reverse(_ edit: ProofreadEdit) async {
        guard !applying, let undo else { return }
        let token = revision
        applying = true
        defer { applying = false; invalidate() }
        switch await undo.after.apply(edit, observedCommit: commitWitness, valid: { self.current(token, undo.after.host) }) {
        case .verified:
            if !undo.automatic { feedback(.undone, undo.id, undo.edit, undo.before) }
            status = "已核验撤销"
        case .stale: status = "原文已改变，撤销已取消"
        case .uncertain: status = "撤销结果未确认"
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
