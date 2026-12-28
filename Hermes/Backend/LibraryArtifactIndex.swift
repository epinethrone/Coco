import Foundation
import CryptoKit

// MARK: - Library artifact history
//
// The installed host has no artifact enumeration, search or pagination API.
// Artifacts are derived client-side from explicit `MEDIA:` delivery lines in
// persisted assistant replies. This file owns the durable, scope-aware record
// of what has been discovered so far and reports coverage honestly: a recent
// scan is never presented as the complete history.
//
// It is intentionally not a context engine. It exposes stable identifiers and
// a documented result shape (`LibraryIndexedArtifact`) that other features can
// consume without re-deriving or duplicating this index.

/// The authority that can read an artifact's bytes: one host installation,
/// login and profile. Every durable key is derived from all four values.
struct LibraryArtifactScope: Hashable, Codable, Sendable {
    let address: String
    let username: String
    let installID: String
    let profile: String
    /// False when the host did not report an installation identity. Such a
    /// scope is kept in memory only and never merged with stored history.
    let isDurable: Bool

    init?(address: String, username: String, installID: String?, profile: String) {
        let install = installID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !address.isEmpty, !profile.isEmpty, !install.isEmpty else { return nil }
        self.address = address
        self.username = username
        self.installID = install
        self.profile = profile
        isDurable = true
    }

    /// A session-lifetime scope for a host without an installation identity.
    /// The random component guarantees it can never collide with durable data.
    init(ephemeralAddress address: String, username: String, profile: String) {
        self.address = address
        self.username = username
        installID = "ephemeral-" + UUID().uuidString
        self.profile = profile
        isDurable = false
    }

    init?(server: StoredHermesServer, profile: String) {
        self.init(address: server.address, username: server.username, installID: server.installID, profile: profile)
    }

    /// Length-prefixed, collision-free owner key.
    var ownerKey: String {
        [address, username, installID, profile, isDurable ? "durable" : "ephemeral"]
            .map { "\($0.utf8.count):\($0)" }.joined()
    }

    /// Opaque digest used in identifiers and file names. Never a raw address.
    var digest: String { LibraryDigest.hex(ownerKey, length: 32) }
}

enum LibraryDigest {
    static func hex(_ value: String, length: Int = 64) -> String {
        let hash = SHA256.hash(data: Data(value.utf8))
        return String(hash.map { String(format: "%02x", $0) }.joined().prefix(length))
    }
}

// MARK: - Media kinds and filters

enum LibraryMediaKind: String, Codable, CaseIterable, Sendable {
    case image, video, audio, document, code, other

    static let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "webm"]
    static let audioExtensions: Set<String> = ["mp3", "m4a", "wav", "flac", "aac"]
    static let documentExtensions: Set<String> = ["pdf", "docx", "xlsx", "pptx", "txt", "md", "markdown", "csv"]
    // HTML is shown as source text only, never rendered or executed.
    static let codeExtensions: Set<String> = ["json", "html", "swift", "py", "js", "ts", "tsx", "jsx", "sh",
        "rb", "go", "rs", "c", "h", "cpp", "java", "kt", "yaml", "yml", "toml", "xml", "sql", "css"]
    static let archiveExtensions: Set<String> = ["zip"]

    static func classify(_ name: String) -> Self {
        let ext = (name as NSString).pathExtension.lowercased()
        if LibraryPayload.isImage(name) { return .image }
        if videoExtensions.contains(ext) { return .video }
        if audioExtensions.contains(ext) { return .audio }
        if documentExtensions.contains(ext) { return .document }
        if codeExtensions.contains(ext) { return .code }
        return .other
    }

    /// Extensions accepted from an explicit delivery line.
    static func isIndexable(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return classify(name) != .other || archiveExtensions.contains(ext)
    }

    static func mimeType(for name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "heic": return "image/heic"
        case "heif": return "image/heif"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        case "tif", "tiff": return "image/tiff"
        case "bmp": return "image/bmp"
        case "mp4": return "video/mp4"
        case "mov": return "video/quicktime"
        case "m4v": return "video/x-m4v"
        case "webm": return "video/webm"
        case "mp3": return "audio/mpeg"
        case "m4a": return "audio/mp4"
        case "wav": return "audio/wav"
        case "flac": return "audio/flac"
        case "aac": return "audio/aac"
        case "pdf": return LibraryPayload.DocumentKind.pdf.mimeType
        case "docx": return LibraryPayload.DocumentKind.docx.mimeType
        case "xlsx": return LibraryPayload.DocumentKind.xlsx.mimeType
        case "pptx": return LibraryPayload.DocumentKind.pptx.mimeType
        case "txt": return "text/plain"
        case "md", "markdown": return "text/markdown"
        case "csv": return "text/csv"
        case "json": return "application/json"
        case "html": return "text/html"
        case "xml": return "application/xml"
        case "yaml", "yml": return "application/yaml"
        case "zip": return "application/zip"
        case "": return "application/octet-stream"
        default: return "text/plain"
        }
    }
}

enum LibraryMediaFilter: String, CaseIterable, Identifiable, Sendable {
    case all, images, video, audio, documents, code

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "All"
        case .images: return "Images"
        case .video: return "Video"
        case .audio: return "Audio"
        case .documents: return "Documents"
        case .code: return "Code"
        }
    }

    func matches(_ kind: LibraryMediaKind) -> Bool {
        switch self {
        case .all: return true
        case .images: return kind == .image
        case .video: return kind == .video
        case .audio: return kind == .audio
        case .documents: return kind == .document || kind == .other
        case .code: return kind == .code
        }
    }
}

// MARK: - Stable identity

/// A stable, scope-qualified artifact identifier: `scope|sessionID|artifactKey`.
/// `scope` is the opaque owner digest, `artifactKey` the normalized path.
struct ArtifactIdentifier: Hashable, Codable, Comparable, Sendable, CustomStringConvertible {
    let scope: String
    let sessionID: String
    let artifactKey: String

    init(scope: LibraryArtifactScope, sessionID: String, path: String) {
        self.scope = scope.digest
        self.sessionID = sessionID
        artifactKey = Self.normalizedIdentity(path)
    }

    init?(rawValue: String) {
        let parts = rawValue.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, !parts[0].isEmpty, FeedContextPolicy.validID(parts[1]), !parts[2].isEmpty,
              Self.normalizedIdentity(parts[2]) == parts[2] else { return nil }
        scope = parts[0]
        sessionID = parts[1]
        artifactKey = parts[2]
    }

    var rawValue: String { scope + "|" + sessionID + "|" + artifactKey }
    var description: String { rawValue }
    /// The desktop client's per-session key, for future alias resolution.
    var legacyID: String { sessionID + ":" + artifactKey }

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    /// Collapses `./`, repeated separators and `.` components. Delivery paths
    /// never contain `..` (rejected at extraction), so no climbing is needed.
    static func normalizedIdentity(_ path: String) -> String {
        var value = path
        if value.hasPrefix("file://") { value = String(value.dropFirst(7)) }
        let leading: String
        if value.hasPrefix("~/") { leading = "~/"; value = String(value.dropFirst(2)) }
        else if value.hasPrefix("/") { leading = "/"; value = String(value.dropFirst()) }
        else { leading = "" }
        let parts = value.split(separator: "/", omittingEmptySubsequences: true).filter { $0 != "." }
        let joined = parts.joined(separator: "/")
        return leading == "" ? "./" + joined : leading + joined
    }
}

/// The documented artifact result exposed to other features: identifier,
/// kind, media type, session attribution, timestamp and source path.
struct LibraryIndexedArtifact: Codable, Equatable, Identifiable, Sendable {
    let id: ArtifactIdentifier
    let sessionID: String
    let messageID: String
    let sessionTitle: String
    let path: String
    let name: String
    let timestamp: Date?
    let kind: LibraryMediaKind
    let mimeType: String

    init(scope: LibraryArtifactScope, artifact: LibraryArtifact) {
        id = ArtifactIdentifier(scope: scope, sessionID: artifact.sessionID, path: artifact.path)
        sessionID = artifact.sessionID
        messageID = artifact.messageID
        sessionTitle = artifact.sessionTitle
        path = artifact.path
        name = artifact.name
        timestamp = artifact.timestamp
        kind = LibraryMediaKind.classify(artifact.name)
        mimeType = LibraryMediaKind.mimeType(for: artifact.name)
    }

    var artifact: LibraryArtifact {
        LibraryArtifact(sessionID: sessionID, messageID: messageID, sessionTitle: sessionTitle,
                        path: path, name: name, timestamp: timestamp)
    }

    func matches(_ terms: [String]) -> Bool {
        let fields = [name, sessionTitle, sessionID, mimeType, kind.rawValue]
        return terms.allSatisfy { term in fields.contains { $0.localizedStandardContains(term) } }
    }
}

// MARK: - Coverage

struct ArtifactIndexCoverage: Codable, Equatable, Sendable {
    enum TruncationReason: String, Codable, Sendable {
        case notStarted, moreSessions, sessionFailures, messageWindow, storageLimit
    }

    let sessionsScanned: Int
    let totalKnownSessions: Int?
    let failedSessions: Int
    let messageLimitedSessions: Int
    let truncatedReason: TruncationReason?

    var isComplete: Bool { truncatedReason == nil }

    var summary: String {
        let chats = sessionsScanned == 1 ? "1 chat" : "\(sessionsScanned) chats"
        switch truncatedReason {
        case nil: return sessionsScanned == 1 ? "Searched 1 chat." : "Searched all \(chats)."
        case .notStarted: return "Chats have not been searched yet."
        case .moreSessions:
            if let total = totalKnownSessions, total > sessionsScanned {
                return "Searched \(sessionsScanned) of \(total) chats. Older chats are not included yet."
            }
            return "Searched \(chats). Older chats are not included yet."
        case .sessionFailures:
            return "Searched \(chats). \(failedSessions) could not be read."
        case .messageWindow:
            return "Searched \(chats). Very long chats are only partly included."
        case .storageLimit:
            return "Searched \(chats). Some older files were not kept on this device."
        }
    }
}

// MARK: - Snapshot

struct LibraryIndexedSession: Codable, Equatable, Sendable {
    let id: String
    let title: String
    let lastActive: Date?
    let artifactCount: Int
    let messageWindowLimited: Bool
}

struct LibrarySessionCursor: Codable, Equatable, Sendable {
    var nextOffset = 0
    var reachedEnd = false
}

struct LibraryArtifactQuery: Equatable, Sendable {
    var text = ""
    var filter = LibraryMediaFilter.all
    var sessionID: String? = nil
    var offset = 0
    var limit = LibraryArtifactIndexSnapshot.pageSize
}

struct LibraryArtifactPage: Equatable, Sendable {
    let items: [LibraryIndexedArtifact]
    let totalMatches: Int
    let nextOffset: Int?
}

struct LibraryArtifactIndexSnapshot: Codable, Equatable, Sendable {
    static let schemaVersion = 1
    static let pageSize = 24
    static let maxStoredArtifacts = 10_000
    static let maxTrackedSessions = 5_000

    private(set) var version = Self.schemaVersion
    let scope: LibraryArtifactScope
    private(set) var artifacts: [String: LibraryIndexedArtifact] = [:]
    private(set) var sessions: [String: LibraryIndexedSession] = [:]
    private(set) var failedSessionIDs: Set<String> = []
    private(set) var cursor = LibrarySessionCursor()
    private(set) var totalKnownSessions: Int?
    private(set) var droppedForStorage = false

    init(scope: LibraryArtifactScope) { self.scope = scope }

    var count: Int { artifacts.count }

    /// Re-read a session only when it is new, failed, or its activity changed.
    func needsScan(_ session: FeedContextSession) -> Bool {
        guard let known = sessions[session.id], !failedSessionIDs.contains(session.id) else { return true }
        return known.lastActive != session.lastActive || known.title != session.title
    }

    mutating func recordCatalogPage(offset: Int, returned: Int, limit: Int, total: Int?) {
        cursor.nextOffset = max(cursor.nextOffset, offset + max(0, returned))
        if let total, total >= 0 { totalKnownSessions = total }
        if returned < limit || (total.map { cursor.nextOffset >= $0 } ?? false) {
            cursor.reachedEnd = true
            if totalKnownSessions == nil { totalKnownSessions = cursor.nextOffset }
        } else {
            cursor.reachedEnd = false
        }
    }

    /// Replaces one session's artifacts with its latest scan. The same path
    /// delivered twice in a session keeps one row with the latest delivery.
    mutating func ingest(session: FeedContextSession, artifacts found: [LibraryArtifact], messageWindowLimited: Bool) {
        guard found.allSatisfy({ $0.sessionID == session.id }) else { return }
        artifacts = artifacts.filter { $0.value.sessionID != session.id }
        for artifact in found {
            let item = LibraryIndexedArtifact(scope: scope, artifact: artifact)
            if let existing = artifacts[item.id.rawValue],
               (existing.timestamp ?? .distantPast) >= (item.timestamp ?? .distantPast) { continue }
            artifacts[item.id.rawValue] = item
        }
        failedSessionIDs.remove(session.id)
        sessions[session.id] = LibraryIndexedSession(id: session.id, title: session.title, lastActive: session.lastActive,
            artifactCount: found.count, messageWindowLimited: messageWindowLimited)
        enforceBounds()
    }

    mutating func recordFailure(sessionID: String) {
        guard FeedContextPolicy.validID(sessionID) else { return }
        failedSessionIDs.insert(sessionID)
    }

    /// A session confirmed absent or no longer owned: remove its rows.
    mutating func remove(sessionID: String) {
        artifacts = artifacts.filter { $0.value.sessionID != sessionID }
        sessions[sessionID] = nil
        failedSessionIDs.remove(sessionID)
    }

    private mutating func enforceBounds() {
        if artifacts.count > Self.maxStoredArtifacts {
            let keep = Self.order(Array(artifacts.values)).prefix(Self.maxStoredArtifacts)
            artifacts = Dictionary(uniqueKeysWithValues: keep.map { ($0.id.rawValue, $0) })
            droppedForStorage = true
        }
        if sessions.count > Self.maxTrackedSessions {
            let keep = sessions.values.sorted {
                ($0.lastActive ?? .distantPast, $0.id) > ($1.lastActive ?? .distantPast, $1.id)
            }.prefix(Self.maxTrackedSessions)
            let kept = Set(keep.map(\.id))
            sessions = sessions.filter { kept.contains($0.key) }
            artifacts = artifacts.filter { kept.contains($0.value.sessionID) }
            droppedForStorage = true
        }
    }

    var coverage: ArtifactIndexCoverage {
        let limited = sessions.values.filter(\.messageWindowLimited).count
        let reason: ArtifactIndexCoverage.TruncationReason?
        if sessions.isEmpty && failedSessionIDs.isEmpty && cursor.nextOffset == 0 && !cursor.reachedEnd {
            reason = .notStarted
        } else if !cursor.reachedEnd {
            reason = .moreSessions
        } else if !failedSessionIDs.isEmpty {
            reason = .sessionFailures
        } else if limited > 0 {
            reason = .messageWindow
        } else if droppedForStorage {
            reason = .storageLimit
        } else {
            reason = nil
        }
        return ArtifactIndexCoverage(sessionsScanned: sessions.count, totalKnownSessions: totalKnownSessions,
            failedSessions: failedSessionIDs.count, messageLimitedSessions: limited, truncatedReason: reason)
    }

    static func order(_ items: [LibraryIndexedArtifact]) -> [LibraryIndexedArtifact] {
        items.sorted {
            let a = $0.timestamp ?? .distantPast, b = $1.timestamp ?? .distantPast
            return a != b ? a > b : $0.id < $1.id
        }
    }

    func artifact(_ id: ArtifactIdentifier) -> LibraryIndexedArtifact? { artifacts[id.rawValue] }

    func query(_ query: LibraryArtifactQuery) -> LibraryArtifactPage {
        let terms = query.text.split(whereSeparator: \.isWhitespace).map(String.init).filter { !$0.isEmpty }
        let matches = Self.order(artifacts.values.filter { item in
            query.filter.matches(item.kind) &&
                (query.sessionID == nil || item.sessionID == query.sessionID) &&
                (terms.isEmpty || item.matches(terms))
        })
        let start = min(max(0, query.offset), matches.count)
        let end = min(matches.count, start + max(1, query.limit))
        return LibraryArtifactPage(items: Array(matches[start..<end]), totalMatches: matches.count,
                                   nextOffset: end < matches.count ? end : nil)
    }
}

// MARK: - Durable store

/// Protected on-device storage, one file per owner digest. Data stays on
/// this device (excluded from backup) and is unreadable while locked.
struct LibraryArtifactIndexStore: Sendable {
    let directory: URL

    static var standard: Self {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return Self(directory: base.appendingPathComponent("CocoLibraryIndex", isDirectory: true))
    }

    private func file(_ scope: LibraryArtifactScope) -> URL {
        directory.appendingPathComponent(scope.digest + ".json", isDirectory: false)
    }

    func load(_ scope: LibraryArtifactScope) -> LibraryArtifactIndexSnapshot? {
        guard scope.isDurable, let data = try? Data(contentsOf: file(scope)),
              let snapshot = try? JSONDecoder().decode(LibraryArtifactIndexSnapshot.self, from: data),
              snapshot.version == LibraryArtifactIndexSnapshot.schemaVersion, snapshot.scope == scope else { return nil }
        return snapshot
    }

    func save(_ snapshot: LibraryArtifactIndexSnapshot) throws {
        guard snapshot.scope.isDurable else { return }
        try LibraryProtectedDirectory.prepare(directory)
        let data = try JSONEncoder().encode(snapshot)
        try data.write(to: file(snapshot.scope), options: [.atomic, .completeFileProtection])
    }

    func remove(_ scope: LibraryArtifactScope) {
        try? FileManager.default.removeItem(at: file(scope))
    }

    func removeAll() { try? FileManager.default.removeItem(at: directory) }
}

enum LibraryProtectedDirectory {
    static func prepare(_ url: URL) throws {
        let manager = FileManager.default
        if !manager.fileExists(atPath: url.path) {
            try manager.createDirectory(at: url, withIntermediateDirectories: true,
                                        attributes: [.protectionKey: FileProtectionType.complete])
        }
        var excluded = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try excluded.setResourceValues(values)
    }
}

// MARK: - Bounded incremental discovery (transcript-derived)

enum LibraryArtifactDiscovery {
    /// Sessions requested per discovery step (host maximum is 100).
    static let sessionPageSize = 20
    /// Messages read per session (host maximum is 500). A longer transcript is
    /// reported as partial coverage rather than silently treated as complete.
    static let messagePageLimit = 200

    struct CatalogPage: Equatable {
        let sessions: [FeedContextSession]
        let returned: Int
        let total: Int?
    }

    /// One page of the host session list. Ownership rules match the recent
    /// Feed catalog, without its 30-day freshness window, so older history
    /// remains reachable.
    static func catalogPage(_ data: Data, profile: String, now: Date = .now) throws -> CatalogPage {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["error"] == nil,
              let rows = object["sessions"] as? [[String: Any]], rows.count <= 100 else { throw LibraryReadError.failed }
        if let storage = object["storage"] as? [String: Any], !storage.isEmpty { throw LibraryReadError.failed }
        var seen = Set<String>()
        var output: [FeedContextSession] = []
        for row in rows {
            guard row["profile"] as? String == profile else { throw LibraryReadError.failed }
            guard row["archived"] as? Bool == false, row["hidden"] as? Bool != true,
                  FeedContextPolicy.interactive(row),
                  let id = row["id"] as? String, FeedContextPolicy.validID(id), seen.insert(id).inserted,
                  let stamp = HermesDate.parse(row, keys: ["last_active", "updated_at", "ended_at", "started_at"]),
                  stamp <= now.addingTimeInterval(300) else { continue }
            output.append(FeedContextSession(id: id, title: title(row), lastActive: stamp))
        }
        let total = (object["total"] as? NSNumber).map(\.intValue).flatMap { $0 >= 0 ? $0 : nil }
        return CatalogPage(sessions: output, returned: rows.count, total: total)
    }

    /// Exact session detail without a freshness window. A hidden row is only
    /// accepted as the canonical main chat.
    static func exactSession(_ data: Data, key: String, profile: String, now: Date = .now) throws -> FeedContextSession? {
        guard let row = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              row["error"] == nil, row["id"] as? String == key,
              row["profile"] as? String == profile else { throw LibraryReadError.failed }
        guard FeedContextPolicy.validID(key), row["archived"] as? Bool == false, FeedContextPolicy.interactive(row),
              let stamp = HermesDate.parse(row, keys: ["last_active", "updated_at", "ended_at", "started_at"]),
              stamp <= now.addingTimeInterval(300) else { return nil }
        if row["hidden"] as? Bool == true {
            guard row["title"] as? String == "Bot Chat" else { return nil }
            return FeedContextSession(id: key, title: "Main chat", lastActive: stamp)
        }
        guard row["hidden"] as? Bool == false else { return nil }
        return FeedContextSession(id: key, title: title(row), lastActive: stamp)
    }

    /// True when the host reports more transcript rows than were read.
    static func messageWindowLimited(_ data: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pagination = object["pagination"] as? [String: Any] else { return false }
        return pagination["has_more"] as? Bool == true
    }

    private static func title(_ row: [String: Any]) -> String {
        let title = (row["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return title.isEmpty ? "Untitled chat" : String(title.prefix(120))
    }
}
