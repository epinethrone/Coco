import SwiftUI

/// One run of text inside a block, and where it sits in the message's
/// plain text, so a single reveal front can sweep across every block in
/// reading order (`base` counts the characters of everything before it).
struct MarkdownInline: Equatable, Sendable {
    var text: AttributedString
    var base = 0
    var count: Int { text.characters.count }

    /// The first `n` characters, attributes (a link, bold, code) carried
    /// with them, at the same `base`: what a reveal front has reached.
    func prefix(_ n: Int) -> MarkdownInline {
        guard n < count else { return self }
        var copy = self
        let end = text.index(text.startIndex, offsetByCharacters: max(0, n))
        copy.text = AttributedString(text[..<end])
        return copy
    }
}

struct MarkdownTable: Equatable, Sendable {
    enum Align: Equatable, Sendable { case leading, center, trailing }
    var alignments: [Align]
    var header: [MarkdownInline]
    var rows: [[MarkdownInline]]
}

/// A reply, read as blocks instead of one run of characters: headings,
/// lists, quotes, code, tables and rules draw as themselves, and the
/// blank lines the host puts at the edges of a message are not content.
indirect enum MarkdownBlock: Equatable, Sendable {
    case paragraph(MarkdownInline)
    case heading(level: Int, text: MarkdownInline)
    case list(ordered: Bool, start: Int, items: [[MarkdownBlock]])
    case quote([MarkdownBlock])
    case code(language: String, text: MarkdownInline)
    case table(MarkdownTable)
    /// A rule has no text of its own; `base` is the slot it holds in the
    /// reveal front so it can appear with the content that follows it.
    case rule(base: Int)
}

enum MarkdownParser {
    /// The blocks of `source`. Whitespace around the message is dropped;
    /// everything else is the host's Markdown, read with the system's
    /// CommonMark parser (headings, lists, quotes, fences, tables, rules,
    /// emphasis, code, links, strikethrough). A single line break inside a
    /// paragraph stays a line break, as the model wrote it.
    static func parse(_ source: String) -> [MarkdownBlock] {
        let text = ChatText.trimmed(source)
        guard !text.isEmpty else { return [] }
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false,
            interpretedSyntax: .full,
            failurePolicy: .returnPartiallyParsedIfPossible)
        guard let attributed = try? AttributedString(markdown: text, options: options) else {
            return numbered([.paragraph(MarkdownInline(text: AttributedString(text)))])
        }
        let root = Node(kind: .root, identity: 0)
        var loose: Node?
        for run in attributed.runs {
            var piece = AttributedString(attributed[run.range])
            piece.presentationIntent = nil
            guard let intent = run.presentationIntent, !intent.components.isEmpty else {
                // Text outside any block still belongs to one paragraph.
                let node = loose ?? Node(kind: .paragraph, identity: -1)
                if loose == nil { loose = node; root.children.append(node) }
                node.inline.append(piece)
                continue
            }
            var node = root
            for component in intent.components.reversed() {
                if let last = node.children.last, last.identity == component.identity {
                    node = last
                } else {
                    let child = Node(kind: Node.kind(of: component.kind), identity: component.identity)
                    node.children.append(child)
                    node = child
                }
            }
            node.inline.append(piece)
        }
        return numbered(root.children.flatMap(blocks(of:)))
    }

    /// The message presentation is always vertical, including while streaming.
    /// Keep the parsed table model for data consumers; never discard links or
    /// inline attributes when constructing the display text.
    static func messageBlocks(_ blocks: [MarkdownBlock], streaming: Bool = false) -> [MarkdownBlock] {
        func convert(_ blocks: [MarkdownBlock]) -> [MarkdownBlock] {
            blocks.flatMap { block -> [MarkdownBlock] in
                switch block {
                case .table(let table):
                    if table.rows.isEmpty {
                        // Wait for the first complete row during streaming; a
                        // settled header-only table still retains its content.
                        if streaming { return [] }
                        return table.header.filter { $0.count > 0 }.map(MarkdownBlock.paragraph)
                    }
                    return table.rows.map { row in
                        var text = AttributedString()
                        for column in 0..<max(table.header.count, row.count) {
                            if column > 0 { text.append(AttributedString("\n")) }
                            var label = column < table.header.count ? table.header[column].text : AttributedString()
                            if label.characters.allSatisfy(\.isWhitespace) {
                                label = AttributedString("Column \(column + 1)")
                            }
                            label.inlinePresentationIntent = .stronglyEmphasized
                            text.append(label)
                            text.append(AttributedString(": "))
                            let value = column < row.count ? row[column].text : AttributedString()
                            text.append(value.characters.isEmpty ? AttributedString("—") : value)
                        }
                        return .paragraph(MarkdownInline(text: text))
                    }
                case .list(let ordered, let start, let items):
                    return [.list(ordered: ordered, start: start, items: items.map(convert))]
                case .quote(let inner): return [.quote(convert(inner))]
                default: return [block]
                }
            }
        }
        return numbered(convert(blocks))
    }

    /// The text the reveal clock follows: every inline run, in order, one
    /// line apart. `base` of each run indexes into this string.
    static func plainText(of blocks: [MarkdownBlock]) -> String {
        var parts: [String] = []
        visit(blocks) { parts.append(String($0.text.characters)) }
        return parts.joined(separator: "\n")
    }

    /// Display-only quote summary. Keep the original reply target unchanged.
    static func replyPreview(_ source: String) -> String {
        var parts: [String] = []
        visit(messageBlocks(parse(source))) { inline in
            var piece = ""
            for run in inline.text.runs {
                var text = String(inline.text[run.range].characters)
                if run.link != nil, text.hasSuffix(MarkdownLinks.arrow) {
                    text.removeLast(MarkdownLinks.arrow.count)
                }
                piece += text
            }
            parts.append(piece)
        }
        return parts.joined(separator: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// True when the blocks hold nothing a person would see.
    static func isBlank(_ blocks: [MarkdownBlock]) -> Bool {
        blocks.allSatisfy { block in
            switch block {
            case .rule: return false
            case .paragraph(let t), .heading(_, let t), .code(_, let t):
                return t.text.characters.allSatisfy(\.isWhitespace)
            case .list(_, _, let items): return isBlank(items.flatMap { $0 })
            case .quote(let inner): return isBlank(inner)
            case .table(let table): return table.header.isEmpty && table.rows.isEmpty
            }
        }
    }

    // MARK: Building the tree

    private final class Node {
        enum Kind {
            case root, paragraph, heading(Int), code(String), rule, quote
            case ordered, unordered, item(Int)
            case table([MarkdownTable.Align]), headerRow, row, cell(Int)
        }
        let kind: Kind
        let identity: Int
        var children: [Node] = []
        var inline = AttributedString()

        init(kind: Kind, identity: Int) { self.kind = kind; self.identity = identity }

        static func kind(of kind: PresentationIntent.Kind) -> Kind {
            switch kind {
            case .paragraph: return .paragraph
            case .header(let level): return .heading(level)
            case .orderedList: return .ordered
            case .unorderedList: return .unordered
            case .listItem(let ordinal): return .item(ordinal)
            case .codeBlock(let hint): return .code(hint ?? "")
            case .blockQuote: return .quote
            case .thematicBreak: return .rule
            case .table(let columns):
                return .table(columns.map {
                    switch $0.alignment {
                    case .center: .center
                    case .right: .trailing
                    default: .leading
                    }
                })
            case .tableHeaderRow: return .headerRow
            case .tableRow: return .row
            case .tableCell(let column): return .cell(column)
            @unknown default: return .paragraph
            }
        }
    }

    private static func blocks(of node: Node) -> [MarkdownBlock] {
        switch node.kind {
        case .root:
            return node.children.flatMap(blocks(of:))
        case .paragraph:
            let text = hardened(node.inline)
            return text.characters.isEmpty ? [] : [.paragraph(MarkdownInline(text: text))]
        case .heading(let level):
            let text = hardened(node.inline)
            return text.characters.isEmpty ? [] : [.heading(level: level, text: MarkdownInline(text: text))]
        case .code(let language):
            var text = String(node.inline.characters)
            if text.hasSuffix("\n") { text.removeLast() }
            return [.code(language: language, text: MarkdownInline(text: AttributedString(text)))]
        case .rule:
            return [.rule(base: 0)]
        case .quote:
            let inner = node.children.flatMap(blocks(of:))
            return inner.isEmpty ? [] : [.quote(inner)]
        case .ordered, .unordered:
            var ordered = false
            if case .ordered = node.kind { ordered = true }
            var start = 1
            var items: [[MarkdownBlock]] = []
            for child in node.children {
                guard case .item(let ordinal) = child.kind else { continue }
                if items.isEmpty { start = ordinal }
                var inner = child.children.flatMap(blocks(of:))
                if inner.isEmpty, !child.inline.characters.isEmpty {
                    inner = [.paragraph(MarkdownInline(text: hardened(child.inline)))]
                }
                items.append(inner)
            }
            return items.isEmpty ? [] : [.list(ordered: ordered, start: start, items: items)]
        case .table(let alignments):
            var header: [MarkdownInline] = []
            var rows: [[MarkdownInline]] = []
            for child in node.children {
                let cells = child.children.compactMap { cell -> (Int, MarkdownInline)? in
                    guard case .cell(let column) = cell.kind else { return nil }
                    return (column, MarkdownInline(text: hardened(cell.inline)))
                }.sorted { $0.0 < $1.0 }
                // PresentationIntent column indexes are zero-based. Empty cells may
                // have no attributed runs; place by index rather than compacting.
                var placed = Array(repeating: MarkdownInline(text: AttributedString()), count: alignments.count)
                for (column, cell) in cells where placed.indices.contains(column) {
                    placed[column] = cell
                }
                switch child.kind {
                case .headerRow: header = placed
                case .row: rows.append(placed)
                default: break
                }
            }
            return [.table(MarkdownTable(alignments: alignments, header: header, rows: rows))]
        case .item, .headerRow, .row, .cell:
            return node.children.flatMap(blocks(of:))
        }
    }

    /// Soft and hard line breaks both become a plain newline: a chat
    /// reply keeps the lines the model wrote.
    private static func hardened(_ text: AttributedString) -> AttributedString {
        var out = AttributedString()
        var openLink: URL?
        func closeLink() {
            guard let url = openLink else { return }
            out.append(MarkdownLinks.affordance(for: url))
            openLink = nil
        }
        for run in text.runs {
            if let intent = run.inlinePresentationIntent,
               intent.contains(.softBreak) || intent.contains(.lineBreak) {
                closeLink()
                out.append(AttributedString("\n"))
                continue
            }
            if run.link != openLink { closeLink() }
            var piece = AttributedString(text[run.range])
            if let url = run.link {
                piece.underlineStyle = .single
                openLink = url
            }
            out.append(piece)
        }
        closeLink()
        return out
    }

    // MARK: Reveal offsets

    private static func numbered(_ blocks: [MarkdownBlock]) -> [MarkdownBlock] {
        var next = 0
        return blocks.map { number($0, &next) }
    }

    private static func number(_ block: MarkdownBlock, _ next: inout Int) -> MarkdownBlock {
        func place(_ inline: MarkdownInline) -> MarkdownInline {
            var copy = inline
            copy.base = next
            next += inline.count + 1
            return copy
        }
        switch block {
        case .paragraph(let t): return .paragraph(place(t))
        case .heading(let level, let t): return .heading(level: level, text: place(t))
        case .code(let language, let t): return .code(language: language, text: place(t))
        case .rule:
            let placed = MarkdownBlock.rule(base: next)
            next += 1
            return placed
        case .quote(let inner): return .quote(inner.map { number($0, &next) })
        case .list(let ordered, let start, let items):
            return .list(ordered: ordered, start: start, items: items.map { $0.map { number($0, &next) } })
        case .table(var table):
            table.header = table.header.map(place)
            table.rows = table.rows.map { $0.map(place) }
            return .table(table)
        }
    }

    private static func visit(_ blocks: [MarkdownBlock], _ body: (MarkdownInline) -> Void) {
        for block in blocks {
            switch block {
            case .paragraph(let t), .heading(_, let t), .code(_, let t): body(t)
            case .rule: body(MarkdownInline(text: AttributedString()))
            case .quote(let inner): visit(inner, body)
            case .list(_, _, let items): items.forEach { visit($0, body) }
            case .table(let table):
                table.header.forEach(body)
                table.rows.forEach { $0.forEach(body) }
            }
        }
    }
}

/// What a message's words look like before any layout: the host sends
/// paragraph breaks at the edges of a segment, and those are never part
/// of what was said.
enum ChatText {
    static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// A reply that is still being written ends in the middle of something:
/// half a table row, a list marker with no words after it. Drawn as is,
/// that tail would flicker between shapes (a table header shows as a line
/// of pipes until its divider arrives, then jumps into a grid).
/// The unfinished tail is held back until it is whole; only the end is ever held back, never the middle.
enum PartialBlockTrimmer {
    static func trim(_ source: String) -> String {
        let whole = source.components(separatedBy: "\n")
        // Inside a code fence everything is code, pipes and dashes included.
        if whole.filter({ $0.trimmed.hasPrefix("```") }).count % 2 == 1 { return source }
        var lines = whole
        let finished = lines.last?.isEmpty == true       // the text ends with a line break
        if finished { lines.removeLast() }

        // A table still being written: held back until its divider row is
        // whole, and then only as far as its last finished row.
        var start = lines.count
        while start > 0, isTableLine(lines[start - 1]) { start -= 1 }
        if start < lines.count {
            let run = Array(lines[start...])
            let columns = cells(of: run[0]).count
            let dividerWhole = run.count > 2 || finished || (run.count == 2 && run[1].trimmed.hasSuffix("|"))
            let established = run.count >= 2 && isDivider(run[1], columns: columns) && dividerWhole
            if !established {
                lines.removeSubrange(start...)
            } else if !finished, run.count > 2, let last = lines.last, !last.trimmed.hasSuffix("|") {
                lines.removeLast()
            }
        }
        // A marker with nothing after it yet.
        if let last = lines.last, isBareMarker(last) { lines.removeLast() }
        // A link whose address is still arriving reads as its label.
        var edited = false
        if !finished, let last = lines.last, let readable = readableLinkTail(last), readable != last {
            lines[lines.count - 1] = readable
            edited = true
        }
        // A reply with nothing unfinished at its end is returned as it came.
        if !edited, lines.count == whole.count - (finished ? 1 : 0) { return source }
        return lines.joined(separator: "\n")
    }

    /// `see [docs](https://exa` is half a link: drawn as it is, the reader
    /// would watch raw syntax until the closing bracket arrives. Until
    /// then it shows as its label (`see docs`); `[docs]` alone, with
    /// nothing after it, is ordinary text and is left alone. Returns nil
    /// when the line's end is not an unfinished link.
    static func readableLinkTail(_ line: String) -> String? {
        if line.filter({ $0 == "`" }).count % 2 == 1 { return nil }
        let chars = Array(line)
        guard let open = chars.lastIndex(of: "[") else { return nil }
        let isImage = open > 0 && chars[open - 1] == "!"
        let start = isImage ? open - 1 : open
        let rest = Array(chars[(open + 1)...])
        if let close = rest.firstIndex(of: "]") {
            // `[label](address` with no closing parenthesis yet.
            let after = rest[(close + 1)...]
            guard after.first == "(", !after.contains(")") else { return nil }
            let label = String(rest[..<close])
            return String(chars[..<start]) + (isImage ? "" : label)
        }
        // `[label` still waiting for its bracket.
        return String(chars[..<start]) + (isImage ? "" : String(rest))
    }

    private static func isTableLine(_ line: String) -> Bool { line.trimmed.hasPrefix("|") }

    static func cells(of line: String) -> [String] {
        var body = line.trimmed
        if body.hasPrefix("|") { body.removeFirst() }
        if body.hasSuffix("|") { body.removeLast() }
        return body.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmed }
    }

    private static func isDivider(_ line: String, columns: Int) -> Bool {
        let parts = cells(of: line)
        guard parts.count == columns, columns > 0 else { return false }
        return parts.allSatisfy { cell in
            var core = Substring(cell)
            if core.hasPrefix(":") { core = core.dropFirst() }
            if core.hasSuffix(":") { core = core.dropLast() }
            return !core.isEmpty && core.allSatisfy { $0 == "-" }
        }
    }

    private static func isBareMarker(_ line: String) -> Bool {
        let text = line.trimmed
        if ["-", "*", "+", ">"].contains(text) { return true }
        if !text.isEmpty, text.count <= 6, text.allSatisfy({ $0 == "#" }) { return true }
        let digits = text.prefix { $0.isNumber }
        if !digits.isEmpty, digits.count <= 3, text.count == digits.count + 1, let end = text.last, end == "." || end == ")" {
            return true
        }
        return false
    }
}

private extension StringProtocol {
    var trimmed: String { String(self).trimmingCharacters(in: .whitespaces) }
}


/// How a link looks and what it points at, kept apart from the view so the
/// rules (every web link is underlined, carries an arrow that says it
/// leaves the app, and stays tappable) are tested without drawing.
enum MarkdownLinks {
    /// U+2197 with the text-presentation selector, so it never turns into
    /// a colour emoji. It joins the link's own run: it is tappable with the
    /// label and is revealed with it.
    static let arrow = "\u{2197}\u{FE0E}"

    static func affordance(for url: URL) -> AttributedString {
        var mark = AttributedString(arrow)
        mark.link = url
        mark.underlineStyle = .single
        return mark
    }

    /// A colour for link text that reads on the bubble's surface in both
    /// appearances. The chat theme colours are pastels made for fills, so
    /// the link takes the theme's hue, darker in light mode and lighter in
    /// dark mode.
    static func color(for theme: Color) -> Color {
        let base = UIColor(theme)
        return Color(uiColor: UIColor { traits in
            var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
            base.resolvedColor(with: traits).getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
            if traits.userInterfaceStyle == .dark {
                return UIColor(hue: hue, saturation: min(saturation, 0.45), brightness: 0.92, alpha: 1)
            }
            return UIColor(hue: hue, saturation: max(saturation, 0.55), brightness: 0.38, alpha: 1)
        })
    }

    /// `text` with every link run underlined and in `color`.
    static func styled(_ text: AttributedString, color: Color) -> AttributedString {
        var out = text
        for run in out.runs where run.link != nil {
            out[run.range].foregroundColor = color
            out[run.range].underlineStyle = .single
        }
        return out
    }

    /// The links in `text`, in order.
    static func urls(in text: AttributedString) -> [URL] {
        text.runs.compactMap(\.link)
    }
}

/// What a reveal front that has reached `revealed` characters of the
/// message's plain text may show. The layout follows this prefix, never the
/// whole buffer: a block, a list item, a table row or a code background
/// exists only once its own first character is visible, so nothing
/// structural appears ahead of the words it belongs to. Blocks keep their
/// order, so a block's index (its identity in the stack) never changes
/// once it exists.
enum MarkdownReveal {
    /// `total` is the length of `MarkdownParser.plainText(of:)`.
    static func prefix(_ blocks: [MarkdownBlock], revealed r: Int, total: Int) -> [MarkdownBlock] {
        blocks.compactMap { prefix($0, revealed: r, total: total) }
    }

    private static func shows(_ inline: MarkdownInline, revealed r: Int) -> Bool {
        inline.count == 0 ? r >= inline.base : r > inline.base
    }

    private static func prefix(_ block: MarkdownBlock, revealed r: Int, total: Int) -> MarkdownBlock? {
        func cut(_ inline: MarkdownInline) -> MarkdownInline { inline.prefix(max(0, r - inline.base)) }
        switch block {
        case .paragraph(let t): return shows(t, revealed: r) ? .paragraph(cut(t)) : nil
        case .heading(let level, let t): return shows(t, revealed: r) ? .heading(level: level, text: cut(t)) : nil
        case .code(let language, let t): return shows(t, revealed: r) ? .code(language: language, text: cut(t)) : nil
        case .rule(let base):
            // With content after it, a rule waits for that content's first
            // character; as the last thing in the message it goes with the
            // text before it.
            let visible = base < total ? r > base + 1 : r >= base
            return visible ? block : nil
        case .quote(let inner):
            let shown = prefix(inner, revealed: r, total: total)
            return shown.isEmpty ? nil : .quote(shown)
        case .list(let ordered, let start, let items):
            let shown = items.map { prefix($0, revealed: r, total: total) }
            guard let last = shown.lastIndex(where: { !$0.isEmpty }) else { return nil }
            return .list(ordered: ordered, start: start, items: Array(shown[...last]))
        case .table(var table):
            guard let first = table.header.first, shows(first, revealed: r) else { return nil }
            table.header = table.header.map(cut)
            let rows = table.rows.map { $0.map(cut) }
            let kept = table.rows.lastIndex { row in row.contains { shows($0, revealed: r) } }
            table.rows = kept.map { Array(rows[...$0]) } ?? []
            return .table(table)
        }
    }
}
