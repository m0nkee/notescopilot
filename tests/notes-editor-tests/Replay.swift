import AppKit
import Carbon

@MainActor
enum NotesFixture {
    static var front = true
    static var identityReads = 0
    static var listSelection: (id: String?, errorNumber: Int?) = (nil, nil)
    static var bodyReads = 0
    static var windowOverride: AXUIElement?
    static var focusedElementError: AXError?
    static var focusedElementReads = 0
    static var beforeFocusedElementRead: (() -> Void)?
    static var timeOut = false
    static var beforeBody: (() -> Void)?
    static var finishInference: (() -> Void)?
    static var beforeLayoutRead: (() -> Void)?
    static var missingDocument = false
    static var metadataLatency: TimeInterval = 0
    static var candidateLatency: TimeInterval = 0
    static var localModelGate: (() async -> Void)?
    static var hostHierarchy: ((AXUIElement, String) -> CFTypeRef??)?

    static func candidateAbsent(in app: AXUIElement, canRead: () -> Bool) -> Bool? {
        if candidateLatency > 0 { Thread.sleep(forTimeInterval: candidateLatency) }
        return Fixture.candidateAbsent(in: app, canRead: canRead)
    }
    static let menu = AXUIElementCreateApplication(45500)
    static let heading = AXUIElementCreateApplication(45501)
    static let bar = AXUIElementCreateApplication(45502)
    static let copyItem = AXUIElementCreateApplication(45503)
    static let pasteItem = AXUIElementCreateApplication(45504)
    static var contextMenu = false
    static var pressed: AXUIElement?
    #if NOTES_REVISED
    static var rendered: ProofreadCheckReport?
    #endif

    static func AXUIElementSetMessagingTimeout(_ object: AXUIElement, _ timeout: Float) -> AXError { .success }

    static func AXUIElementCopyElementAtPosition(_ object: AXUIElement, _ x: Float, _ y: Float,
                                                  _ result: UnsafeMutablePointer<AXUIElement?>?) -> AXError {
        result?.pointee = pressed
        return pressed == nil ? .noValue : .success
    }

    static func AXUIElementCopyAttributeValue(_ object: AXUIElement, _ key: CFString,
                                              _ result: UnsafeMutablePointer<CFTypeRef?>?) -> AXError {
        if metadataLatency > 0 { Thread.sleep(forTimeInterval: metadataLatency) }
        return attribute(object, key, result)
    }

    static func AXUIElementCopyMultipleAttributeValues(_ object: AXUIElement, _ keys: CFArray,
        _ options: AXCopyMultipleAttributeOptions, _ result: UnsafeMutablePointer<CFArray?>?) -> AXError {
        if metadataLatency > 0 { Thread.sleep(forTimeInterval: metadataLatency) }
        guard let names = keys as? [String] else { return .illegalArgument }
        result?.pointee = names.map { name -> CFTypeRef in
            var value: CFTypeRef?
            var error = attribute(object, name as CFString, &value)
            if error == .success, let value { return value }
            return AXValueCreate(.axError, &error) ?? kCFNull
        } as CFArray
        return .success
    }

    private static func attribute(_ object: AXUIElement, _ key: CFString,
                                  _ result: UnsafeMutablePointer<CFTypeRef?>?) -> AXError {
        if key as String == kAXFocusedUIElementAttribute {
            focusedElementReads += 1
            beforeFocusedElementRead?()
            if let focusedElementError { return focusedElementError }
        }
        if key as String == kAXFocusedWindowAttribute {
            if timeOut { return .cannotComplete }
            if let windowOverride { result?.pointee = windowOverride; return .success }
        }
        if key as String == "AXEditable", let editor = Fixture.editors.first(where: { CFEqual($0.field, object) }) {
            result?.pointee = NSNumber(value: editor.view.isEditable)
            return .success
        }
        let name = key as String
        if name == kAXDocumentAttribute, let owner = Fixture.editors.first(where: { CFEqual($0.window, object) }) {
            result?.pointee = missingDocument ? nil : owner.document as CFString
            return missingDocument ? .noValue : .success
        }
        if let override = hostHierarchy?(object, name) {
            result?.pointee = override
            return override == nil ? .noValue : .success
        }
        let value: CFTypeRef?
        if CFEqual(object, menu) {
            switch name {
            case kAXParentAttribute: value = contextMenu ? nil : heading
            case kAXChildrenAttribute: value = [copyItem, pasteItem] as CFArray
            case kAXRoleAttribute: value = kAXMenuRole as CFString
            default: value = nil
            }
        } else if CFEqual(object, heading) {
            value = name == kAXParentAttribute ? bar : name == kAXRoleAttribute ? kAXMenuBarItemRole as CFString : nil
        } else if CFEqual(object, pasteItem) || CFEqual(object, copyItem) {
            switch name {
            case kAXParentAttribute: value = menu
            case kAXRoleAttribute: value = kAXMenuItemRole as CFString
            case kAXEnabledAttribute: value = kCFBooleanTrue
            case kAXMenuItemCmdCharAttribute: value = (CFEqual(object, pasteItem) ? "v" : "c") as CFString
            case kAXMenuItemCmdModifiersAttribute: value = NSNumber(value: 0)
            default: value = nil
            }
        } else if name == kAXMenuBarAttribute {
            value = bar
        } else {
            return Fixture.AXUIElementCopyAttributeValue(object, key, result)
        }
        result?.pointee = value
        return value == nil ? .noValue : .success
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
        setvbuf(stdout, nil, _IOLBF, 0)
        NSApplication.shared.setActivationPolicy(.prohibited)
        let baseline = "审批留成需要重新确认"
        let main = Editor("main", field: 45300, window: AXUIElementCreateApplication(45301), web: false, text: baseline)
        let separate = Editor("separate", field: 45302, window: AXUIElementCreateApplication(45303), web: false, text: baseline)
        main.document = "file:///synthetic/Main.note"
        separate.document = "file:///synthetic/Separate.note"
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
        let readsAtStart = NotesFixture.bodyReads
        controller.pollNotesFixture()
        expect(controller.checkReport(for: app).phase == .waiting && controller.analyses == 0 &&
               NotesFixture.bodyReads == readsAtStart,
               "binding establishes an extent without checking existing text")

        func enter(_ text: String) {
            let key = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)!
            key.flags = []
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
        let reselectionCleared = await waitFor(.unverified)
        expect(reselectionCleared && controller.notesFixtureSuggestions.isEmpty && !Fixture.cardVisible,
               "reselection of identical text destroys the previous result")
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
        let afterExternal = await waitFor(.notesEditUnverified)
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
        expect(NotesFixture.bodyReads > readsAtStart, "authorized earlier checks actually used the bounded transport")
        try await checkInputSources(controller, editor: reopened, app: app, baseline: baseline, waitFor: waitFor)
        let protected = "财务已确认留成比例。"
        let options = ProofreadNotesInput.suggestions(try await engine.candidates(protected, usage: .live), in: protected)
        expect(options.isEmpty, "real model and protection filter preserve protected financial usage")
        expect(!FileManager.default.fileExists(atPath: "home/Library/Application Support/NotesCopilot/Proofreading/feedback.sqlite"),
               "no persistent feedback store in isolated home")
        controller.endInPlaceOracle()
        ManualEntryFixture.runDeterministicDeadline(expect: expect)
        await ManualEntryFixture.run(engine: engine, defaults: defaults, expect: expect)
        await ManualEntryFixture.runRealisticLatency(engine: engine, defaults: defaults, expect: expect)
        await ManualEntryFixture.runColdModel(pack: pack, digest: digest, defaults: defaults, expect: expect)
        await ManualEntryFixture.runDocumentIdentityFallback(engine: engine, defaults: defaults, expect: expect)
        await ManualEntryFixture.runIMETimeout(engine: engine, defaults: defaults, expect: expect)
        await ManualEntryFixture.runMenuFocusGap(engine: engine, defaults: defaults, expect: expect)
        #endif
        expect(!NSApplication.shared.isActive && NSApplication.shared.windows.allSatisfy { !$0.isVisible },
               "fixture never activates or displays a window")
        exit(failures == 0 ? 0 : 1)
    }

    enum Abort: Error { case missingEditor }

    #if NOTES_REVISED
    private static func checkInputSources(_ controller: LiveProofreadController, editor: Editor, app: NSRunningApplication,
                                          baseline: String, waitFor: (ProofreadCheckPhase) async -> Bool) async throws {
        let actions = NativeActions(view: editor.view)
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.representedURL = URL(fileURLWithPath: "/synthetic/Offscreen.note")
        let nativeDocument = window.accessibilityDocument()
        window.close()
        print("APPKIT document-reference-present=\(nativeDocument != nil) window-visible-after-close=\(window.isVisible)")
        expect(!window.isVisible && !NSApp.isActive, "synthetic AppKit window was never shown and was closed")

        var next = 0
        func loadSameView(_ text: String, announce: Bool = false) {
            next += 1
            editor.document = "file:///synthetic/reused-\(next).note"
            editor.view.string = text
            editor.view.setSelectedRange(editor.end)
            if announce { controller.handleOracleAX(editor.field, kAXValueChangedNotification) }
            controller.pollNotesFixture()
        }
        func changed() { controller.handleOracleAX(editor.field, kAXValueChangedNotification) }
        func openMenu(press: Bool = true) {
            controller.handleOracleAX(NotesFixture.menu, kAXMenuOpenedNotification)
            guard press else { return }
            NotesFixture.pressed = NotesFixture.pasteItem
            let point = CGPoint(x: 300, y: 80)
            let event = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left)!
            controller.noteNotesMenuPress(event)
            NotesFixture.pressed = nil
        }
        func selectPaste() { controller.handleOracleAX(NotesFixture.pasteItem, kAXMenuItemSelectedNotification) }
        func closeMenu() { controller.handleOracleAX(NotesFixture.menu, kAXMenuClosedNotification) }

        let initial = controller.analyses
        let nativeBeforeMenu = actions.textChanges
        openMenu()
        controller.handleOracleAX(NotesFixture.pasteItem, kAXFocusedUIElementChangedNotification)
        selectPaste()
        expect(actions.pasteThroughMenu("。"), "AppKit menu sends Paste and reads the unique synthetic board")
        changed()
        changed()
        closeMenu()
        let afterMenu = await waitFor(.checked)
        expect(afterMenu && controller.analyses == initial + 1 && actions.textChanges > nativeBeforeMenu &&
               controller.notesFixtureSuggestions.first?.new == "流程", "menu paste without a key checks the intended sentence once")
        changed()
        try? await Task.sleep(nanoseconds: 170_000_000)
        controller.pollNotesFixture()
        expect(controller.analyses == initial + 1 && controller.checkReport(for: app).phase == .checked,
               "late duplicate value callback retains the checked receipt without checking twice")

        let sameBody = editor.view.string
        let beforeSameBodySwap = NotesFixture.bodyReads
        loadSameView(sameBody)
        let sameBodySwapped = await waitFor(.waiting)
        expect(sameBodySwapped && controller.notesFixtureSuggestions.isEmpty && !Fixture.cardVisible &&
               NotesFixture.bodyReads == beforeSameBodySwap,
               "an identical body in a different document clears checked status and the previous marks without a read")

        loadSameView(baseline)
        _ = await waitFor(.waiting)
        let ordered = controller.analyses
        openMenu()
        _ = actions.pasteThroughMenu("。")
        changed()
        closeMenu()
        selectPaste()
        let reordered = await waitFor(.checked)
        expect(reordered && controller.analyses == ordered + 1, "menu callback after value and close still checks once")

        loadSameView(baseline)
        _ = await waitFor(.waiting)
        let beforeContext = NotesFixture.bodyReads
        let atContext = controller.analyses
        NotesFixture.contextMenu = true
        openMenu()
        selectPaste()
        _ = actions.pasteThroughMenu("。")
        changed()
        closeMenu()
        let contextUnknown = await waitFor(.notesEditUnverified)
        expect(contextUnknown && controller.analyses == atContext && NotesFixture.bodyReads == beforeContext,
               "context-menu selection with no canonical edit command authorizes no body read or check")
        NotesFixture.contextMenu = false

        loadSameView(baseline)
        _ = await waitFor(.waiting)
        let hoverReads = NotesFixture.bodyReads
        let hoverAnalyses = controller.analyses
        openMenu(press: false)
        selectPaste()
        editor.view.insertText("。", replacementRange: editor.selection)
        changed()
        closeMenu()
        let hoverUnverified = await waitFor(.notesEditUnverified)
        expect(hoverUnverified && NotesFixture.bodyReads == hoverReads && controller.analyses == hoverAnalyses,
               "a hovered Paste item and paste-shaped value update without a press do not authorize sampling")

        loadSameView(baseline)
        _ = await waitFor(.waiting)
        let beforeCompose = NotesFixture.bodyReads
        let atCompose = controller.analyses
        let markAnchor = editor.selection
        Fixture.inputSource = .chineseIME
        Fixture.candidate = false
        let inputBefore = actions.textChanges
        print("APPKIT marked-text-begin uptime=\(ProcessInfo.processInfo.systemUptime)")
        editor.view.setMarkedText(".", selectedRange: NSRange(location: 1, length: 0), replacementRange: markAnchor)
        let marked = editor.view.markedRange()
        expect(marked.location == markAnchor.location && marked.length == 1, "NSTextView exposes the actual marked range")
        editor.markedRange = marked
        changed()
        let composing = await waitFor(.composing)
        expect(composing && NotesFixture.bodyReads == beforeCompose && controller.analyses == atCompose,
               "real marked text stays outside the sample and local model")
        editor.view.insertText("。", replacementRange: marked)
        editor.view.unmarkText()
        editor.markedRange = NSRange(location: 0, length: 0)
        changed()
        changed()
        try? await Task.sleep(nanoseconds: 130_000_000)
        controller.pollNotesFixture()
        expect(controller.checkReport(for: app).phase == .composing && NotesFixture.bodyReads == beforeCompose,
               "a still-visible Chinese candidate window blocks a zero marked range")
        Fixture.candidate = true
        controller.handleOracleAX(editor.field, kAXSelectedTextChangedNotification)
        let committed = await waitFor(.checked)
        expect(committed && controller.analyses == atCompose + 1 && editor.view.string == baseline + "。" &&
               actions.textChanges > inputBefore,
               "actual AppKit IME-style commit checks once without a keyboard event")
        Fixture.inputSource = .layout

        for label in ["dictation-style unmarked input", "unmarked expansion-style input"] {
            loadSameView(baseline)
            _ = await waitFor(.waiting)
            let before = NotesFixture.bodyReads
            let analyses = controller.analyses
            let native = actions.textChanges
            editor.view.insertText("。", replacementRange: editor.selection)
            changed()
            let unverified = await waitFor(.notesEditUnverified)
            expect(unverified && actions.textChanges > native && controller.analyses == analyses &&
                   NotesFixture.bodyReads == before, "\(label) has a native change notification and no cross-process proof")
        }

        loadSameView(baseline)
        _ = await waitFor(.waiting)
        let beforeSwap = NotesFixture.bodyReads
        let atSwap = controller.analyses
        openMenu()
        selectPaste()
        loadSameView(baseline + "。", announce: true)
        closeMenu()
        let swapped = await waitFor(.waiting)
        expect(swapped && NotesFixture.bodyReads == beforeSwap && controller.analyses == atSwap &&
               controller.notesFixtureSuggestions.isEmpty, "same AX view loading a document with a matching paste-shaped delta reads no body")

        let beforeLate = NotesFixture.bodyReads
        let atLate = controller.analyses
        openMenu()
        selectPaste()
        _ = actions.pasteThroughMenu("下一句。")
        changed()
        closeMenu()
        NotesFixture.beforeBody = {
            NotesFixture.beforeBody = nil
            editor.document = "file:///synthetic/Changed-during-read.note"
        }
        let afterLate = await waitFor(.waiting)
        expect(afterLate && NotesFixture.bodyReads == beforeLate + 1 && controller.analyses == atLate &&
               controller.notesFixtureSuggestions.isEmpty, "a bounded reply overtaken by a document change cannot reach the model")
        NotesFixture.beforeBody = nil

        loadSameView(baseline)
        _ = await waitFor(.waiting)
        let beforeModelSwap = controller.analyses
        NotesFixture.finishInference = {
            NotesFixture.finishInference = nil
            editor.document = "file:///synthetic/Changed-during-inference.note"
        }
        openMenu()
        selectPaste()
        _ = actions.pasteThroughMenu("。")
        changed()
        closeMenu()
        for _ in 0..<160 where NotesFixture.finishInference != nil {
            try? await Task.sleep(nanoseconds: 20_000_000)
            controller.pollNotesFixture()
        }
        let lateModelIgnored = await waitFor(.waiting)
        expect(lateModelIgnored && NotesFixture.finishInference == nil && controller.analyses == beforeModelSwap + 1 &&
               controller.notesFixtureSuggestions.isEmpty && !Fixture.cardVisible,
               "with the list Automation timing out, real inference from the previous document cannot publish on the same AX editor")
        NotesFixture.finishInference = nil

        NotesFixture.missingDocument = true
        editor.view.string = baseline
        editor.view.setSelectedRange(editor.end)
        controller.pollNotesFixture()
        let noDocument = await waitFor(.notesDocumentUnverified)
        let beforeUnknown = NotesFixture.bodyReads
        let plainKey = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)!
        plainKey.flags = []
        controller.noteNativeKey(plainKey)
        editor.view.insertText("。", replacementRange: editor.selection)
        changed()
        try? await Task.sleep(nanoseconds: 180_000_000)
        controller.pollNotesFixture()
        expect(noDocument && NotesFixture.bodyReads == beforeUnknown && controller.analyses == beforeModelSwap + 1,
               "missing document proof rejects even a matching change after a key without sampling")
        let requested = controller.retryCurrentSentence(for: app)
        let didRefresh = await waitFor(.checked)
        expect(requested && didRefresh && controller.analyses == beforeModelSwap + 2,
               "explicit refresh remains available with no AX document reference")
        expect(NotesFixture.identityReads == 0, "all local input and late-result cases made zero list identity calls")
        NotesFixture.missingDocument = false
    }
    #endif
}

@MainActor
private final class NativeActions: NSObject {
    private let view: NSTextView
    private let board = NSPasteboard.withUniqueName()
    private var observer: NSObjectProtocol?
    private(set) var textChanges = 0
    private var pasted = false

    init(view: NSTextView) {
        self.view = view
        super.init()
        observer = NotificationCenter.default.addObserver(forName: NSText.didChangeNotification, object: view, queue: .main) {
            [weak self] _ in MainActor.assumeIsolated {
                self?.textChanges += 1
                print("APPKIT didChangeText uptime=\(ProcessInfo.processInfo.systemUptime)")
            }
        }
    }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    @objc private func pasteFromFixture(_ sender: Any?) {
        pasted = view.readSelection(from: board, type: .string)
    }

    func pasteThroughMenu(_ text: String) -> Bool {
        board.clearContents()
        guard board.setString(text, forType: .string) else { return false }
        let menu = NSMenu(title: "Synthetic Edit")
        let action = #selector(pasteFromFixture(_:))
        let item = NSMenuItem(title: "Synthetic Paste", action: action, keyEquivalent: "v")
        item.target = self
        menu.addItem(item)
        pasted = false
        print("APPKIT menu-action-begin uptime=\(ProcessInfo.processInfo.systemUptime)")
        let dispatched = NSApp.sendAction(action, to: item.target, from: item)
        print("APPKIT menu-action-end uptime=\(ProcessInfo.processInfo.systemUptime)")
        return dispatched && pasted
    }
}
