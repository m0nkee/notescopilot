import AppKit
import SwiftUI

enum MarkdownBlock: Equatable {
    case heading(Int, String)
    case paragraph(String)
    case code(String, String)
    case list(Bool, [String])
    case quote(String)
    case table([String], [[String]])
    case divider
}

/// Small, deterministic renderer for the writing formats exposed by NotesCopilot.
/// Raw HTML is always escaped; preview never loads remote images or executes content.
enum MarkdownDocument {
    static func blocks(_ markdown: String) -> [MarkdownBlock] {
        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var result: [MarkdownBlock] = []
        var index = 0
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { index += 1; continue }
            if let fence = openingFence(trimmed) {
                let language = trimmed.dropFirst(fence.count).trimmingCharacters(in: .whitespaces)
                index += 1
                var code: [String] = []
                while index < lines.count {
                    let candidate = lines[index].trimmingCharacters(in: .whitespaces)
                    if candidate.hasPrefix(fence), candidate.allSatisfy({ $0 == fence.first }) { break }
                    code.append(lines[index]); index += 1
                }
                if index < lines.count { index += 1 }
                result.append(.code(language, code.joined(separator: "\n")))
                continue
            }
            if index + 1 < lines.count, let headers = tableHeaders(line, separator: lines[index + 1]) {
                index += 2
                var rows: [[String]] = []
                while index < lines.count, lines[index].contains("|"), !lines[index].trimmingCharacters(in: .whitespaces).isEmpty {
                    let row = cells(lines[index])
                    rows.append(Array((row + Array(repeating: "", count: headers.count)).prefix(headers.count)))
                    index += 1
                }
                result.append(.table(headers, rows)); continue
            }
            if let heading = heading(line) { result.append(.heading(heading.0, heading.1)); index += 1; continue }
            if ["---", "***", "___"].contains(trimmed) { result.append(.divider); index += 1; continue }
            if trimmed.hasPrefix(">") {
                var quote: [String] = []
                while index < lines.count, lines[index].trimmingCharacters(in: .whitespaces).hasPrefix(">") {
                    quote.append(String(lines[index].trimmingCharacters(in: .whitespaces).dropFirst()).trimmingCharacters(in: .whitespaces))
                    index += 1
                }
                result.append(.quote(quote.joined(separator: "\n"))); continue
            }
            if let first = listItem(line) {
                var items: [String] = []
                while index < lines.count, let item = listItem(lines[index]), item.0 == first.0 {
                    items.append(item.1); index += 1
                }
                result.append(.list(first.0, items)); continue
            }
            var paragraph = [line]
            index += 1
            while index < lines.count {
                let next = lines[index].trimmingCharacters(in: .whitespaces)
                if next.isEmpty || openingFence(next) != nil || next.hasPrefix(">") || heading(lines[index]) != nil
                    || listItem(lines[index]) != nil || ["---", "***", "___"].contains(next)
                    || (index + 1 < lines.count && tableHeaders(next, separator: lines[index + 1]) != nil) { break }
                paragraph.append(lines[index]); index += 1
            }
            result.append(.paragraph(paragraph.joined(separator: "\n")))
        }
        return result
    }

    private static func openingFence(_ line: String) -> Substring? {
        guard let marker = line.first, marker == "`" || marker == "~" else { return nil }
        let fence = line.prefix { $0 == marker }
        guard fence.count >= 3, marker != "`" || !line[fence.endIndex...].contains("`") else { return nil }
        return fence
    }

    private static func heading(_ line: String) -> (Int, String)? {
        let line = line.trimmingCharacters(in: .whitespaces)
        let count = line.prefix(while: { $0 == "#" }).count
        guard (1...6).contains(count), line.dropFirst(count).first == " " else { return nil }
        return (count, String(line.dropFirst(count + 1)))
    }

    private static func listItem(_ line: String) -> (Bool, String)? {
        let text = line.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("- ") || text.hasPrefix("* ") || text.hasPrefix("+ ") { return (false, String(text.dropFirst(2))) }
        guard let dot = text.firstIndex(of: "."), !text[..<dot].isEmpty,
              text[..<dot].allSatisfy(\.isNumber), text.index(after: dot) < text.endIndex,
              text[text.index(after: dot)] == " " else { return nil }
        return (true, String(text[text.index(dot, offsetBy: 2)...]))
    }

    private static func cells(_ line: String) -> [String] {
        var parts: [String] = []
        var cell = ""
        var escaped = false
        for character in line {
            if character == "|" && !escaped {
                parts.append(cell)
                cell = ""
            } else {
                if character == "|" { cell.removeLast() } // A literal \| belongs to this cell.
                cell.append(character)
            }
            escaped = character == "\\" && !escaped
        }
        parts.append(cell)
        if parts.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { parts.removeFirst() }
        if parts.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { parts.removeLast() }
        return parts.map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func tableHeaders(_ line: String, separator: String) -> [String]? {
        guard line.contains("|"), separator.contains("|") else { return nil }
        let headers = cells(line)
        let parts = cells(separator)
        guard !headers.isEmpty, headers.count == parts.count, parts.allSatisfy({
            $0.range(of: #"^:?-{3,}:?$"#, options: .regularExpression) != nil
        }) else { return nil }
        return headers
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func taskItem(_ text: String) -> (marker: String, text: String)? {
        if text.hasPrefix("[ ] ") { return ("☐", String(text.dropFirst(4))) }
        if text.lowercased().hasPrefix("[x] ") { return ("☑", String(text.dropFirst(4))) }
        return nil
    }

    static func inlineHTML(_ text: String) -> String {
        var value = text
        var code: [String] = []
        if let regex = try? NSRegularExpression(pattern: #"`([^`]+)`"#) {
            let ns = value as NSString
            for match in regex.matches(in: value, range: NSRange(location: 0, length: ns.length)).reversed() {
                let placeholder = "\u{E000}\(code.count)\u{E001}"
                code.append("<code>\(escape(ns.substring(with: match.range(at: 1))))</code>")
                value = (value as NSString).replacingCharacters(in: match.range, with: placeholder)
            }
        }
        value = escape(value)
        let replacements = [
            (#"\*\*(.+?)\*\*"#, "<strong>$1</strong>"),
            (#"(?<!\*)\*([^*\n]+)\*(?!\*)"#, "<em>$1</em>"),
            (#"~~(.+?)~~"#, "<del>$1</del>"),
            (#"\[([^\]]+)\]\(((?:https?://|notes://)[^\s)]+)\)"#, "<a href=\"$2\">$1</a>"),
        ]
        for (pattern, replacement) in replacements {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                value = regex.stringByReplacingMatches(in: value, range: NSRange(location: 0, length: (value as NSString).length), withTemplate: replacement)
            }
        }
        for (index, snippet) in code.enumerated() { value = value.replacingOccurrences(of: "\u{E000}\(index)\u{E001}", with: snippet) }
        return value.replacingOccurrences(of: "\n", with: "<br>")
    }

    static func html(_ markdown: String) -> String {
        html(for: blocks(markdown))
    }

    static func selectionHTML(_ markdown: String) -> String? {
        let content = blocks(markdown)
        for block in content {
            if case .paragraph = block { continue }
            return html(for: content)
        }
        let inline = inlineHTML(markdown)
        let plain = escape(markdown).replacingOccurrences(of: "\n", with: "<br>")
        return inline == plain ? nil : inline
    }

    private static func html(for content: [MarkdownBlock]) -> String {
        content.map { block in
            switch block {
            case .heading(let level, let text): return "<h\(level)>\(inlineHTML(text))</h\(level)>"
            case .paragraph(let text): return "<p>\(inlineHTML(text))</p>"
            case .code(_, let text): return "<pre><code>\(escape(text))</code></pre>"
            case .quote(let text): return "<blockquote>\(inlineHTML(text))</blockquote>"
            case .divider: return "<hr>"
            case .list(let ordered, let items):
                let tag = ordered ? "ol" : "ul"
                return "<\(tag)>" + items.map {
                    let item = taskItem($0).map { "\($0.marker) \($0.text)" } ?? $0
                    return "<li>\(inlineHTML(item))</li>"
                }.joined() + "</\(tag)>"
            case .table(let headers, let rows):
                return "<table><tr>" + headers.map { "<th>\(inlineHTML($0))</th>" }.joined() + "</tr>"
                    + rows.map { "<tr>" + $0.map { "<td>\(inlineHTML($0))</td>" }.joined() + "</tr>" }.joined() + "</table>"
            }
        }.joined(separator: "\n")
    }
}

struct MarkdownPreview: View {
    let text: String
    var inConversation = false
    var body: some View {
        let blocks = MarkdownDocument.blocks(text)
        VStack(alignment: .leading, spacing: 12) {
            if blocks.allSatisfy({ block in
                if case .paragraph = block { return true }
                return false
            }) {
                // Keep blank lines, indentation and trailing whitespace in a plain-text answer.
                blockView(.paragraph(text))
            } else {
                ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                    blockView(block)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
    }

    static func inlineText(_ source: String) -> AttributedString {
        guard var text = try? AttributedString(markdown: source, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        else { return AttributedString(source) }
        let styles: InlinePresentationIntent = [.stronglyEmphasized, .emphasized, .strikethrough, .code]
        var hasMarkup = false
        for run in text.runs {
            if run.imageURL != nil {
                // Render only the model's alt text, even for a remotely hosted image.
                text[run.range].imageURL = nil
                hasMarkup = true
            }
            if let url = run.link {
                if ["https", "http", "notes"].contains(url.scheme?.lowercased() ?? "") {
                    hasMarkup = true
                } else {
                    text[run.range].link = nil
                }
            }
            if let intent = run.inlinePresentationIntent, !intent.intersection(styles).isEmpty { hasMarkup = true }
        }
        // A plain path, HTML tag or entity can resemble Markdown. Keep its literal spelling.
        return hasMarkup ? text : AttributedString(source)
    }

    private func inline(_ text: String) -> Text { Text(Self.inlineText(text)) }

    @ViewBuilder private func horizontal<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        if inConversation {
            MarkdownHorizontalScroll(content: content().textSelection(.enabled).fixedSize())
        } else {
            ScrollView(.horizontal, content: content)
        }
    }

    @ViewBuilder private func blockView(_ block: MarkdownBlock) -> some View {
        switch block {
        case .heading(let level, let text):
            inline(text).font(.system(size: level == 1 ? 22 : level == 2 ? 18 : 15, weight: .semibold))
        case .paragraph(let text): inline(text).font(.system(size: 13)).lineSpacing(4)
        case .code(let language, let text):
            VStack(alignment: .leading, spacing: 6) {
                if !language.isEmpty { Text(language).font(.caption2).foregroundColor(.secondary) }
                horizontal { Text(verbatim: text).font(.system(size: 12, design: .monospaced)).fixedSize(horizontal: true, vertical: false) }
            }.padding(10).background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))
        case .list(let ordered, let items):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    HStack(alignment: .top, spacing: 8) {
                        Text(MarkdownDocument.taskItem(item)?.marker ?? (ordered ? "\(index + 1)." : "•")).foregroundColor(.secondary)
                        inline(MarkdownDocument.taskItem(item)?.text ?? item)
                    }.font(.system(size: 13))
                }
            }
        case .quote(let text):
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 2).fill(Color.accentColor.opacity(0.5)).frame(width: 3)
                inline(text).foregroundColor(.secondary).font(.system(size: 13))
            }.fixedSize(horizontal: false, vertical: true)
        case .divider: Divider()
        case .table(let headers, let rows):
            horizontal {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                    GridRow { ForEach(Array(headers.enumerated()), id: \.offset) { _, text in inline(text).bold() } }
                    Divider().gridCellUnsizedAxes(.horizontal)
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        GridRow { ForEach(Array(row.enumerated()), id: \.offset) { _, text in inline(text) } }
                    }
                }.font(.system(size: 12)).padding(10)
            }.background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 7))
        }
    }
}

/// Use AppKit's horizontal scroller while forwarding vertical gestures to the transcript.
private struct MarkdownHorizontalScroll<Content: View>: NSViewRepresentable {
    let content: Content

    func makeCoordinator() -> NSHostingController<Content> { NSHostingController(rootView: content) }

    func makeNSView(context: Context) -> MarkdownBlockScroll {
        let scroll = MarkdownBlockScroll()
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.verticalScrollElasticity = .none
        context.coordinator.sizingOptions = []
        scroll.documentView = context.coordinator.view
        return scroll
    }

    func updateNSView(_ scroll: MarkdownBlockScroll, context: Context) {
        context.coordinator.rootView = content
        let size = context.coordinator.sizeThatFits(in: NSSize(width: CGFloat.greatestFiniteMagnitude,
                                                                height: CGFloat.greatestFiniteMagnitude))
        scroll.documentView?.setFrameSize(NSSize(width: ceil(size.width), height: ceil(size.height)))
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView scroll: MarkdownBlockScroll, context: Context) -> CGSize? {
        guard let size = scroll.documentView?.frame.size else { return nil }
        let width = proposal.width ?? size.width
        let scrollerHeight = scroll.scrollerStyle == .legacy && size.width > width
            ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
        return CGSize(width: width, height: size.height + scrollerHeight)
    }
}

private final class MarkdownBlockScroll: NSScrollView {
    private var horizontalGesture: Bool?

    override func scrollWheel(with event: NSEvent) {
        guard let parent = enclosingScrollView else { super.scrollWheel(with: event); return }
        if (event.phase.isEmpty && event.momentumPhase.isEmpty) ||
            event.phase.contains(.mayBegin) || event.phase.contains(.began) {
            horizontalGesture = nil
        }
        let x = abs(event.scrollingDeltaX), y = abs(event.scrollingDeltaY)
        if horizontalGesture == nil && (x > 0 || y > 0) {
            horizontalGesture = x > y || event.modifierFlags.contains(.shift)
        }
        if horizontalGesture == true {
            super.scrollWheel(with: event)
        } else {
            parent.scrollWheel(with: event)
        }
    }
}
