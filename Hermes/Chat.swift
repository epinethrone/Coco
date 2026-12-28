import SwiftUI
import UIKit

// MARK: - Model

/// A page the agent read while composing a message.
struct Source: Identifiable {
    let id = UUID()
    let site: String
    let title: String
    let url: String
    var host: String { URL(string: url)?.host ?? site.lowercased() }
}

extension Source: Codable {
    private enum CodingKeys: String, CodingKey { case site, title, url }

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        site = try box.decode(String.self, forKey: .site)
        title = try box.decode(String.self, forKey: .title)
        url = try box.decode(String.self, forKey: .url)
    }

    func encode(to encoder: Encoder) throws {
        var box = encoder.container(keyedBy: CodingKeys.self)
        try box.encode(site, forKey: .site)
        try box.encode(title, forKey: .title)
        try box.encode(url, forKey: .url)
    }
}

/// The idea context carried by a "Let's do it" message.
struct IdeaQuote: Codable {
    let emoji: String
    let title: String
    let excerpt: String
}


extension ChatMessage: Codable {
    private enum CodingKeys: String, CodingKey {
        case id, isUser, text, showExtras, quoted, idea, userReaction, sources, serverID, request, completion, sentAt, attachments, notice, delivery
    }

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        id = try box.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        isUser = try box.decode(Bool.self, forKey: .isUser)
        text = try box.decode(String.self, forKey: .text)
        showExtras = try box.decodeIfPresent(Bool.self, forKey: .showExtras) ?? false
        quoted = try box.decodeIfPresent(String.self, forKey: .quoted)
        idea = try box.decodeIfPresent(IdeaQuote.self, forKey: .idea)
        userReaction = try box.decodeIfPresent(String.self, forKey: .userReaction)
        sources = try box.decodeIfPresent([Source].self, forKey: .sources) ?? []
        serverID = try box.decodeIfPresent(String.self, forKey: .serverID)
        request = try box.decodeIfPresent(PendingRequest.self, forKey: .request)
        completion = try box.decodeIfPresent(DelegationCompletion.self, forKey: .completion)
        notice = try box.decodeIfPresent(ChatNotice.self, forKey: .notice)
        sentAt = try box.decodeIfPresent(Date.self, forKey: .sentAt)
        attachments = try box.decodeIfPresent([MessageAttachment].self, forKey: .attachments) ?? []
        delivery = try box.decodeIfPresent(OutgoingDelivery.self, forKey: .delivery)
    }

    func encode(to encoder: Encoder) throws {
        var box = encoder.container(keyedBy: CodingKeys.self)
        try box.encode(id, forKey: .id)
        try box.encode(isUser, forKey: .isUser)
        try box.encode(text, forKey: .text)
        try box.encode(showExtras, forKey: .showExtras)
        try box.encodeIfPresent(quoted, forKey: .quoted)
        try box.encodeIfPresent(idea, forKey: .idea)
        try box.encodeIfPresent(userReaction, forKey: .userReaction)
        try box.encode(sources, forKey: .sources)
        try box.encodeIfPresent(serverID, forKey: .serverID)
        try box.encodeIfPresent(request, forKey: .request)
        try box.encodeIfPresent(completion, forKey: .completion)
        try box.encodeIfPresent(notice, forKey: .notice)
        try box.encodeIfPresent(sentAt, forKey: .sentAt)
        if !attachments.isEmpty { try box.encode(attachments, forKey: .attachments) }
        try box.encodeIfPresent(delivery, forKey: .delivery)
    }
}

struct ChatMessage: Identifiable {
    /// Saved with the row, so a conversation restored from the phone's copy
    /// keeps the identities the screen, replies and delegation cards point at.
    var id = UUID()
    let isUser: Bool
    var text: String
    var showExtras = false
    /// The message this one answers, shown as a quote above the bubble.
    var quoted: String?
    /// An idea this message runs: the full context travels with
    /// the message and renders as its card above the bubble.
    var idea: IdeaQuote? = nil
    /// The user's reaction: context for the model, never a script.
    var userReaction: String?
    var sources: [Source] = []
    /// The host's own id for this message, when it came from
    /// the real Hermes; local messages leave it nil.
    var serverID: String? = nil
    /// A question the host is asking inside this message —
    /// an approval, a clarification, a credential — answered
    /// from the card under the text.
    var request: PendingRequest? = nil
    /// Set when the host's structured kind says this row is its
    /// background-delegation notice rather than anything said in the
    /// conversation.
    var completion: DelegationCompletion? = nil
    /// Set when this row is the host's own line about the conversation (a turn
    /// that did not finish, a message it would not process) and not something
    /// anyone said: drawn as a quiet line, never as a bubble.
    var notice: ChatNotice? = nil
    /// When it was said. A message made here is stamped now; one loaded
    /// from the host carries the host's own time, or none, and a message
    /// with no time never gets a timestamp marker.
    var sentAt: Date? = Date()
    /// Files, pastes and images that travelled with this message.
    var attachments: [MessageAttachment] = []
    /// Only tracked local sends carry delivery evidence.
    var delivery: OutgoingDelivery? = nil
    /// Design-sample rows. They are never saved and never mixed into a
    /// real conversation (not in CodingKeys on purpose).
    var isSample = false

    static let mock: [ChatMessage] = sampleConversation.map { var m = $0; m.isSample = true; return m }

    /// Invented for the first launch. Never paste a real conversation here:
    /// changing the names does not make its facts anonymous.
    private static let sampleConversation: [ChatMessage] = [
        ChatMessage(isUser: true, text: "I want an e-bike for my commute. 24 km a day, a few hills. How much battery do I need?"),
        ChatMessage(isUser: false,
                    text: "Plan on about **300 Wh** a day with the hills, so a **500 Wh** battery covers it and leaves room for cold mornings.\n\nI found three commuter bikes that fit and put them side by side."),
        ChatMessage(isUser: true, text: "Which one is easiest to live with?"),
        ChatMessage(isUser: false,
                    text: "The lightest one. Its battery lifts out, so you can charge it at your desk and leave the bike downstairs.\n\nThe other two go further, but you would have to park next to a socket."),
        ChatMessage(isUser: true, text: "Nice. Could we try it out this weekend?"),
        ChatMessage(isUser: false,
                    text: "Yes. Saturday looks dry until four, so I sketched a 32 km loop with a lunch stop halfway.\n\nNothing is booked. Say the word and I'll draft the message to the rental shop for you to check first."),
        ChatMessage(isUser: true, text: "Where did you get the battery numbers?"),
        ChatMessage(isUser: false,
                    text: "From two range guides and one long test. They agree on the flat and differ most on hills, so I used the more careful figure.",
                    showExtras: true,
                    sources: [
                        Source(site: "Example.com", title: "How far does an e-bike really go?", url: "https://example.com/range"),
                        Source(site: "Example.org", title: "Hills and battery use", url: "https://example.org/hills"),
                        Source(site: "Example.net", title: "Three commuter bikes, one winter", url: "https://example.net/winter-test"),
                    ]),
        ChatMessage(isUser: false,
                    text: "One more thing on the weight: the lightest bike is 17 kg, so the stairs are doable.",
                    quoted: "Which one is easiest to live with?"),
    ]
}

/// The quick reactions, in the original's order, with VoiceOver names.
enum Reaction {
    static let quick: [(emoji: String, name: String)] = [
        ("👍", "Thumbs up"), ("❤️", "Red heart"), ("😂", "Face with tears of joy"),
        ("😮", "Face with open mouth"), ("😢", "Crying face"), ("🙏", "Folded hands"),
        ("🔥", "Fire"), ("🎉", "Party popper"),
    ]
}

/// Row frames and the scroll values that change on every frame, kept
/// outside SwiftUI state: storing them in @State re-ran the chat body for
/// the whole scroll. Values that only feed scroll decisions live here;
/// presentation state stays in @State.
final class RowFrameStore {
    var frames: [UUID: CGRect] = [:]
    var lastDist: CGFloat = 0
    var composerFrame: CGRect?
    var visibleHeight: CGFloat = 0
    var containerHeight: CGFloat = 0
    /// Rows on screen right now (from List appear/disappear), so a saved
    /// reading position never comes from a recycled row's old frame.
    var onScreen: Set<UUID> = []
}

/// A per-commit counter observed only by the chat view. Replacing the
/// globally published streamTick with this keeps a streamed token from
/// re-rendering the sidebar, profile or Activity screens.
final class StreamPulse: ObservableObject {
    @Published private(set) var tick = 0

    func bump() {
        tick += 1
    }
}

/// One geometry snapshot, read by one handler, so the scroll decisions
/// built on it can never disagree.
private struct ScrollSnapshot: Equatable {
    var dist: CGFloat
    var contentHeight: CGFloat
    var inset: CGFloat
    var barTop: CGFloat
    var container: CGFloat = 0
}

// MARK: - Chat

struct ChatView: View {
    @Binding var messages: [ChatMessage]
    /// Drives the scroll-to-bottom button.
    @Binding var scrolledUp: Bool
    /// Bumped by the scroll-to-bottom button.
    @Binding var scrollTrigger: Int
    @Binding var replyQuote: String?
    @State private var discardUnconfirmed: ChatMessage?
    /// Text handed in from elsewhere for the composer to take.
    @Binding var draft: String?
    let focusToken: Int
    /// The message lifted by the hold overlay; its row hides meanwhile.
    var heldID: UUID?
    let onHold: (ChatMessage, CGRect) -> Void
    let onReply: (ChatMessage) -> Void
    var preserveReplyOnRestore: () -> Bool = { false }
    var outgoingReplyText: (String) -> String? = { $0 }

    @Environment(\.themeColor) private var themeColor
    @EnvironmentObject private var chat: HermesChat
    @State private var frameStore = RowFrameStore()
    @StateObject private var streamPulse = StreamPulse()
    @State private var draftBox = DraftBox()
    @State private var didStart = false
    @State private var highlightID: UUID?
    /// Keeps the scroll button hidden from its tap until the glide lands.
    @State private var gliding = false
    /// Bottom-following: set at the bottom, cleared only by the reader's
    /// own scrolling. While it holds, new messages and inset growth keep
    /// the last message just above the composer; otherwise nothing here
    /// moves the reader.
    @State private var following = true
    /// The transcript is hidden for the moment it takes to put it where the
    /// reader left it, so a long conversation never visibly scrolls there.
    @State private var settling = true
    @State private var scrollPhase: ScrollPhase = .idle
    /// Responses already shown from their top (or left to the reader),
    /// and the guard that keeps the follow latch from undoing a top pin.
    @State private var topHandled: Set<UUID> = []
    @State private var pinHold = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Markers and runs are worked out over the whole conversation, then
    /// only the window is drawn, so revealing older rows never changes
    /// how the rows already on screen are grouped.
    private var layout: [ConversationLayout.Item] {
        Array(HistoryWindow.visible(ConversationLayout.items(for: messages), limit: windowLimit))
    }
    @State private var windowLimit = HistoryWindow.initial
    @State private var revealing = false

    /// Where the reader is: nothing when following the bottom, otherwise the
    /// first fully visible row and how far down the screen it sits.
    private func readingPosition() -> ReadingPosition? {
        guard !following, frameStore.containerHeight > 0 else { return nil }
        let candidates = frameStore.onScreen.compactMap { id -> (UUID, CGRect)? in
            guard let f = frameStore.frames[id], f.minY >= 0 else { return nil }
            return (id, f)
        }.sorted { $0.1.minY < $1.1.minY }
        for (id, f) in candidates {
            if let a = HistoryWindow.anchor(rowTop: f.minY, rowHeight: f.height, viewport: frameStore.containerHeight) {
                return ReadingPosition(rowID: id, fraction: Double(a))
            }
        }
        return nil
    }

    /// Puts the screen back where the conversation was left: the saved
    /// row in the saved place, or the bottom when nothing was saved.
    private func restore(_ r: HermesChat.ViewRestore?, proxy: ScrollViewProxy) {
        guard let r else { return }
        windowLimit = HistoryWindow.initial
        pinHold = false
        gliding = false
        revealing = false
        draftBox.text = r.draft ?? ""
        draftBox.conversation = chat.shownID
        draft = r.draft ?? ""
        if !preserveReplyOnRestore() { replyQuote = nil }
        topHandled = []
        settling = !messages.isEmpty
        guard let reading = r.reading, let index = messages.firstIndex(where: { $0.id == reading.rowID }) else {
            following = true
            placeAtBottom(proxy)
            return
        }
        following = false
        windowLimit = HistoryWindow.limit(covering: index, total: messages.count, current: windowLimit)
        let place = {
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) { proxy.scrollTo(reading.rowID, anchor: UnitPoint(x: 0.5, y: reading.fraction)) }
        }
        DispatchQueue.main.async {
            guard chat.viewRestore?.token == r.token else { return }
            place()
            DispatchQueue.main.async {
                guard chat.viewRestore?.token == r.token else { return }
                place(); settling = false
            }
        }
    }

    /// Jumps to the bottom without any scrolling to see, then shows the
    /// transcript. For opening a conversation or a bulk load, never for a
    /// reply arriving (that keeps its own animation).
    private func placeAtBottom(_ proxy: ScrollViewProxy) {
        var t = Transaction(); t.disablesAnimations = true
        let token = chat.viewRestore?.token
        withTransaction(t) { pinToBottom(proxy) }
        DispatchQueue.main.async {
            guard chat.viewRestore?.token == token else { return }
            withTransaction(t) { if following { pinToBottom(proxy) } }
            settling = false
        }
    }

    /// The row a few places below the top of the window: reaching it
    /// means the reader is near the top and older rows are wanted.
    private var revealTriggerID: UUID? {
        guard HistoryWindow.hidden(total: messages.count, limit: windowLimit) > 0 else { return nil }
        let shown = layout
        return shown.count > HistoryWindow.lead ? shown[HistoryWindow.lead].id : shown.first?.id
    }

    private func revealEarlier(from anchorID: UUID, proxy: ScrollViewProxy) {
        guard !revealing, HistoryWindow.hidden(total: messages.count, limit: windowLimit) > 0 else { return }
        revealing = true
        let token = chat.viewRestore?.token
        let frame = frameStore.frames[anchorID]
        let anchor = frame.flatMap { HistoryWindow.anchor(rowTop: $0.minY, rowHeight: $0.height, viewport: frameStore.containerHeight) }
        windowLimit = HistoryWindow.grown(limit: windowLimit, total: messages.count)
        // After the rows above are laid out, put the same row back in the
        // same place. No animation: the reader should see nothing move.
        DispatchQueue.main.async {
            guard chat.viewRestore?.token == token else { return }
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) {
                proxy.scrollTo(anchorID, anchor: anchor.map { UnitPoint(x: 0.5, y: $0) } ?? .top)
            }
            revealing = false
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
            List {
                ForEach(layout) { item in
                    let message = item.message
                    VStack(spacing: 0) {
                        if let marker = item.marker {
                            TimestampLabel(date: marker).padding(.top, 8).padding(.bottom, 16)
                        }
                        row(item, proxy: proxy)
#if DEBUG
                            .background {
                                if uiHarnessActive, ["returning", "coldReturn"].contains(UserDefaults.standard.string(forKey: "harnessScenario") ?? ""),
                                   let index = messages.firstIndex(where: { $0.id == message.id }) {
                                    Color.clear.accessibilityElement().accessibilityLabel("Allocated row \(index)").allowsHitTesting(false)
                                }
                            }
#endif
                            .padding(.top, item.marker == nil ? item.topSpacing : 0)
                    }
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                            responseHeightChanged(message, height, proxy: proxy)
                        }
                        .onAppear { appeared(item, proxy: proxy) }
                        .onDisappear { frameStore.onScreen.remove(item.id) }
                        .listRowInsets(EdgeInsets(top: 0, leading: 16,
                                                  bottom: message.id == messages.last?.id ? 24 : 0,
                                                  trailing: 16))
                }
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            }
            // Rows retain their UUID across reconciliation. Only a different
            // restore owns a new list, including its estimates and scroll offset.
            .id(chat.viewRestore?.token)
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            // The final row already reserves the gap above the composer.
            // Its bottom anchor must coincide with the scrollable end.
            .contentMargins(.top, 180, for: .scrollContent)
            .contentMargins(.bottom, 0, for: .scrollContent)
            .softVerticalScrollEdge()
            .ignoresSafeArea(edges: .top)
            // No defaultScrollAnchor: in a List it is inset-blind. The
            // pins below are explicit, and the proxy's pin is inset-aware.
            .scrollDismissesKeyboard(.immediately)
            .opacity(settling && !messages.isEmpty ? 0 : 1)
            .overlay {
                if messages.isEmpty {
                    ConversationPlaceholder(status: chat.attachStatus, earlierChatWasGone: chat.earlierChatWasGone, failure: chat.attachFailure)
                }
            }
            .onScrollGeometryChange(for: ScrollSnapshot.self) { geo in
                ScrollSnapshot(
                    dist: geo.contentSize.height + geo.contentInsets.bottom - geo.contentOffset.y - geo.containerSize.height,
                    contentHeight: geo.contentSize.height,
                    inset: geo.contentInsets.bottom,
                    barTop: geo.containerSize.height - geo.contentInsets.bottom,
                    container: geo.containerSize.height
                )
            } action: { old, snap in
                scrollGeometryChanged(from: old, to: snap, proxy: proxy)
            }
            .simultaneousGesture(SpatialTapGesture(coordinateSpace: .global).onEnded { value in
                // Compare coordinates in the same space. The scroll geometry
                // measures content insets, not the actual interactive composer.
                // Until its layout is known, do not dismiss the keyboard.
                guard let frame = frameStore.composerFrame, !frame.isEmpty,
                      value.location.y < frame.minY - 46 else { return }
                dismissKeyboard()
            })
            .safeAreaInset(edge: .bottom) {
                composerBar(proxy: proxy)
            }
            .onChange(of: chat.currentKey) { windowLimit = HistoryWindow.initial }
            .onChange(of: chat.viewRestore) { _, r in restore(r, proxy: proxy) }
            .onScrollPhaseChange { _, phase in
                scrollPhase = phase
                if phase == .interacting { gliding = false }
                // The reader's finger (or the coast after it) takes the
                // position at once, without waiting for the next geometry
                // update.
                let resolved = ScrollOwnership.resolve(.init(following: following, holding: pinHold),
                                                       distanceFromBottom: frameStore.lastDist, phase: ownershipPhase)
                if resolved.following != following { following = resolved.following }
                if resolved.holding != pinHold { pinHold = resolved.holding }
                if phase == .idle { followLayout(proxy) }
            }
            .onChange(of: messages.count) { oldCount, newCount in
                // Only an arriving message moves the thread, never a
                // deletion. His own message always takes him to the bottom;
                // a reply moves only a reader who is following.
                guard newCount > oldCount, let last = messages.last else { return }
                // Many rows at once (a conversation opening, the host's copy
                // merging in): straight to the place, never a scroll to watch.
                if newCount - oldCount > 2 {
                    if following { settling = true; placeAtBottom(proxy) }
                    return
                }
                let localSend = last.isUser && last.serverID == nil
                guard ConversationFollow.arrival(isUser: localSend, following: following) == .toBottom else { return }
                if localSend {
                    pinHold = false
                    following = true
                }
                pinToBottom(proxy)
            }
            .onChange(of: streamPulse.tick) { _, _ in
                // The text itself reaches the row through the messages
                // binding. This scoped counter re-runs the existing
                // follow decision when a commit did not produce a
                // geometry callback; it does not pin by itself.
                if following, !pinHold, scrollPhase == .idle {
                    followLayout(proxy)
                }
            }
            .onChange(of: scrollTrigger) { _, _ in
                gliding = true
                pinHold = false
                following = true
                withAnimation(.ui) { scrolledUp = false }
                pinToBottom(proxy, animation: .spring(response: 0.45, dampingFraction: 0.85))
            }
            .task {
                chat.attachStreamPulse(streamPulse)
                guard !didStart else { return }
                didStart = true
                chat.readingProvider = { readingPosition() }
                chat.draftProvider = {
                    draftBox.conversation == chat.shownID ? draftBox.text : nil
                }
                if let restoreState = chat.viewRestore {
                    restore(restoreState, proxy: proxy)
                } else {
                    draftBox.conversation = chat.shownID
                    placeAtBottom(proxy)
                }
            }
            // The conversation on screen has been looked at; only its mark
            // goes. A conversation running elsewhere keeps its badge.
            .onAppear { chat.markShownRead() }
            .confirmationDialog("Remove unconfirmed message?", isPresented: Binding(
                get: { discardUnconfirmed != nil },
                set: { if !$0 { discardUnconfirmed = nil } }
            ), titleVisibility: .visible) {
                Button("Remove after checking Hermes", role: .destructive) {
                    if let message = discardUnconfirmed { _ = chat.discardOutgoing(message.id) }
                    discardUnconfirmed = nil
                }
                Button("Keep", role: .cancel) { discardUnconfirmed = nil }
            } message: {
                Text("Hermes may already have accepted this message or staged its attachments. Check the original session before removing it or sending another request.")
            }
        }
    }

    // MARK: Rows

    @ViewBuilder private func row(_ item: ConversationLayout.Item, proxy: ScrollViewProxy) -> some View {
        let message = item.message
        let scope = chat.attachmentScope
        if message.isUser {
            VStack(alignment: .trailing, spacing: 4) {
                UserBubble(text: message.text, scope: scope, quoted: message.quoted, idea: message.idea, attachments: message.attachments,
                           sharesFileColumn: item.sharesFileColumn, onDelete: { delete(message) },
                           onQuoteTap: { jump(toQuote: $0, proxy: proxy) })
                if let delivery = message.delivery, let notice = delivery.bubbleNotice {
                    HStack(spacing: 8) {
                        Spacer(minLength: 0)
                        Text(notice)
                            .foregroundStyle(delivery == .unconfirmed ? Color.orange : Color.secondary)
                        if delivery == .waiting {
                            Button("Send now") { chat.retryWaitingOutgoing(message.id) }
                                .buttonStyle(.borderless)
                        }
                    }
                    .font(.caption2)
                    .padding(.trailing, 4)
                    .accessibilityIdentifier("delivery.\(delivery.rawValue)")
                }
            }
            .highlightGlow(highlightID == message.id)
            .swipeActions(edge: .trailing) {
                Button(role: .destructive) { delete(message) } label: {
                    Label(message.delivery?.isPending == true ? "Remove pending message" : "Delete", systemImage: "trash")
                }
                .disabled(message.delivery == .sending)
            }
        } else if let notice = message.notice {
            NoticeRow(text: message.text, kind: notice.kind, detail: notice.detail,
                      offersRetry: notice.retry != nil && message.id == messages.last?.id,
                      onRetry: { retry(notice) })
        } else if let completion = message.completion {
            DelegationCompletionCard(completion: completion)
        } else if message.request != nil {
            // A card that asks something (an approval, a
            // password) is not a swipe target: its buttons
            // and fields need plain, direct hit testing.
            // Inside the swipe container his real taps
            // never reached them.
            AssistantRowContent(
                message: message,
                highlighted: highlightID == message.id,
                hidden: heldID == message.id,
                onQuoteTap: { jump(toQuote: $0, proxy: proxy) },
                onHold: { onHold(message, frameStore.frames[message.id] ?? .zero) }
            )
            .equatable()
        } else {
            // Swipe right to reply (see SwipeReplyRow: the system swipe
            // action parks open and has a fixed trigger distance).
            SwipeReplyRow(onReply: { onReply(message) },
                          onFrame: { frameStore.frames[message.id] = $0 }) {
                AssistantRowContent(
                    message: message,
                    highlighted: highlightID == message.id,
                    hidden: heldID == message.id,
                    onQuoteTap: { jump(toQuote: $0, proxy: proxy) },
                    onHold: { onHold(message, frameStore.frames[message.id] ?? .zero) }
                )
                .equatable()
            }
        }
    }

    private func appeared(_ item: ConversationLayout.Item, proxy: ScrollViewProxy) {
        frameStore.onScreen.insert(item.id)
        if item.id == revealTriggerID { revealEarlier(from: item.id, proxy: proxy) }
    }

    /// Sends the prompt a failed turn closed once more, as a message of its
    /// own: his words and cards appear as they did, and the notice stops
    /// offering Retry because it is no longer the last line.
    private func retry(_ notice: ChatNotice) {
        guard let text = notice.retry, !chat.isStreaming else { return }
        let echo = MessageAttachment.split(text)
        var message = ChatMessage(isUser: true, text: echo.text)
        message.attachments = echo.attachments
        haptic()
        if chat.enqueueOutgoing(message, text: text, attachments: []) {
            pinHold = false; following = true
        }
    }

    // An active typing row can stay last even when a new message is
    // inserted. Transfer scroll ownership on send, not on last.isUser.
    private func insertOutgoing(_ message: ChatMessage) {
        pinHold = false
        following = true
        messages = ConversationMerge.insert(message, into: messages, streamingID: chat.streamingMessageID)
    }

    // MARK: Composer bar

    private func composerBar(proxy: ScrollViewProxy) -> some View {
        let composerScope = chat.shownID
        let composerRestore = chat.viewRestore?.token
        let attachmentHandle = chat.draftAttachmentHandle
        let isCurrent = {
            chat.shownID == composerScope && chat.viewRestore?.token == composerRestore
                && chat.draftAttachmentHandle == attachmentHandle
        }
        return Composer(replyQuote: $replyQuote, draft: $draft, focusToken: focusToken, placeholder: chat.composerPlaceholder,
                 onEdit: { value in
                     guard isCurrent() else { return }
                     draftBox.conversation = composerScope
                     draftBox.text = value
                     chat.scheduleVisiblePersistence()
                 },
                 isStreaming: chat.isStreaming, onStop: { if isCurrent() { chat.stop() } },
                 attachments: Binding(
                     get: { chat.draftAttachments(for: attachmentHandle) },
                     set: { _ = chat.replaceDraftAttachments($0, for: attachmentHandle) }),
                 canAttach: attachmentHandle != nil, isCurrent: isCurrent) { text, attachments in
            guard isCurrent(), let outgoingText = outgoingReplyText(text) else { return false }
            var message = ChatMessage(isUser: true, text: text, quoted: replyQuote)
            message.attachments = attachments.map(\.shown)
            // Do not clear the composer until the complete message (including
            // its attachment bytes) has been written to the durable outbox.
            guard chat.enqueueComposerDraft(message, text: outgoingText, attachments: attachments,
                                            handle: attachmentHandle) else { return false }
            pinHold = false
            following = true
            replyQuote = nil
            draftBox.text = ""
            chat.scheduleVisiblePersistence()
            return true
        }
        // A new conversation owns a fresh composer and attachment picker.
        .id(composerRestore)
        .tint(.primary)
        .padding(.horizontal, 12)
        // Inside the inset, so the inset grows with it and pins stay exact.
        .padding(.bottom, 8)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
            frameStore.composerFrame = frame
        }
        .onDisappear { frameStore.composerFrame = nil }
        .overlay(alignment: .top) {
            HStack(spacing: 10) {
                if scrolledUp {
                    Button {
                        haptic()
                        scrollTrigger += 1
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 36, height: 36)
                            .glass(in: Circle(), tint: themeColor)
                            .elevatedShadow(radius: 8, y: 3)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Scroll to bottom")
                    .transition(.opacity.combined(with: .scale))
                }
            }
            .offset(y: -46)
        }
        .animation(.ui, value: scrolledUp)
        .animation(.ui, value: chat.isStreaming)
    }

    // MARK: Scrolling

    private func pinToBottom(_ proxy: ScrollViewProxy, animation: Animation? = nil) {
        guard let last = messages.last else { return }
        if let animation, !reduceMotion {
            withAnimation(animation) { proxy.scrollTo(last.id, anchor: .bottom) }
        } else {
            proxy.scrollTo(last.id, anchor: .bottom)
        }
    }

    /// The reply that is streaming has grown. If it no longer fits on
    /// screen, show its start once and hand the reader the scroll.
    private func responseHeightChanged(_ message: ChatMessage, _ height: CGFloat, proxy: ScrollViewProxy) {
        guard !message.isUser, message.id == chat.streamingMessageID, !topHandled.contains(message.id) else { return }
        let reading = scrollPhase == .interacting || scrollPhase == .decelerating
        guard following, !reading else { topHandled.insert(message.id); return }
        guard ConversationFollow.shouldPinTop(responseHeight: height, visibleHeight: frameStore.visibleHeight,
                                              alreadyHandled: false, readerScrolling: reading) else { return }
        topHandled.insert(message.id)
        following = false
        pinHold = true
        let anchor = ConversationFollow.topAnchor(containerHeight: frameStore.containerHeight)
        withAnimation(.easeOut(duration: 0.3)) { proxy.scrollTo(message.id, anchor: anchor) }
    }

    private var ownershipPhase: ScrollOwnership.Phase {
        switch scrollPhase {
        case .idle: .idle
        case .tracking: .tracking
        case .interacting: .interacting
        case .decelerating: .decelerating
        case .animating: .animating
        @unknown default: .idle
        }
    }

    private func scrollGeometryChanged(from old: ScrollSnapshot, to snap: ScrollSnapshot, proxy: ScrollViewProxy) {
        frameStore.lastDist = snap.dist
        frameStore.containerHeight = snap.container
        frameStore.visibleHeight = max(0, snap.barTop - 150)
        let resolved = ScrollOwnership.resolve(.init(following: following, holding: pinHold),
                                               distanceFromBottom: snap.dist, phase: ownershipPhase)
        if resolved.holding != pinHold { pinHold = resolved.holding }
        if resolved.following != following { following = resolved.following }
        if snap.dist <= 8 { gliding = false }
        let show = snap.dist > 8 && !gliding && !following
        if scrolledUp != show { scrolledUp = show }

        // The reveal clock, reconciled history and the keyboard can all
        // reflow without changing the last message or the number of rows.
        // Follow measured geometry, not an earlier network tick.
        let reflow = snap.contentHeight != old.contentHeight || snap.inset != old.inset || snap.container != old.container
        if scrollPhase == .idle || (scrollPhase == .animating && reflow) {
            followLayout(proxy)
        }
    }

    /// Estimated and final list sizes can be identical even when the offset
    /// resets. At rest use the remaining distance, not just a size change.
    private func followLayout(_ proxy: ScrollViewProxy) {
        guard following, !pinHold, !revealing, frameStore.lastDist > ScrollOwnership.rejoinDistance else { return }
        let token = chat.viewRestore?.token
        DispatchQueue.main.async {
            guard chat.viewRestore?.token == token, following, !pinHold, !revealing,
                  scrollPhase == .idle || scrollPhase == .animating,
                  frameStore.lastDist > ScrollOwnership.rejoinDistance else { return }
            pinToBottom(proxy)
        }
    }

    /// Rides back to a quoted message and lights it with a fading glow.
    private func jump(toQuote text: String, proxy: ScrollViewProxy) {
        guard let index = messages.firstIndex(where: { $0.text == text }) else { return }
        let target = messages[index]
        // An original beyond the window is brought into it first.
        windowLimit = HistoryWindow.limit(covering: index, total: messages.count, current: windowLimit)
        following = false
        withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) {
            proxy.scrollTo(target.id, anchor: .center)
        }
        highlightID = target.id
        Task {
            try? await Task.sleep(for: .seconds(1.6))
            withAnimation(.easeOut(duration: 0.6)) {
                if highlightID == target.id { highlightID = nil }
            }
        }
    }

    private func delete(_ message: ChatMessage) {
        if message.delivery == .sending { return }
        if message.delivery == .unconfirmed { discardUnconfirmed = message; return }
        if message.delivery == .waiting {
            _ = chat.discardOutgoing(message.id)
            return
        }
        withAnimation(.ui) {
            messages.removeAll { $0.id == message.id }
        }
    }
}

private extension View {
    /// The soft blue glow that marks a message jumped to from a quote.
    func highlightGlow(_ on: Bool) -> some View {
        shadow(color: .blue.opacity(on ? 0.45 : 0), radius: 16)
            .animation(.easeInOut(duration: 0.35), value: on)
    }
}

// MARK: - Bubbles

/// A sent reply's quote: a small header over the quoted message in a
/// muted card that fades out at the bottom when long.
struct ReplyQuote: View {
    let quoted: String
    let fromUser: Bool
    var onTap: () -> Void = {}

    var body: some View {
        VStack(alignment: fromUser ? .trailing : .leading, spacing: 4) {
            Label(fromUser ? "You replied to Hermes" : "Hermes replied to you",
                  systemImage: "arrowshape.turn.up.left.fill")
                .labelStyle(QuoteHeaderLabelStyle())
                .foregroundStyle(.secondary)
            HStack {
                if fromUser { Spacer(minLength: 44) }
                Text(quoted)
                    .font(.system(size: 16))
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.surface, in: RoundedRectangle(cornerRadius: 20))
                    .mask(LinearGradient(stops: [.init(color: .black, location: quoted.count > 150 ? 0.85 : 1),
                                                 .init(color: .clear, location: 1)],
                                         startPoint: .top, endPoint: .bottom))
                    .contentShape(RoundedRectangle(cornerRadius: 20))
                    .onTapGesture(perform: onTap)
                if !fromUser { Spacer(minLength: 44) }
            }
        }
    }
}

private struct QuoteHeaderLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon.font(.system(size: 11))
            configuration.title.font(.system(size: 14))
        }
    }
}

struct UserBubble: View {
    let text: String
    let scope: AttachmentScope
    var quoted: String?
    var idea: IdeaQuote? = nil
    var attachments: [MessageAttachment] = []
    var sharesFileColumn = false
    var onDelete: () -> Void = {}
    var onQuoteTap: (String) -> Void = { _ in }
    @Environment(\.themeColor) private var themeColor

    /// A context menu re-tints a Label's icon on its own terms, so the
    /// red is baked into the image and rendered as given.
    private static let redTrash: UIImage = {
        let config = UIImage.SymbolConfiguration(pointSize: 18, weight: .regular)
        return (UIImage(systemName: "trash", withConfiguration: config) ?? UIImage())
            .withTintColor(.systemRed, renderingMode: .alwaysOriginal)
    }()

    /// What he typed, without the blank lines a paste or a return can leave at
    /// its edges, so a short message hugs its words.
    private var shown: String { ChatText.trimmed(text) }

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            if let idea {
                HStack(alignment: .top, spacing: 12) {
                    Text(idea.emoji).font(.system(size: 30))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(idea.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(2)
                        Text(idea.excerpt)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 0)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.surface, in: RoundedRectangle(cornerRadius: 20))
            }
            if let quoted {
                ReplyQuote(quoted: quoted, fromUser: true) { onQuoteTap(quoted) }
            }
            ForEach(attachments) { item in
                BubbleRow(alignment: .trailing) {
                    AttachmentCard(attachment: item, scope: scope, grouped: sharesFileColumn)
                }
            }
            if !shown.isEmpty {
                BubbleRow(alignment: .trailing) {
                    Text(shown)
                        .lineSpacing(4)
                        .foregroundStyle(ChatTheme.onColor)
                        .bubblePadding()
                        .background(themeColor, in: RoundedRectangle(cornerRadius: BubbleMetrics.cornerRadius))
                        // The menu belongs to the bubble alone, not the whole row.
                        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: BubbleMetrics.cornerRadius))
                        .contextMenu {
                            Button("Copy", systemImage: "doc.on.doc") {
                                UIPasteboard.general.string = shown
                            }
                            Button(role: .destructive, action: onDelete) {
                                Label { Text("Delete") } icon: { Image(uiImage: Self.redTrash) }
                            }
                        }
                }
            }
        }
    }
}

/// An assistant row's content, fenced off from the reply drag: it is
/// Equatable on everything that changes its rendering, so the card's
/// body is skipped while the row moves. Keep the text and its surface in
/// the ordinary layout tree, without an extra offscreen compositing group.
struct AssistantRowContent: View, Equatable {
    let message: ChatMessage
    let highlighted: Bool
    let hidden: Bool
    let onQuoteTap: (String) -> Void
    let onHold: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.message.id == rhs.message.id
            && lhs.message.text == rhs.message.text
            && lhs.message.quoted == rhs.message.quoted
            && lhs.message.userReaction == rhs.message.userReaction
            && lhs.message.showExtras == rhs.message.showExtras
            && lhs.message.sources.map(\.url) == rhs.message.sources.map(\.url)
            && lhs.message.request == rhs.message.request
            && lhs.highlighted == rhs.highlighted
            && lhs.hidden == rhs.hidden
    }

    var body: some View {
        if message.request != nil {
            // A card that asks something keeps plain hit testing:
            // a long-press recogniser above its buttons and fields
            // delayed or swallowed his taps.
            AssistantCard(message: message, onQuoteTap: onQuoteTap)
                .highlightGlow(highlighted)
        } else {
            AssistantCard(message: message, onQuoteTap: onQuoteTap)
                .highlightGlow(highlighted)
                .onLongPressGesture(minimumDuration: 0.35, perform: onHold)
                .opacity(hidden ? 0 : 1)
        }
    }
}

/// The reaction badge, straddling the card's bottom-right corner. It
/// drops in on each set or change (driven by a counter, so scrolling
/// back to a reacted message never replays it).
/// A row in a question's answer list: a quiet fill while pressed.
struct ClarifyRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? Color.surfaceRaised : .clear)
            .animation(.easeInOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// The reference has two waves: a left-to-right vertical hop followed by a
/// stationary dim/brighten wave. The dot size and the bubble's layout stay fixed.
/// Timings are estimated from the user's 15 Dec 2026 screen recording.
enum TypingDotsMotion {
    static let period = 1.64

    struct Sample: Equatable {
        let y: Double
        let opacity: Double
    }

    static func sample(elapsed: Double, index: Int, stationary: Bool = false) -> Sample {
        guard !stationary else { return Sample(y: 0, opacity: 1) }
        let phase = max(0, elapsed).truncatingRemainder(dividingBy: period)
        let delay = Double(index) * 0.14
        let hop = pulse(phase - delay, duration: 0.42)
        let dim = pulse(phase - 0.70 - delay, duration: 0.46)
        return Sample(y: -6 * hop, opacity: 1 - 0.70 * dim)
    }

    private static func pulse(_ time: Double, duration: Double) -> Double {
        guard time > 0, time < duration else { return 0 }
        // Smooth at takeoff, apex and landing; no change in diameter.
        let wave = sin(.pi * time / duration)
        return wave * wave
    }
}

/// One display clock, only while the typing row exists and motion is allowed.
struct TypingDots: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var epoch = Date()

    var body: some View {
        let stationary = reduceMotion || scenePhase != .active
        TimelineView(.animation(paused: stationary)) { timeline in
            let elapsed = timeline.date.timeIntervalSince(epoch)
            HStack(spacing: 5) {
                ForEach(0..<3, id: \.self) { index in
                    let dot = TypingDotsMotion.sample(elapsed: elapsed, index: index, stationary: stationary)
                    Circle()
                        .fill(Color.secondary)
                        .frame(width: 8, height: 8)
                        .offset(y: CGFloat(dot.y))
                        .opacity(dot.opacity)
                }
            }
            .frame(height: 22)
        }
        .accessibilityLabel("Hermes is typing")
    }
}

struct ReactionBadge: View {
    let emoji: String
    let drop: Int

    private struct Values {
        var y: CGFloat = 0
        var scale: CGFloat = 1
    }

    var body: some View {
        Text(emoji)
            .font(.system(size: 15))
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Color.page, in: Capsule())
            .elevatedShadow(radius: 4, y: 1)
            .keyframeAnimator(initialValue: Values(), trigger: drop) { content, value in
                content.offset(y: value.y).scaleEffect(value.scale)
            } keyframes: { _ in
                KeyframeTrack(\.y) {
                    SpringKeyframe(-16, duration: 0.13)
                    SpringKeyframe(2.5, duration: 0.13)
                    SpringKeyframe(0, duration: 0.24)
                }
                KeyframeTrack(\.scale) {
                    SpringKeyframe(0.55, duration: 0.13)
                    SpringKeyframe(1.07, duration: 0.13)
                    SpringKeyframe(1, duration: 0.24)
                }
            }
    }
}

struct AssistantCard: View {
    let message: ChatMessage
    var onQuoteTap: (String) -> Void = { _ in }
    @EnvironmentObject private var chat: HermesChat
    @State private var badgeDrop = 0

    var body: some View {
        // The same row geometry as his own bubbles (BubbleRow): at most 85%
        // of the row, hugging its words below that. It sits inside the card
        // so the hold overlay's copy renders the same.
        BubbleRow(alignment: .leading) {
            VStack(alignment: .leading, spacing: 4) {
                if let quoted = message.quoted {
                    ReplyQuote(quoted: quoted, fromUser: false) { onQuoteTap(quoted) }
                }
                ZStack(alignment: .bottomTrailing) {
                    cardContent
                    if let reaction = message.userReaction {
                        ReactionBadge(emoji: reaction, drop: badgeDrop)
                            .offset(x: -12, y: 10)
                            .transition(.asymmetric(insertion: .identity,
                                                    removal: .scale(scale: 0.3).combined(with: .opacity)))
                    }
                }
                .animation(.spring(response: 0.3, dampingFraction: 0.7), value: message.userReaction)
                .onChange(of: message.userReaction) { _, new in
                    if new != nil { badgeDrop += 1 }
                }
            }
        }
    }

    @ViewBuilder private var cardContent: some View {
        if let request = message.request {
            RequestCard(message: message, request: request)
        } else if words.isEmpty && message.id == chat.streamingMessageID && chat.waitingOnYou {
            // The turn is paused on a question: an empty bubble above it
            // would only be a hollow shape.
            EmptyView()
        } else if words.isEmpty && message.id == chat.streamingMessageID {
            bubble { TypingDots() }
        } else {
            // The very same revealed Markdown stack owns the size and fill
            // of the bubble. No independently animated background or overlay.
            MessageBody(text: message.text, isStreaming: message.id == chat.streamingMessageID) { body in
                bubble {
                    body
#if DEBUG
                        .background {
                            if uiHarnessActive && message.text.hasPrefix("Morning notes") {
                                Color.clear.accessibilityElement().accessibilityLabel("Rendered body").allowsHitTesting(false)
                            }
                        }
#endif
                }
            }
        }
    }

    private func bubble<Body: View>(@ViewBuilder _ body: () -> Body) -> some View {
        AssistantBubbleSurface(expands: message.showExtras) {
            body()
            if message.showExtras {
                Text("“After a history rewrite and force-push, GitHub can still hold the old commits on its side until it purges them…”")
                    .font(.callout).foregroundStyle(.secondary)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.surfaceRaised, in: RoundedRectangle(cornerRadius: 16))
                attachment(icon: "doc.text", fill: .page, title: "The two requests to send…", subtitle: "MD · 2 KB")
                attachment(icon: "globe", fill: .surfaceRaised, title: "Sign in for Software Support", subtitle: "support.github.com")
            }
        }
    }

    /// The reply's words, without the blank lines a host segment carries at its edges.
    private var words: String { ChatText.trimmed(message.text) }

    private func attachment(icon: String, fill: Color, title: String, subtitle: String) -> some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 8)
                .fill(fill)
                .frame(width: 44, height: 44)
                .overlay(Image(systemName: icon).foregroundStyle(.secondary))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.medium)).lineLimit(1)
                Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Requests from the host

/// A question the host asks inside a message: an approval
/// to run something, a clarification, or a credential it
/// needs. The card under the message text carries the
/// choices; answering travels back over the gateway in the
/// dialect the host speaks (see HermesChat).
struct PendingRequest: Equatable, Codable {
    enum Kind: Equatable, Codable { case approval, clarify, credential }
    struct Question: Equatable, Codable {
        var id: String
        var text: String
        var choices: [String] = []
        /// The host's ``multi_select``: several labels may be checked and are
        /// sent as one JSON array string, the way HermesCLI answers. False
        /// when the host offers no choices, and for a card saved before this
        /// field existed.
        var multiSelect: Bool = false

        init(id: String, text: String, choices: [String] = [], multiSelect: Bool = false) {
            self.id = id
            self.text = text
            self.choices = choices
            self.multiSelect = multiSelect
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            text = try c.decode(String.self, forKey: .text)
            choices = try c.decodeIfPresent([String].self, forKey: .choices) ?? []
            multiSelect = try c.decodeIfPresent(Bool.self, forKey: .multiSelect) ?? false
        }
    }

    var kind: Kind
    var envelopeID: String
    var requestID: String
    var command: String? = nil
    var permissionTarget: PermissionTarget? = nil
    var choices: [String] = []
    var questions: [Question] = []
    /// The question on screen in a batch, and how many answers are locked
    /// while moving forward. Stepping back lowers it without discarding the
    /// answer already given: the host keeps every lock until the last one,
    /// so re-answering an earlier question replaces it there.
    var answeredCount = 0
    var answers: [String] = []
    var generation: Int? = nil
    var resolved: String? = nil
    /// For a credential request, the host's method itself
    /// ("sudo", "secret", "vault.code", …): it says what
    /// the value actually is, so the card can name it.
    var credentialKind: String = ""
    var displayPrompt: String? = nil
    /// Set when an answer could not be sent, so the card
    /// can say so instead of swallowing the tap.
    var sendFailed: Bool = false
}

/// The answer card under a request message: the command in
/// mono for an approval, the choices as tappable rows for a
/// question, a secure field for a credential — and, once
/// settled, one quiet line saying how it went.
struct RequestCard: View {
    let messageID: UUID
    let text: String
    let request: PendingRequest

    init(message: ChatMessage, request: PendingRequest) {
        self.init(messageID: message.id, text: message.text, request: request)
    }

    /// The profile's Permissions page answers from the same card,
    /// holding only the message's id and text.
    init(messageID: UUID, text: String, request: PendingRequest) {
        self.messageID = messageID
        self.text = text
        self.request = request
    }

    @EnvironmentObject private var chat: HermesChat
    @State private var secret = ""
    @State private var freeText = ""
    @State private var showCommand = false
    /// Checked rows on a multi-select question, in the order the host lists
    /// them. Nothing is sent until the Done row.
    @State private var checked: Set<String> = []
    @State private var multiOther = false

    var body: some View {
        if request.kind == .clarify { clarifyCard } else { standardCard }
    }

    /// Where this batch stands: "Question 2 of 3".
    static func questionPosition(_ request: PendingRequest) -> String? {
        guard request.kind == .clarify, request.resolved == nil, request.questions.count > 1 else { return nil }
        return "Question \(request.answeredCount + 1) of \(request.questions.count)"
    }

    /// The answer already given to the question on screen, so going back
    /// shows what was chosen instead of a blank card.
    static func existingAnswer(_ request: PendingRequest) -> String? {
        guard request.answeredCount < request.answers.count,
              request.answeredCount < request.questions.count else { return nil }
        return request.answers[request.answeredCount]
    }

    /// A multi-select answer is stored as readable labels.
    static func checkedLabels(_ answer: String?, in choices: [String]) -> Set<String> {
        guard let answer, !answer.isEmpty else { return [] }
        let parts = answer.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        return Set(parts.filter { choices.contains($0) })
    }

    /// A question in the conversation: the text, then the answers as a plain
    /// list, with no icon tile or buttons that need a card of their own.
    private var clarifyCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let position = Self.questionPosition(request) {
                HStack(spacing: 10) {
                    Text(position)
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("clarify.position")
                    if request.answeredCount > 0 {
                        Button {
                            chat.previousQuestion(messageID: messageID)
                        } label: {
                            Label("Back", systemImage: "chevron.left")
                                .font(.caption).labelStyle(.titleAndIcon)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("clarify.back")
                        .accessibilityHint("Changes the previous answer; nothing is submitted until the last question")
                    }
                }
                .padding(.horizontal, 16).padding(.top, 14)
            }
            Text(title)
                .font(.system(size: 16, weight: .semibold)).lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16)
                .padding(.top, Self.questionPosition(request) == nil ? 14 : 8)
                .padding(.bottom, 10)
            if let resolved = request.resolved {
                Text(settledText(resolved))
                    .font(.footnote).foregroundStyle(.secondary)
                    .padding(.horizontal, 16).padding(.bottom, 14)
            } else {
                ForEach(Array(currentChoices.enumerated()), id: \.offset) { _, choice in
                    Divider().padding(.leading, 16)
                    if isMultiSelect {
                        Button {
                            if checked.contains(choice) { checked.remove(choice) } else { checked.insert(choice) }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: checked.contains(choice) ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 20))
                                    .foregroundStyle(checked.contains(choice) ? Color.accentColor : .secondary)
                                Text(choice).font(.system(size: 15))
                                    .multilineTextAlignment(.leading)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .padding(.horizontal, 16).padding(.vertical, 2)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(ClarifyRowStyle())
                        .accessibilityValue(checked.contains(choice) ? "Selected" : "Not selected")
                        .accessibilityHint("Checks this answer; send with Done")
                    } else {
                        Button { chat.answer(request: request, messageID: messageID, choice: choice) } label: {
                            Text(choice).font(.system(size: 15))
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .padding(.horizontal, 16).padding(.vertical, 2)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(ClarifyRowStyle())
                        .accessibilityHint("Sends this answer")
                    }
                }
                if isMultiSelect {
                    Divider().padding(.leading, 16)
                    Button {
                        multiOther.toggle()
                        if !multiOther { freeText = "" }
                    } label: {
                        Text(multiOther ? "Nothing else" : "Something else…")
                            .font(.system(size: 15))
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .padding(.horizontal, 16)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(ClarifyRowStyle())
                    .accessibilityHint("Adds an answer of your own to the checked ones")
                    if multiOther {
                        TextField("Your answer", text: $freeText, axis: .vertical)
                            .font(.system(size: 15)).lineLimit(1...4)
                            .padding(.horizontal, 16).frame(minHeight: 44)
                    }
                    Divider().padding(.leading, 16)
                    Button(action: sendSelections) {
                        Text("Done")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .center)
                            .padding(.horizontal, 16)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(ClarifyRowStyle())
                    .accessibilityIdentifier("clarify.done")
                    .disabled(checked.isEmpty && freeText.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityHint("Sends the checked answers")
                } else {
                    Divider().padding(.leading, 16)
                    HStack(spacing: 8) {
                        TextField("", text: $freeText, prompt: Text(currentChoices.isEmpty ? "Your answer" : "Something else"), axis: .vertical)
                            .font(.system(size: 15)).lineLimit(1...4)
                            .submitLabel(.send)
                            .onSubmit(sendFreeText)
                        if !freeText.trimmingCharacters(in: .whitespaces).isEmpty {
                            Button(action: sendFreeText) {
                                Image(systemName: "arrow.up.circle.fill").font(.system(size: 26))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Send answer")
                            .transition(.opacity)
                        }
                    }
                    .padding(.horizontal, 16).frame(minHeight: 44)
                    .animation(.easeInOut(duration: 0.15), value: freeText.isEmpty)
                }
                if isSending {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Sending your answer…").font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16).padding(.bottom, 12)
                    .accessibilityElement(children: .combine)
                } else if request.sendFailed {
                    Text("Answer not confirmed. Check the request before trying again.")
                        .font(.caption).foregroundStyle(.red)
                        .padding(.horizontal, 16).padding(.bottom, 12)
                }
            }
        }
        .disabled(isSending)
        .opacity(isSending ? 0.55 : 1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.surface, in: RoundedRectangle(cornerRadius: 20))
        .clipShape(RoundedRectangle(cornerRadius: 20))
        .onChange(of: request.answeredCount) { _, _ in
            // Moving to another question, or back to one already answered,
            // must not carry the checked rows across.
            checked = Self.checkedLabels(Self.existingAnswer(request), in: currentChoices)
            freeText = ""
            multiOther = false
        }
    }

    private var isMultiSelect: Bool { currentQuestion?.multiSelect == true }

    private func sendSelections() {
        var labels = currentChoices.filter { checked.contains($0) }
        let typed = freeText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty { labels.append(typed) }
        guard !labels.isEmpty else { return }
        chat.answer(request: request, messageID: messageID, selections: labels)
        freeText = ""
        checked = []
        multiOther = false
    }

    private func sendFreeText() {
        let answer = freeText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !answer.isEmpty else { return }
        chat.answer(request: request, messageID: messageID, choice: answer)
        freeText = ""
    }

    private var standardCard: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 14) {
                    iconTile
                    Text(title).font(.system(size: 21, weight: .bold)).lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !description.isEmpty {
                    Text(description).font(.body).foregroundStyle(.secondary)
                }
                if let command = request.command {
                    Button(showCommand ? "Hide details" : "See details") {
                        withAnimation(.easeInOut(duration: 0.2)) { showCommand.toggle() }
                    }
                    .font(.body).foregroundStyle(Color(uiColor: .systemBlue))
                    .buttonStyle(.plain)
                    if showCommand {
                        Text(command)
                            .font(.system(.callout, design: .monospaced))
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.surfaceRaised, in: RoundedRectangle(cornerRadius: 12))
                    }
                }
                if request.resolved == nil {
                    if request.kind == .credential { credentialField }
                    if request.kind == .clarify && currentChoices.isEmpty { answerField }
                }
                if let resolved = request.resolved {
                    Label(settledText(resolved), systemImage: "checkmark.circle.fill")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding(22)
            if request.resolved == nil {
                Divider()
                VStack(spacing: 12) {
                    actionButtons
                        .disabled(isSending)
                        .opacity(isSending ? 0.45 : 1)
                    if isSending {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Sending your answer…").font(.caption).foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    } else if request.sendFailed {
                        Text("Answer not confirmed. Check the request before trying again.")
                            .font(.caption).foregroundStyle(.red)
                    }
                }
                .animation(.easeInOut(duration: 0.15), value: isSending)
                .padding(22)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.surface, in: RoundedRectangle(cornerRadius: 28))
        .clipShape(RoundedRectangle(cornerRadius: 28))
    }

    /// The answer has left the card and the host has not replied yet.
    private var isSending: Bool { chat.answeringMessages.contains(messageID) }

    private var iconTile: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 14).fill(Color.surfaceRaised)
            Image(systemName: iconName).font(.system(size: 23)).foregroundStyle(.primary)
        }
        .frame(width: 52, height: 52)
    }

    private var iconName: String { Self.symbol(for: request) }

    static func symbol(for request: PendingRequest) -> String {
        switch request.kind {
        case .approval: return "checkmark.shield.fill"
        case .clarify: return "questionmark.circle.fill"
        case .credential:
            switch request.credentialKind {
            case "sudo", "secret": return "key.fill"
            default: return "lock.fill"
            }
        }
    }

    private var title: String { Self.title(for: request) }

    static func title(for request: PendingRequest) -> String {
        switch request.kind {
        case .approval:
            return request.command != nil ? "Allow Hermes to run this command?" : "Allow Hermes to do this?"
        case .clarify:
            guard !request.questions.isEmpty else { return "Hermes has a question" }
            return request.questions[min(request.answeredCount, request.questions.count - 1)].text
        case .credential:
            switch request.credentialKind {
            case "sudo": return "Hermes needs your Mac password"
            case "vault.unlock_prompt": return "Hermes needs your vault password"
            case "vault.code": return "Hermes needs a verification code"
            case "vault.save_login": return "Hermes wants to save a login"
            case "secret": return "Hermes needs a secret value"
            default: return "Hermes needs a value"
            }
        }
    }

    private var description: String {
        // The clarify title already IS the question; the
        // message text would just repeat it.
        guard request.kind != .clarify else { return "" }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var currentQuestion: PendingRequest.Question? {
        guard !request.questions.isEmpty else { return nil }
        return request.questions[min(request.answeredCount, request.questions.count - 1)]
    }

    private var currentChoices: [String] { currentQuestion?.choices ?? [] }

    private var credentialField: some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.fill").font(.caption).foregroundStyle(.secondary)
            SecureField("", text: $secret, prompt: Text(fieldLabel))
                .textContentType(.password)
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity)
        .frame(height: 50)
        .background(Color.surfaceRaised, in: Capsule())
        .overlay { Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 1) }
        .submitLabel(.send)
        .onSubmit {
            guard !secret.isEmpty else { return }
            chat.answerCredential(request: request, messageID: messageID, value: secret)
            secret = ""
        }
    }

    private var answerField: some View {
        TextField("", text: $freeText, prompt: Text("Your answer"))
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity)
            .frame(height: 50)
            .background(Color.surfaceRaised, in: Capsule())
            .overlay { Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 1) }
            .submitLabel(.send)
            .onSubmit {
                guard !freeText.isEmpty else { return }
                chat.answer(request: request, messageID: messageID, choice: freeText)
                freeText = ""
            }
    }

    @ViewBuilder private var actionButtons: some View {
        switch request.kind {
        case .approval:
            ForEach(request.choices, id: \.self) { choice in
                if choice == "once" {
                    bigButton("Allow", style: .primary) {
                        chat.answer(request: request, messageID: messageID, choice: choice)
                    }
                } else {
                    bigButton(PendingRequest.approvalLabel(choice), style: .dark) {
                        chat.answer(request: request, messageID: messageID, choice: choice)
                    }
                }
            }
        case .clarify:
            ForEach(currentChoices, id: \.self) { choice in
                bigButton(choice, style: .dark) {
                    chat.answer(request: request, messageID: messageID, choice: choice)
                }
            }
            if currentChoices.isEmpty {
                bigButton("Send", style: secret.isEmpty && freeText.isEmpty ? .dimmed : .primary) {
                    guard !freeText.isEmpty else { return }
                    chat.answer(request: request, messageID: messageID, choice: freeText)
                    freeText = ""
                }
            }
        case .credential:
            bigButton("Send", style: secret.isEmpty ? .dimmed : .primary) {
                guard !secret.isEmpty else { return }
                chat.answerCredential(request: request, messageID: messageID, value: secret)
                secret = ""
            }
            // Not an approval — there is nothing to
            // approve, only a value to give or withhold.
            // Skipping settles the card and sends nothing.
            bigButton("Skip", style: .dark) { chat.skipCredential(request: request, messageID: messageID) }
        }
    }

    private enum BigStyle { case primary, dark, dimmed }

    private func bigButton(_ label: String, style: BigStyle, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.body.weight(.semibold))
                .foregroundStyle(style == .primary ? Color.white : (style == .dimmed ? Color.secondary : Color.primary))
                .frame(maxWidth: .infinity)
                .frame(height: 54)
                .background {
                    if style == .primary {
                        Capsule().fill(AppearanceGradient.primary)
                    } else {
                        Capsule().fill(Color.surfaceRaised)
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(style == .dimmed)
    }

    /// What the field holds, named for the kind of ask.
    private var fieldLabel: String {
        switch request.credentialKind {
        case "sudo", "vault.unlock_prompt": return "Password"
        case "vault.code": return "Code"
        default: return "Value"
        }
    }

    private func settledText(_ resolved: String) -> String {
        PendingRequest.describe(resolved)
    }
}

extension PendingRequest {
    /// How a settled request reads, on the card and in the history.
    static func describe(_ resolved: String) -> String {
        switch resolved {
        case "Withdrawn": return "Withdrawn by Hermes"
        case "Expired": return "No longer needed"
        case "Skipped": return "Skipped"
        case "Sent": return "Sent"
        case "Delivery unconfirmed": return "Delivery unconfirmed"
        case "once": return "Allowed once"
        case "session": return "Allowed for the session"
        case "always": return "Always allowed"
        case "deny": return "Denied"
        default: return "Answered: \(resolved)"
        }
    }

    static func approvalLabel(_ choice: String) -> String {
        switch choice {
        case "once": return "Allow once"
        case "session": return "Allow for session"
        case "always": return "Always allow"
        case "deny": return "Deny"
        default: return choice
        }
    }
}


/// A quiet date-and-time line between stretches of conversation.
struct TimestampLabel: View {
    let date: Date

    var body: some View {
        Text(Self.text(for: date))
            .font(.caption)
            .foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity)
            .accessibilityIdentifier("conversation.timestamp")
    }

    static func text(for date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDate(date, inSameDayAs: now) { return time }
        if calendar.isDate(date, inSameDayAs: calendar.date(byAdding: .day, value: -1, to: now) ?? now) { return "Yesterday \(time)" }
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        let day = sameYear ? date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
                           : date.formatted(.dateTime.day().month(.abbreviated).year())
        return "\(day), \(time)"
    }
}


/// What an empty conversation says while the history is on its way, and
/// why, if it could not be loaded. Never shown over messages.
struct ConversationPlaceholder: View {
    let status: AttachStatus
    let earlierChatWasGone: Bool
    var failure: String? = nil

    var body: some View {
        VStack(spacing: 8) {
            if earlierChatWasGone {
                Text("Your earlier chat is no longer on the host, so this is a new one.")
            } else {
                switch status {
                case .connecting: Text("Loading conversation…")
                case .failed:
                    Text("Couldn't load the conversation. Trying again.")
                    if let failure { Text(failure) }
                case .ready: EmptyView()
                }
            }
        }
        .font(.footnote)
        .foregroundStyle(.tertiary)
        .multilineTextAlignment(.center)
        .padding(.horizontal, 40)
        .accessibilityIdentifier("conversation.placeholder")
        .allowsHitTesting(false)
    }
}


/// The half-written message, readable from outside the composer.
final class DraftBox {
    var text: String?
    var conversation: String?
}
