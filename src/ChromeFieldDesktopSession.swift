import AppKit
import Carbon

/// A browser field session hosts the native writing panel and can return one
/// result through its binding to an authorized browser field.
@MainActor
final class ChromeFieldDesktopSession {
    struct Harness {
        let canOpen: () -> Bool
        let ownsFocus: () -> Bool
        let restore: () async -> Bool
        let completion: SelectionAIRequest.Completion?
        let inspectPanel: (SelectionAIPanel, String) -> Void
    }

    private enum Phase { case offer, reviewing, preparing, returning, restoring, committed, finished }

    private let transmit: (ChromeFieldDesktopMessage) -> Bool
    private let didFinish: () -> Void
    private let safari: Bool
    private let open: ChromeFieldDesktopMessage
    private let chrome: NSRunningApplication?
    private let harness: Harness?
    private let ownsLease: () -> Bool
    private let panel: SelectionAIPanel
    private var phase = Phase.offer
    private var timer: Task<Void, Never>?
    private var observer: NSObjectProtocol?
    private var submitIsCurrent: (() -> Bool)?

    private init(_ open: ChromeFieldDesktopMessage, engine: LocalProofreader,
                 chrome: NSRunningApplication?, harness: Harness?, safari: Bool,
                 completion: SelectionAIRequest.Completion?,
                 ownsLease: @escaping () -> Bool, transmit: @escaping (ChromeFieldDesktopMessage) -> Bool,
                 didFinish: @escaping () -> Void) {
        self.open = open
        self.transmit = transmit
        self.didFinish = didFinish
        self.safari = safari
        self.chrome = chrome
        self.harness = harness
        self.ownsLease = ownsLease
        let request: SelectionAIRequest
        if open.workflow == .writing {
            request = SelectionAIRequest()
        } else {
            let completion: SelectionAIRequest.Completion = harness?.completion ?? completion ?? { _, text in
                try await ChromeFieldNativeHost.desktopResult(text, engine: engine)
            }
            request = SelectionAIRequest(complete: completion)
        }
        panel = SelectionAIPanel(request: request)
        harness?.inspectPanel(panel, open.id)
    }

    static func run(_ open: ChromeFieldDesktopMessage, channel: ChromeFieldChannel,
                    engine: LocalProofreader, harness: Harness?, completion: SelectionAIRequest.Completion? = nil,
                    ownsLease: @escaping () -> Bool) -> Int32 {
        guard open.id.count == 36, UUID(uuidString: open.id) != nil, let selected = open.selected,
              let text = open.text, let workflow = open.workflow, workflow.accepts(text, selected: selected) else { return 2 }
        let chrome = NSRunningApplication(processIdentifier: getppid())
        if harness == nil {
            guard let chrome, ProofreadFieldPolicy.usesChromeFieldAdapter(bundleID: chrome.bundleIdentifier ?? "", webArea: true),
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == chrome.processIdentifier,
                  !IsSecureEventInputEnabled() else { return 2 }
        }
        let app = NSApplication.shared
        app.setActivationPolicy(harness == nil ? .accessory : .prohibited)
        let session = Self(open, engine: engine, chrome: chrome, harness: harness, safari: false,
                           completion: completion, ownsLease: ownsLease, transmit: { message in
            do { try channel.send(message); return true } catch { return false }
        }, didFinish: Self.stopAccessory)
        DispatchQueue.main.async { session.start(channel: channel) }
        app.run()
        return 0
    }

    static func safariSession(_ open: ChromeFieldDesktopMessage, engine: LocalProofreader,
                              browser: NSRunningApplication?, harness: Harness?,
                              ownsLease: @escaping () -> Bool,
                              transmit: @escaping (ChromeFieldDesktopMessage) -> Bool,
                              didFinish: @escaping () -> Void) -> ChromeFieldDesktopSession {
        Self(open, engine: engine, chrome: browser, harness: harness, safari: true,
             completion: nil, ownsLease: ownsLease, transmit: transmit, didFinish: didFinish)
    }

    func begin() {
        guard send("desktop-offer") else { return }
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(90))
            if !Task.isCancelled { self?.finish() }
        }
    }

    private func start(channel: ChromeFieldChannel) {
        begin()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            while let packet = try? channel.receive(),
                  let message = try? JSONDecoder().decode(ChromeFieldDesktopMessage.self, from: packet) {
                DispatchQueue.main.async { [weak self] in self?.receive(message) }
            }
            DispatchQueue.main.async { [weak self] in self?.finish() }
        }
    }

    private var frontPID: pid_t? { NSWorkspace.shared.frontmostApplication?.processIdentifier }
    private var ownPID: pid_t { ProcessInfo.processInfo.processIdentifier }
    private var sourceIsFront: Bool { chrome.map { !$0.isTerminated && frontPID == $0.processIdentifier } == true }
    private var panelOwnsFocus: Bool { harness?.ownsFocus() ?? (panel.panelIsKey && frontPID == ownPID) }

    func receive(_ message: ChromeFieldDesktopMessage) {
        guard phase != .finished else { return }
        guard open.id == message.id, phase == .committed || ownsLease() else { finish(); return }
        switch (phase, message.type) {
        case (_, "desktop-cancel"):
            finish()
        case (.offer, "desktop-handoff"):
            guard (harness?.canOpen() ?? sourceIsFront), !IsSecureEventInputEnabled(),
                  let text = open.text, let selected = open.selected, let workflow = open.workflow,
                  sourcePermitted else { finish(); return }
            phase = .reviewing
            if harness == nil {
                observer = NSWorkspace.shared.notificationCenter.addObserver(
                    forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
                ) { [weak self] notification in
                    let pid = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
                    MainActor.assumeIsolated { self?.applicationChanged(pid) }
                }
            }
            panel.openChromeField(text, selected: selected, localProofreading: workflow == .proofreading, safari: safari,
                canUseSource: { [weak self] in self?.sourcePermitted == true && self?.ownsLease() == true },
                submit: { [weak self] mode, text, isCurrent in
                    self?.prepare(mode, text: text, isCurrent: isCurrent) == true
                }, cancel: { [weak self] in self?.finish() })
            ProofreadTrace.record("chrome-field-desktop", "panel-opened")
        case (.preparing, "desktop-prepared"):
            guard panelOwnsFocus, committedInput, sourcePermitted, submitIsCurrent?() == true else { finish(); return }
            phase = .returning
            _ = send("desktop-return")
        case (.returning, "desktop-returning"):
            guard panelOwnsFocus, committedInput, sourcePermitted, submitIsCurrent?() == true else { finish(); return }
            phase = .restoring
            Task { await restoreAndCommit() }
        case (.committed, "desktop-observed"):
            ProofreadTrace.record("chrome-field-desktop", "browser-edit-observed")
        case (.committed, "desktop-receipt"):
            if message.status == "changed" { ProofreadTrace.record("chrome-field-desktop", "browser-page-change") }
            let status = switch message.status {
            case "verified": "browser-verified"
            case "interrupted": "browser-interrupted"
            default: "browser-refused"
            }
            ProofreadTrace.record("chrome-field-desktop", status)
            finish()
        default:
            finish()
        }
    }

    private func applicationChanged(_ pid: pid_t?) {
        guard phase != .finished else { return }
        if pid == ownPID && phase != .committed { return }
        if (phase == .restoring || phase == .committed), let chrome, pid == chrome.processIdentifier { return }
        finish()
    }

    private var sourcePermitted: Bool {
        guard !IsSecureEventInputEnabled(), !SelectionScope.isPaused() else { return false }
        let identity = chrome?.bundleIdentifier ?? (safari ? "com.apple.Safari" : "com.google.Chrome")
        guard SelectionScope.passesAppList(identity) else { return false }
        return open.workflow != .writing || SelectionScope.isEnabled()
    }

    var canRenewWhileInApp: Bool {
        sourcePermitted && [.reviewing, .preparing, .returning, .restoring].contains(phase) && panelOwnsFocus
    }

    private var committedInput: Bool {
        let application = AXUIElementCreateApplication(ownPID)
        return !IsSecureEventInputEnabled() && !panel.hasMarkedText &&
            AXText.permitsWriting(input: .current, hasNoMarkedText: true,
                                 candidateWindowIsAbsent: AXText.chineseCandidateWindowIsAbsent(in: application))
    }

    private var committedBrowserInput: Bool {
        guard !IsSecureEventInputEnabled(), !panel.hasMarkedText else { return false }
        if harness != nil { return true }
        guard let chrome else { return false }
        let application = AXUIElementCreateApplication(chrome.processIdentifier)
        return AXText.permitsWriting(input: .current, hasNoMarkedText: true,
                                     candidateWindowIsAbsent: AXText.chineseCandidateWindowIsAbsent(in: application))
    }

    private func prepare(_ mode: ResultWriteAction, text: String, isCurrent: @escaping () -> Bool) -> Bool {
        guard phase == .reviewing, ownsLease(), sourcePermitted, panelOwnsFocus, committedInput, isCurrent(),
              mode == .insert || open.selected == true,
              (1...4096).contains(text.utf16.count), !text.utf16.contains(0), !text.utf16.contains(13) else { return false }
        phase = .preparing
        submitIsCurrent = isCurrent
        ProofreadTrace.record("chrome-field-desktop", "result-submitted mode=\(mode.rawValue)")
        return send("desktop-prepare", text: text, mode: mode.rawValue)
    }

    private func restoreAndCommit() async {
        let restored: Bool
        if let harness {
            restored = await harness.restore()
        } else if let chrome, panelOwnsFocus, chrome.activate() {
            for _ in 0..<40 where phase == .restoring && !sourceIsFront {
                try? await Task.sleep(for: .milliseconds(25))
            }
            restored = sourceIsFront
        } else {
            restored = false
        }
        guard phase == .restoring, restored, ownsLease(), sourcePermitted,
              committedBrowserInput, submitIsCurrent?() == true else { finish(); return }
        phase = .committed
        _ = send("desktop-commit")
    }

    @discardableResult
    private func send(_ type: String, text: String? = nil, mode: String? = nil) -> Bool {
        let message = ChromeFieldDesktopMessage(type: type, id: open.id, text: text, mode: mode)
        if transmit(message) { return true }
        finish(notify: false)
        return false
    }

    func finish(notify: Bool = true) {
        guard phase != .finished else { return }
        phase = .finished
        if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        timer?.cancel()
        panel.hide()
        if notify { _ = send("desktop-closed") }
        didFinish()
    }

    private static func stopAccessory() {
        // Chrome owns the helper's lifetime. Safari uses the containing app.
        NSApp.stop(nil)
        if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                                          timestamp: 0, windowNumber: 0, context: nil, subtype: 0,
                                          data1: 0, data2: 0) { NSApp.postEvent(event, atStart: true) }
    }
}
