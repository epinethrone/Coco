import SwiftUI

/// What the composer becomes while he dictates: the words so far above,
/// and one row of controls under them (discard, time, the live waveform,
/// Stop recording, Send). It grows upward from the bottom edge and the
/// words scroll inside once they pass the cap.
struct RecordingPanel: View {
    let dictation: Dictation
    let text: String
    let onDiscard: () -> Void
    let onStop: () -> Void
    let onSend: () -> Void
    @Environment(\.themeColor) private var themeColor
    @State private var contentHeight: CGFloat = 0
    static let transcriptCap: CGFloat = 150

    var body: some View {
        VStack(spacing: 6) {
            if !text.isEmpty { transcript }
            controls
        }
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                MessageBodyText(text: AttributedString(text), isStreaming: dictation.phase == .recording, haptics: false)
                    .font(.body)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 6).padding(.top, 8)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                Color.clear.frame(height: 1).id("end")
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(max(contentHeight, 24), Self.transcriptCap))
            .onChange(of: text) { _, _ in proxy.scrollTo("end", anchor: .bottom) }
            .animation(.spring(response: 0.3, dampingFraction: 0.9), value: contentHeight)
        }
        .accessibilityLabel("Transcript")
        .accessibilityValue(text)
    }

    private var controls: some View {
        HStack(spacing: 0) {
            Button(action: onDiscard) {
                Image(systemName: "trash").font(.system(size: 17)).foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("Discard recording")
            Group {
                if let started = dictation.startedAt {
                    TimelineView(.periodic(from: started, by: 1)) { context in
                        let seconds = max(0, Int(context.date.timeIntervalSince(started)))
                        Text(String(format: "%d:%02d", seconds / 60, seconds % 60))
                    }
                } else {
                    Text("0:00")
                }
            }
            .font(.system(size: 17, weight: .medium).monospacedDigit())
            .foregroundStyle(.secondary)
            .frame(width: 48, alignment: .leading)
            .accessibilityLabel("Recording time")
            WaveformView(meter: dictation.meter, live: dictation.phase == .recording)
                .frame(height: 32)
                .padding(.trailing, 8)
                .accessibilityHidden(true)
            // Both ends of the row are the same 32 pt circle: a quiet one
            // for Stop, the theme's for Send.
            if dictation.phase == .recording {
                Button(action: onStop) {
                    Circle().fill(Color(.systemGray5)).frame(width: Self.button, height: Self.button)
                        .overlay { RoundedRectangle(cornerRadius: 3).fill(ChatTheme.onColor).frame(width: 12, height: 12) }
                }
                .accessibilityLabel("Stop recording")
            } else {
                ProgressView().frame(width: Self.button, height: Self.button).accessibilityLabel("Finishing transcript")
            }
            Button(action: onSend) {
                Circle().fill(themeColor).frame(width: Self.button, height: Self.button)
                    .overlay { Image(systemName: "arrow.up").font(.system(size: 15, weight: .semibold)).foregroundStyle(ChatTheme.onColor) }
            }
            .padding(.leading, 12)
            .accessibilityLabel("Send")
        }
        .buttonStyle(.plain)
        .padding(.trailing, 4)
    }

    /// Stop and Send share one size, so neither outweighs the other.
    static let button: CGFloat = 32
}

/// Soft capsule bars rolling out from the right: 4 pt wide, 8 pt apart,
/// from a 4 pt dot (silence) up to 20 pt, measured from the reference design's own
/// recording. Bars sit at fixed slots by index; only the scroll between
/// slots is animated.
struct WaveformView: View {
    let meter: WaveformMeter
    let live: Bool
    @State private var scroll = WaveformScroll()
    static let bar: CGFloat = 4, gap: CGFloat = 4, low: CGFloat = 4, high: CGFloat = 20
    static var step: CGFloat { bar + gap }

    struct Bar: Equatable { let x: CGFloat; let height: CGFloat; let opacity: Double }

    /// Where every visible bar goes. `shown` is how many bars have been
    /// brought into view (fractional while scrolling), `levels` are the
    /// last bars with `total` the count of all bars ever added. Pure.
    static func layout(levels: [Float], total: Int, shown: Double, width: CGFloat) -> [Bar] {
        let first = total - levels.count
        let newest = Int(shown.rounded(.down)) - 1
        let frac = CGFloat(shown - shown.rounded(.down))
        guard newest >= first else { return [] }
        var bars: [Bar] = []
        var k = 0
        while true {
            let index = newest - k
            let x = width - bar - (CGFloat(k) + frac) * step
            guard index >= first, x > -bar else { break }
            var level = CGFloat(min(1, max(0, levels[index - first])))
            var opacity = 1.0
            if k == 0 {
                // The newest bar grows out of a dot as it leaves the edge.
                let grow = min(1, frac / 0.6)
                let eased = grow * grow * (3 - 2 * grow)
                level *= eased
                opacity = 0.35 + 0.65 * Double(eased)
            }
            bars.append(Bar(x: x, height: low + level * (high - low), opacity: opacity))
            k += 1
        }
        return bars
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: nil, paused: !live)) { timeline in
            Canvas { context, size in
                let shown = scroll.advance(to: meter.total, now: timeline.date.timeIntervalSinceReferenceDate)
                for bar in Self.layout(levels: meter.levels, total: meter.total, shown: shown, width: size.width) {
                    let rect = CGRect(x: bar.x, y: (size.height - bar.height) / 2, width: Self.bar, height: bar.height)
                    context.fill(Path(roundedRect: rect, cornerRadius: Self.bar / 2),
                                 with: .color(.primary.opacity(bar.opacity * (live ? 1 : 0.5))))
                }
            }
        }
        // The oldest bars leave through a short fade, never a hard cut.
        .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.06)],
                             startPoint: .leading, endPoint: .trailing))
    }
}

/// How far the row has scrolled: one bar per slice of audio, a little
/// behind the newest so the buffers' uneven arrival never shows, and
/// catching up faster when it falls further behind.
final class WaveformScroll {
    private(set) var shown: Double = 0
    private var last: Double?

    func advance(to total: Int, now: Double) -> Double {
        defer { last = now }
        guard let last else { return shown }
        let dt = min(0.1, max(0, now - last))
        let gap = Double(max(0, total - 1)) - shown
        if gap > 0 { shown += min(gap, max(dt / WaveformMeter.slice, gap * dt * 8)) }
        return shown
    }

    func reset() { shown = 0; last = nil }
}
