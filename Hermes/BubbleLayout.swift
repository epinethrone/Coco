import SwiftUI

/// The geometry every message bubble shares, whoever wrote it and whether
/// it is still streaming, finished, or restored from the host: the reference design's
/// bubble style. An
/// assistant reply and his own message used to be laid out separately, with
/// different padding and different side margins, which is why rows did not
/// line up.
enum BubbleMetrics {
    static let horizontalPadding: CGFloat = 16
    static let verticalPadding: CGFloat = 12
    static let minHeight: CGFloat = 44
    static let minWidth: CGFloat = 68
    /// A bubble takes at most this share of the row...
    static let widthRatio: CGFloat = 0.85
    /// ...and never more than this, on a wide window.
    static let maxWidth: CGFloat = 540
    static let cornerRadius: CGFloat = 24

    /// The widest a bubble may be in a row `available` points wide.
    static func width(in available: CGFloat) -> CGFloat {
        min((available * widthRatio).rounded(.down), maxWidth)
    }
}

/// Holds one bubble in its row: the bubble is offered at most
/// `BubbleMetrics.width(in:)`, takes only what its content needs below
/// that, and sits against the leading edge (Hermes) or the trailing edge
/// (him). The row itself always spans the full width, so what the bubble
/// does inside it never moves the row.
struct BubbleRow: Layout {
    var alignment: HorizontalAlignment = .leading

    /// The bubble's size in a row `available` points wide. 85% and 540 are
    /// ceilings, not widths: the bubble is first asked how wide it would
    /// like to be (`ideal`), and is offered that, or the ceiling when it
    /// wants more. A greedy child (a card that fills what it is given, a
    /// block stack that stretches) therefore still hugs its content, the
    /// way a short message does.
    private func fit(_ bubble: LayoutSubview, available: CGFloat?) -> (size: CGSize, proposal: ProposedViewSize) {
        guard let available, available.isFinite else { return (bubble.sizeThatFits(.unspecified), .unspecified) }
        let ceiling = BubbleMetrics.width(in: available)
        let ideal = bubble.sizeThatFits(.unspecified).width
        let width = ideal.isFinite ? min(ceiling, ideal.rounded(.up)) : ceiling
        let proposal = ProposedViewSize(width: width, height: nil)
        return (bubble.sizeThatFits(proposal), proposal)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let bubble = subviews.first else { return .zero }
        let size = fit(bubble, available: proposal.width).size
        if let width = proposal.width, width.isFinite { return CGSize(width: width, height: size.height) }
        return size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let bubble = subviews.first else { return }
        // Repeat the same proposal used for measurement; the returned size
        // is not a new constraint. Feeding the measured width/height back
        // into Text can rewrap it at a line boundary and change its height.
        let fitted = fit(bubble, available: proposal.width)
        let x = alignment == .trailing ? bounds.maxX - fitted.size.width : bounds.minX
        bubble.place(at: CGPoint(x: x, y: bounds.minY), anchor: .topLeading,
                     proposal: fitted.proposal)
    }
}

extension View {
    /// The bubble's inner padding and smallest size.
    func bubblePadding() -> some View {
        padding(.horizontal, BubbleMetrics.horizontalPadding)
            .padding(.vertical, BubbleMetrics.verticalPadding)
            .frame(minWidth: BubbleMetrics.minWidth, minHeight: BubbleMetrics.minHeight, alignment: .center)
    }
}

/// A content-sized surface shared by typing, streaming and settled replies.
/// The mask is only a final containment guard; size comes from the actual
/// laid-out content, never a fixed or animated rectangle. Reactions stay outside.
struct AssistantBubbleSurface<Content: View>: View {
    let expands: Bool
    let content: Content

    init(expands: Bool = false, @ViewBuilder content: () -> Content) {
        self.expands = expands
        self.content = content()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: BubbleMetrics.cornerRadius)
        VStack(alignment: .leading, spacing: 14) { content }
            .bubblePadding()
            .frame(maxWidth: expands ? .infinity : nil, alignment: .leading)
            .background(Color.surface, in: shape)
            .clipShape(shape)
    }
}

// MARK: - Quiet lines

/// A line the host wrote about the conversation, not something anyone said:
/// a turn that did not finish, a message it would not process. One step
/// quieter than a bubble (small, secondary, no fill), in the same margin
/// the bubbles use, with Retry beside it where sending the prompt again
/// is possible.
struct NoticeRow: View {
    let text: String
    let kind: ChatNotice.Kind
    var detail: String? = nil
    var offersRetry = false
    var onRetry: () -> Void = {}

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.circle")
                .font(.system(size: 13, weight: .regular))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(ChatNotice.headline(text, offeringRetry: offersRetry))
                        .font(.footnote)
                        .fixedSize(horizontal: false, vertical: true)
                    if offersRetry {
                        Button(action: onRetry) {
                            Text("Retry")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 4)
                                .frame(minHeight: 36)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Sends your message again")
                        .accessibilityIdentifier("conversation.notice.retry")
                    }
                }
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .opacity(0.85)
                        .accessibilityIdentifier("conversation.notice.detail")
                }
            }
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("conversation.notice")
    }
}
