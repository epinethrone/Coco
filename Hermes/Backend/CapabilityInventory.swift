import Foundation

// MARK: - Capability inventory
//
// One read-only, metadata-only snapshot of the host's installed and available
// capabilities (plugins, catalog entries, MCP servers) for one exact scope.
// Other features (for example personalization source coverage) may read the
// published `CapabilitySnapshot`; this file never reads personal sources,
// memory files, vault contents or secret values.
//
// Contracts used (Hermes Agent v1.0.4):
// - Gateway RPC `plugins.manage` (profile-scoped) actions `list`, `onboarding`,
//   `inspect`, `install`, `toggle`, `update`, `remove`, `settings`, `check`.
// - Gateway RPC `plugins.catalog.lookup`.
// - HTTP `GET /api/mcp/servers`, `PUT /api/mcp/servers/{name}/enabled`,
//   `POST /api/mcp/servers/{name}/test`, `DELETE /api/mcp/servers/{name}`.
// Anything else (desktop halves, `update_all`, `auto_update`, hosted connector
// disconnect) is deliberately not offered here.
//
// Field names inside individual plugin rows are decoded tolerantly: a value is
// shown only when the host actually reports it. Missing values stay unknown;
// nothing is invented or defaulted to a reassuring state.

/// The exact account, installation, profile and authentication generation a
/// capability read or write belongs to. Never contains the password.
struct CapabilityScope: Equatable, Hashable {
    let address: String
    let username: String
    let installID: String?
    let profile: String
    let authGeneration: UUID

    init(address: String, username: String, installID: String?, profile: String, authGeneration: UUID) {
        self.address = address
        self.username = username
        self.installID = installID
        self.profile = profile
        self.authGeneration = authGeneration
    }

    @MainActor init?(_ connection: HermesConnection) {
        guard connection.state == .connected, let server = connection.server else { return nil }
        self.init(address: server.address, username: server.username, installID: server.installID,
                  profile: connection.currentProfile, authGeneration: connection.authenticationGeneration)
    }

    /// Sensitive writes (install, update, remove, settings, server removal)
    /// require an encrypted connection, matching provider-secret writes.
    var isEncrypted: Bool { URL(string: address)?.scheme?.lowercased() == "https" }
}

enum CapabilityKind: String, Equatable {
    case plugin, catalogEntry, mcpServer
}

enum CapabilityCompatibility: Equatable {
    case compatible
    case incompatible(String?)
    case unknown

    var label: String {
        switch self {
        case .compatible: "Compatible"
        case .incompatible(let reason): reason.map { "Not compatible: \($0)" } ?? "Not compatible with this Hermes"
        case .unknown: "Not reported"
        }
    }
}

struct CapabilityProvenance: Equatable {
    var source: String?
    var repository: String?
    var sha: String?
    var tier: String?

    var isEmpty: Bool { source == nil && repository == nil && sha == nil && tier == nil }
    var shortSHA: String? { sha.map { String($0.prefix(12)) } }
}

/// A manifest-declared plugin setting. Secret settings keep only their name;
/// their value is never decoded, stored, displayed or written from Coco.
struct CapabilitySetting: Equatable, Identifiable {
    enum Kind: Equatable { case text, toggle, number, choice([String]) }
    let key: String
    let label: String
    let kind: Kind
    let value: String?
    let detail: String?
    let isSecret: Bool
    var id: String { key }
}

struct CapabilityRecord: Equatable, Identifiable {
    let kind: CapabilityKind
    /// Canonical write key. Rows without one (older hosts) are read-only.
    let key: String?
    let name: String
    var summary: String?
    var installed: Bool
    var enabled: Bool?
    var version: String?
    var compatibility: CapabilityCompatibility = .unknown
    var provenance = CapabilityProvenance()
    var scanVerdict: String?
    var restartRequired = false
    var updateTarget: String?
    var declaredAccess: [String] = []
    var capabilityHash: String?
    var health: String?
    var healthError: String?
    var transport: String?
    var tools: [String] = []
    var settings: [CapabilitySetting] = []

    var id: String { "\(kind.rawValue):\(key ?? name)" }
    var isReadOnly: Bool { key == nil }
}

enum CapabilityAreaStatus: Equatable {
    case unknown, ready, unsupported, failed
}

/// The shared, read-only capability status for one scope.
struct CapabilitySnapshot: Equatable {
    let scope: CapabilityScope
    var plugins: [CapabilityRecord] = []
    var available: [CapabilityRecord] = []
    var mcpServers: [CapabilityRecord] = []
    var pluginStatus: CapabilityAreaStatus = .unknown
    var catalogStatus: CapabilityAreaStatus = .unknown
    var mcpStatus: CapabilityAreaStatus = .unknown

    var restartRequired: Bool { plugins.contains { $0.restartRequired } }
    func plugin(_ key: String) -> CapabilityRecord? { plugins.first { $0.key == key } }
    func server(_ name: String) -> CapabilityRecord? { mcpServers.first { $0.name == name } }
}

// MARK: - Redaction

enum CapabilityRedaction {
    static let mask = "••••"
    private static let secretNameFragments = [
        "secret", "token", "password", "passwd", "passphrase", "credential", "api_key", "apikey",
        "api-key", "private_key", "privatekey", "access_key", "auth_key", "bearer", "cookie", "session_key"
    ]
    private static let secretValuePattern =
        #"(?i)(sk-[A-Za-z0-9_\-]{8,}|gh[pousr]_[A-Za-z0-9]{12,}|github_pat_[A-Za-z0-9_]{12,}|xox[abprs]-[A-Za-z0-9\-]{8,}|AKIA[0-9A-Z]{12,}|bearer\s+[A-Za-z0-9\-._~+/]{8,}=*)"#
    private static let assignmentPattern =
        #"(?i)\b([A-Za-z0-9_\-]*(?:secret|token|password|passwd|api_?key|credential|private_?key)[A-Za-z0-9_\-]*)\s*[=:]\s*("[^"]*"|'[^']*'|[^\s,;]+)"#

    static func isSecretName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return secretNameFragments.contains { lower.contains($0) }
    }

    static func looksSecret(_ value: String) -> Bool {
        value.range(of: secretValuePattern, options: .regularExpression) != nil
    }

    /// Host-supplied text (errors, warnings, findings) with any credential-like
    /// assignment or token value replaced by a mask. Bounded for display.
    static func scrub(_ text: String, limit: Int = 600) -> String {
        var output = text
        if let regex = try? NSRegularExpression(pattern: assignmentPattern) {
            output = regex.stringByReplacingMatches(in: output, range: NSRange(output.startIndex..., in: output),
                                                    withTemplate: "$1=\(mask)")
        }
        if let regex = try? NSRegularExpression(pattern: secretValuePattern) {
            output = regex.stringByReplacingMatches(in: output, range: NSRange(output.startIndex..., in: output),
                                                    withTemplate: mask)
        }
        output = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return output.count > limit ? String(output.prefix(limit)) + "…" : output
    }
}

// MARK: - Parsing

enum CapabilityParser {
    private static func string(_ value: Any?) -> String? {
        switch value {
        case let text as String:
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case let number as NSNumber where !(number === kCFBooleanTrue || number === kCFBooleanFalse):
            return number.stringValue
        default: return nil
        }
    }

    private static func strings(_ value: Any?) -> [String] {
        if let list = value as? [String] { return list.compactMap { string($0) } }
        if let list = value as? [[String: Any]] {
            return list.compactMap { string($0["name"]) ?? string($0["description"]) ?? string($0["label"]) }
        }
        if let map = value as? [String: Any] { return map.keys.sorted() }
        return []
    }

    private static func displayable(_ value: Any?) -> String? {
        guard let text = string(value) else { return nil }
        return CapabilityRedaction.scrub(text, limit: 300)
    }

    static func rows(_ value: Any?) -> [[String: Any]]? {
        if let list = value as? [[String: Any]] { return list }
        if let map = value as? [String: [String: Any]] {
            return map.keys.sorted().map { key in
                var row = map[key] ?? [:]
                if row["name"] == nil { row["name"] = key }
                return row
            }
        }
        return nil
    }

    /// Declared access as plain descriptions. Accepts the contract's
    /// `capabilities {declared, hash, descriptions}` object or a plain list.
    static func declaredAccess(_ value: Any?) -> (lines: [String], hash: String?) {
        if let object = value as? [String: Any] {
            let descriptions = strings(object["descriptions"])
            let declared = descriptions.isEmpty ? strings(object["declared"]) : descriptions
            return (declared.map { CapabilityRedaction.scrub($0, limit: 200) }, string(object["hash"]))
        }
        return (strings(value).map { CapabilityRedaction.scrub($0, limit: 200) }, nil)
    }

    static func provenance(_ row: [String: Any]) -> CapabilityProvenance {
        var result = CapabilityProvenance()
        if let source = row["source"] as? [String: Any] {
            result.source = displayable(source["type"]) ?? displayable(source["kind"])
            result.repository = displayable(source["repo"]) ?? displayable(source["identifier"]) ?? displayable(source["url"])
            result.sha = string(source["sha"])
            result.tier = displayable(source["tier"])
        } else {
            result.source = displayable(row["source"])
        }
        let catalog = row["catalog"] as? [String: Any] ?? [:]
        result.repository = result.repository ?? displayable(row["repo"]) ?? displayable(row["identifier"]) ?? displayable(catalog["repo"])
        result.sha = result.sha ?? string(row["sha"]) ?? string(row["pinned_sha"]) ?? string(catalog["sha"])
        result.tier = result.tier ?? displayable(row["tier"]) ?? displayable(catalog["tier"])
        return result
    }

    static func settings(_ value: Any?) -> [CapabilitySetting] {
        guard let rows = rows(value) else { return [] }
        return rows.compactMap { row in
            guard let key = string(row["key"]) ?? string(row["name"]) else { return nil }
            let type = (string(row["type"]) ?? "").lowercased()
            let secret = (row["secret"] as? Bool) == true || (row["sensitive"] as? Bool) == true
                || ["secret", "password", "credential"].contains(type) || CapabilityRedaction.isSecretName(key)
            let kind: CapabilitySetting.Kind
            if let options = row["options"] as? [Any] ?? row["choices"] as? [Any] ?? row["enum"] as? [Any] {
                kind = .choice(options.compactMap { string($0) })
            } else if ["bool", "boolean", "toggle"].contains(type) {
                kind = .toggle
            } else if ["int", "integer", "number", "float"].contains(type) {
                kind = .number
            } else {
                kind = .text
            }
            var value: String?
            if !secret {
                let raw = row["value"] ?? row["current"] ?? row["default"]
                if let flag = raw as? Bool { value = flag ? "true" : "false" } else { value = string(raw) }
                if let current = value, CapabilityRedaction.looksSecret(current) { value = nil }
            }
            return CapabilitySetting(key: key, label: displayable(row["label"]) ?? displayable(row["title"]) ?? key,
                                     kind: kind, value: value,
                                     detail: displayable(row["description"]) ?? displayable(row["help"]),
                                     isSecret: secret)
        }
    }

    static func plugin(_ row: [String: Any], kind: CapabilityKind = .plugin) -> CapabilityRecord? {
        guard let name = string(row["name"]) ?? string(row["key"]) else { return nil }
        let key = string(row["key"]).flatMap { $0.count <= 200 ? $0 : nil }
        var record = CapabilityRecord(kind: kind, key: key, name: displayable(row["label"]) ?? displayable(row["display_name"]) ?? name,
                                      summary: displayable(row["description"]) ?? displayable(row["summary"]),
                                      installed: kind == .plugin ? ((row["installed"] as? Bool) ?? true) : ((row["installed"] as? Bool) ?? false),
                                      enabled: row["enabled"] as? Bool)
        record.version = string(row["version"]) ?? string(row["installed_version"])
        if let compatible = row["compatible"] as? Bool {
            record.compatibility = compatible ? .compatible : .incompatible(displayable(row["compatibility"]) ?? displayable(row["incompatible_reason"]))
        } else if let detail = row["compatibility"] as? [String: Any], let ok = detail["ok"] as? Bool ?? detail["compatible"] as? Bool {
            record.compatibility = ok ? .compatible : .incompatible(displayable(detail["reason"]) ?? displayable(detail["message"]))
        }
        record.provenance = provenance(row)
        record.scanVerdict = displayable(row["scan_verdict"]) ?? displayable((row["scan"] as? [String: Any])?["verdict"])
        record.restartRequired = (row["restart_required"] as? Bool) == true || (row["restart_pending"] as? Bool) == true
        if let update = row["update"] as? [String: Any] {
            if (update["available"] as? Bool) != false {
                record.updateTarget = string(update["target"]) ?? string(update["version"]) ?? string(update["sha"]).map { String($0.prefix(12)) }
            }
        } else if (row["update_available"] as? Bool) == true {
            record.updateTarget = string(row["update_target"]) ?? string(row["latest_version"]) ?? "Available"
        }
        let access = declaredAccess(row["capabilities"])
        record.declaredAccess = access.lines
        record.capabilityHash = access.hash
        record.tools = strings(row["tools"]).map { CapabilityRedaction.scrub($0, limit: 120) }
        record.settings = settings(row["settings"] ?? row["settings_schema"])
        return record
    }

    /// `plugins.manage list`. Nil when the reply has no plugin list at all,
    /// so an unreadable answer is a failure, never an empty success.
    static func pluginList(_ result: [String: Any]) -> [CapabilityRecord]? {
        guard let rows = rows(result["plugins"]) else { return nil }
        var seen = Set<String>()
        return rows.compactMap { plugin($0) }.filter { seen.insert($0.id).inserted }
    }

    /// `plugins.manage onboarding`: curated catalog entries.
    static func catalog(_ result: [String: Any]) -> [CapabilityRecord]? {
        guard let rows = rows(result["entries"]) ?? rows(result["catalog"]) ?? rows(result["plugins"]) else { return nil }
        var seen = Set<String>()
        return rows.compactMap { plugin($0, kind: .catalogEntry) }.filter { seen.insert($0.id).inserted }
    }

    /// `GET /api/mcp/servers`: either a list or `{servers: [...]}`.
    static func mcpServers(_ data: Data) -> [CapabilityRecord]? {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let rows = (object as? [[String: Any]]) ?? rows((object as? [String: Any])?["servers"]) else { return nil }
        var seen = Set<String>()
        return rows.compactMap { row -> CapabilityRecord? in
            guard let name = string(row["name"]) ?? string(row["id"]),
                  let enabled = (row["enabled"] as? Bool) ?? (row["disabled"] as? Bool).map({ !$0 }) else { return nil }
            var record = CapabilityRecord(kind: .mcpServer, key: name, name: name,
                                          summary: displayable(row["description"]), installed: true, enabled: enabled)
            record.transport = displayable(row["transport"]) ?? displayable(row["type"])
            record.health = displayable(row["status"]) ?? displayable(row["state"])
            record.healthError = displayable(row["error"]) ?? displayable(row["last_error"])
            record.tools = strings(row["tools"]).map { CapabilityRedaction.scrub($0, limit: 120) }
            return record
        }.filter { seen.insert($0.id).inserted }
    }
}

// MARK: - Outcomes

enum CapabilityAction: String, Equatable {
    case install, enable, disable, update, remove, settings, serverEnable, serverDisable, serverRemove, serverTest
}

/// What the host confirmed, followed by an independent readback.
struct CapabilityReceipt: Equatable {
    let action: CapabilityAction
    let target: String
    /// The readback matched the requested end state.
    let verified: Bool
    var unchanged = false
    var restartRequired = false
    var activation: [String] = []
    var notes: [String] = []
}

/// A question the host asked before an install or update. Each kind of
/// question may be answered at most once per attempt.
struct CapabilityConsentRequest: Equatable {
    enum Reason: Equatable { case capabilities, cautionScan }
    let reason: Reason
    let lines: [String]
    let sha: String?
    let hash: String?
}

struct CapabilityConsentGrant: Equatable {
    var acceptCapabilities = false
    var capabilitySHA: String?
    var capabilityHash: String?
    var acceptCautionScan = false
}

enum CapabilityOutcome: Equatable {
    case confirmed(CapabilityReceipt)
    case needsConsent(CapabilityConsentRequest)
    case blocked(String)
    case rejected(String)
    case unsupported
    case unconfirmed
    case stale
    case busy
    case insecureTransport
    case unavailable

    var message: String? {
        switch self {
        case .confirmed(let receipt):
            if !receipt.verified { return "Hermes answered, but the change did not appear when Coco checked again. Review the list before trying again." }
            if receipt.unchanged { return "Already up to date." }
            return receipt.restartRequired ? "Saved. Restart Hermes on your Mac to finish." : "Saved and confirmed."
        case .needsConsent: return nil
        case .blocked(let reason): return reason
        case .rejected(let reason): return reason
        case .unsupported: return "This action is not available on the connected Hermes version."
        case .unconfirmed: return "Hermes did not confirm the change. Check the list before trying again."
        case .stale: return "The profile or connection changed. Nothing was applied to the new one."
        case .busy: return "Another change is still in progress."
        case .insecureTransport: return "Use an HTTPS connection to install, update, remove or configure plugins."
        case .unavailable: return "Connect to Hermes to manage plugins."
        }
    }
}

/// Lets read-only previews return `Result<_, CapabilityOutcome>`.
extension CapabilityOutcome: Error {}

struct CapabilityInstallPreview: Equatable, Identifiable {
    enum Origin: Equatable { case catalog(String), repository(String) }
    let origin: Origin
    let scope: CapabilityScope
    var name: String
    var provenance = CapabilityProvenance()
    var declaredAccess: [String] = []
    var capabilityHash: String?
    var warnings: [String] = []
    var insecure = false
    var components: [String] = []

    var id: String {
        switch origin {
        case .catalog(let name): "catalog:\(name)"
        case .repository(let identifier): "repo:\(identifier)"
        }
    }
}

struct CapabilityProbe: Equatable {
    let server: String
    let ok: Bool?
    let message: String?
    let tools: [String]
}

// MARK: - Transport

enum CapabilityTransportError: Error, Equatable {
    case http(Int)
    case stale
}

@MainActor
protocol CapabilityTransport: AnyObject {
    func currentScope() -> CapabilityScope?
    func rpc(_ method: String, _ params: [String: Any], scope: CapabilityScope) async throws -> [String: Any]
    func http(_ path: String, method: String, json: Any?, scope: CapabilityScope) async throws -> (status: Int, data: Data)
    func close()
}

/// Live transport: a dedicated gateway socket that carries only the plugin
/// management RPCs (no session is created on it), plus the signed HTTP client.
@MainActor
final class HermesCapabilityTransport: CapabilityTransport {
    static let allowedMethods: Set<String> = ["plugins.manage", "plugins.catalog.lookup"]
    private weak var connection: HermesConnection?
    private var gateway: HermesGateway?
    private var gatewayScope: CapabilityScope?

    init(connection: HermesConnection) { self.connection = connection }

    func currentScope() -> CapabilityScope? { connection.flatMap { CapabilityScope($0) } }

    func rpc(_ method: String, _ params: [String: Any], scope: CapabilityScope) async throws -> [String: Any] {
        guard Self.allowedMethods.contains(method), let connection, currentScope() == scope,
              let server = connection.server else { throw CapabilityTransportError.stale }
        if gateway?.isOpen != true || gatewayScope != scope {
            close()
            let socket = HermesGateway()
            socket.onServerRequest = nil
            try await socket.connect(connection: connection, base: server.baseURL)
            guard currentScope() == scope else { socket.close(notify: false); throw CapabilityTransportError.stale }
            gateway = socket
            gatewayScope = scope
        }
        guard let gateway else { throw CapabilityTransportError.stale }
        var scoped = params
        scoped["profile"] = scope.profile
        return try await gateway.call(method, scoped, timeout: 30)
    }

    func http(_ path: String, method: String, json: Any?, scope: CapabilityScope) async throws -> (status: Int, data: Data) {
        guard let connection, currentScope() == scope else { throw CapabilityTransportError.stale }
        let (data, response) = try await connection.signedRequest(
            path: path, method: method, json: json,
            query: [URLQueryItem(name: "profile", value: scope.profile)],
            allowRelogin: method == "GET")
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
    }

    func close() {
        gateway?.onEvent = nil
        gateway?.onClose = nil
        gateway?.close(notify: false)
        gateway = nil
        gatewayScope = nil
    }
}

// MARK: - Store

@MainActor
final class CapabilityInventoryStore: ObservableObject {
    enum Phase: Equatable { case idle, loading, ready, failed }

    @Published private(set) var snapshot: CapabilitySnapshot?
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var inFlight: String?
    @Published private(set) var lastProbe: CapabilityProbe?

    private var transport: CapabilityTransport?
    private var generation = 0
    private var loadTicket = UUID()

    init(transport: CapabilityTransport? = nil) { self.transport = transport }

    func bind(_ transport: CapabilityTransport) {
        guard self.transport == nil else { return }
        self.transport = transport
    }

    func close() {
        transport?.close()
        invalidate()
    }

    private func invalidate() {
        generation += 1
        loadTicket = UUID()
        snapshot = nil
        phase = .idle
        inFlight = nil
        lastProbe = nil
    }

    private struct Fence: Equatable {
        let scope: CapabilityScope
        let generation: Int
    }

    private func captureFence() -> Fence? {
        guard let scope = transport?.currentScope() else {
            if snapshot != nil || inFlight != nil { invalidate() }
            return nil
        }
        if let snapshot, snapshot.scope != scope { invalidate() }
        return Fence(scope: scope, generation: generation)
    }

    private func isCurrent(_ fence: Fence) -> Bool {
        !Task.isCancelled && generation == fence.generation && transport?.currentScope() == fence.scope
    }

    /// A reply arrived for a scope that is no longer current. Drop it, and
    /// drop the old scope's inventory so nothing from it stays on screen.
    private func stale(_ fence: Fence) -> CapabilityOutcome {
        if generation == fence.generation, transport?.currentScope() != fence.scope { invalidate() }
        return .stale
    }

    // MARK: Reads

    /// Loads the inventory for the current scope. A reply for an older scope or
    /// generation is discarded before it can be published.
    func load(force: Bool = false) async {
        guard let fence = captureFence(), let transport else { phase = .idle; return }
        if !force, phase == .loading { return }
        if !force, phase == .ready, snapshot?.scope == fence.scope { return }
        let ticket = UUID(); loadTicket = ticket
        phase = .loading
        guard let read = await readInventory(fence: fence, transport: transport),
              isCurrent(fence), loadTicket == ticket else {
            if generation == fence.generation, loadTicket == ticket { phase = snapshot == nil ? .idle : .ready }
            return
        }
        snapshot = read
        phase = read.pluginStatus == .failed && read.mcpStatus == .failed ? .failed : .ready
    }

    private func readInventory(fence: Fence, transport: CapabilityTransport) async -> CapabilitySnapshot? {
        var next = CapabilitySnapshot(scope: fence.scope)
        do {
            let reply = try await transport.rpc("plugins.manage", ["action": "list"], scope: fence.scope)
            guard isCurrent(fence) else { return nil }
            if let plugins = CapabilityParser.pluginList(reply) {
                next.plugins = plugins; next.pluginStatus = .ready
            } else { next.pluginStatus = .failed }
        } catch {
            guard isCurrent(fence) else { return nil }
            next.pluginStatus = Self.isUnsupported(error) ? .unsupported : .failed
        }
        if next.pluginStatus == .ready {
            do {
                let reply = try await transport.rpc("plugins.manage", ["action": "onboarding"], scope: fence.scope)
                guard isCurrent(fence) else { return nil }
                if let entries = CapabilityParser.catalog(reply) {
                    let installed = Set(next.plugins.map { $0.key ?? $0.name })
                    next.available = entries.filter { !installed.contains($0.key ?? $0.name) }
                    next.catalogStatus = .ready
                } else { next.catalogStatus = .failed }
            } catch {
                guard isCurrent(fence) else { return nil }
                next.catalogStatus = Self.isUnsupported(error) ? .unsupported : .failed
            }
        } else {
            next.catalogStatus = next.pluginStatus
        }
        do {
            let (status, data) = try await transport.http("api/mcp/servers", method: "GET", json: nil, scope: fence.scope)
            guard isCurrent(fence) else { return nil }
            if status == 200, let servers = CapabilityParser.mcpServers(data) {
                next.mcpServers = servers; next.mcpStatus = .ready
            } else {
                next.mcpStatus = [404, 405, 501].contains(status) ? .unsupported : .failed
            }
        } catch {
            guard isCurrent(fence) else { return nil }
            next.mcpStatus = .failed
        }
        return next
    }

    /// An independent post-write read for the same fence.
    private func readback(_ fence: Fence) async -> CapabilitySnapshot? {
        guard let transport, isCurrent(fence) else { return nil }
        let ticket = UUID(); loadTicket = ticket
        guard let read = await readInventory(fence: fence, transport: transport),
              isCurrent(fence), loadTicket == ticket else { return nil }
        snapshot = read
        phase = .ready
        return read
    }

    // MARK: Error taxonomy

    /// Capability detection: a missing method or route means unsupported, not failed.
    static func isUnsupported(_ error: Error) -> Bool {
        if let rpc = error as? HermesRPCError { return rpc.code == -32601 }
        if case CapabilityTransportError.http(let status) = error { return [404, 405, 501].contains(status) }
        return false
    }

    /// Transport failures (timeouts, dropped sockets, URL errors) after a write
    /// was sent are ambiguous: the host may or may not have applied it.
    static func isAmbiguous(_ error: Error) -> Bool {
        if let rpc = error as? HermesRPCError { return rpc.code == -1 || rpc.code == -2 }
        return error is URLError || error is CancellationError
    }

    private static func rejection(_ error: Error) -> CapabilityOutcome {
        if case CapabilityTransportError.stale = error { return .stale }
        if isUnsupported(error) { return .unsupported }
        if isAmbiguous(error) { return .unconfirmed }
        if let rpc = error as? HermesRPCError {
            return .rejected(CapabilityRedaction.scrub(rpc.message.isEmpty ? "Hermes refused the change." : rpc.message))
        }
        return .unconfirmed
    }

    // MARK: Writes

    private enum Admission { case admitted(Fence, CapabilityTransport), refused(CapabilityOutcome) }

    private func admit(_ label: String, sensitive: Bool) -> Admission {
        guard inFlight == nil else { return .refused(.busy) }
        guard let fence = captureFence(), let transport, let snapshot, snapshot.scope == fence.scope else {
            return .refused(.unavailable)
        }
        if sensitive && !fence.scope.isEncrypted { return .refused(.insecureTransport) }
        inFlight = label
        return .admitted(fence, transport)
    }

    private func finish(_ fence: Fence) {
        if generation == fence.generation { inFlight = nil }
    }

    private func pluginWrite(label: String, sensitive: Bool, params: [String: Any],
                             grant: CapabilityConsentGrant? = nil,
                             verify: @escaping (CapabilitySnapshot, [String: Any]) -> (Bool, [String]),
                             action: CapabilityAction, target: String) async -> CapabilityOutcome {
        let fence: Fence, transport: CapabilityTransport
        switch admit(label, sensitive: sensitive) {
        case .refused(let outcome): return outcome
        case .admitted(let f, let t): fence = f; transport = t
        }
        defer { finish(fence) }
        var request = params
        if let grant {
            if grant.acceptCapabilities {
                request["accept_capabilities"] = true
                if let sha = grant.capabilitySHA, let hash = grant.capabilityHash {
                    request["capability_consent"] = ["sha": sha, "hash": hash]
                }
            }
            if grant.acceptCautionScan { request["force"] = true }
        }
        let reply: [String: Any]
        do {
            reply = try await transport.rpc("plugins.manage", request, scope: fence.scope)
        } catch {
            guard isCurrent(fence) else { return stale(fence) }
            let outcome = Self.rejection(error)
            if outcome == .unconfirmed { _ = await readback(fence) }
            return outcome
        }
        guard isCurrent(fence) else { return stale(fence) }
        if let question = Self.consentQuestion(reply) {
            switch question {
            case .needsConsent(let request):
                let alreadyAnswered = request.reason == .capabilities ? grant?.acceptCapabilities == true
                                                                      : grant?.acceptCautionScan == true
                if alreadyAnswered { return .rejected("Hermes asked for the same approval again. Nothing was changed.") }
                return question
            default: return question
            }
        }
        if let failure = Self.explicitFailure(reply) { _ = await readback(fence); return failure }
        let restart = (reply["restart_required"] as? Bool) == true
        let unchanged = (reply["unchanged"] as? Bool) == true
        var notes = Self.notes(reply)
        let activation = Self.activation(reply["activation"])
        guard let read = await readback(fence) else { return stale(fence) }
        let (verified, extra) = verify(read, reply)
        notes += extra
        if restart, var updated = snapshot, let index = updated.plugins.firstIndex(where: { $0.key == target || $0.name == target }) {
            updated.plugins[index].restartRequired = true
            snapshot = updated
        }
        return .confirmed(CapabilityReceipt(action: action, target: target, verified: verified, unchanged: unchanged,
                                            restartRequired: restart,
                                            activation: activation, notes: notes))
    }

    func setPluginEnabled(_ record: CapabilityRecord, enabled: Bool) async -> CapabilityOutcome {
        guard let key = record.key, record.kind == .plugin else { return .unavailable }
        return await pluginWrite(label: "toggle:\(key)", sensitive: false,
                                 params: ["action": "toggle", "key": key, "enable": enabled],
                                 verify: { read, _ in (read.plugin(key)?.enabled == enabled, []) },
                                 action: enabled ? .enable : .disable, target: key)
    }

    func updatePlugin(_ record: CapabilityRecord, grant: CapabilityConsentGrant? = nil) async -> CapabilityOutcome {
        guard let key = record.key, record.kind == .plugin else { return .unavailable }
        return await pluginWrite(label: "update:\(key)", sensitive: true,
                                 params: ["action": "update", "key": key], grant: grant,
                                 verify: { read, reply in
                                     guard let row = read.plugin(key) else { return (false, []) }
                                     if let sha = reply["sha"] as? String, let current = row.provenance.sha {
                                         return (current.hasPrefix(sha) || sha.hasPrefix(current), [])
                                     }
                                     return (true, [])
                                 },
                                 action: .update, target: key)
    }

    func removePlugin(_ record: CapabilityRecord) async -> CapabilityOutcome {
        guard let key = record.key, record.kind == .plugin else { return .unavailable }
        return await pluginWrite(label: "remove:\(key)", sensitive: true,
                                 params: ["action": "remove", "key": key],
                                 verify: { read, reply in
                                     var notes: [String] = []
                                     if let provider = reply["cleared_memory_provider"] as? String, !provider.isEmpty {
                                         notes.append("The memory provider \(CapabilityRedaction.scrub(provider, limit: 80)) was turned off.")
                                     } else if (reply["cleared_memory_provider"] as? Bool) == true {
                                         notes.append("The plugin's memory provider was turned off.")
                                     }
                                     return (read.plugin(key) == nil, notes)
                                 },
                                 action: .remove, target: key)
    }

    /// Only manifest-declared, non-secret settings that actually changed.
    func saveSettings(_ record: CapabilityRecord, values: [String: String]) async -> CapabilityOutcome {
        guard let key = record.key, record.kind == .plugin else { return .unavailable }
        let declared = Dictionary(uniqueKeysWithValues: record.settings.map { ($0.key, $0) })
        var payload: [String: Any] = [:]
        for (name, value) in values {
            guard let setting = declared[name], !setting.isSecret, !CapabilityRedaction.isSecretName(name),
                  !CapabilityRedaction.looksSecret(value), value.count <= 2_000 else {
                return .rejected("Only non-secret plugin settings can be changed from Coco.")
            }
            guard setting.value != value else { continue }
            switch setting.kind {
            case .toggle: payload[name] = value == "true"
            case .number:
                guard let number = Double(value) else { return .rejected("\(setting.label) must be a number.") }
                payload[name] = number.rounded() == number && abs(number) < 1e15 ? Int(number) as Any : number
            case .choice(let options):
                guard options.contains(value) else { return .rejected("Choose one of the listed values for \(setting.label).") }
                payload[name] = value
            case .text: payload[name] = value
            }
        }
        guard !payload.isEmpty else { return .rejected("Nothing changed.") }
        let expected = payload
        return await pluginWrite(label: "settings:\(key)", sensitive: true,
                                 params: ["action": "settings", "key": key, "values": payload],
                                 verify: { read, _ in
                                     guard let row = read.plugin(key) else { return (false, []) }
                                     let current = Dictionary(uniqueKeysWithValues: row.settings.map { ($0.key, $0.value) })
                                     let matches = expected.allSatisfy { name, value in
                                         let wanted: String
                                         if let flag = value as? Bool { wanted = flag ? "true" : "false" } else { wanted = "\(value)" }
                                         guard let stored = current[name] ?? nil else { return false }
                                         return stored == wanted || Double(stored) == Double(wanted)
                                     }
                                     return (matches, [])
                                 },
                                 action: .settings, target: key)
    }

    // MARK: Install

    /// Read-only provenance for a curated catalog entry.
    func previewCatalogInstall(_ entry: CapabilityRecord) async -> Result<CapabilityInstallPreview, CapabilityOutcome> {
        guard let fence = captureFence(), let transport else { return .failure(.unavailable) }
        let name = entry.key ?? entry.name
        var preview = CapabilityInstallPreview(origin: .catalog(name), scope: fence.scope, name: entry.name,
                                               provenance: entry.provenance, declaredAccess: entry.declaredAccess,
                                               capabilityHash: entry.capabilityHash)
        do {
            let reply = try await transport.rpc("plugins.catalog.lookup", ["name": name], scope: fence.scope)
            guard isCurrent(fence) else { return .failure(stale(fence)) }
            let status = (reply["status"] as? String) ?? ((reply["found"] as? Bool) == true ? "found" : nil)
            guard status == "found" || reply["entry"] != nil, let found = reply["entry"] as? [String: Any] else {
                return .failure(.rejected(status == "unavailable" ? "The plugin catalog is unavailable right now."
                                                                  : "This plugin is not in the catalog."))
            }
            let provenance = CapabilityParser.provenance(found)
            preview.provenance.repository = provenance.repository ?? preview.provenance.repository
            preview.provenance.sha = provenance.sha ?? preview.provenance.sha
            preview.provenance.tier = provenance.tier ?? preview.provenance.tier
            preview.provenance.source = "Curated catalog"
            return .success(preview)
        } catch {
            guard isCurrent(fence) else { return .failure(stale(fence)) }
            return .failure(Self.rejection(error) == .unconfirmed ? .rejected("Could not read the catalog entry.") : Self.rejection(error))
        }
    }

    /// Read-only inspection of a repository before anything is installed.
    func previewRepositoryInstall(_ identifier: String) async -> Result<CapabilityInstallPreview, CapabilityOutcome> {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 500, !trimmed.contains(where: { $0.isWhitespace || $0.isNewline }),
              !CapabilityRedaction.looksSecret(trimmed), URL(string: trimmed)?.user == nil, URL(string: trimmed)?.password == nil else {
            return .failure(.rejected("Enter a repository without spaces or embedded credentials."))
        }
        guard let fence = captureFence(), let transport else { return .failure(.unavailable) }
        do {
            let reply = try await transport.rpc("plugins.manage", ["action": "inspect", "identifier": trimmed], scope: fence.scope)
            guard isCurrent(fence) else { return .failure(stale(fence)) }
            if let failure = Self.explicitFailure(reply) { return .failure(failure) }
            var preview = CapabilityInstallPreview(origin: .repository(trimmed), scope: fence.scope,
                                                   name: (reply["name"] as? String) ?? trimmed)
            preview.provenance = CapabilityProvenance(source: "Repository", repository: CapabilityRedaction.scrub(trimmed, limit: 300),
                                                      sha: reply["sha"] as? String, tier: nil)
            preview.insecure = (reply["insecure"] as? Bool) == true
            preview.warnings = Self.lines(reply["warnings"])
            var components: [String] = []
            for half in ["agent", "desktop"] where reply[half] != nil && !(reply[half] is NSNull) {
                components.append(half == "agent" ? "Agent plugin" : "Desktop component (not installed from Coco)")
                if let object = reply[half] as? [String: Any] {
                    let access = CapabilityParser.declaredAccess(object["capabilities"])
                    preview.declaredAccess += access.lines
                    preview.capabilityHash = preview.capabilityHash ?? access.hash
                }
            }
            let topAccess = CapabilityParser.declaredAccess(reply["capabilities"])
            preview.declaredAccess += topAccess.lines
            preview.capabilityHash = preview.capabilityHash ?? topAccess.hash
            preview.components = components
            guard preview.provenance.sha != nil else {
                return .failure(.rejected("Hermes did not report the exact commit it inspected, so Coco cannot install it safely."))
            }
            return .success(preview)
        } catch {
            guard isCurrent(fence) else { return .failure(stale(fence)) }
            let outcome = Self.rejection(error)
            return .failure(outcome == .unconfirmed ? .rejected("Could not inspect the repository.") : outcome)
        }
    }

    func install(_ preview: CapabilityInstallPreview, grant: CapabilityConsentGrant? = nil) async -> CapabilityOutcome {
        guard transport?.currentScope() == preview.scope else { return .stale }
        var params: [String: Any] = ["action": "install"]
        let target: String
        switch preview.origin {
        case .catalog(let name):
            params["catalog_name"] = name; target = name
        case .repository(let identifier):
            guard let sha = preview.provenance.sha else { return .unavailable }
            params["identifier"] = identifier; params["inspected_sha"] = sha; target = identifier
        }
        let before = Set(snapshot?.plugins.map(\.id) ?? [])
        let displayName = preview.name
        return await pluginWrite(label: "install:\(target)", sensitive: true, params: params, grant: grant,
                                 verify: { read, reply in
                                     let installedName = (reply["name"] as? String) ?? ((reply["plugin"] as? [String: Any])?["name"] as? String)
                                     let found = read.plugins.contains { row in
                                         if let installedName { return row.key == installedName || row.name == installedName }
                                         return !before.contains(row.id) || row.name == displayName
                                     }
                                     var notes = Self.lines(reply["warnings"])
                                     let missing = Self.lines(reply["missing_env"])
                                     if !missing.isEmpty {
                                         notes.append("Set these on your Mac before using it: \(missing.joined(separator: ", "))")
                                     }
                                     if let path = reply["after_install_path"] as? String, !path.isEmpty {
                                         notes.append("Follow the plugin's setup notes on your Mac.")
                                     }
                                     return (found, notes)
                                 },
                                 action: .install, target: displayName)
    }

    // MARK: MCP servers

    private static func validServerName(_ name: String) -> Bool {
        name.count <= 100 && name.range(of: "^[A-Za-z0-9][A-Za-z0-9_.-]*$", options: .regularExpression) != nil
    }

    func setServerEnabled(_ record: CapabilityRecord, enabled: Bool) async -> CapabilityOutcome {
        await serverWrite(record, action: enabled ? .serverEnable : .serverDisable, method: "PUT",
                          path: "api/mcp/servers/\(record.name)/enabled", json: ["enabled": enabled],
                          sensitive: false) { $0.server(record.name)?.enabled == enabled }
    }

    /// Disconnects the server from this profile and confirms it is gone.
    func removeServer(_ record: CapabilityRecord) async -> CapabilityOutcome {
        await serverWrite(record, action: .serverRemove, method: "DELETE",
                          path: "api/mcp/servers/\(record.name)", json: nil,
                          sensitive: true) { $0.server(record.name) == nil }
    }

    private func serverWrite(_ record: CapabilityRecord, action: CapabilityAction, method: String,
                             path: String, json: Any?, sensitive: Bool,
                             verify: @escaping (CapabilitySnapshot) -> Bool) async -> CapabilityOutcome {
        guard record.kind == .mcpServer, Self.validServerName(record.name),
              snapshot?.server(record.name) != nil else { return .unavailable }
        let fence: Fence, transport: CapabilityTransport
        switch admit("server:\(record.name)", sensitive: sensitive) {
        case .refused(let outcome): return outcome
        case .admitted(let f, let t): fence = f; transport = t
        }
        defer { finish(fence) }
        let status: Int, data: Data
        do {
            (status, data) = try await transport.http(path, method: method, json: json, scope: fence.scope)
        } catch {
            guard isCurrent(fence) else { return stale(fence) }
            if case CapabilityTransportError.stale = error { return .stale }
            _ = await readback(fence)
            return .unconfirmed
        }
        guard isCurrent(fence) else { return stale(fence) }
        if [404, 405, 501].contains(status) { _ = await readback(fence); return .unsupported }
        guard (200..<300).contains(status) else {
            _ = await readback(fence)
            if status == 0 || status >= 500 { return .unconfirmed }
            return .rejected(Self.httpMessage(data) ?? "Hermes refused the change.")
        }
        guard let read = await readback(fence) else { return stale(fence) }
        return .confirmed(CapabilityReceipt(action: action, target: record.name, verified: verify(read)))
    }

    /// Diagnostic probe. Never retried automatically.
    func testServer(_ record: CapabilityRecord) async -> CapabilityOutcome {
        guard record.kind == .mcpServer, Self.validServerName(record.name),
              snapshot?.server(record.name) != nil else { return .unavailable }
        let fence: Fence, transport: CapabilityTransport
        switch admit("test:\(record.name)", sensitive: false) {
        case .refused(let outcome): return outcome
        case .admitted(let f, let t): fence = f; transport = t
        }
        defer { finish(fence) }
        do {
            let (status, data) = try await transport.http("api/mcp/servers/\(record.name)/test", method: "POST",
                                                          json: [String: Any](), scope: fence.scope)
            guard isCurrent(fence) else { return stale(fence) }
            if [404, 405, 501].contains(status) { return .unsupported }
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            let tools = CapabilityParser.mcpTools(object)
            let ok = object["ok"] as? Bool ?? object["success"] as? Bool ?? ((200..<300).contains(status) ? nil : false)
            let message = (object["error"] as? String) ?? (object["message"] as? String) ?? (object["detail"] as? String)
            let probe = CapabilityProbe(server: record.name, ok: ok, message: message.map { CapabilityRedaction.scrub($0) }, tools: tools)
            lastProbe = probe
            return .confirmed(CapabilityReceipt(action: .serverTest, target: record.name, verified: ok == true,
                                                notes: probe.message.map { [$0] } ?? []))
        } catch {
            guard isCurrent(fence) else { return stale(fence) }
            if case CapabilityTransportError.stale = error { return .stale }
            return .unconfirmed
        }
    }

    // MARK: Reply helpers

    static func lines(_ value: Any?) -> [String] {
        if let text = value as? String, !text.isEmpty { return [CapabilityRedaction.scrub(text, limit: 300)] }
        if let list = value as? [Any] {
            return list.compactMap { item -> String? in
                if let text = item as? String { return text }
                if let object = item as? [String: Any] {
                    return (object["message"] as? String) ?? (object["name"] as? String) ?? (object["description"] as? String)
                }
                return nil
            }.map { CapabilityRedaction.scrub($0, limit: 300) }
        }
        return []
    }

    static func notes(_ reply: [String: Any]) -> [String] {
        var notes: [String] = []
        let deps = lines(reply["python_dependencies"])
        if !deps.isEmpty { notes.append("Requires: \(deps.joined(separator: ", "))") }
        let issues = lines(reply["known_issues"])
        notes += issues
        return notes
    }

    static func activation(_ value: Any?) -> [String] {
        guard let object = value as? [String: Any] else { return [] }
        var result: [String] = []
        if let now = object["activated_now"], !lines(now).isEmpty || (now as? [String: Any])?.isEmpty == false {
            result.append("Active now")
        }
        if let live = object["live_now"], !lines(live).isEmpty || (live as? [String: Any])?.isEmpty == false {
            result.append("Tools available from the next message")
        }
        if let deferred = object["deferred"], !lines(deferred).isEmpty || (deferred as? [String: Any])?.isEmpty == false {
            result.append("Some parts start with the next session")
        }
        let missing = lines(object["missing_dependencies"])
        if !missing.isEmpty { result.append("Missing dependencies: \(missing.joined(separator: ", "))") }
        if let error = object["load_error"] as? String, !error.isEmpty {
            result.append("Load error: \(CapabilityRedaction.scrub(error, limit: 200))")
        }
        return result
    }

    static func consentQuestion(_ reply: [String: Any]) -> CapabilityOutcome? {
        if (reply["consent_required"] as? Bool) == true {
            var lines = lines(reply["delta_lines"])
            if lines.isEmpty, let delta = reply["delta"] as? [String: Any] {
                for surface in delta.keys.sorted() {
                    for added in self.lines(delta[surface]) { lines.append("\(surface): \(added)") }
                }
            }
            if lines.isEmpty { lines = CapabilityParser.declaredAccess(reply["capabilities"]).lines }
            let access = CapabilityParser.declaredAccess(reply["capabilities"])
            return .needsConsent(CapabilityConsentRequest(reason: .capabilities, lines: lines,
                                                          sha: reply["sha"] as? String, hash: access.hash ?? reply["hash"] as? String))
        }
        let verdict = ((reply["scan_verdict"] as? String) ?? "").lowercased()
        if (reply["scan_blocked"] as? Bool) == true || (["caution", "dangerous"].contains(verdict) && (reply["ok"] as? Bool) != true) {
            let findings = lines(reply["scan_findings"])
            if verdict == "caution" {
                return .needsConsent(CapabilityConsentRequest(reason: .cautionScan, lines: findings, sha: nil, hash: nil))
            }
            return .blocked("The security scan blocked this plugin." + (findings.first.map { " \($0)" } ?? ""))
        }
        return nil
    }

    static func explicitFailure(_ reply: [String: Any]) -> CapabilityOutcome? {
        if (reply["ok"] as? Bool) == false || reply["error"] != nil {
            let message = (reply["error"] as? String) ?? (reply["message"] as? String) ?? "Hermes refused the change."
            return .rejected(CapabilityRedaction.scrub(message))
        }
        return nil
    }

    static func httpMessage(_ data: Data) -> String? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let text = (object["detail"] as? String) ?? (object["error"] as? String) ?? (object["message"] as? String)
        else { return nil }
        return CapabilityRedaction.scrub(text)
    }
}

extension CapabilityParser {
    static func mcpTools(_ object: [String: Any]) -> [String] {
        let value = object["tools"]
        if let list = value as? [String] { return list.map { CapabilityRedaction.scrub($0, limit: 120) } }
        if let list = value as? [[String: Any]] {
            return list.compactMap { $0["name"] as? String }.map { CapabilityRedaction.scrub($0, limit: 120) }
        }
        return []
    }
}
