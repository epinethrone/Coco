import Testing
import Foundation
@testable import Hermes

/// A scripted host for capability management. Mutations change the scripted
/// state so every readback is an independent read, like the real host.
@MainActor
final class FakeCapabilityHost: CapabilityTransport {
    var scope: CapabilityScope?
    var plugins: [[String: Any]] = []
    var catalog: [[String: Any]] = []
    var servers: [[String: Any]] = []
    var rpcLog: [(method: String, params: [String: Any])] = []
    var httpLog: [(method: String, path: String)] = []
    /// Per-action overrides; return nil to fall back to the default behaviour.
    var override: ((String, [String: Any]) throws -> [String: Any]?)?
    var httpOverride: ((String, String) throws -> (Int, Data)?)?
    var holdActions = Set<String>()
    private(set) var held: [CheckedContinuation<Void, Never>] = []
    var closed = 0

    func currentScope() -> CapabilityScope? { scope }

    func actions(_ action: String) -> [[String: Any]] {
        rpcLog.filter { $0.params["action"] as? String == action }.map(\.params)
    }

    func release() {
        let waiting = held; held = []
        waiting.forEach { $0.resume() }
    }

    func rpc(_ method: String, _ params: [String: Any], scope: CapabilityScope) async throws -> [String: Any] {
        guard self.scope == scope else { throw CapabilityTransportError.stale }
        var scoped = params; scoped["profile"] = scope.profile
        rpcLog.append((method, scoped))
        let action = params["action"] as? String ?? method
        if holdActions.remove(action) != nil {
            await withCheckedContinuation { held.append($0) }
        }
        if let reply = try override?(action, params) { return reply }
        switch action {
        case "list": return ["plugins": plugins]
        case "onboarding": return ["entries": catalog]
        case "toggle":
            if let index = plugins.firstIndex(where: { $0["key"] as? String == params["key"] as? String }) {
                plugins[index]["enabled"] = params["enable"] as? Bool
            }
            return ["ok": true, "name": params["key"] ?? ""]
        case "remove":
            plugins.removeAll { $0["key"] as? String == params["key"] as? String }
            return ["ok": true]
        case "settings":
            if let index = plugins.firstIndex(where: { $0["key"] as? String == params["key"] as? String }),
               var schema = plugins[index]["settings"] as? [[String: Any]],
               let values = params["values"] as? [String: Any] {
                for i in schema.indices {
                    if let key = schema[i]["key"] as? String, let value = values[key] { schema[i]["value"] = value }
                }
                plugins[index]["settings"] = schema
            }
            return ["ok": true]
        case "update": return ["ok": true, "sha": "abc123"]
        case "inspect": return ["sha": "feedface00112233", "agent": ["capabilities": ["descriptions": ["Reads calendar"]]]]
        case "install":
            plugins.append(["key": "newplug", "name": "newplug", "enabled": true, "version": "1.0"])
            return ["ok": true, "name": "newplug", "missing_env": ["NEWPLUG_TOKEN"]]
        case "plugins.catalog.lookup":
            return ["status": "found", "entry": ["name": params["name"] ?? "", "repo": "hermes/plugins", "sha": "0123456789abcdef", "tier": "official"]]
        default: throw HermesRPCError(code: -32601, message: "Method not found")
        }
    }

    func http(_ path: String, method: String, json: Any?, scope: CapabilityScope) async throws -> (status: Int, data: Data) {
        guard self.scope == scope else { throw CapabilityTransportError.stale }
        httpLog.append((method, path))
        if holdActions.remove("http:\(method)") != nil {
            await withCheckedContinuation { held.append($0) }
        }
        if let reply = try httpOverride?(method, path) { return reply }
        if method == "GET", path == "api/mcp/servers" {
            return (200, try JSONSerialization.data(withJSONObject: ["servers": servers]))
        }
        if method == "PUT", path.hasSuffix("/enabled"),
           let index = servers.firstIndex(where: { path == "api/mcp/servers/\($0["name"] as? String ?? "")/enabled" }),
           let body = json as? [String: Any] {
            servers[index]["enabled"] = body["enabled"]
            return (200, Data("{}".utf8))
        }
        if method == "DELETE" {
            servers.removeAll { path == "api/mcp/servers/\($0["name"] as? String ?? "")" }
            return (200, Data("{}".utf8))
        }
        if method == "POST", path.hasSuffix("/test") {
            return (200, Data(#"{"ok":true,"tools":[{"name":"search"},{"name":"fetch"}]}"#.utf8))
        }
        return (404, Data())
    }

    func close() { closed += 1 }
}

@Suite("Capability management parity")
@MainActor
struct CapabilityManagementParityTests {
    nonisolated static let generation = UUID()
    nonisolated static let scopeA = CapabilityScope(address: "https://mac.example.com", username: "zed", installID: "install-1",
                                        profile: "work", authGeneration: generation)
    nonisolated static let scopeB = CapabilityScope(address: "https://mac.example.com", username: "zed", installID: "install-1",
                                        profile: "home", authGeneration: generation)

    func host(scope: CapabilityScope = scopeA) -> FakeCapabilityHost {
        let host = FakeCapabilityHost()
        host.scope = scope
        host.plugins = [
            ["key": "calendar", "name": "calendar", "label": "Calendar", "version": "2.1.0", "enabled": true,
             "compatible": true, "source": ["type": "catalog", "repo": "hermes/calendar", "sha": "1111222233334444", "tier": "official"],
             "capabilities": ["declared": ["calendar.read"], "descriptions": ["Reads your calendar"], "hash": "h1"],
             "update": ["available": true, "version": "2.2.0"],
             "settings": [["key": "region", "type": "string", "value": "eu"],
                          ["key": "api_token", "type": "string", "value": "sk-livesecretvalue123456"],
                          ["key": "verbose", "type": "bool", "value": false]]],
            ["name": "legacy", "version": "0.1", "enabled": false]
        ]
        host.catalog = [["key": "calendar", "name": "calendar"], ["key": "notes", "name": "notes", "description": "Notes"]]
        host.servers = [["name": "github", "enabled": true, "transport": "stdio", "status": "connected"],
                        ["name": "files", "enabled": false]]
        return host
    }

    func loaded(_ host: FakeCapabilityHost) async -> CapabilityInventoryStore {
        let store = CapabilityInventoryStore(transport: host)
        await store.load(force: true)
        return store
    }

    // MARK: Inventory and isolation

    @Test("Inventory lists installed, available and MCP servers for one exact scope, metadata only")
    func inventory() async throws {
        let host = host()
        let store = await loaded(host)
        let snapshot = try #require(store.snapshot)
        #expect(snapshot.scope == Self.scopeA)
        #expect(snapshot.pluginStatus == .ready && snapshot.catalogStatus == .ready && snapshot.mcpStatus == .ready)
        let calendar = try #require(snapshot.plugin("calendar"))
        #expect(calendar.name == "Calendar")
        #expect(calendar.version == "2.1.0")
        #expect(calendar.enabled == true)
        #expect(calendar.compatibility == .compatible)
        #expect(calendar.provenance.repository == "hermes/calendar")
        #expect(calendar.provenance.tier == "official")
        #expect(calendar.declaredAccess == ["Reads your calendar"])
        #expect(calendar.capabilityHash == "h1")
        #expect(calendar.updateTarget == "2.2.0")
        let legacy = try #require(snapshot.plugins.first { $0.name == "legacy" })
        #expect(legacy.isReadOnly)
        #expect(legacy.compatibility == .unknown)
        #expect(snapshot.available.map(\.name) == ["notes"])
        #expect(snapshot.mcpServers.map(\.name) == ["github", "files"])
        #expect(snapshot.server("github")?.health == "connected")
        #expect(host.rpcLog.allSatisfy { $0.params["profile"] as? String == "work" })
    }

    @Test("A reply for a previous profile is dropped before it is published")
    func staleLoadIsDropped() async {
        let host = host()
        host.holdActions = ["list"]
        let store = CapabilityInventoryStore(transport: host)
        let pending = Task { await store.load(force: true) }
        for _ in 0..<100 where host.held.isEmpty { await Task.yield() }
        host.scope = Self.scopeB
        host.release()
        await pending.value
        #expect(store.snapshot == nil)
        await store.load(force: true)
        #expect(store.snapshot?.scope == Self.scopeB)
    }

    @Test("A write answered after a profile switch is reported stale and never publishes")
    func staleWriteIsDropped() async throws {
        let host = host()
        let store = await loaded(host)
        let calendar = try #require(store.snapshot?.plugin("calendar"))
        host.holdActions = ["toggle"]
        let pending = Task { await store.setPluginEnabled(calendar, enabled: false) }
        for _ in 0..<100 where host.held.isEmpty { await Task.yield() }
        host.scope = Self.scopeB
        host.release()
        #expect(await pending.value == .stale)
        #expect(store.snapshot?.scope != Self.scopeA)
        #expect(host.actions("toggle").count == 1)
    }

    @Test("Writes are refused when the inventory belongs to a different scope")
    func writeRequiresCurrentScope() async throws {
        let host = host()
        let store = await loaded(host)
        let calendar = try #require(store.snapshot?.plugin("calendar"))
        host.scope = Self.scopeB
        #expect(await store.setPluginEnabled(calendar, enabled: false) == .unavailable)
        #expect(host.actions("toggle").isEmpty)
        #expect(store.snapshot == nil)
    }

    // MARK: Unsupported hosts

    @Test("Missing RPC methods and routes are unsupported, not empty or failed")
    func unsupportedHost() async throws {
        let host = host()
        host.override = { action, _ in
            if action == "list" { throw HermesRPCError(code: -32601, message: "Method not found") }
            return nil
        }
        host.httpOverride = { method, _ in method == "GET" ? (404, Data()) : nil }
        let store = await loaded(host)
        let snapshot = try #require(store.snapshot)
        #expect(snapshot.pluginStatus == .unsupported)
        #expect(snapshot.catalogStatus == .unsupported)
        #expect(snapshot.mcpStatus == .unsupported)
        #expect(snapshot.plugins.isEmpty)
        #expect(host.actions("onboarding").isEmpty)
    }

    @Test("A route that answers 405 or 501 on write is unsupported")
    func unsupportedWrite() async throws {
        for status in [404, 405, 501] {
            let host = host()
            let store = await loaded(host)
            let github = try #require(store.snapshot?.server("github"))
            host.httpOverride = { method, _ in method == "PUT" ? (status, Data()) : nil }
            #expect(await store.setServerEnabled(github, enabled: false) == .unsupported)
            #expect(store.snapshot?.server("github")?.enabled == true)
        }
    }

    @Test("An unreadable list is a failure, never an empty success")
    func unreadableList() async throws {
        let host = host()
        host.override = { action, _ in action == "list" ? ["unexpected": true] : nil }
        let store = await loaded(host)
        #expect(store.snapshot?.pluginStatus == .failed)
        #expect(CapabilityParser.pluginList(["plugins": "nope"]) == nil)
        #expect(CapabilityParser.mcpServers(Data("[]".utf8)) == [])
        #expect(CapabilityParser.mcpServers(Data("{}".utf8)) == nil)
    }

    // MARK: Rejections and ambiguity

    @Test("A rejected operation reports the host's reason with secrets removed and keeps state")
    func rejectedOperation() async throws {
        let host = host()
        let store = await loaded(host)
        let calendar = try #require(store.snapshot?.plugin("calendar"))
        host.override = { action, _ in
            if action == "toggle" { throw HermesRPCError(code: 4003, message: "denied: api_key=sk-abcdef1234567890 not allowed") }
            return nil
        }
        let outcome = await store.setPluginEnabled(calendar, enabled: false)
        guard case .rejected(let message) = outcome else { Issue.record("Expected rejection, got \(outcome)"); return }
        #expect(!message.contains("sk-abcdef1234567890"))
        #expect(message.contains(CapabilityRedaction.mask))
        #expect(store.snapshot?.plugin("calendar")?.enabled == true)
        #expect(store.inFlight == nil)

        host.override = { action, _ in action == "remove" ? ["ok": false, "error": "Plugin is in use"] : nil }
        #expect(await store.removePlugin(calendar) == .rejected("Plugin is in use"))
        #expect(store.snapshot?.plugin("calendar") != nil)
    }

    @Test("An ambiguous write is reported unconfirmed, read back, and never retried")
    func ambiguousWriteIsNotRetried() async throws {
        let host = host()
        let store = await loaded(host)
        let calendar = try #require(store.snapshot?.plugin("calendar"))
        let listsBefore = host.actions("list").count
        host.override = { action, _ in
            if action == "remove" { throw HermesRPCError(code: -2, message: "The dashboard took too long to answer.") }
            return nil
        }
        #expect(await store.removePlugin(calendar) == .unconfirmed)
        #expect(host.actions("remove").count == 1)
        #expect(host.actions("list").count == listsBefore + 1)
        #expect(store.inFlight == nil)
    }

    @Test("A host success that the readback does not show is not reported as confirmed")
    func unverifiedReceipt() async throws {
        let host = host()
        let store = await loaded(host)
        let calendar = try #require(store.snapshot?.plugin("calendar"))
        host.override = { action, _ in action == "toggle" ? ["ok": true] : nil }
        let outcome = await store.setPluginEnabled(calendar, enabled: false)
        guard case .confirmed(let receipt) = outcome else { Issue.record("Expected receipt"); return }
        #expect(receipt.verified == false)
        #expect(outcome.message?.contains("did not appear") == true)
    }

    // MARK: Receipts

    @Test("Toggle receipts carry restart-required and activation from the host, confirmed by readback")
    func restartRequired() async throws {
        let host = host()
        let store = await loaded(host)
        let calendar = try #require(store.snapshot?.plugin("calendar"))
        host.override = { [unowned host] action, params in
            guard action == "toggle" else { return nil }
            host.plugins[0]["enabled"] = params["enable"] as? Bool
            return ["ok": true, "restart_required": true,
                    "activation": ["deferred": ["tools"], "missing_dependencies": ["requests"]]]
        }
        let outcome = await store.setPluginEnabled(calendar, enabled: false)
        guard case .confirmed(let receipt) = outcome else { Issue.record("Expected receipt"); return }
        #expect(receipt.verified)
        #expect(receipt.restartRequired)
        #expect(receipt.action == .disable)
        #expect(receipt.activation.contains("Some parts start with the next session"))
        #expect(receipt.activation.contains("Missing dependencies: requests"))
        #expect(store.snapshot?.plugin("calendar")?.enabled == false)
        #expect(store.snapshot?.restartRequired == true)
    }

    @Test("Removal is confirmed only when the plugin is gone, with memory provider note")
    func removalReadback() async throws {
        let host = host()
        let store = await loaded(host)
        let calendar = try #require(store.snapshot?.plugin("calendar"))
        host.override = { [unowned host] action, _ in
            guard action == "remove" else { return nil }
            host.plugins.removeFirst()
            return ["ok": true, "cleared_memory_provider": "calendar-memory"]
        }
        let outcome = await store.removePlugin(calendar)
        guard case .confirmed(let receipt) = outcome else { Issue.record("Expected receipt"); return }
        #expect(receipt.verified)
        #expect(receipt.notes.contains { $0.contains("calendar-memory") })
        #expect(store.snapshot?.plugin("calendar") == nil)
    }

    // MARK: Consent

    @Test("Updates ask once for widened access, send consent, and refuse a repeated question")
    func updateConsent() async throws {
        let host = host()
        let store = await loaded(host)
        let calendar = try #require(store.snapshot?.plugin("calendar"))
        host.override = { action, _ in
            action == "update" ? ["consent_required": true, "sha": "beef", "capabilities": ["hash": "h2"],
                                  "delta_lines": ["network: api.example.com"]] : nil
        }
        let first = await store.updatePlugin(calendar)
        guard case .needsConsent(let request) = first else { Issue.record("Expected consent"); return }
        #expect(request.reason == .capabilities)
        #expect(request.lines == ["network: api.example.com"])
        let grant = CapabilityConsentGrant(acceptCapabilities: true, capabilitySHA: request.sha, capabilityHash: request.hash)
        let second = await store.updatePlugin(calendar, grant: grant)
        guard case .rejected = second else { Issue.record("Expected refusal of a repeated question"); return }
        let sent = try #require(host.actions("update").last)
        #expect(sent["accept_capabilities"] as? Bool == true)
        #expect((sent["capability_consent"] as? [String: String]) == ["sha": "beef", "hash": "h2"])
        #expect(host.actions("update").count == 2)
    }

    @Test("A dangerous scan blocks without an override; a caution scan asks once and then forces")
    func scanVerdicts() async throws {
        let host = host()
        let store = await loaded(host)
        let calendar = try #require(store.snapshot?.plugin("calendar"))
        host.override = { action, _ in
            action == "update" ? ["scan_blocked": true, "scan_verdict": "dangerous", "scan_findings": ["Downloads a binary"]] : nil
        }
        guard case .blocked(let reason) = await store.updatePlugin(calendar) else { Issue.record("Expected block"); return }
        #expect(reason.contains("Downloads a binary"))

        var calls = 0
        host.override = { action, params in
            guard action == "update" else { return nil }
            calls += 1
            if params["force"] as? Bool == true { return ["ok": true, "sha": "1111222233334444"] }
            return ["scan_blocked": true, "scan_verdict": "caution", "scan_findings": ["Runs a shell command"]]
        }
        guard case .needsConsent(let request) = await store.updatePlugin(calendar) else { Issue.record("Expected review"); return }
        #expect(request.reason == .cautionScan)
        let outcome = await store.updatePlugin(calendar, grant: CapabilityConsentGrant(acceptCautionScan: true))
        guard case .confirmed(let receipt) = outcome else { Issue.record("Expected receipt"); return }
        #expect(receipt.verified)
        #expect(calls == 2)
    }

    @Test("Repository installs inspect first, pin the inspected commit, and report missing settings by name")
    func repositoryInstall() async throws {
        let host = host()
        let store = await loaded(host)
        let preview = try await store.previewRepositoryInstall("owner/newplug").get()
        #expect(preview.provenance.sha == "feedface00112233")
        #expect(preview.declaredAccess == ["Reads calendar"])
        #expect(host.actions("install").isEmpty)
        let outcome = await store.install(preview)
        guard case .confirmed(let receipt) = outcome else { Issue.record("Expected receipt"); return }
        #expect(receipt.verified)
        #expect(receipt.notes.contains { $0.contains("NEWPLUG_TOKEN") })
        let sent = try #require(host.actions("install").first)
        #expect(sent["identifier"] as? String == "owner/newplug")
        #expect(sent["inspected_sha"] as? String == "feedface00112233")

        host.override = { action, _ in action == "inspect" ? ["warnings": ["no sha"]] : nil }
        guard case .failure(.rejected) = await store.previewRepositoryInstall("owner/other") else {
            Issue.record("An inspection without a commit must not be installable"); return
        }
        guard case .failure(.rejected) = await store.previewRepositoryInstall("https://user:pw@example.com/x.git") else {
            Issue.record("Embedded credentials must be refused"); return
        }
    }

    @Test("Catalog installs read provenance before consent")
    func catalogPreview() async throws {
        let host = host()
        let store = await loaded(host)
        let notes = try #require(store.snapshot?.available.first)
        let preview = try await store.previewCatalogInstall(notes).get()
        #expect(preview.provenance.repository == "hermes/plugins")
        #expect(preview.provenance.tier == "official")
        #expect(preview.provenance.sha == "0123456789abcdef")
        #expect(host.actions("install").isEmpty)
    }

    @Test("Sensitive writes require HTTPS and send nothing otherwise")
    func insecureTransport() async throws {
        let plain = CapabilityScope(address: "http://192.168.1.4:9119", username: "zed", installID: "install-1",
                                    profile: "work", authGeneration: Self.generation)
        let host = host(scope: plain)
        let store = await loaded(host)
        let calendar = try #require(store.snapshot?.plugin("calendar"))
        let github = try #require(store.snapshot?.server("github"))
        #expect(await store.updatePlugin(calendar) == .insecureTransport)
        #expect(await store.removePlugin(calendar) == .insecureTransport)
        #expect(await store.saveSettings(calendar, values: ["region": "us"]) == .insecureTransport)
        #expect(await store.removeServer(github) == .insecureTransport)
        #expect(host.actions("update").isEmpty && host.actions("remove").isEmpty && host.actions("settings").isEmpty)
        #expect(!host.httpLog.contains { $0.method == "DELETE" })
    }

    // MARK: Redaction

    @Test("Secret settings never keep a value and cannot be written from Coco")
    func redaction() async throws {
        let host = host()
        let store = await loaded(host)
        let calendar = try #require(store.snapshot?.plugin("calendar"))
        let token = try #require(calendar.settings.first { $0.key == "api_token" })
        #expect(token.isSecret)
        #expect(token.value == nil)
        #expect(!String(describing: store.snapshot as Any).contains("sk-livesecretvalue123456"))
        #expect(await store.saveSettings(calendar, values: ["api_token": "new"]) ==
                .rejected("Only non-secret plugin settings can be changed from Coco."))
        #expect(await store.saveSettings(calendar, values: ["region": "sk-abcdefghijklmnop"]) ==
                .rejected("Only non-secret plugin settings can be changed from Coco."))
        #expect(await store.saveSettings(calendar, values: ["undeclared": "x"]) ==
                .rejected("Only non-secret plugin settings can be changed from Coco."))
        #expect(host.actions("settings").isEmpty)

        let outcome = await store.saveSettings(calendar, values: ["region": "us", "verbose": "true"])
        guard case .confirmed(let receipt) = outcome else { Issue.record("Expected receipt, got \(outcome)"); return }
        #expect(receipt.verified)
        let sent = try #require(host.actions("settings").first?["values"] as? [String: Any])
        #expect(Set(sent.keys) == ["region", "verbose"])
        #expect(sent["verbose"] as? Bool == true)

        #expect(CapabilityRedaction.scrub("token: ghp_abcdefghijklmnopqrstuv failed").contains("ghp_") == false)
        #expect(CapabilityRedaction.scrub("Authorization Bearer abcdefghijklmnop").contains("abcdefghijklmnop") == false)
        #expect(CapabilityRedaction.scrub("plain error") == "plain error")
    }

    // MARK: Duplicate taps

    @Test("A second tap while a write is in flight is refused without a second request")
    func duplicateTaps() async throws {
        let host = host()
        let store = await loaded(host)
        let calendar = try #require(store.snapshot?.plugin("calendar"))
        let github = try #require(store.snapshot?.server("github"))
        host.holdActions = ["toggle"]
        let first = Task { await store.setPluginEnabled(calendar, enabled: false) }
        for _ in 0..<100 where host.held.isEmpty { await Task.yield() }
        #expect(store.inFlight != nil)
        #expect(await store.setPluginEnabled(calendar, enabled: false) == .busy)
        #expect(await store.removeServer(github) == .busy)
        host.release()
        guard case .confirmed(let receipt) = await first.value else { Issue.record("Expected receipt"); return }
        #expect(receipt.verified)
        #expect(host.actions("toggle").count == 1)
        #expect(!host.httpLog.contains { $0.method == "DELETE" })
        #expect(store.inFlight == nil)
    }

    // MARK: MCP diagnostics and disconnect

    @Test("MCP disconnect and removal are confirmed by readback; the probe reports tools")
    func mcpLifecycle() async throws {
        let host = host()
        let store = await loaded(host)
        let github = try #require(store.snapshot?.server("github"))
        guard case .confirmed(let disabled) = await store.setServerEnabled(github, enabled: false) else {
            Issue.record("Expected receipt"); return
        }
        #expect(disabled.verified)
        #expect(store.snapshot?.server("github")?.enabled == false)

        guard case .confirmed(let probe) = await store.testServer(github) else { Issue.record("Expected probe"); return }
        #expect(probe.verified)
        #expect(store.lastProbe?.server == "github")
        #expect(store.lastProbe?.tools == ["search", "fetch"])

        guard case .confirmed(let removed) = await store.removeServer(github) else { Issue.record("Expected receipt"); return }
        #expect(removed.verified)
        #expect(store.snapshot?.server("github") == nil)
        #expect(host.httpLog.filter { $0.method == "DELETE" }.map(\.path) == ["api/mcp/servers/github"])

        let files = try #require(store.snapshot?.server("files"))
        host.httpOverride = { method, _ in method == "DELETE" ? (200, Data("{}".utf8)) : nil }
        guard case .confirmed(let unverified) = await store.removeServer(files) else { Issue.record("Expected receipt"); return }
        #expect(unverified.verified == false)
    }

    @Test("Server names that could escape the route are refused before any request")
    func serverNameValidation() async {
        let host = host()
        host.servers = [["name": "../config", "enabled": true]]
        let store = await loaded(host)
        let record = CapabilityRecord(kind: .mcpServer, key: "../config", name: "../config", installed: true, enabled: true)
        #expect(await store.removeServer(record) == .unavailable)
        #expect(!host.httpLog.contains { $0.method == "DELETE" })
    }

    @Test("Plugins is a child of Agent settings")
    func route() {
        #expect(CocoSettingsRoute.agentChildren.contains(.plugins))
        #expect(!CocoSettingsRoute.rootGroups.flatMap { $0 }.contains(.plugins))
    }
}
