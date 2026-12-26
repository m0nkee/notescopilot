import AppKit
import SwiftUI
import ApplicationServices

extension LaunchTests {
    private static func resultScroll(_ window: NSWindow) throws -> ConversationDocumentScroll {
        window.contentView?.layoutSubtreeIfNeeded()
        settle()
        guard let content = window.contentView,
              let scroll = nativeViews(in: content).compactMap({ $0 as? ConversationDocumentScroll }).first else {
            throw FixtureError("Missing results scroll view")
        }
        return scroll
    }

    private static func visibleFields(_ scroll: ConversationDocumentScroll) -> [NSTextField] {
        guard let document = scroll.documentView else { return [] }
        return nativeViews(in: document).compactMap { $0 as? NSTextField }.filter {
            !$0.isHiddenOrHasHiddenAncestor && document.convert($0.bounds, from: $0).intersects(scroll.documentVisibleRect)
        }
    }

    private static func visibleText(_ scroll: ConversationDocumentScroll) -> String {
        visibleFields(scroll).map(\.stringValue).joined(separator: " | ")
    }

    private static func sendWheel(_ units: Int32, in scroll: ConversationDocumentScroll) async throws {
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                  wheel1: units, wheel2: 0, wheel3: 0),
              let wheel = NSEvent(cgEvent: event) else { throw FixtureError("Could not create wheel event") }
        // Deliver locally to AppKit without posting pointer or keyboard events to the desktop.
        scroll.scrollWheel(with: wheel)
        try await Task.sleep(for: .milliseconds(30))
        settle()
    }

    private static func captureFollowUp(_ name: String, window: NSWindow, directory: URL) throws {
        guard let view = window.contentView,
              let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw FixtureError("Snapshot unavailable") }
        view.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: bitmap) }
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw FixtureError("PNG unavailable") }
        try png.write(to: directory.appendingPathComponent(name + ".png"))
    }

    private struct FixtureError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private static func fixtureRequests(_ directory: URL) throws -> [[String: Any]] {
        try String(contentsOf: directory.appendingPathComponent("requests.jsonl"), encoding: .utf8)
            .split(separator: "\n").map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
    }

    static func checkFollowUp(directory: URL) async throws {
        guard let port = ProcessInfo.processInfo.environment["NC_TEST_FOLLOW_UP_PORT"], UInt16(port) != nil else {
            throw FixtureError("Local fixture port is missing")
        }
        let name = "local.notescopilot.follow-up-fixture." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let profile = ModelProfile(name: "合成回环", baseURL: "http://127.0.0.1:\(port)/v1", model: "fixture")
        let language = ProcessInfo.processInfo.environment["NC_FOLLOW_UP_LANGUAGE"] ?? AppLanguage.simplifiedChinese.rawValue
        let values: [String: Any] = [
            ProfileStore.key: try JSONEncoder().encode([profile]), ProfileStore.activeKey: profile.id.uuidString,
            L10n.preferenceKey: language, "nc.continuous": true, "nc.selai.enabled": false,
        ]
        defaults.setVolatileDomain(values, forName: UserDefaults.argumentDomain)
        UserDefaults.standard.setVolatileDomain(values, forName: UserDefaults.argumentDomain)
        ProfileStore.defaults = defaults
        Config.defaults = defaults
        ChatSessionStore.defaults = defaults
        let source = "合成选区：沿海步道，白色灯塔。"
        let element = AXUIElementCreateApplication(getpid())
        let snapshot = NotesBridge.SelectionSnapshot(element: element, range: CFRange(location: 4, length: source.utf16.count),
            text: source, bounds: .zero, noteID: "fixture-note", documentText: "前置： " + source)
        var sourceSnapshot = snapshot
        var writes: [(NSRange, String)] = []
        let bridge = NotesBridge(snapshotReader: { sourceSnapshot }, replacementWriter: { _, range, text, _ in
            writes.append((NSRange(location: range.location, length: range.length), text))
            return nil
        })
        let request = SelectionAIRequest()
        let tools = SelectionAIPanel(request: request, notes: bridge, defaults: defaults, formatTitles: { [] })
        defer { tools.hide() }
        var mounted: SelectionKeyPanel?
        tools.presentOffscreen = { window in
            mounted = window
            window.appearance = NSAppearance(named: .aqua)
            window.setContentSize(NSSize(width: 320, height: 448))
        }
        tools.showLauncher(at: .init(element: element, range: snapshot.range, bounds: nil))
        tools.openTools()
        guard let window = mounted else { throw FixtureError("Writing tools window was not mounted") }
        check(tools.performToolKey("t"), "T uses the actual selection translation action")
        await request.task?.value
        check(tools.result.contains("01 初次翻译"), "initial translation uses the local HTTP configuration")

        func ask(_ question: String, checkComposition: Bool = false) throws {
            guard tools.performToolKey("f"), tools.isComposingFollowUp else { throw FixtureError("F did not open follow-up") }
            settle()
            guard let field = window.instructionField, window.focusInstruction(),
                  let editor = field.currentEditor() as? NSTextView else { throw FixtureError("No native follow-up editor") }
            if checkComposition {
                editor.setMarkedText("拼", selectedRange: NSRange(location: 1, length: 0),
                                     replacementRange: editor.selectedRange())
                _ = field.sendAction(field.action, to: field.target)
                check(editor.hasMarkedText() && tools.isComposingFollowUp && request.task == nil,
                      "Return leaves marked Chinese composition with the native input method")
                editor.unmarkText()
            }
            editor.insertText(question, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            guard field.sendAction(field.action, to: field.target) else { throw FixtureError("Follow-up Return action failed") }
        }

        check(tools.selectReviewMode(.edit), "the current answer still has a native Edit mode")
        guard let editor = window.resultEditor else { throw FixtureError("Result editor missing") }
        let originalAnswer = tools.result
        let edited = originalAnswer + "\n\n我的手改术语 / manual edit"
        editor.insertText("\n\n我的手改术语 / manual edit", replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
        settle()
        check(tools.result == edited, "native editing updates the current draft")
        let questions = ["请问 02 松林方向 · Pine trail", "请问 03 港口观察 · Harbor view", "请问 04 到达灯塔 · Final stop"]
        for (index, question) in questions.enumerated() {
            try ask(question, checkComposition: index == 0)
            await request.task?.value
            check(tools.phase == .review && tools.result.contains(question.replacingOccurrences(of: "请问 ", with: "")),
                  "review returned for \(question)")
        }

        let scroll = try resultScroll(window)
        let end = scroll.documentVisibleRect.minY
        let bottomText = visibleText(scroll)
        print("BOTTOM  offset=\(end) viewport=\(scroll.documentVisibleRect) \(bottomText)")
        check(end > 300 && bottomText.contains("04 到达灯塔") && bottomText.contains("结尾"),
              "default viewport shows the latest answer at the bottom")
        try captureFollowUp("03-四轮-最新", window: window, directory: directory)
        try await sendWheel(650, in: scroll)
        let middle = scroll.documentVisibleRect.minY
        let middleText = visibleText(scroll)
        print("MIDDLE  offset=\(middle) \(middleText)")
        check(middle > 0 && middle < end && (middleText.contains("02 松林") || middleText.contains("03 港口")),
              "a local native wheel event reveals middle turns")
        try captureFollowUp("02-四轮-中段", window: window, directory: directory)
        try await sendWheel(5000, in: scroll)
        let topText = visibleText(scroll)
        print("TOP     offset=\(scroll.documentVisibleRect.minY) \(topText)")
        check(scroll.documentVisibleRect.minY < 1 && topText.contains("01 初次翻译"),
              "another native wheel event reveals the initial response above the follow-ups")
        try captureFollowUp("01-四轮-顶部", window: window, directory: directory)
        let topField = visibleFields(scroll).first { $0.stringValue.contains("01 初次翻译") }
        check(topField?.isSelectable == true, "the original answer has a selectable native text field")
        topField?.selectText(nil)
        let selectedEditor = topField?.currentEditor()
        check(selectedEditor?.selectedRange.length ?? 0 > 0, "selecting an old answer creates a native text selection")
        let latest = nativeViews(in: window.contentView!).compactMap { $0 as? NSButton }
            .first { $0.accessibilityIdentifier() == "conversation.latest" }
        let latestLabel = language == AppLanguage.english.rawValue ? "Back to Latest" : "回到最新"
        check(!tools.conversationScroll.isAtLatest && latest?.title == latestLabel,
              "the localized back-to-latest button is mounted while reading history")
        latest?.performClick(nil)
        try await Task.sleep(for: .milliseconds(30))
        settle()
        let latestOffset = scroll.documentVisibleRect.minY
        print("LATEST  offset=\(latestOffset), expects \(end), atLatest=\(tools.conversationScroll.isAtLatest)")
        check(tools.conversationScroll.isAtLatest && abs(latestOffset - end) < 1,
              "back to latest returns to the previous bottom")
        try await sendWheel(5000, in: scroll)
        try await sendWheel(-5000, in: scroll)
        check(abs(scroll.documentVisibleRect.minY - end) < 1, "a downward wheel event naturally returns to latest")

        try ask("请问 05 慢速 · pending")
        let working = try resultScroll(window)
        try await sendWheel(5000, in: working)
        check(visibleText(working).contains("01 初次翻译"), "historical answers remain readable while waiting")
        tools.stopGeneration()
        try await Task.sleep(for: .milliseconds(1050))
        let stopped = try resultScroll(window)
        check(stopped.documentVisibleRect.minY < 1 && tools.displayEarlierTurns.count == 3 && tools.result.contains("04 到达"),
              "stop preserves the reading position and rejects late results")
        try ask("请问 05 故障 · retry")
        await request.task?.value
        check(tools.displayEarlierTurns.count == 3 && tools.result.contains("04 到达"),
              "failed follow-up keeps the current answer and adds no empty turn")
        check(tools.performToolKey("f") && tools.customInstruction == "请问 05 故障 · retry",
              "F preserves the failed question for retry")
        tools.cancelFollowUp()
        try ask("请问 05 故障 · retry")
        await request.task?.value
        check(tools.displayEarlierTurns.count == 4 && tools.result.contains("05 故障"),
              "retry inserts exactly one successful answer")
        tools.updateResult(tools.result + "\n\n保留这一版 / keep this version")
        check(tools.performToolKey("g"), "G regenerates the current response")
        await request.task?.value
        check(tools.displayEarlierTurns.count == 4 && tools.displayEditedDrafts.last?.contains("保留这一版") == true,
              "regeneration keeps the hand-edited version in the same turn")
        for number in 6...10 {
            try ask("请问 \(number) 延伸问题 · next")
            await request.task?.value
        }
        let selections = try fixtureRequests(directory)
        let firstFollow = selections[1]["messages"] as? [[String: String]] ?? []
        let lastFollow = selections.last?["messages"] as? [[String: String]] ?? []
        check(firstFollow.count == 4 && firstFollow[1]["content"]?.contains(source) == true
              && firstFollow[2]["content"] == edited && firstFollow[3]["content"] == questions[0]
              && selections[1]["stream"] as? Bool == false,
              "the request carries the edited draft, unchanged source wrapping and no duplicate follow-up prompt")
        check(lastFollow.count == 14 && lastFollow.last?["content"] == "请问 10 延伸问题 · next"
              && !lastFollow.contains { $0["content"]?.contains(source) == true }
              && tools.displayEarlierTurns.first?.answer == edited,
              "9 earlier turns remain visible while the wire still truncates to 12 history messages")
        let current = tools.result
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        tools.copy(original: false, to: board)
        check(board.string(forType: .string) == current && writes.isEmpty, "copy result only copies the current answer")
        tools.writeResult(append: false)
        check(writes.count == 1 && writes.first?.0 == NSRange(location: 4, length: source.utf16.count)
              && writes.first?.1 == current, "writeback uses the bound source range and only the current draft")
        sourceSnapshot = NotesBridge.SelectionSnapshot(element: element, range: CFRange(location: 0, length: source.utf16.count),
            text: source, bounds: .zero, noteID: "fixture-new-note", documentText: source)
        tools.showLauncher(at: .init(element: element, range: sourceSnapshot.range, bounds: nil))
        tools.openTools()
        tools.run(selectionQuickActions.first { $0.shortcut == "r" }!)
        await request.task?.value
        check(tools.displayEarlierTurns.isEmpty && tools.displayQuestion == nil && tools.displayEditedDrafts.isEmpty,
              "a new selection and tool open a clean result session")
        sourceSnapshot = snapshot
        let staleResult = tools.result
        tools.writeResult(append: false)
        check(writes.count == 1 && tools.staleSelection && tools.result == staleResult,
              "a changed Notes snapshot rejects writeback and preserves the reviewed text")
        tools.openStandaloneInstruction()
        tools.customInstruction = "独立指令 / Standalone"
        tools.runCustom()
        await request.task?.value
        try ask("请问 独立追问 / Standalone follow-up")
        await request.task?.value
        check(tools.displayEarlierTurns.count == 1 && tools.displayEarlierTurns.first?.answer.contains("Standalone") == true,
              "the independent instruction entry uses the same scrollable history")
        tools.openChromeField("合成浏览器选区", selected: true, canUseSource: { true },
                              submit: { _, _, _ in false }, sourceLost: { [weak tools] in
            _ = tools?.keepEditedBrowserReview()
        }, cancel: {})
        tools.run(selectionQuickActions.first { $0.shortcut == "r" }!)
        await request.task?.value
        try ask("请问 浏览器追问 / Browser follow-up")
        await request.task?.value
        let browserDraft = tools.result + "\n\n浏览器手改 / Browser edit"
        tools.updateResult(browserDraft)
        tools.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: window))
        check(tools.isDetachedBrowserReview && tools.result == browserDraft && tools.displayEarlierTurns.isEmpty
              && !tools.canWrite && !tools.canFollowUp,
              "browser focus loss keeps the edited result for copying and clears the detached conversation")
        tools.hide()
        check(tools.displayEarlierTurns.isEmpty && tools.result.isEmpty, "closing frees writing-tool history")
        try await checkMainFollowUp(directory: directory)
    }

    private static func checkMainFollowUp(directory: URL) async throws {
        let engine = ChatEngine()
        engine.beginSession()
        engine.setContext("合成的主面板上下文", source: "手动输入", noteID: "fixture-main")
        let image = NSImage(size: NSSize(width: 12, height: 12), flipped: false) {
            NSColor.blue.setFill()
            NSBezierPath(rect: $0).fill()
            return true
        }
        check(engine.addImage(image), "a synthetic image is attached to the first main-panel turn")
        let mainStart = try fixtureRequests(directory).count
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 660),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = NSHostingView(rootView: PanelView(engine: engine, notesAccessIssueProvider: { nil })
            .background(Color(nsColor: .windowBackgroundColor)))
        defer { window.close() }
        func waitFor(_ condition: () -> Bool) async {
            for _ in 0..<300 {
                if condition() { return }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        for number in 1...3 {
            engine.run(prompt: "主面板 \(number) / Main \(number)")
            await waitFor { !engine.busy }
        }
        engine.run(prompt: "主面板 4 慢速 / Main 4")
        await waitFor { engine.output.contains("Main 4") }
        let scroll = try resultScroll(window)
        try await sendWheel(5000, in: scroll)
        let start = scroll.documentVisibleRect.minY
        let firstText = visibleText(scroll)
        check(engine.busy && start < 1 && firstText.contains("Main 1"),
              "during actual SSE streaming, the native main-panel scroll shows the first answer")
        window.setContentSize(NSSize(width: 548, height: 688))
        await waitFor { !engine.busy }
        settle()
        check(scroll.documentVisibleRect.minY < 1 && visibleText(scroll).contains("Main 1")
              && engine.completedDisplayTurns.count == 4,
              "stream fragments, completion and viewport resize preserve the reading position and one turn per request")
        try captureFollowUp("04-主面板-流后仍在顶部", window: window, directory: directory)
        try await sendWheel(-5000, in: scroll)
        let mainLatest = visibleText(scroll)
        print("MAIN    offset=\(scroll.documentVisibleRect.minY) \(mainLatest)")
        check(mainLatest.contains("Main 4") && mainLatest.contains("结尾"), "main panel scrolls back to the latest answer")
        for number in 5...9 {
            engine.run(prompt: "主面板 \(number) / Main \(number)")
            await waitFor { !engine.busy }
        }
        let requests = try fixtureRequests(directory)
        let firstMainWire = requests[mainStart]["messages"] as? [[String: Any]] ?? []
        let firstMainParts = firstMainWire.last?["content"] as? [[String: Any]] ?? []
        let secondMainWire = requests[mainStart + 1]["messages"] as? [[String: String]] ?? []
        let wire = requests.last?["messages"] as? [[String: String]] ?? []
        check(firstMainParts.compactMap { $0["type"] as? String } == ["text", "image_url"]
              && secondMainWire.count == 4 && engine.images.isEmpty,
              "the first request attaches the image and the next request carries only the existing text history")
        check(wire.count == 14 && wire.last?["content"]?.hasSuffix("Main 9") == true
              && !wire.contains { $0["content"]?.contains("Main 1") == true }
              && engine.completedDisplayTurns.count == 9 && engine.resultToWrite == engine.output,
              "main panel keeps all display turns but sends only six prior context turns and writes only output")
        engine.setContext("同一笔记的新选区", source: "选中文本", noteID: "fixture-main")
        check(engine.completedDisplayTurns.isEmpty && engine.history.count == 18,
              "a new selection in the same note clears display history without changing model context rules")
        engine.stop()
        engine.setContext("不同文稿", source: "手动输入", noteID: "fixture-next")
        settle()
        check(engine.completedDisplayTurns.isEmpty && engine.history.isEmpty && !visibleText(scroll).contains("Main 1"),
              "changing the main-panel source clears both the inline display and existing model session")
    }
}
