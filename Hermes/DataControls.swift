import Compression
import Foundation

// MARK: - Data controls: separated actions
//
// Every action names what it acts on. Local actions never claim host
// deletion; host actions never touch local files; removing the saved
// connection never deletes anything on Hermes. Host operations use only the
// Hermes Agent v1.0.4 profile and memory routes whose contracts were read
// from the installed host source:
//   POST /api/profiles/{name}/export/download  (gzip stream, credentials excluded by the host)
//   POST /api/profiles/import {archive, name}  (archive is a path on the host)
//   POST /api/memory/reset?profile= {target}   (all | memory | user)
//   DELETE /api/profiles/{name}                 (existing Profiles page, typed confirmation)
//   DELETE /api/providers/oauth/{id}?mode=      (existing Models & providers page)
// Anything else is shown as unsupported rather than guessed.

enum DataControlAction: String, CaseIterable, Identifiable {
    case clearLocalCache
    case removeSavedConnection
    case exportProfile
    case importProfile
    case resetMemory
    case deleteRemoteProfile
    case resetPersonalization
    case revokeConnector

    enum Target: Equatable { case thisDevice, host }

    var id: String { rawValue }

    var target: Target {
        switch self {
        case .clearLocalCache, .removeSavedConnection: .thisDevice
        default: .host
        }
    }

    /// Whether the action can remove data that exists only on the host.
    var removesHostData: Bool {
        switch self {
        case .resetMemory, .deleteRemoteProfile, .resetPersonalization, .revokeConnector: true
        case .clearLocalCache, .removeSavedConnection, .exportProfile, .importProfile: false
        }
    }

    /// Whether the action removes anything from this iPhone.
    var removesLocalData: Bool {
        switch self {
        case .clearLocalCache, .removeSavedConnection, .resetPersonalization: true
        default: false
        }
    }

    var title: String {
        switch self {
        case .clearLocalCache: "Clear cached conversations"
        case .removeSavedConnection: "Remove saved connection"
        case .exportProfile: "Export profile"
        case .importProfile: "Import profile"
        case .resetMemory: "Reset memory"
        case .deleteRemoteProfile: "Delete a Hermes profile"
        case .resetPersonalization: "Reset personalization"
        case .revokeConnector: "Sign out or revoke a provider"
        }
    }

    var icon: String {
        switch self {
        case .clearLocalCache: "internaldrive"
        case .removeSavedConnection: "xmark.icloud"
        case .exportProfile: "square.and.arrow.up"
        case .importProfile: "square.and.arrow.down"
        case .resetMemory: "brain"
        case .deleteRemoteProfile: "person.crop.circle.badge.xmark"
        case .resetPersonalization: "sparkles"
        case .revokeConnector: "key.slash"
        }
    }

    /// Plain statement of scope and impact, shown before confirmation.
    var impact: String {
        switch self {
        case .clearLocalCache:
            "Removes conversation copies cached on this iPhone for this server. Hermes keeps every chat; they download again when opened. Feed, Ideas, Goals and your saved sign-in are kept."
        case .removeSavedConnection:
            "Removes the saved sign-in and this server's cached conversations, pending messages, Feed, Ideas and Goals from this iPhone. Nothing on Hermes is deleted, including your profiles, chats and memory."
        case .exportProfile:
            "Hermes builds an archive of this profile and Coco checks it before you choose where to save it. Hermes leaves out credentials such as API keys, sign-ins and tokens, and Coco refuses an archive that still contains them. Nothing is sent anywhere automatically."
        case .importProfile:
            "Hermes creates a new profile from an archive that is already on the Hermes computer. It refuses an existing name, the default profile and unsafe archives. Nothing on this iPhone changes."
        case .resetMemory:
            "Permanently deletes the selected built-in memory files of this profile on Hermes. Chats, skills and settings are kept. This cannot be undone."
        case .deleteRemoteProfile:
            "Permanently removes a Hermes profile and its host data after you type its name. Opens Profiles."
        case .resetPersonalization:
            "Clears personalization grants and what was derived from them on Hermes and this iPhone. Requires the personalization service on Hermes."
        case .revokeConnector:
            "Signing out ends a provider session; disconnecting may also revoke the provider's authorization. Opens Models & providers."
        }
    }
}

// MARK: - Archive inspection

enum ProfileArchiveError: Error, Equatable {
    case notGzip
    case corruptCompression
    case truncated
    case integrity
    case tooLarge
    case badHeader
    case unsafePath(String)
    case unsafeLink(String)
    case unsupportedMember(String)
    case multipleRoots
    case notSingleDirectory
    case empty
    case credentialPath(String)

    var message: String {
        switch self {
        case .notGzip, .corruptCompression, .badHeader:
            "The archive is not a valid profile export."
        case .truncated, .integrity:
            "The archive is incomplete or damaged. Nothing was saved."
        case .tooLarge:
            "The archive is too large for this iPhone to check. Export it on the Hermes computer instead."
        case .unsafePath, .unsafeLink, .unsupportedMember:
            "The archive contains an unsafe path or link. Nothing was saved."
        case .multipleRoots, .notSingleDirectory, .empty:
            "The archive is not a single profile folder. Nothing was saved."
        case .credentialPath:
            "The archive contains credential files that should have been excluded. Coco discarded it and saved nothing."
        }
    }
}

struct ProfileArchiveSummary: Equatable {
    var root: String
    var fileCount = 0
    var directoryCount = 0
    var linkCount = 0
    var contentBytes: Int64 = 0
    var topLevelItems: [String] = []
}

/// CRC-32 (IEEE 802.3), used to verify the gzip trailer.
struct ArchiveCRC32 {
    private static let table: [UInt32] = (0..<256).map { index in
        var value = UInt32(index)
        for _ in 0..<8 { value = value & 1 == 1 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1 }
        return value
    }
    private(set) var value: UInt32 = 0xFFFF_FFFF

    mutating func update(_ bytes: UnsafeRawBufferPointer) {
        var crc = value
        for byte in bytes { crc = Self.table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
        value = crc
    }

    var checksum: UInt32 { value ^ 0xFFFF_FFFF }
}

/// Streaming single-member gzip inflation with the trailer verified.
enum ArchiveGzip {
    static func inflate(_ data: Data, maximumOutput: Int64,
                        into sink: (UnsafeRawBufferPointer) throws -> Void) throws {
        let bytes = [UInt8](data)
        guard bytes.count >= 18, bytes[0] == 0x1F, bytes[1] == 0x8B else { throw ProfileArchiveError.notGzip }
        guard bytes[2] == 8, bytes[3] & 0xE0 == 0 else { throw ProfileArchiveError.notGzip }
        let flags = bytes[3]
        var offset = 10
        func need(_ count: Int) throws {
            guard offset + count <= bytes.count - 8 else { throw ProfileArchiveError.truncated }
        }
        if flags & 0x04 != 0 {
            try need(2)
            let extra = Int(bytes[offset]) | Int(bytes[offset + 1]) << 8
            offset += 2
            try need(extra)
            offset += extra
        }
        for flag: UInt8 in [0x08, 0x10] where flags & flag != 0 {
            while true {
                try need(1)
                offset += 1
                if bytes[offset - 1] == 0 { break }
            }
        }
        if flags & 0x02 != 0 { try need(2); offset += 2 }

        var crc = ArchiveCRC32()
        var produced: Int64 = 0
        let capacity = 64 * 1024
        let destination = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        defer { destination.deallocate() }
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw ProfileArchiveError.corruptCompression
        }
        defer { compression_stream_destroy(stream) }
        try bytes.withUnsafeBufferPointer { source in
            guard let base = source.baseAddress else { throw ProfileArchiveError.truncated }
            stream.pointee.src_ptr = base + offset
            stream.pointee.src_size = source.count - 8 - offset
            while true {
                try Task.checkCancellation()
                stream.pointee.dst_ptr = destination
                stream.pointee.dst_size = capacity
                let status = compression_stream_process(stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let count = capacity - stream.pointee.dst_size
                if count > 0 {
                    produced += Int64(count)
                    guard produced <= maximumOutput else { throw ProfileArchiveError.tooLarge }
                    let chunk = UnsafeRawBufferPointer(start: destination, count: count)
                    crc.update(chunk)
                    try sink(chunk)
                }
                if status == COMPRESSION_STATUS_END { break }
                guard status == COMPRESSION_STATUS_OK else { throw ProfileArchiveError.corruptCompression }
                if count == 0 { throw ProfileArchiveError.truncated }
            }
        }
        let trailer = bytes.suffix(8).map(UInt32.init)
        let expectedCRC = trailer[0] | trailer[1] << 8 | trailer[2] << 16 | trailer[3] << 24
        let expectedSize = trailer[4] | trailer[5] << 8 | trailer[6] << 16 | trailer[7] << 24
        guard expectedCRC == crc.checksum, expectedSize == UInt32(truncatingIfNeeded: produced) else {
            throw ProfileArchiveError.integrity
        }
    }
}

/// Host-side exclusions from the Hermes v1.0.4 export policy, checked again
/// on the phone. The host remains authoritative; this only refuses an
/// archive that unexpectedly still carries a known credential store.
enum ProfileArchiveCredentialPolicy {
    static let privatePaths: [[String]] = [
        "auth.json", "auth/google_oauth.json", ".env", ".op.env", "npmrc", ".anthropic_oauth.json",
        "google_token.json", "google_oauth_pending.json", "google_client_secret.json",
        "google_chat_user_tokens", "google_chat_user_client_secret.json", "google_chat_user_oauth_pending.json",
        "google_chat_user_token.json", "google_chat_user_oauth_pending", "slack_tokens.json", "honcho.json",
        "mem0.json", "webhook_subscriptions.json", "teams_pipeline_store.json", "mcp-tokens", "vault",
        "pairing", "platforms/pairing", "whatsapp/session", "platforms/whatsapp/session", "matrix/store",
        "platforms/matrix/store", "backend_migration", "backend_migration.json", "browser-profile",
        "browser_auth", "bot-desktop", "webapp", "browser-profiles", "browser_profiles",
        "feishu_comment_pairing.json", "workspace/meetings/node_token.json", "weixin/accounts",
        ".copilot_jwt.json", "proxy", "proxy_token", "chrome-debug", "home", "backups", "state-snapshots", ".envrc",
    ].map { $0.split(separator: "/").map(String.init) }

    private static let storeCopy = #"^(auth\.json\..+|\.env\.bak.*|gateway-connections?(-tokens)?\.json\..+|\.proxy_token\..+\.tmp)$"#

    /// `relative` excludes the archive's top-level profile folder.
    static func isPrivate(_ relative: [String]) -> Bool {
        let folded = relative.map { $0.lowercased() }
        if folded.count == 1, folded[0].range(of: storeCopy, options: .regularExpression) != nil { return true }
        return privatePaths.contains { store in folded.count >= store.count && Array(folded.prefix(store.count)) == store }
    }
}

/// Mirrors the host's safe-extraction rules: relative paths only, no parent
/// traversal, one top-level directory, and links that stay inside it.
enum ProfileArchivePathPolicy {
    static func components(_ path: String) throws -> [String] {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0"), !path.contains("\\") else {
            throw ProfileArchiveError.unsafePath(path)
        }
        var parts: [String] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." { throw ProfileArchiveError.unsafePath(path) }
            parts.append(String(part))
        }
        guard !parts.isEmpty else { throw ProfileArchiveError.unsafePath(path) }
        return parts
    }

    /// A link target resolved against the link's own folder.
    static func linkStaysInside(entry: [String], target: String) -> Bool {
        guard !target.isEmpty, !target.hasPrefix("/"), !target.contains("\0") else { return false }
        var resolved = Array(entry.dropLast())
        for part in target.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." {
                guard resolved.count > 1 else { return false }
                resolved.removeLast()
            } else {
                resolved.append(String(part))
            }
        }
        return resolved.count >= 1 && resolved.first == entry.first
    }
}

/// Streaming tar reader for GNU, POSIX ustar and pax headers. File contents
/// are skipped, never retained.
final class ProfileArchiveScanner {
    static let maximumEntries = 200_000
    static let maximumMetadataBytes = 64 * 1024

    private enum Collecting { case longName, longLink, pax }

    private var header: [UInt8] = []
    private var skip: Int64 = 0
    private var collecting: (kind: Collecting, data: [UInt8], remaining: Int, padding: Int)?
    private var longName: String?
    private var longLink: String?
    private var pax: [String: String] = [:]
    private var zeroBlocks = 0
    private var entries = 0
    private var topLevel: Set<String> = []
    private(set) var finished = false
    private(set) var summary: ProfileArchiveSummary?

    init() { header.reserveCapacity(512) }

    func feed(_ chunk: UnsafeRawBufferPointer) throws {
        var index = 0
        while index < chunk.count {
            if finished { return }
            if skip > 0 {
                let count = Int(min(skip, Int64(chunk.count - index)))
                skip -= Int64(count); index += count
                continue
            }
            if var current = collecting {
                let count = min(current.remaining, chunk.count - index)
                current.data.append(contentsOf: chunk[index..<(index + count)])
                current.remaining -= count; index += count
                if current.remaining == 0 {
                    collecting = nil
                    skip = Int64(current.padding)
                    accept(current.kind, current.data)
                } else {
                    collecting = current
                }
                continue
            }
            let count = min(512 - header.count, chunk.count - index)
            header.append(contentsOf: chunk[index..<(index + count)])
            index += count
            if header.count == 512 {
                try processHeader()
                header.removeAll(keepingCapacity: true)
            }
        }
    }

    func finish() throws -> ProfileArchiveSummary {
        guard finished || (zeroBlocks >= 1 && header.isEmpty && skip == 0 && collecting == nil) else {
            throw ProfileArchiveError.truncated
        }
        guard var summary else { throw ProfileArchiveError.empty }
        summary.topLevelItems = topLevel.sorted()
        return summary
    }

    private static func string(_ bytes: ArraySlice<UInt8>) -> String {
        let trimmed = bytes.prefix { $0 != 0 }
        return String(decoding: trimmed, as: UTF8.self)
    }

    private static func number(_ bytes: ArraySlice<UInt8>) throws -> Int64 {
        if let first = bytes.first, first & 0x80 != 0 {
            // GNU base-256: positive values only.
            guard first & 0x40 == 0 else { throw ProfileArchiveError.badHeader }
            var value: Int64 = Int64(first & 0x7F)
            for byte in bytes.dropFirst() {
                guard value <= (Int64.max >> 8) else { throw ProfileArchiveError.tooLarge }
                value = value << 8 | Int64(byte)
            }
            return value
        }
        let text = String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        if text.isEmpty { return 0 }
        guard let value = Int64(text, radix: 8), value >= 0 else { throw ProfileArchiveError.badHeader }
        return value
    }

    private func processHeader() throws {
        if header.allSatisfy({ $0 == 0 }) {
            zeroBlocks += 1
            if zeroBlocks >= 2 { finished = true }
            return
        }
        guard zeroBlocks == 0 else { throw ProfileArchiveError.badHeader }
        var sum = 0
        for (offset, byte) in header.enumerated() { sum += (148..<156).contains(offset) ? 0x20 : Int(byte) }
        guard try Self.number(header[148..<156]) == Int64(sum) else { throw ProfileArchiveError.badHeader }

        entries += 1
        guard entries <= Self.maximumEntries else { throw ProfileArchiveError.tooLarge }
        let size = try Self.number(header[124..<136])
        let padding = Int((512 - size % 512) % 512)
        let type = header[156]

        switch type {
        case UInt8(ascii: "L"), UInt8(ascii: "K"), UInt8(ascii: "x"):
            guard size <= Int64(Self.maximumMetadataBytes) else { throw ProfileArchiveError.tooLarge }
            let kind: Collecting = type == UInt8(ascii: "L") ? .longName : type == UInt8(ascii: "K") ? .longLink : .pax
            if size == 0 { accept(kind, []); return }
            collecting = (kind, [], Int(size), padding)
            return
        case UInt8(ascii: "g"):
            skip = size + Int64(padding)
            return
        default:
            break
        }

        let magic = Array(header[257..<263])
        let posix = magic == Array("ustar\0".utf8)
        var name = Self.string(header[0..<100])
        if posix {
            let prefix = Self.string(header[345..<500])
            if !prefix.isEmpty { name = prefix + "/" + name }
        }
        let path = longName ?? pax["path"] ?? name
        let link = longLink ?? pax["linkpath"] ?? Self.string(header[157..<257])
        longName = nil; longLink = nil; pax = [:]

        let parts = try ProfileArchivePathPolicy.components(path)
        if summary == nil { summary = ProfileArchiveSummary(root: parts[0]) }
        guard summary?.root == parts[0] else { throw ProfileArchiveError.multipleRoots }
        let relative = Array(parts.dropFirst())
        if ProfileArchiveCredentialPolicy.isPrivate(relative) {
            throw ProfileArchiveError.credentialPath(relative.joined(separator: "/"))
        }

        switch type {
        case UInt8(ascii: "0"), 0, UInt8(ascii: "7"):
            guard !relative.isEmpty else { throw ProfileArchiveError.notSingleDirectory }
            summary?.fileCount += 1
            summary?.contentBytes += size
        case UInt8(ascii: "5"):
            summary?.directoryCount += 1
        case UInt8(ascii: "2"):
            guard !relative.isEmpty, ProfileArchivePathPolicy.linkStaysInside(entry: parts, target: link) else {
                throw ProfileArchiveError.unsafeLink(path)
            }
            summary?.linkCount += 1
        default:
            // Hard links, devices and FIFOs are refused, as the host refuses them.
            throw ProfileArchiveError.unsupportedMember(path)
        }
        if let first = relative.first { topLevel.insert(first) }
        skip = size + Int64(padding)
    }

    private func accept(_ kind: Collecting, _ data: [UInt8]) {
        switch kind {
        case .longName: longName = Self.string(data[...])
        case .longLink: longLink = Self.string(data[...])
        case .pax: pax = Self.paxRecords(data)
        }
    }

    static func paxRecords(_ data: [UInt8]) -> [String: String] {
        var records: [String: String] = [:]
        var index = 0
        while index < data.count {
            guard let space = data[index...].firstIndex(of: UInt8(ascii: " ")),
                  let length = Int(String(decoding: data[index..<space], as: UTF8.self)), length > 0,
                  index + length <= data.count else { break }
            let record = data[(space + 1)..<(index + length)]
            if let equals = record.firstIndex(of: UInt8(ascii: "=")) {
                let key = String(decoding: record[record.startIndex..<equals], as: UTF8.self)
                var value = String(decoding: record[(equals + 1)...], as: UTF8.self)
                if value.hasSuffix("\n") { value.removeLast() }
                records[key] = value
            }
            index += length
        }
        return records
    }
}

enum ProfileArchiveInspector {
    /// The phone receives at most the ordinary response budget, then scans
    /// headers within a bounded expanded size.
    static let maximumArchiveBytes = HermesResponseBudget.ordinary
    static let maximumExpandedBytes: Int64 = 4 * 1024 * 1024 * 1024

    static func inspect(_ data: Data, maximumExpanded: Int64 = maximumExpandedBytes) throws -> ProfileArchiveSummary {
        guard data.count <= maximumArchiveBytes else { throw ProfileArchiveError.tooLarge }
        let scanner = ProfileArchiveScanner()
        try ArchiveGzip.inflate(data, maximumOutput: maximumExpanded) { try scanner.feed($0) }
        return try scanner.finish()
    }
}

// MARK: - Host request models

enum DataControlsRedaction {
    private static let patterns = [
        #"(?i)bearer\s+\S+"#,
        #"(?i)\b(sk|pk|ghp|gho|xox[a-z]|AKIA)[-_A-Za-z0-9]{8,}"#,
        #"(?i)(password|passwd|secret|token|api[_-]?key)\s*[:=]\s*\S+"#,
        #"[A-Za-z0-9+/_=-]{32,}"#,
        #"(?:~|/)[^\s'"]*/[^\s'"]*"#,
    ]

    /// Host error text is shown only after masking credentials and paths.
    static func scrub(_ text: String, limit: Int = 160) -> String {
        var out = text.replacingOccurrences(of: "\n", with: " ")
        for pattern in patterns {
            out = out.replacingOccurrences(of: pattern, with: "[hidden]", options: .regularExpression)
        }
        out = out.trimmingCharacters(in: .whitespaces)
        return out.count > limit ? String(out.prefix(limit)) + "…" : out
    }

    static func hostDetail(_ data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let detail = object["detail"] as? String, !detail.isEmpty else { return nil }
        return scrub(detail)
    }
}

enum MemoryResetTarget: String, CaseIterable, Identifiable {
    case all, memory, user
    var id: String { rawValue }

    var files: Set<String> {
        switch self {
        case .all: ["MEMORY.md", "USER.md"]
        case .memory: ["MEMORY.md"]
        case .user: ["USER.md"]
        }
    }

    var label: String {
        switch self {
        case .all: "Agent memory and user profile"
        case .memory: "Agent memory only"
        case .user: "User profile only"
        }
    }

    var detail: String {
        switch self {
        case .all: "Deletes MEMORY.md and USER.md"
        case .memory: "Deletes MEMORY.md, what the agent noted for itself"
        case .user: "Deletes USER.md, what the agent learned about you"
        }
    }

    var body: [String: Any] { ["target": rawValue] }
}

enum HostMutationOutcome: Equatable {
    case confirmed(String)
    case refused(String)
    case unsupported
    case unconfirmed

    var message: String {
        switch self {
        case .confirmed(let text): text
        case .refused(let text): text
        case .unsupported: "The connected Hermes host does not offer this operation."
        case .unconfirmed: "The outcome is unconfirmed. Check Hermes before trying again; Coco does not retry automatically."
        }
    }

    var succeeded: Bool { if case .confirmed = self { true } else { false } }
}

enum MemoryResetReceipt {
    static func outcome(status: Int?, data: Data, target: MemoryResetTarget, profile: String) -> HostMutationOutcome {
        guard let status else { return .unconfirmed }
        if [404, 405, 501].contains(status) { return .unsupported }
        if status == 400 || status == 409 {
            return .refused(DataControlsRedaction.hostDetail(data) ?? "Hermes refused the reset. Nothing was changed.")
        }
        guard status == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["ok"] as? Bool == true,
              let deleted = object["deleted"] as? [String],
              Set(deleted).isSubset(of: target.files), Set(deleted).count == deleted.count else { return .unconfirmed }
        if deleted.isEmpty { return .confirmed("Hermes found no \(target == .all ? "memory files" : target.files.first ?? "file") to delete for \(profile).") }
        return .confirmed("Hermes deleted \(deleted.sorted().joined(separator: " and ")) for \(profile). Chats, skills and settings were kept.")
    }
}

struct ProfileImportRequest: Equatable {
    let archive: String
    let name: String?

    /// Nil when the input is unsafe or ambiguous. The host repeats every check.
    static func make(archive rawArchive: String, name rawName: String, existing: [String]) -> ProfileImportRequest? {
        let archive = rawArchive.trimmingCharacters(in: .whitespacesAndNewlines)
        guard archive.hasPrefix("/"), archive.count <= 1024,
              archive.rangeOfCharacter(from: .controlCharacters) == nil,
              !archive.split(separator: "/").contains(".."),
              archive.lowercased().hasSuffix(".tar.gz") || archive.lowercased().hasSuffix(".tgz") else { return nil }
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return ProfileImportRequest(archive: archive, name: nil) }
        guard let name = CocoProfileInventory.newName(trimmed), !existing.contains(name) else { return nil }
        return ProfileImportRequest(archive: archive, name: name)
    }

    var body: [String: Any] {
        var body: [String: Any] = ["archive": archive]
        if let name { body["name"] = name }
        return body
    }

    /// A receipt counts only with the requested name and a profile inventory
    /// read afterwards that lists it.
    func outcome(status: Int?, data: Data, inventoryAfter: [String]?) -> HostMutationOutcome {
        guard let status else { return .unconfirmed }
        if [404, 405, 501].contains(status) { return .unsupported }
        if status == 400 || status == 409 {
            return .refused(DataControlsRedaction.hostDetail(data) ?? "Hermes refused the archive. No profile was created.")
        }
        guard status == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["ok"] as? Bool == true,
              let imported = object["name"] as? String, !imported.isEmpty,
              name.map({ $0 == imported }) ?? true else { return .unconfirmed }
        guard let inventoryAfter, inventoryAfter.contains(imported) else { return .unconfirmed }
        return .confirmed("Hermes created the profile \(imported). Switch to it from Profiles.")
    }
}

enum ProfileExportOutcome: Equatable {
    case ready(ProfileArchiveSummary)
    case refused(ProfileArchiveError)
    case unsupported
    case notFound
    case tooLarge
    case failed

    var message: String {
        switch self {
        case .ready(let summary):
            "Checked: \(summary.fileCount) files in \(summary.root), no credential files found."
        case .refused(let error): error.message
        case .unsupported: "The connected Hermes host does not offer profile export."
        case .notFound: "Hermes could not find this profile."
        case .tooLarge: ProfileArchiveError.tooLarge.message
        case .failed: "The export did not complete. Nothing was saved."
        }
    }

    static func evaluate(status: Int, data: Data) -> (ProfileExportOutcome, Data?) {
        switch status {
        case 200:
            do { return (.ready(try ProfileArchiveInspector.inspect(data)), data) }
            catch let error as ProfileArchiveError {
                return (error == .tooLarge ? .tooLarge : .refused(error), nil)
            } catch { return (.failed, nil) }
        case 404: return (.notFound, nil)
        case 405, 501: return (.unsupported, nil)
        default: return (.failed, nil)
        }
    }

    static func filename(profile: String) -> String {
        let safe = profile.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return "hermes-profile-" + (safe.isEmpty ? "export" : safe) + ".tar.gz"
    }
}

/// Fences a single host operation to the scope that started it and makes
/// interruption explicit: a superseded or cancelled attempt can never deliver
/// an archive or a receipt.
struct DataControlsAttempt<Scope: Equatable>: Equatable {
    let scope: Scope
    let id: UUID

    init(scope: Scope, id: UUID = UUID()) {
        self.scope = scope
        self.id = id
    }

    func accepts(current: Scope?, latest: UUID?, cancelled: Bool) -> Bool {
        !cancelled && current == scope && latest == id
    }
}

// MARK: - Local data

enum LocalCacheClearPolicy {
    /// Pending or unconfirmed messages must be reviewed first; clearing the
    /// cache never discards them.
    static func blocker(outboxServers: [String], server: String) -> String? {
        outboxServers.contains(server)
            ? "This server has pending or unconfirmed messages. Review them in Pending messages before clearing cached conversations."
            : nil
    }
}

// MARK: - Personalization reset coordination

struct PersonalizationResetScope: Equatable {
    let server: String
    let profile: String
}

enum PersonalizationResetAvailability: Equatable {
    case available
    case unsupported(String)
}

struct PersonalizationResetReceipt: Equatable {
    let purged: [String]
    let skipped: [String]
}

/// Implemented by the personalization service integration, which owns the
/// grant and provenance cascade. Data controls only present it.
@MainActor
protocol PersonalizationResetCoordinating: AnyObject {
    func availability(for scope: PersonalizationResetScope) -> PersonalizationResetAvailability
    func reset(_ scope: PersonalizationResetScope) async throws -> PersonalizationResetReceipt
}

@MainActor
enum PersonalizationResetRegistry {
    static weak var coordinator: (any PersonalizationResetCoordinating)?

    static func availability(for scope: PersonalizationResetScope) -> PersonalizationResetAvailability {
        coordinator?.availability(for: scope)
            ?? .unsupported("Requires the personalization service on Hermes, which this version of Coco does not detect. Nothing can be reset here yet.")
    }
}

// MARK: - Launch hygiene

enum LocalDataHygiene {
    enum LegacyActivityCleanup: Equatable { case absent, removed, retained, failed }

    static let activityFile = "hermes-activity.json"
    static let legacyActivityFile = "hermes-activity-legacy.json"

    /// The unscoped pre-hardening activity copy was never read back. Remove
    /// it once the current history file is no longer in the unscoped format;
    /// otherwise the next save would recreate it.
    static func removeLegacyActivityArtifact(in directory: URL,
                                             fileManager: FileManager = .default) -> LegacyActivityCleanup {
        let legacy = directory.appendingPathComponent(legacyActivityFile)
        guard let values = try? legacy.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else {
            return .absent
        }
        guard values.isSymbolicLink != true, values.isRegularFile == true else { return .retained }
        let current = directory.appendingPathComponent(activityFile)
        if let data = try? Data(contentsOf: current),
           (try? JSONSerialization.jsonObject(with: data)) is [Any] {
            return .retained
        }
        do { try fileManager.removeItem(at: legacy); return .removed }
        catch { return .failed }
    }

    /// Diagnostic files: encrypted until first unlock (background writers
    /// still work) and excluded from iCloud and computer backups.
    static func protectDiagnosticFile(_ url: URL, fileManager: FileManager = .default) {
        guard fileManager.fileExists(atPath: url.path) else { return }
        try? fileManager.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                       ofItemAtPath: url.path)
        ConversationCache.excludeFromBackup(url)
    }

    static let diagnosticFiles = ["subagent-capture.jsonl", "narration-diag.log", "host-trace.log"]

    static func performLaunchMaintenance() {
        Task.detached(priority: .utility) {
            _ = Keychain.migrateAccessibility(forKey: "hermes.server")
            _ = Keychain.migrateAccessibility(forKey: "hermes.chatSession")
            let fileManager = FileManager.default
            if let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
                _ = removeLegacyActivityArtifact(in: support, fileManager: fileManager)
            }
            #if DEBUG
            if let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first {
                for name in diagnosticFiles { protectDiagnosticFile(documents.appendingPathComponent(name), fileManager: fileManager) }
            }
            #endif
        }
    }
}
