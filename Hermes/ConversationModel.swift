import Foundation

// MARK: - Segment identity

/// Where a streamed frame sits in the host's reply: the turn, the segment
/// of that turn (a new one begins after each round of tool calls) and the
/// UTF-16 offset inside the segment. The host stamps `message.delta` and
/// `message.interim` with these (tui_gateway/stream_segments.py), because
/// the same frame can arrive twice (a reconnect replay, a superseded
/// attempt re-streaming a segment it already sent) and a client that can
/// only append paints the copy beside the original.
///
/// This follows the host desktop client's `segment-identity.ts`, which is
/// the host's own reference reader of the stream.
struct SegmentStamp: Equatable {
    let turnID: String
    let segment: Int
    let offset: Int?

    /// The stamp a delta or interim payload carries, or nil for a host
    /// that does not stamp (frames then pass through unchanged).
    init?(_ payload: [String: Any]) {
        guard let turn = payload["turn_id"] as? String, !turn.isEmpty,
              let segment = Self.count(payload["segment"]) else { return nil }
        turnID = turn
        self.segment = segment
        offset = Self.count(payload["offset"])
    }

    private static func count(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard double >= 0, double == double.rounded(), double < 1e12 else { return nil }
        return Int(double)
    }
}

/// How far a turn's reply has been applied, so a re-sent chunk or seal is
/// an upsert of what is already on screen.
struct SegmentCursor: Equatable {
    var turnID: String
    /// The segment deltas currently extend.
    var segment: Int
    /// UTF-16 units of `segment` already applied.
    var end: Int

    /// The part of a stamped delta not applied yet (empty for a re-send).
    /// `crossed` is true when the delta belongs to a later segment than
    /// the cursor's: the seal in between never arrived.
    static func admit(delta text: String, stamp: SegmentStamp, to cursor: SegmentCursor?)
        -> (cursor: SegmentCursor, text: String, crossed: Bool) {
        let offset = stamp.offset ?? 0
        let end = offset + text.utf16.count
        guard let cursor, cursor.turnID == stamp.turnID, stamp.segment <= cursor.segment else {
            let crossed = cursor.map { $0.turnID == stamp.turnID && stamp.segment > $0.segment } ?? false
            return (SegmentCursor(turnID: stamp.turnID, segment: stamp.segment, end: end), text, crossed)
        }
        if stamp.segment < cursor.segment || end <= cursor.end {
            return (cursor, "", false)
        }
        // An overlap keeps only the unseen tail; a gap (frames lost) applies whole.
        var next = cursor
        next.end = end
        let skip = max(0, cursor.end - offset)
        let tail = skip == 0 ? text : String(decoding: Array(text.utf16.dropFirst(skip)), as: UTF16.self)
        return (next, tail, false)
    }

    /// Whether a stamped seal closes a segment not sealed yet, and the
    /// cursor after it.
    static func admit(seal stamp: SegmentStamp, to cursor: SegmentCursor?) -> (cursor: SegmentCursor, fresh: Bool) {
        if let cursor, cursor.turnID == stamp.turnID, stamp.segment < cursor.segment {
            return (cursor, false)
        }
        return (SegmentCursor(turnID: stamp.turnID, segment: stamp.segment + 1, end: 0), true)
    }
}

// MARK: - A turn, segment by segment

/// What one turn has put in front of him so far, and the rules that keep
/// a reply on screen once: stamped frames are admitted by identity, a
/// sealed segment is either a remark for Activity or a message of its own,
/// and a final that repeats a segment already shown paints nothing new.
/// Pure: the chat model carries out what it decides.
struct TurnLedger {
    /// The turn the host opened (its `message.start` carries the id).
    private(set) var turnID: String?
    private(set) var cursor: SegmentCursor?
    /// Out-of-order chunks are not part of the visible prefix until every preceding unit arrives.
    private var waiting: [Int: [Int: String]] = [:]
    struct Remark: Equatable {
        let id = UUID()
        let text: String
    }
    private(set) var remarks: [Remark] = []
    private(set) var promotedRemarkID: UUID?
    /// Answer words that arrived as deltas. They stay in the bubble until
    /// the host's final text replaces them; sealed segments are progress.
    private(set) var answer = ""
    private var lastSealed = ""
    private(set) var deliveryOrigin: SilenceProjection.Origin = .unknown

    mutating func markInteractive() { deliveryOrigin = .interactive }

    func preview(_ raw: String) -> String {
        SilenceProjection.preview(raw, origin: deliveryOrigin)
    }

    enum Seal: Equatable {
        case ignore
        case remark(String)
    }

    enum Final: Equatable {
        case show(String)
        case promote(String)
        case nothing
    }

    /// Notes the turn a `message.start` opens.
    mutating func begin(_ payload: [String: Any]) {
        if let turn = payload["turn_id"] as? String, !turn.isEmpty { turnID = turn }
        let origin = SilenceProjection.origin(from: payload)
        if origin != .unknown { deliveryOrigin = origin }
    }

    /// A `message.start` for the turn already running: a replay, not a new turn.
    func isReplayedStart(_ payload: [String: Any]) -> Bool {
        guard let turnID, let turn = payload["turn_id"] as? String else { return false }
        return turn == turnID
    }

    /// A delta, by identity: the words still to apply, nil for a re-send
    /// (or for a frame of some other turn). `crossed` says the stream moved
    /// on to a new segment without a seal; `closed` is then what became of
    /// the words of the segment that ended (progress, so a remark).
    mutating func admit(delta payload: [String: Any], text: String) -> (text: String, crossed: Bool, closed: Seal)? {
        guard let stamp = SegmentStamp(payload), let offset = stamp.offset else {
            // An unstamped frame (an older host): its words are the reply.
            answer += text
            return (text, false, .ignore)
        }
        if let turnID, stamp.turnID != turnID { return nil }
        if let cursor, stamp.segment < cursor.segment { return nil }
        let prefixEnd = cursor?.segment == stamp.segment ? cursor?.end ?? 0 : 0
        if offset > prefixEnd {
            // Prefer a longer replay at the same offset. A whole seal or the terminal
            // answer will repair offsets whose missing prefix never arrives.
            if waiting[stamp.segment]?[offset]?.utf16.count ?? 0 < text.utf16.count {
                waiting[stamp.segment, default: [:]][offset] = text
            }
            return nil
        }
        let result = SegmentCursor.admit(delta: text, stamp: stamp, to: cursor)
        cursor = result.cursor
        var admitted = result.text
        if var queued = waiting.removeValue(forKey: stamp.segment) {
            for start in queued.keys.sorted() where start <= (cursor?.end ?? 0) {
                guard let chunk = queued.removeValue(forKey: start),
                      let next = SegmentStamp(["turn_id": stamp.turnID, "segment": stamp.segment, "offset": start]) else { continue }
                let update = SegmentCursor.admit(delta: chunk, stamp: next, to: cursor)
                cursor = update.cursor
                admitted += update.text
            }
            if !queued.isEmpty { waiting[stamp.segment] = queued }
        }
        guard !admitted.isEmpty else { return nil }
        // The words before the crossing were progress; what is admitted now
        // belongs to the segment that began.
        let closed = result.crossed ? close(with: answer) : .ignore
        answer += admitted
        return (admitted, result.crossed, closed)
    }

    /// A seal is a progress boundary, whatever its shape: it describes the
    /// work, not the answer. Its text goes to Activity; the answer's own
    /// deltas stay in the bubble until the terminal frame replaces them.
    mutating func seal(_ payload: [String: Any], live: String, hostText: String?, alreadyStreamed: Bool) -> Seal {
        if let stamp = SegmentStamp(payload) {
            if let turnID, stamp.turnID != turnID { return .ignore }
            let result = SegmentCursor.admit(seal: stamp, to: cursor)
            if !result.fresh { return .ignore }
            cursor = result.cursor
            waiting = waiting.filter { $0.key > stamp.segment }
        }
        let streamed = ChatText.trimmed(live)
        return close(with: !streamed.isEmpty ? streamed : (alreadyStreamed ? "" : hostText ?? ""))
    }

    /// The host said the model is writing a tool call (`tool.generating`):
    /// the words it spoke before that are a remark about the work, not the
    /// answer, and the seal that follows adds nothing new.
    mutating func sealImplied(live: String) -> Seal {
        let streamed = ChatText.trimmed(live)
        return close(with: streamed.isEmpty ? answer : streamed)
    }

    /// Ends the segment: its words are progress, never the answer.
    private mutating func close(with words: String) -> Seal {
        answer = ""
        let body = ChatText.trimmed(words)
        guard !body.isEmpty, body != lastSealed else { return .ignore }
        lastSealed = body
        remarks.append(Remark(text: body))
        return .remark(body)
    }

    /// The final text. Equal words alone never say a final is a sentence
    /// already delivered: only the host's own terminal flag does
    /// (`response_reused`, `response_previewed`). Then the remark that held
    /// those words moves back into the conversation instead of the answer
    /// appearing twice; without the flag the two are separate sentences.
    /// With no final text, the words streamed as the answer stand, whatever
    /// the ending (an interrupted reply keeps what was said).
    mutating func resolve(final: String, live: String, redelivered: Bool = false) -> Final {
        let canonical = ChatText.trimmed(final)
        if !canonical.isEmpty {
            guard let visible = SilenceProjection.final(canonical, origin: deliveryOrigin) else { return .nothing }
            if redelivered, let index = remarks.lastIndex(where: { $0.text == canonical }) {
                promotedRemarkID = remarks[index].id
                return .promote(visible)
            }
            return .show(visible)
        }
        let words = answer.isEmpty ? live : answer
        guard let visible = SilenceProjection.final(words, origin: deliveryOrigin) else { return .nothing }
        return .show(visible)
    }
}


// MARK: - What a stored row is

/// A line the host wrote into the transcript for itself: a turn that did
/// not finish, a message it would not process. Nobody typed it and the
/// model did not say it, so it is a quiet line in the thread, not a bubble.
struct ChatNotice: Codable, Equatable {
    /// `failedTurn` is the host closing a turn that ended without a reply,
    /// `refused` a message the provider would not take, `sessionError` a
    /// failure outside any turn (the host stores nothing for it).
    enum Kind: String, Codable { case failedTurn, refused, sessionError }
    var kind: Kind
    /// What a Retry sends again: the prompt as he wrote it. Nil when
    /// sending it again is not the right offer (the turn may already have
    /// changed things, or what it carried cannot come back).
    var retry: String?
    /// What a client can honestly say about whether a failed turn did any
    /// work. The host decides the same way from the transcript: a tool row
    /// or an assistant turn carrying tool calls means work ran. A record
    /// with no tool in it, and no tool event seen live, is the only case
    /// where resending the same prompt cannot repeat work.
    enum RetrySafety: Equatable {
        case safe
        case unsafe
    }

    static func retrySafety(sawToolEvent: Bool,
                           hasActivityRecord: Bool,
                           hasNonNoteStep: Bool) -> RetrySafety {
        guard !sawToolEvent, hasActivityRecord, !hasNonNoteStep else { return .unsafe }
        return .safe
    }

    /// What went wrong in the provider's or the tool's own words, when the
    /// host said (`display_metadata.error`, or `error` on the closing
    /// frame). Secondary: the line above it says what became of the turn.
    var detail: String? = nil

    /// The host's boundary sentences, which a live failure borrows so that
    /// the line on screen reads the same as the row the host stores for it:
    /// plain when nothing had run, with the warning when something had.
    static let notProcessed = "Your request was not processed. Send it again if you still want me to carry it out."
    static let incomplete = "This turn did not complete. Some actions may already have run; verify their effects before resending."
    static func boundaryCopy(workRan: Bool) -> String { workRan ? incomplete : notProcessed }

    /// The failure's cause, ready for a quiet second line: one run of words,
    /// not a stack trace.
    static func cleanedDetail(_ raw: String?, avoiding headline: String) -> String? {
        guard let raw else { return nil }
        let words = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !words.isEmpty, words != headline, !headline.contains(words) else { return nil }
        return words.count <= 400 ? words : String(words.prefix(400)).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// The host's own invitation to resend; the Retry button takes its place.
    static let resendInvitation = "Send it again"

    /// The words shown for `text`: with a Retry button, the sentence before
    /// the invitation, so the button is not a second way of saying it.
    static func headline(_ text: String, offeringRetry: Bool) -> String {
        guard offeringRetry, let found = text.range(of: resendInvitation) else { return text }
        let head = text[..<found.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        return head.isEmpty ? text : head
    }
}

/// The host's stored rows hold more than the conversation: the model's own
/// copy of a turn (a `/skill` expanded into its whole body, routing notes,
/// warnings), rows the host wrote for itself (a failed turn, a model
/// switch) and wakes nobody typed. Which of them is his own words is decided
/// by the structured `display_kind` the host stamps, never by what the text
/// says. The few text markers below are for the REST transcript, which unlike
/// a resumed session is not projected by the host; the host's desktop client
/// carries the same fallbacks (`hydration.ts`, `skill-scaffold.ts`).
enum HostRow {
    /// The only kinds a user-role row can carry when it is his own words: a
    /// slash command as he typed it, a steer sent mid-turn, and a message the
    /// provider refused (kept so he still sees what he sent). Any other kind
    /// was written by the host, so a kind added later is never shown as his.
    static let hisKinds: Set<String> = ["skill_invocation", "steer", "content_refused"]
    static let failedTurnKind = "failed_turn"
    static let refusedKind = "content_refused"

    /// The host's boundary notices, for a row stored before it typed them.
    private static let failedTurnNotices: Set<String> = [
        ChatNotice.notProcessed, ChatNotice.incomplete,
        "An automated delivery was interrupted and was not run again. Some actions may already have run; verify their effects."]

    /// The cause the host kept on a failed turn's closing row.
    static func failureDetail(_ row: [String: Any], headline: String) -> String? {
        ChatNotice.cleanedDetail(metadata(row)["error"] as? String, avoiding: headline)
    }

    /// `display_metadata` as a dictionary: an older host sends it as JSON text.
    static func metadata(_ row: [String: Any]) -> [String: Any] {
        if let dictionary = row["display_metadata"] as? [String: Any] { return dictionary }
        if let text = row["display_metadata"] as? String, let data = text.data(using: .utf8),
           let dictionary = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] { return dictionary }
        return [:]
    }

    /// Rows that are never painted: scaffolding for the model, a copy the host
    /// keeps only to undo a compaction, and the wake a finished background
    /// process leaves in a host that did not yet mark it hidden.
    static func isHidden(_ row: [String: Any], text: String) -> Bool {
        if (row["display_kind"] as? String) == "hidden" { return true }
        if (metadata(row)["model_only"] as? Bool) == true { return true }
        if (row["role"] as? String) == "user",
           text.trimmingCharacters(in: .whitespacesAndNewlines).range(
            of: #"^\[Background process \S+ heartbeat #\d+ "#, options: .regularExpression) != nil { return true }
        return false
    }

    /// Whether the row is the host closing a turn that ended without a reply.
    static func isFailedTurn(_ row: [String: Any], text: String) -> Bool {
        guard (row["role"] as? String) == "assistant" else { return false }
        if (row["display_kind"] as? String) == failedTurnKind { return true }
        return row["display_kind"] == nil && failedTurnNotices.contains(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The notice the host keeps beside a message it refused, if it sent one.
    static func refusalNotice(_ row: [String: Any]) -> String? {
        guard (row["role"] as? String) == "user", (row["display_kind"] as? String) == refusedKind else { return nil }
        let refused = metadata(row)["content_refused"] as? [String: Any]
        let text = (refused?["notice"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? "This message could not be processed." : text
    }

    /// What he wrote in a user row: the model's wrapping taken off. The
    /// `[Triggering message id: …]` routing note a Discord turn carries, a
    /// `/skill` expanded into its body, and the warnings section the host adds.
    static func hisWords(_ raw: String) -> String {
        var text = raw
        if let note = text.range(of: #"(^|\n)\[Triggering message id: `[^`\n]*` — use as `message_id` for reply/react/pin via the discord tools\.\]\n*"#,
                                 options: .regularExpression) {
            let keep = text[note].hasPrefix("\n") ? "\n" : ""
            text.replaceSubrange(note, with: keep)
        }
        if let invocation = SkillScaffold.invocation(in: text) { return invocation }
        if !text.contains("--- Attached Context ---"),
           let warnings = text.range(of: #"(?:^|\n)--- Context Warnings ---[\s\S]*$"#, options: .regularExpression) {
            text.removeSubrange(warnings)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// What a Retry sends for a prompt: his words, with a reference to each
    /// file or paste that went with them, in the host's own shape. Nil when
    /// the prompt carried a picture (it cannot be re-sent from a reference) or
    /// a file with no known path, or when it had nothing to send.
    static func retryText(for prompt: ChatMessage) -> String? {
        var refs: [String] = []
        for item in prompt.attachments {
            guard item.kind != .image, !item.path.isEmpty else { return nil }
            refs.append("@\(item.kind == .folder ? "folder" : "file"):\(reference(item.path))")
        }
        let text = ([refs.joined(separator: "\n\n"), prompt.text]).filter { !$0.isEmpty }.joined(separator: "\n\n")
        return text.isEmpty ? nil : text
    }

    private static func reference(_ path: String) -> String {
        guard path.contains(where: { $0.isWhitespace || "\"'`".contains($0) }) else { return path }
        if !path.contains("`") { return "`\(path)`" }
        if !path.contains("\"") { return "\"\(path)\"" }
        return path.contains("'") ? path : "'\(path)'"
    }
}

/// A `/skill` turn is stored expanded: the whole skill body is the model's
/// copy, and what he typed is the invocation (`/work fix the leak`). The host
/// projects it for a resumed session; the REST transcript does not, so the
/// same reading is done here. The markers mirror the host's own, byte for byte
/// (`session_rules/turns.py`).
enum SkillScaffold {
    private static let invocationPrefix = "[IMPORTANT: The user has invoked the "
    private static let singleMarker = "The full skill content is loaded below.]"
    private static let singleInstruction = "The user has provided the following instruction alongside the skill invocation: "
    private static let runtimeNote = "\n\n[Runtime note:"
    private static let bundleMarker = " skill bundle,"
    private static let bundleInstruction = "\nUser instruction: "
    private static let bundleSkillBlock = "\n\n[Loaded as part of the "
    private static let excerptJoint = "\u{1E}"
    private static let directoryNoteEnd = "then run them with the terminal tool using the absolute path."
    private static let trailingBlocks: [(start: String, end: String)] = [
        ("[Skill config (", "\n]"), ("[Skill setup note: ", "]\n\n"),
        ("[This skill has supporting files", "/scripts/foo.js`).")]

    /// `/work fix the leak`, a bare `/work`, or the words typed after an
    /// auto-loaded skill; nil when `text` is ordinary prose.
    static func invocation(in text: String) -> String? {
        if let header = text.range(of: #"^\[IMPORTANT: The "([^"]*)" skill is auto-loaded\. Follow its instructions for this session\.\]"#,
                                   options: .regularExpression) {
            let name = text[header].dropFirst("[IMPORTANT: The \"".count).prefix { $0 != "\"" }
            let typed = autoLoadedWords(text)
            if !typed.isEmpty { return collapsed(typed) }
            return name.isEmpty ? nil : "/\(name)"
        }
        guard text.hasPrefix(invocationPrefix) else { return nil }
        let afterPrefix = text.dropFirst(invocationPrefix.count)
        guard afterPrefix.first == "\"", let close = afterPrefix.dropFirst().firstIndex(of: "\"") else { return nil }
        let name = afterPrefix[afterPrefix.index(after: afterPrefix.startIndex)..<close]
            .trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return nil }
        let label = name.hasPrefix("/") ? name : "/\(name)"
        let instruction: String
        if text.contains(bundleMarker) {
            instruction = between(text, bundleInstruction, bundleSkillBlock, fromEnd: false)
        } else if text.contains(singleMarker) {
            instruction = between(text, singleInstruction, runtimeNote, fromEnd: true)
        } else { instruction = "" }
        let words = collapsed(instruction.components(separatedBy: excerptJoint).first ?? "")
        return words.isEmpty ? label : "\(label) \(words)"
    }

    /// The text after the last payload's closing footer: what he typed.
    private static func autoLoadedWords(_ text: String) -> String {
        guard let footer = text.range(of: directoryNoteEnd, options: .backwards) else { return "" }
        var tail = String(text[footer.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        while let block = trailingBlocks.first(where: { tail.hasPrefix($0.start) }) {
            guard let end = tail.range(of: block.end) else { return "" }
            tail = String(tail[end.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return tail
    }

    private static func between(_ text: String, _ marker: String, _ end: String, fromEnd: Bool) -> String {
        guard let found = text.range(of: marker, options: fromEnd ? .backwards : []) else { return "" }
        let tail = text[found.upperBound...]
        let stop = tail.range(of: end)?.lowerBound ?? tail.endIndex
        return tail[..<stop].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func collapsed(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

// MARK: - Host delivery projection

/// A delivery sentinel is a control instruction, not conversational content.
/// The gateway's interactive and autonomous lanes have different boundary
/// semantics. Unknown legacy/background origins use the autonomous boundary
/// rule; only a positively identified interactive turn streams before sealing.
enum SilenceProjection {
    enum Origin: Equatable { case interactive, autonomous, unknown }

    private static let markers = [
        "[SILENT]", "SILENT", "NO_REPLY", "NO REPLY",
        "[静默]", "静默", "[沉默]", "沉默", "[审核]", "审核"
    ]
    private static let bracketed = markers.filter { $0.hasPrefix("[") }

    static func origin(from payload: [String: Any]) -> Origin {
        let kind = payload["display_kind"] as? String
        if let kind, ["internal_notification", "process_complete", "async_delegation_complete", "hidden"].contains(kind) {
            return .autonomous
        }
        if let expected = (payload["reply_expected"] as? Bool) ?? (HostRow.metadata(payload)["reply_expected"] as? Bool) {
            return expected ? .interactive : .autonomous
        }
        return .unknown
    }

    private static func normalized(_ raw: String) -> String {
        let scalars = raw.unicodeScalars.filter { $0.properties.generalCategory != .format }
        return String(String.UnicodeScalarView(scalars))
            .precomposedStringWithCompatibilityMapping.uppercased()
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .replacingOccurrences(of: "[ ", with: "[")
            .replacingOccurrences(of: " ]", with: "]")
    }

    private static func edgePunctuation(_ c: Character) -> Bool {
        c != "[" && c != "]" && (c == "\u{0060}" || c.unicodeScalars.allSatisfy {
            CharacterSet.punctuationCharacters.contains($0)
        })
    }

    private static func canonical(_ raw: String) -> String {
        var value = normalized(raw)
        while let first = value.first, edgePunctuation(first) { value.removeFirst() }
        while let last = value.last, edgePunctuation(last) { value.removeLast() }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The whole value may be a Markdown code fence or an inline code span.
    private static func unwrapped(_ raw: String) -> String {
        let tick = "\u{0060}"
        let fence = String(repeating: tick, count: 3)
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix(fence), value.hasSuffix(fence), value.count >= 6 {
            value = String(value.dropFirst(3).dropLast(3))
            if let newline = value.firstIndex(where: \.isNewline) {
                value = String(value[value.index(after: newline)...])
            }
        }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func oneEditOrSwap(_ value: String) -> Bool {
        let a = Array(value), b = Array("SILENT")
        guard abs(a.count - b.count) <= 1 else { return false }
        if a.count == b.count {
            let differences = a.indices.filter { a[$0] != b[$0] }
            if differences.count <= 1 { return true }
            guard differences.count == 2, differences[1] == differences[0] + 1 else { return false }
            return a[differences[0]] == b[differences[1]] && a[differences[1]] == b[differences[0]]
        }
        let longer = a.count > b.count ? a : b
        let shorter = a.count > b.count ? b : a
        return longer.indices.contains { i in
            var candidate = longer
            candidate.remove(at: i)
            return candidate == shorter
        }
    }

    private static func damagedMarker(_ value: String) -> Bool {
        guard value.hasPrefix("[") else { return false }
        let closed = value.hasSuffix("]")
        let body = String(value.dropFirst().dropLast(closed ? 1 : 0))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.contains(where: { $0.isWhitespace || $0 == "[" || $0 == "]" }) else { return false }
        return (!closed && "SILENT".hasPrefix(body)) || oneEditOrSwap(body)
    }

    private static func marker(_ raw: String) -> Bool {
        guard raw.count <= 64 else { return false }
        let value = canonical(unwrapped(raw))
        return markers.contains(value) || damagedMarker(value)
    }

    private static func partial(_ raw: String) -> Bool {
        guard raw.count <= 64 else { return false }
        let value = canonical(raw)
        return !value.isEmpty && (markers.contains(where: { $0.hasPrefix(value) }) || damagedMarker(value))
    }

    private static func lines(_ raw: String) -> [String] {
        raw.split(whereSeparator: \.isNewline).map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private static func opensWithBracketedMarker(_ raw: String) -> Bool {
        var value = normalized(raw)
        let wrappers: Set<Character> = ["\u{0060}", "*", "_"]
        while let first = value.first, wrappers.contains(first) { value.removeFirst() }
        return bracketed.contains { token in
            guard value.hasPrefix(token) else { return false }
            var tail = String(value.dropFirst(token.count))
            while let first = tail.first, wrappers.contains(first) { tail.removeFirst() }
            // A Markdown link label is not a delivery instruction.
            return !tail.isEmpty && !tail.hasPrefix("(")
        }
    }

    /// Nil means suppress delivery, even if earlier deltas contained words.
    /// For an interactive response a closing control line is removed without
    /// dropping the preceding answer. In an autonomous or unclassified turn
    /// a first/last control line vetoes delivery of the entire response.
    static func final(_ raw: String, origin: Origin = .unknown) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !marker(text) else { return nil }
        if opensWithBracketedMarker(text) { return nil }
        if origin != .interactive {
            let nonempty = lines(text)
            if let first = nonempty.first, marker(first) { return nil }
            if let last = nonempty.last, marker(last) { return nil }
            return text
        }
        while let last = text.lastIndex(where: \.isNewline),
              marker(String(text[text.index(after: last)...])) {
            text = String(text[..<last]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text.isEmpty || marker(text) ? nil : text
    }

    /// Unknown origins are held until the delivery verdict. For normal
    /// interactive streaming, withhold a marker-sized prefix or last line
    /// while it might still resolve to a control token; ordinary prose is
    /// released immediately when it diverges.
    static func preview(_ raw: String, origin: Origin) -> String {
        guard origin == .interactive else { return "" }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if partial(trimmed) || marker(trimmed) || opensWithBracketedMarker(trimmed) { return "" }
        if let last = trimmed.lastIndex(where: \.isNewline) {
            let tail = String(trimmed[trimmed.index(after: last)...])
            if partial(tail) || marker(tail) {
                return final(String(trimmed[..<last]), origin: .interactive) ?? ""
            }
        }
        // Completed control lines remain withheld. Preserve normal stream
        // whitespace while there is no control instruction to remove.
        guard let visible = final(raw, origin: .interactive) else { return "" }
        return visible == trimmed ? raw : visible
    }
}
