import AppKit

extension LaunchTests {
    static func checkProofreadTab() async {
        let listener = KeywordListener()
        for (code, flags) in [(CGKeyCode(48), CGEventFlags()), (48, .maskShift), (7, []), (51, [])] {
            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)!
                event.flags = flags
                check(!listener.handleTestEvent(event), "An unarmed listener passes native Tab, typing and deletion")
            }
        }
        let source = "审批留成需要重新确认。"
        let caret = CFRange(location: source.utf16.count, length: 0)
        let target = CFRange(location: 2, length: 2)
        check(ResultWriteAction.insert.inPlaceRange(at: caret, in: source)?.location == caret.location,
              "Insert uses the original caret")
        check(ResultWriteAction.insert.inPlaceRange(at: target, in: source) == nil,
              "Insert cannot move off a nonempty selection")
        check(ResultWriteAction.replace.inPlaceRange(at: target, explicitAnchor: target, in: source)?.length == 2,
              "Replace uses the already selected target")
        check(ResultWriteAction.replace.inPlaceRange(at: caret, explicitAnchor: target, in: source) == nil,
              "An anchor cannot authorize moving the host selection")
    }
}
