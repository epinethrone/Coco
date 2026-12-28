import Foundation

/// Search inside one conversation.
///
/// The installed host offers cross-conversation search only
/// (`/api/sessions/search`, no session filter) and no in-conversation RPC,
/// so this runs on the phone over the rows already loaded plus older pages
/// read from `/api/sessions/{id}/messages` with `before_cursor`. A search
/// that has not reached the start of the transcript never reports a final
/// "no matches": `reachedStart` says whether the answer is complete.
struct ChatInConversationSearch: Equatable {
    struct Hit: Equatable {
        let messageID: UUID
        let serverID: String?
        /// Zero-based occurrence inside that message's searchable text.
        let occurrence: Int
    }

    let query: String
    let hits: [Hit]
    /// The whole transcript was searched (no older page remains).
    let reachedStart: Bool
    private(set) var currentIndex: Int?

    init(query: String, messages: [ChatMessage], reachedStart: Bool) {
        self.query = query
        self.hits = Self.hits(query: query, in: messages)
        self.reachedStart = reachedStart
        // Start from the most recent match, the one nearest the reader.
        currentIndex = hits.isEmpty ? nil : hits.count - 1
    }

    var current: Hit? { currentIndex.map { hits[$0] } }

    /// A definite empty answer needs the whole transcript.
    var isDefinitelyEmpty: Bool { hits.isEmpty && reachedStart }

    /// Toward older messages, wrapping to the newest.
    mutating func previous() {
        guard let index = currentIndex, !hits.isEmpty else { return }
        currentIndex = index == 0 ? hits.count - 1 : index - 1
    }

    /// Toward newer messages, wrapping to the oldest.
    mutating func next() {
        guard let index = currentIndex, !hits.isEmpty else { return }
        currentIndex = index == hits.count - 1 ? 0 : index + 1
    }

    // MARK: Matching

    /// Case, diacritic and width insensitive, like the system's own find.
    static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    /// What a reader can see of a row: its words and attachment names.
    /// Design samples and pending host questions are not transcript text.
    static func searchableText(_ message: ChatMessage) -> String? {
        guard !message.isSample else { return nil }
        let names = message.attachments.map(\.name)
        let text = ([message.text] + names).filter { !$0.isEmpty }.joined(separator: "\n")
        return text.isEmpty ? nil : text
    }

    static func hits(query: String, in messages: [ChatMessage]) -> [Hit] {
        let needle = normalized(query.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !needle.isEmpty else { return [] }
        var out: [Hit] = []
        for message in messages {
            guard let text = searchableText(message) else { continue }
            let haystack = normalized(text)
            var start = haystack.startIndex
            var occurrence = 0
            while start < haystack.endIndex, let range = haystack.range(of: needle, range: start..<haystack.endIndex) {
                out.append(Hit(messageID: message.id, serverID: message.serverID, occurrence: occurrence))
                occurrence += 1
                start = range.upperBound
            }
        }
        return out
    }

    /// Older fetched rows go before what the screen holds. A stored row the
    /// screen already shows (same host id) is searched once, as shown.
    static func combine(loaded: [ChatMessage], older: [ChatMessage]) -> [ChatMessage] {
        let shown = Set(loaded.compactMap(\.serverID))
        var seen = Set<String>()
        let extra = older.filter { row in
            guard let id = row.serverID else { return true }
            return !shown.contains(id) && seen.insert(id).inserted
        }
        return extra + loaded
    }
}

/// One page of `/api/sessions/{id}/messages` in latest-first paging.
struct ConversationHistoryPage {
    let rows: [[String: Any]]
    let hasMore: Bool
    let nextCursor: String?

    static let pageSize = 100

    /// `before_cursor` is only valid with the latest order and the same
    /// `include_compacted` view it was minted for.
    static func query(profile: String, cursor: String?, limit: Int = pageSize) -> [URLQueryItem] {
        var items = [URLQueryItem(name: "profile", value: profile),
                     URLQueryItem(name: "order", value: "latest"),
                     URLQueryItem(name: "limit", value: String(limit)),
                     URLQueryItem(name: "include_compacted", value: "true")]
        if let cursor { items.append(URLQueryItem(name: "before_cursor", value: cursor)) }
        return items
    }

    static func parse(_ data: Data) -> ConversationHistoryPage? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let rows = object["messages"] as? [[String: Any]] else { return nil }
        let pagination = object["pagination"] as? [String: Any] ?? [:]
        let cursor = (pagination["next_cursor"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        // Only an explicit `has_more: false` proves the start was reached.
        let more = pagination["has_more"] as? Bool != false
        return ConversationHistoryPage(rows: rows, hasMore: more, nextCursor: cursor)
    }

    /// Another older page can actually be requested.
    var canContinue: Bool { hasMore && nextCursor != nil }
}
