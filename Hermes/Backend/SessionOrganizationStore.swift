import Foundation

// Session and project organization for the sidebar and the archived chats
// page. Every route and field here was verified against the installed host:
//   GET    api/sessions                     limit/offset paging, archived=exclude|only|include
//   GET    api/sessions/search              FTS5 content + title + id, lineage deduped
//   GET    api/sessions/{id}/mutation-snapshot   revision/generation fence
//   PATCH  api/sessions/{id}                title, archived, pinned, project_membership
//   DELETE api/sessions/{id}                keep_pinned=true refuses pinned rows (409)
//   GET    api/profiles/projects/tree       per-profile project tree with sessionIds
//   RPC    projects.create                  declared project from a name
//   RPC    session.branch_stored            whole-session branch of a stored parent
// The list route pages by offset, not by an opaque cursor. The page cursor
// below is the client's own wrapper around that offset.

/// The exact owner, profile and sign-in a read or write belongs to.
/// Profile is a scope inside one host installation, never the host identity.
struct SessionOrganizationScope: Hashable {
    let owner: String
    let profile: String
    let authority: UUID?
    /// Durable caching needs an installation identity. Without one, reads
    /// still work but nothing is kept for offline use (fail closed).
    let hasInstallation: Bool

    init(owner: String, profile: String, authority: UUID?, hasInstallation: Bool) {
        self.owner = owner
        self.profile = profile
        self.authority = authority
        self.hasInstallation = hasInstallation
    }

    init?(server: StoredHermesServer?, authority: UUID?) {
        guard let server else { return nil }
        self.init(owner: ConversationOwner(server).namespace, profile: server.profileName,
                  authority: authority, hasInstallation: !(server.installID ?? "").isEmpty)
    }

    /// Length-prefixed so no owner/profile pair can collide with another.
    var cacheKey: String? {
        guard hasInstallation else { return nil }
        return "\(owner.utf8.count):\(owner)|\(profile.utf8.count):\(profile)"
    }
}

/// One REST request the store wants made. The app sends it through the
/// signed connection; tests answer it directly.
struct SessionOrganizationRequest {
    var path: String
    var method = "GET"
    var query: [URLQueryItem] = []
    var json: [String: Any]?
}

struct SessionOrganizationTransport {
    var send: @MainActor (SessionOrganizationRequest) async throws -> (status: Int, data: Data)
    /// Gateway JSON-RPC, when a canonical socket is attached. Nil means the
    /// RPC-only operations (project creation, branching) are unavailable now.
    var rpc: (@MainActor (String, [String: Any]) async throws -> [String: Any])?
}

// MARK: - Mutation guard

/// Facts about one conversation that decide whether it may be reorganized.
struct SessionMutationFacts: Equatable {
    var streaming = false
    var pendingApproval = false
    var pendingOutgoing = false
    var unreadableQueue = false
    var localDraft = false
    var mutationInFlight = false
    var isMainChat = false
}

enum SessionOrganizationAction: Equatable {
    case pin, unpin, move, archive, unarchive, delete, fork
}

/// Pure policy: an active reply, a waiting approval or unsent messages keep
/// a conversation where it is. Drafts survive moves and pins (the session id
/// is unchanged) but would be dropped by archive or delete, so those wait.
enum SessionMutationGuard {
    static func blocker(for action: SessionOrganizationAction, facts: SessionMutationFacts) -> String? {
        if facts.mutationInFlight { return "Another change to this chat is still in progress." }
        if facts.isMainChat, action != .pin, action != .unpin {
            return "Main Chat stays where it is."
        }
        switch action {
        case .pin, .unpin, .unarchive:
            return nil
        case .move, .archive, .delete, .fork:
            if facts.streaming { return "It is still replying. Wait for it to finish first." }
            if facts.pendingApproval { return "It is waiting for an approval. Answer it first." }
            if facts.unreadableQueue { return "The pending message queue could not be read. Nothing was changed." }
            if facts.pendingOutgoing { return "It has messages waiting to send. Review them first." }
            if facts.localDraft, action == .archive || action == .delete {
                return "It has an unsent draft. Send or clear it first."
            }
            return nil
        }
    }
}

// MARK: - Models

struct SessionPageCursor: Equatable {
    let offset: Int
}

struct SessionPage: Equatable {
    let rows: [OrganizedSession]
    let total: Int?
    let next: SessionPageCursor?
}

/// A listed session with the organization fields the plain sidebar row omits.
struct OrganizedSession: Identifiable, Equatable {
    let id: String
    let title: String
    let lastActive: Date?
    let messageCount: Int
    let isActive: Bool
    let pinned: Bool
    let archived: Bool
    let lineageRoot: String?
    let preview: String?
}

struct OrganizationProject: Identifiable, Equatable {
    let id: String
    let name: String
    let sessionCount: Int
    let isAuto: Bool
    let isNoProject: Bool
    let sessionIDs: [String]
    /// Only declared projects accept an explicit assignment.
    var assignable: Bool { !isAuto && !isNoProject && id.hasPrefix("p_") }
}

struct SessionSearchHit: Identifiable, Equatable {
    let id: String
    let lineageRoot: String
    let title: String
    let snippet: String?
    let archived: Bool
    let lastActive: Date?
}

enum ProjectMembershipChange: Equatable {
    case assign(String)
    case detach
    case automatic

    var payload: [String: Any] {
        switch self {
        case .assign(let id): return ["state": "assigned", "project_id": id]
        case .detach: return ["state": "detached"]
        case .automatic: return ["state": "auto"]
        }
    }
}

enum OrganizationCapability: Equatable {
    case unknown
    case supported
    case unsupported(String)

    var isUnsupported: Bool { if case .unsupported = self { return true } else { return false } }
}

enum OrganizationLoadState: Equatable {
    case idle, loading, loaded
    /// The last good answer is still on screen; the host could not be reached.
    case offline(String)
    case failed(String)
}

enum SessionOrganizationOutcome: Equatable {
    case done
    case absent
    case blocked(String)
    case refused(String)
    /// The scope or generation changed while the write was in flight. The
    /// answer was discarded; nothing on screen was touched.
    case stale
}

enum SearchOrigin: Equatable {
    case none
    case server
    /// The host's search could not be used; only titles on this phone were matched.
    case local
}

// MARK: - Store

@MainActor
final class SessionOrganizationStore: ObservableObject {
    @Published private(set) var scope: SessionOrganizationScope?
    @Published private(set) var projects: [OrganizationProject] = []
    @Published private(set) var projectsState: OrganizationLoadState = .idle
    @Published private(set) var membership: [String: String] = [:]

    @Published private(set) var archived: [OrganizedSession] = []
    @Published private(set) var archivedState: OrganizationLoadState = .idle
    @Published private(set) var archivedTotal: Int?
    @Published private(set) var archivedNext: SessionPageCursor?

    @Published private(set) var searchQuery = ""
    @Published private(set) var searchResults: [SessionSearchHit] = []
    @Published private(set) var searchOrigin: SearchOrigin = .none
    @Published private(set) var searchState: OrganizationLoadState = .idle

    @Published private(set) var projectCreation: OrganizationCapability = .unknown
    @Published private(set) var branching: OrganizationCapability = .unknown
    @Published private(set) var pendingIDs: Set<String> = []

    static let archivedPageSize = 50
    static let maximumPageSize = 100
    static let searchLimit = 50
    static let excludedSources = "cron,kanban,oneshot,subagent,tool"

    private var transport: SessionOrganizationTransport?
    private(set) var generation = 0
    private var searchToken = 0

    private struct CachedReads {
        var projects: [OrganizationProject] = []
        var membership: [String: String] = [:]
        var archived: [OrganizedSession] = []
        var archivedTotal: Int?
        var archivedNext: SessionPageCursor?
    }
    /// In-memory, per exact scope. Never written to disk; never shared
    /// across owners or profiles; skipped when the installation is unknown.
    private var readCache: [String: CachedReads] = [:]

    init() {}

    // MARK: Scope

    /// Adopt a scope. A different owner, profile or sign-in starts a new
    /// generation: in-flight answers for the old one are dropped, and only
    /// that scope's own cached reads are shown.
    func bind(scope newScope: SessionOrganizationScope?, transport newTransport: SessionOrganizationTransport?) {
        let availabilityChanged = (transport == nil) != (newTransport == nil)
        transport = newTransport
        guard newScope != scope || availabilityChanged else {
            // Initial disconnected binding must not look like a pending load.
            if newTransport == nil {
                if archivedState == .idle { archivedState = .offline("Connect to Hermes to see archived chats.") }
                if projectsState == .idle { projectsState = .offline("Connect to Hermes to see projects.") }
            }
            return
        }
        // A transport loss invalidates pending reads even for the same scope.
        // On reconnect, a new generation can refresh without waiting on them.
        generation += 1
        searchToken += 1
        scope = newScope
        pendingIDs = []
        searchQuery = ""
        searchResults = []
        searchOrigin = .none
        searchState = .idle
        projectCreation = .unknown
        branching = .unknown
        let cached = newScope?.cacheKey.flatMap { readCache[$0] } ?? CachedReads()
        projects = cached.projects
        membership = cached.membership
        archived = cached.archived
        archivedTotal = cached.archivedTotal
        archivedNext = cached.archivedNext
        projectsState = newTransport == nil ? .offline("Connect to Hermes to see projects.") : .idle
        archivedState = newTransport == nil ? .offline("Connect to Hermes to see archived chats.") : .idle
    }

    private struct Fence: Equatable {
        let scope: SessionOrganizationScope
        let generation: Int
    }

    private func fence() -> Fence? {
        guard let scope else { return nil }
        return Fence(scope: scope, generation: generation)
    }

    private func isCurrent(_ fence: Fence) -> Bool {
        scope == fence.scope && generation == fence.generation && !Task.isCancelled
    }

    private func remember(_ update: (inout CachedReads) -> Void) {
        guard let key = scope?.cacheKey else { return }
        var reads = readCache[key] ?? CachedReads()
        update(&reads)
        readCache[key] = reads
    }

    // MARK: Pure helpers

    static func validSessionID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 256 && !id.contains("/") && id != "." && id != ".."
            && !id.contains(where: { $0.isNewline || $0 == "?" || $0 == "#" })
    }

    static func listQuery(profile: String, archived: String, offset: Int, limit: Int) -> [URLQueryItem] {
        [URLQueryItem(name: "profile", value: profile),
         URLQueryItem(name: "order", value: "recent"),
         URLQueryItem(name: "archived", value: archived),
         URLQueryItem(name: "limit", value: String(max(1, min(limit, maximumPageSize)))),
         URLQueryItem(name: "offset", value: String(max(0, offset))),
         URLQueryItem(name: "exclude_sources", value: excludedSources)]
    }

    static func session(from row: [String: Any]) -> OrganizedSession? {
        guard let id = row["id"] as? String, validSessionID(id) else { return nil }
        let raw = (row["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let lineage = (row["lineage_root"] as? String) ?? (row["_lineage_root_id"] as? String)
        return OrganizedSession(
            id: id,
            title: (raw?.isEmpty == false) ? raw! : "Untitled chat",
            lastActive: HermesDate.parse(row, keys: ["last_active", "updated_at", "ended_at", "started_at"]),
            messageCount: row["message_count"] as? Int ?? 0,
            isActive: row["is_active"] as? Bool ?? false,
            pinned: row["pinned"] as? Bool ?? false,
            archived: row["archived"] as? Bool ?? false,
            lineageRoot: lineage,
            preview: (row["preview"] as? String).map { String($0.prefix(200)) })
    }

    /// Parses one list page. `requireArchived` rejects a page that mixes in
    /// rows of the wrong kind instead of showing them in the wrong place.
    static func parsePage(_ data: Data, offset: Int, requireArchived: Bool?) -> SessionPage? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = object["sessions"] as? [[String: Any]] else { return nil }
        let rows = raw.compactMap(session(from:))
        if let requireArchived, rows.contains(where: { $0.archived != requireArchived }) { return nil }
        let total = object["total"] as? Int
        let consumed = offset + raw.count
        let next: SessionPageCursor?
        if raw.isEmpty {
            next = nil
        } else if let total {
            next = consumed < total ? SessionPageCursor(offset: consumed) : nil
        } else {
            let limit = object["limit"] as? Int ?? raw.count
            next = raw.count >= limit ? SessionPageCursor(offset: consumed) : nil
        }
        return SessionPage(rows: rows, total: total, next: next)
    }

    /// Appends a page without duplicates. A row inserted on another device
    /// between reads shifts offsets by one; the shifted repeat is dropped and
    /// the newest copy of a row wins.
    static func appending(_ page: [OrganizedSession], to existing: [OrganizedSession]) -> [OrganizedSession] {
        var result = existing
        var index: [String: Int] = [:]
        for (offset, row) in result.enumerated() { index[row.id] = offset }
        for row in page {
            if let at = index[row.id] { result[at] = row } else {
                index[row.id] = result.count
                result.append(row)
            }
        }
        return result
    }

    /// Search hits deduplicated by compression lineage. The host already
    /// dedupes; this guards a merged or retried answer. Branches have their
    /// own root and remain separate conversations.
    static func dedupedHits(_ hits: [SessionSearchHit]) -> [SessionSearchHit] {
        var seen = Set<String>()
        return hits.filter { seen.insert($0.lineageRoot).inserted }
    }

    static func parseSearch(_ data: Data) -> [SessionSearchHit]? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = object["results"] as? [[String: Any]] else { return nil }
        let hits: [SessionSearchHit] = raw.compactMap { row in
            guard let id = row["id"] as? String, validSessionID(id) else { return nil }
            let title = (row["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let snippet = (row["snippet"] as? String) ?? (row["preview"] as? String)
            return SessionSearchHit(
                id: id, lineageRoot: (row["lineage_root"] as? String) ?? id,
                title: (title?.isEmpty == false) ? title! : "Untitled chat",
                snippet: snippet.map { String($0.prefix(160)) },
                archived: row["archived"] as? Bool ?? false,
                lastActive: HermesDate.parse(row, keys: ["last_active", "ended_at", "started_at"]))
        }
        return dedupedHits(hits)
    }

    static func localSearch(_ query: String, in rows: [HermesSessionRow]) -> [SessionSearchHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        return rows.filter { $0.title.localizedCaseInsensitiveContains(trimmed) }.map {
            SessionSearchHit(id: $0.id, lineageRoot: $0.id, title: $0.title, snippet: nil,
                             archived: false, lastActive: $0.lastActive)
        }
    }

    static func parseProjects(_ data: Data) -> (projects: [OrganizationProject], membership: [String: String], partial: Bool)? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = object["projects"] as? [[String: Any]] else { return nil }
        var projects: [OrganizationProject] = []
        var membership: [String: String] = [:]
        for node in raw {
            guard let id = node["id"] as? String, !id.isEmpty else { continue }
            let label = (node["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            var ids = (node["sessionIds"] as? [String]) ?? []
            if ids.isEmpty, let previews = node["previewSessions"] as? [[String: Any]] {
                ids = previews.compactMap { $0["id"] as? String }
            }
            let project = OrganizationProject(
                id: id, name: (label?.isEmpty == false) ? label! : "Untitled project",
                sessionCount: node["sessionCount"] as? Int ?? ids.count,
                isAuto: node["isAuto"] as? Bool ?? false,
                isNoProject: node["isNoProject"] as? Bool ?? false,
                sessionIDs: ids)
            projects.append(project)
            if project.assignable {
                for session in ids where membership[session] == nil { membership[session] = id }
            }
        }
        let partial = !((object["errors"] as? [Any]) ?? []).isEmpty
        return (projects, membership, partial)
    }

    static func refusal(status: Int, data: Data) -> String {
        let detail = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["detail"] as? String ?? ""
        switch detail {
        case "invalid_project": return "That project is no longer available."
        case "stale_revision", "revision_conflict", "generation_conflict":
            return "It changed on another device. The list has been refreshed."
        default: return HermesChat.refusalText(status: status, detail: detail)
        }
    }

    private static func offlineReason(_ error: Error) -> String? {
        if error is URLError { return "Offline. Showing the last loaded list." }
        if (error as NSError).domain == NSURLErrorDomain { return "Offline. Showing the last loaded list." }
        return nil
    }

    // MARK: Reads

    func loadArchived(reset: Bool) async {
        guard let fence = fence(), let transport else { archivedState = .failed("Not connected."); return }
        if archivedState == .loading { return }
        let offset = reset ? 0 : (archivedNext?.offset ?? 0)
        if !reset && archivedNext == nil && archivedState == .loaded { return }
        archivedState = .loading
        do {
            let reply = try await transport.send(SessionOrganizationRequest(
                path: "api/sessions",
                query: Self.listQuery(profile: fence.scope.profile, archived: "only",
                                      offset: offset, limit: Self.archivedPageSize)))
            guard isCurrent(fence) else { return }
            guard reply.status == 200,
                  let page = Self.parsePage(reply.data, offset: offset, requireArchived: true) else {
                archivedState = .failed(reply.status == 200
                    ? "The host's archived list was not in the expected shape."
                    : Self.refusal(status: reply.status, data: reply.data))
                return
            }
            archived = reset ? Self.appending(page.rows, to: []) : Self.appending(page.rows, to: archived)
            archivedTotal = page.total
            archivedNext = page.next
            archivedState = .loaded
            let snapshot = (archived, archivedTotal, archivedNext)
            remember { $0.archived = snapshot.0; $0.archivedTotal = snapshot.1; $0.archivedNext = snapshot.2 }
        } catch {
            guard isCurrent(fence) else { return }
            archivedState = Self.offlineReason(error).map(OrganizationLoadState.offline)
                ?? .failed("Archived chats could not be loaded.")
        }
    }

    func loadProjects() async {
        guard let fence = fence(), let transport else { projectsState = .failed("Not connected."); return }
        projectsState = .loading
        do {
            let reply = try await transport.send(SessionOrganizationRequest(
                path: "api/profiles/projects/tree",
                query: [URLQueryItem(name: "profile", value: fence.scope.profile),
                        URLQueryItem(name: "preview_limit", value: "1"),
                        URLQueryItem(name: "session_limit", value: "2000")]))
            guard isCurrent(fence) else { return }
            guard reply.status == 200, let parsed = Self.parseProjects(reply.data) else {
                projectsState = .failed(reply.status == 200 || reply.status == 0
                    ? "Projects could not be read."
                    : Self.refusal(status: reply.status, data: reply.data))
                return
            }
            projects = parsed.projects
            membership = parsed.membership
            projectsState = parsed.partial && parsed.projects.isEmpty
                ? .failed("The host could not read this profile's projects.") : .loaded
            let snapshot = (projects, membership)
            remember { $0.projects = snapshot.0; $0.membership = snapshot.1 }
        } catch {
            guard isCurrent(fence) else { return }
            projectsState = Self.offlineReason(error).map(OrganizationLoadState.offline)
                ?? .failed("Projects could not be read.")
        }
    }

    /// Server search with a title-only fallback over rows already on the
    /// phone. A newer query or a scope change discards an older answer.
    func search(_ query: String, fallback rows: [HermesSessionRow]) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        searchToken += 1
        let token = searchToken
        searchQuery = trimmed
        guard !trimmed.isEmpty else {
            searchResults = []; searchOrigin = .none; searchState = .idle
            return
        }
        guard let fence = fence(), let transport else {
            searchResults = Self.localSearch(trimmed, in: rows); searchOrigin = .local
            searchState = .loaded
            return
        }
        searchState = .loading
        func current() -> Bool { isCurrent(fence) && token == searchToken }
        do {
            let reply = try await transport.send(SessionOrganizationRequest(
                path: "api/sessions/search",
                query: [URLQueryItem(name: "q", value: String(trimmed.prefix(200))),
                        URLQueryItem(name: "limit", value: String(Self.searchLimit)),
                        URLQueryItem(name: "profile", value: fence.scope.profile),
                        URLQueryItem(name: "exclude_sources", value: Self.excludedSources)]))
            guard current() else { return }
            if reply.status == 200, let hits = Self.parseSearch(reply.data) {
                searchResults = hits; searchOrigin = .server; searchState = .loaded
                return
            }
        } catch {
            guard current() else { return }
        }
        searchResults = Self.localSearch(trimmed, in: rows)
        searchOrigin = .local
        searchState = .loaded
    }

    func clearSearch() {
        searchToken += 1
        searchQuery = ""; searchResults = []; searchOrigin = .none; searchState = .idle
    }

    // MARK: Writes

    private func reserve(_ id: String) -> Bool {
        guard !pendingIDs.contains(id) else { return false }
        pendingIDs.insert(id)
        return true
    }

    /// Reads the revision fence, then sends exactly one write with it.
    /// A conflict is reported, never retried.
    private func fencedWrite(_ id: String, fence: Fence, transport: SessionOrganizationTransport,
                             delete: Bool, fields: [String: Any]) async -> SessionOrganizationOutcome {
        do {
            let snap = try await transport.send(SessionOrganizationRequest(
                path: "api/sessions/\(id)/mutation-snapshot",
                query: [URLQueryItem(name: "profile", value: fence.scope.profile)]))
            guard isCurrent(fence) else { return .stale }
            guard snap.status == 200,
                  let object = try? JSONSerialization.jsonObject(with: snap.data) as? [String: Any] else {
                return .refused(Self.refusal(status: snap.status, data: snap.data))
            }
            guard object["session_id"] as? String == id, let exists = object["exists"] as? Bool else {
                return .refused("The host did not identify this session.")
            }
            if !exists { return delete ? .absent : .refused("The host no longer has it.") }
            guard let revision = object["runtime_revision"] as? Int else {
                return .refused("The session revision could not be verified.")
            }
            let generation = object["runtime_generation"] as? Int
            let requestID = UUID().uuidString
            let request: SessionOrganizationRequest
            if delete {
                var query = [URLQueryItem(name: "profile", value: fence.scope.profile),
                             URLQueryItem(name: "request_id", value: requestID),
                             URLQueryItem(name: "expected_revision", value: String(revision)),
                             URLQueryItem(name: "keep_pinned", value: "true")]
                if let generation { query.append(URLQueryItem(name: "expected_generation", value: String(generation))) }
                request = SessionOrganizationRequest(path: "api/sessions/\(id)", method: "DELETE", query: query)
            } else {
                var body = fields
                body["request_id"] = requestID
                body["expected_revision"] = revision
                if let generation { body["expected_generation"] = generation }
                body["profile"] = fence.scope.profile
                request = SessionOrganizationRequest(path: "api/sessions/\(id)", method: "PATCH", json: body)
            }
            guard isCurrent(fence) else { return .stale }
            let reply = try await transport.send(request)
            guard isCurrent(fence) else { return .stale }
            if reply.status == 200 {
                if delete, let object = try? JSONSerialization.jsonObject(with: reply.data) as? [String: Any],
                   object["already_absent"] as? Bool == true { return .absent }
                return .done
            }
            return .refused(Self.refusal(status: reply.status, data: reply.data))
        } catch {
            guard isCurrent(fence) else { return .stale }
            return .refused(Self.offlineReason(error) != nil ? "Could not reach the host." : "The request failed.")
        }
    }

    private func perform(_ id: String, action: SessionOrganizationAction, facts: SessionMutationFacts,
                         delete: Bool = false, fields: [String: Any] = [:]) async -> SessionOrganizationOutcome {
        guard Self.validSessionID(id) else { return .refused("That chat id is not valid.") }
        var facts = facts
        facts.mutationInFlight = facts.mutationInFlight || pendingIDs.contains(id)
        if let reason = SessionMutationGuard.blocker(for: action, facts: facts) { return .blocked(reason) }
        guard let fence = fence(), let transport else { return .refused("Not connected.") }
        guard reserve(id) else { return .blocked("Another change to this chat is still in progress.") }
        defer { if isCurrent(fence) { pendingIDs.remove(id) } }
        return await fencedWrite(id, fence: fence, transport: transport, delete: delete, fields: fields)
    }

    func setPinned(_ id: String, pinned: Bool, facts: SessionMutationFacts) async -> SessionOrganizationOutcome {
        await perform(id, action: pinned ? .pin : .unpin, facts: facts, fields: ["pinned": pinned])
    }

    func move(_ id: String, to change: ProjectMembershipChange, facts: SessionMutationFacts) async -> SessionOrganizationOutcome {
        if case .assign(let project) = change,
           !projects.contains(where: { $0.id == project && $0.assignable }) {
            return .refused("That project is no longer available.")
        }
        let outcome = await perform(id, action: .move, facts: facts,
                                    fields: ["project_membership": change.payload])
        if outcome == .done {
            switch change {
            case .assign(let project): membership[id] = project
            case .detach, .automatic: membership[id] = nil
            }
        }
        return outcome
    }

    func archive(_ id: String, facts: SessionMutationFacts) async -> SessionOrganizationOutcome {
        await perform(id, action: .archive, facts: facts, fields: ["archived": true])
    }

    /// Restores an archived chat. The row leaves the archive list only when
    /// the host confirms.
    func unarchive(_ id: String, facts: SessionMutationFacts) async -> SessionOrganizationOutcome {
        let outcome = await perform(id, action: .unarchive, facts: facts, fields: ["archived": false])
        if outcome == .done || outcome == .absent { dropArchived(id) }
        return outcome
    }

    /// Permanent deletion. Pinned rows are refused by the host (409
    /// `session_pinned`) rather than removed.
    func deletePermanently(_ id: String, facts: SessionMutationFacts) async -> SessionOrganizationOutcome {
        let outcome = await perform(id, action: .delete, facts: facts, delete: true)
        if outcome == .done || outcome == .absent { dropArchived(id) }
        return outcome
    }

    private func dropArchived(_ id: String) {
        guard archived.contains(where: { $0.id == id }) else { return }
        archived.removeAll { $0.id == id }
        if let total = archivedTotal { archivedTotal = max(0, total - 1) }
        // The next page offset shifts down by one row on the host.
        if let next = archivedNext { archivedNext = SessionPageCursor(offset: max(0, next.offset - 1)) }
        let snapshot = (archived, archivedTotal, archivedNext)
        remember { $0.archived = snapshot.0; $0.archivedTotal = snapshot.1; $0.archivedNext = snapshot.2 }
    }

    private static func unsupportedMethod(_ error: Error) -> Bool {
        guard let rpc = error as? HermesRPCError else { return false }
        return rpc.code == -32601 || rpc.message.localizedCaseInsensitiveContains("unknown method")
            || rpc.message.localizedCaseInsensitiveContains("method not found")
    }

    /// Creates a declared project by name through the gateway. Returns its id.
    func createProject(named name: String) async -> Result<String, OrganizationError> {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 80 else { return .failure(.invalid("Use a name of 1 to 80 characters.")) }
        guard let fence = fence(), let rpc = transport?.rpc else {
            return .failure(.unavailable("Project creation needs a live connection to this profile."))
        }
        if case .unsupported(let why) = projectCreation { return .failure(.unavailable(why)) }
        do {
            let reply = try await rpc("projects.create", ["name": trimmed, "profile": fence.scope.profile])
            guard isCurrent(fence) else { return .failure(.stale) }
            projectCreation = .supported
            guard let project = reply["project"] as? [String: Any], let id = project["id"] as? String else {
                return .failure(.invalid("The host did not return the new project."))
            }
            await loadProjects()
            return .success(id)
        } catch {
            guard isCurrent(fence) else { return .failure(.stale) }
            if Self.unsupportedMethod(error) {
                projectCreation = .unsupported("This host does not support creating projects.")
                return .failure(.unavailable("This host does not support creating projects."))
            }
            return .failure(.invalid((error as? HermesRPCError)?.message ?? "The project could not be created."))
        }
    }

    /// Branches a stored conversation on the host. The transcript is copied
    /// by the host and never crosses the wire. Returns the new stored id.
    func fork(_ id: String, facts: SessionMutationFacts) async -> Result<String, OrganizationError> {
        guard Self.validSessionID(id) else { return .failure(.invalid("That chat id is not valid.")) }
        var facts = facts
        facts.mutationInFlight = facts.mutationInFlight || pendingIDs.contains(id)
        if let reason = SessionMutationGuard.blocker(for: .fork, facts: facts) { return .failure(.blocked(reason)) }
        if case .unsupported(let why) = branching { return .failure(.unavailable(why)) }
        guard let fence = fence(), let rpc = transport?.rpc else {
            return .failure(.unavailable("Branching needs a live connection to this profile."))
        }
        guard reserve(id) else { return .failure(.blocked("Another change to this chat is still in progress.")) }
        defer { if isCurrent(fence) { pendingIDs.remove(id) } }
        do {
            let reply = try await rpc("session.branch_stored",
                                      ["parent_session_id": id, "profile": fence.scope.profile,
                                       "idempotency_key": UUID().uuidString])
            guard isCurrent(fence) else { return .failure(.stale) }
            branching = .supported
            guard let stored = reply["stored_session_id"] as? String, Self.validSessionID(stored) else {
                return .failure(.invalid("The host did not return the new chat."))
            }
            return .success(stored)
        } catch {
            guard isCurrent(fence) else { return .failure(.stale) }
            if Self.unsupportedMethod(error) {
                branching = .unsupported("This host does not support branching chats.")
                return .failure(.unavailable("This host does not support branching chats."))
            }
            return .failure(.invalid((error as? HermesRPCError)?.message ?? "The chat could not be branched."))
        }
    }

    func projectName(for session: String) -> String? {
        guard let id = membership[session] else { return nil }
        return projects.first { $0.id == id }?.name
    }
}

enum OrganizationError: Error, Equatable {
    case invalid(String)
    case blocked(String)
    case unavailable(String)
    case stale

    var message: String {
        switch self {
        case .invalid(let text), .blocked(let text), .unavailable(let text): return text
        case .stale: return "The server or profile changed. Nothing was applied here."
        }
    }
}
