import AppKit

extension LaunchTests {
    static func nativeViews(in root: NSView) -> [NSView] {
        [root] + root.subviews.flatMap { nativeViews(in: $0) }
    }

    static func chooseReviewMode(_ label: String, key: String, in window: NSWindow) -> Bool {
        settle()
        let caption = L10n.format("%@ (%@)", L10n.text(label), key)
        guard let root = window.contentView,
              let control = nativeViews(in: root).compactMap({ $0 as? NSSegmentedControl }).first,
              let index = (0..<control.segmentCount).first(where: { control.label(forSegment: $0) == caption })
        else { return false }
        control.selectedSegment = index
        let sent = control.sendAction(control.action, to: control.target)
        settle()
        return sent
    }

    /// Exercise the real window content, controls and request history with a synthetic Notes target.
    static func checkResultPreview() async throws {
        let markdown = """
            # 会议速记
            ## 本周安排
            - **周三**发布 *初稿*，保留 `v1_0`。
            - 查看[校对说明](https://example.invalid/notes)。

            > 定稿前请复核。

            ```swift
            let label = "**保留标记** <b>中文</b>"
            ```

            | 项目 | 状态 |
            | --- | :---: |
            | 译文 | 已校对 |
            """
        let plain = "  中文 &amp; #标签 2 * 3 = 6\n\n\n  file_name \\[草稿] <示例>\n" + String(repeating: "这是需要换行的长段落。", count: 60)
        let edited = "## 手改标题\n\n**周四**发布，保留 `v1_1`。\n"
        let selection = "请整理本周安排。"
        let snapshot = NotesBridge.SelectionSnapshot(element: AXUIElementCreateApplication(12345),
            range: CFRange(location: 0, length: selection.utf16.count), text: selection,
            bounds: .zero, noteID: "result-preview-fixture", documentText: selection)
        var written = "", writtenHTML: String?
        var writtenRange: CFRange?
        let notes = NotesBridge(snapshotReader: { snapshot }, replacementWriter: { _, range, text, html in
            writtenRange = range; written = text; writtenHTML = html
            return nil
        })
        var response = markdown
        var holdResponse = false
        var pendingResponse: CheckedContinuation<String, Never>?
        var calls: [(prompt: String, context: String, history: [ChatMessageRecord])] = []
        let request = SelectionAIRequest(conversationCompletion: { prompt, context, history in
            calls.append((prompt, context, history))
            if holdResponse {
                return await withCheckedContinuation { pendingResponse = $0 }
            }
            return response
        })
        let panel = SelectionAIPanel(request: request, notes: notes, formatTitles: { [] })
        var window: SelectionKeyPanel!
        panel.presentOffscreen = { window = $0; window.contentView?.layoutSubtreeIfNeeded() }
        let board = NSPasteboard.withUniqueName()
        defer {
            pendingResponse?.resume(returning: "cleaning up")
            panel.hide()
            board.releaseGlobally()
        }

        func key(_ letter: String) -> Bool { window.performToolKey?(letter) == true }
        func previewText() -> [String] {
            settle()
            return nativeViews(in: window.contentView!).compactMap { ($0 as? NSTextField)?.stringValue }
        }
        func editDraft(capture: Bool = false) throws {
            guard chooseReviewMode("Edit", key: "E", in: window), panel.reviewMode == .edit,
                  let editor = nativeViews(in: window.contentView!).compactMap({ $0 as? NSTextView }).first(where: \.isEditable)
            else { throw NSError(domain: "ResultPreview", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not enter the result editor"]) }
            check(editor.string == panel.result, "the native editor opens the complete Markdown source")
            if capture { try captureSelectionPreview("result-edit", view: window.contentView!) }
            window.makeFirstResponder(editor)
            editor.insertText("", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            settle()
            check(panel.resultEdited && panel.result.isEmpty && !panel.canFollowUp, "clearing the editor keeps an editable draft")
            check(!key("o") && !key("d") && panel.reviewMode == .edit, "an empty draft has no comparison actions")
            editor.insertText(edited, replacementRange: NSRange(location: 0, length: 0))
            settle()
            check(panel.result == edited && panel.resultEdited, "typing in the native editor updates the canonical draft")
            check(chooseReviewMode("Preview", key: "P", in: window) && panel.reviewMode == .preview && previewText().contains("手改标题")
                  && (window.firstResponder as? NSTextView)?.isEditable != true,
                  "returning to preview renders the edit and releases the editor for command keys")
        }
        func startSelection() async {
            panel.showLauncher(at: .init(element: snapshot.element, range: snapshot.range, bounds: nil))
            panel.openTools()
            check(key("r") && panel.phase == .working, "the selection Polish command enters the working state")
            check(panel.reviewModes.isEmpty && ["p", "e", "o", "d"].allSatisfy { !key($0) },
                  "hidden views cannot be activated during generation")
            await request.task?.value
        }

        await startSelection()
        let labels = previewText()
        check(panel.phase == .review && panel.reviewMode == .preview && !window.isVisible && panel.result == markdown,
              "a completed selection opens the real result panel in preview, preserving the source")
        check(labels.contains("会议速记") && labels.contains("本周安排") && !labels.contains(markdown),
              "the mounted preview exposes both heading levels without their markers")
        check(["•", "定稿前请复核。", "let label = \"**保留标记** <b>中文</b>\"", "项目", "已校对"].allSatisfy(labels.contains),
              "the result view renders bullets, a quotation, literal code and table cells")
        try captureSelectionPreview("result-markdown", view: window.contentView!)
        if let scroll = nativeViews(in: window.contentView!).compactMap({ $0 as? NSScrollView }).first(where: {
            ($0.documentView?.bounds.height ?? 0) > $0.contentSize.height + 1
        }) {
            let end = scroll.documentView!.bounds.height - scroll.contentSize.height
            scroll.contentView.scroll(to: NSPoint(x: 0, y: end))
            scroll.reflectScrolledClipView(scroll.contentView)
            settle()
            check(scroll.contentView.bounds.minY > 0, "long Markdown scrolls inside the result viewport")
            try captureSelectionPreview("result-markdown-bottom", view: window.contentView!)
        } else { check(false, "the Markdown answer has a vertical scroll viewport") }
        try editDraft(capture: true)
        panel.copyPreview(to: board)
        check(board.string(forType: .string) == edited && calls.count == 1, "preview, edit and copy use only the current source locally")
        check(chooseReviewMode("Show Changes", key: "D", in: window) && panel.reviewMode == .changes
              && !panel.canWrite, "the labeled changes segment opens a read-only diff")
        check(chooseReviewMode("Hide Changes", key: "D", in: window) && panel.reviewMode == .preview,
              "activating the selected changes segment returns to preview")
        check(key("d") && panel.reviewMode == .changes && panel.diffLines?.contains(where: { $0.text == "## 手改标题" }) == true,
              "D compares the original with the current manual edit")
        check(key("o") && panel.reviewMode == .original && !panel.canWrite, "O shows the original from changes")
        panel.copyPreview(to: board)
        check(board.string(forType: .string) == selection && key("o") && panel.reviewMode == .preview && panel.result == edited,
              "copying the original and switching back keeps the edited result")
        panel.copy(original: false, to: board)
        check(board.string(forType: .string) == edited, "explicit Copy Result always copies the entire edited draft")
        check(key("b") && panel.phase == .menu && panel.result == edited, "B keeps the reviewed edit while choosing a tool")
        window.dismiss?()
        check(panel.phase == .review && panel.result == edited, "Escape returns to the same reviewed draft")
        check(key("f") && panel.isComposingFollowUp, "F opens a follow-up on the edited selection result")
        panel.customInstruction = "扩写成中文段落"
        response = plain
        panel.runCustom()
        await request.task?.value
        check(calls.last?.history.last == ChatMessageRecord(role: "assistant", content: edited)
              && panel.reviewMode == .preview && previewText().contains(plain),
              "the follow-up receives the exact edit and renders multiline plain text verbatim")
        try captureSelectionPreview("result-plain", view: window.contentView!)
        let followUp = calls.last!
        response = markdown
        check(key("g"), "G accepts the last follow-up")
        await request.task?.value
        check(calls.last?.prompt == followUp.prompt && calls.last?.history == followUp.history && panel.result == markdown
              && previewText().contains("会议速记"), "regeneration reuses the same prompt and renders the fresh answer")
        for letter in ["r", "i", "a"] {
            if letter != "r" { await startSelection() }
            try editDraft()
            let append = letter != "r"
            check(key(letter) && written == edited && writtenHTML == MarkdownDocument.selectionHTML(edited)
                  && writtenRange?.location == (append ? selection.utf16.count : 0)
                  && writtenRange?.length == (append ? 0 : selection.utf16.count),
                  "the Notes bridge receives the edited source, rich text and bound range for \(letter)")
        }
        await startSelection()
        try editDraft()
        check(key("f"), "a follow-up has an earlier result")
        panel.customInstruction = "Unsent follow-up instruction"
        check(window.performResultKey?(.insert) == true && written == edited && writtenRange?.length == 0,
              "the modified action while composing a follow-up writes the confirmed draft, never its unsent instruction")

        panel.openStandaloneInstruction()
        panel.customInstruction = "拟一份安排"
        panel.runCustom()
        await request.task?.value
        check(calls.last?.context == "" && panel.isStandaloneSession && !panel.canWrite && !panel.canInsert
              && panel.reviewMode == .preview && previewText().contains("本周安排"),
              "standalone instructions share the formatted result and keep their available actions")
        check(panel.reviewModes == [.preview, .edit] && !key("o") && !key("d"),
              "standalone results only offer preview and edit")
        try editDraft()
        check(key("f"), "F accepts an edited standalone answer")
        panel.customInstruction = "继续"
        panel.runCustom()
        await request.task?.value
        check(calls.last?.history.last == ChatMessageRecord(role: "assistant", content: edited)
              && previewText().contains("会议速记"), "standalone follow-ups use the edited answer and open a fresh preview")

        request.select(.service(selection))
        panel.run(selectionQuickActions.first { $0.shortcut == "s" }!)
        await request.task?.value
        panel.copyPreview(to: board)
        check(previewText().contains("会议速记") && board.string(forType: .string) == markdown
              && !key("a") && !key("r") && !key("i"), "a read-only Services result renders and copies without a write target")

        let savedDomain = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        defer { UserDefaults.standard.setVolatileDomain(savedDomain, forName: UserDefaults.argumentDomain) }
        if ProcessInfo.processInfo.environment["NC_SELECTION_PREVIEWS"] != nil {
            for language in [AppLanguage.english, .simplifiedChinese] {
                var domain = savedDomain
                domain[L10n.preferenceKey] = language.rawValue
                UserDefaults.standard.setVolatileDomain(domain, forName: UserDefaults.argumentDomain)
                // Mount the native header and toolbar using the same isolated language domain.
                panel.regenerate()
                await request.task?.value
                check(window.title == SelectionLauncherButton.displayName,
                      "offscreen window title follows \(language.rawValue)")
                for width in [320, 340, 400, 600] {
                    window.setContentSize(NSSize(width: width, height: 180))
                    settle()
                    check(window.contentView?.bounds.size == NSSize(width: width, height: 180) && !window.isVisible,
                          "offscreen review renders \(language.rawValue) at \(width) × 180 pt")
                    try captureSelectionPreview("review-\(language.rawValue)-\(width)", view: window.contentView!)
                }
            }
            UserDefaults.standard.setVolatileDomain(savedDomain, forName: UserDefaults.argumentDomain)
            holdResponse = true
            panel.beginFollowUp()
            panel.customInstruction = "请缩短"
            panel.runCustom()
            window.setContentSize(NSSize(width: 320, height: 180))
            window.contentView?.layoutSubtreeIfNeeded()
            let stoppedTask = request.task
            check(panel.phase == .working && panel.isRunningFollowUp && panel.hasPreviousDraft,
                  "minimum-height follow-up keeps a previous-draft summary and a separate stop action")
            try captureSelectionPreview("stoppable-follow-up-320", view: window.contentView!)
            panel.stopGeneration()
            pendingResponse?.resume(returning: "obsolete")
            pendingResponse = nil
            holdResponse = false
            await stoppedTask?.value
            check(panel.phase == .review && panel.result == markdown,
                  "the narrow stop action restores the same draft")
        }

        try await checkExpiredBrowserDraft()
        response = ""
        request.select(.service(selection))
        panel.run(selectionQuickActions[0])
        await request.task?.value
        check(panel.phase == .review && panel.reviewModes.isEmpty && ["p", "e", "o", "d"].allSatisfy { !key($0) },
              "a failed first answer has no view controls or view shortcuts")
    }
    private static func checkExpiredBrowserDraft() async throws {
        let defaults = UserDefaults.standard
        let existing = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        var enabled = existing
        enabled[SelectionScope.enabledKey] = true
        defaults.setVolatileDomain(enabled, forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(existing, forName: UserDefaults.argumentDomain) }

        for leavesApplication in [false, true] {
            var tools: SelectionAIPanel?
            var window: SelectionKeyPanel?
            var closed = false
            var wire: [String] = []
            var late: CheckedContinuation<String, Never>?
            let harness = ChromeFieldDesktopSession.Harness(canOpen: { true }, ownsFocus: { true },
                restore: { true }, completion: { prompt, _ in
                    if prompt == "shorten fixture" {
                        return await withCheckedContinuation { late = $0 }
                    }
                    return "ordinary result"
                }, inspectPanel: { model, _ in
                    tools = model
                    model.presentOffscreen = { window = $0 }
                })
            let id = UUID().uuidString
            let session = ChromeFieldDesktopSession.safariSession(.init(type: "desktop-open", id: id,
                text: "browser original", selected: true, workflow: .writing), browser: nil, harness: harness,
                ownsLease: { true }, transmit: { wire.append($0.type); return true }, didFinish: { closed = true })
            let board = NSPasteboard.withUniqueName()
            defer {
                late?.resume(returning: "cleanup")
                tools?.hide()
                window?.close()
                board.releaseGlobally()
            }
            session.begin()
            session.receive(.init(type: "desktop-handoff", id: id))
            guard let tools, let window else { throw NSError(domain: "Missing browser fixture", code: 1) }
            tools.run(selectionQuickActions[1])
            for _ in 0..<100 where tools.phase != .review { await Task.yield() }
            check(tools.result == "ordinary result", "browser review has the ordinary response")
            tools.updateResult("edited draft 📝")
            tools.beginFollowUp()
            tools.customInstruction = "shorten fixture"
            tools.runCustom()
            for _ in 0..<100 where late == nil { await Task.yield() }
            check(late != nil, "browser review has a pending follow-up at invalidation")
            if leavesApplication { session.applicationChangedForTests() }
            else { session.finish() }
            late?.resume(returning: "obsolete response")
            late = nil
            for _ in 0..<10 { await Task.yield() }
            tools.copyPreview(to: board)
            check(closed && wire == ["desktop-offer", "desktop-closed"] && tools.isDetachedBrowserReview &&
                  tools.result == "edited draft 📝" && tools.original.isEmpty &&
                  board.string(forType: .string) == "edited draft 📝" &&
                  !tools.canInsert && !tools.canWrite && !tools.canFollowUp &&
                  !tools.performToolKey("g") && !tools.performToolKey("o"),
                  "\(leavesApplication ? "application switch" : "browser expiry") retains only the edited draft, revokes actions and rejects a late response")
            if !leavesApplication {
                try captureSelectionPreview("browser-expiry-copy-only", view: window.contentView!)
            }
        }
    }

}
