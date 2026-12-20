import AppKit
import Accessibility
import Carbon.HIToolbox

// MARK: - Apple Notes 桥接（复刻 ProNotes 的三通道思路：AX 读取 + AppleScript 写入）

enum NotesAccessIssue: Equatable {
    case accessibilityRequired, automationDenied, identityUnavailable

    var message: String {
        switch self {
        case .accessibilityRequired:
            return L10n.text("Notes access requires Accessibility permission. Allow NotesCopilot in System Settings → Privacy & Security → Accessibility, then return to the body of the note and try again.")
        case .automationDenied:
            return L10n.text("Automation access to Notes was denied. Allow NotesCopilot to control Notes in System Settings → Privacy & Security → Automation.")
        case .identityUnavailable:
            return L10n.text("Couldn't identify the current note. Select a single note, click its body, and try again.")
        }
    }

    var needsAutomationSettings: Bool { self == .automationDenied }
}

final class NotesBridge {
    static let shared = NotesBridge()
    static let notesBundleID = "com.apple.Notes"
    static let accessChangedNotification = Notification.Name("nc.notesAccessChanged")

    private let snapshotReader: (() -> SelectionSnapshot?)?
    private let replacementWriter: ((SelectionSnapshot, CFRange, String, String?) -> String?)?
    private let activationScheduler: ((@escaping () -> Void) -> Void)?
    private let trustChecker: () -> Bool
    private let identityReader: (() -> (id: String?, errorNumber: Int?))?
    private var identityIssue: NotesAccessIssue?
    private var publishedAccessIssue: NotesAccessIssue?

    init(snapshotReader: (() -> SelectionSnapshot?)? = nil,
         replacementWriter: ((SelectionSnapshot, CFRange, String, String?) -> String?)? = nil,
         activationScheduler: ((@escaping () -> Void) -> Void)? = nil,
         trustChecker: @escaping () -> Bool = { AXIsProcessTrusted() },
         identityReader: (() -> (id: String?, errorNumber: Int?))? = nil) {
        self.snapshotReader = snapshotReader
        self.replacementWriter = replacementWriter
        self.activationScheduler = activationScheduler
        self.trustChecker = trustChecker
        self.identityReader = identityReader
    }

    // MARK: 辅助功能权限

    var canIdentifyNoteWithoutPrompt: Bool {
        if snapshotReader != nil || identityReader != nil { return true }
        let target = NSAppleEventDescriptor(bundleIdentifier: Self.notesBundleID)
        return AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, false) == noErr
    }

    var isTrusted: Bool { trustChecker() }
    var hasInjectedWriteback: Bool { snapshotReader != nil && replacementWriter != nil }

    var accessIssue: NotesAccessIssue? { isTrusted ? identityIssue : .accessibilityRequired }

    /// 只刷新辅助功能状态；不会发送 AppleEvent 或触发 Notes 自动化授权。
    @discardableResult
    func refreshAccessIssue() -> NotesAccessIssue? {
        let issue = accessIssue
        if issue != publishedAccessIssue {
            publishedAccessIssue = issue
            NotificationCenter.default.post(name: Self.accessChangedNotification, object: self)
        }
        return issue
    }

    /// 当前前台应用是否为 Apple Notes（行首 Markdown 扩展只应往 Notes 里触发，与 ProNotes 一致）
    static func isFrontmostNotes() -> Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == notesBundleID
    }

    // MARK: Deeplink（对应 ProNotes 的 copySelectedNoteLink / CopyDeeplinkButton / _openURL）

    /// 用 AppleScript 读 Notes 当前选中笔记的 identifier（证据：`set selectedNote to (get selection as record)`）
    func selectedNoteID() -> String? {
        let result = identityReader?() ?? Self.readSelectedNoteIdentity()
        if result.errorNumber == nil,
           let id = result.id?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
            identityIssue = nil
            refreshAccessIssue()
            return id
        }
        identityIssue = result.errorNumber == -1743 ? .automationDenied : .identityUnavailable
        refreshAccessIssue()
        return nil
    }

    /// Query the visible name and ID together so a new note can never supply
    /// the old selection's title. The preflight never asks for Automation.
    func title(ofSelectedNote id: String) -> String? {
        guard canIdentifyNoteWithoutPrompt else { return nil }
        let source = """
        tell application "Notes"
            set picked to selection
            if (count of picked) is not 1 then return {}
            set n to item 1 of picked
            return {id of n, name of n}
        end tell
        """
        var error: NSDictionary?
        guard let pair = NSAppleScript(source: source)?.executeAndReturnError(&error),
              error == nil, pair.numberOfItems == 2, pair.atIndex(1)?.stringValue == id else { return nil }
        return pair.atIndex(2)?.stringValue
    }

    /// 只保留身份及错误码用于诊断，不记录笔记、脚本或系统返回的原始错误描述。
    // Notes returns a list of object specifiers. Recent macOS versions already
    // put the persistent note ID in that specifier. Read a fresh selection on
    // every check; reusing the compiled query does not retain a selected note.
    private static let selectionScript = NSAppleScript(source: "tell application \"Notes\" to get selection")

    /// Non-prompting, strictly bounded direct Apple Event query for Notes'
    /// current single-note selection (`x-coredata://...`). Never prompts for
    /// Automation and returns nil on timeout, multi-selection, or error.
    func selectedNoteIDWithoutPrompt(timeout: TimeInterval) -> String? {
        guard timeout > 0 else { return nil }
        if let identityReader {
            let result = identityReader()
            guard result.errorNumber == nil,
                  let id = result.id?.trimmingCharacters(in: .whitespacesAndNewlines),
                  id.hasPrefix("x-coredata://") else { return nil }
            return id
        }
        guard canIdentifyNoteWithoutPrompt else { return nil }
        return Self.sendBoundedSelectionEvent(timeout: timeout)
    }

    private static func sendBoundedSelectionEvent(timeout: TimeInterval) -> String? {
        let target = NSAppleEventDescriptor(bundleIdentifier: notesBundleID)
        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(kAECoreSuite),
            eventID: AEEventID(kAEGetData),
            targetDescriptor: target,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        var nullDesc = AEDesc()
        guard AECreateDesc(typeNull, nil, 0, &nullDesc) == noErr else { return nil }
        defer { AEDisposeDesc(&nullDesc) }
        var propCode: DescType = 0x73656c6e // 'seln'
        var propDesc = AEDesc()
        guard AECreateDesc(typeType, &propCode, MemoryLayout<DescType>.size, &propDesc) == noErr else { return nil }
        defer { AEDisposeDesc(&propDesc) }
        var specDesc = AEDesc()
        guard CreateObjSpecifier(DescType(typeProperty), &nullDesc, DescType(formPropertyID), &propDesc, false, &specDesc) == noErr else {
            return nil
        }
        event.setParam(NSAppleEventDescriptor(aeDescNoCopy: &specDesc), forKeyword: AEKeyword(keyDirectObject))
        let ticks = max(1, min(4, Int((timeout * 60).rounded(.down))))
        var reply = AEDesc()
        let status = AESendMessage(event.aeDesc, &reply, AESendMode(kAEWaitReply | kAENeverInteract), ticks)
        guard status == noErr else { return nil }
        let descriptor = NSAppleEventDescriptor(aeDescNoCopy: &reply)
        if let errorNumber = descriptor.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber))?.int32Value,
           errorNumber != 0 {
            return nil
        }
        guard let direct = descriptor.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)) else { return nil }
        return noteID(inSelection: direct)
    }

    static func noteID(inSelection reply: NSAppleEventDescriptor) -> String? {
        let noteClass: DescType = 0x6e6f7465 // 'note' in the Notes scripting dictionary
        guard reply.descriptorType == typeAEList, reply.numberOfItems == 1,
              let item = reply.atIndex(1), item.descriptorType == typeObjectSpecifier,
              let kind = item.forKeyword(AEKeyword(keyAEDesiredClass)), kind.descriptorType == typeType,
              kind.typeCodeValue == noteClass,
              let form = item.forKeyword(AEKeyword(keyAEKeyForm)), form.descriptorType == typeEnumerated,
              form.enumCodeValue == formUniqueID,
              let key = item.forKeyword(AEKeyword(keyAEKeyData)), key.descriptorType == typeUnicodeText,
              let id = key.stringValue, id.hasPrefix("x-coredata://") else { return nil }
        return id
    }

    private static func readSelectedNoteIdentity() -> (id: String?, errorNumber: Int?) {
        if Thread.isMainThread, let selectionScript {
            var error: NSDictionary?
            let reply = selectionScript.executeAndReturnError(&error)
            if let error { return (nil, (error[NSAppleScript.errorNumber] as? NSNumber)?.intValue ?? 0) }
            if reply.descriptorType == typeAEList, reply.numberOfItems != 1 { return (nil, nil) }
            if let id = noteID(inSelection: reply) { return (id, nil) }
        }
        // Keep the property-based lookup for alternative specifier forms. The
        // shared NSAppleScript is only accessed on the main thread.
        let script = """
        tell application "Notes"
            set selectedNotes to selection
            if (count of selectedNotes) is not 1 then return ""
            return id of item 1 of selectedNotes
        end tell
        """
        guard let s = NSAppleScript(source: script) else { return (nil, nil) }
        var err: NSDictionary?
        let out = s.executeAndReturnError(&err)
        if let err { return (nil, (err[NSAppleScript.errorNumber] as? NSNumber)?.intValue ?? 0) }
        return (out.stringValue, nil)
    }

    /// 生成 notes:// deeplink 并复制到剪贴板；返回是否成功
    @discardableResult
    func copySelectedNoteLink() -> Bool {
        guard let id = selectedNoteID() else { return false }
        let link = Self.deeplink(forNoteID: id)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(link, forType: .string)
        return true
    }

    /// notes:// deeplink 构造（notes://show_note?paster=<identifier> 可直接打开对应笔记）
    static func deeplink(forNoteID id: String) -> String {
        "notes://show_note?paster=" + id
    }

    func requestTrust() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    func openAccessibilityPrefs() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    func openAutomationPrefs() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!)
    }

    // MARK: 通过 AX API 读取 Notes 中的选中文本

    /// 复刻 ProNotes 的行为：读取「最近活跃的非本应用」（通常为 Notes）
    /// 的聚焦 UI 元素的 kAXSelectedTextAttribute。
    func readSelectedText() -> String? {
        guard let app = FrontmostTracker.shared.lastForeignApp else { return nil }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focused = focusedRef else { return nil }
        let element = unsafeBitCast(focused, to: AXUIElement.self)
        var selRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &selRef) == .success,
              let sel = selRef else { return nil }
        return sel as? String
    }

    /// AI 上下文自动带入：选中优先，无选中时光标所在段落。
    /// 解决「/命令弹面板没自动输入上下文」的体验问题：
    /// - 有选中 → 用选中（与 ProNotes selection 一致）
    /// - 无选中 → 光标前最近的非空段落（用户写在哪 AI 就看哪）
    func readContextAroundCursor() -> (text: String, source: String)? {
        guard Self.isFrontmostNotes() else { return nil }
        if let snapshot = readTextSnapshot() { return Self.context(in: snapshot) }
        // 1) 选中文本
        if let sel = readSelectedText(), !sel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (sel, "选中文本")
        }
        // 2) 光标前文本 → 取最后一个非空段
        guard let tail = textBeforeCursor(maxLength: 4000) else { return nil }
        let paras = tail.components(separatedBy: "\n").reversed().drop(while: { $0.trimmingCharacters(in: .whitespaces).isEmpty })
        guard let para = paras.first, !para.isEmpty else { return nil }
        return (para, "光标段落")
    }

    /// 只解析已绑定的 Notes 快照，面板持焦点时不会误读自己的输入框。
    static func context(in snapshot: SelectionSnapshot) -> (text: String, source: String)? {
        let document = snapshot.documentText as NSString
        let cursor = snapshot.range.location
        guard cursor >= 0, cursor <= document.length, snapshot.range.length >= 0,
              snapshot.range.length <= document.length - cursor else { return nil }
        if snapshot.range.length > 0 {
            let selection = document.substring(with: NSRange(location: cursor, length: snapshot.range.length))
            if !selection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return (selection, "选中文本")
            }
        }
        guard document.length > 0 else { return nil }
        let line = document.substring(with: document.lineRange(for: NSRange(location: cursor, length: 0)))
            .trimmingCharacters(in: .newlines)
        if !line.trimmingCharacters(in: .whitespaces).isEmpty { return (line, "光标段落") }
        let before = document.substring(to: cursor)
        if let previous = before.components(separatedBy: .newlines).reversed()
            .first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
            return (previous, "光标段落")
        }
        return nil
    }

    /// 读当前前台应用焦点文本区光标前的文本（AX 轮询通道用；只需辅助功能权限）
    /// 复刻 ProNotes 的 pollTextArea / cancelPollTextArea 证据：不依赖键盘监听
    func textBeforeCursor(maxLength: Int) -> String? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focused = focusedRef else { return nil }
        let element = unsafeBitCast(focused, to: AXUIElement.self)

        // 光标 = 选区起点；无选区时该属性仍返回插入点位置
        var rangeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
              let rangeVal = rangeRef else { return nil }
        guard AXValueGetType(unsafeBitCast(rangeVal, to: AXValue.self)) == .cfRange else { return nil }
        var sel = CFRange()
        guard AXValueGetValue(unsafeBitCast(rangeVal, to: AXValue.self), .cfRange, &sel), sel.location >= 0, sel.location > 0 else { return nil }

        let start = max(0, sel.location - maxLength)
        var cfRange = CFRange(location: start, length: sel.location - start)
        guard let param = AXValueCreate(.cfRange, &cfRange) else { return nil }
        var outRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element, kAXStringForRangeParameterizedAttribute as CFString, param, &outRef
        ) == .success, let strRef = outRef else { return nil }
        return unsafeBitCast(strRef, to: CFString.self) as String
    }

    /// 光标所在行的屏幕矩形（Quartz 坐标：左上原点），用于 / 建议面板跟随光标定位。
    /// 实现：取光标前一字符的 AXBoundsForRange（长度为 0 的 range 部分实现不支持，故取 1 字符）。
    func cursorScreenRect() -> CGRect? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focused = focusedRef else { return nil }
        let element = unsafeBitCast(focused, to: AXUIElement.self)
        var rangeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
              let rangeVal = rangeRef else { return nil }
        guard AXValueGetType(unsafeBitCast(rangeVal, to: AXValue.self)) == .cfRange else { return nil }
        var sel = CFRange()
        guard AXValueGetValue(unsafeBitCast(rangeVal, to: AXValue.self), .cfRange, &sel), sel.location > 0 else { return nil }
        var cfRange = CFRange(location: sel.location - 1, length: 1)
        guard let param = AXValueCreate(.cfRange, &cfRange) else { return nil }
        var rectRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element, kAXBoundsForRangeParameterizedAttribute as CFString, param, &rectRef
        ) == .success, let rectVal = rectRef,
            AXValueGetType(unsafeBitCast(rectVal, to: AXValue.self)) == .cgRect else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(unsafeBitCast(rectVal, to: AXValue.self), .cgRect, &rect),
              rect.width > 0, rect.height > 0 else { return nil }
        return rect
    }

    // MARK: AppleScript

    @discardableResult
    func runScript(_ source: String) -> String? {
        guard let script = NSAppleScript(source: source) else { return L10n.text("Couldn't create the AppleScript.") }
        var err: NSDictionary?
        script.executeAndReturnError(&err)
        if let err, let msg = err[NSAppleScript.errorMessage] as? String { return msg }
        return nil
    }

    // MARK: 选中即 AI：选区快照 / 签名 / 替换 / 追加

    struct SelectionSnapshot {
        let element: AXUIElement   // 焦点文本元素引用（Notes 的文本区）
        let range: CFRange         // 选中区间
        let text: String           // 选中内容
        let bounds: CGRect         // 选中矩形（Quartz 全局坐标，左上原点）
        let noteID: String
        let documentText: String
        let window: AXUIElement?

        init(element: AXUIElement, range: CFRange, text: String, bounds: CGRect,
             noteID: String, documentText: String, window: AXUIElement? = nil) {
            self.element = element
            self.range = range
            self.text = text
            self.bounds = bounds
            self.noteID = noteID
            self.documentText = documentText
            self.window = window
        }

        func matches(_ other: SelectionSnapshot) -> Bool {
            let sameWindow: Bool
            if let lhs = window, let rhs = other.window {
                sameWindow = CFEqual(lhs, rhs)
            } else {
                sameWindow = window == nil && other.window == nil
            }
            return sameWindow && !noteID.isEmpty && noteID == other.noteID && CFEqual(element, other.element)
                && range.location == other.range.location && range.length == other.range.length
                && text.utf16.elementsEqual(other.text.utf16) && documentText.utf16.elementsEqual(other.documentText.utf16)
        }
    }

    struct InstructionCaret {
        fileprivate let application: NSRunningApplication
        let window: AXUIElement
        let snapshot: SelectionSnapshot
    }

    @MainActor
    func captureInstructionCaret(in app: NSRunningApplication) -> InstructionCaret? {
        guard app.bundleIdentifier == Self.notesBundleID, isTrusted else { return nil }
        let application = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.2)
        guard let window = AXText.element(application, kAXFocusedWindowAttribute),
              let editor = AXText.element(application, kAXFocusedUIElementAttribute),
              instructionEditorIsCurrent(editor, in: window, application: application, app: app),
              let range = AXText.range(of: editor),
              let snapshot = readTextSnapshot(), CFEqual(snapshot.element, editor),
              snapshot.range.length == range.length, snapshot.range.location == range.location,
              ResultWriteAction.insert.range(at: range, in: snapshot.documentText) != nil,
              instructionEditorIsCurrent(editor, in: window, application: application, app: app) else { return nil }
        return InstructionCaret(application: app, window: window, snapshot: snapshot)
    }

    private func instructionEditorIsCurrent(_ editor: AXUIElement, in window: AXUIElement,
                                            application: AXUIElement, app: NSRunningApplication) -> Bool {
        guard !app.isTerminated, !IsSecureEventInputEnabled(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier,
              let activeWindow = AXText.element(application, kAXFocusedWindowAttribute), CFEqual(activeWindow, window),
              let activeEditor = AXText.element(application, kAXFocusedUIElementAttribute), CFEqual(activeEditor, editor),
              let owner = AXText.element(editor, kAXWindowAttribute), CFEqual(owner, window),
              AXText.attribute(editor, kAXRoleAttribute) as? String == kAXTextAreaRole,
              AXText.attribute(editor, kAXEnabledAttribute) as? Bool != false,
              AXText.attribute(editor, "AXEditable") as? Bool != false,
              (AXText.attribute(editor, kAXSelectedTextRangesAttribute) as? [Any])?.count ?? 0 <= 1,
              !AXText.isPrivateForWriting(editor), AXText.hasCommittedWritingInput(editor, in: application) else { return false }
        return true
    }

    @MainActor
    func writeInstruction(_ text: String, action: ResultWriteAction, anchor: CFRange?, html: String?,
                          into target: InstructionCaret, isValid: () -> Bool) async -> InstructionWriteResult {
        guard ResultWriteAction.hasOutput(text) else { return .failed(L10n.text(ResultWriteAction.noOutput)) }
        guard InputFieldBridge.hasHostBoundWriteTransaction else { return .manual }
        let stale = L10n.text("Writing was canceled because the original note, cursor, or text changed.")
        let original = target.snapshot
        let editor = original.element
        let app = target.application
        guard let span = action.writeRange(at: original.range, anchor: anchor, in: original.documentText),
              let pasted = Self.expectedPastedText(text, html: html),
              await InstructionInsertionTarget.restoreHost(app, isValid: isValid) else { return .failed(stale) }
        let selectedInsert = action == .insert && original.range.length > 0
        let application = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.2)
        for _ in 0..<12 {
            guard isValid(), !Task.isCancelled, !IsSecureEventInputEnabled(),
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier,
                  let window = AXText.element(application, kAXFocusedWindowAttribute), CFEqual(window, target.window)
            else { return .failed(stale) }
            var value: CFTypeRef?
            let focus = AXUIElementCopyAttributeValue(application, kAXFocusedUIElementAttribute as CFString, &value)
            if focus == .success, let value {
                guard CFGetTypeID(value) == AXUIElementGetTypeID(), CFEqual(value, editor) else { return .failed(stale) }
                break
            }
            guard focus == .noValue || (focus == .success && value == nil) else { return .failed(stale) }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        func editorIsCurrent() -> Bool {
            isValid() && instructionEditorIsCurrent(editor, in: target.window, application: application, app: app)
        }
        if selectedInsert, editorIsCurrent(), isCurrent(original), editorIsCurrent() { return .needsSelectionEnd }
        let range = NSRange(location: span.location, length: span.length)
        let expected = (original.documentText as NSString).replacingCharacters(in: range, with: pasted)
        if expected.utf16.elementsEqual(original.documentText.utf16) {
            if html != nil { return .failed(L10n.text("The text is unchanged. Copy the result to apply formatting separately.")) }
            return InstructionWriteResult(isCurrent(original) && editorIsCurrent() ? nil : stale)
        }
        return InstructionWriteResult(await InputFieldBridge.writeVerified(text, html: html, into: app, at: span, isReady: { targetRange in
                guard editorIsCurrent(), let current = readTextSnapshot(), original.noteID == current.noteID,
                      CFEqual(current.element, editor), current.range.location == targetRange.location,
                      current.range.length == targetRange.length,
                      current.documentText.utf16.elementsEqual(original.documentText.utf16),
                      editorIsCurrent(), let range = AXText.range(of: editor),
                      range.location == targetRange.location, range.length == targetRange.length else { return false }
                if selectedInsert {
                    guard AXText.attribute(editor, kAXSelectedTextAttribute) as? String == "" else { return false }
                }
                return AXText.attribute(editor, kAXValueAttribute).flatMap { $0 as? String }?
                    .utf16.elementsEqual(original.documentText.utf16) == true && isValid()
            }, readBack: {
                guard editorIsCurrent(), let current = readTextSnapshot(), current.noteID == original.noteID,
                      CFEqual(current.element, editor), editorIsCurrent() else { return .changed }
                let inserted = NSRange(location: span.location, length: pasted.utf16.count)
                if InputFieldBridge.matchesWrite(current.documentText, expected: expected, inserted: inserted, pasted: true) {
                    if selectedInsert, current.range.length != 0 || current.range.location != NSMaxRange(inserted) { return .changed }
                    return .verified
                }
                return current.documentText.utf16.elementsEqual(original.documentText.utf16) ? .pending : .changed
            }))
    }

    private static func expectedPastedText(_ text: String, html: String?) -> String? {
        guard let html else { return text }
        guard let rtf = richPasteboardData(html)?.rtf,
              let rendered = NSAttributedString(rtf: rtf, documentAttributes: nil) else { return nil }
        return rendered.string
    }

    private func selectedNotesRange() -> (AXUIElement, CFRange)? {
        guard !IsSecureEventInputEnabled(), let focused = focusedNotesTextElement(), !AXText.isProtected(focused),
              AXText.attribute(focused, kAXRoleAttribute) as? String == kAXTextAreaRole,
              let range = AXText.range(of: focused), range.location >= 0, range.length > 0 else { return nil }
        return (focused, range)
    }

    func selectionSignature() -> String? {
        guard let (element, range) = selectedNotesRange() else { return nil }
        return TextSelectionAnchor(element: element, range: range, bounds: nil).signature
    }

    func selectionAnchor() -> TextSelectionAnchor? {
        guard let (element, range) = selectedNotesRange() else { return nil }
        return TextSelectionAnchor(element: element, range: range, bounds: AXText.bounds(element, range))
    }

    /// 完整选区快照；也保存笔记身份与正文，写回时拒绝失效的目标。
    func readSelectionSnapshot(allowInactiveNotes: Bool = false) -> SelectionSnapshot? {
        guard let snap = readTextSnapshot(allowInactiveNotes: allowInactiveNotes), snap.range.length > 0 else { return nil }
        return snap
    }

    /// 包含零长光标的快照，用于异步 URL/模板写回。
    func readTextSnapshot(allowInactiveNotes: Bool = false) -> SelectionSnapshot? {
        if let snapshotReader { return snapshotReader() }
        guard !IsSecureEventInputEnabled(),
              let (axApp, focused) = focusedNotesContext(allowInactiveNotes: allowInactiveNotes),
              !AXText.isProtected(focused),
              let role = AXText.attribute(focused, kAXRoleAttribute) as? String,
              role == kAXTextAreaRole else { return nil }
        let window = AXText.element(focused, kAXWindowAttribute)
        if !allowInactiveNotes {
            guard let window, let activeWindow = AXText.element(axApp, kAXFocusedWindowAttribute),
                  CFEqual(activeWindow, window),
                  AXText.hasCommittedWritingInput(focused, in: axApp) else { return nil }
        } else if AXText.isComposing(focused) {
            return nil
        }
        guard let r = AXText.range(of: focused), r.location >= 0, r.length >= 0,
              let documentText = AXText.attribute(focused, kAXValueAttribute) as? String,
              r.location <= (documentText as NSString).length,
              r.length <= (documentText as NSString).length - r.location,
              let noteID = selectedNoteID() else { return nil }
        let text = (documentText as NSString).substring(with: NSRange(location: r.location, length: r.length))
        let bounds = AXText.bounds(focused, r)
            ?? (cursorScreenRect() ?? CGRect(x: 0, y: 0, width: 200, height: 24))
        guard let (currentApp, current) = focusedNotesContext(allowInactiveNotes: allowInactiveNotes),
              CFEqual(current, focused),
              AXText.element(current, kAXWindowAttribute).map({ w in window.map { CFEqual(w, $0) } ?? false }) ?? (window == nil),
              allowInactiveNotes || AXText.hasCommittedWritingInput(current, in: currentApp),
              let currentRange = AXText.range(of: current),
              currentRange.location == r.location, currentRange.length == r.length,
              AXText.attribute(current, kAXValueAttribute) as? String == documentText else { return nil }
        return SelectionSnapshot(element: focused, range: r, text: text, bounds: bounds,
                                 noteID: noteID, documentText: documentText, window: window)
    }

    func isCurrent(_ snap: SelectionSnapshot) -> Bool {
        guard let current = readTextSnapshot() else { return false }
        return snap.matches(current)
    }

    func readNotesSnapshot() -> SelectionSnapshot? {
        readTextSnapshot(allowInactiveNotes: true)
    }

    private func focusedNotesTextElement(allowInactiveNotes: Bool = false) -> AXUIElement? {
        focusedNotesContext(allowInactiveNotes: allowInactiveNotes)?.element
    }

    private func focusedNotesContext(allowInactiveNotes: Bool = false) -> (app: AXUIElement, element: AXUIElement)? {
        guard let front = NSWorkspace.shared.frontmostApplication else { return nil }
        let app: NSRunningApplication
        if front.bundleIdentifier == Self.notesBundleID {
            app = front
        } else {
            guard allowInactiveNotes, front.processIdentifier == ProcessInfo.processInfo.processIdentifier,
                  FrontmostTracker.shared.lastForeignApp?.bundleIdentifier == Self.notesBundleID,
                  let notes = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == Self.notesBundleID })
            else { return nil }
            app = notes
        }
        guard refreshAccessIssue() != .accessibilityRequired else { return nil }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        var fRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &fRef) == .success,
              let f = fRef else { return nil }
        return (axApp, unsafeBitCast(f, to: AXUIElement.self))
    }

    private func selectedText(of el: AXUIElement) -> String? {
        var tRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXSelectedTextAttribute as CFString, &tRef) == .success,
              let t = tRef else { return nil }
        return t as? String
    }

    private func stringForRange(_ el: AXUIElement, _ r: CFRange) -> String? {
        var cfRange = r
        guard let param = AXValueCreate(.cfRange, &cfRange) else { return nil }
        var outRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            el, kAXStringForRangeParameterizedAttribute as CFString, param, &outRef
        ) == .success, let s = outRef else { return nil }
        return unsafeBitCast(s, to: CFString.self) as String
    }

    /// AX 恢复选区（替换/追加前的关键一步：面板操作后选区可能丢失）
    @discardableResult
    private func setSelectionRange(_ el: AXUIElement, _ r: CFRange) -> Bool {
        var range = r
        guard let v = AXValueCreate(.cfRange, &range) else { return false }
        return AXUIElementSetAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, v) == .success
    }

    /// 替换原选区：目标身份、范围、原文均未变化才执行。
    func replaceSelection(in snap: SelectionSnapshot, with text: String, html: String? = nil,
                          isOperationValid: () -> Bool = { true }) -> String? {
        replaceText(in: snap, range: snap.range, with: text, html: html, isOperationValid: isOperationValid)
    }

    /// 追加到选区末尾：把光标移到选区结尾（零长区间）再粘贴
    func appendAfterSelection(in snap: SelectionSnapshot, with text: String) -> String? {
        replaceText(in: snap, range: CFRange(location: snap.range.location + snap.range.length, length: 0), with: text)
    }

    /// 仅从本应用的确认面板归还焦点；其他应用持焦点时取消。
    func withNotesTargetActive(in snap: SelectionSnapshot,
                               isOperationValid: @escaping () -> Bool = { true },
                               completion: @escaping (String?) -> Void) {
        guard isOperationValid() else { completion(L10n.text("Operation canceled.")); return }
        let validate = {
            guard isOperationValid() else { completion(L10n.text("Operation canceled.")); return }
            let current = self.isCurrent(snap)
            completion(isOperationValid() && current ? nil : L10n.text("The operation was canceled or the original note changed."))
        }
        if let activationScheduler { activationScheduler(validate); return }
        if snapshotReader != nil || Self.isFrontmostNotes() {
            validate()
            return
        }
        guard let current = readNotesSnapshot(), snap.matches(current),
              let notes = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == Self.notesBundleID }) else {
            completion(L10n.text("Writing was canceled because the original note, cursor, or text changed."))
            return
        }
        guard isOperationValid() else { completion(L10n.text("Operation canceled.")); return }
        notes.activate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { validate() }
    }

    func writeWhenNotesActive(in snap: SelectionSnapshot, text: String, range: CFRange? = nil,
                             html: String? = nil, isOperationValid: @escaping () -> Bool = { true },
                             completion: @escaping (String?) -> Void) {
        withNotesTargetActive(in: snap, isOperationValid: isOperationValid) { error in
            if let error { completion(error); return }
            completion(self.replaceText(in: snap, range: range ?? snap.range, with: text, html: html,
                                        isOperationValid: isOperationValid))
        }
    }

    @discardableResult
    func replaceText(in snap: SelectionSnapshot, range: CFRange, with text: String, html: String? = nil,
                     retryWithPaste: Bool = true, didSelect: () -> Void = {}, willWrite: () -> Void = {},
                     isOperationValid: () -> Bool = { true }) -> String? {
        guard isOperationValid() else { return L10n.text("Operation canceled.") }
        guard isCurrent(snap) else { return L10n.text("Writing was canceled because the original note, cursor, or text changed.") }
        let size = (snap.documentText as NSString).length
        guard range.location >= 0, range.length >= 0, range.location <= size,
              range.length <= size - range.location else { return L10n.text("Writing was canceled because the target range is invalid.") }
        guard isOperationValid() else { return L10n.text("Operation canceled.") }
        if let replacementWriter { willWrite(); return replacementWriter(snap, range, text, html) }
        if range.location != snap.range.location || range.length != snap.range.length {
            guard setSelectionRange(snap.element, range) else { return L10n.text("Writing was canceled because the original selection couldn't be found.") }
            didSelect()
        }
        let selected = (snap.documentText as NSString).substring(with: NSRange(location: range.location, length: range.length))
        let target = SelectionSnapshot(element: snap.element, range: range, text: selected, bounds: snap.bounds,
                                       noteID: snap.noteID, documentText: snap.documentText, window: snap.window)
        guard isCurrent(target) else { return L10n.text("Writing was canceled because the original note changed.") }
        guard isOperationValid() else { return L10n.text("Operation canceled.") }
        if html == nil {
            willWrite()
            if AXUIElementSetAttributeValue(snap.element, kAXSelectedTextAttribute as CFString, text as CFTypeRef) == .success {
                return nil
            }
        }

        guard retryWithPaste else { return L10n.text("Couldn’t verify the final text. Check the original field.") }
        return validatedPaste(in: target, prepareClipboard: {
            self.preparePasteboard(text: text, html: html)
        }, postPaste: {
            guard isOperationValid(),
                  let notes = NSWorkspace.shared.frontmostApplication, notes.bundleIdentifier == Self.notesBundleID else {
                return L10n.text("Pasting was canceled because Notes isn't the frontmost app.")
            }
            return Self.dispatchPreparedPaste(preservingStyle: html != nil,
                isOperationValid: { isOperationValid() && self.isCurrent(target) },
                triggerMenu: { FormatBridge.triggerMenu(item: $0) },
                postStandardPaste: {
                    guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: true),
                          let up = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: false) else {
                        return L10n.text("Couldn't send the paste command.")
                    }
                    down.flags = .maskCommand; up.flags = .maskCommand
                    guard isOperationValid() else { return L10n.text("Operation canceled.") }
                    down.postToPid(notes.processIdentifier); up.postToPid(notes.processIdentifier)
                    return nil
                })
        }, isOperationValid: isOperationValid)
    }

    /// Notes 的普通“粘贴”可能沿用目标段落样式；模板和其他富文本必须明确保留源样式。
    /// 不把保留样式菜单失败降级为普通粘贴，避免静默丢失用户选择的模板格式。
    static func dispatchPreparedPaste(preservingStyle: Bool,
                                      isOperationValid: () -> Bool,
                                      triggerMenu: (String) -> Bool,
                                      postStandardPaste: () -> String?) -> String? {
        guard isOperationValid() else { return L10n.text("Operation canceled.") }
        guard preservingStyle else { return postStandardPaste() }
        for title in ["Paste and Retain Style", "粘贴并保留样式", "粘贴并保留格式", "貼上並保留樣式"] {
            guard isOperationValid() else { return L10n.text("Operation canceled.") }
            if triggerMenu(title) { return nil }
        }
        return L10n.text("Writing was canceled because Paste and Retain Style couldn't be run in Notes.")
    }

    /// 剪贴板读取可能阻塞；所有准备工作之后再校验，失效时不发送按键。
    func validatedPaste(in target: SelectionSnapshot,
                        prepareClipboard: () -> (() -> Void), postPaste: () -> String?,
                        isOperationValid: () -> Bool = { true }) -> String? {
        guard isOperationValid() else { return L10n.text("Operation canceled.") }
        let restore = prepareClipboard()
        guard isOperationValid(), isCurrent(target), isOperationValid() else {
            restore()
            return L10n.text("Pasting was canceled because the original note, cursor, or text changed.")
        }
        guard isOperationValid() else { restore(); return L10n.text("Operation canceled.") }
        if let error = postPaste() {
            restore()
            return error
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { restore() }
        return nil
    }

    /// public.html 接收方可能按单字节默认编码读取片段；编码声明必须随字节一起交付。
    static func htmlPasteboardData(_ html: String) -> Data {
        let document = "<!DOCTYPE html><html><head><meta charset=\"utf-8\"></head><body>" + html + "</body></html>"
        return Data(document.utf8)
    }

    /// Notes 使用标准 RTFD/RTF 富文本；两种格式由同一次 HTML 导入生成。
    /// 输入仅为本应用渲染的 HTML；AppKit HTML 导入必须在主线程运行。
    private static func richPasteboardData(_ html: String) -> (rtf: Data, rtfd: Data?)? {
        guard Thread.isMainThread else { return nil }
        do {
            let richText = try NSAttributedString(data: htmlPasteboardData(html), options: [
                .documentType: NSAttributedString.DocumentType.html,
                .characterEncoding: String.Encoding.utf8.rawValue,
            ], documentAttributes: nil)
            return try encodeRichText(richText)
        } catch {
            // The HTML importer can be unavailable in sandboxed test processes.
            // Keep the native RTF/RTFD path usable with a bounded fallback for
            // the HTML subset emitted by MarkdownDocument.html.
            guard let richText = fallbackRichText(fromHTML: html) else { return nil }
            return try? encodeRichText(richText)
        }
    }

    private static func encodeRichText(_ richText: NSAttributedString) throws -> (rtf: Data, rtfd: Data?) {
        let range = NSRange(location: 0, length: richText.length)
        let rtf = try richText.data(from: range, documentAttributes: [
            .documentType: NSAttributedString.DocumentType.rtf
        ])
        let rtfd = try? richText.data(from: range, documentAttributes: [
            .documentType: NSAttributedString.DocumentType.rtfd
        ])
        return (rtf, rtfd)
    }

    private static func fallbackRichText(fromHTML html: String) -> NSAttributedString? {
        guard let regex = try? NSRegularExpression(pattern: #"(?s)<(h[1-6]|pre|p|li)([^>]*)>(.*?)</\1>"#)
        else { return nil }
        let source = htmlPasteboardData(html) == Data(html.utf8) ? html : html
        let full = NSRange(source.startIndex..<source.endIndex, in: source)
        let matches = regex.matches(in: source, range: full)
        guard !matches.isEmpty else { return nil }

        let output = NSMutableAttributedString()
        func append(_ text: String, attributes: [NSAttributedString.Key: Any] = [:]) {
            guard !text.isEmpty else { return }
            output.append(NSAttributedString(string: text, attributes: attributes))
        }

        for match in matches {
            guard let tagRange = Range(match.range(at: 1), in: source),
                  let contentRange = Range(match.range(at: 3), in: source) else { continue }
            let tag = String(source[tagRange])
            let content = String(source[contentRange])
            if !output.string.isEmpty { append("\n") }

            if tag.hasPrefix("h") {
                let level = Int(String(tag.dropFirst())) ?? 1
                let size: CGFloat = level == 1 ? 24 : level == 2 ? 20 : 17
                let paragraph = NSMutableParagraphStyle()
                paragraph.paragraphSpacing = 7
                append(decodedHTMLText(content), attributes: [
                    .font: NSFont.systemFont(ofSize: size, weight: .bold),
                    .paragraphStyle: paragraph,
                ])
            } else if tag == "pre" {
                let code = decodedHTMLText(content.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression))
                let paragraph = NSMutableParagraphStyle()
                paragraph.lineBreakMode = .byCharWrapping
                let codeBlock = NSTextBlock()
                codeBlock.backgroundColor = NSColor(calibratedWhite: 0.95, alpha: 1)
                paragraph.textBlocks = [codeBlock]
                let codeFont = NSFont(name: "Menlo", size: 12)
                    ?? NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
                append(code, attributes: [
                    .font: codeFont,
                    .foregroundColor: NSColor.labelColor,
                    .backgroundColor: NSColor(calibratedWhite: 0.95, alpha: 1),
                    .paragraphStyle: paragraph,
                ])
            } else {
                let paragraph = NSMutableParagraphStyle()
                paragraph.paragraphSpacing = 5
                appendInline(content, to: output)
                if output.length > 0, output.attribute(.paragraphStyle, at: output.length - 1, effectiveRange: nil) == nil {
                    output.addAttribute(.paragraphStyle, value: paragraph,
                                        range: NSRange(location: max(0, output.length - 1), length: 1))
                }
            }
        }

        guard output.length > 0 else { return nil }
        return output
    }

    private static func appendInline(_ html: String, to output: NSMutableAttributedString) {
        guard let regex = try? NSRegularExpression(pattern: #"(?s)<(strong|span|em)([^>]*)>(.*?)</\1>"#)
        else { return }
        let source = html
        let full = NSRange(source.startIndex..<source.endIndex, in: source)
        var cursor = source.startIndex
        for match in regex.matches(in: source, range: full) {
            guard let matchRange = Range(match.range, in: source),
                  let tagRange = Range(match.range(at: 1), in: source),
                  let attributeRange = Range(match.range(at: 2), in: source),
                  let contentRange = Range(match.range(at: 3), in: source) else { continue }
            if cursor < matchRange.lowerBound {
                let plain = decodedHTMLText(String(source[cursor..<matchRange.lowerBound]))
                output.append(NSAttributedString(string: plain, attributes: [
                    .font: NSFont.systemFont(ofSize: 13, weight: .regular)
                ]))
            }
            let tag = String(source[tagRange])
            let attributes = String(source[attributeRange])
            let content = decodedHTMLText(String(source[contentRange]))
            var attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 13, weight: tag == "em" ? .semibold : .regular)
            ]
            if tag == "strong" { attrs[.font] = NSFont.systemFont(ofSize: 13, weight: .bold) }
            if tag == "span", let color = color(fromHTMLStyle: attributes) {
                attrs[.foregroundColor] = color
            }
            output.append(NSAttributedString(string: content, attributes: attrs))
            cursor = matchRange.upperBound
        }
        if cursor < source.endIndex {
            let plain = decodedHTMLText(String(source[cursor...]))
            output.append(NSAttributedString(string: plain, attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .regular)
            ]))
        }
    }

    private static func decodedHTMLText(_ text: String) -> String {
        text.replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    private static func color(fromHTMLStyle style: String) -> NSColor? {
        guard let range = style.range(of: "color:") else { return nil }
        var value = String(style[range.upperBound...]).prefix(10)
        if let semicolon = value.firstIndex(of: ";") { value = value[..<semicolon] }
        let hex = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard hex.count == 7, hex.hasPrefix("#"),
              hex.dropFirst().allSatisfy({ $0.isHexDigit }) else { return nil }
        let scalar = UInt32(hex.dropFirst(), radix: 16) ?? 0
        return NSColor(calibratedRed: CGFloat((scalar >> 16) & 0xff) / 255,
                       green: CGFloat((scalar >> 8) & 0xff) / 255,
                       blue: CGFloat(scalar & 0xff) / 255,
                       alpha: 1)
    }

    /// Build one item so RTFD, RTF, HTML and plain text stay together even
    /// when the platform pasteboard service is unavailable in a test process.
    static func pasteboardItem(text: String, html: String?,
                               rich: (rtf: Data, rtfd: Data?)? = nil) -> NSPasteboardItem {
        let rich = rich ?? html.flatMap(Self.richPasteboardData)
        let item = NSPasteboardItem()
        if let rtfd = rich?.rtfd { item.setData(rtfd, forType: .rtfd) }
        if let rtf = rich?.rtf { item.setData(rtf, forType: .rtf) }
        if let html { item.setData(Self.htmlPasteboardData(html), forType: .html) }
        item.setString(text, forType: .string)
        return item
    }

    func preparePasteboard(text: String, html: String?, pasteboard pb: NSPasteboard = .general) -> () -> Void {
        let saved = (pb.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        }
        pb.clearContents()
        let item = Self.pasteboardItem(text: text, html: html)
        pb.writeObjects([item])
        let changeCount = pb.changeCount
        return {
            guard pb.changeCount == changeCount else { return }
            pb.clearContents()
            let items = saved.map { values -> NSPasteboardItem in
                let item = NSPasteboardItem()
                for (type, data) in values { item.setData(data, forType: type) }
                return item
            }
            pb.writeObjects(items)
        }
    }

    func prepareVerifiedPasteboard(text: String, html: String?, pasteboard pb: NSPasteboard) -> (() -> Void)? {
        let version = pb.changeCount
        var saved: [[(NSPasteboard.PasteboardType, Data)]] = []
        for item in pb.pasteboardItems ?? [] {
            var values: [(NSPasteboard.PasteboardType, Data)] = []
            for type in item.types {
                guard let data = item.data(forType: type) else { return nil }
                values.append((type, data))
            }
            saved.append(values)
        }
        func restoreItems() {
            pb.clearContents()
            let original = saved.map { values in
                let item = NSPasteboardItem()
                for (type, data) in values { item.setData(data, forType: type) }
                return item
            }
            if !original.isEmpty { pb.writeObjects(original) }
        }
        let prepared = Self.pasteboardItem(text: text, html: html)
        if html != nil && prepared.data(forType: .rtf) == nil { return nil }
        guard pb.changeCount == version else { return nil }
        pb.clearContents()
        guard pb.writeObjects([prepared]) else { restoreItems(); return nil }
        let owned = pb.changeCount
        return { if pb.changeCount == owned { restoreItems() } }
    }

    /// 显式插入也绑定点击时的 Notes 光标，等待焦点归还时再次校验。
    func insertIntoNotes(_ text: String, html: String? = nil,
                         isOperationValid: @escaping () -> Bool = { true },
                         completion: @escaping (String?) -> Void) {
        guard let target = readNotesSnapshot() else {
            completion(L10n.text("Couldn't find the original cursor in Notes. Return to the note body and try again."))
            return
        }
        writeWhenNotesActive(in: target, text: text, html: html,
                             isOperationValid: isOperationValid, completion: completion)
    }

    /// 把 AI 结果替换 Notes 当前选中文本（无选中时等同插入光标处）。
    /// ⌘V 本身就会覆盖选区，但选区可能已被面板操作丢失——先 AX 恢复选区再粘贴。
    func replaceSelectionInNotes(_ text: String, html: String? = nil,
                                 isOperationValid: @escaping () -> Bool = { true },
                                 completion: @escaping (String?) -> Void) {
        insertIntoNotes(text, html: html, isOperationValid: isOperationValid, completion: completion)
    }

    /// 把 AI 结果存为一条新笔记（对应 ProNotes 的 create new note with body 脚本）
    @discardableResult
    func createNewNote(_ text: String, html: String? = nil) -> String? {
        let html = Self.appleScriptEscaped(html ?? Self.htmlEscaped(text))
        return runScript("""
        tell application "Notes"
            activate
            set newNote to make new note
            set body of newNote to "\(html)"
            show newNote
        end tell
        """)
    }

    /// 删除 Notes 光标前的 N 个字符；精确绑定原范围，不向当前应用发送全局退格。
    @discardableResult
    func deleteTyped(count: Int) -> String? {
        guard let target = readTextSnapshot(),
              let range = Self.suffixRange(in: target, characterCount: count) else {
            return L10n.text("The operation was canceled because the text to delete in Notes couldn't be found.")
        }
        return replaceText(in: target, range: range, with: "")
    }

    /// 以实际 UTF-16 长度定位后缀，不把中文/emoji 的字符数当作 AX 偏移。
    static func suffixRange(in target: SelectionSnapshot, characterCount: Int) -> CFRange? {
        guard characterCount > 0, target.range.length == 0, target.range.location >= 0,
              target.range.location <= target.documentText.utf16.count else { return nil }
        let before = (target.documentText as NSString).substring(to: target.range.location)
        guard before.count >= characterCount else { return nil }
        let length = String(before.suffix(characterCount)).utf16.count
        return CFRange(location: target.range.location - length, length: length)
    }

    /// 删除完成后确认同一笔记的全文与光标；粘贴兜底未落地时异步等待，不阻塞事件监听。
    func removeSuffix(in target: SelectionSnapshot, characterCount: Int,
                      completion: @escaping (SelectionSnapshot?, String?) -> Void) {
        guard let range = Self.suffixRange(in: target, characterCount: characterCount) else {
            completion(nil, L10n.text("The command was canceled because its range is invalid."))
            return
        }
        let document = (target.documentText as NSString).replacingCharacters(
            in: NSRange(location: range.location, length: range.length), with: "")
        let expected = SelectionSnapshot(element: target.element,
                                         range: CFRange(location: range.location, length: 0), text: "",
                                         bounds: target.bounds, noteID: target.noteID, documentText: document,
                                         window: target.window)
        if let error = replaceText(in: target, range: range, with: "") {
            completion(nil, error)
            return
        }
        let deadline = Date().addingTimeInterval(0.8)
        func verify() {
            guard let current = self.readTextSnapshot() else {
                completion(nil, L10n.text("The command was canceled because focus in Notes changed."))
                return
            }
            if expected.matches(current) { completion(current, nil); return }
            // 仅允许等待仍未落地的原文；其他编辑、换笔记和移动光标立即取消。
            let awaitingPaste = target.noteID == current.noteID && CFEqual(target.element, current.element)
                && current.documentText == target.documentText
                && current.range.location == range.location && current.range.length == range.length
            guard awaitingPaste, Date() < deadline else {
                completion(nil, L10n.text("The command was canceled because its text wasn't fully removed or the original note changed."))
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { verify() }
        }
        verify()
    }

    /// 文本扩展（对应 ProNotes KeywordListener 命中后的展开）：
    /// 删除刚输入的触发词字符，粘贴展开片段，最后恢复原剪贴板内容。
    func typeExpansion(deleteCount: Int, insert text: String, expectedTrigger: String? = nil) {
        guard let app = NSWorkspace.shared.frontmostApplication else { return }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        guard let focused = AXText.attribute(axApp, kAXFocusedUIElementAttribute) else { return }
        let element = unsafeBitCast(focused, to: AXUIElement.self)
        guard let cursor = AXText.range(of: element), cursor.length == 0,
              let document = AXText.attribute(element, kAXValueAttribute) as? String,
              cursor.location >= 0, cursor.location <= document.utf16.count else { return }
        let before = (document as NSString).substring(to: cursor.location)
        guard deleteCount > 0, before.count >= deleteCount else { return }
        let trigger = String(before.suffix(deleteCount))
        guard expectedTrigger.map({ $0 == trigger }) ?? true else { return }
        let replacementRange = CFRange(location: cursor.location - trigger.utf16.count, length: trigger.utf16.count)
        // 关键词也必须精确替换捕获的原文；不再向任意当前应用发送一串全局退格。
        guard setSelectionRange(element, replacementRange) else { return }
        func stillCurrent() -> Bool {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier,
                  let currentFocused = AXText.attribute(axApp, kAXFocusedUIElementAttribute),
                  CFEqual(currentFocused, element),
                  AXText.attribute(element, kAXValueAttribute) as? String == document,
                  let currentRange = AXText.range(of: element) else { return false }
            return currentRange.location == replacementRange.location && currentRange.length == replacementRange.length
        }
        guard stillCurrent() else { return }
        if AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFTypeRef) == .success { return }
        let restore = preparePasteboard(text: text, html: nil)
        guard stillCurrent(),
              let down = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: false) else { restore(); return }
        down.flags = .maskCommand; up.flags = .maskCommand
        down.postToPid(app.processIdentifier); up.postToPid(app.processIdentifier)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { restore() }
    }

    /// 富文本粘贴（URL 转超链用）：剪贴板放 public.html + 纯文本兜底，
    /// Notes 粘贴 HTML 中的 <a href> 会生成真超链（蓝字可点）。
    /// 恢复剪贴板时同时还原 html 与纯文本。
    func typeExpansionRich(html: String, deleteCount: Int) {
        let pb = NSPasteboard.general
        let savedString = pb.string(forType: .string)
        let savedHTML = pb.data(forType: .html)
        pb.clearContents()
        pb.setData(Self.htmlPasteboardData(html), forType: .html)
        // 纯文本版 = 去 HTML 标签（Notes 不认 html 类型时的兜底）
        pb.setString(html.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression),
                     forType: .string)
        var deletes = ""
        for _ in 0..<deleteCount {
            deletes += "keystroke (ASCII character 8)\n"
        }
        DispatchQueue.main.async {
            _ = self.runScript("""
            tell application "System Events"
            \(deletes)keystroke "v" using command down
            end tell
            """)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                pb.clearContents()
                if let h = savedHTML { pb.setData(h, forType: .html) }
                if let s = savedString { pb.setString(s, forType: .string) }
            }
        }
    }

    // MARK: Notes 格式菜单（标题/小标题/列表/块引用…）—— 选中加工面板的格式按钮

    /// Notes 支持的段落/字体格式全集（菜单准确标题 + 按钮短标签），按「格式」菜单顺序。
    /// 枚举失败时以此兜底；注意 NotesBridge 会被不含 SelectionAI.swift 的测试套编译，勿引用 UI 类型。
    /// 斜体⌘I 下划线⌘U 删除线(无快捷键)在 字体 子菜单；「显示颜色」⌘⇧C 打开颜色面板选色。
    static var formatMenuItems: [(menu: String, label: String)] {
        [
            ("标题", L10n.text("Title")),
            ("小标题", L10n.text("Heading")),
            ("副标题", L10n.text("Subheading")),
            ("正文", L10n.text("Body")),
            ("等宽样式", L10n.text("Monospaced")),
            ("斜体", L10n.text("Italic")),
            ("下划线", L10n.text("Underline")),
            ("删除线", L10n.text("Strikethrough")),
            ("显示颜色", L10n.text("Colors")),
            ("项目符号列表", L10n.text("Bulleted List")),
            ("短划线列表", L10n.text("Dashed")),
            ("编号列表", L10n.text("Numbered List")),
            ("块引用", L10n.text("Block Quote")),
        ]
    }

    private static func formatLabel(for menu: String) -> String {
        formatMenuItems.first(where: { $0.menu == menu })?.label ?? menu
    }

    static func formatMenuTitles(for title: String) -> [String] {
        if title == "显示颜色" { return ["显示颜色", "Show Colors", "Show Colours"] }
        return FormatStyle.allCases.first(where: { $0.menuTitles.contains(title) })?.menuTitles ?? [title]
    }

    /// 取菜单栏项的菜单元素：Notes 不支持 AXMenu 属性(-25212)，但菜单是菜单栏项的首个子元素
    private static func menuOfMenuBarItem(_ mbItem: AXUIElement) -> AXUIElement? {
        guard let kidsRef = AXText.attribute(mbItem, kAXChildrenAttribute as String),
              let kids = kidsRef as? [AXUIElement] else { return nil }
        return kids.first
    }

    /// 枚举 Notes 菜单栏里当前实际存在的段落格式项（AX 读取，无需打开菜单）。
    /// 动态枚举的意义：跟随 Notes 版本/本地化，「当前已支持」以菜单为准。
    func supportedFormatTitles() -> [String] {
        let fallback = Self.formatMenuItems.map(\.menu)
        guard let notes = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == Self.notesBundleID }),
              notes.isFinishedLaunching else { return fallback }
        let axApp = AXUIElementCreateApplication(notes.processIdentifier)
        guard let menuBar = AXText.attribute(axApp, kAXMenuBarAttribute) else { return fallback }
        var found: Set<String> = []
        let wanted = Set(fallback.flatMap { Self.formatMenuTitles(for: $0) })
        // AXMenuBar 返回的是单个菜单栏元素，子元素才是菜单栏项
        let bar = unsafeBitCast(menuBar, to: AXUIElement.self)
        if let itemsRef = AXText.attribute(bar, kAXChildrenAttribute as String),
           let items = itemsRef as? [AXUIElement] {
            for mbItem in items {
                guard let menu = Self.menuOfMenuBarItem(mbItem) else { continue }
                Self.collectFormatTitles(menu, depth: 0, wanted: wanted, into: &found)
            }
        }
        guard !found.isEmpty else { return fallback }
        return fallback.filter { title in Self.formatMenuTitles(for: title).contains { found.contains($0) } }
    }

    private static func collectFormatTitles(_ el: AXUIElement, depth: Int, wanted: Set<String>, into out: inout Set<String>) {
        guard depth < 4 else { return }
        guard let roleRef = AXText.attribute(el, kAXRoleAttribute), let role = roleRef as? String else { return }
        if role == "AXMenuItem", let tRef = AXText.attribute(el, kAXTitleAttribute),
           let t = tRef as? String, wanted.contains(t) {
            out.insert(t)
        }
        if let kidsRef = AXText.attribute(el, kAXChildrenAttribute),
           let kids = kidsRef as? [AXUIElement] {
            for k in kids { collectFormatTitles(k, depth: depth + 1, wanted: wanted, into: &out) }
        }
    }

    /// 对 Notes 当前选中文本应用段落格式：AX 按下「格式」菜单对应项（Notes 须前台且有选区）。
    /// AXPress 失败时兜底：读菜单项快捷键（AXMenuItemCmdChar/Modifiers）用 CGEvent 发送。
    @discardableResult
    func applyFormat(_ menuTitle: String) -> String? {
        guard let notes = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == Self.notesBundleID }) else {
            return L10n.text("Apple Notes isn't running.")
        }
        guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Self.notesBundleID else {
            return L10n.text("Couldn't apply formatting because Notes isn't the frontmost app.")
        }
        let axApp = AXUIElementCreateApplication(notes.processIdentifier)
        guard let item = Self.formatMenuTitles(for: menuTitle).compactMap({ Self.findMenuItem(axApp, titled: $0) }).first else {
            return L10n.format("Couldn’t find the “%@” menu item.", Self.formatLabel(for: menuTitle))
        }
        let press = AXUIElementPerformAction(item, kAXPressAction as CFString)
        if press == .success { return nil }
        NCLog.log("格式「\(menuTitle)」AXPress 失败(\(press.rawValue))，改走快捷键")
        return Self.pressViaShortcut(item, title: menuTitle)
    }

    /// 在应用菜单栏的所有菜单里递归找标题匹配的 AXMenuItem
    private static func findMenuItem(_ axApp: AXUIElement, titled title: String) -> AXUIElement? {
        guard let barEl = AXText.attribute(axApp, kAXMenuBarAttribute) else { return nil }
        let bar = unsafeBitCast(barEl, to: AXUIElement.self)
        guard let itemsRef = AXText.attribute(bar, kAXChildrenAttribute as String),
              let items = itemsRef as? [AXUIElement] else { return nil }
        for mbItem in items {
            guard let menu = Self.menuOfMenuBarItem(mbItem) else { continue }
            if let hit = findMenuItemRecurse(menu, titled: title, depth: 0) { return hit }
        }
        return nil
    }

    private static func findMenuItemRecurse(_ el: AXUIElement, titled title: String, depth: Int) -> AXUIElement? {
        guard depth < 5 else { return nil }
        if let roleRef = AXText.attribute(el, kAXRoleAttribute), (roleRef as? String) == "AXMenuItem",
           let tRef = AXText.attribute(el, kAXTitleAttribute), (tRef as? String) == title {
            return el
        }
        if let kidsRef = AXText.attribute(el, kAXChildrenAttribute),
           let kids = kidsRef as? [AXUIElement] {
            for k in kids {
                if let hit = findMenuItemRecurse(k, titled: title, depth: depth + 1) { return hit }
            }
        }
        return nil
    }

    /// 快捷键兜底：AXMenuItemCmdChar + AXMenuItemCmdModifiers（bit0=Shift bit1=Option bit2=Control，Command 恒定）
    private static func pressViaShortcut(_ item: AXUIElement, title: String) -> String? {
        guard let chRef = AXText.attribute(item, "AXMenuItemCmdChar"), let ch = chRef as? String, !ch.isEmpty else {
            return L10n.format("There’s no keyboard shortcut for “%@”.", formatLabel(for: title))
        }
        var mods = 0
        if let modRef = AXText.attribute(item, "AXMenuItemCmdModifiers") {
            mods = (modRef as? NSNumber)?.intValue ?? 0
        }
        var flags: CGEventFlags = [.maskCommand]
        if mods & 1 != 0 { flags.insert(.maskShift) }
        if mods & 2 != 0 { flags.insert(.maskAlternate) }
        if mods & 4 != 0 { flags.insert(.maskControl) }
        guard let d = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
              let u = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else {
            return L10n.text("Couldn't create the keyboard event.")
        }
        let chars = Array(ch.utf16)
        d.keyboardSetUnicodeString(stringLength: chars.count, unicodeString: chars)
        u.keyboardSetUnicodeString(stringLength: chars.count, unicodeString: chars)
        d.flags = flags; u.flags = flags
        d.post(tap: .cghidEventTap); u.post(tap: .cghidEventTap)
        return nil
    }

    // MARK: 转义

    static func htmlEscaped(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\n", with: "<br>")
    }

    static func appleScriptEscaped(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}
