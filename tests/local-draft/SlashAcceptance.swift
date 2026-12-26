import AppKit
import SwiftUI

@MainActor
enum SlashAcceptance {
    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private static func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw Failure(message) }
    }

    private static func save(_ view: NSView, to url: URL) throws {
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw Failure("missing slash bitmap") }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])?.write(to: url)
    }

    static func run(port: UInt16, work: URL, output: URL) async throws {
        let previousTemplates = TemplateStore.templates
        let previousImported = TemplateStore.notesTemplates
        let previousCommands = CustomAICommandStore.commands
        let previousProfiles = ProfileStore.defaults
        let previousChat = ChatSessionStore.defaults
        let defaults = UserDefaults(suiteName: "local.notescopilot.slash-fixture." + UUID().uuidString)!
        ProfileStore.defaults = defaults
        ChatSessionStore.defaults = defaults
        defer {
            TemplateStore.templates = previousTemplates
            TemplateStore.updateNotesTemplates(previousImported)
            CustomAICommandStore.commands = previousCommands
            ProfileStore.defaults = previousProfiles
            ChatSessionStore.defaults = previousChat
        }
        let profile = ModelProfile(name: "Slash fixture", baseURL: "http://127.0.0.1:\(port)/v1", model: "slash-fixture")
        defaults.setVolatileDomain([
            "nc.profiles": try JSONEncoder().encode([profile]),
            "nc.activeProfileID": profile.id.uuidString
        ], forName: UserDefaults.argumentDomain)
        try "success".write(to: work.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
        let capture = work.appendingPathComponent("capture.jsonl")
        func bodies() -> [String] {
            let raw = (try? String(contentsOf: capture, encoding: .utf8)) ?? ""
            return raw.split(separator: "\n").map(String.init)
        }

        TemplateStore.templates = [.init(name: "polish", content: "legacy-static-marker")]
        TemplateStore.updateNotesTemplates([])
        CustomAICommandStore.commands = (1...7).map { .init(name: "polish\($0)", prompt: "explicit-ai-marker-\($0)") }
        let engine = ChatEngine()
        defer { engine.stop() }
        engine.setContext("pending-panel-material", source: "fixture")
        var scanning = false
        var note = "verified-note-marker /PoLiSh"
        let element = AXUIElementCreateApplication(getpid())
        func snapshot(_ document: String) -> NotesBridge.SelectionSnapshot {
            .init(element: element, range: .init(location: document.utf16.count, length: 0), text: "",
                  bounds: .zero, noteID: "slash-fixture-note", documentText: document)
        }
        var accepted: [SlashCommand] = []
        let native = SlashSuggestPanel()
        defer { native.hide() }
        native.fixtureHost = .init(snapshot: { snapshot(note) }, scanning: { scanning }, dispatch: { command, target, token in
            accepted.append(command)
            switch command.action {
            case .run(let instruction):
                engine.runNotesCommand(instruction, target: snapshot(String(target.documentText.dropLast(token.count))))
            case .insertTemplate(let template):
                note = String(target.documentText.dropLast(token.count)) + template.content
            default: break
            }
        })
        func show(_ query: String, requiresConfirmation: Bool = false) {
            note = "verified-note-marker " + query
            native.update(query: query, cursorRect: nil, requiresConfirmation: requiresConfirmation)
        }
        func key(_ code: UInt16) async throws {
            try require(native.routeKeyIfVisible(code), "Notes did not handle key \(code)")
            await Task.yield()
        }
        let baseline = bodies().count
        show("/PoLiSh")
        try await key(36)
        try require(accepted.isEmpty && note.hasSuffix("/PoLiSh"), "bare Return dispatched truncated Notes selection")
        show("/pOl ")
        try await key(36)
        try require(accepted.isEmpty && note.hasSuffix("/pOl "), "space then Return changed ambiguous prefix")
        try await key(126)
        if let view = native.fixtureContent { try save(view, to: output.appendingPathComponent("slash-notes-long-menu.png")) }
        try await key(36)
        try await Task.sleep(for: .milliseconds(30))
        try require(note.hasSuffix("legacy-static-marker") && accepted.count == 1 && bodies().count == baseline,
                    "direction selection did not choose old static template without a request")

        show("/polish ")
        guard let table = native.fixtureTable, let window = table.window else { throw Failure("missing native Notes table") }
        let row = table.numberOfRows - 1
        table.scrollRowToVisible(row)
        let rect = table.rect(ofRow: row)
        let point = table.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
        guard let mouse = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
                                            windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                                            clickCount: 1, pressure: 1) else { throw Failure("missing mouse fixture") }
        table.mouseDown(with: mouse)
        try require(note.hasSuffix("legacy-static-marker") && accepted.count == 2 && bodies().count == baseline,
                    "mouse could not choose the last, non-AI row")

        show("/polish3")
        try require(native.routeKeyIfVisible(36), "did not queue Notes command")
        show("/polish4")
        try await Task.sleep(for: .milliseconds(30))
        try require(accepted.count == 2 && note.hasSuffix("/polish4"), "queued Return dispatched a stale input")
        scanning = true
        show("/polish ")
        try await key(125)
        try await key(36)
        table.mouseDown(with: mouse)
        try require(accepted.count == 2 && note.hasSuffix("/polish "), "scan dispatched or consumed the Notes token")
        scanning = false
        TemplateStore.updateNotesTemplates([.init(name: "polish", content: "rescanned-static-marker", sourceNotesID: "scan-note")])
        show("/polish ")
        try await key(36)
        try require(accepted.count == 2, "bare Return re-used a Notes choice after scan")
        try await key(126)
        try await key(36)
        try await Task.sleep(for: .milliseconds(30))
        try require(note.hasSuffix("rescanned-static-marker"), "explicit Notes choice did not select refreshed template")
        show("/POLISH3 ", requiresConfirmation: true)
        try await key(36)
        try require(accepted.count == 3, "a token typed during scan auto-selected after scan")
        try await key(125)
        try await key(36)
        for _ in 0..<80 where bodies().count == baseline { try await Task.sleep(for: .milliseconds(15)) }
        try require(bodies().count == baseline + 1 && bodies().last?.contains("explicit-ai-marker-3") == true &&
                    bodies().last?.contains("verified-note-marker") == true &&
                    bodies().last?.contains("pending-panel-material") == false && engine.noteContext == "pending-panel-material",
                    "only the explicit Notes AI command should send its own note context")

        var task = ""
        var selected = -1
        var rows: [SlashCommand] = []
        var mouseChoice: ((SlashCommand) -> Void)?
        var panelChoices: [SlashCommand] = []
        let promptView = PromptTextView(text: Binding(get: { task }, set: { task = $0 }), commands: buildSlashCommands,
                                        isScanningTemplates: { scanning }, onSuggestions: { visible, index, accept in
            rows = visible
            if let index { selected = index }
            mouseChoice = accept
        }, onMove: { delta in
            selected = selected == -1 ? (delta > 0 ? 0 : rows.count - 1) : (selected + delta + rows.count) % rows.count
        }, onAccept: { command in
            panelChoices.append(command)
            if case .run(let instruction) = command.action { engine.run(prompt: instruction.prompt(for: "")) }
        }, onRun: {}, onCancelSuggestions: {}, selectedIndex: { selected })
        let coordinator = promptView.makeCoordinator()
        let editor = NSTextView()
        coordinator.textView = editor
        editor.delegate = coordinator
        func type(_ text: String) {
            editor.string = text
            editor.setSelectedRange(.init(location: text.utf16.count, length: 0))
            coordinator.textDidChange(.init(name: NSText.didChangeNotification, object: editor))
        }
        let enter = #selector(NSResponder.insertNewline(_:))
        scanning = true
        type("unsent draft /POLISH ")
        let old = try rows.first.map { ($0, mouseChoice) }.unwrap("no main panel rows")
        editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
        editor.doCommand(by: enter)
        old.1?(old.0)
        try require(panelChoices.isEmpty && task == "unsent draft /POLISH ", "scan changed main panel task")
        scanning = false
        TemplateStore.updateNotesTemplates([.init(name: "polish", content: "panel-rescan-marker", sourceNotesID: "scan-note")])
        type("unsent draft /pOl")
        old.1?(old.0)
        editor.doCommand(by: enter)
        try require(panelChoices.isEmpty && task == "unsent draft /pOl", "old main panel mouse choice or bare Return dispatched")
        editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
        editor.doCommand(by: enter)
        try require(panelChoices.count == 1, "native main panel direction and Return did not accept")
        type("new unsent /templates polish")
        guard let template = rows.first else { throw Failure("main panel did not rediscover colliding template") }
        mouseChoice?(template)
        try require(panelChoices.count == 2 && task == "new unsent /templates polish", "main panel mouse choice lost unsent draft")
        if case .insertTemplate(let latest) = panelChoices.last?.action {
            try require(latest.content == "panel-rescan-marker", "main panel chose stale template body")
        } else { throw Failure("main panel mouse selected the wrong action") }
        for _ in 0..<80 where engine.busy { try await Task.sleep(for: .milliseconds(15)) }
        try require(!engine.busy, "The explicit main panel request did not settle")
        let beforeExact = bodies().count
        TemplateStore.templates.append(.init(name: "daily", content: "unique-exact-template"))
        CustomAICommandStore.commands.append(.init(name: "dailyAI", prompt: "must-not-send-prefix-match"))
        show("/DAILY")
        try await key(36)
        try await Task.sleep(for: .milliseconds(30))
        try require(note.hasSuffix("unique-exact-template"), "a grouped Notes AI prefix displaced the exact template")
        type("/DAILY")
        editor.doCommand(by: enter)
        if case .insertTemplate(let exact) = panelChoices.last?.action {
            try require(panelChoices.count == 3 && exact.content == "unique-exact-template" && bodies().count == beforeExact,
                        "the main panel dispatched an AI prefix instead of the exact template")
        } else { throw Failure("main panel did not default to the unique exact template") }

        show("/DAILY")
        type("/DAILY")
        TemplateStore.updateNotesTemplates([.init(name: "daily", content: "exact-rescan-marker", sourceNotesID: "daily-scan")])
        show("/DAILY")
        try await key(36)
        editor.doCommand(by: enter)
        try require(note.hasSuffix("/DAILY") && accepted.count == 5 && panelChoices.count == 3,
                    "refreshing the sole exact choice did not invalidate its old selection")
        try await key(126)
        try await key(36)
        editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
        editor.doCommand(by: enter)
        try await Task.sleep(for: .milliseconds(30))
        if case .insertTemplate(let refreshed) = panelChoices.last?.action {
            try require(panelChoices.count == 4 && refreshed.content == "exact-rescan-marker" &&
                        note.hasSuffix("exact-rescan-marker") && bodies().count == beforeExact,
                        "new keyboard selections did not use the refreshed exact template")
        } else { throw Failure("the refreshed explicit selection dispatched a non-template") }
        print("SLASH: native Notes table keyboard and mouse, full-catalogue collisions, stale input, scan, main-panel editor and isolated requests passed")
    }
}

private extension Optional {
    func unwrap(_ error: String) throws -> Wrapped {
        guard let self else { throw NSError(domain: error, code: 1) }
        return self
    }
}
