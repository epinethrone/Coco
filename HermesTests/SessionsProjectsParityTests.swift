import Foundation
import Testing
@testable import Hermes

/// A scripted host for the organization store: answers by path, records
/// every request in order, and can hold an answer until a test releases it.
@MainActor
final class FakeOrganizationHost {
    typealias Reply = (status: Int, data: Data)
    var requests: [SessionOrganizationRequest] = []
    var rpcCalls: [(String, [String: Any])] = []
    var handler: (SessionOrganizationRequest) throws -> Reply = { _ in (404, Data()) }
    var rpcHandler: ((String, [String: Any]) throws -> [String: Any])?
    var gate: (@MainActor () async -> Void)?

    var transport: SessionOrganizationTransport {
        SessionOrganizationTransport(
            send: { [unowned self] request in
                self.requests.append(request)
                if let gate = self.gate { await gate() }
                return try self.handler(request)
            },
            rpc: rpcHandler == nil ? nil : { [unowned self] method, params in
                self.rpcCalls.append((method, params))
                return try self.rpcHandler!(method, params)
            })
    }

    static func json(_ object: Any, status: Int = 200) -> Reply {
        (status, try! JSONSerialization.data(withJSONObject: object))
    }

    func query(_ request: SessionOrganizationRequest, _ name: String) -> String? {
        request.query.first { $0.name == name }?.value
    }
}

@MainActor
private func scope(_ profile: String = "default", install: String? = "install-1",
                   owner: String = "host-a", authority: UUID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!) -> SessionOrganizationScope {
    SessionOrganizationScope(owner: owner, profile: profile, authority: authority, hasInstallation: install != nil)
}

private func row(_ id: String, archived: Bool = false, pinned: Bool = false, title: String? = nil,
                 lineage: String? = nil) -> [String: Any] {
    var object: [String: Any] = ["id": id, "title": title ?? "Chat \(id)", "archived": archived,
                                 "pinned": pinned, "message_count": 3, "last_active": 1_800_000_000]
    if let lineage { object["_lineage_root_id"] = lineage }
    return object
}

private func snapshot(_ id: String, revision: Int = 7, generation: Int? = 2, exists: Bool = true) -> [String: Any] {
    var object: [String: Any] = ["session_id": id, "exists": exists, "runtime_revision": revision]
    if let generation { object["runtime_generation"] = generation }
    return object
}

@Suite("Sessions and projects parity")
@MainActor
struct SessionsProjectsParityTests {

    // MARK: Large-history pagination

    @Test("A large archive pages by offset until the host total, without duplicates")
    func largeHistoryPagination() async throws {
        let host = FakeOrganizationHost()
        let total = 1_234
        host.handler = { request in
            #expect(request.path == "api/sessions")
            let offset = Int(host.query(request, "offset") ?? "0")!
            let limit = Int(host.query(request, "limit") ?? "0")!
            #expect(limit == SessionOrganizationStore.archivedPageSize)
            #expect(host.query(request, "archived") == "only")
            let ids = (offset..<min(offset + limit, total)).map { row("s\($0)", archived: true) }
            return FakeOrganizationHost.json(["sessions": ids, "total": total, "limit": limit, "offset": offset])
        }
        let store = SessionOrganizationStore()
        store.bind(scope: scope(), transport: host.transport)
        await store.loadArchived(reset: true)
        var pages = 1
        while store.archivedNext != nil {
            await store.loadArchived(reset: false)
            pages += 1
            if pages > 100 { Issue.record("pagination did not terminate"); break }
        }
        #expect(store.archived.count == total)
        #expect(Set(store.archived.map(\.id)).count == total)
        #expect(pages == Int((Double(total) / 50).rounded(.up)))
        #expect(store.archivedState == .loaded)
        // A further request at the end is a no-op.
        let before = host.requests.count
        await store.loadArchived(reset: false)
        #expect(host.requests.count == before)
    }

    @Test("Page cursor math: total, short pages, and requested page size clamp")
    func pageCursorMath() throws {
        let data = try JSONSerialization.data(withJSONObject: ["sessions": [row("a"), row("b")], "total": 5])
        let page = try #require(SessionOrganizationStore.parsePage(data, offset: 2, requireArchived: nil))
        #expect(page.next == SessionPageCursor(offset: 4))
        let last = try JSONSerialization.data(withJSONObject: ["sessions": [row("e")], "total": 5])
        #expect(SessionOrganizationStore.parsePage(last, offset: 4, requireArchived: nil)?.next == nil)
        let noTotal = try JSONSerialization.data(withJSONObject: ["sessions": [row("x")], "limit": 20])
        #expect(SessionOrganizationStore.parsePage(noTotal, offset: 0, requireArchived: nil)?.next == nil)
        let query = SessionOrganizationStore.listQuery(profile: "p", archived: "only", offset: -3, limit: 900)
        #expect(query.first { $0.name == "limit" }?.value == "100")
        #expect(query.first { $0.name == "offset" }?.value == "0")
    }

    @Test("A row inserted on another device between pages is not shown twice")
    func concurrentInsertBetweenPages() {
        let first = (0..<3).map { OrganizedSession(id: "s\($0)", title: "Old", lastActive: nil, messageCount: 1,
                                                   isActive: false, pinned: false, archived: true,
                                                   lineageRoot: nil, preview: nil) }
        let shifted = OrganizedSession(id: "s2", title: "Renamed on desktop", lastActive: nil, messageCount: 1,
                                       isActive: false, pinned: true, archived: true, lineageRoot: nil, preview: nil)
        let merged = SessionOrganizationStore.appending([shifted], to: first)
        #expect(merged.map(\.id) == ["s0", "s1", "s2"])
        #expect(merged[2].title == "Renamed on desktop")
        #expect(merged[2].pinned)
    }

    // MARK: Archive listing and restore

    @Test("An archive page with a non-archived row is rejected, not shown")
    func archiveRejectsMixedRows() async {
        let host = FakeOrganizationHost()
        host.handler = { _ in FakeOrganizationHost.json(["sessions": [row("a", archived: true), row("b")], "total": 2]) }
        let store = SessionOrganizationStore()
        store.bind(scope: scope(), transport: host.transport)
        await store.loadArchived(reset: true)
        #expect(store.archived.isEmpty)
        guard case .failed = store.archivedState else { Issue.record("expected failure"); return }
    }

    @Test("Restore sends one fenced PATCH archived=false and removes the row only on success")
    func restoreArchived() async throws {
        let host = FakeOrganizationHost()
        host.handler = { request in
            switch (request.method, request.path) {
            case ("GET", "api/sessions"):
                return FakeOrganizationHost.json(["sessions": [row("a", archived: true), row("b", archived: true)], "total": 3])
            case ("GET", "api/sessions/a/mutation-snapshot"): return FakeOrganizationHost.json(snapshot("a"))
            case ("PATCH", "api/sessions/a"): return FakeOrganizationHost.json(["ok": true])
            default: return (500, Data())
            }
        }
        let store = SessionOrganizationStore()
        store.bind(scope: scope("work"), transport: host.transport)
        await store.loadArchived(reset: true)
        #expect(store.archivedNext == SessionPageCursor(offset: 2))
        let outcome = await store.unarchive("a", facts: SessionMutationFacts())
        #expect(outcome == .done)
        #expect(store.archived.map(\.id) == ["b"])
        #expect(store.archivedTotal == 2)
        #expect(store.archivedNext == SessionPageCursor(offset: 1))
        let patch = try #require(host.requests.first { $0.method == "PATCH" })
        let body = try #require(patch.json)
        #expect(body["archived"] as? Bool == false)
        #expect(body["expected_revision"] as? Int == 7)
        #expect(body["expected_generation"] as? Int == 2)
        #expect(body["profile"] as? String == "work")
        #expect(body["request_id"] as? String != nil)
    }

    @Test("A refused restore keeps the row and is not retried")
    func restoreRefusedRepeated() async {
        let host = FakeOrganizationHost()
        host.handler = { request in
            switch (request.method, request.path) {
            case ("GET", "api/sessions"): return FakeOrganizationHost.json(["sessions": [row("a", archived: true)], "total": 1])
            case ("GET", _): return FakeOrganizationHost.json(snapshot("a"))
            default: return FakeOrganizationHost.json(["detail": "session_busy"], status: 409)
            }
        }
        let store = SessionOrganizationStore()
        store.bind(scope: scope(), transport: host.transport)
        await store.loadArchived(reset: true)
        let first = await store.unarchive("a", facts: SessionMutationFacts())
        let second = await store.unarchive("a", facts: SessionMutationFacts())
        #expect(first == .refused("It is still replying. Stop it first."))
        #expect(second == first)
        #expect(store.archived.map(\.id) == ["a"])
        #expect(host.requests.filter { $0.method == "PATCH" }.count == 2)
        #expect(store.pendingIDs.isEmpty)
    }

    // MARK: Pinning and keep_pinned

    @Test("Pin sends pinned=true with the fence")
    func pinSendsField() async throws {
        let host = FakeOrganizationHost()
        host.handler = { request in
            request.method == "GET" ? FakeOrganizationHost.json(snapshot("a")) : FakeOrganizationHost.json(["ok": true])
        }
        let store = SessionOrganizationStore()
        store.bind(scope: scope(), transport: host.transport)
        #expect(await store.setPinned("a", pinned: true, facts: SessionMutationFacts()) == .done)
        let body = try #require(host.requests.last?.json)
        #expect(body["pinned"] as? Bool == true)
        #expect(body["archived"] == nil)
    }

    @Test("Permanent delete asks the host to keep pinned rows and reports its 409")
    func deleteKeepsPinned() async throws {
        let host = FakeOrganizationHost()
        host.handler = { request in
            switch (request.method, request.path) {
            case ("GET", "api/sessions"): return FakeOrganizationHost.json(["sessions": [row("p", archived: true, pinned: true)], "total": 1])
            case ("GET", _): return FakeOrganizationHost.json(snapshot("p", generation: nil))
            default: return FakeOrganizationHost.json(["detail": "session_pinned"], status: 409)
            }
        }
        let store = SessionOrganizationStore()
        store.bind(scope: scope(), transport: host.transport)
        await store.loadArchived(reset: true)
        let outcome = await store.deletePermanently("p", facts: SessionMutationFacts())
        #expect(outcome == .refused("It is pinned."))
        #expect(store.archived.map(\.id) == ["p"])
        let delete = try #require(host.requests.first { $0.method == "DELETE" })
        #expect(host.query(delete, "keep_pinned") == "true")
        #expect(host.query(delete, "expected_revision") == "7")
        #expect(host.query(delete, "expected_generation") == nil)
        #expect(delete.json == nil)
    }

    @Test("Deleting a row already gone is idempotent success")
    func deleteAlreadyAbsent() async {
        let host = FakeOrganizationHost()
        host.handler = { request in
            request.method == "GET" ? FakeOrganizationHost.json(snapshot("a"))
                : FakeOrganizationHost.json(["ok": true, "already_absent": true])
        }
        let store = SessionOrganizationStore()
        store.bind(scope: scope(), transport: host.transport)
        #expect(await store.deletePermanently("a", facts: SessionMutationFacts()) == .absent)

        host.handler = { _ in FakeOrganizationHost.json(snapshot("b", exists: false)) }
        #expect(await store.deletePermanently("b", facts: SessionMutationFacts()) == .absent)
        #expect(host.requests.filter { $0.method == "DELETE" }.count == 1)
    }

    // MARK: Projects and tri-state membership

    private static let tree: [String: Any] = ["projects": [
        ["id": "p_alpha", "label": "Alpha", "sessionCount": 2, "sessionIds": ["s1", "s2"]],
        ["id": "auto:/repo", "label": "repo", "isAuto": true, "sessionIds": ["s3"]],
        ["id": "__no_project__", "label": "Home", "isNoProject": true, "sessionIds": ["s4"]],
    ], "errors": []]

    @Test("Project tree: only declared projects are assignable and own membership")
    func projectTreeMembership() async throws {
        let host = FakeOrganizationHost()
        host.handler = { request in
            #expect(request.path == "api/profiles/projects/tree")
            #expect(host.query(request, "profile") == "default")
            return FakeOrganizationHost.json(Self.tree)
        }
        let store = SessionOrganizationStore()
        store.bind(scope: scope(), transport: host.transport)
        await store.loadProjects()
        #expect(store.projectsState == .loaded)
        #expect(store.projects.filter(\.assignable).map(\.id) == ["p_alpha"])
        #expect(store.membership == ["s1": "p_alpha", "s2": "p_alpha"])
        #expect(store.projectName(for: "s2") == "Alpha")
        #expect(store.projectName(for: "s3") == nil)
    }

    @Test("Moves send the exact tri-state payloads and update membership")
    func triStateMoves() async throws {
        let host = FakeOrganizationHost()
        host.handler = { request in
            if request.path == "api/profiles/projects/tree" { return FakeOrganizationHost.json(Self.tree) }
            return request.method == "GET" ? FakeOrganizationHost.json(snapshot("s3")) : FakeOrganizationHost.json(["ok": true])
        }
        let store = SessionOrganizationStore()
        store.bind(scope: scope(), transport: host.transport)
        await store.loadProjects()

        #expect(await store.move("s3", to: .assign("p_alpha"), facts: SessionMutationFacts()) == .done)
        var body = try #require(host.requests.last?.json)
        #expect(body["project_membership"] as? [String: String] == ["state": "assigned", "project_id": "p_alpha"])
        #expect(store.membership["s3"] == "p_alpha")

        #expect(await store.move("s3", to: .detach, facts: SessionMutationFacts()) == .done)
        body = try #require(host.requests.last?.json)
        #expect(body["project_membership"] as? [String: String] == ["state": "detached"])
        #expect(store.membership["s3"] == nil)

        #expect(await store.move("s3", to: .automatic, facts: SessionMutationFacts()) == .done)
        body = try #require(host.requests.last?.json)
        #expect(body["project_membership"] as? [String: String] == ["state": "auto"])

        let writes = host.requests.count
        #expect(await store.move("s3", to: .assign("auto:/repo"), facts: SessionMutationFacts())
                == .refused("That project is no longer available."))
        #expect(host.requests.count == writes)
    }

    @Test("Project creation uses projects.create, then reloads the tree")
    func createProject() async throws {
        let host = FakeOrganizationHost()
        host.handler = { _ in FakeOrganizationHost.json(Self.tree) }
        host.rpcHandler = { method, params in
            #expect(method == "projects.create")
            #expect(params["name"] as? String == "Launch")
            #expect(params["profile"] as? String == "default")
            return ["project": ["id": "p_new", "name": "Launch"]]
        }
        let store = SessionOrganizationStore()
        store.bind(scope: scope(), transport: host.transport)
        let result = await store.createProject(named: "  Launch ")
        #expect(result == .success("p_new"))
        #expect(store.projectCreation == .supported)
        #expect(host.requests.last?.path == "api/profiles/projects/tree")
        #expect(await store.createProject(named: "   ") == .failure(.invalid("Use a name of 1 to 80 characters.")))
    }

    @Test("Hosts without project creation or branching degrade explicitly")
    func unsupportedCapabilities() async {
        let host = FakeOrganizationHost()
        host.rpcHandler = { _, _ in throw HermesRPCError(code: -32601, message: "Method not found") }
        let store = SessionOrganizationStore()
        store.bind(scope: scope(), transport: host.transport)
        #expect(await store.createProject(named: "X") == .failure(.unavailable("This host does not support creating projects.")))
        #expect(store.projectCreation.isUnsupported)
        #expect(await store.fork("a", facts: SessionMutationFacts()) == .failure(.unavailable("This host does not support branching chats.")))
        #expect(store.branching.isUnsupported)
        // Once known unsupported, no further calls are made.
        let calls = host.rpcCalls.count
        _ = await store.fork("a", facts: SessionMutationFacts())
        #expect(host.rpcCalls.count == calls)

        let socketless = FakeOrganizationHost()
        let noSocket = SessionOrganizationStore()
        noSocket.bind(scope: scope(), transport: socketless.transport)
        if case .failure(.unavailable) = await noSocket.fork("a", facts: SessionMutationFacts()) {} else {
            Issue.record("fork without a gateway must be unavailable")
        }
    }

    @Test("Branch uses session.branch_stored and returns the stored id")
    func branchStored() async {
        let host = FakeOrganizationHost()
        host.rpcHandler = { method, params in
            #expect(method == "session.branch_stored")
            #expect(params["parent_session_id"] as? String == "a")
            #expect((params["idempotency_key"] as? String)?.isEmpty == false)
            return ["session_id": "rt-9", "stored_session_id": "b-1", "message_count": 4, "messages_omitted": false]
        }
        let store = SessionOrganizationStore()
        store.bind(scope: scope(), transport: host.transport)
        #expect(await store.fork("a", facts: SessionMutationFacts()) == .success("b-1"))
        #expect(store.branching == .supported)
    }

    // MARK: Search and lineage identity

    @Test("Server search parses hits and deduplicates compression lineage")
    func serverSearchLineage() async throws {
        let host = FakeOrganizationHost()
        host.handler = { request in
            #expect(request.path == "api/sessions/search")
            #expect(host.query(request, "q") == "deploy")
            return FakeOrganizationHost.json(["results": [
                ["id": "tip", "lineage_root": "root", "title": "Deploy", "snippet": ">>>deploy<<< done"],
                ["id": "mid", "lineage_root": "root", "title": "Deploy (old)"],
                ["id": "branch", "lineage_root": "branch", "title": "Deploy branch"],
                ["id": "a/b", "title": "Bad id"],
            ]])
        }
        let store = SessionOrganizationStore()
        store.bind(scope: scope(), transport: host.transport)
        await store.search("  deploy ", fallback: [])
        #expect(store.searchOrigin == .server)
        #expect(store.searchResults.map(\.id) == ["tip", "branch"])
        #expect(store.searchResults.first?.snippet == ">>>deploy<<< done")
    }

    @Test("Search falls back to local titles when the host search fails")
    func searchFallback() async {
        let host = FakeOrganizationHost()
        host.handler = { _ in throw URLError(.notConnectedToInternet) }
        let store = SessionOrganizationStore()
        store.bind(scope: scope(), transport: host.transport)
        let rows = [HermesSessionRow(id: "1", title: "Trip plans", source: "", messageCount: 1, lastActive: nil, isActive: false, pinned: false),
                    HermesSessionRow(id: "2", title: "Taxes", source: "", messageCount: 1, lastActive: nil, isActive: false, pinned: false)]
        await store.search("trip", fallback: rows)
        #expect(store.searchOrigin == .local)
        #expect(store.searchResults.map(\.id) == ["1"])
    }

    @Test("Sidebar history hits exclude listed, archived, Main Chat and duplicate lineage rows")
    func sidebarHistoryHits() {
        let hits = [
            SessionSearchHit(id: "listed", lineageRoot: "listed", title: "A", snippet: nil, archived: false, lastActive: nil),
            SessionSearchHit(id: "arch", lineageRoot: "arch", title: "B", snippet: nil, archived: true, lastActive: nil),
            SessionSearchHit(id: "main", lineageRoot: "main", title: "C", snippet: nil, archived: false, lastActive: nil),
            SessionSearchHit(id: "x1", lineageRoot: "r", title: "D", snippet: nil, archived: false, lastActive: nil),
            SessionSearchHit(id: "x2", lineageRoot: "r", title: "D", snippet: nil, archived: false, lastActive: nil),
            SessionSearchHit(id: "y", lineageRoot: "y", title: HermesChat.mainChatTitle, snippet: nil, archived: false, lastActive: nil),
        ]
        let shown = SidebarOrganization.historyHits(hits, origin: .server, query: "q", organizerQuery: "q",
                                                    shown: ["listed"], excluded: { $0 == "main" })
        #expect(shown.map(\.id) == ["x1"])
        #expect(SidebarOrganization.historyHits(hits, origin: .server, query: "new", organizerQuery: "q",
                                                shown: [], excluded: { _ in false }).isEmpty)
        #expect(SidebarOrganization.historyHits(hits, origin: .local, query: "q", organizerQuery: "q",
                                                shown: [], excluded: { _ in false }).isEmpty)
    }

    @Test("A slower earlier search cannot replace a newer one")
    func searchStaleness() async {
        let host = FakeOrganizationHost()
        var release: CheckedContinuation<Void, Never>?
        host.handler = { request in
            let q = host.query(request, "q") ?? ""
            return FakeOrganizationHost.json(["results": [["id": "hit-\(q)", "title": q]]])
        }
        host.gate = {
            if release == nil { await withCheckedContinuation { release = $0 } }
        }
        let store = SessionOrganizationStore()
        store.bind(scope: scope(), transport: host.transport)
        let slow = Task { await store.search("first", fallback: []) }
        while release == nil { await Task.yield() }
        host.gate = nil
        await store.search("second", fallback: [])
        release?.resume()
        await slow.value
        #expect(store.searchResults.map(\.id) == ["hit-second"])
        #expect(store.searchQuery == "second")
    }

    // MARK: Active-stream and pending-approval guard

    @Test("Streaming, approvals and unsent messages block move, archive, delete and branch")
    func mutationGuard() {
        let blocking: [SessionMutationFacts] = [
            SessionMutationFacts(streaming: true),
            SessionMutationFacts(pendingApproval: true),
            SessionMutationFacts(pendingOutgoing: true),
            SessionMutationFacts(unreadableQueue: true),
        ]
        for facts in blocking {
            for action in [SessionOrganizationAction.move, .archive, .delete, .fork] {
                #expect(SessionMutationGuard.blocker(for: action, facts: facts) != nil)
            }
            #expect(SessionMutationGuard.blocker(for: .pin, facts: facts) == nil)
            #expect(SessionMutationGuard.blocker(for: .unarchive, facts: facts) == nil)
        }
        let draft = SessionMutationFacts(localDraft: true)
        #expect(SessionMutationGuard.blocker(for: .move, facts: draft) == nil)
        #expect(SessionMutationGuard.blocker(for: .archive, facts: draft) != nil)
        #expect(SessionMutationGuard.blocker(for: .delete, facts: draft) != nil)
        #expect(SessionMutationGuard.blocker(for: .pin, facts: SessionMutationFacts(mutationInFlight: true)) != nil)
        #expect(SessionMutationGuard.blocker(for: .move, facts: SessionMutationFacts(isMainChat: true)) != nil)
        #expect(SessionMutationGuard.blocker(for: .move, facts: SessionMutationFacts()) == nil)
    }

    @Test("A blocked write never reaches the host")
    func blockedWriteSendsNothing() async {
        let host = FakeOrganizationHost()
        host.rpcHandler = { _, _ in ["stored_session_id": "x"] }
        let store = SessionOrganizationStore()
        store.bind(scope: scope(), transport: host.transport)
        let streaming = SessionMutationFacts(streaming: true)
        if case .blocked = await store.move("a", to: .detach, facts: streaming) {} else { Issue.record("move not blocked") }
        if case .blocked = await store.archive("a", facts: SessionMutationFacts(pendingApproval: true)) {} else { Issue.record("archive not blocked") }
        if case .blocked = await store.deletePermanently("a", facts: SessionMutationFacts(pendingOutgoing: true)) {} else { Issue.record("delete not blocked") }
        if case .failure(.blocked) = await store.fork("a", facts: streaming) {} else { Issue.record("fork not blocked") }
        #expect(host.requests.isEmpty)
        #expect(host.rpcCalls.isEmpty)
    }

    @Test("A second write to the same chat while one is in flight is refused")
    func concurrentWritesSameChat() async {
        let host = FakeOrganizationHost()
        var release: CheckedContinuation<Void, Never>?
        host.handler = { request in
            request.method == "GET" ? FakeOrganizationHost.json(snapshot("a")) : FakeOrganizationHost.json(["ok": true])
        }
        host.gate = { if release == nil { await withCheckedContinuation { release = $0 } } }
        let store = SessionOrganizationStore()
        store.bind(scope: scope(), transport: host.transport)
        let first = Task { await store.setPinned("a", pinned: true, facts: SessionMutationFacts()) }
        while release == nil { await Task.yield() }
        #expect(store.pendingIDs == ["a"])
        let second = await store.setPinned("a", pinned: false, facts: SessionMutationFacts())
        if case .blocked = second {} else { Issue.record("second write was not blocked") }
        host.gate = nil
        release?.resume()
        #expect(await first.value == .done)
        #expect(store.pendingIDs.isEmpty)
    }

    // MARK: Scope fencing

    @Test("Switching profile mid-write discards the answer and shows only that scope's data")
    func crossProfileFence() async {
        let host = FakeOrganizationHost()
        var release: CheckedContinuation<Void, Never>?
        host.handler = { request in
            if request.path == "api/sessions" {
                return FakeOrganizationHost.json(["sessions": [row("a-\(host.query(request, "profile")!)", archived: true)], "total": 1])
            }
            return request.method == "GET" ? FakeOrganizationHost.json(snapshot("a")) : FakeOrganizationHost.json(["ok": true])
        }
        let store = SessionOrganizationStore()
        let work = scope("work")
        store.bind(scope: work, transport: host.transport)
        await store.loadArchived(reset: true)
        #expect(store.archived.map(\.id) == ["a-work"])

        host.gate = { if release == nil { await withCheckedContinuation { release = $0 } } }
        let write = Task { await store.setPinned("a", pinned: true, facts: SessionMutationFacts()) }
        while release == nil { await Task.yield() }
        store.bind(scope: scope("home"), transport: host.transport)
        #expect(store.archived.isEmpty)
        host.gate = nil
        release?.resume()
        #expect(await write.value == .stale)
        #expect(host.requests.filter { $0.method == "PATCH" }.isEmpty)

        // Coming back shows the work profile's own cached page, never another's.
        store.bind(scope: work, transport: host.transport)
        #expect(store.archived.map(\.id) == ["a-work"])
    }

    @Test("Same profile name on another owner or sign-in is a different scope; no install id means no cache")
    func scopeIdentity() {
        let a = scope("default", owner: "host-a")
        let b = scope("default", owner: "host-b")
        let reauth = scope("default", owner: "host-a", authority: UUID())
        #expect(a != b)
        #expect(a != reauth)
        #expect(a.cacheKey != b.cacheKey)
        #expect(scope(install: nil).cacheKey == nil)
        // Length-prefixed: these cannot collide.
        let x = SessionOrganizationScope(owner: "ab", profile: "c", authority: nil, hasInstallation: true)
        let y = SessionOrganizationScope(owner: "a", profile: "bc", authority: nil, hasInstallation: true)
        #expect(x.cacheKey != y.cacheKey)
    }

    // MARK: Offline

    @Test("Offline keeps the last good archive page and says so")
    func offlineKeepsLastGood() async {
        let host = FakeOrganizationHost()
        host.handler = { _ in FakeOrganizationHost.json(["sessions": [row("a", archived: true)], "total": 1]) }
        let store = SessionOrganizationStore()
        store.bind(scope: scope(), transport: host.transport)
        await store.loadArchived(reset: true)
        host.handler = { _ in throw URLError(.notConnectedToInternet) }
        await store.loadArchived(reset: true)
        #expect(store.archived.map(\.id) == ["a"])
        guard case .offline = store.archivedState else { Issue.record("expected offline"); return }
        await store.loadProjects()
        guard case .offline = store.projectsState else { Issue.record("expected offline projects"); return }
        // A failed write while offline is refused, not queued or retried.
        #expect(await store.setPinned("a", pinned: true, facts: SessionMutationFacts()) == .refused("Could not reach the host."))
    }

    @Test("Disconnected initial binding reports offline, reconnect permits loading")
    func archiveInitialOfflineAndReconnect() async {
        let store = SessionOrganizationStore()
        store.bind(scope: nil, transport: nil)
        guard case .offline = store.archivedState else {
            Issue.record("Initial disconnected archive must report offline")
            return
        }
        let host = FakeOrganizationHost()
        host.handler = { _ in FakeOrganizationHost.json(["sessions": [row("new", archived: true)], "total": 1]) }
        store.bind(scope: scope(), transport: host.transport)
        #expect(store.archivedState == .idle)
        await store.loadArchived(reset: true)
        #expect(store.archivedState == .loaded)
        #expect(store.archived.map(\.id) == ["new"])
    }

    @Test("Same-scope disconnect fences a pending archive read and reconnect refreshes")
    func archiveDisconnectFencesRead() async {
        let store = SessionOrganizationStore()
        let current = scope()
        let host = FakeOrganizationHost()
        var release: CheckedContinuation<Void, Never>?
        host.gate = { await withCheckedContinuation { release = $0 } }
        host.handler = { _ in FakeOrganizationHost.json(["sessions": [row("old", archived: true)], "total": 1]) }
        store.bind(scope: current, transport: host.transport)
        let pending = Task { await store.loadArchived(reset: true) }
        while release == nil { await Task.yield() }
        store.bind(scope: current, transport: nil)
        guard case .offline = store.archivedState else {
            release?.resume()
            await pending.value
            Issue.record("Disconnect must report offline")
            return
        }
        let refreshed = FakeOrganizationHost()
        refreshed.handler = { _ in FakeOrganizationHost.json(["sessions": [row("fresh", archived: true)], "total": 1]) }
        store.bind(scope: current, transport: refreshed.transport)
        #expect(store.archivedState == .idle)
        await store.loadArchived(reset: true)
        release?.resume()
        await pending.value
        #expect(store.archivedState == .loaded)
        #expect(store.archived.map(\.id) == ["fresh"])
    }

    @Test("A host error is a failure, never an empty archive")
    func hostErrorIsNotEmpty() async {
        let host = FakeOrganizationHost()
        host.handler = { _ in FakeOrganizationHost.json(["detail": "storage_unavailable"], status: 503) }
        let store = SessionOrganizationStore()
        store.bind(scope: scope(), transport: host.transport)
        await store.loadArchived(reset: true)
        #expect(store.archivedState == .failed("The host could not reach its storage. Try again."))
    }

    // MARK: Concurrent desktop and phone edits

    @Test("A stale revision from a desktop edit is reported once and not resent")
    func staleRevisionConflict() async {
        let host = FakeOrganizationHost()
        host.handler = { request in
            request.method == "GET" ? FakeOrganizationHost.json(snapshot("a", revision: 3))
                : FakeOrganizationHost.json(["detail": "stale_revision"], status: 409)
        }
        let store = SessionOrganizationStore()
        store.bind(scope: scope(), transport: host.transport)
        let outcome = await store.setPinned("a", pinned: true, facts: SessionMutationFacts())
        #expect(outcome == .refused("It changed on another device. The list has been refreshed."))
        #expect(host.requests.filter { $0.method == "PATCH" }.count == 1)
    }

    @Test("A snapshot for a different session is refused before any write")
    func snapshotIdentityMismatch() async {
        let host = FakeOrganizationHost()
        host.handler = { _ in FakeOrganizationHost.json(snapshot("other")) }
        let store = SessionOrganizationStore()
        store.bind(scope: scope(), transport: host.transport)
        #expect(await store.archive("a", facts: SessionMutationFacts()) == .refused("The host did not identify this session."))
        #expect(host.requests.count == 1)
    }

    @Test("Unsafe session ids are refused before any request")
    func unsafeIDs() async {
        let host = FakeOrganizationHost()
        let store = SessionOrganizationStore()
        store.bind(scope: scope(), transport: host.transport)
        for id in ["", "..", "a/b", "a?x", "a#b"] {
            if case .refused = await store.setPinned(id, pinned: true, facts: SessionMutationFacts()) {} else {
                Issue.record("\(id) was not refused")
            }
        }
        #expect(host.requests.isEmpty)
    }

    @Test("Project filter narrows the sidebar by membership and All restores it")
    func sidebarProjectFilter() {
        let rows = ["a", "b", "c"].map {
            HermesSessionRow(id: $0, title: $0, source: "", messageCount: 1, lastActive: nil, isActive: false, pinned: false)
        }
        let membership = ["a": "p_1", "c": "p_2"]
        #expect(SidebarOrganization.filtered(rows, project: nil, membership: membership).map(\.id) == ["a", "b", "c"])
        #expect(SidebarOrganization.filtered(rows, project: "p_1", membership: membership).map(\.id) == ["a"])
    }
}
