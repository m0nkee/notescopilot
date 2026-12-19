#if NOTES_REVISED
import AppKit
import Combine

@MainActor
enum ManualEntryFixture {
    static var controller: LiveProofreadController!
    static var menu: NSMenu!
    static var target: NSRunningApplication?
    static var details: NSView?
    static var diagnosticCount = 0

    static func diagnostic() -> NSApplication.ModalResponse {
        diagnosticCount += 1
        return .alertFirstButtonReturn
    }

    static func run(engine: LocalProofreader, defaults: UserDefaults, expect: (Bool, String) -> Void) async {
        let editor = Editor("manual-entry", field: 45800, window: AXUIElementCreateApplication(45801), web: false,
                            text: "审批留成需要重新确认。")
        editor.document = "file:///synthetic/ManualEntry.note"
        Fixture.editors = [editor]
        Fixture.current = editor
        Fixture.inputSource = .layout
        NotesFixture.missingDocument = true
        controller = LiveProofreadController(defaults: defaults, engine: engine)
        controller.enableNotesFixture()
        let app = NSRunningApplication.current
        target = app
        let delegate = AppDelegate(startBackgroundServices: false)
        delegate.buildManualFixtureMenu()
        defer {
            controller.endInPlaceOracle()
            controller = nil
            details = nil
            target = nil
            menu = nil
            NotesFixture.missingDocument = false
        }

        func pump(until condition: () -> Bool) async -> Bool {
            for _ in 0..<90 {
                controller.pollNotesFixture()
                if condition() { return true }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            return false
        }
        func clickMenu(onOpen: () -> Void = {}, repeatAction: Bool = false, closeFirst: Bool = false) -> Bool {
            guard let index = menu.items.firstIndex(where: { $0.title == L10n.text("Check Current Sentence") }) else { return false }
            // AppKit sends the NSMenuItem's registered selector. The delegate
            // open callback is driven directly to avoid presenting the menu.
            delegate.menuWillOpen(menu)
            onOpen()
            if closeFirst { (delegate as NSMenuDelegate).menuDidClose?(menu) }
            menu.performActionForItem(at: index)
            if repeatAction { menu.performActionForItem(at: index) }
            if !closeFirst { (delegate as NSMenuDelegate).menuDidClose?(menu) }
            return true
        }
        func retryButton(_ view: NSView?) -> NSButton? {
            if let button = view as? NSButton, button.title == L10n.text("Check Current Sentence") { return button }
            return view?.subviews.lazy.compactMap { retryButton($0) }.first
        }

        let missingDocument = await pump { controller.checkReport(for: app).phase == .notesDocumentUnverified }
        expect(missingDocument, "manual entry fixture has a focused editor and unknown document")
        let sentMenu = clickMenu()
        let checkedFromMenu = await pump { controller.checkReport(for: app).phase == .checked }
        print("MANUAL under-unknown-document action-sent=\(sentMenu) analyzed=\(controller.analyses) diagnostics=\(diagnosticCount)")
        expect(sentMenu && checkedFromMenu && diagnosticCount == 0 && controller.analyses == 1,
               "menu item explicitly checks a sentence when the document is unverified")

        let beforeButton = controller.analyses
        controller.handleOracleAX(editor.field, kAXValueChangedNotification)
        _ = await pump { controller.checkReport(for: app).phase == .notesDocumentUnverified }
        controller.openNotesFixtureDetails()
        let rendered = await pump { retryButton(details) != nil }
        let button = retryButton(details)
        button?.performClick(nil)
        let checkedFromEdge = await pump { controller.checkReport(for: app).phase == .checked }
        expect(rendered && checkedFromEdge && controller.analyses == beforeButton + 1,
               "edge retry button explicitly checks a sentence when the document is unverified")
        let afterEdge = controller.analyses
        let afterEdgeReads = NotesFixture.bodyReads
        button?.performClick(nil)
        expect(controller.analyses == afterEdge && NotesFixture.bodyReads == afterEdgeReads,
               "the same edge button cannot issue a second read after its request completes")

        func editWithoutProvenance() {
            editor.view.insertText("。", replacementRange: editor.selection)
            controller.handleOracleAX(editor.field, kAXValueChangedNotification)
        }
        NotesFixture.missingDocument = false
        _ = await pump { controller.checkReport(for: app).phase == .waiting }
        // Keep the caret in the Chinese sentence while producing an
        // unattributed change, so the explicit current-sentence check is useful.
        editor.view.setSelectedRange(NSRange(location: 5, length: 0))
        controller.handleOracleAX(editor.field, kAXSelectedTextChangedNotification)
        _ = await pump { controller.checkReport(for: app).phase == .unverified }
        editor.view.insertText("需", replacementRange: editor.selection)
        controller.handleOracleAX(editor.field, kAXValueChangedNotification)
        let editUnverified = await pump { controller.checkReport(for: app).phase == .notesEditUnverified }
        expect(editUnverified, "known Notes document with unattributed edit offers manual checking")
        let beforeTransient = controller.analyses
        let beforeTransientReads = NotesFixture.bodyReads
        _ = clickMenu(onOpen: { NotesFixture.front = false }, repeatAction: true)
        try? await Task.sleep(nanoseconds: 85_000_000)
        expect(NotesFixture.bodyReads == beforeTransientReads,
               "menu focus displacement and a duplicate action cannot read before the original host is foreground")
        NotesFixture.front = true
        let restored = await pump { controller.checkReport(for: app).phase == .checked }
        expect(restored && controller.analyses == beforeTransient + 1,
               "menu action for an unverified edit checks once after the same editor regains focus")

        editor.view.insertText("再", replacementRange: editor.selection)
        controller.handleOracleAX(editor.field, kAXValueChangedNotification)
        _ = await pump { controller.checkReport(for: app).phase == .notesEditUnverified }
        details = nil
        controller.openNotesFixtureDetails()
        let renderedAfterUnverifiedEdit = await pump { retryButton(details) != nil }
        let beforeUnverifiedEdge = controller.analyses
        retryButton(details)?.performClick(nil)
        let checkedAfterUnverifiedEdit = await pump { controller.checkReport(for: app).phase == .checked }
        expect(renderedAfterUnverifiedEdit && checkedAfterUnverifiedEdit && controller.analyses == beforeUnverifiedEdge + 1,
               "edge retry button explicitly checks an unverified edit once")

        let beforeEarlyTransient = controller.analyses
        let beforeEarlyTransientReads = NotesFixture.bodyReads
        NotesFixture.front = false
        _ = clickMenu()
        try? await Task.sleep(nanoseconds: 75_000_000)
        expect(NotesFixture.bodyReads == beforeEarlyTransientReads, "menu already frontmost at opening still cannot read the host")
        NotesFixture.front = true
        let earlyRestored = await pump { controller.analyses == beforeEarlyTransient + 1 &&
                                        controller.checkReport(for: app).phase == .checked }
        expect(earlyRestored, "menu opened during transient focus uses only the previous editor's reverified binding")

        let beforeExpiry = NotesFixture.bodyReads
        _ = clickMenu(onOpen: { NotesFixture.front = false }, closeFirst: true)
        try? await Task.sleep(nanoseconds: 460_000_000)
        NotesFixture.front = true
        try? await Task.sleep(nanoseconds: 45_000_000)
        expect(NotesFixture.bodyReads == beforeExpiry, "menu target that returns after expiration cannot read")

        let different = Editor("manual-rebound", field: 45802, window: editor.window, web: false,
                               text: "审批留成需要重新确认。")
        different.document = editor.document
        Fixture.editors.append(different)
        let beforeReplacement = NotesFixture.bodyReads
        _ = clickMenu(onOpen: { Fixture.current = different })
        try? await Task.sleep(nanoseconds: 65_000_000)
        expect(NotesFixture.bodyReads == beforeReplacement, "same Notes window with replacement focus cannot read")
        Fixture.current = editor
        _ = await pump { controller.checkReport(for: app).phase == .waiting }

        let beforeSensitive = NotesFixture.bodyReads
        _ = clickMenu(onOpen: { editor.protected = true })
        try? await Task.sleep(nanoseconds: 55_000_000)
        expect(NotesFixture.bodyReads == beforeSensitive, "sensitive field acquired after the menu opens cannot read")
        editor.protected = false
        _ = await pump { controller.checkReport(for: app).phase == .waiting }

        let beforeReadOnly = NotesFixture.bodyReads
        _ = clickMenu(onOpen: { editor.view.isEditable = false })
        try? await Task.sleep(nanoseconds: 55_000_000)
        expect(NotesFixture.bodyReads == beforeReadOnly, "read-only field acquired after the menu opens cannot read")
        editor.view.isEditable = true
        _ = await pump { controller.checkReport(for: app).phase == .waiting }

        let beforeComposition = NotesFixture.bodyReads
        _ = clickMenu(onOpen: { editor.markedRange = NSRange(location: 0, length: 1) })
        let pausedComposition = await pump { controller.checkReport(for: app).phase == .composing }
        expect(pausedComposition && NotesFixture.bodyReads == beforeComposition, "composition begun after the menu opens cannot read")
        await Task.yield()
        editor.markedRange = NSRange(location: 0, length: 0)
        editWithoutProvenance()
    }

    static func runIMETimeout(engine: LocalProofreader, defaults: UserDefaults, expect: (Bool, String) -> Void) async {
        let baseline = "审批留成需要重新确认"
        let editor = Editor("ime-timeout", field: 45900, window: AXUIElementCreateApplication(45901), web: false, text: baseline)
        editor.document = "file:///synthetic/IMETimeout.note"
        Fixture.editors = [editor]
        Fixture.current = editor
        NotesFixture.missingDocument = false
        Fixture.inputSource = .layout
        let controller = LiveProofreadController(defaults: defaults, engine: engine)
        controller.enableNotesFixture()
        defer { controller.endInPlaceOracle() }
        let app = NSRunningApplication.current

        func poll(until condition: () -> Bool) async -> Bool {
            for _ in 0..<120 {
                controller.pollNotesFixture()
                if condition() { return true }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            return false
        }
        func phase(_ phase: ProofreadCheckPhase) async -> Bool {
            await poll { controller.checkReport(for: app).phase == phase }
        }
        func signalValue() { controller.handleOracleAX(editor.field, kAXValueChangedNotification) }
        func commitIME() async -> Bool {
            Fixture.inputSource = .chineseIME
            Fixture.candidate = false
            let anchor = editor.selection
            editor.view.setMarkedText(".", selectedRange: NSRange(location: 1, length: 0), replacementRange: anchor)
            editor.markedRange = editor.view.markedRange()
            signalValue()
            let composing = await phase(.composing)
            let marked = editor.view.markedRange()
            editor.view.insertText("。", replacementRange: marked)
            editor.view.unmarkText()
            editor.markedRange = NSRange(location: 0, length: 0)
            Fixture.candidate = true
            signalValue()
            return composing
        }

        _ = await phase(.waiting)
        let started = controller.retryCurrentSentence(for: app)
        let oldChecked = await phase(.checked)
        expect(started && oldChecked && !controller.notesFixtureSuggestions.isEmpty, "IME timeout fixture starts with an earlier published suggestion")
        let marksBefore = Fixture.markOrders
        let analysesBefore = controller.analyses
        var phaseAtLayout: ProofreadCheckPhase?
        var timeout: ProofreadCheckReport?
        var staleSuggestions = false
        let subscription = controller.$inputEvent.sink { event in
            if event == .paused(.editorTimedOut) {
                timeout = controller.checkReport(for: app)
                staleSuggestions = !controller.notesFixtureSuggestions.isEmpty || Fixture.cardVisible
            }
        }
        defer {
            subscription.cancel()
            NotesFixture.finishInference = nil
            NotesFixture.beforeLayoutRead = nil
            NotesFixture.beforeBody = nil
            Fixture.inputSource = .layout
        }
        NotesFixture.finishInference = {
            NotesFixture.finishInference = nil
            NotesFixture.beforeLayoutRead = {
                NotesFixture.beforeLayoutRead = nil
                phaseAtLayout = controller.checkReport(for: app).phase
                NotesFixture.beforeBody = {
                    NotesFixture.beforeBody = nil
                    let start = ProcessInfo.processInfo.systemUptime
                    Thread.sleep(forTimeInterval: 0.185)
                    print("IME late bounded read ms=\((ProcessInfo.processInfo.systemUptime - start) * 1000)")
                }
            }
        }
        let composing = await commitIME()
        let timedOut = await poll { timeout != nil }
        expect(composing && timedOut && controller.analyses == analysesBefore + 1 &&
               phaseAtLayout == .checking && timeout?.phase == .editorTimedOut && timeout?.record == nil &&
               !staleSuggestions && Fixture.markOrders == marksBefore,
               "IME post-model read exceeding the production budget never publishes checked or retains old marks")

        let reattached = await phase(.waiting)
        editor.view.string = baseline
        editor.view.setSelectedRange(editor.end)
        signalValue()
        let unverified = await phase(.notesEditUnverified)
        let recoveredComposition = await commitIME()
        let recovered = await phase(.checked)
        expect(reattached && unverified && recoveredComposition && recovered &&
               controller.analyses == analysesBefore + 2 && controller.notesFixtureSuggestions.first?.new == "流程" &&
               Fixture.markOrders > marksBefore,
               "fresh IME commit after an AX timeout publishes exactly one verified recovery result")
    }
}
#endif
