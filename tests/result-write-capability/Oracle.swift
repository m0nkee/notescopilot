import AppKit
import Combine
import Carbon

extension Fixture {
    nonisolated(unsafe) static var identityAvailable = true
    @MainActor static var notices = [String]()
    @MainActor static var scripts = [String]()
    @MainActor static var formats = [String]()

    static func noteID() -> String? { identityAvailable ? "isolated-note" : nil }

    @MainActor static func registerNotice(_ notice: NSPanel) {
        notice.identifier = NSUserInterfaceItemIdentifier("isolated-slash-notice-\(UUID())")
    }

    static func script(_ source: String) -> String? {
        MainActor.assumeIsolated { scripts.append(source) }
        return nil
    }

    static func dispatchNotesPaste() {
        MainActor.assumeIsolated { writes.append("legacy Notes paste keystroke") }
    }

    static func runFormat(_ style: FormatStyle) -> Bool {
        MainActor.assumeIsolated { formats.append(style.rawValue) }
        return true
    }
}

@MainActor
private final class CommandTrial {
    static let prefix = "审批留成 😀 前缀 "
    static let suffix = " 后缀 🧪\n保留富文本"
    let label: String
    let token: String
    let trial: Trial
    let start: NSRange
    let original: NSAttributedString
    let boardBefore: [[String: Data]]
    let boardVersion: Int
    let delegate = AppDelegate(startBackgroundServices: false)
    var errors = [String]()
    var engineNotices = [String]()
    var publisher: AnyCancellable?
    var windowIDs = [String]()
    var findings = [String]()

    var editor: Editor { trial.a }
    var engine: ChatEngine { delegate.engine }

    init(_ label: String, token: String = "/insert ", output: String = "**Generated** 🧩") {
        self.label = label
        self.token = token
        trial = Trial(label, text: Self.prefix + token + Self.suffix)
        start = NSRange(location: (Self.prefix + token).utf16.count, length: 0)
        let text = NSMutableAttributedString(attributedString: trial.a.original)
        text.addAttributes([.foregroundColor: NSColor.purple, .link: URL(string: "https://fixture.invalid/prefix")!],
                           range: NSRange(location: 0, length: Self.prefix.utf16.count))
        text.addAttributes([.font: NSFont.boldSystemFont(ofSize: 17), .foregroundColor: NSColor.red],
                           range: NSRange(location: start.location, length: Self.suffix.utf16.count))
        original = text
        trial.a.view.textStorage?.setAttributedString(text)
        trial.a.view.setSelectedRange(start)
        trial.a.history.removeAllActions()
        Fixture.scope = NotesBridge.notesBundleID
        Fixture.notices = []
        Fixture.scripts = []
        Fixture.formats = []
        Fixture.identityAvailable = true
        let item = NSPasteboardItem()
        item.setString("isolated plain pasteboard", forType: .string)
        item.setData(Data("isolated rich pasteboard".utf8), forType: .rtf)
        let other = NSPasteboardItem()
        other.setData(Data([0x01, 0x10]), forType: .init("local.notescopilot.fixture"))
        Fixture.board.clearContents()
        Fixture.board.writeObjects([item, other])
        boardBefore = Self.clipboard()
        boardVersion = Fixture.board.changeCount
        engine.seedResult(output)
        NSApp.delegate = delegate
        publisher = engine.$lastError.dropFirst().compactMap { $0 }.sink { [weak self] in self?.engineNotices.append($0) }
    }

    static func clipboard() -> [[String: Data]] {
        (Fixture.board.pasteboardItems ?? []).map { item in
            Dictionary(uniqueKeysWithValues: item.types.compactMap { type in item.data(forType: type).map { (type.rawValue, $0) } })
        }
    }

    func execute(target: NotesBridge.SelectionSnapshot?, explicit: Bool = false, expected: String? = nil) {
        let command = explicit
            ? AXSlashWatcher.suggestCandidates(for: token).first
            : AXSlashWatcher.matchAXSlashTail(Self.prefix + token)?.cmd
        guard let command, let target else { errors.append("fixture did not identify command or target"); return }
        KeywordListener.performGlobalSlash(command, deleteCount: token.count, target: target,
                                           expectedToken: expected ?? token, isExplicitSelection: explicit)
    }

    var target: NotesBridge.SelectionSnapshot? { NotesBridge.shared.readTextSnapshot() }

    func check(_ condition: @autoclosure () -> Bool, _ reason: String) {
        if !condition() { errors.append(reason) }
    }

    func preserved(notices: Int, selection: NSRange? = nil) {
        check(editor.body == original, "command, document prefix/suffix or rich text changed")
        check(editor.selection == (selection ?? start), "source selection changed")
        check(trial.b.body == trial.b.original && trial.c.body == trial.c.original, "other field changed")
        check(Self.clipboard() == boardBefore && Fixture.board.changeCount == boardVersion, "clipboard bytes or generation changed")
        check(Fixture.requests.isEmpty && Fixture.writes.isEmpty, "selection or edit dispatched")
        check(Fixture.scripts.isEmpty, "an AppleScript action was attempted")
        check(Fixture.formats.isEmpty, "format action was attempted")
        check(!editor.history.canUndo, "a host edit added undo history")
        check(Fixture.notices.count + engineNotices.count == notices, "unexpected number of notices")
    }

    func finish() -> Bool {
        let row: [String: Any] = [
            "case": label, "passed": errors.isEmpty, "errors": errors, "notices": Fixture.notices,
            "engine_notices": engineNotices, "requests": Fixture.requests, "writes": Fixture.writes,
            "formats": Fixture.formats, "script_count": Fixture.scripts.count, "before": original.string, "after": editor.body.string,
            "rich_equal": editor.body == original, "selection_before": [start.location, start.length],
            "selection_after": [editor.selection.location, editor.selection.length], "board_equal": Self.clipboard() == boardBefore,
            "board_version_before": boardVersion, "board_version_after": Fixture.board.changeCount,
            "windows_closed": windowIDs, "analysis": findings, "app_active": NSApp.isActive,
        ]
        print("RESULT " + String(decoding: try! JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), as: UTF8.self))
        return errors.isEmpty
    }
}

#if !DRAFT_ORACLE
@main @MainActor
private struct Oracle {
    static func main() async {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        UserDefaults.standard.set(SelectionScope.global.rawValue, forKey: SelectionScope.defaultsKey)
        var passed = true

        func run(_ label: String, token: String = "/insert ", output: String = "**Generated** 🧩",
                 _ test: (CommandTrial) async -> Void) async {
            let trial = CommandTrial(label, token: token, output: output)
            await test(trial)
            trial.check(!NSApp.isActive && NSApp.windows.allSatisfy { !$0.isVisible && !$0.isKeyWindow },
                        "fixture showed or activated a window")
            for window in NSApp.windows {
                if window.identifier == nil {
                    window.identifier = NSUserInterfaceItemIdentifier("isolated-oracle-panel-\(UUID())")
                }
                trial.windowIDs.append(window.identifier!.rawValue)
                window.close()
                trial.check(!window.isVisible && !window.isKeyWindow && !window.isMainWindow, "fixture window remained open")
            }
            passed = trial.finish() && passed
        }
        for (token, explicit) in [("/insert ", false), ("／插入笔记 ", false), ("/ins ", false), ("/insert", true)] {
            await run("blocked-\(token)-\(explicit)", token: token) { t in
                let target = t.target
                t.execute(target: target, explicit: explicit)
                try? await Task.sleep(nanoseconds: 1_300_000_000)
                if !explicit { t.execute(target: target) }
                t.preserved(notices: 1)
                t.check(t.engine.output == "**Generated** 🧩", "result changed")
            }
        }
        await run("empty-result", output: " \n ") { t in
            t.execute(target: t.target)
            t.preserved(notices: 1)
        }
        await run("empty-explicit-save", token: "/savenote ", output: " \n ") { t in
            t.execute(target: t.target)
            t.preserved(notices: 1)
        }
        await run("stale-caret") { t in
            let target = t.target
            let moved = NSRange(location: 1, length: 0)
            t.editor.view.setSelectedRange(moved)
            t.execute(target: target)
            t.preserved(notices: 0, selection: moved)
        }
        await run("lost-focus") { t in
            let target = t.target
            Fixture.current = t.trial.c
            t.execute(target: target)
            t.preserved(notices: 0)
        }
        await run("wrong-token") { t in
            t.execute(target: t.target, expected: "/save ")
            t.preserved(notices: 0)
        }
        await run("ime-marked") { t in
            let target = t.target
            t.editor.markedRange = NSRange(location: 0, length: 1)
            t.execute(target: target)
            t.preserved(notices: 0)
        }
        await run("ime-candidate-open") { t in
            let target = t.target
            Fixture.inputSource = .chineseIME
            Fixture.candidate = false
            t.execute(target: target)
            t.preserved(notices: 0)
        }
        await run("identity-expired") { t in
            let target = t.target
            Fixture.identityAvailable = false
            t.execute(target: target)
            t.preserved(notices: 0)
        }
        await run("chinese-interface") { t in
            L10n.shared.select(.simplifiedChinese)
            t.execute(target: t.target)
            t.preserved(notices: 1)
            t.check(Fixture.notices == ["无法在备忘录中原位插入，已保留命令。"], "missing localized failure")
            L10n.shared.select(.english)
        }
        await run("inspection-caret-and-selection") { t in
            for language: AppLanguage in [.english, .simplifiedChinese] {
                L10n.shared.select(language)
                t.editor.view.setSelectedRange(t.start)
                let caret = WritingToolsInspection.report(for: .current)
                t.editor.view.setSelectedRange(Editor.target)
                let selection = WritingToolsInspection.report(for: .current)
                t.findings += [caret, selection]
                let languageIsEnglish = language == .english
                let caretCopy = languageIsEnglish ? "draft an instruction and copy the result" : "输入指令生成草稿，再复制结果"
                let selectionCopy = languageIsEnglish ? "press C to copy the result" : "按 C 复制结果"
                t.check(caret.contains(caretCopy) && selection.contains(selectionCopy),
                        "inspection did not distinguish a readable target from a writable one")
            }
            L10n.shared.select(.english)
            t.editor.view.setSelectedRange(t.start)
            t.preserved(notices: 0)
        }
        await run("review-and-chat-keys-pass-through") { t in
            t.editor.view.setSelectedRange(Editor.target)
            let target = InstructionInsertionTarget.capture(in: .current)
            t.check(target?.canReplace == true, "known selection could not bind")
            t.editor.view.setSelectedRange(t.start)
            let selection = SelectionAIPanel()
            selection.presentOffscreen = { _ in }
            selection.seedReview("review fixture", target: target)
            t.engine.seedResult("chat fixture", target: target)
            t.check(["a", "i", "r"].allSatisfy { !selection.oracleKey($0) },
                    "an unavailable review action consumed an ordinary key")
            for intent: ResultWriteAction in [.insert, .replace] {
                t.check(!selection.performResultKey(intent) && !t.engine.performResultKey(intent),
                        "an unavailable panel action consumed a modified key")
                let empty = await target?.write(intent, text: " \n ", isValid: { true })
                t.check(empty?.message?.contains("result available to write") == true, "empty output returned a success receipt")
            }
            t.preserved(notices: 0)
            selection.copyPreview(to: Fixture.board)
            t.check(Fixture.board.string(forType: .string) == "review fixture", "explicit result copy was blocked")
        }
        await run("unrelated-format", token: "/bold ") { t in
            t.execute(target: t.target)
            t.check(t.editor.body.string == CommandTrial.prefix + CommandTrial.suffix &&
                    Fixture.formats == ["bold"] && Fixture.writes.count == 1 && Fixture.requests.count == 1,
                    "ordinary slash format did not clear only its own token and dispatch once")
        }
        await run("explicit-save", token: "/savenote ") { t in
            t.execute(target: t.target)
            t.check(t.editor.body.string == CommandTrial.prefix + CommandTrial.suffix &&
                    Fixture.scripts.count == 1 && Fixture.scripts.first?.contains("make new note") == true,
                    "explicit save did not reach its independent create path")
        }
        NSApp.delegate = nil
        Fixture.board.releaseGlobally()
        exit(passed ? 0 : 1)
    }
}
#endif
