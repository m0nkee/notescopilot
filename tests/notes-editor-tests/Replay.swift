import AppKit
import Carbon

@MainActor
enum NotesFixture {
    static var front = true
    static var identityReads = 0
    static var listSelection: (id: String?, errorNumber: Int?) = (nil, nil)
    static var bodyReads = 0
    static var windowOverride: AXUIElement?
    static var timeOut = false
    static var beforeBody: (() -> Void)?
    static var finishInference: (() -> Void)?
    #if NOTES_REVISED
    static var rendered: ProofreadCheckReport?
    #endif

    static func AXUIElementSetMessagingTimeout(_ object: AXUIElement, _ timeout: Float) -> AXError { .success }

    static func AXUIElementCopyAttributeValue(_ object: AXUIElement, _ key: CFString,
                                              _ result: UnsafeMutablePointer<CFTypeRef?>?) -> AXError {
        if key as String == kAXFocusedWindowAttribute {
            if timeOut { return .cannotComplete }
            if let windowOverride { result?.pointee = windowOverride; return .success }
        }
        if key as String == "AXEditable", let editor = Fixture.editors.first(where: { CFEqual($0.field, object) }) {
            result?.pointee = NSNumber(value: editor.view.isEditable)
            return .success
        }
        return Fixture.AXUIElementCopyAttributeValue(object, key, result)
    }

    static func AXUIElementIsAttributeSettable(_ object: AXUIElement, _ key: CFString,
                                              _ result: UnsafeMutablePointer<DarwinBoolean>) -> AXError {
        guard let editor = Fixture.editors.first(where: { CFEqual($0.field, object) }) else { return .invalidUIElement }
        result.pointee = DarwinBoolean(editor.view.isEditable)
        return .success
    }

    static func AXUIElementCopyParameterizedAttributeValue(_ object: AXUIElement, _ key: CFString, _ argument: CFTypeRef,
                                                           _ result: UnsafeMutablePointer<CFTypeRef?>?) -> AXError {
        bodyReads += 1
        beforeBody?()
        return Fixture.AXUIElementCopyParameterizedAttributeValue(object, key, argument, result)
    }
}

@main @MainActor
enum Replay {
    private static var failures = 0

    static func expect(_ result: Bool, _ name: String) {
        print("\(result ? "PASS" : "FAIL") \(name)")
        if !result { failures += 1 }
    }

    static func main() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let baseline = "审批留成需要重新确认"
        let main = Editor("main", field: 45300, window: AXUIElementCreateApplication(45301), web: false, text: baseline)
        let separate = Editor("separate", field: 45302, window: AXUIElementCreateApplication(45303), web: false, text: baseline)
        Fixture.editors = [main, separate]
        Fixture.current = separate
        Fixture.scope = "com.apple.Notes"
        Fixture.inputSource = .layout
        let app = NSRunningApplication.current

        let empty = ProofreadHost.focused(app)
        NotesFixture.listSelection = ("x-coredata://synthetic/MainNote", nil)
        let unrelated = ProofreadHost.focused(app)
        NotesFixture.listSelection = (nil, -1712)
        let timeout = ProofreadHost.focused(app)
        #if NOTES_PUBLIC
        expect(empty == nil && timeout == nil, "v2.16.3 refuses missing or timed-out list selection")
        expect(unrelated?.document == "x-coredata://synthetic/MainNote" && unrelated.map { CFEqual($0.field, separate.field) } == true,
               "v2.16.3 labels the separate editor as the main list selection")
        expect(NotesFixture.identityReads == 3, "v2.16.3 consults automation three times")
        #elseif NOTES_CANDIDATE
        expect(empty != nil && timeout != nil, "d135f06 already binds after empty or timed-out selection returns")
        expect(unrelated?.document == "x-coredata://synthetic/MainNote" && unrelated.map { CFEqual($0.field, separate.field) } == true,
               "d135f06 uses an unrelated main-list ID in the separate editor binding")
        expect(NotesFixture.identityReads == 3, "d135f06 still consults automation three times")
        #else
        expect(empty?.document == nil && empty?.same(as: unrelated) == true && empty?.same(as: timeout) == true &&
               NotesFixture.identityReads == 0, "missing, unrelated and timed-out list selection have no effect")

        NotesFixture.windowOverride = main.window
        expect(ProofreadHost.focused(app) == nil, "mismatched window and focused body fail closed")
        NotesFixture.windowOverride = nil
        NotesFixture.front = false
        expect(ProofreadHost.focused(app) == nil && NotesFixture.bodyReads == 0, "background denies sampling")
        NotesFixture.front = true
        separate.protected = true
        var pause: ProofreadInputPause?
        expect(ProofreadHost.focused(app, onPause: { pause = $0 }) == nil && pause == .privateField &&
               separate.privateReads == 0 && NotesFixture.bodyReads == 0, "protected body and locked editor stand-in deny sampling")
        separate.protected = false
        separate.view.isEditable = false
        expect(ProofreadHost.focused(app, onPause: { pause = $0 }) == nil && pause == .notesReadOnly &&
               NotesFixture.bodyReads == 0, "read-only native AppKit editor denies sampling")
        separate.view.isEditable = true
        NotesFixture.timeOut = true
        expect(ProofreadHost.focused(app, onPause: { pause = $0 }) == nil && pause == .editorTimedOut &&
               NotesFixture.bodyReads == 0, "AX timeout produces accurate pause without sampling")
        NotesFixture.timeOut = false
        guard let host = ProofreadHost.focused(app) else { throw Abort.missingEditor }
        separate.markedRange = NSRange(location: 0, length: 1)
        expect(host.textSample(onPause: { pause = $0 }) == nil && pause == .compositionActive &&
               NotesFixture.bodyReads == 0, "marked-text composition stops before the bounded body read")
        separate.markedRange = NSRange(location: 0, length: 0)
        NotesFixture.beforeBody = { Fixture.current = main }
        expect(host.textSample() == nil, "bounded read returned after focus change is discarded")
        NotesFixture.beforeBody = nil
        Fixture.current = separate
        NotesFixture.beforeBody = { NotesFixture.timeOut = true }
        expect(host.textSample(onPause: { pause = $0 }) == nil && pause == .editorTimedOut,
               "late AX reply is discarded when the focused pair cannot be verified again")
        NotesFixture.beforeBody = nil
        NotesFixture.timeOut = false

        let path = ProcessInfo.processInfo.environment["NC_PROOFREAD_PACK"]!
        let pack = URL(fileURLWithPath: path)
        let digest = try ProofreadDigest.sha256(pack.appendingPathComponent("manifest.json"))
        let engine = LocalProofreader(pack: pack, digest: digest)
        try await engine.warm()
        let defaults = UserDefaults(suiteName: "notes-editor-fixture")!
        defaults.set(true, forKey: ProofreadPreferences.enabled)
        defaults.set(true, forKey: ProofreadPreferences.edgeStatus)
        defaults.set(true, forKey: ProofreadPreferences.review)
        let controller = LiveProofreadController(defaults: defaults, engine: engine)
        controller.enableNotesFixture()
        defer { controller.endInPlaceOracle() }
        controller.pollNotesFixture()
        expect(controller.checkReport(for: app).phase == .waiting && controller.analyses == 0,
               "binding establishes a baseline without checking existing text")

        func enter(_ text: String) {
            let key = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)!
            controller.noteNativeKey(key)
            let view = Fixture.current.view
            view.insertText(text, replacementRange: view.selectedRange())
            controller.handleOracleAX(Fixture.current.field, kAXValueChangedNotification)
            controller.handleOracleAX(Fixture.current.field, kAXSelectedTextChangedNotification)
            controller.pollNotesFixture()
        }
        func waitFor(_ phase: ProofreadCheckPhase) async -> Bool {
            for _ in 0..<180 {
                if controller.checkReport(for: app).phase == phase { return true }
                try? await Task.sleep(nanoseconds: 20_000_000)
                controller.pollNotesFixture()
            }
            return false
        }

        enter("。")
        let checked = await waitFor(.checked)
        expect(checked && controller.notesFixtureSuggestions.first?.new == "流程" &&
               NotesFixture.rendered?.record?.suggestions == 1 && Fixture.markOrders > 0,
               "native edit, real MacBERT candidate, checked receipt and underline render request")
        Fixture.pointer = CGPoint(x: 36, y: 22)
        controller.hoverNotesFixture()
        expect(Fixture.cardVisible && Fixture.labels.contains("流程") &&
               Set(Fixture.clicks.keys) == Set([L10n.text("Copy replacement"), L10n.text("Ignore once")]),
               "hover renders a copy/dismiss card with no writeback or feedback")
        expect(main.view.string == baseline && Fixture.writes.isEmpty && NotesFixture.identityReads == 0,
               "separate-window check never touches main content or scripting selection")

        controller.handleOracleAX(separate.field, kAXSelectedTextChangedNotification)
        expect(controller.notesFixtureSuggestions.isEmpty && !Fixture.cardVisible &&
               controller.checkReport(for: app).phase == .unverified, "reselection of identical text destroys the previous result")
        _ = await waitFor(.unverified)
        controller.pollNotesFixture()
        let retry = controller.retryCurrentSentence(for: app)
        let retried = await waitFor(.checked)
        expect(retry && retried && !controller.notesFixtureSuggestions.isEmpty, "explicit refresh verifies the current Notes editor")

        Fixture.current = main
        controller.handleOracleAX(main.window, kAXFocusedWindowChangedNotification)
        controller.pollNotesFixture()
        expect(controller.notesFixtureSuggestions.isEmpty, "same-title main-window transition clears separate results")
        let mainReady = await waitFor(.waiting)
        expect(mainReady, "main window gets its own editor session")
        main.view.insertText("。", replacementRange: main.selection)
        controller.handleOracleAX(main.field, kAXValueChangedNotification)
        let afterExternal = await waitFor(.unverified)
        expect(afterExternal && controller.notesFixtureSuggestions.isEmpty,
               "a value change without local editing input clears the result")
        main.view.string = baseline
        main.view.setSelectedRange(main.end)
        controller.handleOracleAX(main.field, kAXValueChangedNotification)
        try? await Task.sleep(nanoseconds: 170_000_000)
        controller.pollNotesFixture()
        NotesFixture.finishInference = {
            NotesFixture.finishInference = nil
            Fixture.current = separate
            controller.handleOracleAX(main.window, kAXFocusedWindowChangedNotification)
        }
        enter("。")
        for _ in 0..<160 where NotesFixture.finishInference != nil {
            try? await Task.sleep(nanoseconds: 20_000_000)
            controller.pollNotesFixture()
        }
        expect(NotesFixture.finishInference == nil && controller.notesFixtureSuggestions.isEmpty,
               "actual local model result received after a window switch cannot publish")
        await Task.yield()
        controller.handleOracleAX(separate.window, kAXUIElementDestroyedNotification)
        let reopened = Editor("reopened", field: 45304, window: AXUIElementCreateApplication(45305), web: false, text: baseline)
        Fixture.editors.append(reopened)
        Fixture.current = reopened
        let ready = await waitFor(.waiting)
        expect(ready && controller.notesFixtureSuggestions.isEmpty, "closed and reopened identical body has a new waiting session")
        let protected = "财务已确认留成比例。"
        let options = ProofreadNotesInput.suggestions(try await engine.candidates(protected, usage: .live), in: protected)
        expect(options.isEmpty, "real model and protection filter preserve protected financial usage")
        expect(!FileManager.default.fileExists(atPath: "home/Library/Application Support/NotesCopilot/Proofreading/feedback.sqlite"),
               "no persistent feedback store in isolated home")
        #endif
        expect(!NSApplication.shared.isActive && NSApplication.shared.windows.allSatisfy { !$0.isVisible },
               "fixture never activates or displays a window")
        exit(failures == 0 ? 0 : 1)
    }

    enum Abort: Error { case missingEditor }
}
