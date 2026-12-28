import Foundation

// Typed client for the host's fleet routes (installed Hermes v1.0.4):
//   GET    /api/status                         public identity card
//   GET    /api/gateway-connections            saved gateways (webapp surface only)
//   DELETE /api/gateway-connections/{id}       LOCAL UNLINK of a saved gateway row
//   GET    /api/cloud/machines                 cloud listing snapshot
//   POST   /api/cloud/machines/refresh         re-list
//   GET    /api/cloud/agents                   portal agent discovery
//   POST   /api/cloud/agents/{id}/connect      clear disconnect suppression
//   DELETE /api/profiles/{name}                REMOTE profile deletion
//
// Unlinking and remote deletion are separate methods with separate inputs.
// Unlink never touches a profile; remote deletion requires an explicit,
// scope-bound confirmation and is never used to remove a link. Responses carry
// no secrets: the registry exposes only `tokenSet`, `tokenPreview` and header
// names, and this client does not decode anything else.

// MARK: - Models

struct FleetHostStatus: Decodable, Equatable {
    var version: String?
    var installID: String?
    var authRequired: Bool?
    var gatewayMode: String?
    var overall: String?

    enum CodingKeys: String, CodingKey {
        case version, overall
        case installID = "install_id"
        case authRequired = "auth_required"
        case gatewayMode = "gateway_mode"
    }

    init(version: String? = nil, installID: String? = nil, authRequired: Bool? = nil,
         gatewayMode: String? = nil, overall: String? = nil) {
        self.version = version; self.installID = installID; self.authRequired = authRequired
        self.gatewayMode = gatewayMode; self.overall = overall
    }

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        version = try? box.decodeIfPresent(String.self, forKey: .version)
        installID = try? box.decodeIfPresent(String.self, forKey: .installID)
        authRequired = try? box.decodeIfPresent(Bool.self, forKey: .authRequired)
        gatewayMode = try? box.decodeIfPresent(String.self, forKey: .gatewayMode)
        // `overall` may be a string or an object depending on deployment.
        overall = try? box.decodeIfPresent(String.self, forKey: .overall)
    }
}

enum GatewayConnectionKind: String, Decodable, Equatable {
    case local, remote, cloud, ssh, unknown
    init(from decoder: Decoder) throws {
        self = GatewayConnectionKind(rawValue: (try? decoder.singleValueContainer().decode(String.self)) ?? "") ?? .unknown
    }
}

struct GatewayConnectionRow: Decodable, Identifiable, Equatable {
    let id: String
    let kind: GatewayConnectionKind
    let label: String
    let url: String?
    let authMode: String?
    let tokenSet: Bool?
    let tokenPreview: String?
    let headerNames: [String]?
    let cloudAccountId: String?
    let cloudMachineId: String?
    let autoDiscovered: Bool?

    /// The host refuses to remove the attached gateway's own row.
    var isUnlinkable: Bool { kind != .local && id != GatewayConnectionsRegistry.localConnectionID }
    var isCloudLinked: Bool { cloudAccountId != nil && cloudMachineId != nil }
    /// A hand-saved row adopted by cloud sync keeps its own kind but gains a
    /// machine link. Show the link source so unlink is not mistaken for delete.
    var isAdoptedHandSaved: Bool { isCloudLinked && autoDiscovered != true }
}

struct DisconnectedCloudMachine: Decodable, Equatable, Hashable {
    let accountId: String
    let machineId: String
}

struct GatewayConnectionsRegistry: Decodable, Equatable {
    static let localConnectionID = "local"

    struct Quarantined: Decodable, Equatable {
        let reason: String?
        let label: String?
    }

    let version: Int?
    let primary: String?
    let launchMode: String?
    let lastUsed: String?
    let connections: [GatewayConnectionRow]
    let quarantined: [Quarantined]
    let disconnectedCloudMachines: [DisconnectedCloudMachine]

    enum CodingKeys: String, CodingKey {
        case version, primary, launchMode, lastUsed, connections, quarantined, disconnectedCloudMachines
    }

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        version = try? box.decodeIfPresent(Int.self, forKey: .version)
        primary = try? box.decodeIfPresent(String.self, forKey: .primary)
        launchMode = try? box.decodeIfPresent(String.self, forKey: .launchMode)
        lastUsed = try? box.decodeIfPresent(String.self, forKey: .lastUsed)
        connections = try box.decode([GatewayConnectionRow].self, forKey: .connections)
        quarantined = (try? box.decodeIfPresent([Quarantined].self, forKey: .quarantined)) ?? []
        disconnectedCloudMachines = (try? box.decodeIfPresent([DisconnectedCloudMachine].self,
                                                               forKey: .disconnectedCloudMachines)) ?? []
    }
}

private struct RegistryEnvelope: Decodable {
    let ok: Bool?
    let registry: GatewayConnectionsRegistry
}

struct CloudMachine: Decodable, Identifiable, Equatable {
    let id: String
    let name: String?
    let status: String?
    let health: String?
    let dashboardUrl: String?
    let accountId: String?
    let connectionId: String?
    let missing: Bool
    let isSelf: Bool
    let disconnected: Bool
    let asleep: Bool

    enum CodingKeys: String, CodingKey {
        case id, name, status, health, dashboardUrl, accountId, connectionId, missing, disconnected, asleep
        case isSelf = "self"
    }

    init(id: String, name: String? = nil, status: String? = "RUNNING", health: String? = nil,
         dashboardUrl: String? = nil, accountId: String? = nil, connectionId: String? = nil,
         missing: Bool = false, isSelf: Bool = false, disconnected: Bool = false, asleep: Bool = false) {
        self.id = id; self.name = name; self.status = status; self.health = health
        self.dashboardUrl = dashboardUrl; self.accountId = accountId; self.connectionId = connectionId
        self.missing = missing; self.isSelf = isSelf; self.disconnected = disconnected; self.asleep = asleep
    }

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        id = try box.decode(String.self, forKey: .id)
        name = try? box.decodeIfPresent(String.self, forKey: .name)
        status = try? box.decodeIfPresent(String.self, forKey: .status)
        health = try? box.decodeIfPresent(String.self, forKey: .health)
        dashboardUrl = try? box.decodeIfPresent(String.self, forKey: .dashboardUrl)
        accountId = try? box.decodeIfPresent(String.self, forKey: .accountId)
        connectionId = try? box.decodeIfPresent(String.self, forKey: .connectionId)
        missing = (try? box.decodeIfPresent(Bool.self, forKey: .missing)) ?? false
        isSelf = (try? box.decodeIfPresent(Bool.self, forKey: .isSelf)) ?? false
        disconnected = (try? box.decodeIfPresent(Bool.self, forKey: .disconnected)) ?? false
        asleep = (try? box.decodeIfPresent(Bool.self, forKey: .asleep)) ?? false
    }
}

struct CloudAccountListing: Decodable, Equatable {
    struct Account: Decodable, Equatable {
        let id: String?
        let label: String?
        let canConnect: Bool?
    }
    enum State: String, Decodable, Equatable {
        case loading, error, ready, idle, unknown
        init(from decoder: Decoder) throws {
            self = State(rawValue: (try? decoder.singleValueContainer().decode(String.self)) ?? "") ?? .unknown
        }
    }

    let account: Account?
    let machines: [CloudMachine]
    let state: State
    let error: String?
    let errorCode: String?
    /// Milliseconds since 1970, or nil when no listing has completed.
    let listedAt: Double?

    init(account: Account? = nil, machines: [CloudMachine], state: State, error: String? = nil,
         errorCode: String? = nil, listedAt: Double?) {
        self.account = account; self.machines = machines; self.state = state
        self.error = error; self.errorCode = errorCode; self.listedAt = listedAt
    }

    /// Only a ready listing with a completion time can vouch for its rows.
    var isComplete: Bool { state == .ready && listedAt != nil }
}

struct CloudMachinesSnapshot: Decodable, Equatable {
    struct SelfIdentity: Decodable, Equatable { let machineId: String? }
    let portalBaseUrl: String?
    let accounts: [CloudAccountListing]
    let canDisconnect: Bool?
    let selfIdentity: SelfIdentity?

    enum CodingKeys: String, CodingKey {
        case portalBaseUrl, accounts, canDisconnect
        case selfIdentity = "self"
    }

    init(portalBaseUrl: String? = nil, accounts: [CloudAccountListing], canDisconnect: Bool? = true,
         selfIdentity: SelfIdentity? = nil) {
        self.portalBaseUrl = portalBaseUrl; self.accounts = accounts
        self.canDisconnect = canDisconnect; self.selfIdentity = selfIdentity
    }
}

struct CloudAgentsDiscovery: Decodable, Equatable {
    struct Agent: Decodable, Equatable, Identifiable {
        let id: String
        let name: String?
        let status: String?
    }
    let agents: [Agent]
    let needsOrgSelection: Bool

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        agents = (try? box.decodeIfPresent([Agent].self, forKey: .agents)) ?? []
        needsOrgSelection = (try? box.decodeIfPresent(Bool.self, forKey: .needsOrgSelection)) ?? false
    }
    enum CodingKeys: String, CodingKey { case agents, needsOrgSelection }
}

// MARK: - Health classification

/// What the iPhone can honestly say about one fleet entry.
enum FleetEntryHealth: Equatable {
    /// This entry is the attached gateway itself.
    case thisGateway
    /// Listed by a complete, fresh listing and running.
    case live
    /// Listed and present, but asleep or not running.
    case asleep
    /// A complete listing no longer contains it. Stale link; can be unlinked.
    case missing
    /// Suppressed by an earlier unlink; can be reconnected.
    case disconnected
    /// The listing that would vouch for it failed, never completed or is old.
    /// Not shown as healthy; refresh first.
    case unverified(reason: String)

    var label: String {
        switch self {
        case .thisGateway: "This gateway"
        case .live: "Online"
        case .asleep: "Asleep"
        case .missing: "No longer listed"
        case .disconnected: "Disconnected"
        case .unverified: "Not verified"
        }
    }

    var isStale: Bool {
        switch self {
        case .missing, .unverified: true
        default: false
        }
    }
}

enum FleetHealth {
    /// The host's own cache window (`STALE_AFTER_S`).
    static let staleAfter: TimeInterval = 60

    static func classify(_ machine: CloudMachine, in listing: CloudAccountListing, now: Date) -> FleetEntryHealth {
        if machine.isSelf { return .thisGateway }
        guard listing.isComplete, let listedAt = listing.listedAt else {
            switch listing.state {
            case .error: return .unverified(reason: listing.error ?? "The last listing failed.")
            case .loading: return .unverified(reason: "Listing in progress.")
            default: return .unverified(reason: "No complete listing yet.")
            }
        }
        if machine.missing { return .missing }
        if machine.disconnected { return .disconnected }
        if now.timeIntervalSince1970 - listedAt / 1000 > staleAfter {
            return .unverified(reason: "Listing is older than a minute.")
        }
        return machine.asleep ? .asleep : .live
    }

    /// Saved cloud-linked rows that no complete listing currently vouches for.
    /// The host only flags missing rows after a complete listing, so a failed
    /// or never-completed listing would otherwise leave them looking healthy.
    static func unvouchedRows(_ registry: GatewayConnectionsRegistry,
                              snapshot: CloudMachinesSnapshot) -> [GatewayConnectionRow] {
        registry.connections.filter { row in
            guard row.isCloudLinked else { return false }
            guard let listing = snapshot.accounts.first(where: { $0.account?.id == row.cloudAccountId }) else {
                return true
            }
            guard listing.isComplete else { return true }
            return !listing.machines.contains { $0.id == row.cloudMachineId && !$0.missing }
        }
    }
}

// MARK: - Client

enum FleetError: Error, Equatable {
    /// The serving surface does not mount this route (404). Gateway-surface
    /// listeners do not serve saved-gateway management.
    case unsupportedOnThisSurface
    case notSignedIn
    case notFound
    case refused(Int, String?)
    case busy
    case invalidResponse
    case cannotUnlinkAttachedGateway
    case confirmationMismatch
    case stale

    var message: String {
        switch self {
        case .unsupportedOnThisSurface: "This host does not offer fleet management on this connection."
        case .notSignedIn: "Sign in to Hermes Cloud on the host first."
        case .notFound: "The host no longer has that entry."
        case .refused(let code, let detail): detail ?? "The host refused the request (\(code))."
        case .busy: "The host is busy. Try again in a moment."
        case .invalidResponse: "The host answered in an unexpected format."
        case .cannotUnlinkAttachedGateway: "The attached gateway cannot be unlinked from itself."
        case .confirmationMismatch: "The confirmation does not match this profile and installation."
        case .stale: "The selected installation or profile changed. Nothing was changed."
        }
    }
}

/// The request seam. `HermesConnection` provides the signed implementation;
/// tests provide a scripted one.
protocol FleetTransport: AnyObject {
    @MainActor func fleetRequest(path: String, method: String, json: [String: String]?) async throws -> (Data, Int)
}

/// Explicit intent to delete a profile on a specific installation. Bound to
/// the scope it was created for, so it cannot be replayed elsewhere.
struct RemoteProfileDeletionConfirmation: Equatable {
    let installation: InstallationID
    let profile: String
    let typedName: String

    var isConfirmed: Bool { typedName == profile && profile != "default" }
}

struct ConnectionDiagnostics: Equatable {
    enum Transport: String, Equatable { case https, privateHTTP, unsafe }
    enum FleetSurface: Equatable { case unknown, available, unsupported, failed(String) }

    var installationLabel: String
    var hostLabel: String
    var kind: InstallationKind
    var transport: Transport
    var hostVersion: String?
    var installationIdentity: String
    var reachability: InstallationReachability
    var auth: InstallationAuthState
    var compatibility: InstallationCompatibility
    var lastCheckedAt: Date?
    var lastFailure: String?
    var fleetSurface: FleetSurface = .unknown
    var staleEntries = 0
    var quarantinedEntries = 0

    /// Summarised identity: never the full install id, never credentials.
    static func shortIdentity(_ id: String?) -> String {
        guard let id = InstallationID(id)?.rawValue else { return "Not proved yet" }
        return id.count > 8 ? "…" + id.suffix(6) : id
    }

    init(record: InstallationRecord) {
        installationLabel = record.label
        hostLabel = record.hostLabel
        kind = record.kind
        let url = URL(string: record.address)
        transport = url?.scheme?.lowercased() == "https" ? .https
            : (url.map(HermesAddress.isAllowedTransport) == true ? .privateHTTP : .unsafe)
        hostVersion = record.version
        installationIdentity = Self.shortIdentity(record.installID)
        reachability = record.reachability
        auth = record.auth
        compatibility = record.compatibility
        lastCheckedAt = record.lastCheckedAt
        lastFailure = record.lastFailure
    }
}

@MainActor
final class FleetClient {
    private weak var transport: FleetTransport?
    private let fence: GenerationFence

    init(transport: FleetTransport, fence: GenerationFence) {
        self.transport = transport
        self.fence = fence
    }

    func status() async throws -> FleetHostStatus {
        try decode(FleetHostStatus.self, from: try await send("api/status"))
    }

    func listConnections() async throws -> GatewayConnectionsRegistry {
        // The webapp surface answers with the bare registry; other surfaces
        // wrap it in {ok, registry}. Accept either shape.
        let data = try await send("api/gateway-connections")
        if let wrapped = try? decode(RegistryEnvelope.self, from: data) { return wrapped.registry }
        return try decode(GatewayConnectionsRegistry.self, from: data)
    }

    /// Local unlink of a saved gateway row on the host's registry. The host
    /// records cloud links as suppressed so they are not re-added. This never
    /// deletes a remote profile or machine.
    func unlinkConnection(_ row: GatewayConnectionRow) async throws -> GatewayConnectionsRegistry {
        guard row.isUnlinkable else { throw FleetError.cannotUnlinkAttachedGateway }
        let encoded = row.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/"])) ?? row.id
        return try decode(RegistryEnvelope.self,
                          from: try await send("api/gateway-connections/" + encoded, method: "DELETE")).registry
    }

    func cloudMachines() async throws -> CloudMachinesSnapshot {
        try decode(CloudMachinesSnapshot.self, from: try await send("api/cloud/machines"))
    }

    func refreshCloudMachines(accountID: String? = nil) async throws -> CloudMachinesSnapshot {
        try decode(CloudMachinesSnapshot.self, from: try await send(
            "api/cloud/machines/refresh", method: "POST", json: accountID.map { ["accountId": $0] } ?? [:]))
    }

    func cloudAgents() async throws -> CloudAgentsDiscovery {
        try decode(CloudAgentsDiscovery.self, from: try await send("api/cloud/agents"))
    }

    /// Clears disconnect suppression for a machine and re-saves its link.
    func reconnectCloudAgent(_ agentID: String) async throws {
        let encoded = agentID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/"])) ?? agentID
        _ = try await send("api/cloud/agents/\(encoded)/connect", method: "POST", json: [:])
    }

    /// Remote profile deletion: a separate authority from unlinking. Requires
    /// an explicit confirmation bound to the current installation.
    func deleteRemoteProfile(_ confirmation: RemoteProfileDeletionConfirmation) async throws {
        let token = fence.capture()
        guard confirmation.isConfirmed, token.installation == confirmation.installation,
              confirmation.profile != "default" else { throw FleetError.confirmationMismatch }
        let encoded = confirmation.profile.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/"]))
            ?? confirmation.profile
        _ = try await send("api/profiles/" + encoded, method: "DELETE", token: token)
    }

    // MARK: Plumbing

    private func send(_ path: String, method: String = "GET", json: [String: String]? = nil,
                      token: FenceToken? = nil) async throws -> Data {
        guard let transport else { throw FleetError.stale }
        let captured = token ?? fence.capture()
        guard fence.isCurrent(captured) else { throw FleetError.stale }
        let (data, status) = try await transport.fleetRequest(path: path, method: method, json: json)
        // A reply for an earlier installation or profile is dropped unread.
        guard fence.isCurrent(captured) else { throw FleetError.stale }
        switch status {
        case 200..<300: return data
        case 401: throw FleetError.notSignedIn
        case 404:
            // Route not mounted on this surface vs. a missing entry.
            if path.hasPrefix("api/gateway-connections"), path.split(separator: "/").count <= 2 {
                throw FleetError.unsupportedOnThisSurface
            }
            if Self.detailIsNotFound(data) { throw FleetError.unsupportedOnThisSurface }
            throw FleetError.notFound
        case 503: throw FleetError.busy
        default: throw FleetError.refused(status, Self.detail(data))
        }
    }

    private static func detailIsNotFound(_ data: Data) -> Bool {
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["detail"] as? String == "Not Found"
    }

    /// Short, user-readable message only; never raw bodies.
    private static func detail(_ data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let text = (object["detail"] as? String)
            ?? ((object["detail"] as? [String: Any])?["message"] as? String)
            ?? (object["error"] as? String)
        return text.map { String($0.prefix(200)) }
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) } catch { throw FleetError.invalidResponse }
    }
}
