import SwiftUI
import UIKit
import PDFKit
import QuickLook

// MARK: - Library

enum LibraryReadError: Error, Equatable { case unsupported, failed, tooLarge, locked }

enum LibraryPayload {
    static func rows(_ data: Data) throws -> [HermesFileRow] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["error"] == nil || object["error"] is NSNull,
              let entries = object["entries"] as? [[String: Any]] else {
            throw LibraryReadError.failed
        }
        var seen = Set<String>()
        return try entries.compactMap { entry in
            guard let path = entry["path"] as? String, !path.isEmpty,
                  let directory = (entry["isDirectory"] as? Bool) ?? (entry["is_dir"] as? Bool) else {
                throw LibraryReadError.failed
            }
            guard seen.insert(path).inserted else { return nil }
            let name = (entry["name"] as? String) ?? path.split(separator: "/").last.map(String.init) ?? path
            return HermesFileRow(path: path, name: name, isDirectory: directory, size: entry["size"] as? Int)
        }
    }

    struct TextPreview: Equatable {
        let text: String
        let isPartial: Bool
    }

    // Never present a server-truncated or locally shortened preview as the
    // complete file. Keep the rendering budget independent of transport limits.
    static let previewCharacterLimit = 120_000

    static func textPreview(_ data: Data) throws -> TextPreview {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["error"] == nil || object["error"] is NSNull,
              (object["binary"] as? Bool) == false,
              let text = object["text"] as? String else { throw LibraryReadError.failed }
        if let truncated = object["truncated"], !(truncated is Bool) {
            throw LibraryReadError.failed
        }
        let prefix = text.prefix(previewCharacterLimit)
        return TextPreview(text: String(prefix),
                           isPartial: (object["truncated"] as? Bool) == true || prefix.endIndex != text.endIndex)
    }

    static func text(_ data: Data) throws -> String { try textPreview(data).text }

    static func isImage(_ name: String) -> Bool {
        ["png", "jpg", "jpeg", "heic", "heif", "webp", "gif", "tiff", "tif", "bmp"]
            .contains((name as NSString).pathExtension.lowercased())
    }

    static func imageBytes(_ data: Data) throws -> Data {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["error"] == nil || object["error"] is NSNull,
              let url = object["dataUrl"] as? String,
              url.utf8.count <= 24_000_000,
              let comma = url.firstIndex(of: ",") else { throw LibraryReadError.failed }
        let header = url[..<comma].lowercased()
        let allowed = ["image/png", "image/jpeg", "image/heic", "image/heif", "image/webp",
                       "image/gif", "image/tiff", "image/bmp", "image/x-ms-bmp"]
        guard allowed.contains(where: { header == "data:" + $0 + ";base64" }),
              let bytes = Data(base64Encoded: String(url[url.index(after: comma)...])),
              !bytes.isEmpty, bytes.count <= 18_000_000 else { throw LibraryReadError.failed }
        return bytes
    }

    // Only formats with a dedicated native renderer. Never execute HTML,
    // scripts, macro-enabled Office formats or arbitrary archives.
    enum DocumentKind: String {
        case pdf, docx, xlsx, pptx

        static func identify(_ name: String) -> Self? {
            Self(rawValue: (name as NSString).pathExtension.lowercased())
        }

        var mimeType: String {
            switch self {
            case .pdf: return "application/pdf"
            case .docx: return "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
            case .xlsx: return "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
            case .pptx: return "application/vnd.openxmlformats-officedocument.presentationml.presentation"
            }
        }
    }

    static let documentByteLimit = 16 * 1024 * 1024

    static func documentBytes(_ data: Data, kind: DocumentKind) throws -> Data {
        guard data.count <= 24_000_000 else { throw LibraryReadError.tooLarge }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["error"] == nil || object["error"] is NSNull,
              let url = object["dataUrl"] as? String,
              let comma = url.firstIndex(of: ","),
              url[..<comma].lowercased() == "data:" + kind.mimeType + ";base64",
              let bytes = Data(base64Encoded: String(url[url.index(after: comma)...])) else {
            throw LibraryReadError.failed
        }
        guard bytes.count <= documentByteLimit else { throw LibraryReadError.tooLarge }
        // A signature is only a preliminary check; PDFKit/Quick Look still
        // need to parse the file. An extension alone is not evidence of type.
        let signature = kind == .pdf ? Data("%PDF-".utf8) : Data([0x50, 0x4b, 0x03, 0x04])
        guard bytes.starts(with: signature) else { throw LibraryReadError.failed }
        return bytes
    }

    // The original-byte export uses the same bounded authenticated transport.
    static let exportByteLimit = 16 * 1024 * 1024

    static func exportName(_ name: String) throws -> String {
        guard !name.isEmpty, name != ".", name != "..",
              name.utf8.count <= 240,
              !name.contains("/"), !name.contains("\\"),
              !name.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0) || CharacterSet.illegalCharacters.contains($0)
              }) else { throw LibraryReadError.failed }
        return name
    }

    static func checkExport(_ bytes: Data, response: URLResponse) throws {
        try check(response)
        guard bytes.count <= exportByteLimit else { throw LibraryReadError.tooLarge }
        guard let http = response as? HTTPURLResponse,
              let disposition = http.value(forHTTPHeaderField: "Content-Disposition"),
              disposition.split(separator: ";", maxSplits: 1).first?
                  .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "attachment",
              http.value(forHTTPHeaderField: "Content-Range") == nil else {
            throw LibraryReadError.failed
        }
        let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
        if (encoding == nil || encoding == "identity"), response.expectedContentLength >= 0,
           response.expectedContentLength != Int64(bytes.count) {
            throw LibraryReadError.failed
        }
    }

    static func visibleRows(_ rows: [HermesFileRow], query: String, ascending: Bool) -> [HermesFileRow] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return rows.filter { needle.isEmpty || $0.name.localizedStandardContains(needle) }
            .sorted { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                let order = lhs.name.localizedStandardCompare(rhs.name)
                if order == .orderedSame { return lhs.path < rhs.path }
                return ascending ? order == .orderedAscending : order == .orderedDescending
            }
    }

    static func check(_ response: URLResponse) throws {
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw LibraryReadError.failed }
        if [404, 405, 501].contains(status) { throw LibraryReadError.unsupported }
        if status == 413 { throw LibraryReadError.tooLarge }
        guard status == 200 else { throw LibraryReadError.failed }
    }
}

// An explicit delivery is a reference in the assistant's persisted reply,
// not proof that the underlying file still exists. Keep the original session
// and message identity, never substitute the currently open conversation.
struct LibraryArtifact: Identifiable, Equatable {
    let sessionID: String
    let messageID: String
    let sessionTitle: String
    let path: String
    let name: String
    let timestamp: Date?
    var id: String { sessionID + "\u{0}" + path }
    var isImage: Bool { LibraryPayload.isImage(name) }
    var row: HermesFileRow {
        HermesFileRow(path: path, name: name, isDirectory: false, size: nil)
    }

    func sameReference(as other: Self) -> Bool {
        sessionID == other.sessionID && messageID == other.messageID && path == other.path
    }
}

enum LibraryArtifactPolicy {
    static let maxSessions = 6
    static let maxMessages = 40
    static let maxArtifacts = 100
    static let maxThumbnails = 12

    static func thumbnailCandidates(_ records: [LibraryArtifact]) -> [LibraryArtifact] {
        Array(ordered(records).filter(\.isImage).prefix(maxThumbnails))
    }

    // Deliberately conservative subset of the host's explicit MEDIA delivery
    // syntax: entire lines outside code fences, with a known file extension.
    // No URL fetching, tool-output guessing, arbitrary prose path extraction
    // or inline binary blobs. The host still decides whether a read is allowed.
    static func deliveredPaths(_ text: String) -> [String] {
        guard text.utf8.count <= 256 * 1024 else { return [] }
        var fence: Character?
        var seen = Set<String>()
        var paths: [String] = []
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("~~~") || line.hasPrefix(String(repeating: String(UnicodeScalar(96)!), count: 3)) {
                if let marker = line.first {
                    if fence == marker { fence = nil } else if fence == nil { fence = marker }
                }
                continue
            }
            guard fence == nil, line.hasPrefix("MEDIA:") else { continue }
            var value = String(line.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
            if let quote = value.first, value.count >= 2,
               ["\"", "'", String(UnicodeScalar(96)!)].contains(String(quote)), value.last == quote {
                value = String(value.dropFirst().dropLast())
            }
            guard value.utf8.count <= 2048,
                  value.hasPrefix("/") || value.hasPrefix("~/") || value.hasPrefix("./"),
                  !value.hasPrefix("//"), !value.contains("://"), !value.contains("\\"),
                  !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                  !value.split(separator: "/").contains("..") else { continue }
            let name = (value as NSString).lastPathComponent
            guard (try? LibraryPayload.exportName(name)) != nil,
                  LibraryMediaKind.isIndexable(name),
                  seen.insert(value).inserted else { continue }
            paths.append(value)
            if paths.count >= maxArtifacts { break }
        }
        return paths
    }

    @MainActor static func records(_ data: Data, session: FeedContextSession, profile: String,
                                    messageLimit: Int = maxMessages) throws -> [LibraryArtifact] {
        guard FeedContextPolicy.validID(session.id),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["error"] == nil, object["session_id"] as? String == session.id,
              object["profile"] as? String == profile,
              let rows = object["messages"] as? [[String: Any]], rows.count <= messageLimit
        else { throw LibraryReadError.failed }
        var output: [LibraryArtifact] = []
        for row in rows.reversed() {
            guard row["role"] as? String == "assistant",
                  row["tool_calls"] == nil || row["tool_calls"] is NSNull || (row["tool_calls"] as? [Any])?.isEmpty == true,
                  let message = HermesChat.chatMessage(from: row), !message.isUser,
                  message.notice == nil, message.completion == nil,
                  let id = HermesChat.rowIdentity(row), !id.isEmpty, id.utf8.count <= 200
            else { continue }
            for path in deliveredPaths(message.text) {
                output.append(LibraryArtifact(sessionID: session.id, messageID: id, sessionTitle: session.title,
                    path: path, name: (path as NSString).lastPathComponent, timestamp: HermesChat.rowTime(row)))
                if output.count >= maxArtifacts { break }
            }
            if output.count >= maxArtifacts { break }
        }
        return ordered(output)
    }

    static func ordered(_ records: [LibraryArtifact]) -> [LibraryArtifact] {
        var seen = Set<String>()
        return Array(records.sorted {
            let a = $0.timestamp ?? .distantPast, b = $1.timestamp ?? .distantPast
            if a != b { return a > b }
            if $0.id != $1.id { return $0.id < $1.id }
            return $0.messageID < $1.messageID
        }.filter { seen.insert($0.id).inserted }.prefix(maxArtifacts))
    }
}

@MainActor private enum LibraryArtifactReader {
    static func read(_ path: String, query: [URLQueryItem] = [], scope: CocoSettingsScope,
                     connection: HermesConnection) async throws -> Data {
        guard !Task.isCancelled, scope.isCurrent(connection) else { throw CancellationError() }
        let (data, response) = try await LibraryTransport.read(path: path, query: scope.query + query,
                                                               scope: scope, connection: connection)
        guard !Task.isCancelled, scope.isCurrent(connection) else { throw CancellationError() }
        try LibraryPayload.check(response)
        return data
    }

    // Exact detail without the Feed freshness window, so older history stays
    // reachable. A session that is no longer listed (archived, hidden or not
    // interactive) is reported as unsupported, i.e. gone from the Library.
    static func exact(_ id: String, scope: CocoSettingsScope, connection: HermesConnection) async throws -> FeedContextSession {
        guard FeedContextPolicy.validID(id) else { throw LibraryReadError.failed }
        let data = try await read("api/sessions/\(id)", scope: scope, connection: connection)
        guard let session = try LibraryArtifactDiscovery.exactSession(data, key: id, profile: scope.profile) else {
            throw LibraryReadError.unsupported
        }
        return session
    }

    struct Window {
        let session: FeedContextSession
        let artifacts: [LibraryArtifact]
        let limited: Bool
    }

    static func window(_ id: String, scope: CocoSettingsScope, connection: HermesConnection) async throws -> Window {
        let session = try await exact(id, scope: scope, connection: connection)
        let data = try await read("api/sessions/\(id)/messages", query: [
            URLQueryItem(name: "order", value: "latest"),
            URLQueryItem(name: "limit", value: String(LibraryArtifactDiscovery.messagePageLimit)),
            URLQueryItem(name: "inline_images", value: "false"),
            URLQueryItem(name: "include_compacted", value: "false"),
            URLQueryItem(name: "tool_preview_chars", value: "1")
        ], scope: scope, connection: connection)
        let result = try LibraryArtifactPolicy.records(data, session: session, profile: scope.profile,
                                                       messageLimit: LibraryArtifactDiscovery.messagePageLimit)
        let verified = try await exact(id, scope: scope, connection: connection)
        guard verified == session else { throw LibraryReadError.failed }
        return Window(session: session, artifacts: result, limited: LibraryArtifactDiscovery.messageWindowLimited(data))
    }

    static func records(_ id: String, scope: CocoSettingsScope, connection: HermesConnection) async throws -> [LibraryArtifact] {
        try await window(id, scope: scope, connection: connection).artifacts
    }

    static func catalog(order: String, offset: Int, scope: CocoSettingsScope,
                        connection: HermesConnection) async throws -> LibraryArtifactDiscovery.CatalogPage {
        let data = try await read("api/sessions", query: [
            URLQueryItem(name: "order", value: order),
            URLQueryItem(name: "archived", value: "exclude"),
            URLQueryItem(name: "limit", value: String(LibraryArtifactDiscovery.sessionPageSize)),
            URLQueryItem(name: "offset", value: String(max(0, offset))),
            URLQueryItem(name: "min_messages", value: "1"),
            URLQueryItem(name: "sources", value: FeedContextPolicy.listSources.joined(separator: ","))
        ], scope: scope, connection: connection)
        return try LibraryArtifactDiscovery.catalogPage(data, profile: scope.profile)
    }

    /// Bounded image thumbnail for the gallery. A 404 is reported as missing
    /// so the cache drops any older copy instead of showing stale bytes.
    static func thumbnail(_ artifact: LibraryArtifact, scope: CocoSettingsScope,
                          connection: HermesConnection) async throws -> LibraryMediaFetch {
        guard !Task.isCancelled, scope.isCurrent(connection) else { throw CancellationError() }
        let (data, response) = try await LibraryTransport.read(path: "api/fs/read-data-url", query: scope.query + [
            URLQueryItem(name: "path", value: artifact.path),
            URLQueryItem(name: "session_id", value: artifact.sessionID)
        ], scope: scope, connection: connection)
        guard !Task.isCancelled, scope.isCurrent(connection) else { throw CancellationError() }
        if (response as? HTTPURLResponse)?.statusCode == 404 { return .missing }
        try LibraryPayload.check(response)
        let jpeg = try await Task.detached(priority: .utility) {
            let bytes = try LibraryPayload.imageBytes(data)
            guard let image = AttachmentImages.decode(bytes, longestSide: 320),
                  let encoded = image.jpegData(compressionQuality: 0.82) else { throw LibraryReadError.failed }
            return encoded
        }.value
        return .bytes(jpeg, nil)
    }

    /// Optional change evidence from `/api/fs/stat`; nil when unavailable.
    static func validator(path: String, sessionID: String?, scope: CocoSettingsScope,
                          connection: HermesConnection) async -> LibraryMediaValidator? {
        var query = scope.query + [URLQueryItem(name: "path", value: path)]
        if let sessionID { query.append(URLQueryItem(name: "session_id", value: sessionID)) }
        guard let (data, response) = try? await LibraryTransport.read(path: "api/fs/stat", query: query,
                                                                       scope: scope, connection: connection),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? LibraryMediaValidator.stat(data)
    }

    /// The bounded original bytes, read through the authenticated connection.
    static func original(path: String, sessionID: String?, scope: CocoSettingsScope,
                         connection: HermesConnection, validator: LibraryMediaValidator?) async throws -> LibraryMediaFetch {
        var query = scope.query + [URLQueryItem(name: "path", value: path)]
        if let sessionID { query.append(URLQueryItem(name: "session_id", value: sessionID)) }
        guard !Task.isCancelled, scope.isCurrent(connection) else { throw CancellationError() }
        let (bytes, response) = try await LibraryTransport.read(path: "api/fs/download", query: query,
                                                                scope: scope, connection: connection)
        guard !Task.isCancelled, scope.isCurrent(connection) else { throw CancellationError() }
        if (response as? HTTPURLResponse)?.statusCode == 404 { return .missing }
        try LibraryPayload.checkExport(bytes, response: response)
        return .bytes(bytes, validator ?? LibraryMediaValidator(etag: nil, size: bytes.count))
    }

    static func validate(_ artifact: LibraryArtifact, scope: CocoSettingsScope,
                         connection: HermesConnection) async throws {
        let current = try await records(artifact.sessionID, scope: scope, connection: connection)
        guard current.contains(where: { $0.sameReference(as: artifact) }) else { throw LibraryReadError.failed }
    }
}

@MainActor private enum LibraryTransport {
    static func read(path: String, query: [URLQueryItem], scope: CocoSettingsScope,
                     connection: HermesConnection) async throws -> (Data, URLResponse) {
        guard !Task.isCancelled, scope.isCurrent(connection) else { throw CancellationError() }
#if DEBUG
        if CommandLine.arguments.contains("-libraryAcceptanceFixture") {
            guard scope.server.address == "https://library-fixture.invalid",
                  scope.profile == "default",
                  query.contains(where: { $0.name == "profile" && $0.value == scope.profile }) else {
                throw LibraryReadError.failed
            }
            return try LibraryFixture.read(path, query: query)
        }
#endif
        return try await connection.signedRequest(path: path, query: query, stored: scope.server)
    }
}

#if DEBUG
// Synthetic read-only inputs for the actual Library views. Never fall through
// to the network when this explicitly selected fixture is running.
@MainActor private enum LibraryFixture {
    static let stamp = Date().timeIntervalSince1970 - 60
    static func read(_ path: String, query: [URLQueryItem]) throws -> (Data, URLResponse) {
        let session: [String: Any] = ["id": "library-fixture", "title": "Design project",
            "source": "desktop", "profile": "default", "hidden": false,
            "archived": false, "last_active": stamp]
        let messages: [[String: Any]] = [
            ["role": "assistant", "row_id": 1, "timestamp": stamp,
             "content": "MEDIA: /workspace/Poster.png\nMEDIA: /workspace/Notes.txt"]
        ]
        let target = query.first(where: { $0.name == "path" })?.value
        let sessionID = query.first(where: { $0.name == "session_id" })?.value
        var headers = ["Content-Type": "application/json"]
        let data: Data
        switch path {
        case "api/fs/default-cwd":
            data = try JSONSerialization.data(withJSONObject: ["cwd": "/workspace"])
        case "api/fs/list":
            guard target == "/workspace" else { throw LibraryReadError.failed }
            data = try JSONSerialization.data(withJSONObject: ["entries": [
                ["path": "/workspace/Notes.txt", "name": "Notes.txt", "isDirectory": false, "size": 24],
                ["path": "/workspace/Poster.png", "name": "Poster.png", "isDirectory": false]
            ]])
        case "api/sessions":
            data = try JSONSerialization.data(withJSONObject: ["sessions": [session]])
        case "api/sessions/library-fixture":
            data = try JSONSerialization.data(withJSONObject: session)
        case "api/sessions/library-fixture/messages":
            data = try JSONSerialization.data(withJSONObject: [
                "session_id": "library-fixture", "profile": "default", "messages": messages
            ])
        case "api/fs/read-data-url":
            guard target == "/workspace/Poster.png", sessionID == "library-fixture" || sessionID == nil else {
                throw LibraryReadError.failed
            }
            let image = UIGraphicsImageRenderer(size: CGSize(width: 80, height: 80)).image { context in
                UIColor.systemTeal.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 80, height: 80))
            }
            guard let png = image.pngData() else { throw LibraryReadError.failed }
            data = try JSONSerialization.data(withJSONObject: ["dataUrl": "data:image/png;base64," + png.base64EncodedString()])
        case "api/fs/read-text":
            guard target == "/workspace/Notes.txt", sessionID == "library-fixture" || sessionID == nil else {
                throw LibraryReadError.failed
            }
            data = try JSONSerialization.data(withJSONObject: ["text": "Synthetic library notes.", "binary": false])
        case "api/fs/download":
            guard target == "/workspace/Notes.txt", sessionID == "library-fixture" || sessionID == nil else {
                throw LibraryReadError.failed
            }
            data = Data("Synthetic library notes.".utf8)
            headers = ["Content-Type": "text/plain", "Content-Disposition": "attachment; filename=Notes.txt",
                       "Content-Length": String(data.count)]
        default: throw LibraryReadError.unsupported
        }
        guard let url = URL(string: "https://library-fixture.invalid/" + path),
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                             headerFields: headers) else { throw LibraryReadError.failed }
        return (data, response)
    }
}
#endif

extension LibraryArtifactScope {
    /// The durable owner for a settings scope, or nil when the host did not
    /// report an installation identity (or a DEBUG fixture is running).
    static func durable(_ scope: CocoSettingsScope) -> LibraryArtifactScope? {
#if DEBUG
        if CommandLine.arguments.contains("-libraryAcceptanceFixture") { return nil }
#endif
        return LibraryArtifactScope(server: scope.server, profile: scope.profile)
    }

    static func resolve(_ scope: CocoSettingsScope) -> LibraryArtifactScope {
        durable(scope) ?? LibraryArtifactScope(ephemeralAddress: scope.server.address,
                                               username: scope.server.username, profile: scope.profile)
    }
}

// Artifact history derived from explicit deliveries across the profile's
// chats. Recent chats refresh on entry; older chats are discovered in
// bounded steps and coverage is always disclosed.
private struct LibraryMediaView: View {
    @EnvironmentObject private var connection: HermesConnection
    @EnvironmentObject private var chat: HermesChat
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private enum Pass: Equatable { case refresh, older, retry }
    private struct Run: Equatable {
        let id = UUID()
        let pass: Pass
    }
    @State private var run: Run?
    @State private var indexedScope: CocoSettingsScope?
    @State private var owner: LibraryArtifactScope?
    @State private var snapshot: LibraryArtifactIndexSnapshot?
    @State private var failed = false
    @State private var passFailed = false
    @State private var query = ""
    @State private var filter = LibraryMediaFilter.all
    @State private var visibleLimit = LibraryArtifactIndexSnapshot.pageSize
    @State private var thumbnailRequest: UUID?
    @State private var thumbnails: [String: UIImage] = [:]
    @State private var posters: [String: UIImage] = [:]
    @State private var thumbnailFailures = 0
    var onOpen: (LibraryArtifact, CocoSettingsScope) -> Void

    static let thumbnailsPerRun = 24

    private var scope: CocoSettingsScope? { CocoSettingsScope(connection) }
    private struct EntryKey: Equatable {
        let scope: CocoSettingsScope?
        let active: Bool
    }
    private struct ThumbnailKey: Equatable {
        let query: String
        let filter: LibraryMediaFilter
        let limit: Int
        let count: Int
    }
    private var current: LibraryArtifactIndexSnapshot? {
        guard let scope, indexedScope == scope else { return nil }
        return snapshot
    }
    private var page: LibraryArtifactPage? {
        current?.query(LibraryArtifactQuery(text: query, filter: filter, offset: 0, limit: visibleLimit))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if scope == nil {
                notice("Connect to Hermes to see media from your conversations.")
            } else if let index = current, let page {
                controls
                coverage(index.coverage)
                if page.items.isEmpty {
                    if !query.isEmpty || filter != .all {
                        notice("No matching media.")
                    } else {
                        notice(index.coverage.isComplete ? "No media found in your chats."
                                                         : "No media found in the chats searched so far.")
                    }
                } else {
                    results(page)
                }
            } else if failed {
                notice("Recent media could not be loaded.")
                Button("Try again") { start(.refresh) }
                    .buttonStyle(.plain).frame(minHeight: 44)
                    .accessibilityIdentifier("library.media.refresh")
            } else {
                ProgressView("Finding recent files…").frame(maxWidth: .infinity).padding(.vertical, 30)
            }
        }
        .task(id: EntryKey(scope: scope, active: scenePhase == .active)) {
            clear()
            if scenePhase == .active, let scope { await open(scope) }
        }
        .onDisappear { clear(invalidating: owner?.isDurable == false) }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            thumbnails = [:]
            posters = [:]
            Task { await LibraryMediaCache.shared.purgeMemory() }
        }
        .onChange(of: ThumbnailKey(query: query, filter: filter, limit: visibleLimit, count: current?.count ?? 0)) { _, _ in
            if current != nil { thumbnailRequest = UUID() }
        }
        .onChange(of: query) { _, _ in visibleLimit = LibraryArtifactIndexSnapshot.pageSize }
        .onChange(of: filter) { _, _ in visibleLimit = LibraryArtifactIndexSnapshot.pageSize }
        .task(id: thumbnailRequest) {
            guard let token = thumbnailRequest, let scope else { return }
            await loadThumbnails(token, scope: scope)
        }
        .task(id: run) {
            guard let run, let scope else { return }
            await discover(run, scope: scope)
        }
    }

    // MARK: Controls

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("Search media", text: $query)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("library.media.search")
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary).frame(width: 44, height: 44)
                    }.buttonStyle(.plain).accessibilityLabel("Clear search")
                }
            }
            .padding(.leading, 14).padding(.trailing, 6)
            .frame(minHeight: 44)
            .background(Color.surface, in: RoundedRectangle(cornerRadius: 16))
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(LibraryMediaFilter.allCases) { item in
                        Button {
                            if reduceMotion { filter = item }
                            else { withAnimation(.ui) { filter = item } }
                        } label: {
                            Text(item.title).font(.subheadline.weight(.medium))
                                .padding(.horizontal, 14)
                                .frame(minHeight: 36)
                                .background(filter == item ? Color.surfaceRaised : Color.surface, in: Capsule())
                                .overlay {
                                    if filter == item {
                                        Capsule().strokeBorder(Color.secondary.opacity(0.35), lineWidth: 1)
                                    }
                                }
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(filter == item ? .isSelected : [])
                        .accessibilityIdentifier("library.media.filter." + item.rawValue)
                    }
                }
            }
        }
    }

    @ViewBuilder private func coverage(_ coverage: ArtifactIndexCoverage) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: coverage.isComplete ? "checkmark.circle" : "info.circle")
                .accessibilityHidden(true)
            Text(coverage.summary)
            Spacer(minLength: 4)
        }
        .font(.footnote).foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("library.media.coverage")
        if run != nil {
            ProgressView().frame(maxWidth: .infinity, alignment: .leading).frame(minHeight: 44)
                .accessibilityLabel("Searching chats")
        } else {
            if passFailed {
                Text("The last search could not be completed.").font(.footnote).foregroundStyle(.secondary)
            }
            switch coverage.truncatedReason {
            case .moreSessions?, .notStarted?:
                Button("Search older chats", systemImage: "clock.arrow.circlepath") { start(.older) }
                    .font(.footnote.weight(.medium)).frame(minHeight: 44)
                    .accessibilityIdentifier("library.media.older")
            case .sessionFailures?:
                Button("Try unread chats again", systemImage: "arrow.clockwise") { start(.retry) }
                    .font(.footnote.weight(.medium)).frame(minHeight: 44)
                    .accessibilityIdentifier("library.media.retry")
            default:
                EmptyView()
            }
        }
    }

    @ViewBuilder private func results(_ page: LibraryArtifactPage) -> some View {
        let images = page.items.filter { $0.kind == .image }
        let files = page.items.filter { $0.kind != .image }
        if !images.isEmpty {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2),
                                      count: dynamicTypeSize.isAccessibilitySize ? 1 : 3), spacing: 2) {
                ForEach(images) { item in
                    Button { openItem(item) } label: {
                        Color.surface
                            .aspectRatio(1, contentMode: .fit)
                            .overlay {
                                if let image = thumbnails[item.id.rawValue] {
                                    GeometryReader { geo in
                                        Image(uiImage: image).resizable().scaledToFill()
                                            .frame(width: geo.size.width, height: geo.size.height)
                                            .clipped()
                                    }
                                } else {
                                    Image(systemName: "photo").font(.title2).foregroundStyle(.secondary)
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(item.name + ", " + item.sessionTitle)
                    .accessibilityValue(thumbnails[item.id.rawValue] == nil ? "Preview not loaded" : "Preview loaded")
                    .accessibilityIdentifier("library.media.image." + item.name)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            if thumbnailFailures > 0 {
                Text("Some previews are unavailable. Tap a file to open it.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        if !files.isEmpty {
            Text("Files").font(.headline)
        }
        ForEach(files) { item in
            Button { openItem(item) } label: {
                HStack(spacing: 12) {
                    Group {
                        if let poster = posters[item.id.rawValue] {
                            Image(uiImage: poster).resizable().scaledToFill()
                                .frame(width: 48, height: 48).clipped()
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                        } else {
                            Image(systemName: Self.icon(item.kind))
                                .font(.system(size: 24))
                                .foregroundStyle(.secondary)
                                .frame(width: 48, height: 48)
                                .background(Color.surface, in: RoundedRectangle(cornerRadius: 12))
                        }
                    }
                    .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.name).font(.body.weight(.medium)).lineLimit(2)
                        Label(item.sessionTitle, systemImage: "bubble.left")
                            .font(.caption.weight(.medium)).foregroundStyle(.secondary).lineLimit(1)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Color.surface, in: Capsule())
                    }
                    Spacer(minLength: 4)
                    if let stamp = item.timestamp {
                        Text(stamp, style: .date).font(.caption).foregroundStyle(.secondary)
                    }
                }.frame(minHeight: 56).contentShape(Rectangle())
            }.buttonStyle(.plain)
             .accessibilityLabel(item.name + ", " + Self.kindLabel(item.kind) + ", from " + item.sessionTitle)
             .accessibilityIdentifier("library.media.file." + item.name)
            Divider().opacity(0.45)
        }
        if let next = page.nextOffset {
            Button("Show more (\(page.totalMatches - next) remaining)") {
                visibleLimit += LibraryArtifactIndexSnapshot.pageSize
            }
            .font(.callout.weight(.medium)).frame(maxWidth: .infinity, minHeight: 44)
            .accessibilityIdentifier("library.media.more")
        }
    }

    static func icon(_ kind: LibraryMediaKind) -> String {
        switch kind {
        case .image: return "photo"
        case .video: return "film"
        case .audio: return "waveform"
        case .document: return "doc.richtext"
        case .code: return "chevron.left.forwardslash.chevron.right"
        case .other: return "doc"
        }
    }

    static func kindLabel(_ kind: LibraryMediaKind) -> String {
        switch kind {
        case .image: return "Image"
        case .video: return "Video"
        case .audio: return "Audio"
        case .document: return "Document"
        case .code: return "Code"
        case .other: return "File"
        }
    }

    private func notice(_ message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "photo.on.rectangle").font(.system(size: 30)).foregroundStyle(.secondary)
            Text(message).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }.frame(maxWidth: .infinity).padding(.vertical, 24)
    }

    // MARK: Lifecycle

    private func openItem(_ item: LibraryIndexedArtifact) {
        guard let scope, indexedScope == scope, scope.isCurrent(connection),
              current?.artifact(item.id) == item else { return }
        onOpen(item.artifact, scope)
    }

    private func clear(invalidating: Bool = true) {
        if invalidating, let owner {
            let digest = owner.digest, ephemeral = !owner.isDurable
            Task { await LibraryMediaCache.shared.invalidate(scope: digest, removingDisk: ephemeral) }
        }
        run = nil
        thumbnailRequest = nil
        thumbnails = [:]
        posters = [:]
        thumbnailFailures = 0
        indexedScope = nil
        owner = nil
        snapshot = nil
        failed = false
        passFailed = false
        visibleLimit = LibraryArtifactIndexSnapshot.pageSize
    }

    @MainActor private func open(_ target: CocoSettingsScope) async {
        guard target.isCurrent(connection) else { return }
        let resolved = LibraryArtifactScope.resolve(target)
        let stored = await Task.detached(priority: .userInitiated) {
            LibraryArtifactIndexStore.standard.load(resolved)
        }.value
        guard !Task.isCancelled, target.isCurrent(connection) else { return }
        owner = resolved
        indexedScope = target
        if let stored { snapshot = stored }
        run = Run(pass: .refresh)
    }

    private func start(_ pass: Pass) {
        guard let scope, scope.isCurrent(connection) else { return }
        if owner == nil || indexedScope != scope {
            clear()
            Task { await open(scope) }
            return
        }
        failed = false
        run = Run(pass: pass)
    }

    @MainActor private func discover(_ token: Run, scope target: CocoSettingsScope) async {
        func live() -> Bool { !Task.isCancelled && run == token && target.isCurrent(connection) && indexedScope == target }
        guard live(), let owner else { return }
        var index = snapshot ?? LibraryArtifactIndexSnapshot(scope: owner)
        guard index.scope == owner else { return }
        do {
            switch token.pass {
            case .refresh:
                var page = try await LibraryArtifactReader.catalog(order: "recent", offset: 0,
                                                                   scope: target, connection: connection).sessions
                guard live() else { return }
                if let key = chat.mainKey, FeedContextPolicy.validID(key),
                   let main = try? await LibraryArtifactReader.exact(key, scope: target, connection: connection) {
                    page.removeAll { $0.id == key }
                    page.insert(main, at: 0)
                }
                try await scan(page, scope: target, into: &index, live: live)
                if index.cursor.nextOffset == 0 && !index.cursor.reachedEnd {
                    try await older(&index, scope: target, live: live)
                }
            case .older:
                try await older(&index, scope: target, live: live)
            case .retry:
                let failedIDs = index.failedSessionIDs.sorted()
                for id in failedIDs.prefix(LibraryArtifactDiscovery.sessionPageSize) {
                    guard live() else { return }
                    try await scanOne(id: id, scope: target, into: &index, live: live)
                }
            }
            guard live() else { return }
            publish(index, failedPass: false)
        } catch {
            guard live() else { return }
            if snapshot == nil && index.coverage.sessionsScanned == 0 {
                failed = true
                run = nil
            } else {
                publish(index, failedPass: true)
            }
        }
    }

    @MainActor private func older(_ index: inout LibraryArtifactIndexSnapshot, scope target: CocoSettingsScope,
                                  live: () -> Bool) async throws {
        let offset = index.cursor.nextOffset
        let page = try await LibraryArtifactReader.catalog(order: "created", offset: offset,
                                                           scope: target, connection: connection)
        guard live() else { throw CancellationError() }
        try await scan(page.sessions, scope: target, into: &index, live: live)
        index.recordCatalogPage(offset: offset, returned: page.returned,
                                limit: LibraryArtifactDiscovery.sessionPageSize, total: page.total)
    }

    @MainActor private func scan(_ sessions: [FeedContextSession], scope target: CocoSettingsScope,
                                 into index: inout LibraryArtifactIndexSnapshot, live: () -> Bool) async throws {
        for session in sessions where index.needsScan(session) {
            guard live() else { throw CancellationError() }
            try await scanOne(id: session.id, scope: target, into: &index, live: live)
        }
    }

    @MainActor private func scanOne(id: String, scope target: CocoSettingsScope,
                                    into index: inout LibraryArtifactIndexSnapshot, live: () -> Bool) async throws {
        do {
            let window = try await LibraryArtifactReader.window(id, scope: target, connection: connection)
            guard live() else { throw CancellationError() }
            index.ingest(session: window.session, artifacts: window.artifacts, messageWindowLimited: window.limited)
        } catch is CancellationError {
            throw CancellationError()
        } catch LibraryReadError.unsupported {
            guard live() else { throw CancellationError() }
            index.remove(sessionID: id)
        } catch {
            guard live() else { throw CancellationError() }
            index.recordFailure(sessionID: id)
        }
    }

    @MainActor private func publish(_ index: LibraryArtifactIndexSnapshot, failedPass: Bool) {
        snapshot = index
        passFailed = failedPass
        failed = false
        run = nil
        thumbnailRequest = UUID()
        let saved = index
        Task.detached(priority: .utility) { try? LibraryArtifactIndexStore.standard.save(saved) }
    }

    @MainActor private func loadThumbnails(_ token: UUID, scope target: CocoSettingsScope) async {
        func live() -> Bool {
            !Task.isCancelled && thumbnailRequest == token && indexedScope == target && target.isCurrent(connection)
        }
        guard live(), let page else { return }
        let host = connection
        let missingImages = page.items.filter { $0.kind == .image && thumbnails[$0.id.rawValue] == nil }
        for item in missingImages.prefix(Self.thumbnailsPerRun) {
            guard live() else { return }
            let artifact = item.artifact
            do {
                let expected = await LibraryArtifactReader.validator(path: item.path, sessionID: item.sessionID,
                                                                     scope: target, connection: host)
                guard live() else { return }
                let data = try await LibraryMediaCache.shared.data(for: LibraryMediaCacheKey(item.id, variant: .thumbnail),
                                                                   expected: expected) {
                    let fetched = try await LibraryArtifactReader.thumbnail(artifact, scope: target, connection: host)
                    if case let .bytes(bytes, _) = fetched { return .bytes(bytes, expected) }
                    return fetched
                }
                guard live() else { return }
                guard let image = UIImage(data: data) else { throw LibraryReadError.failed }
                thumbnails[item.id.rawValue] = image
            } catch {
                guard live() else { return }
                thumbnailFailures += 1
            }
        }
        // Video poster frames are only shown when a playback already produced
        // them; listing never downloads whole videos.
        for item in page.items where item.kind == .video && posters[item.id.rawValue] == nil {
            guard live() else { return }
            if let data = await LibraryMediaCache.shared.cached(LibraryMediaCacheKey(item.id, variant: .poster)),
               let image = UIImage(data: data) {
                posters[item.id.rawValue] = image
            }
        }
        guard live() else { return }
        thumbnailRequest = nil
    }
}

struct LibraryView: View {
    var optionsRequest: UUID = UUID()
    @State private var showOptions = false
    @State private var showSearch = false
    private enum Segment: String, CaseIterable { case files = "Files", media = "Media" }
    private struct ReadKey: Equatable {
        let scope: CocoSettingsScope?
        let path: String
        let reload: UUID
    }
    private struct Preview: Identifiable {
        let file: HermesFileRow
        let scope: CocoSettingsScope
        var artifact: LibraryArtifact? = nil
        var id: String { artifact?.id ?? file.path }
    }

    @State private var mediaReload = UUID()
    @State private var segment = Segment.files
    @Namespace private var selection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var connection: HermesConnection
    @State private var navigationScope: CocoSettingsScope?
    @State private var folderStack: [String] = []
    @State private var loadedKey: ReadKey?
    @State private var rows: [HermesFileRow] = []
    @State private var status: CocoSettingsReadStatus = .loading
    @State private var requestID = UUID()
    @State private var reload = UUID()
    @State private var viewerFile: Preview?
    @State private var search = ""
    @State private var ascending = true

    private var scope: CocoSettingsScope? { CocoSettingsScope(connection) }
    private var key: ReadKey {
        ReadKey(scope: scope, path: navigationScope == scope ? (folderStack.last ?? "") : "", reload: reload)
    }

    var body: some View {
        TabPage(spacing: 18) {
            HStack(spacing: 0) {
                ForEach(Segment.allCases, id: \.self) { item in
                    Button {
                        if reduceMotion { segment = item }
                        else { withAnimation(.ui) { segment = item } }
                    } label: {
                        Text(item.rawValue).font(.body.weight(.medium))
                            .frame(maxWidth: .infinity, minHeight: 36)
                            .background {
                                if segment == item {
                                    Capsule().fill(Color.surfaceRaised)
                                        .matchedGeometryEffect(id: "segment", in: selection)
                                }
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilitySelected(segment == item)
                    .accessibilityIdentifier("library.segment." + item.rawValue.lowercased())
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.surface, in: Capsule())

            switch segment {
            case .files: files
            case .media:
                LibraryMediaView { artifact, target in
                    guard target.isCurrent(connection) else { return }
                    viewerFile = Preview(file: artifact.row, scope: target, artifact: artifact)
                }.id(mediaReload)
            }
        }
        .task(id: key) { await load(key) }
        .onChange(of: scope) { _, _ in
            viewerFile = nil
            search = ""
            ascending = true
            showOptions = false
            showSearch = false
        }
        .onChange(of: optionsRequest) { _, _ in
            if let scope, scope.isCurrent(connection) { showOptions = true }
        }
        .confirmationDialog("Library", isPresented: $showOptions, titleVisibility: .visible) {
            if segment == .files {
                Button(showSearch ? "Hide search" : "Search files") {
                    showSearch.toggle()
                    if !showSearch { search = "" }
                }
                Button("Sort by name, A to Z") { ascending = true }
                Button("Sort by name, Z to A") { ascending = false }
                Button("Refresh files") { reload = UUID() }
            } else {
                Button("Refresh media") { mediaReload = UUID() }
            }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(item: $viewerFile) { preview in
            FileTextView(file: preview.file, scope: preview.scope, artifact: preview.artifact)
                .environmentObject(connection)
        }
    }

    @ViewBuilder private var files: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let scope, navigationScope == scope, !folderStack.isEmpty {
                Button {
                    folderStack.removeLast()
                    search = ""
                    reload = UUID()
                } label: {
                    Label("Back", systemImage: "chevron.left").font(.callout.weight(.medium))
                        .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
            }
            if scope == nil {
                notice("Connect to Hermes to see your files.", icon: "folder")
            } else if loadedKey != key || status == .loading {
                ProgressView("Loading files…").frame(maxWidth: .infinity).padding(.vertical, 24)
            } else if status == .ready {
                if rows.isEmpty {
                    notice("This folder is empty.", icon: "folder")
                } else {
                    if showSearch { searchControls }
                    let matches = LibraryPayload.visibleRows(rows, query: search, ascending: ascending)
                    if matches.isEmpty {
                        notice("No matching files in this folder.", icon: "magnifyingglass")
                    } else {
                        ForEach(matches) { row in
                            fileRow(row)
                        }
                    }
                }
            } else if status == .unsupported {
                notice("File browsing is not available on this host.", icon: "folder")
            } else {
                notice("Could not load this folder.", icon: "folder")
                Button("Try again") { reload = UUID() }.frame(minHeight: 44)
            }
            if scope != nil, loadedKey == key, status == .ready {
                Button { reload = UUID() } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                        .font(.footnote).foregroundStyle(.secondary)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
            }
        }
    }

    private var searchControls: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search this folder", text: $search)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("library.search")
                if !search.isEmpty {
                    Button { search = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary).frame(width: 44, height: 44)
                    }.buttonStyle(.plain).accessibilityLabel("Clear search")
                }
            }
            .padding(.leading, 14).padding(.trailing, 6)
            .frame(minHeight: 44)
            .background(Color.surface, in: RoundedRectangle(cornerRadius: 16))
            Menu {
                Button { ascending = true } label: {
                    if ascending { Label("Name, A to Z", systemImage: "checkmark") }
                    else { Text("Name, A to Z") }
                }
                Button { ascending = false } label: {
                    if !ascending { Label("Name, Z to A", systemImage: "checkmark") }
                    else { Text("Name, Z to A") }
                }
            } label: {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.body.weight(.medium)).frame(width: 44, height: 44)
                    .background(Color.surface, in: Circle())
            }
            .accessibilityLabel("Sort files")
        }
    }

    private func notice(_ message: String, icon: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 30)).foregroundStyle(.secondary)
            Text(message).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 32)
    }

    private func openRow(_ row: HermesFileRow) {
        guard let scope, loadedKey == key, status == .ready, scope.isCurrent(connection),
              rows.contains(where: { $0.path == row.path }) else { return }
        if row.isDirectory {
            folderStack.append(row.path)
            search = ""
            reload = UUID()
        } else {
            viewerFile = Preview(file: row, scope: scope)
        }
    }

    private func fileRow(_ row: HermesFileRow) -> some View {
        HStack(spacing: 0) {
            Button { openRow(row) } label: {
                HStack(spacing: 10) {
                    ZStack {
                        if !row.isDirectory && fileKind(row.name) == "MD" {
                            Image(systemName: "doc.fill")
                                .font(.system(size: 30)).foregroundStyle(.gray.gradient)
                            Text("MD").font(.system(size: 8, weight: .bold)).foregroundStyle(.white)
                                .offset(y: 5)
                        } else {
                            Image(systemName: fileIcon(row))
                                .font(.system(size: 27, weight: .medium))
                                .symbolRenderingMode(.hierarchical)
                                .foregroundStyle(row.isDirectory ? Color.blue.gradient : Color.secondary.gradient)
                        }
                    }.frame(width: 44, height: 44).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(row.name).font(.body.weight(.medium)).lineLimit(1)
                        Text(fileSubtitle(row)).font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                }
                .frame(minHeight: 56).contentShape(Rectangle())
            }.buttonStyle(.plain)
            Menu {
                Button(row.isDirectory ? "Open folder" : "Open file") { openRow(row) }
                Button("Copy name") {
                    guard let scope, scope.isCurrent(connection), loadedKey == key,
                          status == .ready, rows.contains(where: { $0.path == row.path }) else { return }
                    UIPasteboard.general.setItems([["public.utf8-plain-text": row.name]], options: [.localOnly: true])
                }
            } label: {
                Image(systemName: "ellipsis").rotationEffect(.degrees(90))
                    .font(.body.weight(.medium)).foregroundStyle(.secondary)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }.accessibilityLabel("Options for " + row.name)
        }.frame(minHeight: 56)
    }

    private func fileIcon(_ row: HermesFileRow) -> String {
        if row.isDirectory { return "folder.fill" }
        if LibraryPayload.isImage(row.name) { return "photo" }
        switch (row.name as NSString).pathExtension.lowercased() {
        case "pdf", "docx": return "doc.richtext"
        case "xlsx": return "tablecells"
        case "pptx": return "rectangle.on.rectangle"
        case "mp3", "m4a", "wav", "flac", "aac": return "waveform"
        case "mp4", "mov", "m4v", "webm": return "film"
        case "zip", "tar", "gz", "7z": return "archivebox"
        default: return "doc.text.fill"
        }
    }

    private func fileSubtitle(_ row: HermesFileRow) -> String {
        if row.isDirectory { return "Folder" }
        let kind = fileKind(row.name)
        guard let size = row.size, size >= 0 else { return kind }
        return kind + " · " + ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
    }

    private func fileKind(_ name: String) -> String {
        let ext = (name as NSString).pathExtension.uppercased()
        return ext.isEmpty ? "File" : ext
    }

    @MainActor private func load(_ target: ReadKey) async {
        guard !Task.isCancelled, key == target else { return }
        let request = UUID()
        requestID = request
        rows = []
        loadedKey = target
        status = .loading
        if navigationScope != target.scope {
            navigationScope = target.scope
            folderStack = []
            viewerFile = nil
        }
        guard let captured = target.scope, captured.isCurrent(connection) else { return }
        do {
            // Resolve the selected profile's actual starting folder, never a
            // previously opened path from a different profile or server.
            var path = target.path
            if path.isEmpty {
                let (data, response) = try await LibraryTransport.read(
                    path: "api/fs/default-cwd", query: captured.query, scope: captured, connection: connection)
                guard requestID == request, key == target, captured.isCurrent(connection) else { return }
                try LibraryPayload.check(response)
                guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let cwd = object["cwd"] as? String, !cwd.isEmpty else { throw LibraryReadError.failed }
                path = cwd
            }
            let (data, response) = try await LibraryTransport.read(
                path: "api/fs/list", query: captured.query + [URLQueryItem(name: "path", value: path)],
                scope: captured, connection: connection)
            guard requestID == request, key == target, captured.isCurrent(connection) else { return }
            try LibraryPayload.check(response)
            rows = try LibraryPayload.rows(data)
            status = .ready
        } catch {
            guard requestID == request, key == target, captured.isCurrent(connection) else { return }
            status = (error as? LibraryReadError) == .unsupported ? .unsupported : .failed
        }
    }
}

/// A transient, protected local copy for Quick Look or explicit sharing.
/// A validated single filename is contained in an isolated random directory.
/// The native controller keeps ownership until its presentation is released.
final class LibraryDocumentFile: Identifiable {
    let id = UUID()
    let url: URL
    private let directory: URL

    convenience init(bytes: Data, kind: LibraryPayload.DocumentKind) throws {
        try self.init(bytes: bytes, filename: "Document." + kind.rawValue)
    }

    init(bytes: Data, filename: String) throws {
        let name = try LibraryPayload.exportName(filename)
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("coco-preview-" + UUID().uuidString, isDirectory: true)
        let file = folder.appendingPathComponent(name, isDirectory: false)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                attributes: [.protectionKey: FileProtectionType.complete])
            var excluded = folder
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try excluded.setResourceValues(values)
            try bytes.write(to: file, options: [.atomic, .completeFileProtection])
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        directory = folder
        url = file
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

private struct LibraryPDFView: UIViewRepresentable {
    let document: PDFDocument

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.backgroundColor = .secondarySystemBackground
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.autoScales = true
        view.document = document
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {
        if view.document !== document { view.document = document; view.autoScales = true }
    }

    static func dismantleUIView(_ view: PDFView, coordinator: ()) {
        view.document = nil
    }
}

private struct LibraryOfficeView: UIViewControllerRepresentable {
    let file: LibraryDocumentFile

    final class Coordinator: NSObject, QLPreviewControllerDataSource, QLPreviewControllerDelegate {
        var file: LibraryDocumentFile
        init(file: LibraryDocumentFile) { self.file = file }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            file.url as NSURL
        }
        func previewController(_ controller: QLPreviewController,
                               editingModeFor previewItem: any QLPreviewItem) -> QLPreviewItemEditingMode {
            .disabled
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(file: file) }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {
        if context.coordinator.file !== file {
            context.coordinator.file = file
            controller.reloadData()
        }
    }

    static func dismantleUIViewController(_ controller: QLPreviewController, coordinator: Coordinator) {
        controller.dataSource = nil
        controller.delegate = nil
        // Keep the file alive until the coordinator itself is released.
    }
}

private struct LibraryShareView: UIViewControllerRepresentable {
    let file: LibraryDocumentFile
    var onFinish: () -> Void

    final class Coordinator {
        let file: LibraryDocumentFile
        init(file: LibraryDocumentFile) { self.file = file }
    }

    func makeCoordinator() -> Coordinator { Coordinator(file: file) }

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [context.coordinator.file.url],
                                                  applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in
            Task { @MainActor in onFinish() }
        }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// Read-only preview bound to the exact server, profile and auth generation.
struct FileTextView: View {
    let file: HermesFileRow
    let scope: CocoSettingsScope
    var artifact: LibraryArtifact? = nil
    @EnvironmentObject private var connection: HermesConnection
    @Environment(\.dismiss) private var dismiss
    @State private var preview: LibraryPayload.TextPreview?
    @State private var image: UIImage?
    @State private var pdf: PDFDocument?
    @State private var office: LibraryDocumentFile?
    @State private var exportRequest: UUID?
    @State private var exportFile: LibraryDocumentFile?
    @State private var exportFailure: String?
    @State private var failure: String?
    @State private var reload = UUID()
    @State private var mediaFile: LibraryDocumentFile?
    @State private var poster: UIImage?
    @State private var code: Code?
    @State private var records: [LibraryStructuredPreview.Record]?

    struct Code {
        let text: String
        let language: LibraryCodeHighlighter.Language
    }

    /// Code, structured text and media classification for the preview body.
    struct TextResult: Sendable {
        let preview: LibraryPayload.TextPreview
        let code: String?
        let records: [LibraryStructuredPreview.Record]?
    }

    nonisolated static func structure(_ preview: LibraryPayload.TextPreview, name: String) -> TextResult {
        if let language = LibraryCodeHighlighter.language(for: name) {
            let text = language == .json && !preview.isPartial
                ? (LibraryStructuredPreview.prettyJSON(preview.text) ?? preview.text) : preview.text
            return TextResult(preview: preview, code: text, records: nil)
        }
        if (name as NSString).pathExtension.lowercased() == "csv",
           let records = LibraryStructuredPreview.csvRecords(preview.text) {
            return TextResult(preview: preview, code: nil, records: records)
        }
        return TextResult(preview: preview, code: nil, records: nil)
    }

    var body: some View {
        NavigationStack {
            Group {
                if scope != CocoSettingsScope(connection) {
                    Text("The connection or profile changed. Close this preview.").foregroundStyle(.secondary)
                } else if let mediaFile {
                    if LibraryMediaKind.classify(file.name) == .video {
                        LibraryVideoPlayerView(file: mediaFile, name: file.name, poster: poster)
                    } else {
                        LibraryAudioPlayerView(file: mediaFile, name: file.name)
                    }
                } else if let code, let preview {
                    LibraryCodePreviewView(text: code.text, language: code.language, isPartial: preview.isPartial)
                } else if let records, let preview {
                    LibraryRecordsPreviewView(records: records, isPartial: preview.isPartial)
                } else if let pdf {
                    LibraryPDFView(document: pdf)
                        .accessibilityIdentifier("library.pdf.preview")
                } else if let office {
                    LibraryOfficeView(file: office)
                        .accessibilityIdentifier("library.office.preview")
                } else if let image {
                    ScrollView {
                        Image(uiImage: image)
                            .resizable().scaledToFit()
                            .accessibilityLabel(file.name)
                            .padding(16)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.surface)
                } else if let preview {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            if preview.isPartial {
                                Label("Partial preview — the original file is larger.", systemImage: "info.circle")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            if preview.text.isEmpty {
                                Text("This file is empty.").foregroundStyle(.secondary)
                            } else {
                                Text(preview.text).font(.body).textSelection(.enabled)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(20)
                    }
                } else if let failure {
                    VStack(spacing: 12) {
                        Image(systemName: "doc").font(.system(size: 30)).foregroundStyle(.secondary)
                        Text(failure).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        Button("Try again") { reload = UUID() }.frame(minHeight: 44)
                    }.padding(24)
                } else {
                    ProgressView("Opening file…")
                }
            }
            .navigationTitle(scope == CocoSettingsScope(connection) ? file.name : "File")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if exportRequest != nil {
                        Button {
                            exportRequest = nil
                        } label: {
                            HStack(spacing: 6) {
                                ProgressView()
                                Text("Cancel")
                            }
                        }
                        .accessibilityLabel("Cancel preparing original file")
                    } else {
                        Button {
                            guard scope.isCurrent(connection), exportFile == nil else { return }
                            exportFailure = nil
                            exportRequest = UUID()
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .accessibilityLabel("Share or save original file")
                        .accessibilityIdentifier("library.share.original")
                        .disabled(scope != CocoSettingsScope(connection) || exportFile != nil)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        cancelExport()
                        dismiss()
                    }
                }
            }
            .sheet(item: $exportFile) { local in
                if scope == CocoSettingsScope(connection) {
                    LibraryShareView(file: local) {
                        if exportFile?.id == local.id { exportFile = nil }
                    }
                }
            }
            .alert("Could not prepare original file", isPresented: Binding(
                get: { exportFailure != nil },
                set: { if !$0 { exportFailure = nil } }
            )) {
                Button("OK", role: .cancel) { exportFailure = nil }
            } message: {
                Text(exportFailure ?? "")
            }
            .onChange(of: CocoSettingsScope(connection)) { _, current in
                if current != scope {
                    cancelExport()
                    clearPreview()
                    dismiss()
                }
            }
            .task(id: exportRequest) {
                guard let request = exportRequest else { return }
                await prepareExport(request)
            }
            .task(id: reload) {
                let request = reload
                guard scope.isCurrent(connection) else { return }
                clearPreview()
                do {
                    try await validateSource()
                    guard !Task.isCancelled, request == reload, scope.isCurrent(connection) else { return }
                    let mediaKind = LibraryMediaKind.classify(file.name)
                    if mediaKind == .video || mediaKind == .audio {
                        try await loadMedia(request, kind: mediaKind)
                        return
                    }
                    let isImage = LibraryPayload.isImage(file.name)
                    let kind = LibraryPayload.DocumentKind.identify(file.name)
                    if kind != nil, let size = file.size, size > LibraryPayload.documentByteLimit {
                        throw LibraryReadError.tooLarge
                    }
                    let (data, response) = try await LibraryTransport.read(
                        path: isImage || kind != nil ? "api/fs/read-data-url" : "api/fs/read-text",
                        query: fileQuery, scope: scope, connection: connection)
                    guard !Task.isCancelled, request == reload, scope.isCurrent(connection) else { return }
                    try LibraryPayload.check(response)
                    if let kind {
                        let bytes = try await Task.detached(priority: .userInitiated) {
                            try LibraryPayload.documentBytes(data, kind: kind)
                        }.value
                        guard !Task.isCancelled, request == reload, scope.isCurrent(connection) else { return }
                        if kind == .pdf {
                            guard let document = PDFDocument(data: bytes) else { throw LibraryReadError.failed }
                            guard !document.isLocked else { throw LibraryReadError.locked }
                            guard document.pageCount > 0 else { throw LibraryReadError.failed }
                            pdf = document
                        } else {
                            let local = try LibraryDocumentFile(bytes: bytes, kind: kind)
                            guard QLPreviewController.canPreview(local.url as NSURL) else {
                                throw LibraryReadError.unsupported
                            }
                            office = local
                        }
                    } else if isImage {
                        let decoded = try await Task.detached(priority: .userInitiated) {
                            let bytes = try LibraryPayload.imageBytes(data)
                            guard let result = AttachmentImages.decode(bytes) else {
                                throw LibraryReadError.failed
                            }
                            return result
                        }.value
                        guard !Task.isCancelled, request == reload, scope.isCurrent(connection) else { return }
                        image = decoded
                    } else {
                        let name = file.name
                        let result = try await Task.detached(priority: .userInitiated) {
                            Self.structure(try LibraryPayload.textPreview(data), name: name)
                        }.value
                        guard !Task.isCancelled, request == reload, scope.isCurrent(connection) else { return }
                        if let text = result.code, let language = LibraryCodeHighlighter.language(for: name) {
                            code = Code(text: text, language: language)
                        }
                        records = result.records
                        preview = result.preview
                    }
                } catch {
                    guard !Task.isCancelled, request == reload, scope.isCurrent(connection) else { return }
                    if (error as? LibraryMediaCacheError) == .missing {
                        failure = "This file is no longer available on the host."
                        return
                    }
                    if (error as? LibraryMediaCacheError) == .tooLarge ||
                        (error as? HermesResponseBudget.LimitError) == .tooLarge {
                        failure = "This file is too large for a preview."
                        return
                    }
                    switch error as? LibraryReadError {
                    case .unsupported: failure = "This file or preview format is unavailable."
                    case .tooLarge: failure = "This file is too large for a preview."
                    case .locked: failure = "This PDF is password protected."
                    default: failure = "Could not open this file as a supported preview."
                    }
                }
            }
        }
    }

    @MainActor private func prepareExport(_ request: UUID) async {
        func current() -> Bool {
            !Task.isCancelled && exportRequest == request && scope.isCurrent(connection)
        }
        guard current() else { return }
        do {
            let name = try LibraryPayload.exportName(file.name)
            if let size = file.size, size > LibraryPayload.exportByteLimit {
                throw LibraryReadError.tooLarge
            }
            try await validateSource()
            guard current() else { return }
            // Never share a truncated text or downsampled image preview.
            let (bytes, response) = try await LibraryTransport.read(
                path: "api/fs/download", query: fileQuery, scope: scope, connection: connection)
            guard current() else { return }
            try LibraryPayload.checkExport(bytes, response: response)
            let local = try LibraryDocumentFile(bytes: bytes, filename: name)
            guard current() else { return }
            exportFile = local
            exportRequest = nil
        } catch {
            guard current() else { return }
            exportRequest = nil
            if (error as? LibraryReadError) == .tooLarge ||
                (error as? HermesResponseBudget.LimitError) == .tooLarge {
                exportFailure = "Files larger than 16 MB cannot be exported yet."
            } else if (error as? LibraryReadError) == .unsupported {
                exportFailure = "The original file is unavailable on this host."
            } else {
                exportFailure = "The host did not return a complete downloadable file. Nothing was shared."
            }
        }
    }

    private var fileQuery: [URLQueryItem] {
        var query = scope.query + [URLQueryItem(name: "path", value: file.path)]
        if let artifact { query.append(URLQueryItem(name: "session_id", value: artifact.sessionID)) }
        return query
    }

    @MainActor private func validateSource() async throws {
        if let artifact {
            guard artifact.path == file.path else { throw LibraryReadError.failed }
            try await LibraryArtifactReader.validate(artifact, scope: scope, connection: connection)
        }
    }

    private func cancelExport() {
        exportRequest = nil
        exportFile = nil
        exportFailure = nil
    }

    /// Audio and video play from a protected local copy of the bounded
    /// original, shared through the scoped media cache when the owner is known.
    @MainActor private func loadMedia(_ request: UUID, kind: LibraryMediaKind) async throws {
        func live() -> Bool { !Task.isCancelled && request == reload && scope.isCurrent(connection) }
        if let size = file.size, size > LibraryPayload.exportByteLimit { throw LibraryReadError.tooLarge }
        let name = try LibraryPayload.exportName(file.name)
        let host = connection, target = scope, path = file.path, sessionID = artifact?.sessionID
        let expected = await LibraryArtifactReader.validator(path: path, sessionID: sessionID,
                                                             scope: target, connection: host)
        guard live() else { return }
        let load: @Sendable () async throws -> LibraryMediaFetch = {
            try await LibraryArtifactReader.original(path: path, sessionID: sessionID, scope: target,
                                                     connection: host, validator: expected)
        }
        let bytes: Data
        if let key = mediaKey(.original) {
            bytes = try await LibraryMediaCache.shared.data(for: key, expected: expected, load: load)
        } else {
            guard case let .bytes(data, _) = try await load() else { throw LibraryMediaCacheError.missing }
            bytes = data
        }
        guard live() else { return }
        let local = try LibraryDocumentFile(bytes: bytes, filename: name)
        if kind == .video {
            let url = local.url
            let frame: Data?
            if let key = mediaKey(.poster) {
                frame = try? await LibraryMediaCache.shared.data(for: key, expected: expected) {
                    .bytes(try await LibraryPosterFrame.generate(from: url), expected)
                }
            } else {
                frame = try? await LibraryPosterFrame.generate(from: url)
            }
            guard live() else { return }
            poster = frame.flatMap(UIImage.init(data:))
        }
        mediaFile = local
    }

    private func mediaKey(_ variant: LibraryMediaVariant) -> LibraryMediaCacheKey? {
        guard let owner = LibraryArtifactScope.durable(scope) else { return nil }
        if let artifact {
            return LibraryMediaCacheKey(ArtifactIdentifier(scope: owner, sessionID: artifact.sessionID, path: artifact.path),
                                        variant: variant)
        }
        return LibraryMediaCacheKey(scope: owner.digest, artifact: "file|" + ArtifactIdentifier.normalizedIdentity(file.path),
                                    variant: variant)
    }

    private func clearPreview() {
        mediaFile = nil
        poster = nil
        code = nil
        records = nil
        preview = nil
        image = nil
        pdf = nil
        office = nil
        failure = nil
    }
}

/// One skill's SKILL.md, read from the host.
struct SkillContentView: View {
    let name: String
    let scope: CocoSettingsScope
    @EnvironmentObject private var connection: HermesConnection
    @Environment(\.dismiss) private var dismiss
    @State private var text: String?
    @State private var failed = false

    var body: some View {
        NavigationStack {
            Group {
                if scope != CocoSettingsScope(connection) {
                    Text("The connection or profile changed. Close this preview.").foregroundStyle(.secondary)
                } else if let text {
                    ScrollView {
                        Text(text)
                            .font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(20)
                    }
                } else if failed {
                    Text("This skill could not be read.")
                        .foregroundStyle(.secondary)
                } else {
                    ProgressView()
                }
            }
            .navigationTitle(name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .onChange(of: CocoSettingsScope(connection)) { _, current in
                if current != scope { text = nil; failed = true }
            }
            .task {
                guard scope.isCurrent(connection) else { return }
                do {
                    let (data, response) = try await connection.signedRequest(
                        path: "api/skills/content",
                        query: scope.query + [URLQueryItem(name: "name", value: name)], stored: scope.server)
                    guard scope.isCurrent(connection) else { return }
                    guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                        failed = true
                        return
                    }
                    if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        text = (object["content"] as? String) ?? (object["text"] as? String)
                        if text == nil { failed = true }
                    } else if let plain = String(data: data, encoding: .utf8) {
                        text = plain
                    } else {
                        failed = true
                    }
                } catch {
                    failed = true
                }
            }
        }
    }
}
