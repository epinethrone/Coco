import Testing
import SwiftUI
import UIKit
@testable import Hermes

/// Real windows of a known width, shared by every layout suite, so the
/// geometry is always measured the same way.
@MainActor
enum LayoutHarness {
    static func window<V: View>(_ view: V, width: CGFloat) -> (UIWindow, UIHostingController<V>) {
        let controller = UIHostingController(rootView: view)
        controller.safeAreaRegions = []                 // measure the view, not the notch around it
        controller.view.backgroundColor = .clear
        let frame = CGRect(x: 0, y: 0, width: width, height: 900)
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
        } else {
            window = UIWindow(frame: frame)
        }
        window.frame = frame
        window.rootViewController = controller
        window.isHidden = false
        controller.view.frame = frame
        controller.view.layoutIfNeeded()
        return (window, controller)
    }

    /// The size `view` takes when offered `width` and unlimited height.
    static func size<V: View>(of view: V, width: CGFloat) -> CGSize {
        let (window, controller) = self.window(view, width: width)
        defer { window.isHidden = true }
        return controller.sizeThatFits(in: CGSize(width: width, height: 20_000))
    }

    /// The size `view` wants when nothing limits it.
    static func idealSize<V: View>(of view: V) -> CGSize {
        // The hosting controller otherwise stretches a greedy root (a
        // ScrollView or Grid) to the measurement proposal.
        let (window, controller) = self.window(view.fixedSize(horizontal: true, vertical: true), width: 400)
        defer { window.isHidden = true }
        return controller.sizeThatFits(in: CGSize(width: 10_000, height: 20_000))
    }

    /// Lays `content` out in a bubble row `width` points wide and reports
    /// where the bubble ended up (frames in the row's coordinate space).
    final class Sink { var frame: CGRect? }
    static func place(_ content: some View, alignment: HorizontalAlignment = .leading, width: CGFloat = 390) async -> CGRect {
        let sink = Sink()
        let row = BubbleRow(alignment: alignment) {
            content
                .bubblePadding()
                .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named("row")) }) { sink.frame = $0 }
        }
        .coordinateSpace(name: "row")
        .frame(width: width)
        let (window, controller) = self.window(row.frame(maxHeight: .infinity, alignment: .top), width: width)
        for _ in 0..<20 where sink.frame == nil {
            controller.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(25))
        }
        window.isHidden = true
        return sink.frame ?? .zero
    }
}

/// Geometry asserted on views as SwiftUI actually lays them out, in a
/// window of a known width: the bubble layout every message shares, and the
/// real user bubble.
@MainActor
@Suite("Bubble geometry, laid out for real")
struct BubbleGeometryTests {
    private final class Sink { var frames: [String: CGRect] = [:] }

    private func window<V: View>(_ view: V, width: CGFloat) -> (UIWindow, UIHostingController<V>) {
        LayoutHarness.window(view, width: width)
    }

    /// Lays `content` out in a bubble row `width` points wide and reports
    /// where the bubble ended up.
    private func place(_ content: some View, alignment: HorizontalAlignment = .leading, width: CGFloat = 390) async -> CGRect {
        let sink = Sink()
        let row = BubbleRow(alignment: alignment) {
            content
                .bubblePadding()
                .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named("row")) }) { sink.frames["bubble"] = $0 }
        }
        .coordinateSpace(name: "row")
        .frame(width: width)
        let (window, controller) = self.window(row.frame(maxHeight: .infinity, alignment: .top), width: width)
        for _ in 0..<20 where sink.frames["bubble"] == nil {
            controller.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(25))
        }
        window.isHidden = true
        return sink.frames["bubble"] ?? .zero
    }

    @Test("Revealed Markdown stays inside its measured surface and row at wrap boundaries")
    func revealedSurfaceContainment() async {
        let blocks = MarkdownParser.parse("A streamed reply with **bold words** and enough text to wrap across several lines. It must grow with its visible content, not the buffered response.")
        let plain = MarkdownParser.plainText(of: blocks)
        var clock = RevealClock()
        clock.sync(text: plain, now: 10)
        for width in [CGFloat(320), CGFloat(390)] {
            for count in [6, 25, 50, 75, plain.count] {
                let shown = MarkdownReveal.prefix(blocks, revealed: count, total: plain.count)
                let sink = Sink()
                let row = BubbleRow {
                    AssistantBubbleSurface {
                        MarkdownBlockStack(blocks: shown, reveal: RevealContext(clock: clock, now: 11))
                            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named("streamRow")) }) { sink.frames["body"] = $0 }
                    }
                    .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named("streamRow")) }) { sink.frames["bubble"] = $0 }
                }
                .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named("streamRow")) }) { sink.frames["row"] = $0 }
                .coordinateSpace(name: "streamRow")
                .frame(width: width)
                let (window, controller) = LayoutHarness.window(row.frame(maxHeight: .infinity, alignment: .top), width: width)
                for _ in 0..<20 where sink.frames.count < 3 {
                    controller.view.layoutIfNeeded()
                    try? await Task.sleep(for: .milliseconds(25))
                }
                window.isHidden = true
                guard let body = sink.frames["body"], let bubble = sink.frames["bubble"], let row = sink.frames["row"] else {
                    Issue.record("Missing layout geometry at prefix \(count)"); continue
                }
                #expect(body.minX >= bubble.minX + BubbleMetrics.horizontalPadding - 1)
                #expect(body.maxX <= bubble.maxX - BubbleMetrics.horizontalPadding + 1)
                #expect(body.minY >= bubble.minY + BubbleMetrics.verticalPadding - 1)
                #expect(body.maxY <= bubble.maxY - BubbleMetrics.verticalPadding + 1)
                #expect(bubble.maxY <= row.maxY + 1)
                #expect(bubble.width <= BubbleMetrics.width(in: width) + 1)
            }
        }
    }

    private let sentence = String(repeating: "A reply long enough to wrap across several lines. ", count: 12)

    /// A wrapped bubble is as wide as its widest line, which is a little
    /// under what the row allows when the next word did not fit.
    private func nearlyFull(_ width: CGFloat, of allowed: CGFloat) -> Bool {
        width <= allowed && width > allowed - 40
    }

    @Test("A long reply fills 85% of the row, flush with the leading edge")
    func longReply() async {
        let frame = await place(Text(sentence))
        #expect(nearlyFull(frame.width, of: BubbleMetrics.width(in: 390)), "\(frame.width)")
        #expect(frame.minX == 0)
    }

    @Test("His long message fills 85% of the row, flush with the trailing edge")
    func longMessage() async {
        let frame = await place(Text(sentence), alignment: .trailing)
        #expect(nearlyFull(frame.width, of: BubbleMetrics.width(in: 390)), "\(frame.width)")
        #expect(abs(frame.maxX - 390) < 0.5)
    }

    @Test("A short message hugs its words, down to the smallest bubble")
    func shortMessage() async {
        let frame = await place(Text("Hi"))
        #expect(frame.width == BubbleMetrics.minWidth)
        #expect(frame.height >= BubbleMetrics.minHeight)
        #expect(frame.height < BubbleMetrics.minHeight + 8)      // one line, not a tall box
    }

    @Test("A message of a few words is narrower than the row and wider than the minimum")
    func fewWords() async {
        let frame = await place(Text("Can you check my calendar for Friday?"))
        #expect(frame.width > BubbleMetrics.minWidth)
        #expect(frame.width < BubbleMetrics.width(in: 390))
    }

    @Test("On a wide window a bubble stops at 540 points")
    func wide() async {
        let frame = await place(Text(sentence), width: 1000)
        #expect(nearlyFull(frame.width, of: 540), "\(frame.width)")
    }

    @Test("The real user bubble is the same height with or without blank lines around its words")
    func userBubble() {
        func height(_ text: String) -> CGFloat {
            let (window, controller) = self.window(UserBubble(text: text, scope: .local, attachments: []).environment(\.themeColor, ChatTheme.sand.color), width: 390)
            defer { window.isHidden = true }
            return controller.sizeThatFits(in: CGSize(width: 390, height: 2000)).height
        }
        let plain = height("Hi")
        #expect(plain >= BubbleMetrics.minHeight)
        #expect(plain < BubbleMetrics.minHeight + 8)
        #expect(height("\n\nHi\n\n") == plain)
        #expect(height("Hi \n ") == plain)
    }
}


@MainActor
@Suite("Typing dot motion")
struct TypingDotsMotionTests {
    @Test("The three dots reach the same six-point apex in order without dimming")
    func staggeredHop() {
        for index in 0..<3 {
            let peak = 0.21 + Double(index) * 0.14
            let sample = TypingDotsMotion.sample(elapsed: peak, index: index)
            #expect(abs(sample.y + 6) < 0.001)
            #expect(sample.opacity == 1)
            #expect(TypingDotsMotion.sample(elapsed: Double(index) * 0.14, index: index).y == 0)
        }
    }

    @Test("After landing the dots dim in order without moving or resizing the row")
    func stationaryDimWave() {
        for index in 0..<3 {
            let peak = 0.93 + Double(index) * 0.14
            let sample = TypingDotsMotion.sample(elapsed: peak, index: index)
            #expect(sample.y == 0)
            #expect(abs(sample.opacity - 0.30) < 0.001)
        }
        for tick in 0...164 {
            for index in 0..<3 {
                let sample = TypingDotsMotion.sample(elapsed: Double(tick) / 100, index: index)
                #expect(sample.y >= -6 && sample.y <= 0)
                #expect(sample.opacity >= 0.299 && sample.opacity <= 1)
                if sample.y < 0 { #expect(sample.opacity == 1) }
            }
        }
    }

    @Test("Loop is continuous and motion can be suspended")
    func repeatAndPause() {
        for index in 0..<3 {
            for tick in 0...164 {
                let time = Double(tick) / 100
                let a = TypingDotsMotion.sample(elapsed: time, index: index)
                let b = TypingDotsMotion.sample(elapsed: time + TypingDotsMotion.period, index: index)
                #expect(abs(a.y - b.y) < 0.001)
                #expect(abs(a.opacity - b.opacity) < 0.001)
                let paused = TypingDotsMotion.sample(elapsed: time, index: index, stationary: true)
                #expect(paused.y == 0 && paused.opacity == 1)
            }
        }
    }
}
