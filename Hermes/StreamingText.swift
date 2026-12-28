import SwiftUI

/// When each character of a streaming reply began to appear. New words
/// are stamped as the text grows, a few milliseconds apart, and each one
/// fades in over 300 ms; text that is already there is never touched, and
/// a long text that arrives all at once (a reload) does not animate.
/// Pure and value-typed so the timing can be tested without a view.
struct RevealClock: Equatable {
    static let fade: Double = 0.3
    /// One word at a time, left to right: the gap between one word's start
    /// and the next. Chunks queue behind the frontier; spacing collapses
    /// as needed so the queued start times do not exceed maxLag.
    static let longestStagger: Double = 0.018
    static let maxLag: Double = 0.9
    static let initialWordLimit = 30

    private(set) var starts: [Double] = []
    private(set) var settledAt: Double = 0
    /// When the last queued word starts: the single advancing front.
    private(set) var frontier: Double = 0
    private var started = false
    private var previousText = ""

    var count: Int { starts.count }

    func isSettled(at now: Double) -> Bool { now >= settledAt }

    /// Opacity of the character at `index`.
    func alpha(at index: Int, now: Double) -> Double {
        guard !starts.isEmpty else { return 1 }
        let start = starts[min(max(index, 0), starts.count - 1)]
        return min(1, max(0, (now - start) / Self.fade))
    }

    /// How many characters have begun to appear by `now`: the reveal
    /// front as a count, which is what the layout follows. Starts never
    /// decrease along the text, so this is a binary search.
    func revealedCount(at now: Double) -> Int {
        var low = 0, high = starts.count
        while low < high {
            let mid = (low + high) / 2
            if starts[mid] <= now { low = mid + 1 } else { high = mid }
        }
        return low
    }

    mutating func sync(text: String, now: Double) {
        guard !started || text != previousText else { return }
        let chars = Array(text)
        if !started {
            started = true
            if text.split(whereSeparator: \.isWhitespace).count > Self.initialWordLimit {
                starts = Array(repeating: -1000, count: chars.count)
                previousText = text
                return
            }
        }
        // Markdown may revise a suffix without changing the character count.
        // Reuse only the common prefix, including Unicode graphemes.
        let common = zip(previousText, chars).prefix(while: { $0.0 == $0.1 }).count
        previousText = text
        if common < starts.count {
            starts.removeLast(starts.count - common)
            frontier = starts.last ?? 0
            settledAt = starts.isEmpty ? 0 : frontier + Self.fade
        }
        guard chars.count > starts.count else { return }

        let from = starts.count
        var words = 0
        var inWord = from > 0 && !chars[from - 1].isWhitespace
        for c in chars[from...] {
            if c.isWhitespace { inWord = false } else if !inWord { inWord = true; words += 1 }
        }
        // New words queue behind the front, so no two words ever begin
        // out of reading order, and a burst plays out as a sweep.
        let lag = max(0, frontier - now)
        // Compresses the stagger over the unsettled and incoming
        // words using a 300ms target. Preserve our stricter hard backlog
        // bound, even if a large host burst needs sub-millisecond spacing.
        let firstUnsettled = revealedCount(at: now - Self.fade)
        var unsettledWords = 0
        var lastStamp: Double? = nil
        for stamp in starts[firstUnsettled...] where stamp != lastStamp {
            unsettledWords += 1
            lastStamp = stamp
        }
        let target = max(0.001, Self.fade / Double(max(1, unsettledWords + words)))
        let step = min(Self.longestStagger, target, max(0, (Self.maxLag - lag) / Double(max(words, 1))))
        var queued = 0
        var continuing = from > 0 && !chars[from - 1].isWhitespace
        var currentStart = from > 0 ? starts[from - 1] : now
        for i in from..<chars.count {
            let c = chars[i]
            if c.isWhitespace {
                continuing = false
                starts.append(currentStart)
            } else {
                if !continuing {
                    currentStart = (frontier > now || queued > 0) ? frontier + step : now
                    frontier = currentStart
                    queued += 1
                    continuing = true
                }
                starts.append(currentStart)
            }
        }
        settledAt = max(settledAt, frontier + Self.fade)
    }

    /// How many words began between the two moments (what a haptic tick
    /// should follow: the front moving, never a view being redrawn).
    func wordStarts(after: Double, upTo now: Double) -> Int {
        var count = 0
        // Find the first new character, rather than scanning the entire
        // settled reply on every display frame.
        let first = revealedCount(at: after)
        let end = revealedCount(at: now)
        guard first < end else { return 0 }
        var previous = -Double.infinity
        for t in starts[first..<end] where t != previous {
            previous = t
            if t > after && t <= now { count += 1 }
        }
        return count
    }
}

/// Assign fade timing to source-text ranges, not glyph ordinals. Ligatures,
/// combining characters, right-to-left shaping and omitted newline glyphs
/// must not shift the clock for every later word. The Text renderer reads
/// the source attribute on each laid-out run (Apple's TextAttribute API).
struct RevealStamp: TextAttribute {
    let start: Double
}

struct RevealTextRange: Equatable {
    let length: Int
    let start: Double? // nil means fully opaque
}

extension RevealClock {
    func textRanges(base: Int, count: Int, now: Double) -> [RevealTextRange] {
        guard count > 0 else { return [] }
        let end = base + count
        let settled = min(end, revealedCount(at: now - Self.fade))
        var cursor = base
        var ranges: [RevealTextRange] = []
        if settled > cursor {
            ranges.append(.init(length: settled - cursor, start: nil))
            cursor = settled
        }
        while cursor < end {
            guard starts.indices.contains(cursor) else {
                ranges.append(.init(length: end - cursor, start: nil)); break
            }
            let start = starts[cursor]
            let next = min(end, revealedCount(at: start))
            // Every timestamp occupies a contiguous range in source order.
            let length = max(1, next - cursor)
            ranges.append(.init(length: length, start: start))
            cursor += length
        }
        return ranges
    }
}

struct WordFadeRenderer: TextRenderer {
    let now: Double

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        for line in layout {
            for run in line {
                guard let stamp = run[RevealStamp.self] else { context.draw(run); continue }
                var copy = context
                copy.opacity *= min(1, max(0, (now - stamp.start) / RevealClock.fade))
                copy.draw(run)
            }
        }
    }
}

/// One native Text layout. Only the unsettled tail has custom attributes;
/// the settled prefix stays a single styled range. No glyph-index guessing,
/// independent line overlays or hidden full-size text reserve bubble space.
struct RevealedInlineText: View {
    let text: AttributedString
    let clock: RevealClock
    let now: Double
    var base = 0

    var body: some View {
        let ranges = clock.textRanges(base: base, count: text.characters.count, now: now)
        // Concatenation here joins user-provided attributed ranges, not
        // localizable sentences. The original styles and links are retained.
        let rendered = ranges.reduce(into: (text: Text(""), cursor: text.startIndex)) { result, range in
            let end = text.index(result.cursor, offsetByCharacters: range.length)
            let piece = Text(AttributedString(text[result.cursor..<end]))
            let styled = range.start.map { piece.customAttribute(RevealStamp(start: $0)) } ?? piece
            result.text = Text("\(result.text)\(styled)")
            result.cursor = end
        }.text
        rendered.textRenderer(WordFadeRenderer(now: now))
    }
}

/// When a haptic tick is due: the front has moved, and not within the
/// last `interval`. Pure, so it is tested without a device.
struct RevealHaptics {
    static let interval: Double = 0.1
    private(set) var last = -Double.infinity

    mutating func tick(words: Int, now: Double, enabled: Bool) -> Bool {
        guard enabled, words > 0, now - last >= Self.interval else { return false }
        last = now
        return true
    }
}

struct RevealFrame: Equatable {
    let now: Double
    let count: Int
    let settled: Bool
}

@MainActor
final class RevealBox {
    var clock = RevealClock()
    var haptics = RevealHaptics()
    let generator = UIImpactFeedbackGenerator(style: .soft)
    private var previousFrame: RevealFrame?

    func sample(_ text: String, at now: Double) -> RevealFrame {
        clock.sync(text: text, now: now)
        return RevealFrame(now: now, count: clock.revealedCount(at: now), settled: clock.isSettled(at: now))
    }

    func resetFeedback() { previousFrame = nil }

    func feedback(for frame: RevealFrame, enabled: Bool) {
        defer { previousFrame = frame }
        guard enabled, let previousFrame, frame.now >= previousFrame.now,
              frame.now - previousFrame.now < 0.25, frame.count > previousFrame.count else { return }
        let words = clock.wordStarts(after: previousFrame.now, upTo: frame.now)
        if haptics.tick(words: words, now: frame.now, enabled: true) {
            generator.impactOccurred(intensity: 0.45)
        }
    }
}

/// The same frame controls prefix/layout, opacity, feedback and the switch
/// to settled content. No independent haptic timer or delayed state reset.
struct RevealFrameDriver: ViewModifier {
    let box: RevealBox
    let frame: RevealFrame
    let isStreaming: Bool
    let haptics: Bool
    @Binding var fading: Bool
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .onChange(of: frame, initial: true) { _, sample in
                box.feedback(for: sample, enabled: haptics && scenePhase == .active)
                if !isStreaming && sample.settled { fading = false }
            }
            .onChange(of: scenePhase) { _, _ in box.resetFeedback() }
    }
}

struct RevealDriver: ViewModifier {
    let box: RevealBox
    let isStreaming: Bool
    @Binding var fading: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .onAppear {
                fading = isStreaming && !reduceMotion
                box.resetFeedback()
                if fading { box.generator.prepare() }
            }
            .onChange(of: isStreaming) { _, streaming in
                if streaming && !reduceMotion { fading = true; box.generator.prepare() }
            }
            .onChange(of: reduceMotion) { _, reduced in
                if reduced { fading = false; box.resetFeedback() }
                else if isStreaming { fading = true }
            }
            .onDisappear { box.resetFeedback() }
    }
}

/// One text, revealed word by word while it streams. Used where the text
/// is a single run (the dictation transcript); replies use `MessageBody`.
struct MessageBodyText: View {
    let text: AttributedString
    let isStreaming: Bool
    /// Ticks belong to the assistant's reply, not to his own dictation.
    var haptics = true
    @State private var box = RevealBox()
    @State private var fading = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if (fading || isStreaming) && !reduceMotion {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { _ in
                    let frame = box.sample(String(text.characters), at: ProcessInfo.processInfo.systemUptime)
                    let end = text.index(text.startIndex, offsetByCharacters: min(frame.count, text.characters.count))
                    RevealedInlineText(text: AttributedString(text[..<end]), clock: box.clock, now: frame.now)
                        .lineSpacing(4)
                        .modifier(RevealFrameDriver(box: box, frame: frame, isStreaming: isStreaming,
                                                   haptics: haptics, fading: $fading))
                }
            } else {
                Text(text).lineSpacing(4)
            }
        }
        .modifier(RevealDriver(box: box, isStreaming: isStreaming, fading: $fading))
    }
}
