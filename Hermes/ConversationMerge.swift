import Foundation

/// How a reloaded transcript meets the conversation already on screen.
///
/// The old reload replaced every row, and every row got a new identity,
/// so the whole list rebuilt, his just-sent message vanished until the
/// host had stored it, and the cards, quotes and reactions that live only
/// on the phone were lost. Here a row the screen already holds keeps its
/// identity and its phone-only parts; only what the host adds is new.
enum ConversationMerge {
    /// - Parameters:
    ///   - current: what the screen holds now.
    ///   - incoming: the host's transcript, in order.
    ///   - streamingID: the reply being written right now, if any.
    static func merge(current rawCurrent: [ChatMessage], incoming: [ChatMessage], streamingID: UUID?) -> [ChatMessage] {
        // The design sample is never part of a real conversation.
        let current = rawCurrent.filter { !$0.isSample }
        var used = Set<Int>()
        var byServerID: [String: Int] = [:]
        for (i, m) in current.enumerated() { if let s = m.serverID { byServerID[s] = i } }
        var lastMatched = -1
        var result: [ChatMessage] = []
        // Which row of `current` each result row came from (nil: new).
        var origin: [Int?] = []
        result.reserveCapacity(incoming.count)

        for row in incoming {
            var hit: Int?
            if let sid = row.serverID, let i = byServerID[sid], !used.contains(i) { hit = i }
            if hit == nil {
                // A message made here and not yet stamped with the host's id:
                // the same words, from the same side, after the last match.
                var i = lastMatched + 1
                while i < current.count {
                    let c = current[i]
                    if !used.contains(i), c.serverID == nil, c.request == nil, sameContent(c, row) { hit = i; break }
                    i += 1
                }
            }
            if let i = hit {
                used.insert(i)
                lastMatched = max(lastMatched, i)
                var m = current[i]
                if m.id != streamingID { m.text = row.text }
                m.serverID = row.serverID ?? m.serverID
                m.sentAt = row.sentAt ?? m.sentAt
                if row.completion != nil { m.completion = row.completion }
                if row.notice != nil { m.notice = row.notice }
                // The host's copy is authoritative for what it stored, but a
                // picture this phone sent keeps its bytes until the echo
                // names the path, and a phone-only part is never dropped.
                if row.serverID != nil || sameAttachments(m.attachments, row.attachments) {
                    m.attachments = Self.reconcile(m.attachments, row.attachments)
                }
                result.append(m); origin.append(i)
            } else {
                // A row the phone made and the host has not echoed yet stays
                // in front of a later host row: it was on the screen first.
                // A timestamp wins when both sides have one; without one the
                // phone's row is assumed earlier, which is what the user saw.
                var j = lastMatched + 1
                while j < current.count, !used.contains(j),
                      current[j].serverID == nil, current[j].request == nil {
                    if let incomingAt = row.sentAt, let localAt = current[j].sentAt, localAt > incomingAt {
                        break
                    }
                    result.append(current[j]); origin.append(j); used.insert(j); j += 1
                }
                result.append(row); origin.append(nil)
            }
        }

        // What only the phone has: questions still waiting, the reply being
        // written, and messages sent after everything the host has shown.
        for (i, m) in current.enumerated() where !used.contains(i) {
            if m.request != nil {
                // A question belongs where it was asked: right after the
                // last row it followed, not after the answer it led to.
                if let at = origin.lastIndex(where: { ($0 ?? -1) >= 0 && $0! < i }) {
                    result.insert(m, at: at + 1); origin.insert(i, at: at + 1)
                } else { result.append(m); origin.append(i) }
            } else if m.delivery?.isPending == true || m.id == streamingID || (m.serverID == nil && i > lastMatched) {
                result.append(m); origin.append(i)
            }
        }
        return result
    }

    /// A bounded recent-history page is not a full transcript. Keep older
    /// history and phone-only cards; accept new durable rows only after an
    /// ordered shared identity, or a provably newer timestamp. During a live
    /// turn the stream owns the assistant reply, while persisted user rows
    /// can still fill the gap before it. Re-read after settlement.
    static func mergeRecent(current: [ChatMessage], incoming: [ChatMessage], streamingID: UUID?,
                            replyAnchorID: UUID? = nil) -> [ChatMessage] {
        let current = current.filter { !$0.isSample }
        var result = current
        var seen = Set<String>()
        let page = incoming.filter { row in
            guard let id = row.serverID else { return false }
            return seen.insert(id).inserted
        }
        let durable = Set(current.compactMap(\.serverID))
        // A recent page can contain an older prefix or a compacted copy.
        // Never append the prefix before a shared row as if it were new.
        let firstOverlap = page.firstIndex { $0.serverID.map(durable.contains) == true }
        let lastDurableTime = current.filter { $0.serverID != nil }.compactMap(\.sentAt).max()
        // A very fast desktop turn can finish before the first catch-up
        // read. Its already-stamped reply may be the first shared row, with
        // the missing user prompt immediately before it in the durable page.
        // Accept that one predecessor only for the locally tracked reply
        // identity; arbitrary older prefixes remain ineligible.
        let promptBeforeReply: Int? = firstOverlap.flatMap { index in
            guard index > 0, let replyAnchorID,
                  !page[index].isUser, page[index - 1].isUser,
                  page[index - 1].serverID.map(durable.contains) == false,
                  current.contains(where: { $0.id == replyAnchorID && $0.serverID == page[index].serverID })
            else { return nil }
            return index - 1
        }
        let candidates = (promptBeforeReply ?? firstOverlap).map { Array(page[$0...]) } ?? page
        var cursor = 0
        if let promptBeforeReply,
           let replyIndex = current.firstIndex(where: { $0.serverID == page[promptBeforeReply + 1].serverID }) {
            // Do not match the same words against an unrelated old local row.
            cursor = (current[..<replyIndex].lastIndex { $0.serverID != nil }).map { $0 + 1 } ?? 0
        }
        var matched = false
        for (index, row) in candidates.enumerated() {
            guard let sid = row.serverID else { continue }
            if let i = result.firstIndex(where: { $0.serverID == sid }) {
                // A reordered/stale page must not move existing rows.
                guard !matched || i >= cursor else { return current }
                cursor = i + 1
                matched = true
                continue
            }
            guard matched || durable.isEmpty || (index == 0 && promptBeforeReply != nil)
                    || (lastDurableTime.flatMap { date in row.sentAt.map { $0 > date } } == true) else { continue }
            if streamingID != nil && !row.isUser { continue }
            let liveEdge = streamingID.flatMap { id in result.firstIndex { $0.id == id } } ?? result.count
            let nextAnchor = candidates.dropFirst(index + 1).compactMap { next -> Int? in
                if let i = result.firstIndex(where: { $0.serverID == next.serverID && $0.serverID != nil }) { return i }
                // A just-finished reply may not yet have its durable ID.
                // Use a unique content match as the insertion anchor so a
                // missing desktop prompt lands BEFORE that reply, not after it.
                guard streamingID == nil || next.isUser, cursor < liveEdge else { return nil }
                let hits = (cursor..<liveEdge).filter { i in
                    result[i].serverID == nil && result[i].request == nil && sameContent(result[i], next)
                }
                return hits.count == 1 ? hits[0] : nil
            }.first
            let end = max(cursor, min(nextAnchor ?? liveEdge, liveEdge))
            // Echo reconciliation uses the same content/attachment policy as
            // full hydration, but only in the unmatched ordered tail.
            if cursor < end, let i = (cursor..<end).first(where: {
                result[$0].serverID == nil && result[$0].request == nil && result[$0].id != streamingID
                    && sameContent(result[$0], row)
            }) {
                var local = result[i]
                local.serverID = sid
                local.sentAt = row.sentAt ?? local.sentAt
                local.text = row.text
                local.attachments = reconcile(local.attachments, row.attachments)
                if let notice = row.notice { local.notice = notice }
                if let completion = row.completion { local.completion = completion }
                result[i] = local
                cursor = i + 1
            } else {
                // Keep an active assistant row last; a desktop prompt belongs
                // before it, even when the stream has already painted words.
                result.insert(row, at: end)
                cursor = end + 1
            }
            matched = true
        }
        return result
    }

    /// Where a row that arrives while a reply is awaited goes. The
    /// reply's empty placeholder (the typing dots) is always the last row,
    /// so a notice, a question or a progress line lands above it; left
    /// below, the dots would sit in the middle of the thread.
    static func appending(_ message: ChatMessage, to list: [ChatMessage], streamingID: UUID?) -> Int {
        guard let streamingID, message.id != streamingID,
              let last = list.last, last.id == streamingID, last.text.isEmpty, last.request == nil,
              last.completion == nil, last.notice == nil else { return list.count }
        return list.count - 1
    }

    /// Inserts a row and keeps the reply's empty typing placeholder at the
    /// live edge. A row that arrives while the reply is awaited goes above
    /// the dots; if something has already been appended below them (a stale
    /// insert, a row added by another path), the dots move back to the end
    /// and the new row goes just ahead of where they were. A placeholder
    /// that already holds words is part of the thread and is not moved.
    static func insert(_ message: ChatMessage, into list: [ChatMessage], streamingID: UUID?) -> [ChatMessage] {
        guard let streamingID, message.id != streamingID,
              let index = list.firstIndex(where: { $0.id == streamingID }),
              isEmptyPlaceholder(list[index]) else {
            return list + [message]
        }
        if index == list.count - 1 { return inserting(message, into: list, at: index) }
        var copy = list
        let placeholder = copy.remove(at: index)
        copy.insert(message, at: min(index, copy.count))
        copy.append(placeholder)
        return copy
    }

    /// Puts an empty typing placeholder last, leaving everything else in
    /// order. A placeholder with words is left alone: it is the reply's
    /// visible text, and a later outgoing message must follow it.
    static func atLiveEdge(_ list: [ChatMessage], streamingID: UUID?) -> [ChatMessage] {
        guard let streamingID,
              let index = list.firstIndex(where: { $0.id == streamingID }),
              isEmptyPlaceholder(list[index]), index != list.count - 1 else { return list }
        var copy = list
        let placeholder = copy.remove(at: index)
        copy.append(placeholder)
        return copy
    }

    private static func isEmptyPlaceholder(_ message: ChatMessage) -> Bool {
        !message.isUser && message.text.isEmpty && message.request == nil
            && message.completion == nil && message.notice == nil
    }

    private static func inserting(_ message: ChatMessage, into list: [ChatMessage], at index: Int) -> [ChatMessage] {
        var copy = list
        copy.insert(message, at: index)
        return copy
    }

    /// Nothing visible would change: the reload may be skipped, so the
    /// list is not touched at all.
    static func isUnchanged(_ a: [ChatMessage], _ b: [ChatMessage]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { x, y in
            x.id == y.id && x.text == y.text && x.serverID == y.serverID && x.sentAt == y.sentAt
                && x.completion == y.completion && x.request == y.request && x.notice == y.notice
                && x.attachments == y.attachments && x.delivery == y.delivery
        }
    }

    /// What the host stored for a message and what the phone showed for it
    /// are one message when the words and the attachment list agree. Equal
    /// captions under different pictures are not the same message.
    private static func sameContent(_ a: ChatMessage, _ b: ChatMessage) -> Bool {
        // A queued or ambiguous local prompt is not a host message just
        // because another device happened to send the same words.
        guard a.isUser == b.isUser, a.delivery?.isPending != true, b.delivery?.isPending != true else { return false }
        // A failure shown live and the same failure stored by the host are one line,
        // whatever words each used; a line and a reply never are.
        if let x = a.notice, let y = b.notice { return x.kind == y.kind }
        if (a.notice == nil) != (b.notice == nil) { return false }
        if let x = a.completion, let y = b.completion {
            if let p = x.delegationID, let q = y.delegationID { return p == q }
            return x.report == y.report
        }
        if (a.completion == nil) != (b.completion == nil) { return false }
        guard a.text.trimmingCharacters(in: .whitespacesAndNewlines)
                == b.text.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        return a.attachments.isEmpty && b.attachments.isEmpty
            || sameAttachments(a.attachments, b.attachments)
    }

    private static func sameAttachments(_ a: [MessageAttachment], _ b: [MessageAttachment]) -> Bool {
        guard a.count == b.count else { return false }
        return zip(a, b).allSatisfy { sameAttachment($0, $1) }
    }

    private static func sameAttachment(_ a: MessageAttachment, _ b: MessageAttachment) -> Bool {
        guard a.kind == b.kind else { return false }
        if !a.path.isEmpty && !b.path.isEmpty {
            guard a.path == b.path else { return false }
        } else if a.path != b.path {
            // One side has no path yet (a picture just sent): the name and
            // the inlined content still have to agree.
            guard a.name == b.name else { return false }
        }
        if let x = a.content, let y = b.content, x != y { return false }
        return true
    }

    /// The phone's attachments with the host's durable paths and inlined
    /// contents adopted where they describe the same file. A picture this
    /// phone sent keeps its memory key and its bytes; a file the phone has
    /// only as a name gains the host's path; a file only the phone has stays.
    private static func reconcile(_ local: [MessageAttachment],
                                  _ host: [MessageAttachment]) -> [MessageAttachment] {
        guard !host.isEmpty else { return local }
        var result: [MessageAttachment] = []
        var used = Set<Int>()
        for incoming in host {
            if let pair = local.enumerated().first(where: { index, candidate in
                !used.contains(index) && sameAttachment(candidate, incoming)
            }) {
                let index = pair.offset
                used.insert(index)
                result.append(mergeAttachment(local[index], incoming))
            } else {
                result.append(incoming)
            }
        }
        for (index, attachment) in local.enumerated() where !used.contains(index) {
            result.append(attachment)
        }
        return result
    }

    private static func mergeAttachment(_ local: MessageAttachment,
                                        _ host: MessageAttachment) -> MessageAttachment {
        var merged = local
        if !host.path.isEmpty { merged.path = host.path }
        if local.content == nil { merged.content = host.content }
        if local.tokens == nil { merged.tokens = host.tokens }
        if local.name.isEmpty || (local.path.isEmpty && local.name == "Image") {
            merged.name = host.name
        }
        // id, kind, isPaste and memoryKey stay with the phone's copy.
        return merged
    }
}

/// What a `session.resume` refusal means. The host says 4007 for both a
/// session it is still swapping in and one it does not have, and 4001
/// for a runtime it no longer holds, so a refusal is retried for a short
/// window before the remembered chat is given up.
enum ResumeRefusal {
    static let patience = 3

    enum Verdict: Equatable { case retry, giveUp, notARefusal }

    static func verdict(code: Int, misses: Int) -> Verdict {
        switch code {
        case 4001, 4007, 4009: return misses + 1 < patience ? .retry : (code == 4009 ? .retry : .giveUp)
        default: return .notARefusal
        }
    }
}

/// What the conversation window knows about getting its history.
enum AttachStatus: Equatable {
    case connecting
    case ready
    case failed
}

/// What the last read of the host's chat list came to.
enum SessionsStatus: Equatable {
    case idle
    case loading
    case loaded
    case failed(String)
}
