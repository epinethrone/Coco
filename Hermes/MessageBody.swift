import SwiftUI

/// The reveal front for one message: the clock and the moment being
/// drawn, shared by every block so the words appear in reading order
/// across paragraphs, lists and tables, never block by block.
struct RevealContext {
    let clock: RevealClock
    let now: Double
}

/// A reply, drawn as the blocks it is made of. Settled messages are
/// plain views; while a reply streams (and for a moment after, so the
/// last words finish fading) the same blocks are drawn through the
/// word-fade renderer, with one clock for the whole message. Earlier
/// blocks keep their place and their text: only the tail changes.
struct MessageBody<Container: View>: View {
    let text: String
    let isStreaming: Bool
    let haptics: Bool
    let container: (MarkdownBlockStack) -> Container
    @State private var box = RevealBox()
    @State private var fading = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(text: String, isStreaming: Bool, haptics: Bool = true,
         @ViewBuilder container: @escaping (MarkdownBlockStack) -> Container) {
        self.text = text
        self.isStreaming = isStreaming
        self.haptics = haptics
        self.container = container
    }

    var body: some View {
        let blocks = MarkdownParser.messageBlocks(MarkdownParser.parse(isStreaming ? PartialBlockTrimmer.trim(text) : text), streaming: isStreaming)
        Group {
            if (fading || isStreaming) && !reduceMotion {
                let plain = MarkdownParser.plainText(of: blocks)
                let total = plain.count
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { _ in
                    let frame = box.sample(plain, at: ProcessInfo.processInfo.systemUptime)
                    let shown = MarkdownReveal.prefix(blocks, revealed: frame.count, total: total)
                    // The surface, its padding and the revealed text are laid
                    // out in this same frame. Only glyph opacity animates.
                    container(MarkdownBlockStack(blocks: shown, reveal: RevealContext(clock: box.clock, now: frame.now)))
                        .transaction { $0.animation = nil; $0.disablesAnimations = true }
                        .modifier(RevealFrameDriver(box: box, frame: frame, isStreaming: isStreaming,
                                                   haptics: haptics, fading: $fading))
                }
            } else {
                container(MarkdownBlockStack(blocks: blocks, reveal: nil))
            }
        }
        .modifier(RevealDriver(box: box, isStreaming: isStreaming, fading: $fading))
    }
}

extension MessageBody where Container == MarkdownBlockStack {
    init(text: String, isStreaming: Bool, haptics: Bool = true) {
        self.init(text: text, isStreaming: isStreaming, haptics: haptics) { $0 }
    }
}

/// The vertical rhythm between blocks. Code and parsed rich content use
/// 16-point component spacing; margins collapse to the larger of the two. The text-block values (paragraph, heading,
/// list item) are chosen by eye.
enum MarkdownSpacing {
    static let rich: CGFloat = 16
    static let betweenBlocks: CGFloat = 12
    static let beforeHeading: CGFloat = 20
    static let afterHeading: CGFloat = 8
    static let listItem: CGFloat = 6
    static let rule: CGFloat = 16

    static func before(_ block: MarkdownBlock) -> CGFloat {
        switch block {
        case .heading: beforeHeading
        case .code, .table: rich
        case .rule: rule
        default: 0
        }
    }

    static func after(_ block: MarkdownBlock) -> CGFloat {
        switch block {
        case .heading: afterHeading
        case .code, .table: rich
        case .rule: rule
        default: betweenBlocks
        }
    }

    static func gap(_ previous: MarkdownBlock, _ next: MarkdownBlock, tight: Bool = false) -> CGFloat {
        let gap = max(after(previous), before(next))
        return tight ? min(gap, 8) : gap
    }
}

struct MarkdownBlockStack: View {
    let blocks: [MarkdownBlock]
    let reveal: RevealContext?
    /// Inside a list item or a quote the blocks sit closer together.
    var tight = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                MarkdownBlockView(block: block, reveal: reveal)
                    .padding(.top, index == 0 ? 0 : MarkdownSpacing.gap(blocks[index - 1], block, tight: tight))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct MarkdownInlineText: View {
    let inline: MarkdownInline
    let reveal: RevealContext?
    @Environment(\.themeColor) private var themeColor

    var body: some View {
        // Links wear the theme's hue in a shade that reads on the bubble,
        // underlined and followed by an arrow; the run keeps its URL, so
        // a tap opens it.
        let linkColor = MarkdownLinks.color(for: themeColor)
        let styled = MarkdownLinks.styled(inline.text, color: linkColor)
        Group {
            if let reveal {
                RevealedInlineText(text: styled, clock: reveal.clock, now: reveal.now, base: inline.base)
            } else {
                Text(styled)
            }
        }
        .tint(linkColor)
        .lineSpacing(4)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct MarkdownBlockView: View {
    let block: MarkdownBlock
    let reveal: RevealContext?

    var body: some View {
        switch block {
        case .paragraph(let inline):
            MarkdownInlineText(inline: inline, reveal: reveal)
        case .heading(let level, let inline):
            MarkdownInlineText(inline: inline, reveal: reveal)
                .font(Self.headingFont(level))
        case .list(let ordered, let start, let items):
            VStack(alignment: .leading, spacing: MarkdownSpacing.listItem) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(ordered ? "\(start + index)." : "•")
                            .monospacedDigit()
                            .frame(minWidth: ordered ? 22 : 12, alignment: .trailing)
                            .accessibilityHidden(ordered ? false : true)
                        MarkdownBlockStack(blocks: item, reveal: reveal, tight: true)
                    }
                }
            }
            .padding(.leading, 2)
        case .quote(let inner):
            MarkdownBlockStack(blocks: inner, reveal: reveal, tight: true)
                .foregroundStyle(.secondary)
                .padding(.leading, 14)
                .overlay(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.4)).frame(width: 3)
                }
        case .code(let language, let inline):
            CodeBlockView(language: language, inline: inline, reveal: reveal)
        case .table(let table):
            MarkdownBlockStack(blocks: MarkdownParser.messageBlocks([.table(table)]), reveal: nil)
        case .rule:
            Divider()
        }
    }

    static func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: .system(size: 22, weight: .bold)
        case 2: .system(size: 20, weight: .semibold)
        case 3: .system(size: 18, weight: .semibold)
        default: .system(size: 17, weight: .semibold)
        }
    }
}

struct CodeBlockView: View {
    let language: String
    let inline: MarkdownInline
    let reveal: RevealContext?
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(language.isEmpty ? "Code" : language)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button {
                    UIPasteboard.general.string = String(inline.text.characters)
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copied = false
                    }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 20)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(copied ? "Copied" : "Copy code")
            }
            ScrollView(.horizontal, showsIndicators: false) {
                Group {
                    if let reveal {
                        RevealedInlineText(text: inline.text, clock: reveal.clock, now: reveal.now, base: inline.base)
                    } else {
                        Text(inline.text)
                    }
                }
                .font(.system(size: 14.5, design: .monospaced))
                .lineSpacing(2)
                .fixedSize(horizontal: true, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.page, in: RoundedRectangle(cornerRadius: 12))
    }
}
