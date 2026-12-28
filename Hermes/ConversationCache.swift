import Foundation
import CryptoKit

/// Where a reader had got to in a conversation: the top visible row and
/// how far down the screen it sat, so the same row goes back to the same place.
struct ReadingPosition: Codable, Equatable {
    var rowID: UUID
    var fraction: Double
}

/// What the phone keeps of one conversation: the rows, where the reader
/// was, and the half-written message.
struct CachedConversation: Codable {
    var messages: [ChatMessage]
    var reading: ReadingPosition?
    var draft: String?
    var savedAt: Date
}

private extension ChatMessage {
    /// No words, no card, no question, no source: nothing a bubble could show.
    var hasNothingToShow: Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && attachments.isEmpty && request == nil && completion == nil && idea == nil && sources.isEmpty
    }
}

/// The file owner is separate from the host's session identifier. Switching
/// away and back to an address must never relabel another account's cache.
struct ConversationOwner: Codable, Equatable {
    let address: String
    let username: String
    let installID: String?

    init(_ server: StoredHermesServer) {
        address = server.address
        username = server.username
        installID = server.installID
    }

    // Explicit, length-prefixed components avoid delimiter collisions.
    var namespace: String {
        func field(_ value: String) -> String { "\(value.utf8.count):\(value)" }
        return field(address) + field(username) + (installID.map { "1" + field($0) } ?? "0")
    }
}

/// The local send state is evidence, not a guess based on a matching transcript.
enum OutgoingDelivery: String, Codable, Equatable {
    case waiting, sending, unconfirmed, accepted
    var label: String {
        switch self {
        case .waiting: return "Waiting to send"
        case .sending: return "Sending…"
        case .unconfirmed: return "Delivery unconfirmed · check Hermes"
        case .accepted: return "Accepted by Hermes"
        }
    }
    // Ordinary successful sends have no delivery caption. While a message
    // is in flight, the existing chat activity already conveys progress.
    // Keep an actionable offline queue and uncertain delivery visible.
    var bubbleNotice: String? {
        switch self {
        case .waiting, .unconfirmed: return label
        case .sending, .accepted: return nil
        }
    }
    var isPending: Bool { self != .accepted }
}

/// The durable target deliberately excludes passwords and transient runtime ids.
struct OutgoingTarget: Codable, Equatable {
    let server: String
    let username: String
    let installID: String?
    let profile: String
    let conversation: String

    init(server: StoredHermesServer, session: String) {
        self.server = server.address
        username = server.username
        installID = server.installID
        profile = server.profileName
        conversation = ConversationCache.id(server: server.address, profile: profile, session: session)
    }

    var sessionKey: String? {
        let prefix = server + "|" + profile + "|"
        guard conversation.hasPrefix(prefix) else { return nil }
        let key = String(conversation.dropFirst(prefix.count))
        return key.isEmpty ? nil : key
    }

    /// Missing installation identity can be recovered locally by the same
    /// configured account, but never silently promoted into a send target.
    func permitsRecovery(for current: StoredHermesServer) -> Bool {
        server == current.address && username == current.username
            && (installID == current.installID || installID == nil)
    }

    func matchesOriginalProfile(_ current: StoredHermesServer) -> Bool {
        permitsRecovery(for: current) && installID == current.installID
            && profile == current.profileName && sessionKey != nil
    }
}

/// Persist the original bytes, not just the temporary UIImage/cache identity.
struct OutgoingAttachment: Codable {
    let kind: String
    let name: String
    let data: Data

    init(_ item: ComposerAttachment) {
        switch item.kind {
        case .image: kind = "image"
        case .file: kind = "file"
        case .paste: kind = "paste"
        }
        name = item.name
        data = item.data
    }

    var attachment: ComposerAttachment? {
        let type: ComposerAttachment.Kind
        switch kind {
        case "image": type = .image
        case "file": type = .file
        case "paste": type = .paste
        default: return nil
        }
        return ComposerAttachment(kind: type, name: name, data: data, thumbnail: nil)
    }
}

struct OutgoingRecord: Codable {
    let target: OutgoingTarget
    var message: ChatMessage
    let text: String
    let attachments: [OutgoingAttachment]
    let queuedOffline: Bool
    // Optional for decoding old queues. An IdeaQuote alone cannot establish
    // whether the saved request came from a fixed catalog or generated text.
    var curatedIdeaID: String? = nil

    var requiresIdeaReview: Bool {
        guard let quote = message.idea else { return curatedIdeaID != nil }
        guard let curatedIdeaID, let curated = Idea.catalog.first(where: { $0.id == curatedIdeaID }),
              Self.sameUTF8(curated.prompt, text), Self.sameUTF8(quote.title, curated.title),
              Self.sameUTF8(quote.excerpt, curated.excerpt), Self.sameUTF8(quote.emoji, curated.emoji),
              attachments.isEmpty else { return true }
        return false
    }

    /// Swift `==` treats canonically equivalent strings (NFC/NFD) as equal. A
    /// curated request must match the catalog byte for byte.
    static func sameUTF8(_ a: String, _ b: String) -> Bool {
        Array(a.utf8) == Array(b.utf8)
    }

    /// A crash or lost response after this transition can never cause a replay.
    /// Only a definite, durably recorded waiting state is eligible.
    func canSend(to target: OutgoingTarget, explicit: Bool) -> Bool {
        self.target == target && message.delivery == .waiting
            && !requiresIdeaReview && (target.installID != nil || explicit)
    }
}

/// A small index projection of the durable JSON file. Decoder deliberately
/// skips attachment data and message content; never used as send authority.
struct OutgoingIndexEntry: Decodable {
    struct Header: Decodable {
        let id: UUID
        let isUser: Bool
        let sentAt: Date?
        let delivery: OutgoingDelivery
    }
    struct Attachment: Decodable { let name: String }
    let target: OutgoingTarget
    let message: Header
    let text: String
    let attachments: [Attachment]

    var id: UUID { message.id }
    var delivery: OutgoingDelivery { message.delivery }
    var sentAt: Date? { message.sentAt }
}

/// Metadata only: attachment bytes stay on disk until explicit export.
struct OutgoingRecoverySummary: Identifiable, Equatable {
    let id: UUID
    let target: OutgoingTarget
    let preview: String
    let sentAt: Date?
    let attachmentNames: [String]
    let delivery: OutgoingDelivery
    let isActive: Bool

    init?(_ entry: OutgoingIndexEntry, activeID: UUID?) {
        guard entry.delivery.isPending else { return nil }
        id = entry.id
        target = entry.target
        preview = String(entry.text.prefix(240))
        sentAt = entry.sentAt
        attachmentNames = entry.attachments.map(\.name)
        delivery = entry.delivery
        isActive = activeID == id
    }

    init?(_ record: OutgoingRecord, activeID: UUID?) {
        guard let state = record.message.delivery, state.isPending else { return nil }
        id = record.message.id
        target = record.target
        preview = String(record.text.prefix(240))
        sentAt = record.message.sentAt
        attachmentNames = record.attachments.map(\.name)
        delivery = state
        isActive = activeID == id
    }
}

/// The phone's copy of conversations, one file each, scoped by server,
/// profile and session so one chat can never show another's rows (the
/// same scoping Hermex's offline cache uses). It is a cache: the host
/// stays the truth, and a failed or empty sync never wipes it.
final class ConversationCache {
    static let maxMessages = 300
    static let maxConversations = 24

    private struct Stored: Codable {
        var id: String
        var conversation: CachedConversation
        var owner: ConversationOwner? = nil
    }

    let directory: URL
    private let fileManager = FileManager.default

    init(directory: URL) {
        self.directory = directory
    }

    static let shared = ConversationCache(
        directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("hermes-conversations", isDirectory: true))

    static func id(server: String, profile: String, session: String) -> String {
        server + "|" + profile + "|" + session
    }

    private func url(for id: String, owner: ConversationOwner? = nil) -> URL {
        // Keep legacy files intact in their old namespace. Never infer their
        // owner from a newly configured account, even at the same address.
        let identity = owner.map { "owner-v1:" + $0.namespace + ":" + id } ?? id
        let digest = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined().prefix(40)
        return directory.appendingPathComponent(digest + ".json")
    }

    private var lastURL: URL { directory.appendingPathComponent("last.txt") }

    /// The conversation that was on screen last, restored before any connection.
    var lastID: String? {
        get { (try? String(contentsOf: lastURL, encoding: .utf8)).flatMap { $0.isEmpty ? nil : $0 } }
        set {
            try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            guard let newValue else { try? fileManager.removeItem(at: lastURL); return }
            if newValue != lastID {
                try? Data(newValue.utf8).write(to: lastURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                Self.excludeFromBackup(directory)
            }
        }
    }

    func load(_ id: String, owner: ConversationOwner? = nil) -> CachedConversation? {
        guard let data = try? Data(contentsOf: url(for: id, owner: owner)),
              let stored = try? JSONDecoder().decode(Stored.self, from: data),
              stored.id == id, stored.owner == owner else { return nil }
        var conversation = stored.conversation
        // A copy written by an older build can hold rows with nothing in
        // them; none is brought back as an empty bubble.
        conversation.messages = Self.deliveryRows(conversation.messages).filter { !$0.isSample && !$0.hasNothingToShow }
        return conversation
    }

    /// Older caches may predate the delivery projection. Never rewrite user
    /// words or structured approval, completion, or failure cards.
    static func deliveryRows(_ messages: [ChatMessage]) -> [ChatMessage] {
        var origin: SilenceProjection.Origin = .unknown
        return messages.compactMap { row in
            if row.isUser {
                origin = .interactive
                return row
            }
            guard row.request == nil, row.completion == nil, row.notice == nil else { return row }
            let current = origin
            origin = .unknown
            guard let visible = SilenceProjection.final(row.text, origin: current) else {
                // Preserve an attachment-only row; an empty legacy text
                // bubble is separately rejected by cache hydration.
                if !row.attachments.isEmpty || row.idea != nil || !row.sources.isEmpty {
                    var copy = row
                    copy.text = ""
                    return copy
                }
                return nil
            }
            var copy = row
            copy.text = visible
            return copy
        }
    }

    /// Saves the newest rows. An empty conversation with no draft is never
    /// written over a real one: nothing to keep is not a reason to forget.
    @discardableResult
    func save(_ conversation: CachedConversation, id: String, owner: ConversationOwner? = nil) -> Bool {
        var kept = conversation
        kept.messages = Array(Self.deliveryRows(conversation.messages).filter { !$0.isSample }.suffix(Self.maxMessages))
        if kept.messages.isEmpty && (kept.draft ?? "").isEmpty { return false }
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            Self.excludeFromBackup(directory)
            let data = try JSONEncoder().encode(Stored(id: id, conversation: kept, owner: owner))
            try data.write(to: url(for: id, owner: owner), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            evict()
            return true
        } catch { return false }
    }

    static func excludeFromBackup(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    // Independent of the bounded transcript cache: unacknowledged sends must
    // survive chat eviction, a process kill and a network interruption.
    private var outboxDirectory: URL { directory.appendingPathComponent("outbox-v1", isDirectory: true) }
    private func outgoingURL(_ id: UUID) -> URL {
        outboxDirectory.appendingPathComponent(id.uuidString + ".json")
    }

    private func outgoingFiles() throws -> [URL] {
        guard fileManager.fileExists(atPath: outboxDirectory.path) else { return [] }
        let files = try fileManager.contentsOfDirectory(at: outboxDirectory, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])
            .filter { $0.pathExtension == "json" }
        guard files.count <= 50 else { throw CocoaError(.fileReadCorruptFile) }
        return files
    }

    private func outgoingData(_ url: URL) throws -> Data {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true, let size = values.fileSize,
              size > 0, size <= 100_000_000 else { throw CocoaError(.fileReadCorruptFile) }
        return try Data(contentsOf: url, options: .mappedIfSafe)
    }

    func outgoingIndex() throws -> [OutgoingIndexEntry] {
        try outgoingFiles().map { url in
            let entry = try JSONDecoder().decode(OutgoingIndexEntry.self, from: outgoingData(url))
            guard url.lastPathComponent == entry.id.uuidString + ".json",
                  entry.message.isUser, entry.delivery != .sending else { throw CocoaError(.fileReadCorruptFile) }
            return entry
        }.sorted {
            let a = $0.sentAt ?? .distantPast, b = $1.sentAt ?? .distantPast
            return a == b ? $0.id.uuidString < $1.id.uuidString : a < b
        }
    }

    func readOutgoing(_ id: UUID) throws -> OutgoingRecord {
        let record = try JSONDecoder().decode(OutgoingRecord.self, from: outgoingData(outgoingURL(id)))
        guard record.message.id == id, record.message.isUser,
              record.message.delivery != nil, record.message.delivery != .sending else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return record
    }

    // Test/maintenance convenience. Hot paths use the index and read just
    // the selected record, so attachment bytes are not retained for all chats.
    func outgoingRecords() throws -> [OutgoingRecord] {
        try outgoingIndex().map { try readOutgoing($0.id) }
    }

    func saveOutgoing(_ record: OutgoingRecord, new: Bool = false) throws {
        if new {
            let entries = try outgoingIndex()
            // Decode at most one existing record at a time when checking the
            // original exact byte quota. No queue-wide array of binary data.
            var size = 0
            for entry in entries {
                let item = try readOutgoing(entry.id)
                size += item.attachments.reduce(0) { $0 + $1.data.count }
            }
            let added = record.attachments.reduce(0) { $0 + $1.data.count }
            guard entries.count < 50, added <= 48_000_000, size + added <= 96_000_000,
                  !fileManager.fileExists(atPath: outgoingURL(record.message.id).path) else {
                throw CocoaError(.fileWriteOutOfSpace)
            }
        } else {
            // An account removal/cancel must not be undone by a late network receipt.
            guard fileManager.fileExists(atPath: outgoingURL(record.message.id).path) else {
                throw CocoaError(.fileNoSuchFile)
            }
        }
        guard record.message.delivery != .sending else { throw CocoaError(.fileWriteUnknown) }
        try fileManager.createDirectory(at: outboxDirectory, withIntermediateDirectories: true)
        Self.excludeFromBackup(directory)
        let data = try JSONEncoder().encode(record)
        guard data.count <= 100_000_000 else { throw CocoaError(.fileWriteOutOfSpace) }
        try data.write(to: outgoingURL(record.message.id), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func removeOutgoing(_ id: UUID) throws {
        let url = outgoingURL(id)
        if fileManager.fileExists(atPath: url.path) { try fileManager.removeItem(at: url) }
    }

    func remove(_ id: String, owner: ConversationOwner? = nil) {
        try? fileManager.removeItem(at: url(for: id, owner: owner))
        if lastID == id { lastID = nil }
    }

    /// Remove a pending-only local echo, never an accepted or host row.
    func removePendingEcho(_ id: UUID, conversation: String, owner: ConversationOwner) {
        guard var cached = load(conversation, owner: owner) else { return }
        let before = cached.messages.count
        cached.messages.removeAll { $0.id == id && $0.serverID == nil && $0.delivery?.isPending == true }
        guard cached.messages.count != before else { return }
        if cached.messages.isEmpty && (cached.draft ?? "").isEmpty {
            remove(conversation, owner: owner)
        } else {
            _ = save(cached, id: conversation, owner: owner)
        }
    }

    /// Every conversation of one server (sign-out, removing the server).
    func removeAll(server: String) {
        for file in files() {
            guard let data = try? Data(contentsOf: file),
                  let stored = try? JSONDecoder().decode(Stored.self, from: data),
                  stored.id.hasPrefix(server + "|") else { continue }
            try? fileManager.removeItem(at: file)
        }
        if lastID?.hasPrefix(server + "|") == true { lastID = nil }
        // Decode individually on removal so a corrupt unrelated record does
        // not prevent purging every identifiable record for this server.
        let files = (try? fileManager.contentsOfDirectory(at: outboxDirectory, includingPropertiesForKeys: nil)) ?? []
        for url in files where url.pathExtension == "json" {
            if let data = try? Data(contentsOf: url),
               let record = try? JSONDecoder().decode(OutgoingRecord.self, from: data),
               record.target.server == server { try? fileManager.removeItem(at: url) }
        }
    }

    /// Profile lifecycle preflight is deliberately nonmutating and fail-closed.
    /// Include legacy and other-owner records at this address; never let a
    /// profile-name reuse expose an old conversation or retarget an outbox.
    func hasProfileData(server: String, profile: String) throws -> Bool {
        let prefix = server + "|" + profile + "|"
        func directoryEntries(_ url: URL) throws -> [URL] {
            do {
                return try fileManager.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isRegularFileKey])
            } catch let error as NSError where error.domain == NSCocoaErrorDomain &&
                [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) {
                return []
            }
        }
        let entries = try directoryEntries(directory)
        if entries.contains(where: { $0.lastPathComponent == lastURL.lastPathComponent }) {
            let last = try String(contentsOf: lastURL, encoding: .utf8)
            if last.hasPrefix(prefix) { return true }
        }
        for file in entries where file.pathExtension == "json" {
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let stored = try JSONDecoder().decode(Stored.self, from: Data(contentsOf: file))
            if stored.id.hasPrefix(prefix) { return true }
        }
        let outgoing = try directoryEntries(outboxDirectory).filter { $0.pathExtension == "json" }
        guard outgoing.count <= 50 else { throw CocoaError(.fileReadCorruptFile) }
        for file in outgoing {
            let entry = try JSONDecoder().decode(OutgoingIndexEntry.self, from: outgoingData(file))
            guard file.lastPathComponent == entry.id.uuidString + ".json", entry.message.isUser,
                  entry.delivery != .sending else { throw CocoaError(.fileReadCorruptFile) }
            if entry.target.server == server && entry.target.profile == profile { return true }
        }
        return false
    }

    private func files() -> [URL] {
        ((try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.pathExtension == "json" }
    }

    private func evict() {
        let all = files()
        guard all.count > Self.maxConversations else { return }
        let dated = all.map { file -> (URL, Date) in
            (file, (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }.sorted { $0.1 > $1.1 }
        for (file, _) in dated.dropFirst(Self.maxConversations) { try? fileManager.removeItem(at: file) }
    }
}
