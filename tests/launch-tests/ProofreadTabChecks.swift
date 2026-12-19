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

        func tab(_ down: Bool, repeatKey: Bool = false, pid: Int64 = 101) -> CGEvent {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: 48, keyDown: down)!
            event.flags = []
            event.setIntegerValueField(.keyboardEventAutorepeat, value: repeatKey ? 1 : 0)
            event.setIntegerValueField(.eventTargetUnixProcessID, value: pid)
            return event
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
            var selectionRequests = 0, restoreRequests = 0, productWrites = 0, hostTabs = 0, transactions = 0
            var disposition = ProofreadTabWrite.Disposition.pass
            listener.proofreadTabTestRoute = { event in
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
            let up = deliver(tab(false, pid: passes ? 101 : 202), to: otherEditor)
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
                editor.setSelectedRange(caret)
                let recovery = deliver(tab(true), to: editor)
                _ = deliver(tab(false), to: editor)
                check(!recovery && editor.string == source + "\t" && hostTabs == 1,
                      "after manually placing the caret, a fresh native Tab preserves the source")
            }
        }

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
