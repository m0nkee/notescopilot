import AppKit

extension LaunchTests {
    static func checkProofreadTab() async {
        let source = "审批留成需要重新确认。"
        let caret = NSRange(location: source.utf16.count, length: 0)
        let target = NSRange(location: 2, length: 2)
        let movedSelection = NSRange(location: 6, length: 2)
        let style: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 13), .foregroundColor: NSColor.systemBlue]
        let original = NSMutableAttributedString(string: source, attributes: [.font: NSFont.systemFont(ofSize: 13)])
        original.addAttributes(style, range: target)
        let editor = NSTextView(frame: CGRect(x: 0, y: 0, width: 420, height: 80))
        let otherEditor = NSTextView(frame: editor.frame)
        editor.isRichText = true
        otherEditor.isRichText = true
        let app = NSRunningApplication.current
        let window = AXUIElementCreateApplication(100)
        let host = ProofreadHost(app: app, field: AXUIElementCreateApplication(101), window: window,
                                 page: nil, document: nil, scope: "com.apple.TextEdit")
        let sample = ProofreadTextSample(cursor: caret.location, length: caret.location, offset: 0,
                                         text: source, selectionLength: 0)
        func pendingSelection() -> ProofreadTabSelection {
            ProofreadTabSelection(host: host, sample: sample, target: CFRange(location: target.location, length: target.length),
                                  inputSource: "synthetic", anchor: .zero)
        }

        func key(_ down: Bool, repeatKey: Bool = false, pid: Int64 = 0, code: CGKeyCode = 48,
                 flags: CGEventFlags = []) -> CGEvent {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)!
            event.flags = flags
            event.setIntegerValueField(.keyboardEventAutorepeat, value: repeatKey ? 1 : 0)
            event.setIntegerValueField(.eventTargetUnixProcessID, value: pid)
            return event
        }
        func tab(_ down: Bool, repeatKey: Bool = false, pid: Int64 = 0) -> CGEvent {
            key(down, repeatKey: repeatKey, pid: pid)
        }

        let noSuggestion = KeywordListener()
        editor.textStorage?.setAttributedString(original)
        editor.setSelectedRange(caret)
        var nativeTabs = 0
        for event in [tab(true), tab(true, repeatKey: true), tab(false)] {
            if !noSuggestion.handleTestEvent(event), event.type == .keyDown {
                nativeTabs += 1
                editor.insertTab(nil)
            }
        }
        check(nativeTabs == 2 && editor.string == source + "\t\t",
              "without a suggestion, both the original and repeat Tab reach the native editor")

        for scenario in ["restored", "no AX request", "layout changed", "input source changed", "candidate appeared",
                         "focus lost", "read failed", "restore timed out", "selection moved", "selection arrived late",
                         "acknowledged selection arrived late",
                         "valid hover replacement", "write acknowledgment lost"] {
            editor.textStorage?.setAttributedString(original)
            editor.setSelectedRange(caret)
            otherEditor.string = "其他宿主"
            otherEditor.setSelectedRange(NSRange(location: 1, length: 2))
            let beforeOther = NSAttributedString(attributedString: otherEditor.attributedString())
            let beforeOtherSelection = otherEditor.selectedRange()
            let listener = KeywordListener()
            let controller = LiveProofreadController()
            listener.proofreadTestController = controller
            controller.tabRecoveryFixture = .init(app: app, focus: { host.editorFocus }, documentMatches: { true },
                range: { editor.selectedRange() }, selectedText: { (editor.string as NSString).substring(with: editor.selectedRange()) },
                restore: { _ in .notDispatched }, hint: {})
            var selectionRequests = 0, restoreRequests = 0, productWrites = 0, hostTabs = 0, transactions = 0
            var disposition = ProofreadTabWrite.Disposition.pass
            controller.tabAttemptFixture = { event in
                guard ProofreadConfirmation.isPlainTab(event), transactions == 0 else { return false }
                transactions += 1
                disposition = ProofreadTabWrite.run {
                    guard scenario != "no AX request" else { return .notDispatched }
                    selectionRequests += 1
                    if scenario == "selection arrived late" { return .unconfirmed }
                    if scenario == "acknowledged selection arrived late" { return .acknowledged }
                    editor.setSelectedRange(target)
                    return .acknowledged
                } ready: {
                    switch scenario {
                    case "valid hover replacement", "write acknowledgment lost": return .verified
                    case "selection moved": editor.setSelectedRange(movedSelection); return .changed
                    case "focus lost", "input source changed", "candidate appeared": return .changed
                    default: return .unavailable
                    }
                } resolveWithoutWrite: { _ in
                    switch scenario {
                    case "restored":
                        restoreRequests += 1
                        editor.setSelectedRange(caret)
                        return .restored
                    case "restore timed out":
                        restoreRequests += 1
                        return .unresolved
                    default: return .unresolved
                    }
                } write: {
                    productWrites += 1
                    editor.insertText(NSAttributedString(string: "流程", attributes: style), replacementRange: editor.selectedRange())
                    editor.setSelectedRange(caret)
                    return scenario != "write acknowledgment lost"
                }
                if disposition == .selectionUncertain { controller.rememberTabSelection(pendingSelection()) }
                return disposition.consumesOriginalPress
            }

            func deliver(_ event: CGEvent, to host: NSTextView) -> Bool {
                let consumed = listener.handleTestEvent(event)
                if !consumed, event.type == .keyDown {
                    hostTabs += 1
                    host.insertTab(nil)
                }
                return consumed
            }
            let down = deliver(tab(true), to: scenario == "focus lost" ? otherEditor : editor)
            if scenario.hasSuffix("selection arrived late") { editor.setSelectedRange(target) }
            let passes = scenario == "restored" || scenario == "no AX request"
            let writes = scenario == "valid hover replacement" || scenario == "write acknowledgment lost"
            let repeatConsumed = passes ? false : deliver(tab(true, repeatKey: true, pid: 202), to: otherEditor)
            let up = deliver(tab(false, pid: passes ? 0 : 202), to: otherEditor)
            let final = NSAttributedString(attributedString: editor.attributedString())
            let expected = NSMutableAttributedString(attributedString: original)
            if writes { expected.replaceCharacters(in: target, with: NSAttributedString(string: "流程", attributes: style)) }
            let expectedSelection = scenario == "selection moved" ? movedSelection : (passes || writes ? caret : target)
            let stylesOK = passes ? final.attributedSubstring(from: NSRange(location: 0, length: caret.location)).isEqual(to: original)
                                  : final.isEqual(to: expected)
            let otherOK = otherEditor.attributedString().isEqual(to: beforeOther) && otherEditor.selectedRange() == beforeOtherSelection
            let freshPress = listener.handleTestEvent(tab(true, pid: 202))
            let freshRelease = listener.handleTestEvent(tab(false, pid: 202))
            print("TAB \(scenario) disposition=\(disposition) consumed=\(down)/\(repeatConsumed)/\(up) " +
                  "original=\(String(reflecting: source)) actual=\(String(reflecting: final.string)) " +
                  "selection=\(editor.selectedRange()) styles=\(stylesOK) other=\(otherOK) " +
                  "requests=\(selectionRequests)/\(restoreRequests) writes=\(productWrites) native-tabs=\(hostTabs)")
            check(down == !passes && repeatConsumed == !passes && up == !passes && !freshPress && !freshRelease &&
                  final.string == expected.string + (passes ? "\t" : "") && stylesOK && otherOK &&
                  editor.selectedRange() == (passes ? NSRange(location: caret.location + 1, length: 0) : expectedSelection) &&
                  productWrites == (writes ? 1 : 0) && hostTabs == (passes ? 1 : 0) && transactions == 1 &&
                  selectionRequests == (scenario == "no AX request" ? 0 : 1) &&
                  restoreRequests == (["restored", "restore timed out"].contains(scenario) ? 1 : 0),
                  "proofread Tab keeps the press and the host in sync after \(scenario)")
            if scenario == "layout changed", down {
                let residual = editor.selectedRange()
                let beforeFresh = editor.string
                let freshDown = deliver(tab(true), to: editor)
                let freshUp = deliver(tab(false), to: editor)
                print("FRESH-TAB before=\(String(reflecting: beforeFresh)) residual=\(residual) " +
                      "consumed=\(freshDown)/\(freshUp) after=\(String(reflecting: editor.string))")
                check(freshDown && freshUp && editor.attributedString().isEqual(to: original),
                      "a new Tab must preserve the original rich text while product selection remains")
                editor.textStorage?.setAttributedString(final)
                hostTabs = 0
                editor.setSelectedRange(caret)
                let recovery = deliver(tab(true), to: editor)
                _ = deliver(tab(false), to: editor)
                check(!recovery && editor.string == source + "\t" && hostTabs == 1,
                      "after manually placing the caret, a fresh native Tab preserves the source")
            }
            controller.tabAttemptFixture = nil
        }

        // Inject AX I/O only. The same listener, controller, recovery proof
        // and press handling run here as on the product's real event path.
        let listenerRecovery = KeywordListener()
        let controller = LiveProofreadController()
        listenerRecovery.proofreadTestController = controller
        let otherHost = ProofreadEditorFocus(app: app, field: AXUIElementCreateApplication(102), window: window, page: nil)
        let otherWindow = ProofreadEditorFocus(app: app, field: host.field, window: AXUIElementCreateApplication(103), page: nil)
        var focus: ProofreadEditorFocus? = host.editorFocus
        var layoutAndCompositionOK = true, documentMatch: Bool? = true, canReadRange = true
        var restoreAcknowledged = true, restoreApplies = true
        var staleSelectedText: String?
        var restoreAttempts = 0, hints = 0
        func selectedText() -> String {
            staleSelectedText ?? (editor.string as NSString).substring(with: editor.selectedRange())
        }
        controller.tabRecoveryFixture = .init(app: app, focus: { focus }, documentMatches: { documentMatch },
            range: { canReadRange ? editor.selectedRange() : nil }, selectedText: selectedText, restore: { pending in
                pending.restoreCaret(using: .init(bound: { host.editorFocus.same(as: focus) && documentMatch == true },
                    committed: { layoutAndCompositionOK }, range: { canReadRange ? editor.selectedRange() : nil },
                    text: { editor.string },
                    selectedText: selectedText, submit: {
                        restoreAttempts += 1
                        if restoreApplies { editor.setSelectedRange(pending.caret) }
                        return restoreAcknowledged
                    }))
            }, hint: { hints += 1 }, position: { Int($0.x) })
        @discardableResult
        func newPress(_ editor: NSTextView, repeatKey: Bool = false, pid: Int64 = 0, navigation: (() -> Void)? = nil)
            -> [Bool] {
            func deliver(_ event: CGEvent) -> Bool {
                let blocked = listenerRecovery.handleTestEvent(event)
                if !blocked, event.type == .keyDown {
                    if let navigation { navigation() } else { editor.insertTab(nil) }
                }
                return blocked
            }
            let down = deliver(tab(true, pid: pid))
            let held = repeatKey ? [deliver(tab(true, repeatKey: true, pid: pid))] : []
            return [down] + held + [deliver(tab(false, pid: pid))]
        }
        @discardableResult
        func arm(_ range: NSRange, acknowledgedSelection: Bool = false, restoredCaret: Bool = false) -> ProofreadTabSelection {
            editor.textStorage?.setAttributedString(original)
            editor.setSelectedRange(range)
            var pending = pendingSelection()
            pending.selectionAcknowledged = acknowledgedSelection
            pending.caretRestored = restoredCaret
            pending.sawTarget = acknowledgedSelection
            pending.mayRestore = !restoredCaret
            controller.rememberTabSelection(pending)
            return pending
        }
        func click(_ range: NSRange, count: Int64 = 1) {
            let point = CGPoint(x: range.location, y: 0)
            let event = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left)!
            event.setIntegerValueField(.mouseEventClickState, value: count)
            if !listenerRecovery.handleTestEvent(event) { editor.setSelectedRange(range) }
        }
        func drag(_ range: NSRange, end: Int) {
            click(NSRange(location: range.location, length: 0))
            let point = CGPoint(x: end, y: 0)
            let motion = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: point, mouseButton: .left)!
            if !listenerRecovery.handleTestEvent(motion) { editor.setSelectedRange(range) }
            let release = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)!
            _ = listenerRecovery.handleTestEvent(release)
        }
        func expectLateSelectionProtected(_ name: String) {
            editor.setSelectedRange(target)
            let before = NSAttributedString(attributedString: editor.attributedString())
            let events = newPress(editor, repeatKey: true)
            let preserved = editor.attributedString().isEqual(to: before)
            print("LATE-TAB \(name) before=\(String(reflecting: before.string)) events=\(events) " +
                  "after=\(String(reflecting: editor.string)) styles=\(preserved)")
            check(events == [true, true, true] && preserved, "late AX selection after \(name) cannot replace source text")
        }
        arm(caret)
        let atOldCaret = newPress(editor)
        editor.setSelectedRange(target)
        let late = newPress(editor, repeatKey: true)
        print("TAB-RECOVERY old-caret=\(atOldCaret) late=\(late) restores=\(restoreAttempts) " +
              "after=\(String(reflecting: editor.string)) selection=\(editor.selectedRange())")
        check(atOldCaret == [true, true] && late == [false, false, false] && restoreAttempts == 1 &&
              editor.string == source + "\t\t" &&
              editor.attributedString().attributedSubstring(from: NSRange(location: 0, length: original.length)).isEqual(to: original),
              "old caret does not discharge a delayed select and verified rollback restores native press, repeat and release")
        expectLateSelectionProtected("verified rollback and native Tab")

        arm(caret, acknowledgedSelection: true, restoredCaret: true)
        check(newPress(editor) == [false, false] && editor.string == source + "\t", "a verified original restore still permits native Tab")
        expectLateSelectionProtected("an acknowledged synchronous restore")

        arm(caret)
        click(caret)
        check(newPress(editor) == [false, false] && editor.string == source + "\t", "a user click at the original caret permits native Tab")
        expectLateSelectionProtected("the user's click and native Tab")

        arm(target, acknowledgedSelection: true)
        click(NSRange(location: target.location, length: 0))
        click(target, count: 2)
        check(newPress(editor) == [false, false] && editor.string == "审批\t需要重新确认。" && restoreAttempts == 1,
              "a selection gesture after repositioning can retake the observed product range")

        arm(target, acknowledgedSelection: true)
        click(NSRange(location: target.location, length: 0))
        for length in 1...target.length {
            let shiftRight = key(true, code: 124, flags: .maskShift)
            if !listenerRecovery.handleTestEvent(shiftRight) {
                editor.setSelectedRange(NSRange(location: target.location, length: length))
            }
            _ = listenerRecovery.handleTestEvent(key(false, code: 124, flags: .maskShift))
        }
        check(newPress(editor) == [false, false] && editor.string == "审批\t需要重新确认。",
              "explicit keyboard extension of the selection permits the next native Tab")

        arm(target, acknowledgedSelection: true)
        let movedCaret = NSRange(location: target.location, length: 0)
        click(movedCaret)
        click(movedCaret)
        expectLateSelectionProtected("two plain clicks that do not show intentional reselection")

        arm(target, acknowledgedSelection: true)
        drag(target, end: NSMaxRange(target))
        check(newPress(editor) == [false, false] && editor.string == "审批\t需要重新确认。",
              "drag endpoints in the original field can prove that the user selected the guarded span")

        arm(target, acknowledgedSelection: true)
        drag(target, end: NSMaxRange(target) + 1)
        expectLateSelectionProtected("a drag ending outside the observed selection")

        let resumedSelection = arm(target)
        controller.releaseTabSelection(resumedSelection)
        check(newPress(editor) == [false, false] && editor.string == "审批\t需要重新确认。",
              "explicit takeover allows native Tab on the current known selection")
        expectLateSelectionProtected("explicit takeover and a native Tab at the guarded span")

        arm(target, acknowledgedSelection: true)
        focus = otherWindow
        otherEditor.textStorage?.setAttributedString(original)
        otherEditor.setSelectedRange(target)
        let differentWindow = newPress(otherEditor)
        focus = host.editorFocus
        let returnedToWindow = newPress(editor)
        check(differentWindow == [false, false] && otherEditor.string == "审批\t需要重新确认。" &&
              returnedToWindow == [true, true] && editor.attributedString().isEqual(to: original),
              "even an identical field identity in another window receives its own native Tab")

        arm(target)
        layoutAndCompositionOK = false
        controller.expireTabFixture()
        let rapid = (0..<4).map { _ in newPress(editor, repeatKey: true) }
        try? await Task.sleep(nanoseconds: 5_100_000_000)
        let spaced = newPress(editor)
        print("TAB-RECOVERY rapid=\(rapid) spaced=\(spaced) hints=\(hints) selection=\(editor.selectedRange()) " +
              "after=\(String(reflecting: editor.string))")
        check(rapid.allSatisfy { $0 == [true, true, true] } && spaced == [true, true] && hints >= 5 &&
              restoreAttempts == 1 && editor.attributedString().isEqual(to: original),
              "IME or changed layout keeps exact-target protection across rapid and spaced physical presses")
        focus = otherHost
        otherEditor.textStorage?.setAttributedString(original)
        otherEditor.setSelectedRange(caret)
        let other = newPress(otherEditor)
        focus = host.editorFocus
        layoutAndCompositionOK = true
        let back = newPress(editor)
        check(other == [false, false] && otherEditor.string == source + "\t" && back == [true, true] &&
              restoreAttempts == 1 && editor.attributedString().isEqual(to: original),
              "same text in another field gets native Tab and returning protects the original without a late restore")
        focus = otherHost
        let repeatStartedElsewhere = listenerRecovery.handleTestEvent(tab(true))
        if !repeatStartedElsewhere { otherEditor.insertTab(nil) }
        focus = host.editorFocus
        let repeatReturned = listenerRecovery.handleTestEvent(tab(true, repeatKey: true))
        if !repeatReturned { editor.insertTab(nil) }
        let repeatReleased = listenerRecovery.handleTestEvent(tab(false))
        check(!repeatStartedElsewhere && repeatReturned && repeatReleased && editor.attributedString().isEqual(to: original),
              "an unconsumed Tab started elsewhere cannot auto-repeat over the original residual selection")

        focus = nil
        var navigation = 0
        let away = newPress(otherEditor, pid: 202, navigation: { navigation += 1 })
        focus = host.editorFocus
        canReadRange = false
        let unreadable = newPress(editor)
        canReadRange = true
        editor.setSelectedRange(NSRange(location: 4, length: 0))
        let moved = newPress(editor)
        check(away == [false, false] && navigation == 1 && unreadable == [true, true] && moved == [false, false] &&
              editor.string == "审批留成\t需要重新确认。" && restoreAttempts == 1,
              "other process navigation passes, AX range failure stays scoped, and moving the caret restores native Tab")

        let manual = arm(target)
        canReadRange = false
        focus = otherHost
        controller.releaseTabSelection(manual)
        focus = host.editorFocus
        let stillGuarded = newPress(editor)
        editor.setSelectedRange(movedSelection)
        controller.releaseTabSelection(manual)
        canReadRange = true
        let takenOver = newPress(editor)
        check(stillGuarded == [true, true] && takenOver == [false, false] && editor.string == "审批留成需要\t确认。",
              "explicit takeover requires the original field and permits native input on the user's selection")

        arm(target)
        restoreAcknowledged = false
        restoreApplies = false
        let beforeTimeout = restoreAttempts
        let timedOut = newPress(editor)
        let retriedPress = newPress(editor)
        check(timedOut == [true, true] && retriedPress == [true, true] && restoreAttempts == beforeTimeout + 1 &&
              editor.attributedString().isEqual(to: original), "AX restore timeout sends only one caret request and protects later presses")
        editor.setSelectedRange(caret)
        staleSelectedText = "留成"
        let contradictoryCaret = newPress(editor)
        staleSelectedText = nil
        let afterTimeout = newPress(editor)
        check(contradictoryCaret == [true, true] && afterTimeout == [false, false] && editor.string == source + "\t",
              "range and selected-text readback must agree before releasing protection after an AX restore timeout")
        restoreAcknowledged = true
        restoreApplies = true

        arm(target)
        documentMatch = false
        var differentDocument = 0
        _ = newPress(otherEditor, navigation: { differentDocument += 1 })
        documentMatch = true
        let afterDocument = newPress(editor)
        check(differentDocument == 1 && afterDocument == [true, true] && editor.attributedString().isEqual(to: original),
              "another document passes Tab and cannot authorize a restore when the original target returns")

        arm(target)
        editor.textStorage?.replaceCharacters(in: NSRange(location: 5, length: 1), with: "得")
        editor.setSelectedRange(target)
        let changedText = editor.string
        let attemptsBeforeChange = restoreAttempts
        check(newPress(editor) == [true, true] && restoreAttempts == attemptsBeforeChange && editor.string == changedText,
              "matching binding and range cannot authorize caret restoration over changed source")

        func nativeEdit(_ action: String) -> (restored: Bool, consumed: Bool) {
            let event = key(true, code: action == "delete" ? 51 : action == "paste" ? 9 : 0,
                            flags: action == "paste" ? .maskCommand : [])
            let consumed = listenerRecovery.handleTestEvent(event)
            let restored = editor.selectedRange() == caret
            if !consumed {
                switch action {
                case "delete": editor.deleteBackward(nil)
                case "paste":
                    let board = NSPasteboard(name: .init("local.notescopilot.tab-fixture.\(UUID().uuidString)"))
                    board.declareTypes([.string], owner: nil)
                    board.setString("贴", forType: .string)
                    _ = editor.readSelection(from: board, type: .string)
                    board.releaseGlobally()
                default: editor.insertText("字", replacementRange: editor.selectedRange())
                }
            }
            return (restored, consumed)
        }
        for action in ["type", "delete", "paste"] {
            arm(target)
            let (restored, consumed) = nativeEdit(action)
            let expected = action == "delete" ? String(source.dropLast()) : source + (action == "paste" ? "贴" : "字")
            print("TAB-NATIVE \(action) restored=\(restored) consumed=\(consumed) after=\(String(reflecting: editor.string))")
            check(!consumed && restored && editor.string == expected, "owned residual is removed before native \(action)")
        }

        for action in ["type", "delete", "paste"] {
            arm(target)
            controller.relinquishTabRestoration()
            let (restored, consumed) = nativeEdit(action)
            print("TAB-UNVERIFIED \(action) restored=\(restored) consumed=\(consumed) after=\(String(reflecting: editor.string))")
            check(!consumed && !restored, "when ownership is lost, \(action) still belongs to the native editor")
        }

        arm(target)
        controller.relinquishTabRestoration()
        controller.stop()
        let afterStop = newPress(editor)
        editor.setSelectedRange(movedSelection)
        let deliberate = newPress(editor)
        check(afterStop == [true, true] && deliberate == [false, false] && editor.string == "审批留成需要\t确认。",
              "teardown preserves a scoped claim and verified reselection clears it even without a suggestion")

        // The AppKit responder receives two distinct, eligible replacements,
        // and the product's selection-write transaction reverses each once.
        let initial = NSAttributedString(string: "审批留成。决策意建。", attributes: style)
        editor.textStorage?.setAttributedString(initial)
        let end = NSRange(location: initial.length, length: 0)
        editor.setSelectedRange(end)
        let listener = KeywordListener()
        let edits = [(NSRange(location: 2, length: 2), "留成", "流程"),
                     (NSRange(location: 7, length: 2), "意建", "意见")]
        var snapshots: [NSAttributedString] = [initial]
        var writes = 0, undoWrites = 0
        for (range, _, replacement) in edits {
            listener.proofreadTabTestRoute = { event in
                guard ProofreadConfirmation.isPlainTab(event) else { return false }
                return ProofreadTabWrite.run {
                    editor.setSelectedRange(range); return .acknowledged
                } ready: {
                    editor.selectedRange() == range ? .verified : .changed
                } resolveWithoutWrite: { _ in .unresolved } write: {
                    writes += 1
                    editor.insertText(NSAttributedString(string: replacement, attributes: style), replacementRange: range)
                    editor.setSelectedRange(end)
                    return true
                }.consumesOriginalPress
            }
            check(listener.handleTestEvent(tab(true)) && listener.handleTestEvent(tab(false)),
                  "each eligible Tab consumes down and up and prepares one host replacement")
            snapshots.append(NSAttributedString(attributedString: editor.attributedString()))
        }
        check(writes == 2 && editor.string == "审批流程。决策意见。" && editor.selectedRange() == end,
              "two eligible presses make exactly two styled replacements")
        for ((range, old, replacement), expected) in zip(edits.reversed(), snapshots.dropLast().reversed()) {
            let result = await ProofreadSelectionWrite.run(attempts: 1, select: {
                guard editor.selectedRange() == end, (editor.string as NSString).substring(with: range) == replacement else { return false }
                editor.setSelectedRange(range)
                return true
            }, read: {
                editor.selectedRange() == range ? .target : .changed
            }, wait: {}, restoreIfOwned: {}) { willDispatch in
                willDispatch()
                undoWrites += 1
                editor.insertText(NSAttributedString(string: old, attributes: style), replacementRange: range)
                editor.setSelectedRange(end)
                return editor.attributedString().isEqual(to: expected)
            }
            print("TAB undo=\(undoWrites) result=\(result) actual=\(String(reflecting: editor.string)) selection=\(editor.selectedRange())")
            check(result == .verified && editor.attributedString().isEqual(to: expected) && editor.selectedRange() == end,
                  "successive correction undo preserves the prior text, style and caret")
        }
        check(undoWrites == 2 && editor.attributedString().isEqual(to: initial),
              "two correction undo actions exactly restore the original rich text")
    }
}
