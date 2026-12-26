import AppKit
import Carbon

/// A browser field session hosts the native Writing Tools panel and can return one
/// verified result through its binding to an authorized browser field.
@MainActor
final class ChromeFieldDesktopSession {
    struct Harness {
        let canOpen: () -> Bool
        let ownsFocus: () -> Bool
        let restore: () async -> Bool
        let completion: SelectionAIRequest.Completion?
        let inspectPanel: (SelectionAIPanel, String) -> Void
        var applicationEvents: NotificationCenter?
        var waitForExpiry: ((Duration) async throws -> Void)?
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

    init(_ open: ChromeFieldDesktopMessage,
                 chrome: NSRunningApplication?, harness: Harness?, safari: Bool,
                 ownsLease: @escaping () -> Bool, transmit: @escaping (ChromeFieldDesktopMessage) -> Bool,
                 didFinish: @escaping () -> Void) {
        self.open = open
        self.transmit = transmit
        self.didFinish = didFinish
        self.safari = safari
        self.chrome = chrome
        self.harness = harness
        self.ownsLease = ownsLease
        let request = harness?.completion.map { SelectionAIRequest(complete: $0) } ?? SelectionAIRequest()
        panel = SelectionAIPanel(request: request)
        panel.canOpenLocalDraftModelSettings = safari
        #if NC_CHROME_FIELD_DEVELOPMENT
        if !safari, harness == nil { panel.forwardBrowserLocalDraft = BrowserLocalDraftWindow.open }
        #endif
        harness?.inspectPanel(panel, open.id)
    }

    static func run(_ open: ChromeFieldDesktopMessage, channel: ChromeFieldChannel,
                    harness: Harness?, ownsLease: @escaping () -> Bool) -> Int32 {
        guard open.id.count == 36, UUID(uuidString: open.id) != nil, let selected = open.selected,
              let text = open.text, let workflow = open.workflow, workflow == .writing,
              workflow.accepts(text, selected: selected) else { return 2 }
        let chrome = NSRunningApplication(processIdentifier: getppid())
        if harness == nil {
            guard let chrome, BrowserFieldHost.isSupportedChrome(chrome.bundleIdentifier ?? ""),
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == chrome.processIdentifier,
                  !IsSecureEventInputEnabled() else { return 2 }
        }
        let app = NSApplication.shared
        app.setActivationPolicy(harness == nil ? .accessory : .prohibited)
        let session = Self(open, chrome: chrome, harness: harness, safari: false,
                           ownsLease: ownsLease, transmit: { message in
            do { try channel.send(message); return true } catch { return false }
        }, didFinish: Self.stopAccessory)
        DispatchQueue.main.async { session.start(channel: channel) }
        withExtendedLifetime(session) { app.run() }
        return 0
    }

    static func safariSession(_ open: ChromeFieldDesktopMessage,
                              browser: NSRunningApplication?, harness: Harness?,
                              ownsLease: @escaping () -> Bool,
                              transmit: @escaping (ChromeFieldDesktopMessage) -> Bool,
                              didFinish: @escaping () -> Void) -> ChromeFieldDesktopSession {
        Self(open, chrome: browser, harness: harness, safari: true,
             ownsLease: ownsLease, transmit: transmit, didFinish: didFinish)
    }

    func begin() {
        guard send("desktop-offer") else { return }
        let wait = harness?.waitForExpiry ?? { duration in try await Task.sleep(for: duration) }
        timer = Task { [weak self] in
            do { try await wait(.seconds(90)) } catch { return }
            if !Task.isCancelled { self?.finish() }
        }
    }

    private func start(channel: ChromeFieldChannel) {
        begin()
        readChannel { try channel.receive() }
    }

    func readChannel(_ receive: @escaping @Sendable () throws -> Data?) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            while let packet = try? receive(),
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
                  let text = open.text, let selected = open.selected, open.workflow == .writing,
                  sourcePermitted else { finish(); return }
            phase = .reviewing
            if let events = applicationEvents {
                observer = events.addObserver(
                    forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
                ) { [weak self] notification in
                    let pid = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
                    MainActor.assumeIsolated { self?.applicationChanged(pid) }
                }
            }
            panel.openChromeField(text, selected: selected, safari: safari,
                canUseSource: { [weak self] in
                    guard let self, self.phase != .finished else { return false }
                    return self.sourcePermitted && self.ownsLease()
                },
                submit: { [weak self] mode, text, isCurrent in
                    self?.prepare(mode, text: text, isCurrent: isCurrent) == true
                }, sourceLost: { [weak self] in self?.finish() },
                cancel: { [weak self] in self?.finish(keepEditedReview: false) })
        case (.preparing, "desktop-prepared"):
            guard panelOwnsFocus, committedInput, sourcePermitted, submitIsCurrent?() == true else { finish(); return }
            phase = .returning
            _ = send("desktop-return")
        case (.returning, "desktop-returning"):
            guard panelOwnsFocus, committedInput, sourcePermitted, submitIsCurrent?() == true else { finish(); return }
            phase = .restoring
            Task { await restoreAndCommit() }
        case (.committed, "desktop-observed"):
            break
        case (.committed, "desktop-receipt"):
            finish(keepEditedReview: message.status != "verified")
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

    private var applicationEvents: NotificationCenter? {
        harness == nil ? NSWorkspace.shared.notificationCenter : harness?.applicationEvents
    }

    private var sourcePermitted: Bool {
        guard !IsSecureEventInputEnabled(), !SelectionScope.isPaused(), SelectionScope.isEnabled() else { return false }
        let identity = chrome?.bundleIdentifier ?? (safari ? "com.apple.Safari" : "com.google.Chrome")
        return SelectionScope.passesAppList(identity)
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

    func finish(notify: Bool = true, keepEditedReview: Bool = true) {
        guard phase != .finished else { return }
        phase = .finished
        if let observer { applicationEvents?.removeObserver(observer) }
        submitIsCurrent = nil
        timer?.cancel()
        let holdingReview = keepEditedReview && sourcePermitted &&
            panel.keepEditedBrowserReview(onClose: safari ? nil : didFinish)
        if !holdingReview { panel.hide() }
        if notify { _ = send("desktop-closed") }
        if safari || !holdingReview { didFinish() }
    }

    #if NC_APP_TEST
    func applicationChangedForTests() { applicationChanged(nil) }
    #endif

    private static func stopAccessory() {
        // Chrome owns the helper's lifetime. Safari uses the containing app.
        NSApp.stop(nil)
        if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                                          timestamp: 0, windowNumber: 0, context: nil, subtype: 0,
                                          data1: 0, data2: 0) { NSApp.postEvent(event, atStart: true) }
    }
}
