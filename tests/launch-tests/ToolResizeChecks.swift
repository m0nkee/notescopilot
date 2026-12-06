import AppKit

extension LaunchTests {
    /// Opt-in WindowServer mouse input. Use a synthetic selection and capture only our window.
    static func checkToolResize() async throws {
        guard CGPreflightPostEventAccess(), let screen = NSScreen.screens.first else {
            check(false, "tool resize checks require permission to post mouse events and an available display")
            return
        }
        let source = "沿着海岸步道向北走，在白色灯塔旁汇合。"
        let heading = "灯塔路线"
        let code = "let route = \"" + String(repeating: "码头 · 松林 · 灯塔 ", count: 8) + "\""
        let markdown = "# " + heading + "\n\n- **集合**在码头。\n- 带上地图。\n\n```swift\n" + code + "\n```\n\n"
        let answer = markdown + (1...18).map {
            "第\($0)段　海岸步道从码头向北延伸。穿过松林后，白色灯塔就在右手边。到达山顶时，可以回望港口和来时的路。"
        }.joined(separator: "\n\n")
        let element = AXUIElementCreateApplication(getpid())
        let snapshot = NotesBridge.SelectionSnapshot(element: element, range: CFRange(location: 0, length: source.utf16.count),
            text: source, bounds: .zero, noteID: "resize-fixture", documentText: source)
        let bridge = NotesBridge(snapshotReader: { snapshot }, replacementWriter: { _, _, _, _ in nil })
        let request = SelectionAIRequest { _, _ in answer }
        let tools = SelectionAIPanel(request: request, notes: bridge, formatTitles: { ["Body"] })
        defer { tools.hide() }
        let bounds = screen.visibleFrame
        let anchor = CGRect(x: bounds.minX + 40, y: screen.frame.maxY - bounds.maxY + 60, width: 80, height: 18)
        tools.showLauncher(at: .init(element: element, range: snapshot.range, bounds: anchor))
        tools.openTools()
        try await Task.sleep(nanoseconds: 180_000_000)
        guard let window = NSApp.keyWindow as? SelectionKeyPanel else { check(false, "missing tools window"); return }
        check(window.maxSize == bounds.size, "the screen's usable area sets the maximum tool size")
        try captureResize("01-menu", window)

        let initial = window.frame
        try await dragMouse(in: window, from: CGPoint(x: initial.maxX - 1, y: initial.midY), dx: 180, dy: 0)
        let wide = window.frame
        check(wide.width > initial.width + 160 && wide.height == initial.height, "dragging the right edge widens the menu")
        try captureResize("02-menu-wide", window)

        sendToolKey("r", code: 15)
        check(tools.phase == .working && window.frame == wide, "generation keeps the resized menu frame")
        await request.task?.value
        try await Task.sleep(nanoseconds: 120_000_000)
        check(tools.phase == .review && window.frame == wide, "the long result opens in the user's frame")
        try captureResize("03-review", window)
        guard let root = window.contentView,
              let title = nativeViews(in: root).compactMap({ $0 as? NSTextField }).first(where: { $0.stringValue == heading }),
              let scroll = title.enclosingScrollView, let document = scroll.documentView else {
            check(false, "the review opens in a scrollable native Markdown preview")
            return
        }
        let initialViewportHeight = scroll.contentSize.height
        try await dragMouse(in: window, from: CGPoint(x: wide.maxX - 4, y: wide.minY + 4), dx: 80, dy: -180)
        let tall = window.frame
        check(tall.width > wide.width + 60 && tall.height > wide.height + 160, "dragging the bottom-right corner grows both dimensions")
        try captureResize("04-review-tall", window)
        check(scroll.contentSize.height > initialViewportHeight + 140, "a taller window shows more of the formatted result")
        let wideDocumentHeight = document.bounds.height
        let wideViewport = scroll.documentVisibleRect
        try await dragMouse(in: window, from: CGPoint(x: tall.minX + 1, y: tall.midY), dx: tall.width - 260, dy: 0)
        let narrow = window.frame
        let viewport = scroll.documentVisibleRect
        check(narrow.width == 320 && narrow.height == tall.height && narrow.maxX == tall.maxX,
              "dragging the left edge stops at the minimum width and keeps its right edge in place")
        print("TEXT  wide viewport=\(wideViewport.size) documentHeight=\(wideDocumentHeight), narrow viewport=\(viewport.size) documentHeight=\(document.bounds.height)")
        check(viewport.width < wideViewport.width && document.bounds.height > wideDocumentHeight && document.bounds.height > viewport.height,
              "the same result reflows into more lines at the narrower width")
        let codeField = nativeViews(in: root).compactMap { $0 as? NSTextField }.first { $0.stringValue == code }
        if let codeScroll = codeField?.enclosingScrollView, let codeDocument = codeScroll.documentView {
            let overflow = codeDocument.bounds.width - codeScroll.contentSize.width
            codeScroll.contentView.scroll(to: NSPoint(x: overflow, y: 0))
            codeScroll.reflectScrolledClipView(codeScroll.contentView)
            check(overflow > 0 && codeScroll.documentVisibleRect.minX > 0, "a long line of code scrolls horizontally inside the narrow preview")
        } else { check(false, "the preview preserves the complete line of code in its own scroll view") }
        try captureResize("05-review-narrow", window)
        let midpoint = NSPoint(x: viewport.midX, y: viewport.midY)
        let point = window.convertPoint(toScreen: document.convert(midpoint, to: nil))
        guard NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0) == window.windowNumber,
              let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -3000, wheel2: 0, wheel3: 0) else {
            check(false, "the result must be uncovered for a mouse-wheel test")
            return
        }
        let cursor = CGPoint(x: point.x, y: screen.frame.maxY - point.y)
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: cursor, mouseButton: .left)?.post(tap: .cghidEventTap)
        wheel.location = cursor
        wheel.post(tap: .cghidEventTap)
        try await Task.sleep(nanoseconds: 350_000_000)
        check(scroll.documentVisibleRect.minY > 0, "the mouse wheel scrolls the long result")
        try captureResize("06-review-scrolled", window)
        await checkResultToolbar(["Back to Tools", "Regenerate", "Follow Up", "Append", "Replace", "Copy Result"])

        try await dragMouse(in: window, from: CGPoint(x: narrow.midX, y: narrow.maxY - 20), dx: 40, dy: -20, resize: false)
        let moved = window.frame
        check(moved.size == narrow.size && moved.origin != narrow.origin, "dragging the header moves the window")
        guard chooseReviewMode("Edit", key: "E", in: window),
              let editor = nativeViews(in: root).compactMap({ $0 as? NSTextView }).first(where: { !$0.isFieldEditor && $0.isEditable }) else {
            check(false, "the native editor opens in the resized window")
            return
        }
        window.makeFirstResponder(editor)
        editor.insertText("（已编辑）", replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
        try await Task.sleep(nanoseconds: 100_000_000)
        check(tools.result.hasSuffix("（已编辑）") && window.firstResponder === editor && window.contentView === root && window.frame == moved,
              "typing in the native result editor keeps focus and the window frame")
        sendToolKey("\u{1b}", code: 53)
        sendToolKey("f", code: 3)
        check(tools.isComposingFollowUp && window.firstResponder is NSTextView && window.frame == moved,
              "F focuses the follow-up in the resized frame")
        try captureResize("07-follow-up", window)
        sendToolKey("\u{1b}", code: 53)
        check(tools.phase == .review && window.frame == moved, "Esc returns to the same sized result")
        let language = L10n.shared.language
        L10n.shared.select(.english)
        tools.chooseAnotherTool()
        await checkResultToolbar(["Proofread", "Polish", "Shorten"], row: "compact English editing tools")
        await checkResultToolbar(["Summarize", "Translate", "Explain"], row: "compact English reading tools")
        try captureResize("menu-narrow-en", window)
        sendToolKey("r", code: 15)
        await request.task?.value
        let bottom = CGPoint(x: moved.midX, y: moved.minY + 1)
        try await dragMouse(in: window, from: bottom, dx: 0, dy: moved.height - 80)
        check(window.frame.height == window.minSize.height, "the bottom edge stops at the review's minimum height")
        await checkResultToolbar(["Back to Tools", "Regenerate", "Follow Up", "Append", "Replace", "Copy Result"])
        try captureResize("review-minimum-en", window)
        L10n.shared.select(language)

        tools.openStandaloneInstruction()
        try await Task.sleep(nanoseconds: 150_000_000)
        let compact = window.frame
        check(compact.width == 340 && window.firstResponder is NSTextView, "a fresh standalone instruction gets its compact default and focus")
        try captureResize("08-standalone", window)
        let corner = CGPoint(x: window.frame.minX + 4, y: window.frame.minY + 4)
        try await dragMouse(in: window, from: corner, dx: -100, dy: -110)
        let standalone = window.frame
        check(standalone.width > compact.width + 80 && standalone.height > compact.height + 90, "the standalone panel accepts a corner drag")
        try captureResize("09-standalone-resized", window)
        tools.customInstruction = "写一段路线说明"
        tools.runCustom()
        await request.task?.value
        tools.beginFollowUp()
        check(tools.isComposingFollowUp && window.firstResponder is NSTextView && window.frame == standalone,
              "a standalone result and follow-up inherit the resized instruction frame")

        tools.openStandaloneInstruction()
        try await Task.sleep(nanoseconds: 150_000_000)
        let edge = CGPoint(x: window.frame.minX + 1, y: window.frame.midY)
        try await dragMouse(in: window, from: edge, dx: -60, dy: 0)
        let short = window.frame.size
        tools.customInstruction = "写一段路线说明"
        tools.runCustom()
        await request.task?.value
        check(window.frame.width == short.width && window.frame.height >= window.minSize.height && window.frame.height > short.height,
              "a width-only drag keeps its width when the result needs more height")
        tools.chooseAnotherTool()
        check(window.frame.size == short, "returning to the compact instruction restores the user's height")
    }

    private static func dragMouse(in window: NSWindow, from start: CGPoint, dx: CGFloat, dy: CGFloat, resize: Bool = true) async throws {
        guard NSWindow.windowNumber(at: start, belowWindowWithWindowNumber: 0) == window.windowNumber else {
            throw NSError(domain: "ToolResize", code: 1, userInfo: [NSLocalizedDescriptionKey: "The fixture's edge is covered at \(start)"])
        }
        let top = NSScreen.screens[0].frame.maxY
        let before = window.frame
        var ended = false
        let token = NotificationCenter.default.addObserver(forName: NSWindow.didEndLiveResizeNotification, object: window, queue: .main) { _ in
            MainActor.assumeIsolated { ended = true }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        // WindowServer's resize tracking loop runs on the main thread until mouse-up.
        try await Task.detached {
            let mouse = CGEventSource(stateID: .combinedSessionState)
            func post(_ type: CGEventType, _ progress: CGFloat) {
                let point = CGPoint(x: start.x + dx * progress, y: top - start.y - dy * progress)
                CGEvent(mouseEventSource: mouse, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
            }
            post(.mouseMoved, 0)
            try await Task.sleep(nanoseconds: 50_000_000)
            post(.leftMouseDown, 0)
            for step in 1...8 {
                try await Task.sleep(nanoseconds: 30_000_000)
                post(.leftMouseDragged, CGFloat(step) / 8)
            }
            post(.leftMouseUp, 1)
        }.value
        try await Task.sleep(nanoseconds: 150_000_000)
        print("DRAG  \(before) → \(window.frame), NSWindowDidEndLiveResize=\(ended)")
        check(ended == resize && window.screen?.visibleFrame.contains(window.frame) == true,
              resize ? "AppKit completes a native live resize inside the display" : "AppKit moves the window without resizing")
    }

    private static func captureResize(_ name: String, _ window: NSWindow) throws {
        guard let path = ProcessInfo.processInfo.environment["NC_SELECTION_PREVIEWS"] else { return }
        let directory = URL(fileURLWithPath: path).appendingPathComponent("resize")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        window.displayIfNeeded()
        let shot = Process()
        shot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        shot.arguments = ["-x", "-o", "-l", String(window.windowNumber), directory.appendingPathComponent(name + ".png").path]
        try shot.run()
        shot.waitUntilExit()
        check(shot.terminationStatus == 0, "captured window \(name) at \(window.frame.size)")
    }
}
