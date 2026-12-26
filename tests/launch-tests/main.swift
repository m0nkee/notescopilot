import AppKit
import ApplicationServices
import Foundation

/// Exercises the real delegate with isolated settings. Optional host processes provide synthetic selections.
@main
@MainActor
struct LaunchTests {
    private static var passed = 0
    private static var failed = 0
    private static var delegates: [AppDelegate] = []
    private static let ownedTitles: Set<String> = ["NotesCopilot", "NotesCopilot 设置", "笔记库 · NotesCopilot"]

    static func check(_ value: Bool, _ name: String) {
        if value { passed += 1; print("PASS  \(name)") }
        else { failed += 1; print("FAIL  \(name)") }
    }

    static func settle() {
        let deadline = Date().addingTimeInterval(0.1)
        repeat {
            while let event = NSApp.nextEvent(matching: .any, until: Date(), inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
            NSApp.updateWindows()
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
        } while Date() < deadline
    }

    private static func closeWindows() {
        for window in NSApp.windows where ownedTitles.contains(window.title) { window.close() }
        settle()
    }

    private static func hasWindow(_ title: String) -> Bool {
        NSApp.windows.contains { $0.title == title && $0.isVisible && !$0.isMiniaturized }
    }

    private static func reachable(_ window: NSWindow) -> Bool {
        let frame = window.frame
        let titleBar = NSRect(x: frame.minX, y: frame.maxY - 24, width: frame.width, height: 24)
        return NSScreen.screens.contains {
            let intersection = $0.visibleFrame.intersection(titleBar)
            return !intersection.isNull && intersection.width >= min(100, frame.width) && intersection.height >= 20
        }
    }

    private static func moveOffscreen(_ window: NSWindow) {
        let screens = NSScreen.screens
        let maxX = screens.map(\.visibleFrame.maxX).max() ?? 0
        let maxY = screens.map(\.visibleFrame.maxY).max() ?? 0
        window.setFrameOrigin(NSPoint(x: maxX + 1000, y: maxY + 1000))
        settle()
    }

    private static func configure(_ configured: Bool) throws {
        let profiles = configured ? [ModelProfile(name: "Synthetic launch profile", baseURL: "https://launch.invalid/v1", model: "synthetic")] : []
        let values: [String: Any] = [
            ProfileStore.key: try JSONEncoder().encode(profiles),
            ProfileStore.activeKey: profiles.first?.id.uuidString ?? "",
            "nc.templates": try JSONEncoder().encode([TemplateNote]()),
            "nc.templates.seeded.v1": true,
            "nc.kw.enabled": false, "nc.slash.global": false, "nc.selai.enabled": false,
            "nc.selai.paused": false, "nc.selai.privacy.mode": SelectionScope.PrivacyMode.blocklist.rawValue,
            "nc.selai.privacy.apps": [String](),
            "nc.md.enabled": false, "nc.urltitle.enabled": false,
        ]
        let isolated = UserDefaults(suiteName: "local.notescopilot.launch-tests.\(UUID().uuidString)")!
        isolated.setVolatileDomain(values, forName: UserDefaults.argumentDomain)
        UserDefaults.standard.setVolatileDomain(values, forName: UserDefaults.argumentDomain)
        ProfileStore.defaults = isolated
        Config.defaults = isolated
    }

    private static func launch(configured: Bool, defaultLaunch: Bool = true) throws -> AppDelegate {
        closeWindows()
        try configure(configured)
        let delegate = AppDelegate(startBackgroundServices: false)
        delegates.append(delegate)
        NSApp.delegate = delegate
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification,
            userInfo: [NSApplication.launchIsDefaultUserInfoKey: defaultLaunch]))
        settle()
        let state = delegate.startupState()
        if JSONSerialization.isValidJSONObject(state),
           let data = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            print("STATE configured=\(configured) \(text)")
        }
        return delegate
    }

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        if CommandLine.arguments.contains("--send-service-fixture") {
            Task { @MainActor in await sendServiceFixture() }
            app.run()
            return
        }
        guard CommandLine.arguments.contains("--run-tests") else { exit(1) }
        if let output = ProcessInfo.processInfo.environment["NC_TEST_FOLLOW_UP"] {
            app.setActivationPolicy(.prohibited)
            Task { @MainActor in
                do { try await checkFollowUp(directory: URL(fileURLWithPath: output, isDirectory: true)) }
                catch { check(false, error.localizedDescription) }
                print("Offscreen follow-up: \(passed) passed, \(failed) failed")
                exit(failed == 0 ? 0 : 1)
            }
            app.run()
            return
        }
        if ProcessInfo.processInfo.environment["NC_TEST_RESULT_PREVIEW_ONLY"] == "1" {
            app.setActivationPolicy(.prohibited)
            Task { @MainActor in
                do {
                    try configure(true)
                    try await checkResultPreview()
                } catch { check(false, error.localizedDescription) }
                print("Offscreen preview: \(passed) passed, \(failed) failed")
                exit(failed == 0 ? 0 : 1)
            }
            app.run()
            return
        }
        Task { @MainActor in await runTests(app) }
        app.run()
    }

    private static let serviceFixture = "跨进程选区 📝"

    private static func sendServiceFixture() async -> Never {
        let fixture = Bundle(path: CommandLine.arguments[2])!
        let spec = (fixture.object(forInfoDictionaryKey: "NSServices") as! [[String: Any]])[0]
        let name = (spec["NSMenuItem"] as! [String: String])["default"]!
        let board = NSPasteboard(name: .init(CommandLine.arguments.last!))
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 240, height: 80))
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        window.makeFirstResponder(view)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        view.string = "prefix " + serviceFixture + " suffix"
        view.setSelectedRange((view.string as NSString).range(of: serviceFixture))
        let advertised = (spec["NSSendTypes"] as! [String]).map { NSPasteboard.PasteboardType($0) }
        let supported = advertised.filter { view.validRequestor(forSendType: $0, returnType: nil) != nil }
        let menu = NSMenu()
        let appMenu = NSMenu()
        let servicesMenu = NSMenu(title: "Services")
        menu.addItem(withTitle: "Application", action: nil, keyEquivalent: "").submenu = appMenu
        appMenu.addItem(withTitle: "Services", action: nil, keyEquivalent: "").submenu = servicesMenu
        NSApp.mainMenu = menu
        NSApp.servicesMenu = servicesMenu
        NSApp.registerServicesMenuSendTypes(advertised, returnTypes: [])
        NSUpdateDynamicServices()
        let exported = view.writeSelection(to: board, types: supported)
        let deadline = Date().addingTimeInterval(10)
        var sent = false
        while exported && !sent && Date() < deadline {
            servicesMenu.update()
            sent = NSPerformService(name, board)
            if !sent { try? await Task.sleep(nanoseconds: 500_000_000) }
        }
        print("SERVICE CLIENT  exported=\(exported) dispatched=\(sent)")
        exit(sent ? 0 : 1)
    }

    private static func checkServiceDispatch(_ service: SelectionAIPanel) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let peer = Process()
        peer.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["NC_SERVICE_TEST_CLIENT"]!)
        peer.arguments = ["--send-service-fixture", Bundle.main.bundlePath, board.name.rawValue]
        try peer.run()
        let deadline = Date().addingTimeInterval(15)
        while (peer.isRunning || service.original != serviceFixture) && Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        if peer.isRunning { peer.terminate(); check(false, "system service dispatch timed out"); return }
        check(peer.terminationStatus == 0 && service.isServiceSession && service.original == serviceFixture,
              "NSPerformService delivers just the selected text from a separate AppKit process")
        service.hide()
    }

    private static func checkWritingTools() async throws {
        _ = try launch(configured: true, defaultLaunch: false)
        guard let spec = (Bundle.main.object(forInfoDictionaryKey: "NSServices") as? [[String: Any]])?.first,
              let message = spec["NSMessage"] as? String,
              let service = NSApp.servicesProvider as? SelectionAIPanel else {
            check(false, "the application registers its declared writing service")
            return
        }
        let sendTypes = (spec["NSSendTypes"] as? [String] ?? []).map { NSPasteboard.PasteboardType($0) }
        check(service === SelectionAIPanel.shared && service.responds(to: NSSelectorFromString(message + ":userData:error:"))
              && sendTypes.contains(.string) && sendTypes.contains(.init("NSStringPboardType"))
              && spec["NSReturnTypes"] == nil, "the provider implements the declared send-only text selector")
        check(!hasWindow("NotesCopilot") && !hasWindow("NotesCopilot 设置"), "a service launch leaves the ordinary windows closed")
        if ProcessInfo.processInfo.environment["NC_TEST_SYSTEM_SERVICE"] == "1" {
            try await checkServiceDispatch(service)
        }

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let source = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 120))
        let selected = "下周三，我们会就测试反馈进行一次讨论。"
        source.string = "资料草稿\n" + selected + "\n待补充"
        let range = (source.string as NSString).range(of: selected)
        var error: NSString?
        for editable in [true, false] {
            source.isEditable = editable
            source.isSelectable = true
            source.setSelectedRange(range)
            board.clearContents()
            let supported = sendTypes.filter { source.validRequestor(forSendType: $0, returnType: nil) != nil }
            check(!supported.isEmpty && source.writeSelection(to: board, types: supported),
                  "native text view negotiates and exports its selection, editable=\(editable)")
            service.openSelectionWritingTools(board, userData: nil, error: &error)
            check(error == nil && service.isServiceSession && service.original == selected && service.phase == .menu
                  && !service.hasNotesTarget && service.formats.isEmpty && !service.canWrite,
                  "service opens the selected excerpt with copy-only capabilities, editable=\(editable)")
        }
        SelectionWatcher.shared.stop()
        check(service.isServiceSession, "disabling Notes automatic selection leaves the explicit service available")
        board.clearContents()
        board.setString(" \n ", forType: .string)
        service.openSelectionWritingTools(board, userData: nil, error: &error)
        check(error != nil && service.original == selected, "whitespace is rejected without replacing an open review")
        service.hide()
        await checkToolShortcuts(excerpt: selected)

        let element = AXUIElementCreateApplication(12345)
        let snapshot = NotesBridge.SelectionSnapshot(element: element, range: CFRange(location: range.location, length: range.length),
            text: selected, bounds: .zero, noteID: "writing-fixture", documentText: source.string)
        var current: NotesBridge.SelectionSnapshot? = snapshot
        var reads = 0, writes = 0
        var writtenRange: NSRange?
        var writtenText = ""
        let bridge = NotesBridge(snapshotReader: { reads += 1; return current }, replacementWriter: { _, range, text, _ in
            writes += 1
            writtenRange = NSRange(location: range.location, length: range.length)
            writtenText = text
            return nil
        })
        var inputs: [String] = []
        let candidate = "下周三讨论测试反馈。"
        let request = SelectionAIRequest(complete: { _, text in inputs.append(text); return candidate })
        let tools = SelectionAIPanel(request: request, notes: bridge, formatTitles: { ["Title", "Body"] })
        defer { tools.hide() }
        tools.showLauncher(at: .init(element: element, range: snapshot.range, bounds: nil))
        check(reads == 0 && inputs.isEmpty && tools.phase == .launcher && !tools.panelIsKey,
              "a passive Notes button takes no focus, reads no document and sends no request")
        if let launcher = NSApp.windows.compactMap({ $0.isVisible ? $0.contentView as? SelectionLauncherButton : nil }).first {
            check(!launcher.attributedTitle.string.hasSuffix("M M") && launcher.accessibilityLabel() == "Copilot 写作阅读助手",
                  "the launcher labels its shortcut visually and exposes its action to Accessibility")
            try captureSelectionPreview("selection-launcher", view: launcher)
        } else {
            check(false, "the passive panel contains the native launcher button")
        }
        tools.openTools()
        check(tools.formats.map(\.menuTitle) == ["标题", "正文"] && inputs.isEmpty,
              "opening Notes tools binds the selection and exposes only the host's formats")
        try checkToolWindow("selection-menu", width: 340)
        let edit = selectionQuickActions.first { $0.name == "精简" }!
        tools.run(edit)
        await request.task?.value
        check(inputs == [selected] && tools.result == candidate && tools.canWrite && writes == 0, "generation previews a result without writing")
        try checkToolWindow("selection-review", width: 600)
        await checkResultToolbar(["Back to Tools", "Regenerate", "Follow Up", "Insert", "Replace", "Copy Result"])
        tools.selectReviewMode(.original)
        tools.writeResult(append: false)
        tools.copyPreview(to: board)
        check(!tools.canWrite && writes == 0 && board.string(forType: .string) == selected,
              "original preview copies the source and cannot commit the candidate")
        tools.selectReviewMode(.preview)
        tools.copyPreview(to: board)
        check(board.string(forType: .string) == candidate, "result preview copies the displayed candidate")
        current = nil
        tools.writeResult(append: false)
        check(writes == 0 && tools.staleSelection && !tools.canWrite && tools.result == candidate,
              "a switched Notes target leaves the draft available only for copying")

        board.clearContents()
        board.setString(selected, forType: .string)
        tools.openSelectionWritingTools(board, userData: nil, error: &error)
        let readsBeforeService = reads
        tools.run(edit)
        await request.task?.value
        tools.writeResult(append: true)
        check(tools.phase == .review && tools.result == candidate && !tools.canWrite && writes == 0
              && reads == readsBeforeService, "global review neither reads Notes nor reaches the Notes writer")
        tools.chooseAnotherTool()
        check(tools.phase == .menu && tools.original == selected && tools.result == candidate,
              "choosing another action keeps the original selection and reviewed draft")

        current = snapshot
        for append in [false, true] {
            tools.showLauncher(at: .init(element: element, range: snapshot.range, bounds: nil))
            tools.openTools()
            tools.run(edit)
            await request.task?.value
            let before = writes
            sendToolKey(append ? "a" : "r", code: append ? 0 : 15)
            let expectedRange = append ? NSRange(location: NSMaxRange(range), length: 0) : range
            check(writes == before + 1 && writtenRange == expectedRange && writtenText == candidate,
                  "the Notes keyboard action writes the reviewed draft once to its bound range, append=\(append)")
        }
    }

    /// Deliver through the app so AppKit dispatches to the real key window and its field editor.
    static func sendToolKey(_ text: String, code: UInt16, modifiers: NSEvent.ModifierFlags = [], repeating: Bool = false) {
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.title == SelectionLauncherButton.displayName }),
              let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                           context: nil, characters: text, charactersIgnoringModifiers: text,
                                           isARepeat: repeating, keyCode: code) else { return }
        NSApp.sendEvent(event)
    }

    private static func checkStandaloneInstruction() async {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var prompts: [String] = []
        var sources: [String] = []
        let request = SelectionAIRequest { prompt, source in
            prompts.append(prompt)
            sources.append(source)
            return prompts.count == 1 ? "独立指令结果" : "追问结果 \(prompts.count)"
        }
        let panel = SelectionAIPanel(request: request)
        defer { panel.hide() }
        panel.openStandaloneInstruction()
        settle()
        guard let window = NSApp.keyWindow as? SelectionKeyPanel,
              let editor = window.firstResponder as? NSTextView, editor.isEditable else {
            check(false, "the standalone shortcut focuses the same native instruction editor as I")
            return
        }
        check(panel.isStandaloneSession && panel.phase == .menu && panel.original.isEmpty
              && !panel.hasReplacementTarget && prompts.isEmpty && panel.formats.isEmpty,
              "an empty selection starts an independent prompt without requesting AI")
        sendToolKey("\r", code: 36)
        check(panel.phase == .menu && prompts.isEmpty, "Return ignores an empty standalone instruction")
        editor.setMarkedText("拼", selectedRange: NSRange(location: 1, length: 0), replacementRange: editor.selectedRange())
        sendToolKey("\u{1b}", code: 53)
        check(window.isVisible && window.firstResponder === editor && panel.phase == .menu,
              "Escape during standalone marked input stays with the input method")
        if editor.hasMarkedText() { editor.unmarkText() }
        editor.insertText("  请给我两个标题  ", replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
        sendToolKey("\r", code: 36)
        await request.task?.value
        check(panel.phase == .review && panel.result == "独立指令结果" && prompts == ["请给我两个标题"] && sources == [""],
              "Return submits a trimmed standalone instruction with no fabricated input")
        await checkResultToolbar(["Edit Instruction", "Regenerate", "Follow Up", "Copy Result"],
                           unavailable: ["Insert", "Append", "Replace"])
        sendToolKey("r", code: 15)
        sendToolKey("a", code: 0)
        panel.copyPreview(to: board)
        check(!panel.canWrite && !panel.writing && board.string(forType: .string) == "独立指令结果",
              "standalone results support copy and cannot replace or append to the host")
        sendToolKey("i", code: 34)
        check(!panel.canInsert && panel.phase == .review && !panel.writing,
              "a standalone request without an original caret cannot insert")

        sendToolKey("f", code: 3)
        settle()
        guard panel.isComposingFollowUp, let followUp = window.firstResponder as? NSTextView, followUp.isEditable else {
            check(false, "F opens the focused follow-up editor")
            return
        }
        check(followUp.string.isEmpty, "a follow-up starts with a blank input")
        followUp.insertText("请缩短第二个标题", replacementRange: followUp.selectedRange())
        sendToolKey("\r", code: 36)
        await request.task?.value
        check(panel.phase == .review && panel.result == "追问结果 2" && prompts == ["请给我两个标题", "请缩短第二个标题"],
              "Return submits the follow-up as the next user turn")
        sendToolKey("g", code: 5)
        await request.task?.value
        check(panel.phase == .review && panel.result == "追问结果 3" && prompts == ["请给我两个标题", "请缩短第二个标题", "请缩短第二个标题"],
              "G regenerates the current follow-up")
    }

    private static func checkToolShortcuts(excerpt: String) async {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString(excerpt, forType: .string)
        var instructions: [String] = []
        var bodies: [[[String:String]]] = []
        let config = AIRequestConfiguration(baseURL: "https://fixture.invalid", apiKey: "", model: "fixture",
                                            systemPrompt: "fixture", temperature: nil, maxTokens: 100, reasoningEffort: nil,
                                            profileIdentity: "test")
        let request = SelectionAIRequest(referenceCompletion: { instruction, selection, history, reference in
            instructions.append(instruction)
            let outgoing = try AIService.completionRequest(instruction: instruction, context: selection, contextKind: .selection,
                                                          configuration: config, history: history, reference: reference)
            let body = try JSONSerialization.jsonObject(with: outgoing.httpBody!) as! [String:Any]
            bodies.append(body["messages"] as! [[String:String]])
            return "工具结果"
        })
        let panel = SelectionAIPanel(request: request)
        defer { panel.hide() }
        panel.openSelectionWritingTools(board, userData: nil, error: nil)
        settle()
        guard let window = NSApp.windows.first(where: { $0.isKeyWindow && $0.title == SelectionLauncherButton.displayName }) else {
            check(false, "the tool menu takes keyboard focus")
            return
        }
        check(window.firstResponder as? NSTextView == nil, "the menu opens ready for command letters")
        let shortcuts: [(String, UInt16, String)] = [
            ("t", 17, "翻译"), ("p", 35, "校对"), ("r", 15, "润色"), ("c", 8, "精简"), ("s", 1, "总结"), ("e", 14, "解释")
        ]
        check(!panel.explainOptions.source && !panel.explainOptions.title && !panel.explainOptions.nearby && panel.explainPreview.fields.isEmpty,
              "the default Explain scope includes only the selected text")
        panel.setExplainOption(\.nearby, true)
        check(panel.explainPreview.fields.isEmpty && bodies.isEmpty && !panel.canRememberExplain,
              "unbound pasteboard content provides no source and opening the panel sends nothing")
        for (letter, code, title) in shortcuts {
            let previous = instructions.count
            sendToolKey(letter, code: code)
            sendToolKey(letter, code: code, repeating: true)
            await request.task?.value
            check(panel.phase == .review && instructions.count == previous + 1 &&
                  instructions.last == selectionQuickActions.first(where: { $0.name == title })?.instruction.prompt(for: excerpt),
                  "the displayed \(letter.uppercased()) key runs \(title) once")
            if letter == "e" {
                let first = bodies.last
                sendToolKey("g", code: 5)
                await request.task?.value
                check(first?.count == 2 && first?.last?["content"]?.contains(excerpt) == true && bodies.last == first,
                      "an unbound service sends only its exact selection and task on E and G")
            }
            sendToolKey("b", code: 11)
            check(panel.phase == .menu && panel.original == excerpt, "B returns to the same excerpt after \(title)")
        }
        sendToolKey("T", code: 17, modifiers: .shift)
        check(panel.phase == .menu, "modified letters do not dispatch a bare command")
        sendToolKey("i", code: 34)
        guard let editor = window.firstResponder as? NSTextView, editor.isEditable else {
            check(false, "I assigns the keyboard to the instruction field")
            return
        }
        sendToolKey("i", code: 34, repeating: true)
        sendToolKey("t", code: 17)
        sendToolKey("i", code: 34)
        check(panel.phase == .menu && panel.customInstruction == "ti", "the editor receives shortcut letters and ignores repeat from the opening I")
        editor.setMarkedText("拼", selectedRange: NSRange(location: 1, length: 0), replacementRange: editor.selectedRange())
        sendToolKey("\u{1b}", code: 53)
        check(window.isVisible && window.firstResponder === editor && panel.phase == .menu,
              "Escape during marked input leaves editing with the input method")
        if editor.hasMarkedText() { editor.unmarkText() }
        sendToolKey("\u{1b}", code: 53)
        check(window.firstResponder !== editor && panel.phase == .menu, "Escape leaves editing and keeps the tools open")
        sendToolKey("i", code: 34)
        if let input = window.firstResponder as? NSTextView {
            input.insertText("请保留原意 ti", replacementRange: NSRange(location: 0, length: (input.string as NSString).length))
        }
        let draft = panel.customInstruction
        sendToolKey("\r", code: 36)
        await request.task?.value
        check(!draft.isEmpty && panel.phase == .review && instructions.last == draft, "Return submits the typed custom instruction")
        sendToolKey("e", code: 14)
        sendToolKey("d", code: 2)
        settle()
        guard let resultEditor = window.firstResponder as? NSTextView, resultEditor.isEditable,
              panel.reviewMode == .edit else {
            check(false, "E places the caret in the review editor")
            return
        }
        check(panel.result.contains("d"), "a letter immediately after E reaches the draft")
        resultEditor.setSelectedRange(NSRange(location: resultEditor.string.utf16.count, length: 0))
        for (letter, code): (String, UInt16) in [("p", 35), ("e", 14), ("d", 2), ("o", 31)] {
            sendToolKey(letter, code: code)
        }
        settle()
        let edited = panel.result
        check(edited.hasSuffix("pedo") && window.firstResponder === resultEditor, "view letters type into the active result editor")
        resultEditor.setMarkedText("pin", selectedRange: NSRange(location: 3, length: 0), replacementRange: resultEditor.selectedRange())
        sendToolKey("\u{1b}", code: 53)
        check(panel.reviewMode == .edit && window.firstResponder === resultEditor, "Escape during marked result input stays with the editor")
        if resultEditor.hasMarkedText() { resultEditor.unmarkText() }
        let committed = panel.result
        sendToolKey("\u{1b}", code: 53)
        settle()
        check(window.isVisible && panel.reviewMode == .preview && panel.result == committed,
              "Escape after composition previews the committed edit")
        sendToolKey("d", code: 2)
        check(panel.reviewMode == .changes && !panel.canWrite, "D opens a read-only comparison")
        sendToolKey("d", code: 2)
        check(panel.reviewMode == .preview && panel.result == committed, "D returns to the edited preview")
        sendToolKey("o", code: 31)
        check(panel.reviewMode == .original, "O switches the review to the source text")
        sendToolKey("p", code: 35)
        check(panel.reviewMode == .preview && panel.original == excerpt && panel.result == committed,
              "P previews the current draft and preserves the source")
        sendToolKey("r", code: 15)
        sendToolKey("a", code: 0)
        check(!panel.canWrite && panel.phase == .review && !panel.writing, "A and R respect a read-only review")
        let count = instructions.count
        sendToolKey("g", code: 5)
        await request.task?.value
        check(instructions.count == count + 1 && instructions.last == draft && panel.reviewMode == .preview, "G regenerates the same instruction")
        sendToolKey("\u{1b}", code: 53)
        check(!window.isVisible, "Escape outside the editor closes the review")

        check(quickActions.first { $0.title == "翻译" }?.instruction == .translate,
              "the main AI panel uses automatic translation")
        for (source, target) in [("雨伞在哪里？", "英文"), ("Where is the umbrella?", "简体中文")] {
            board.clearContents()
            board.setString(source, forType: .string)
            panel.openSelectionWritingTools(board, userData: nil, error: nil)
            sendToolKey("t", code: 17)
            await request.task?.value
            check(panel.original == source && panel.phase == .review && instructions.last?.hasPrefix("请将原文翻译成" + target) == true,
                  "T sends the direction for the current selection, target=\(target)")
        }

        board.clearContents()
        board.setString("  蓝色雨伞\n", forType: .string)
        panel.openSelectionWritingTools(board, userData: nil, error: nil)
        sendToolKey("t", code: 17)
        await request.task?.value
        check(panel.phase == .review && panel.original == "  蓝色雨伞\n" && panel.action?.name == "翻译",
              "T starts a translation review before a selection follow-up")
        let reviewContent = window.contentView
        panel.updateResult("")
        check(panel.resultEdited && window.contentView === reviewContent && !panel.canFollowUp,
              "clearing a draft keeps its editor and disables submitting an empty follow-up")
        panel.updateResult("手工术语")
        check(panel.result == "手工术语" && window.contentView === reviewContent && panel.canFollowUp,
              "typing a new draft preserves the editing view")
        sendToolKey("f", code: 3)
        settle()
        guard panel.isComposingFollowUp, let followUpEditor = window.firstResponder as? NSTextView, followUpEditor.isEditable else {
            check(false, "F opens the focused follow-up editor for a selection result")
            return
        }
        check(followUpEditor.string.isEmpty && panel.action?.name == "翻译",
              "selection follow-up keeps the original tool and starts with a blank input")
        followUpEditor.insertText("请把蓝色改成红色", replacementRange: followUpEditor.selectedRange())
        sendToolKey("\r", code: 36)
        await request.task?.value
        check(panel.phase == .review && panel.action?.name == "翻译" && instructions.last == "请把蓝色改成红色",
              "Return submits a selection follow-up and returns to the existing review")
        let followUpMessages = bodies.last ?? []
        check(followUpMessages.count == 4
              && followUpMessages[1]["role"] == "user"
              && followUpMessages[1]["content"]?.contains("蓝色雨伞") == true
              && followUpMessages[2]["role"] == "assistant"
              && followUpMessages[2]["content"] == "手工术语"
              && followUpMessages[3]["role"] == "user"
              && followUpMessages[3]["content"] == "请把蓝色改成红色",
              "the selection follow-up wire keeps the original task and edited answer before the new question")
        sendToolKey("f", code: 3)
        settle()
        sendToolKey("\u{1b}", code: 53)
        check(panel.phase == .review && !panel.isComposingFollowUp && panel.result == "工具结果",
              "Escape cancels follow-up input and returns to the existing result")
    }

    static func checkResultToolbar(_ keys: [String], unavailable: [String] = [], row: String = "results toolbar") async {
        settle()
        let title = SelectionLauncherButton.displayName
        let requiredLabels = keys.map { L10n.text($0) }
        // Keep the main run loop responsive while macOS asks this app for its SwiftUI tree.
        let (buttons, inspection) = await Task.detached { () async -> ([String: CGRect], String) in
            let app = AXUIElementCreateApplication(getpid())
            var value: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value)
            guard status == .success, let windows = value as? [AXUIElement],
                  let window = windows.first(where: { AXText.attribute($0, kAXTitleAttribute) as? String == title }) else {
                return ([:], "results window unavailable (AX status " + String(status.rawValue) + ")")
            }
            var buttons: [String: CGRect] = [:]
            var visited = Set<AXUIElement>()
            func inspect(_ item: AXUIElement) {
                guard visited.insert(item).inserted else { return }
                if AXText.attribute(item, kAXRoleAttribute) as? String == kAXButtonRole {
                    let labels = [kAXDescriptionAttribute, kAXTitleAttribute].compactMap { AXText.attribute(item, $0) as? String }
                    var origin = CGPoint.zero, size = CGSize.zero
                    if let position = AXText.attribute(item, kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID(),
                       let dimensions = AXText.attribute(item, kAXSizeAttribute), CFGetTypeID(dimensions) == AXValueGetTypeID(),
                       AXValueGetValue(position as! AXValue, .cgPoint, &origin),
                       AXValueGetValue(dimensions as! AXValue, .cgSize, &size) {
                        for label in labels { buttons[label] = CGRect(origin: origin, size: size) }
                    } else {
                        for label in labels { buttons[label] = .zero }
                    }
                }
                for child in AXText.attribute(item, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                    inspect(child)
                }
            }
            // A new hosting view can publish its header before its buttons appear in AX.
            let deadline = Date().addingTimeInterval(1.5)
            repeat {
                buttons.removeAll()
                visited.removeAll()
                inspect(window)
                if requiredLabels.allSatisfy({ buttons[$0] != nil }) || Date() >= deadline { break }
                try? await Task.sleep(nanoseconds: 50_000_000)
            } while true
            return (buttons, String(visited.count) + " AX elements")
        }.value

        let frames = requiredLabels.compactMap { buttons[$0] }
        let rowInOrder = zip(frames, frames.dropFirst()).allSatisfy { left, right in
            left.maxX <= right.minX + 1 && abs(left.midY - right.midY) <= 2
        }
        let frame = NSApp.windows.first { $0.title == title && $0.isVisible }?.frame ?? .zero
        let screenBounds = CGRect(x: frame.minX, y: (NSScreen.screens.first?.frame.maxY ?? 0) - frame.maxY,
                                  width: frame.width, height: frame.height)
        let layoutMatches = frames.count == keys.count && frames.allSatisfy { !$0.isEmpty && screenBounds.contains($0) } && rowInOrder
        let omissionsMatch = unavailable.allSatisfy { buttons[L10n.text($0)] == nil }
        if !layoutMatches || !omissionsMatch {
            let summary = buttons.keys.sorted().map { key in
                let label = String(key.filter { !$0.isNewline }.prefix(60))
                return label + " " + NSStringFromRect(buttons[key]!)
            }
            print("NOTE  results panel " + inspection + ", buttons: " + summary.joined(separator: ", "))
        }
        check(layoutMatches, row + " displays a reachable row in order: " + keys.joined(separator: ", "))
        if !unavailable.isEmpty {
            check(omissionsMatch, "the toolbar omits unavailable actions: " + unavailable.joined(separator: ", "))
        }
    }

    private static func checkToolWindow(_ name: String, width: CGFloat? = nil) throws {
        settle()
        guard let view = NSApp.windows.first(where: { $0.title == SelectionLauncherButton.displayName && $0.isVisible })?.contentView else {
            check(false, "missing native panel for \(name)")
            return
        }
        check((width.map { view.bounds.width == $0 } ?? true) && view.bounds.height > 100 && view.subviews.first?.frame == view.bounds
              && view.bounds.size == view.window?.frame.size && view.window?.styleMask.contains(.resizable) == true,
              "\(name) fills its resizable native panel at \(Int(view.bounds.width)) × \(Int(view.bounds.height))")
        try captureSelectionPreview(name, view: view)
    }

    static func captureSelectionPreview(_ name: String, view: NSView) throws {
        let directory = ProcessInfo.processInfo.environment["NC_SELECTION_PREVIEWS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        guard let window = view.window, directory != nil || view is SelectionLauncherButton else { return }
        let originalAppearance = window.appearance
        defer { window.appearance = originalAppearance }
        if let directory { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        for (appearance, suffix) in [(originalAppearance, ""), (NSAppearance(named: .aqua), "-light"), (NSAppearance(named: .darkAqua), "-dark")] {
            window.appearance = appearance
            settle()
            view.displayIfNeeded()
            guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
                check(false, "failed to capture \(name)\(suffix)")
                continue
            }
            view.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: bitmap) }
            if view is SelectionLauncherButton && !suffix.isEmpty { checkLauncherContrast(bitmap, appearance: suffix) }
            if let directory {
                try bitmap.representation(using: .png, properties: [:])?.write(to: directory.appendingPathComponent(name + suffix + ".png"))
            }
        }
    }

    private static func checkLauncherContrast(_ image: NSBitmapImageRep, appearance: String) {
        let width = image.pixelsWide, height = image.pixelsHigh
        func pixel(_ x: Int, _ y: Int) -> NSColor {
            image.colorAt(x: x, y: y)!.usingColorSpace(.sRGB)!
        }
        func luminance(_ color: NSColor, over gray: CGFloat) -> CGFloat {
            func linear(_ channel: CGFloat) -> CGFloat {
                let v = channel * color.alphaComponent + gray * (1 - color.alphaComponent)
                return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent) + 0.0722 * linear(color.blueComponent)
        }
        func contrast(_ a: CGFloat, _ b: CGFloat) -> CGFloat { (max(a, b) + 0.05) / (min(a, b) + 0.05) }

        let surface = pixel(width / 2, height / 6)
        check(surface.alphaComponent > 0.99, "the launcher has an opaque surface in \(appearance)")
        let topEdge = (0...height / 6).map { pixel(width / 2, $0) }
        for gray: CGFloat in [0, 1] {
            let visible = topEdge.contains { contrast(luminance($0, over: gray), gray) >= 3 }
            check(visible, "the launcher silhouette contrasts with \(gray == 0 ? "black" : "white") in \(appearance)")
        }
        let background = luminance(surface, over: 0)
        for (label, region) in [("title", width / 3..<width * 2 / 3), ("M", width * 4 / 5..<width * 19 / 20)] {
            let visible = region.contains { x in
                (height / 3..<height * 2 / 3).contains { y in contrast(luminance(pixel(x, y), over: 0), background) >= 4.5 }
            }
            check(visible, "the launcher \(label) has readable ink in \(appearance)")
        }
    }

    private static func runTests(_ app: NSApplication) async {
        guard !NSScreen.screens.isEmpty else {
            print("UNAVAILABLE  No WindowServer screen connection; lifecycle assertions were not run.")
            exit(77)
        }
        L10n.shared.select(.simplifiedChinese)
        check(AppLanguage.system.resolved(preferredLanguages: ["ja-JP", "zh-TW"]) == .simplifiedChinese
              && AppLanguage.system.resolved(preferredLanguages: ["ja-JP"]) == .english
              && AppLanguage.english.resolved(preferredLanguages: ["zh-CN"]) == .english,
              "follow system selects the first supported language and falls back to English")
        check(UserDefaults.standard.string(forKey: L10n.preferenceKey) == AppLanguage.simplifiedChinese.rawValue
              && L10n(defaults: .standard).language == .simplifiedChinese,
              "the explicit language preference is saved and restored")
        let leftArea = NSRect(x: 0, y: 1085, width: 771, height: 32)
        let rightArea = NSRect(x: 956, y: 1085, width: 772, height: 32)
        check(AppDelegate.statusFrameOverlapsNotch(NSRect(x: 859, y: 1084, width: 38, height: 33), leftArea: leftArea, rightArea: rightArea),
              "observed status item frame is recognized as obscured by the notch")
        check(!AppDelegate.statusFrameOverlapsNotch(NSRect(x: 956, y: 1085, width: 38, height: 32), leftArea: leftArea, rightArea: rightArea),
              "status item in the right safe area is not obscured by the notch")
        check(!AppDelegate.statusFrameOverlapsNotch(NSRect(x: 800, y: 400, width: 500, height: 600), leftArea: leftArea, rightArea: rightArea),
              "ordinary content below the menu bar is not obscured by the notch")
        check(!AppDelegate.statusFrameOverlapsNotch(NSRect(x: 859, y: 1084, width: 38, height: 33), leftArea: nil, rightArea: nil),
              "screen without auxiliary areas has no notch obstruction")
        do {
            let configured = try launch(configured: true)
            check(hasWindow("NotesCopilot"), "configured cold launch displays the main panel")
            let panel = app.windows.first(where: { $0.title == "NotesCopilot" })!
            check(!KeywordListener.shared.isRunning && !AXSlashWatcher.shared.isRunning && !SelectionWatcher.shared.isRunning,
                  "test launch does not start keyboard, AX, or selection services")

            closeWindows()
            let handled = (configured as NSApplicationDelegate).applicationShouldHandleReopen?(app, hasVisibleWindows: false)
            settle()
            check(handled != nil && hasWindow("NotesCopilot"), "reopening the running app restores a closed main panel")

            _ = (configured as NSApplicationDelegate).applicationShouldHandleReopen?(app, hasVisibleWindows: true)
            settle()
            check(hasWindow("NotesCopilot"), "reopening an already visible app does not toggle its panel away")

            panel.miniaturize(nil)
            settle()
            let wasMiniaturized = panel.isMiniaturized
            _ = (configured as NSApplicationDelegate).applicationShouldHandleReopen?(app, hasVisibleWindows: false)
            settle()
            check(wasMiniaturized && panel.isVisible && !panel.isMiniaturized,
                  "reopening the running app restores a minimized main panel")

            moveOffscreen(panel)
            let wasOffscreen = !reachable(panel)
            _ = (configured as NSApplicationDelegate).applicationShouldHandleReopen?(app, hasVisibleWindows: true)
            settle()
            check(wasOffscreen && reachable(panel), "reopening restores an offscreen panel title bar to a screen")

            let ordinaryFrame = panel.frame
            var oversizedFrame = ordinaryFrame
            oversizedFrame.size.height = NSScreen.screens[0].visibleFrame.height + 200
            panel.setFrame(oversizedFrame, display: false)
            moveOffscreen(panel)
            _ = (configured as NSApplicationDelegate).applicationShouldHandleReopen?(app, hasVisibleWindows: true)
            settle()
            check(reachable(panel), "oversized panel recovery keeps its title bar inside a screen")
            panel.setFrame(ordinaryFrame, display: false)

            closeWindows()
            let action = app.sendAction(Selector(("showPanel")), to: configured, from: nil)
            settle()
            check(action && hasWindow("NotesCopilot"), "Open Panel menu action displays a closed panel")

            configured.engine.output = "Synthetic preserved result"
            configured.engine.noteContext = "Synthetic preserved context"
            let showAgain = app.sendAction(Selector(("showPanel")), to: configured, from: nil)
            settle()
            check(showAgain && panel.isVisible && !panel.isMiniaturized,
                  "Open Panel menu action keeps an already visible panel open")
            check(configured.engine.output == "Synthetic preserved result" && configured.engine.noteContext == "Synthetic preserved context",
                  "Open Panel menu action preserves current result and context")

            panel.miniaturize(nil)
            settle()
            let minimizedBeforeToggle = panel.isMiniaturized
            let toggleAction = app.sendAction(Selector(("togglePanel")), to: configured, from: nil)
            settle()
            check(minimizedBeforeToggle && toggleAction && panel.isVisible && !panel.isMiniaturized,
                  "hotkey toggle action restores a minimized panel")

            configured.engine.output = "Synthetic preserved result"
            configured.engine.noteContext = "Synthetic preserved context"
            configured.showSettings()
            settle()
            check(hasWindow("NotesCopilot 设置") && !panel.isVisible,
                  "opening settings hides the floating main panel")
            check(configured.engine.output == "Synthetic preserved result" && configured.engine.noteContext == "Synthetic preserved context",
                  "opening settings preserves current result and context")

            let openSettings = app.windows.first { $0.title == "NotesCopilot 设置" && $0.isVisible }
            L10n.shared.select(.english)
            settle()
            check(openSettings?.title == "NotesCopilot Settings" && hasWindow("NotesCopilot Settings")
                  && app.mainMenu?.items.dropFirst().first?.submenu?.title == "Edit" && SettingsPage.general.title == "General & Diagnostics",
                  "switching to English refreshes the existing settings window and application menu")
            configured.showLibrary()
            settle()
            let openLibrary = app.windows.first { $0.title == "Note Library · NotesCopilot" && $0.isVisible }
            L10n.shared.select(.simplifiedChinese)
            settle()
            check(openLibrary?.title == "笔记库 · NotesCopilot" && openSettings?.title == "NotesCopilot 设置"
                  && app.mainMenu?.items.dropFirst().first?.submenu?.title == "编辑",
                  "switching back to Chinese refreshes already-open windows")
            check(configured.engine.output == "Synthetic preserved result" && configured.engine.noteContext == "Synthetic preserved context",
                  "changing the interface language preserves chat content")

            let unconfigured = try launch(configured: false)
            let launchDiag = unconfigured.startupState()
            check((launchDiag["chromeConnectionState"] as? String) == "noRelease" &&
                  (launchDiag["chromeWebStoreExtensionIDConfigured"] as? Bool) == false &&
                  launchDiag["chromeResidentServiceRunning"] == nil &&
                  launchDiag["proofreadModelPhase"] == nil &&
                  launchDiag["proofreadEnabled"] == nil &&
                  launchDiag["proofreadScope"] == nil &&
                  ChromeFieldRegistration().diagnosticSummary.contains("NCChromeWebStoreExtensionID"),
                  "startup diagnostics report Chrome Web Store extension ID status with all auto-proofreading fields removed")
            // Legacy proofreading preferences enabled in UserDefaults must never wake KeywordListener.
            do {
                let defaults = UserDefaults.standard
                let saved = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
                var legacy = saved
                legacy["nc.kw.enabled"] = false
                legacy["nc.slash.global"] = false
                legacy["nc.selai.enabled"] = false
                legacy["nc.proofread.enabled"] = true
                legacy["nc.proofread.review"] = true
                legacy["nc.proofread.scope"] = "global"
                legacy["nc.proofread.allEditors"] = true
                defaults.setVolatileDomain(legacy, forName: UserDefaults.argumentDomain)
                var tapCreated = false
                let listener = KeywordListener(accessibilityTrusted: { true }, tapFactory: { _ in tapCreated = true; return nil })
                listener.startIfNeeded()
                check(!tapCreated && !listener.isRunning,
                      "legacy auto-proofreading preferences enabled in UserDefaults never start KeywordListener")
                defaults.setVolatileDomain(saved, forName: UserDefaults.argumentDomain)
            }
            check(hasWindow("NotesCopilot 设置") && !hasWindow("NotesCopilot"), "unconfigured cold launch displays settings")
            let settings = app.windows.first(where: { $0.title == "NotesCopilot 设置" && $0.isVisible })!
            closeWindows()
            _ = (unconfigured as NSApplicationDelegate).applicationShouldHandleReopen?(app, hasVisibleWindows: false)
            settle()
            check(hasWindow("NotesCopilot 设置") && !hasWindow("NotesCopilot"), "unconfigured reopen restores settings")

            settings.miniaturize(nil)
            settle()
            let minimizedSettings = settings.isMiniaturized
            _ = (unconfigured as NSApplicationDelegate).applicationShouldHandleReopen?(app, hasVisibleWindows: false)
            settle()
            check(minimizedSettings && settings.isVisible && !settings.isMiniaturized, "unconfigured reopen restores minimized settings")

            moveOffscreen(settings)
            let settingsOffscreen = !reachable(settings)
            _ = (unconfigured as NSApplicationDelegate).applicationShouldHandleReopen?(app, hasVisibleWindows: true)
            settle()
            check(settingsOffscreen && reachable(settings), "unconfigured reopen restores offscreen settings")
            try await checkWritingTools()
            try await checkResultPreview()
            await checkStandaloneInstruction()
            if ProcessInfo.processInfo.environment["NC_TEST_TOOL_RESIZE"] == "1" { try await checkToolResize() }
            try await checkGlobalInputFields()
        } catch {
            check(false, "launch harness error: \(error.localizedDescription)")
        }
        closeWindows()
        UserDefaults.standard.removeObject(forKey: L10n.preferenceKey)
        print("NOTE  选区检查使用合成文稿与确定性的模型响应。")
        print(failed == 0 ? "全部通过：\(passed) 项" : "失败 \(failed) 项 / 共 \(passed + failed) 项")
        exit(failed == 0 ? 0 : 1)
    }
}
