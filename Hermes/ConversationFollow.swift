import SwiftUI

/// The rules that decide when the conversation moves by itself. Pure,
/// so the cases that matter (a reader who scrolled away, a reply taller
/// than the screen, the reader's own finger) can be tested without a
/// scroll view. The view applies them; nothing here scrolls.
enum ConversationFollow {
    enum Arrival: Equatable { case toBottom, stay }

    /// What a newly appended message does. His own message always takes
    /// him to the bottom and resumes following; anything else moves the
    /// thread only for a reader who is already following.
    static func arrival(isUser: Bool, following: Bool) -> Arrival {
        isUser || following ? .toBottom : .stay
    }

    /// The streaming reply is taller than the space the reader can see:
    /// show its beginning once, then leave the reader in charge.
    /// A response is pinned at most once, and never while a finger is
    /// on the thread or it is still coasting.
    static func shouldPinTop(responseHeight: CGFloat, visibleHeight: CGFloat,
                             alreadyHandled: Bool, readerScrolling: Bool) -> Bool {
        guard !alreadyHandled, !readerScrolling, visibleHeight > 0 else { return false }
        return responseHeight > visibleHeight
    }

    /// Where the pinned response's first line should sit: just under the
    /// floating header, as a fraction of the scroll view's height.
    static func topAnchor(containerHeight: CGFloat, headerClearance: CGFloat = 150) -> UnitPoint {
        guard containerHeight > 0 else { return .top }
        return UnitPoint(x: 0.5, y: min(0.5, headerClearance / containerHeight))
    }

    /// After a top pin the thread rests above the bottom on purpose. The
    /// "back at the bottom" test must not undo the pin while the scroll
    /// is still travelling, so it waits until the reader has really left
    /// the bottom (or touched the thread) before it can resume following.
    static func holdReleased(distanceFromBottom: CGFloat, readerScrolling: Bool) -> Bool {
        readerScrolling || distanceFromBottom > 40
    }
}

/// Who owns the scroll position: the live edge or the reader. One pure
/// decision, fed the same snapshot every time, so the latch can never
/// disagree with itself. The rules:
///  - a finger dragging the thread, or the thread coasting from a fling,
///    takes the position at once: following ends the moment the reader
///    is above the bottom, whatever the content is doing;
///  - content growing (a reply streaming in) never turns following back
///    on, only the reader arriving at the bottom does, within 1 pt;
///  - after the long-response top pin the thread rests above the bottom
///    on purpose and following stays off until the reader leaves it.
enum ScrollOwnership {
    enum Phase: Equatable { case idle, tracking, interacting, decelerating, animating }

    struct State: Equatable {
        var following = true
        /// A top pin is settling; the bottom test must not undo it.
        var holding = false
    }

    /// Within this many points of the bottom counts as being at it
    /// (Android's reference: last index plus a pixel overflow of at most 1).
    static let rejoinDistance: CGFloat = 1

    static func userIsScrolling(_ phase: Phase) -> Bool {
        phase == .interacting || phase == .decelerating
    }

    static func resolve(_ state: State, distanceFromBottom: CGFloat, phase: Phase) -> State {
        var next = state
        let reading = userIsScrolling(phase)
        if next.holding, ConversationFollow.holdReleased(distanceFromBottom: distanceFromBottom, readerScrolling: reading) {
            next.holding = false
        }
        if distanceFromBottom <= rejoinDistance {
            if !next.holding { next.following = true }
        } else if reading {
            next.following = false
        }
        return next
    }

    /// Whether the app may move the thread to the live edge right now:
    /// only for a reader who is following and has not a finger on it.
    static func mayPinToBottom(following: Bool, phase: Phase) -> Bool {
        following && !userIsScrolling(phase)
    }
}

/// How the thread is laid out: which messages belong to one run from the
/// same sender, where a timestamp marker goes, and the gap above each row.
/// From spec 60 section 6: a marker precedes a message when it is the
/// first one with a time, or when its time is at least four hours after
/// the previous marker; a marker ends the run; a message that continues
/// a run sits 4 pt below the one before, everything else 16 pt.
enum ConversationLayout {
    static let markerInterval: TimeInterval = 4 * 60 * 60
    static let groupedGap: CGFloat = 4
    static let separateGap: CGFloat = 16

    enum Position: Equatable { case solo, first, middle, last }

    struct Item: Identifiable, Equatable {
        let message: ChatMessage
        var id: UUID { message.id }
        var marker: Date?
        var position: Position
        var sharesFileColumn = false
        var topSpacing: CGFloat { position == .middle || position == .last ? ConversationLayout.groupedGap : ConversationLayout.separateGap }
        static func == (a: Item, b: Item) -> Bool {
            a.id == b.id && a.marker == b.marker && a.position == b.position && a.sharesFileColumn == b.sharesFileColumn
        }
    }

    /// Whether a message with this time takes a marker, given the last one.
    static func needsMarker(at time: Date, after previous: Date?) -> Bool {
        guard let previous else { return true }
        return time.timeIntervalSince(previous) >= markerInterval
    }

    /// Notices, requests and anything that is not an ordinary message
    /// neither join a run nor let one continue past them.
    private static func joins(_ m: ChatMessage) -> Bool { m.completion == nil }

    static func items(for messages: [ChatMessage]) -> [Item] {
        var items: [Item] = []
        var lastMarker: Date?
        var runStart = 0           // index in `items` where the current run began
        var runSender: Bool?
        for message in messages {
            var marker: Date?
            if let time = message.sentAt, needsMarker(at: time, after: lastMarker) {
                marker = time; lastMarker = time; runSender = nil
            }
            if !joins(message) { runSender = nil }
            let continues = joins(message) && runSender == message.isUser && !items.isEmpty
            if !continues { runStart = items.count }
            runSender = joins(message) ? message.isUser : nil
            items.append(Item(message: message, marker: marker, position: .solo))
        }
        // Positions from the runs.
        var i = 0
        while i < items.count {
            var j = i
            while j + 1 < items.count, isRun(items, j, j + 1) { j += 1 }
            if i == j { items[i].position = .solo }
            else {
                items[i].position = .first
                for k in (i + 1)..<j { items[k].position = .middle }
                items[j].position = .last
            }
            // The host can store a paste and the next file in separate
            // messages. Share one column within their run, never across it.
            if items[i].message.isUser {
                var files = 0
                for k in i...j {
                    for attachment in items[k].message.attachments where attachment.kind != .image { files += 1 }
                    if files > 1 { break }
                }
                if files > 1 {
                    for k in i...j { items[k].sharesFileColumn = true }
                }
            }
            i = j + 1
        }
        _ = runStart
        return items
    }

    private static func isRun(_ items: [Item], _ a: Int, _ b: Int) -> Bool {
        items[b].marker == nil && joins(items[a].message) && joins(items[b].message)
            && items[a].message.isUser == items[b].message.isUser
    }
}

/// How much of the conversation the screen holds at once. The host sends
/// the whole transcript and has no paging, so this is a window the phone
/// keeps over the full history it already has: the latest rows first, and
/// older ones revealed as the reader nears the top. Nothing is dropped.
enum HistoryWindow {
    static let initial = 60
    static let step = 40
    /// How many rows from the top a row must be to start revealing more.
    static let lead = 6

    static func visible<T>(_ items: [T], limit: Int) -> ArraySlice<T> { items.suffix(max(limit, 0)) }

    static func hidden(total: Int, limit: Int) -> Int { max(total - limit, 0) }

    /// The window after a reveal, never past what exists.
    static func grown(limit: Int, total: Int) -> Int { min(limit + step, max(total, limit)) }

    /// A message that must stay on screen (a search hit, a quoted original,
    /// a new arrival) widens the window to include itself.
    static func limit(covering index: Int, total: Int, current: Int) -> Int {
        max(current, total - index)
    }

    /// The scroll anchor that keeps a row exactly where it was.
    /// `scrollTo(id, anchor:)` lines up the same fractional point of the
    /// row and of the viewport, so for a row of height `h` that sat with
    /// its top `y` points below the viewport top, in a viewport of `H`,
    /// the fraction is y / (H - h). Nil when no such fraction exists
    /// (a row taller than the viewport, or one partly out of view).
    static func anchor(rowTop y: CGFloat, rowHeight h: CGFloat, viewport H: CGFloat) -> CGFloat? {
        guard H - h > 1, y >= 0, y + h <= H else { return nil }
        return y / (H - h)
    }
}
