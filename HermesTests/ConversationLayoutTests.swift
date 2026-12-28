import Testing
import SwiftUI
import UIKit
@testable import Hermes

// MARK: - Reveal frontier and layout

private let sample = """
Intro line here.

- first item
- second item

---

> quoted words

| A | B |
|---|---|
| one | two |
| three | four |

```swift
let x = 1
```

End.
"""

/// Counts of the structural elements in a block list, so "nothing appears
/// early" is a comparison of numbers.
private struct Shape: Equatable {
    var blocks = 0, items = 0, quotes = 0, rules = 0, rows = 0, codes = 0, tables = 0

    init(_ blocks: [MarkdownBlock]) {
        for block in blocks {
            self.blocks += 1
            switch block {
            case .list(_, _, let items):
                self.items += items.count
                for item in items { add(Shape(item)) }
            case .quote(let inner): quotes += 1; add(Shape(inner))
            case .rule: rules += 1
            case .code: codes += 1
            case .table(let table): tables += 1; rows += table.rows.count
            default: break
            }
        }
    }

    private mutating func add(_ o: Shape) {
        blocks += o.blocks; items += o.items; quotes += o.quotes; rules += o.rules
        rows += o.rows; codes += o.codes; tables += o.tables
    }

    func atMost(_ o: Shape) -> Bool {
        blocks <= o.blocks && items <= o.items && quotes <= o.quotes && rules <= o.rules
            && rows <= o.rows && codes <= o.codes && tables <= o.tables
    }
}

private func inlines(_ blocks: [MarkdownBlock]) -> [MarkdownInline] {
    var out: [MarkdownInline] = []
    for block in blocks {
        switch block {
        case .paragraph(let t), .heading(_, let t), .code(_, let t): out.append(t)
        case .quote(let inner): out += inlines(inner)
        case .list(_, _, let items): out += items.flatMap(inlines)
        case .table(let table): out += table.header + table.rows.flatMap { $0 }
        case .rule: break
        }
    }
    return out
}

@MainActor
@Suite("Layout follows the revealed text, not the buffer")
struct RevealLayoutTests {
    private let blocks = MarkdownParser.parse(sample)
    private var plain: String { MarkdownParser.plainText(of: blocks) }

    private func stack(_ blocks: [MarkdownBlock], reveal: Bool = false) -> some View {
        var clock = RevealClock()
        clock.sync(text: MarkdownParser.plainText(of: self.blocks), now: 0)
        return MarkdownBlockStack(blocks: blocks, reveal: reveal ? RevealContext(clock: clock, now: 100) : nil)
            .frame(width: 330)
    }

    private func height(_ blocks: [MarkdownBlock], reveal: Bool = false) -> CGFloat {
        LayoutHarness.size(of: stack(blocks, reveal: reveal), width: 330).height
    }

    @Test("At every front position the blocks hold only characters already revealed")
    func onlyRevealedCharacters() {
        let flat = Array(plain)
        let total = flat.count
        for r in 0...total {
            let shown = MarkdownReveal.prefix(blocks, revealed: r, total: total)
            for inline in inlines(shown) {
                let end = inline.base + inline.count
                #expect(end <= max(r, inline.base), "r=\(r) base=\(inline.base) count=\(inline.count)")
                if inline.count > 0 {
                    #expect(String(flat[inline.base..<end]) == String(inline.text.characters))
                }
            }
        }
    }

    @Test("List markers, rules, quote bars, table rows and code backgrounds appear only with their own text")
    func structureArrivesWithText() {
        let total = plain.count
        var previous = Shape([])
        for r in 0...total {
            let shape = Shape(MarkdownReveal.prefix(blocks, revealed: r, total: total))
            #expect(previous.atMost(shape), "structure went backwards at r=\(r)")
            previous = shape
        }
        #expect(previous == Shape(blocks))

        func shape(at r: Int) -> Shape { Shape(MarkdownReveal.prefix(blocks, revealed: r, total: total)) }
        let all = inlines(blocks)
        func base(of text: String) -> Int { all.first { String($0.text.characters) == text }!.base }

        // Before the first item's first character there is no list; with it, exactly one item.
        #expect(shape(at: base(of: "first item")).items == 0)
        #expect(shape(at: base(of: "first item") + 1).items == 1)
        #expect(shape(at: base(of: "second item")).items == 1)
        #expect(shape(at: base(of: "second item") + 1).items == 2)
        // The quote bar waits for the quoted word.
        #expect(shape(at: base(of: "quoted words")).quotes == 0)
        #expect(shape(at: base(of: "quoted words") + 1).quotes == 1)
        // The table: nothing before its header, rows one at a time.
        #expect(shape(at: base(of: "A")).tables == 0)
        #expect(shape(at: base(of: "A") + 1).tables == 1)
        #expect(shape(at: base(of: "one")).rows == 0)
        #expect(shape(at: base(of: "one") + 1).rows == 1)
        #expect(shape(at: base(of: "three")).rows == 1)
        #expect(shape(at: base(of: "three") + 1).rows == 2)
        // The code background waits for the first code character.
        #expect(shape(at: base(of: "let x = 1")).codes == 0)
        #expect(shape(at: base(of: "let x = 1") + 1).codes == 1)
        // The rule belongs with what follows it: absent until the quote begins.
        #expect(shape(at: base(of: "quoted words")).rules == 0)
        #expect(shape(at: base(of: "quoted words") + 1).rules == 1)
    }

    @Test("A rule that ends the message goes with the text before it")
    func trailingRule() {
        let blocks = MarkdownParser.parse("Before\n\n---")
        let total = MarkdownParser.plainText(of: blocks).count
        #expect(Shape(MarkdownReveal.prefix(blocks, revealed: 3, total: total)).rules == 0)
        #expect(Shape(MarkdownReveal.prefix(blocks, revealed: total, total: total)).rules == 1)
        #expect(MarkdownReveal.prefix(blocks, revealed: total, total: total) == blocks)
    }

    @Test("Revealing everything yields exactly the finished blocks")
    func fullPrefixIsWhole() {
        let total = plain.count
        #expect(MarkdownReveal.prefix(blocks, revealed: total, total: total) == blocks)
        #expect(MarkdownReveal.prefix(blocks, revealed: 0, total: total).isEmpty)
    }

    @Test("Measured height grows with the front and equals the finished height at the end")
    func heightFollowsFront() {
        let total = plain.count
        var last: CGFloat = 0
        var heights: [CGFloat] = []
        for r in stride(from: 0, through: total, by: 6) + [total] {
            let h = height(MarkdownReveal.prefix(blocks, revealed: r, total: total))
            #expect(h + 0.5 >= last, "height shrank at r=\(r): \(h) < \(last)")
            last = h
            heights.append(h)
        }
        let full = height(blocks)
        #expect(abs(last - full) < 0.5)
        // Early on the bubble is a line or two, never the size of the whole reply.
        let early = height(MarkdownReveal.prefix(blocks, revealed: 6, total: total))
        #expect(early < 40)
        #expect(early < full * 0.25)
    }

    @Test("Finalizing does not move the height: the fading stack and the plain stack measure the same")
    func finalizationDoesNotJump() {
        let total = plain.count
        let fading = height(MarkdownReveal.prefix(blocks, revealed: total, total: total), reveal: true)
        let finished = height(blocks)
        #expect(abs(fading - finished) < 0.5, "\(fading) vs \(finished)")
    }

    @Test("The clock's front is a count: nothing before a word starts, whole words after")
    func clockFront() {
        var clock = RevealClock()
        clock.sync(text: "one two three", now: 10)
        #expect(clock.revealedCount(at: 9.99) == 0)
        #expect(clock.revealedCount(at: 10) == 4)                  // "one " begins at once
        #expect(clock.revealedCount(at: 10 + RevealClock.longestStagger + 0.001) == 8)
        #expect(clock.revealedCount(at: 99) == 13)
        var last = 0
        for step in 0...100 {
            let n = clock.revealedCount(at: 9.9 + Double(step) * 0.005)
            #expect(n >= last)
            last = n
        }
        var restored = RevealClock()
        restored.sync(text: Array(repeating: "w", count: 40).joined(separator: " "), now: 3)
        #expect(restored.revealedCount(at: 3) == 79)               // a reload shows at once
    }

    @Test("A backlog never leaves the layout trailing the host by more than the lag bound")
    func backlogBounded() {
        var clock = RevealClock()
        clock.sync(text: "start", now: 0)
        let big = "start " + Array(repeating: "word", count: 300).joined(separator: " ")
        clock.sync(text: big, now: 1)
        #expect(clock.revealedCount(at: 1 + RevealClock.maxLag + 0.01) == big.count)
    }

    @Test("The haptic stays on the reveal clock: ticks follow words that began, throttled, and never come from the layout")
    func hapticsPinned() {
        var clock = RevealClock()
        clock.sync(text: "one two three four", now: 10)
        #expect(clock.wordStarts(after: 9, upTo: 10.2) == 4)
        #expect(clock.wordStarts(after: 10.2, upTo: 11) == 0)
        // The same text laid out through links and blocks stamps the same words.
        var linked = RevealClock()
        linked.sync(text: MarkdownParser.plainText(of: MarkdownParser.parse("one two three four")), now: 10)
        #expect(linked.wordStarts(after: 9, upTo: 10.2) == 4)
        var haptics = RevealHaptics()
        #expect(RevealHaptics.interval == 0.1)
        let first = haptics.tick(words: 2, now: 1, enabled: true)
        let tooSoon = haptics.tick(words: 2, now: 1.05, enabled: true)
        let next = haptics.tick(words: 1, now: 1.1, enabled: true)
        let noWords = haptics.tick(words: 0, now: 2, enabled: true)
        let disabled = haptics.tick(words: 3, now: 3, enabled: false)
        #expect(first && !tooSoon && next && !noWords && !disabled)
    }
}

// MARK: - Intrinsic sizing

@MainActor
@Suite("Bubbles hug their content under the 85% and 540 caps")
struct IntrinsicSizingTests {
    private func assistant(_ text: String) -> some View {
        MessageBody(text: text, isStreaming: false)
    }

    private let long = String(repeating: "A reply long enough to wrap across several lines. ", count: 12)

    @Test("\"Hi\" is content plus padding, the smallest bubble, far below the cap")
    func hi() async {
        let frame = await LayoutHarness.place(assistant("Hi"))
        #expect(frame.width == BubbleMetrics.minWidth)
        #expect(frame.width < BubbleMetrics.width(in: 390) / 3)
        #expect(frame.height >= BubbleMetrics.minHeight)
        #expect(frame.height < BubbleMetrics.minHeight + 8)
        #expect(frame.minX == 0)
    }

    @Test("An assistant bubble is exactly as wide as the same words in his own bubble")
    func matchesUserBubble() async {
        let text = "Can you check my calendar for Friday?"
        let reply = await LayoutHarness.place(assistant(text))
        let mine = await LayoutHarness.place(Text(text).lineSpacing(4))
        #expect(abs(reply.width - mine.width) < 1, "\(reply.width) vs \(mine.width)")
        #expect(reply.width < BubbleMetrics.width(in: 390))
    }

    @Test("Blank lines around the words add neither width nor height")
    func noBlankSpace() async {
        let plain = await LayoutHarness.place(assistant("Hi"))
        let padded = await LayoutHarness.place(assistant("\n\nHi\n\n"))
        #expect(plain == padded)
    }

    @Test("A short list is as wide as its widest line plus padding, not the row")
    func shortList() async {
        let frame = await LayoutHarness.place(assistant("- one\n- two"))
        #expect(frame.width < 150, "\(frame.width)")
        #expect(frame.width >= BubbleMetrics.minWidth)
    }

    @Test("A long reply reaches 85% of the row, and 540 on a wide window")
    func longReplyReachesCap() async {
        let narrow = await LayoutHarness.place(assistant(long))
        #expect(narrow.width <= BubbleMetrics.width(in: 390) && narrow.width > BubbleMetrics.width(in: 390) - 40, "\(narrow.width)")
        let wide = await LayoutHarness.place(assistant(long), width: 1000)
        #expect(wide.width <= 540 && wide.width > 500, "\(wide.width)")
    }

    @Test("Short code hugs; long code stops at the cap and scrolls")
    func code() async {
        let short = await LayoutHarness.place(assistant("```\nx = 1\n```"))
        #expect(short.width < BubbleMetrics.width(in: 390) - 40, "\(short.width)")
        let longLine = await LayoutHarness.place(assistant("```\n" + String(repeating: "let value = compute(); ", count: 20) + "\n```"))
        #expect(longLine.width <= BubbleMetrics.width(in: 390))
        #expect(longLine.width > BubbleMetrics.width(in: 390) - 40)
    }

    private func file(_ name: String, tokens: Int? = nil) -> MessageAttachment {
        MessageAttachment(kind: .file, name: name, path: "/tmp/\(name)", content: "abc", tokens: tokens, isPaste: false)
    }

    @Test("A file column spans messages in one run but not photos, timestamps or a different sender")
    func fileRun() {
        var a = ChatMessage(isUser: true, text: "")
        a.sentAt = Date(timeIntervalSince1970: 0)
        a.attachments = [file("one.md")]
        var b = ChatMessage(isUser: true, text: "Notes")
        b.sentAt = Date(timeIntervalSince1970: 1)
        b.attachments = [file("notes.txt")]
        let reply = ChatMessage(isUser: false, text: "OK")
        func grouped(_ messages: [ChatMessage]) -> [Bool] {
            ConversationLayout.items(for: messages).map(\.sharesFileColumn)
        }
        #expect(grouped([a, b]) == [true, true])
        #expect(grouped([a, reply, b]) == [false, false, false])
        b.sentAt = Date(timeIntervalSince1970: ConversationLayout.markerInterval)
        #expect(grouped([a, b]) == [false, false])
        a.attachments.append(file("two.md"))
        #expect(grouped([a]) == [true])
        a.attachments[1].kind = .image
        #expect(grouped([a]) == [false])
    }

    @Test("A file card takes its content's width inside the cap, and the cap when the name is long")
    func fileCard() async {
        let small = await LayoutHarness.place(AttachmentCard(attachment: file("a.md"), scope: .local), alignment: .trailing)
        #expect(small.width < 220, "\(small.width)")
        #expect(small.width >= BubbleMetrics.minWidth)
        let big = await LayoutHarness.place(AttachmentCard(attachment: file(String(repeating: "very-long-name-", count: 8) + ".md"), scope: .local), alignment: .trailing)
        #expect(big.width <= BubbleMetrics.width(in: 390))
        #expect(big.width > small.width)
        #expect(abs(small.maxX - 390) < 0.5)                      // trailing edge, like his bubble
    }
}

// MARK: - Scroll ownership

@Suite("Who owns the scroll position")
struct ScrollOwnershipTests {
    typealias S = ScrollOwnership.State

    @Test("A finger dragging above the bottom ends following at once, and coasting does too")
    func userTakesOver() {
        for phase in [ScrollOwnership.Phase.interacting, .decelerating] {
            let next = ScrollOwnership.resolve(S(following: true), distanceFromBottom: 30, phase: phase)
            #expect(!next.following, "\(phase)")
        }
    }

    @Test("Growth alone never turns following back on")
    func growthDoesNotReengage() {
        var state = S(following: false)
        for distance in stride(from: 5.0, through: 900.0, by: 25.0) {
            state = ScrollOwnership.resolve(state, distanceFromBottom: distance, phase: .idle)
            #expect(!state.following)
            state = ScrollOwnership.resolve(state, distanceFromBottom: distance, phase: .animating)
            #expect(!state.following)
        }
    }

    @Test("Within 1 pt of the bottom re-engages; 1.5 pt does not")
    func rejoin() {
        #expect(ScrollOwnership.resolve(S(following: false), distanceFromBottom: 1, phase: .decelerating).following)
        #expect(ScrollOwnership.resolve(S(following: false), distanceFromBottom: 0, phase: .idle).following)
        #expect(ScrollOwnership.resolve(S(following: false), distanceFromBottom: -34, phase: .idle).following)
        #expect(!ScrollOwnership.resolve(S(following: false), distanceFromBottom: 1.5, phase: .idle).following)
    }

    @Test("A reader at the very bottom keeps following while touching the thread")
    func touchAtBottom() {
        #expect(ScrollOwnership.resolve(S(following: true), distanceFromBottom: 0.4, phase: .interacting).following)
    }

    @Test("Content growth under a following reader who is not scrolling leaves following on")
    func followingSurvivesGrowth() {
        let next = ScrollOwnership.resolve(S(following: true), distanceFromBottom: 60, phase: .idle)
        #expect(next.following)
    }

    @Test("The app pins to the live edge only for a following reader with no finger on the thread")
    func pinGate() {
        #expect(ScrollOwnership.mayPinToBottom(following: true, phase: .idle))
        #expect(ScrollOwnership.mayPinToBottom(following: true, phase: .animating))
        #expect(!ScrollOwnership.mayPinToBottom(following: true, phase: .interacting))
        #expect(!ScrollOwnership.mayPinToBottom(following: true, phase: .decelerating))
        #expect(!ScrollOwnership.mayPinToBottom(following: false, phase: .idle))
    }

    @Test("A top pin holds following off until the reader leaves the pinned place or touches the thread")
    func topPinHold() {
        var state = S(following: false, holding: true)
        state = ScrollOwnership.resolve(state, distanceFromBottom: 0.5, phase: .animating)   // the scroll passes the bottom test
        #expect(!state.following && state.holding)
        state = ScrollOwnership.resolve(state, distanceFromBottom: 300, phase: .idle)
        #expect(!state.holding)
        #expect(!state.following)
        // Touching the thread releases the hold.
        let touched = ScrollOwnership.resolve(S(following: false, holding: true), distanceFromBottom: 10, phase: .interacting)
        #expect(!touched.holding)
    }

    @Test("A long response top-pins once, at the moment it outgrows the screen, and never over a reader")
    func longResponseTopPin() {
        let visible: CGFloat = 600
        var handled = false
        var pins = 0
        for height in stride(from: 80.0, through: 1400.0, by: 40.0) {
            if ConversationFollow.shouldPinTop(responseHeight: height, visibleHeight: visible, alreadyHandled: handled, readerScrolling: false) {
                pins += 1; handled = true
                #expect(height > visible && height - 40 <= visible)
            }
        }
        #expect(pins == 1)
        #expect(!ConversationFollow.shouldPinTop(responseHeight: 900, visibleHeight: visible, alreadyHandled: false, readerScrolling: true))
        #expect(ConversationFollow.topAnchor(containerHeight: 800).y == 0.1875)
        #expect(ConversationFollow.topAnchor(containerHeight: 200).y == 0.5)          // never past the middle
    }
}

// MARK: - Nested horizontal scrolling and the reply swipe

@MainActor
@Suite("The reply swipe leaves nested horizontal scrolling alone")
struct NestedGestureTests {
    private func scroller(contentWidth: CGFloat, horizontal: Bool = true) -> (UIView, UIScrollView, UIView) {
        let root = UIView(frame: CGRect(x: 0, y: 0, width: 330, height: 200))
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 20, width: 300, height: 100))
        scroll.contentSize = horizontal ? CGSize(width: contentWidth, height: 100) : CGSize(width: 300, height: 600)
        let inner = UIView(frame: CGRect(x: 0, y: 0, width: contentWidth, height: 100))
        scroll.addSubview(inner)
        root.addSubview(scroll)
        return (root, scroll, inner)
    }

    @Test("A touch in a table or code block that scrolls sideways is refused at the left end, the middle and the right end")
    func boundaries() {
        let (root, scroll, inner) = scroller(contentWidth: 700)
        for x in [0.0, 150.0, 400.0] {                            // 400 = max offset (700 - 300)
            scroll.contentOffset = CGPoint(x: x, y: 0)
            #expect(HorizontalScrollGate.claimsTouch(startingAt: inner, stoppingAt: root), "offset \(x)")
        }
        #expect(HorizontalScrollGate.claimsTouch(startingAt: scroll, stoppingAt: root))
    }

    @Test("A table that fits, a vertical scroller, and plain content do not claim the touch")
    func notClaimed() {
        let (rootA, _, fits) = scroller(contentWidth: 300)
        #expect(!HorizontalScrollGate.claimsTouch(startingAt: fits, stoppingAt: rootA))
        let (rootB, _, tall) = scroller(contentWidth: 300, horizontal: false)
        #expect(!HorizontalScrollGate.claimsTouch(startingAt: tall, stoppingAt: rootB))
        let plain = UIView()
        let rootC = UIView()
        rootC.addSubview(plain)
        #expect(!HorizontalScrollGate.claimsTouch(startingAt: plain, stoppingAt: rootC))
        #expect(!HorizontalScrollGate.claimsTouch(startingAt: nil, stoppingAt: rootC))
    }

    @Test("The search stops at the row itself, so the outer list's own scroll view never counts")
    func stopsAtRoot() {
        let outer = UIScrollView(frame: CGRect(x: 0, y: 0, width: 300, height: 500))
        outer.contentSize = CGSize(width: 900, height: 500)
        let row = UIView()
        let child = UIView()
        outer.addSubview(row)
        row.addSubview(child)
        #expect(!HorizontalScrollGate.claimsTouch(startingAt: child, stoppingAt: row))
    }

    @Test("A disabled scroll view does not claim the touch")
    func disabled() {
        let (root, scroll, inner) = scroller(contentWidth: 700)
        scroll.isScrollEnabled = false
        #expect(!HorizontalScrollGate.claimsTouch(startingAt: inner, stoppingAt: root))
    }

    private struct WideContent: View {
        var body: some View {
            let blocks = MarkdownParser.parse("""
            Some words above.

            | Column one | Column two | Column three | Column four | Column five |
            |---|---|---|---|---|
            | alpha alpha alpha | beta beta beta | gamma gamma gamma | delta delta delta | epsilon epsilon epsilon |

            ```
            \(String(repeating: "let value = compute(); ", count: 20))
            ```
            """)
            MarkdownBlockStack(blocks: blocks, reveal: nil)
                .padding(.horizontal, 16)
        }
    }

    private func scrollViews(in view: UIView) -> [UIScrollView] {
        var found: [UIScrollView] = []
        if let scroll = view as? UIScrollView { found.append(scroll) }
        for sub in view.subviews { found += scrollViews(in: sub) }
        return found
    }

    @Test("In the real row, only code scrolls sideways; normalized tables and paragraphs remain swipeable")
    func realRow() {
        let controller = UIHostingController(rootView: SwipeReplyRow(onReply: {}, onFrame: { _ in }) {
            WideContent().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        })
        controller.safeAreaRegions = []
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 330, height: 900))
        window.rootViewController = controller
        window.isHidden = false
        let container = controller.view!
        container.layoutIfNeeded()
        let gate = ReplyPan.Coordinator()
        defer { window.isHidden = true }

        let scrollers = scrollViews(in: container).filter { HorizontalScrollGate.scrollsSideways($0) }
        #expect(scrollers.count == 1, "found \(scrollers.count) sideways scroll views")
        for scroll in scrollers {
            let frame = scroll.convert(scroll.bounds, to: container)
            let maxX = max(0, scroll.contentSize.width - scroll.bounds.width)
            for x in [0, maxX / 2, maxX] {
                scroll.contentOffset = CGPoint(x: x, y: 0)
                let point = CGPoint(x: frame.midX, y: frame.midY)
                let hit = container.hitTest(point, with: nil)
                #expect(hit != nil)
                #expect(!gate.shouldReceiveTouch(on: hit, in: container), "offset \(x)")
            }
        }
        let paragraph = container.hitTest(CGPoint(x: 40, y: 8), with: nil)
        #expect(paragraph != nil)
        #expect(gate.shouldReceiveTouch(on: paragraph, in: container))
    }
}

// MARK: - Tables and links

@MainActor
@Suite("Tables normalize to vertical records; links read as links")
struct TableAndLinkTests {
    private func table(_ columns: Int, cell: String) -> MarkdownTable {
        let header = (0..<columns).map { "H\($0)" }.joined(separator: " | ")
        let divider = Array(repeating: "---", count: columns).joined(separator: " | ")
        let row = Array(repeating: cell, count: columns).joined(separator: " | ")
        let blocks = MarkdownParser.parse("| \(header) |\n| \(divider) |\n| \(row) |")
        guard case .table(let table) = blocks[0] else { fatalError("no table") }
        return table
    }

    @Test("A small table becomes one labeled vertical record")
    func smallTable() {
        let blocks = MarkdownParser.messageBlocks([.table(table(2, cell: "a"))])
        #expect(MarkdownParser.plainText(of: blocks) == "H0: a\nH1: a")
        let fitted = LayoutHarness.size(of: MarkdownBlockStack(blocks: blocks, reveal: nil), width: 299)
        #expect(fitted.width <= 299)
    }

    @Test("Long cells wrap inside a narrow bubble")
    func columnCap() {
        let blocks = MarkdownParser.messageBlocks([.table(table(2, cell: String(repeating: "word ", count: 80)))])
        for width in [CGFloat(180), CGFloat(240), CGFloat(299)] {
            let measured = LayoutHarness.size(of: MarkdownBlockStack(blocks: blocks, reveal: nil), width: width)
            #expect(measured.width <= width + 0.5)
            #expect(measured.height > 100)
        }
    }

    @Test func normalizedEmptyCellsAndLinks() {
        let raw = MarkdownParser.parse("| First | Second | Third |\n|---|---|---|\n| one | | [three](https://example.com) |")
        let blocks = MarkdownParser.messageBlocks(raw)
        let text = MarkdownParser.plainText(of: blocks)
        #expect(text.contains("First: one\nSecond: —\nThird: three"))
        guard case .some(.paragraph(let inline)) = blocks.first else { Issue.record("Expected record"); return }
        #expect(MarkdownLinks.urls(in: inline.text).contains(URL(string: "https://example.com")!))
        let prefix = MarkdownReveal.prefix(blocks, revealed: 5, total: text.count)
        #expect(MarkdownParser.plainText(of: prefix) == "First")
    }

    @Test("A link keeps its address, is underlined, and carries the external arrow inside the same run")
    func linkRuns() throws {
        let blocks = MarkdownParser.parse("Read [the **docs**](https://example.com/guide) now")
        guard case .paragraph(let inline) = blocks[0] else { Issue.record("paragraph"); return }
        let text = String(inline.text.characters)
        #expect(text == "Read the docs\(MarkdownLinks.arrow) now")
        let url = try #require(URL(string: "https://example.com/guide"))
        #expect(MarkdownLinks.urls(in: inline.text).allSatisfy { $0 == url })
        let linked = inline.text.runs.filter { $0.link != nil }
        #expect(!linked.isEmpty)
        #expect(linked.allSatisfy { $0.underlineStyle == .single })
        #expect(String(linked.map { String(inline.text[$0.range].characters) }.joined()) == "the docs\(MarkdownLinks.arrow)")
        // Words outside the link are not links.
        #expect(inline.text.runs.filter { $0.link == nil }.map { String(inline.text[$0.range].characters) }.joined() == "Read  now")
    }

    @Test("Styling puts the theme's link colour on link runs only, and keeps the address")
    func linkStyling() throws {
        let blocks = MarkdownParser.parse("a [b](https://example.com) c")
        guard case .paragraph(let inline) = blocks[0] else { Issue.record("paragraph"); return }
        let color = MarkdownLinks.color(for: ChatTheme.sky.color)
        let styled = MarkdownLinks.styled(inline.text, color: color)
        for run in styled.runs {
            if run.link != nil {
                #expect(run.foregroundColor == color)
                #expect(run.underlineStyle == .single)
            } else {
                #expect(run.foregroundColor == nil)
            }
        }
        #expect(MarkdownLinks.urls(in: styled) == MarkdownLinks.urls(in: inline.text))
    }

    private func luminance(_ color: UIColor) -> Double {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        func lin(_ c: CGFloat) -> Double { let c = Double(c); return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
    }

    @Test("Link colour reads on the bubble surface, light and dark, for every chat theme")
    func linkContrast() {
        for theme in ChatTheme.allCases {
            let color = UIColor(MarkdownLinks.color(for: theme.color))
            for style in [UIUserInterfaceStyle.light, .dark] {
                let traits = UITraitCollection(userInterfaceStyle: style)
                let fg = luminance(color.resolvedColor(with: traits))
                let bg = luminance(UIColor.secondarySystemBackground.resolvedColor(with: traits))
                let ratio = (max(fg, bg) + 0.05) / (min(fg, bg) + 0.05)
                #expect(ratio >= 4.5, "\(theme) \(style.rawValue): \(ratio)")
            }
        }
    }

    @Test("Half a link streams as its label, never raw syntax")
    func unfinishedLink() {
        #expect(PartialBlockTrimmer.trim("see [docs](https://exa") == "see docs")
        #expect(PartialBlockTrimmer.trim("see [docs](") == "see docs")
        #expect(PartialBlockTrimmer.trim("see [do") == "see do")
        #expect(PartialBlockTrimmer.trim("see ![a pic](https://exa") == "see ")
        #expect(PartialBlockTrimmer.trim("see [docs]") == "see [docs]")                 // ordinary text
        #expect(PartialBlockTrimmer.trim("see [docs](https://example.com)") == "see [docs](https://example.com)")
        #expect(PartialBlockTrimmer.trim("```\nlet a = b[0](x") == "```\nlet a = b[0](x")  // code is code
    }

    @Test("Every prefix of a reply with a link reads cleanly, and the finished text settles into the link")
    func linkSettles() throws {
        let source = "Read [the docs](https://example.com/guide) now"
        for end in 0...source.count {
            let partial = String(source.prefix(end))
            let blocks = MarkdownParser.parse(PartialBlockTrimmer.trim(partial))
            let text = MarkdownParser.plainText(of: blocks)
            #expect(!text.contains("]("), "raw syntax at \(end): \(text)")
            #expect(!text.contains("https"), "address at \(end): \(text)")
            if end < source.count - 4 { #expect(MarkdownLinks.urls(in: AttributedString(text)).isEmpty) }
        }
        let done = MarkdownParser.parse(PartialBlockTrimmer.trim(source))
        guard case .paragraph(let inline) = done[0] else { Issue.record("paragraph"); return }
        #expect(String(inline.text.characters) == "Read the docs\(MarkdownLinks.arrow) now")
        #expect(MarkdownLinks.urls(in: inline.text) == [try #require(URL(string: "https://example.com/guide"))])
        // The characters already revealed keep their place when the link completes.
        let before = MarkdownParser.plainText(of: MarkdownParser.parse(PartialBlockTrimmer.trim("Read [the docs](https://exam")))
        #expect(MarkdownParser.plainText(of: done).hasPrefix(before))
    }

    @Test("A link cut by the reveal front keeps its address on the part that is showing")
    func linkAcrossFront() throws {
        let blocks = MarkdownParser.parse("Read [the docs](https://example.com/guide) now")
        let total = MarkdownParser.plainText(of: blocks).count
        let shown = MarkdownReveal.prefix(blocks, revealed: 11, total: total)             // "Read the d"
        guard case .paragraph(let inline) = shown[0] else { Issue.record("paragraph"); return }
        #expect(String(inline.text.characters) == "Read the do")
        #expect(MarkdownLinks.urls(in: inline.text).count == 1)
        #expect(!String(inline.text.characters).contains(MarkdownLinks.arrow))             // the arrow arrives with the last letter
    }

    @Test("Formatting survives the reveal prefix")
    func formattingSurvives() {
        let blocks = MarkdownParser.parse("Some **bold** and `code` words")
        let total = MarkdownParser.plainText(of: blocks).count
        guard case .paragraph(let all) = MarkdownReveal.prefix(blocks, revealed: total, total: total)[0],
              case .paragraph(let part) = MarkdownReveal.prefix(blocks, revealed: 9, total: total)[0] else { Issue.record("paragraph"); return }
        #expect(part.text.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        #expect(all.text.runs.contains { $0.inlinePresentationIntent?.contains(.code) == true })
    }
}
