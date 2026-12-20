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

    static func runRealisticLatency(engine: LocalProofreader, defaults: UserDefaults,
                                    expect: (Bool, String) -> Void) async {
        let editor = Editor("field-without-reference", field: 45920, window: AXUIElementCreateApplication(45921),
                            web: false, text: "审批留成需要重新确认。")
        Fixture.editors = [editor]
        Fixture.current = editor
        Fixture.inputSource = .chineseIME
        Fixture.candidate = true
        NotesFixture.missingDocument = true
        target = .current
        controller = LiveProofreadController(defaults: defaults, engine: engine)
        controller.enableNotesFixture()
        let delegate = AppDelegate(startBackgroundServices: false)
        delegate.buildManualFixtureMenu()
        defer {
            controller.endInPlaceOracle()
            controller = nil; details = nil; target = nil; menu = nil
            NotesFixture.metadataLatency = 0
            NotesFixture.candidateLatency = 0
            NotesFixture.missingDocument = false
            Fixture.inputSource = .layout
        }
        controller.pollNotesFixture()
        guard let index = menu.items.firstIndex(where: { $0.title == L10n.text("Check Current Sentence") }) else {
            expect(false, "latency fixture has a menu action"); return
        }
        func waitForCheck() async {
            for _ in 0..<40 {
                if controller.checkReport(for: target).phase == .checked { return }
                try? await Task.sleep(nanoseconds: 25_000_000)
            }
        }
        let before = NotesFixture.bodyReads
        delegate.menuWillOpen(menu)
        // Exercise cumulative IPC cost with room for scheduler jitter. The
        // separate IME timeout fixture drives a read beyond the hard limit.
        NotesFixture.metadataLatency = 0.003
        NotesFixture.candidateLatency = 0.028
        menu.performActionForItem(at: index)
        delegate.menuDidClose(menu)
        await waitForCheck()
        let menuReport = controller.checkReport(for: target)
        print("NO-REF timed-menu phase=\(menuReport.phase) reads=\(NotesFixture.bodyReads - before) model=\(controller.analyses)")
        expect(menuReport.phase == .checked && controller.analyses == 1,
               "menu checks once with empty AXDocument, committed Chinese IME, and per-call AX latency")

        NotesFixture.metadataLatency = 0
        NotesFixture.candidateLatency = 0
        controller.handleOracleAX(editor.field, kAXValueChangedNotification)
        try? await Task.sleep(nanoseconds: 50_000_000)
        controller.pollNotesFixture()
        controller.openNotesFixtureDetails()
        controller.pollNotesFixture()
        func retryButton(_ view: NSView?) -> NSButton? {
            if let button = view as? NSButton, button.title == L10n.text("Check Current Sentence") { return button }
            return view?.subviews.lazy.compactMap { retryButton($0) }.first
        }
        let modelBefore = controller.analyses
        let readsBefore = NotesFixture.bodyReads
        NotesFixture.metadataLatency = 0.003
        NotesFixture.candidateLatency = 0.028
        let button = retryButton(details)
        button?.performClick(nil)
        await waitForCheck()
        let edgeReport = controller.checkReport(for: target)
        print("NO-REF timed-edge button=\(button != nil) phase=\(edgeReport.phase) reads=\(NotesFixture.bodyReads - readsBefore) model-delta=\(controller.analyses - modelBefore)")
        expect(button != nil && edgeReport.phase == .checked && controller.analyses == modelBefore + 1,
               "edge checks once with empty AXDocument, committed Chinese IME, and per-call AX latency")
    }

    static func runColdModel(pack: URL, digest: String, defaults: UserDefaults,
                             expect: (Bool, String) -> Void) async {
        let editor = Editor("cold-model", field: 45930, window: AXUIElementCreateApplication(45931),
                            web: false, text: "审批留成需要重新确认。")
        editor.document = "file:///synthetic/BeforeCold.note"
        Fixture.editors = [editor]
        Fixture.current = editor
        Fixture.inputSource = .layout
        target = .current
        let delegate = AppDelegate(startBackgroundServices: false)
        delegate.buildManualFixtureMenu()
        defer {
            controller.endInPlaceOracle()
            controller = nil; details = nil; target = nil; menu = nil
            NotesFixture.missingDocument = false
            NotesFixture.localModelGate = nil
        }
        guard let index = menu.items.firstIndex(where: { $0.title == L10n.text("Check Current Sentence") }) else {
            expect(false, "cold model fixture has a registered menu item"); return
        }
        func wait(_ ms: UInt64) async { try? await Task.sleep(nanoseconds: ms * 1_000_000) }
        func until(_ predicate: () -> Bool) async -> Bool {
            for _ in 0..<85 {
                controller.pollNotesFixture()
                if predicate() { return true }
                await wait(20)
            }
            return false
        }
        func clickMenu() {
            delegate.menuWillOpen(menu)
            menu.performActionForItem(at: index)
            menu.performActionForItem(at: index)
            delegate.menuDidClose(menu)
        }
        func button(in view: NSView?) -> NSButton? {
            if let button = view as? NSButton, button.title == L10n.text("Check Current Sentence") { return button }
            return view?.subviews.lazy.compactMap(button(in:)).first
        }
        func labels(in view: NSView?) -> [String] {
            guard let view else { return [] }
            if let label = view as? NSTextField { return [label.stringValue] }
            return view.subviews.flatMap(labels(in:))
        }
        func visibleFeedback(fromMenu: Bool, includes message: String, retryHint: Bool = false) -> Bool {
            let hint = L10n.text("Click in the Notes body and choose Check Current Sentence again.")
            if fromMenu {
                delegate.menuWillOpen(menu)
                let rows = menu.items.filter { !$0.isHidden }
                let shown = rows.contains { $0.title == message && (!retryHint || $0.toolTip?.contains(hint) == true) }
                delegate.menuDidClose(menu)
                return shown
            }
            details = nil
            if button(in: details) == nil {
                controller.openNotesFixtureDetails()
                controller.pollNotesFixture()
            }
            let text = labels(in: details)
            controller.openNotesFixtureDetails()
            return text.contains(message) && (!retryHint || text.contains(where: { $0.contains(hint) }))
        }

        for fromMenu in [true, false] {
            controller?.endInPlaceOracle()
            NotesFixture.missingDocument = true
            let engine = LocalProofreader(pack: pack, digest: digest)
            controller = LiveProofreadController(defaults: defaults, engine: engine)
            controller.enableNotesFixture()
            controller.updateCheckModelAvailability(.preparing)
            controller.pollNotesFixture()
            NotesFixture.localModelGate = { await wait(280) }
            let reads = NotesFixture.bodyReads
            if fromMenu { clickMenu() }
            else {
                details = nil
                controller.openNotesFixtureDetails()
                controller.pollNotesFixture()
                let edge = button(in: details)
                edge?.performClick(nil)
                edge?.performClick(nil)
            }
            await wait(65)
            let preparing = controller.checkReport(for: target)
            expect(preparing.phase != .checked && preparing.record == nil &&
                   visibleFeedback(fromMenu: fromMenu, includes: preparing.title) &&
                   preparing.details.contains(L10n.text("When the local model is ready, click in the Notes body and choose Check Current Sentence again.")),
                   "cold \(fromMenu ? "menu" : "edge") shows preparation and requires another action")
            let ready = await until { controller.modelAvailability == .ready }
            let noDelayedCheck = NotesFixture.bodyReads == reads && controller.analyses == 0
            let phase = controller.checkReport(for: target).phase
            print("COLD \(fromMenu ? "menu" : "edge") ready=\(ready) reads=\(NotesFixture.bodyReads - reads) analyses=\(controller.analyses) phase=\(phase)")
            expect(ready && noDelayedCheck && String(describing: phase) == "notesModelRetry",
                   "cold \(fromMenu ? "menu" : "edge") prepares a real local model without reading an unidentified document")
            expect(visibleFeedback(fromMenu: fromMenu,
                                   includes: L10n.text("Local model ready. The sentence has not been checked."), retryHint: true),
                   "cold \(fromMenu ? "menu" : "edge") renders ready, unchecked and retry guidance")
            if fromMenu { clickMenu() }
            else {
                details = nil
                controller.openNotesFixtureDetails()
                controller.pollNotesFixture()
                button(in: details)?.performClick(nil)
            }
            let checked = await until { controller.checkReport(for: target).phase == .checked }
            expect(checked && controller.analyses == 1 && controller.notesFixtureSuggestions.first?.new == "流程",
                   "fresh \(fromMenu ? "menu" : "edge") action after cold preparation checks exactly once")
        }

        controller.endInPlaceOracle()
        NotesFixture.missingDocument = false
        let preloaded = LocalProofreader(pack: pack, digest: digest)
        try? await preloaded.warm()
        controller = LiveProofreadController(defaults: defaults, engine: preloaded)
        controller.enableNotesFixture()
        controller.pollNotesFixture()
        controller.updateCheckModelAvailability(.preparing)
        NotesFixture.localModelGate = { await wait(90) }
        let originalReads = NotesFixture.bodyReads
        clickMenu()
        await wait(45)
        expect(NotesFixture.bodyReads == originalReads, "in-progress identified model preparation reads no body")
        let checked = await until { controller.checkReport(for: target).phase == .checked }
        expect(checked && controller.analyses == 1, "identified continuous editor is reverified after preparation inside the menu deadline")

        controller.handleOracleAX(editor.field, kAXSelectedTextChangedNotification)
        await wait(55)
        controller.pollNotesFixture()
        controller.updateCheckModelAvailability(.preparing)
        let previous = controller.analyses
        let beforeSwap = NotesFixture.bodyReads
        clickMenu()
        await wait(45)
        editor.document = "file:///synthetic/AfterCold.note"
        controller.handleOracleAX(editor.field, kAXValueChangedNotification)
        await wait(180)
        expect(NotesFixture.bodyReads == beforeSwap && controller.analyses == previous &&
               controller.checkReport(for: target).phase != .checked,
               "same-field document replacement during model preparation cannot read or publish")

        controller.pollNotesFixture()
        controller.updateCheckModelAvailability(.preparing)
        NotesFixture.localModelGate = { await wait(445) }
        let beforeExpiry = NotesFixture.bodyReads
        clickMenu()
        await wait(510)
        let readyAfterDeadline = await until { controller.modelAvailability == .ready }
        expect(readyAfterDeadline && NotesFixture.bodyReads == beforeExpiry && controller.analyses == previous &&
               String(describing: controller.checkReport(for: target).phase) == "notesModelRetry",
               "model readiness after the original deadline cannot run an expired check")

        controller.endInPlaceOracle()
        NotesFixture.missingDocument = true
        NotesFixture.localModelGate = nil
        controller = LiveProofreadController(defaults: defaults, engine: LocalProofreader(pack: pack, digest: "invalid"))
        controller.enableNotesFixture()
        controller.updateCheckModelAvailability(.preparing)
        controller.pollNotesFixture()
        let readsBeforeFailure = NotesFixture.bodyReads
        clickMenu()
        let failed = await until { controller.modelAvailability == .unavailable }
        let failure = controller.checkReport(for: target)
        expect(failed && failure.phase == .modelUnavailable && !failure.details.isEmpty &&
               visibleFeedback(fromMenu: true, includes: failure.title) &&
               visibleFeedback(fromMenu: false, includes: failure.title) &&
               controller.checkAction(for: failure, in: target) == .settings &&
               NotesFixture.bodyReads == readsBeforeFailure && controller.analyses == 0,
               "invalid local model exposes the failure and settings in both surfaces without reading")
    }

    static func runDeterministicDeadline(expect: (Bool, String) -> Void) {
        struct Effects: Equatable {
            var bodyReads = 0
            var analyses = 0
            var marks = 0
            var writes = 0
        }

        func attempt(deadline: TimeInterval, modelReadyAt: TimeInterval,
                     focusAndDocumentValid: Bool, switchedDocument: Bool, effects: inout Effects)
                     -> (ProofreadSentenceDeadlineState, ProofreadCheckPhase) {
            var gate = ProofreadSentenceDeadline(deadline: deadline)
            guard focusAndDocumentValid, !switchedDocument else {
                gate.invalidate()
                return (gate.state, .notesFocusUnverified)
            }
            guard gate.modelReady(at: modelReadyAt), gate.authorizeBodyRead(at: modelReadyAt) else {
                _ = gate.expire(at: modelReadyAt)
                return (gate.state, .notesModelRetry)
            }
            effects.bodyReads += 1
            effects.analyses += 1
            effects.marks += 1
            effects.writes += 1
            return (gate.state, .checked)
        }

        var effects = Effects()
        let early = attempt(deadline: 10, modelReadyAt: 9.5, focusAndDocumentValid: true,
                            switchedDocument: false, effects: &effects)
        let boundaryBefore = effects
        let boundary = attempt(deadline: 20, modelReadyAt: 20, focusAndDocumentValid: true,
                               switchedDocument: false, effects: &effects)
        let boundaryAfter = effects
        let lateBefore = effects
        let late = attempt(deadline: 30, modelReadyAt: 30.5, focusAndDocumentValid: true,
                           switchedDocument: false, effects: &effects)
        let lateAfter = effects
        let missingFocus = attempt(deadline: 40, modelReadyAt: 39, focusAndDocumentValid: false,
                                   switchedDocument: false, effects: &effects)
        let switched = attempt(deadline: 50, modelReadyAt: 49, focusAndDocumentValid: true,
                               switchedDocument: true, effects: &effects)
        let retryBefore = effects
        let retry = attempt(deadline: 60, modelReadyAt: 59, focusAndDocumentValid: true,
                            switchedDocument: false, effects: &effects)

        let duplicateEffects = effects
        let duplicate = retry
        print("CLOCK deadline early=9.5 boundary=20 late=30.5 effects=" +
              "\(effects.bodyReads)/\(effects.analyses)/\(effects.marks)/\(effects.writes)" +
              " states=\(early.0.rawValue),\(boundary.0.rawValue),\(late.0.rawValue)," +
              "\(missingFocus.0.rawValue),\(switched.0.rawValue),\(retry.0.rawValue)")
        expect(early == (.authorized, .checked) && effects.bodyReads >= 1,
               "controlled clock accepts model readiness before the deadline")
        expect(boundary == (.expired, .notesModelRetry) && boundaryAfter == boundaryBefore &&
               boundaryBefore.bodyReads == 1,
               "controlled clock rejects readiness exactly at the deadline without pipeline side effects")
        expect(late == (.expired, .notesModelRetry) && lateAfter == lateBefore &&
               lateBefore.bodyReads == 1,
               "controlled clock rejects late model readiness without body read, inference, red marking or writeback")
        expect(missingFocus == (.invalidated, .notesFocusUnverified) && switched == (.invalidated, .notesFocusUnverified),
               "missing focus or a switched document invalidates the pending request")
        expect(ProofreadCheckReport(phase: .notesModelRetry, manualModelFollowUp: true).phase.retryable &&
               ProofreadCheckReport(phase: .notesModelRetry, manualModelFollowUp: true).details.contains(
                   L10n.text("Click in the Notes body and choose Check Current Sentence again.")),
               "late readiness remains unchecked and exposes an explicit retry")
        expect(retry == (.authorized, .checked) && effects.bodyReads == retryBefore.bodyReads + 1 &&
               effects.analyses == retryBefore.analyses + 1 && effects.marks == retryBefore.marks + 1 &&
               effects.writes == retryBefore.writes + 1,
               "a fresh explicit retry establishes a new deadline and checks normally")
        expect(duplicate == (.authorized, .checked) && effects == duplicateEffects,
               "a second click does not duplicate an in-flight check")
    }

    static func runDocumentIdentityFallback(engine: LocalProofreader, defaults: UserDefaults,
                                            expect: (Bool, String) -> Void) async {
        let baseline = "审批留成需要重新确认"
        let mainWin = AXUIElementCreateApplication(45961)
        let mainEditor = Editor("real-main", field: 45960, window: mainWin, web: false, text: baseline)
        mainEditor.document = "file:///synthetic/ExplicitAXDoc.note"
        let singleWin = AXUIElementCreateApplication(45963)
        let singleEditor = Editor("real-single", field: 45962, window: singleWin, web: false, text: baseline)

        let mainScroll = AXUIElementCreateApplication(45970)
        let mainSplit = AXUIElementCreateApplication(45971)
        let listScroll = AXUIElementCreateApplication(45972)
        let listTable = AXUIElementCreateApplication(45973)
        let row1 = AXUIElementCreateApplication(45974)
        let row2 = AXUIElementCreateApplication(45975)

        let singleScroll = AXUIElementCreateApplication(45980)
        let singleSplit = AXUIElementCreateApplication(45981)

        var selectedListRows: [AXUIElement] = [row1]
        var singleHasUnexpectedList = false

        NotesFixture.hostHierarchy = { object, key in
            if CFEqual(object, mainEditor.field) {
                switch key {
                case kAXIdentifierAttribute: return ProofreadNotesAX.bodyIdentifier as CFString
                case kAXParentAttribute: return mainScroll
                default: return nil
                }
            }
            if CFEqual(object, mainScroll) {
                switch key {
                case kAXRoleAttribute: return kAXScrollAreaRole as CFString
                case kAXIdentifierAttribute: return "Note Body Scroll View" as CFString
                case kAXParentAttribute: return mainSplit
                default: return nil
                }
            }
            if CFEqual(object, mainSplit) {
                switch key {
                case kAXRoleAttribute: return kAXSplitGroupRole as CFString
                case kAXParentAttribute: return mainWin
                case kAXChildrenAttribute: return [listScroll, mainScroll] as CFArray
                default: return nil
                }
            }
            if CFEqual(object, listScroll) {
                switch key {
                case kAXRoleAttribute: return kAXScrollAreaRole as CFString
                case kAXChildrenAttribute: return [listTable] as CFArray
                default: return nil
                }
            }
            if CFEqual(object, listTable) {
                switch key {
                case kAXRoleAttribute: return kAXTableRole as CFString
                case kAXIdentifierAttribute: return "ICMNoteListTableView_asList" as CFString
                case kAXSelectedRowsAttribute: return selectedListRows as CFArray
                default: return nil
                }
            }
            if CFEqual(object, mainWin) {
                switch key {
                case kAXIdentifierAttribute: return "_NS:6" as CFString
                case kAXMainAttribute: return kCFBooleanTrue
                default: return nil
                }
            }
            if CFEqual(object, singleEditor.field) {
                switch key {
                case kAXIdentifierAttribute: return ProofreadNotesAX.bodyIdentifier as CFString
                case kAXParentAttribute: return singleScroll
                default: return nil
                }
            }
            if CFEqual(object, singleScroll) {
                switch key {
                case kAXRoleAttribute: return kAXScrollAreaRole as CFString
                case kAXIdentifierAttribute: return "Note Body Scroll View" as CFString
                case kAXParentAttribute: return singleSplit
                default: return nil
                }
            }
            if CFEqual(object, singleSplit) {
                switch key {
                case kAXRoleAttribute: return kAXSplitGroupRole as CFString
                case kAXParentAttribute: return singleWin
                case kAXChildrenAttribute: return (singleHasUnexpectedList ? [listScroll, singleScroll] : [singleScroll]) as CFArray
                default: return nil
                }
            }
            if CFEqual(object, singleWin) {
                switch key {
                case kAXIdentifierAttribute: return ProofreadNotesAX.singleNoteWindowIdentifier as CFString
                case kAXMainAttribute: return kCFBooleanTrue
                default: return nil
                }
            }
            return nil
        }

        Fixture.editors = [mainEditor, singleEditor]
        Fixture.inputSource = .layout
        let app = NSRunningApplication.current
        defer {
            NotesFixture.hostHierarchy = nil
            NotesFixture.missingDocument = false
            NotesFixture.listSelection = (nil, nil)
            NotesFixture.finishInference = nil
        }

        // Priority 1: AXDocument always wins with zero scripting selection calls.
        Fixture.current = mainEditor
        NotesFixture.missingDocument = false
        NotesFixture.listSelection = ("x-coredata://673B016A/ICNote/p1861", nil)
        let idReadsBeforeDirect = NotesFixture.identityReads
        let directHost = ProofreadHost.focused(app)
        expect(directHost?.notesDocument == "file:///synthetic/ExplicitAXDoc.note" &&
               NotesFixture.identityReads == idReadsBeforeDirect,
               "explicit AXDocument takes priority over Notes fallback with zero list selection calls")

        // Priority 2: Standalone single-note window gets a stable window-scoped identity without Automation.
        Fixture.current = singleEditor
        NotesFixture.missingDocument = true
        let idReadsBeforeSingle = NotesFixture.identityReads
        let singleHost = ProofreadHost.focused(app)
        expect(singleHost?.notesDocument?.hasPrefix("notes-window://single/") == true &&
               NotesFixture.identityReads == idReadsBeforeSingle,
               "standalone single-note window resolves a stable public identity without querying main list selection")

        singleHasUnexpectedList = true
        let singleWithList = ProofreadHost.focused(app)
        expect(singleWithList?.notesDocument == nil && NotesFixture.identityReads == idReadsBeforeSingle,
               "single-note window containing a note-list table fails closed without querying selection")
        singleHasUnexpectedList = false

        // Priority 3: Main window with corroborated single-row note list + bounded x-coredata selection.
        Fixture.current = mainEditor
        NotesFixture.listSelection = ("x-coredata://673B016A/ICNote/p1861", nil)
        let mainHost = ProofreadHost.focused(app)
        expect(mainHost?.notesDocument == "x-coredata://673B016A/ICNote/p1861",
               "main Notes window with empty AXDocument resolves corroborated x-coredata selection")

        // Fail closed on 0 or 2 selected rows without even calling Automation.
        let idReadsBeforeMulti = NotesFixture.identityReads
        selectedListRows = [row1, row2]
        let multiRowHost = ProofreadHost.focused(app)
        selectedListRows = []
        let zeroRowHost = ProofreadHost.focused(app)
        expect(multiRowHost?.notesDocument == nil && zeroRowHost?.notesDocument == nil &&
               NotesFixture.identityReads == idReadsBeforeMulti,
               "main Notes window with zero or multiple selected rows fails closed without Automation calls")
        selectedListRows = [row1]

        // Fail closed on Automation denial, timeout, or non-coredata ID.
        NotesFixture.listSelection = (nil, -1743)
        let deniedHost = ProofreadHost.focused(app)
        NotesFixture.listSelection = (nil, -1712)
        let timedOutHost = ProofreadHost.focused(app)
        NotesFixture.listSelection = ("not-a-coredata-uri", nil)
        let invalidHost = ProofreadHost.focused(app)
        expect(deniedHost?.notesDocument == nil && timedOutHost?.notesDocument == nil && invalidHost?.notesDocument == nil,
               "denied, timed-out, or invalid Notes scripting selection fails closed to nil")

        // Silent same-field note switch via x-coredata URI change during inference drops late result.
        NotesFixture.listSelection = ("x-coredata://673B016A/ICNote/p1861", nil)
        let liveController = LiveProofreadController(defaults: defaults, engine: engine)
        liveController.enableNotesFixture()
        defer { liveController.endInPlaceOracle() }
        liveController.pollNotesFixture()
        expect(liveController.checkReport(for: app).phase == .waiting,
               "main Notes window with corroborated x-coredata identity enters automatic waiting session")

        func enterPeriod() {
            let key = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)!
            liveController.noteNativeKey(key)
            mainEditor.view.insertText("。", replacementRange: mainEditor.view.selectedRange())
            liveController.handleOracleAX(mainEditor.field, kAXValueChangedNotification)
            liveController.handleOracleAX(mainEditor.field, kAXSelectedTextChangedNotification)
            liveController.pollNotesFixture()
        }
        func waitFor(_ phase: ProofreadCheckPhase) async -> Bool {
            for _ in 0..<120 {
                if liveController.checkReport(for: app).phase == phase { return true }
                try? await Task.sleep(nanoseconds: 20_000_000)
                liveController.pollNotesFixture()
            }
            return false
        }

        enterPeriod()
        let checkedMain = await waitFor(.checked)
        expect(checkedMain && liveController.notesFixtureSuggestions.first?.new == "流程",
               "main Notes window with empty AXDocument checks local edit automatically once verified")

        // Reset and trigger a silent same-field switch during inference.
        mainEditor.view.string = baseline
        mainEditor.view.setSelectedRange(mainEditor.end)
        liveController.handleOracleAX(mainEditor.field, kAXValueChangedNotification)
        try? await Task.sleep(nanoseconds: 120_000_000)
        liveController.pollNotesFixture()
        NotesFixture.finishInference = {
            NotesFixture.finishInference = nil
            NotesFixture.listSelection = ("x-coredata://673B016A/ICNote/p9999", nil)
        }
        enterPeriod()
        for _ in 0..<120 where NotesFixture.finishInference != nil {
            try? await Task.sleep(nanoseconds: 20_000_000)
            liveController.pollNotesFixture()
        }
        try? await Task.sleep(nanoseconds: 80_000_000)
        liveController.pollNotesFixture()
        expect(NotesFixture.finishInference == nil && liveController.notesFixtureSuggestions.isEmpty &&
               liveController.checkReport(for: app).phase != .checked,
               "silent same-field x-coredata document switch during inference rejects late result")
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

    static func runMenuFocusGap(engine: LocalProofreader, defaults: UserDefaults, expect: (Bool, String) -> Void) async {
        let editor = Editor("menu-gap", field: 46000, window: AXUIElementCreateApplication(46001), web: false,
                            text: "审批留成需要重新确认。")
        editor.document = "file:///synthetic/MenuGap.note"
        Fixture.editors = [editor]
        Fixture.current = editor
        Fixture.inputSource = .layout
        NotesFixture.front = true
        NotesFixture.missingDocument = false
        target = .current
        let app = NSRunningApplication.current
        let delegate = AppDelegate(startBackgroundServices: false)
        delegate.buildManualFixtureMenu()
        defer {
            controller.endInPlaceOracle()
            controller = nil
            target = nil
            menu = nil
            NotesFixture.focusedElementError = nil
            NotesFixture.beforeFocusedElementRead = nil
        }
        controller = LiveProofreadController(defaults: defaults, engine: engine)
        controller.enableNotesFixture()
        controller.pollNotesFixture()
        guard let index = menu.items.firstIndex(where: { $0.title == L10n.text("Check Current Sentence") }) else {
            expect(false, "menu focus-gap fixture has a registered sentence action")
            return
        }

        delegate.menuWillOpen(menu)
        let before = NotesFixture.bodyReads
        let lookups = NotesFixture.focusedElementReads
        menu.performActionForItem(at: index)
        menu.performActionForItem(at: index)
        try? await Task.sleep(nanoseconds: 30_000_000)
        expect(NotesFixture.bodyReads == before && NotesFixture.focusedElementReads == lookups && controller.analyses == 0,
               "menu action does not read or revalidate before the menu closes")
        NotesFixture.focusedElementError = .noValue
        delegate.menuDidClose(menu)
        await Task.yield()
        controller.pollNotesFixture()
        try? await Task.sleep(nanoseconds: 85_000_000)
        let protectedGap = NotesFixture.bodyReads == before && NotesFixture.front && controller.analyses == 0
        let attempts = NotesFixture.focusedElementReads - lookups
        NotesFixture.focusedElementError = nil
        for _ in 0..<60 {
            controller.pollNotesFixture()
            if controller.checkReport(for: app).phase == .checked { break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        print("MENU same-process missing-focus ms=85 metadata-attempts=\(attempts) analyses=\(controller.analyses)")
        expect(protectedGap && controller.analyses == 1 && controller.checkReport(for: app).phase == .checked,
               "same-process AX focus returning after 85 ms checks the same document once")

        func wait(_ ms: UInt64) async { try? await Task.sleep(nanoseconds: ms * 1_000_000) }
        func rejectGap(_ name: String, documentMissing: Bool = false, delay: UInt64 = 38,
                       change: (Editor, Editor) -> Void, restore: (Editor) -> Void = { _ in }) async {
            controller.endInPlaceOracle()
            let original = Editor("retry-original", field: 46200, window: AXUIElementCreateApplication(46201), web: false,
                                  text: "审批留成需要重新确认。")
            let other = Editor("retry-other", field: 46202, window: original.window, web: false,
                               text: original.view.string)
            original.document = "file:///synthetic/RetryOriginal.note"
            other.document = original.document
            Fixture.editors = [original, other]
            Fixture.current = original
            NotesFixture.missingDocument = documentMissing
            controller = LiveProofreadController(defaults: defaults, engine: engine)
            controller.enableNotesFixture()
            controller.pollNotesFixture()
            delegate.menuWillOpen(menu)
            menu.performActionForItem(at: index)
            let baselineReads = NotesFixture.bodyReads
            let baselineAnalyses = controller.analyses
            NotesFixture.focusedElementError = .noValue
            delegate.menuDidClose(menu)
            await wait(delay)
            change(original, other)
            await wait(65)
            NotesFixture.focusedElementError = nil
            NotesFixture.beforeFocusedElementRead = nil
            NotesFixture.windowOverride = nil
            Fixture.current = original
            restore(original)
            await wait(110)
            expect(NotesFixture.bodyReads == baselineReads && controller.analyses == baselineAnalyses &&
                   controller.checkReport(for: app).phase != .checked, name)
        }

        await rejectGap("AX focus restored after the original 400 ms menu deadline cannot read",
                        delay: 415, change: { _, _ in })
        await rejectGap("a positive AX focus response arriving after the 400 ms deadline cannot start a body read",
                        delay: 310, change: { _, _ in
            NotesFixture.beforeFocusedElementRead = {
                NotesFixture.beforeFocusedElementRead = nil
                Thread.sleep(forTimeInterval: 0.130)
                NotesFixture.focusedElementError = nil
            }
        })
        await rejectGap("a different observable field invalidates the request even if the original returns") { _, other in
            NotesFixture.focusedElementError = nil
            Fixture.current = other
        }
        await rejectGap("an AX focus notification for another field invalidates the request during the gap") { _, other in
            controller.handleOracleAX(other.field, kAXFocusedUIElementChangedNotification)
        }
        await rejectGap("an AX value version change during the gap invalidates the pending request") { original, _ in
            original.view.insertText("。", replacementRange: original.selection)
            controller.handleOracleAX(original.field, kAXValueChangedNotification)
        }
        await rejectGap("a contradictory window invalidates the request while the AX field is still missing") { _, _ in
            NotesFixture.windowOverride = AXUIElementCreateApplication(46203)
        }
        await rejectGap("a different AX document during the gap invalidates the request even after restoration",
                        change: { original, _ in original.document = "file:///synthetic/ReusedEditor.note" },
                        restore: { $0.document = "file:///synthetic/RetryOriginal.note" })
        await rejectGap("an AX gap without a Notes document reference cannot authorize recovery",
                        documentMissing: true, change: { _, _ in })
        await rejectGap("AX unsupported focus fails without retrying into a later response") { _, _ in
            NotesFixture.focusedElementError = .attributeUnsupported
            Task { @MainActor in
                await wait(30)
                if NotesFixture.focusedElementError == .attributeUnsupported { NotesFixture.focusedElementError = nil }
            }
        }
        await rejectGap("composition reported during the AX gap prevents later sampling",
                        change: { original, _ in original.markedRange = NSRange(location: 0, length: 1) },
                        restore: { $0.markedRange = NSRange(location: 0, length: 0) })
        await rejectGap("a protected field reported during the AX gap prevents later sampling",
                        change: { original, _ in original.protected = true },
                        restore: { $0.protected = false })
        await rejectGap("a read-only field reported during the AX gap prevents later sampling",
                        change: { original, _ in original.view.isEditable = false },
                        restore: { $0.view.isEditable = true })

        controller.pollNotesFixture()
        let beforeLate = controller.analyses
        NotesFixture.finishInference = {
            NotesFixture.finishInference = nil
            Fixture.current.document = "file:///synthetic/AfterMenuModel.note"
        }
        delegate.menuWillOpen(menu)
        menu.performActionForItem(at: index)
        NotesFixture.focusedElementError = .noValue
        delegate.menuDidClose(menu)
        await wait(85)
        NotesFixture.focusedElementError = nil
        for _ in 0..<140 where NotesFixture.finishInference != nil { await wait(20) }
        await wait(30)
        expect(NotesFixture.finishInference == nil && controller.analyses == beforeLate + 1 &&
               controller.notesFixtureSuggestions.isEmpty && controller.checkReport(for: app).phase != .checked,
               "a real result after AX-focus recovery cannot publish into a different document")
        NotesFixture.finishInference = nil
    }
}
#endif
