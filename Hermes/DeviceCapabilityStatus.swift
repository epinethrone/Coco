import Foundation

// MARK: - Read-only host capability status (Devices, Browser, Messaging)
//
// Level 0 only. Every request this file can express is a status read that the
// installed Hermes host documents as side-effect free:
//
//   RPC  display.status                       runtime + lease snapshot
//   RPC  browser.manage {action: "status"}    CDP browser connected or not
//   GET  api/messaging/platforms              per-channel runtime state
//   GET  api/messaging/relay                  Team Gateway linked accounts
//   GET  api/tools/computer-use/status        computer-use readiness
//
// Remote input, lease takeover or hand back, screen start or stop, pairing
// approval, relay linking, credential access and any phone data upload are
// deliberately not representable here. They need separate authorization.

/// The closed set of host reads. There is no case that takes a method name,
/// an HTTP verb or a body, so a caller cannot turn this client into a writer.
enum HostStatusRead: CaseIterable, Hashable {
    case displayStatus
    case browserStatus
    case messagingPlatforms
    case messagingRelay
    case computerUseStatus

    enum Transport: Equatable { case rpc, httpGet }

    var transport: Transport {
        switch self {
        case .displayStatus, .browserStatus: .rpc
        case .messagingPlatforms, .messagingRelay, .computerUseStatus: .httpGet
        }
    }

    /// JSON-RPC method for socket reads.
    var rpcMethod: String? {
        switch self {
        case .displayStatus: "display.status"
        case .browserStatus: "browser.manage"
        default: nil
        }
    }

    /// Fixed RPC parameters. `browser.manage` also connects and disconnects,
    /// so the action is pinned to `status` here and nowhere else.
    func rpcParams(profile: String) -> [String: Any] {
        switch self {
        case .displayStatus: ["profile": profile]
        case .browserStatus: ["action": "status", "profile": profile]
        default: [:]
        }
    }

    /// REST path for HTTP GET reads.
    var path: String? {
        switch self {
        case .messagingPlatforms: "api/messaging/platforms"
        case .messagingRelay: "api/messaging/relay"
        case .computerUseStatus: "api/tools/computer-use/status"
        default: nil
        }
    }

    /// The relay route answers for the gateway's own (launch) profile only;
    /// the others are profile scoped through the `profile` query.
    var sendsProfileQuery: Bool {
        switch self {
        case .messagingPlatforms, .computerUseStatus: true
        default: false
        }
    }
}

/// What the client asks the network layer to do. Read-only by construction:
/// the only entry points take a `HostStatusRead`.
@MainActor
protocol HostStatusTransport: AnyObject {
    /// HTTP GET. Returns status code and body.
    func get(_ read: HostStatusRead, profile: String) async throws -> (status: Int, body: Data)
    /// One JSON-RPC read over the gateway socket.
    func rpc(_ read: HostStatusRead, profile: String) async throws -> [String: Any]
}

// MARK: - Results

/// One capability's state as Coco can honestly present it.
enum HostCapabilityState<Value: Equatable>: Equatable {
    /// Not asked yet, or a request is outstanding.
    case unknown
    /// The installed host does not have this read (older version), or the
    /// host itself says the capability does not apply.
    case unsupported
    /// The read exists but failed, was refused, or returned something Coco
    /// cannot interpret. Never treated as "off".
    case unavailable
    case ready(Value)

    var value: Value? { if case .ready(let v) = self { v } else { nil } }
}

struct HostDisplayStatus: Equatable {
    enum Holder: Equatable { case agent, human, unknown }
    let supported: Bool
    let installed: Bool
    let running: Bool
    let holder: Holder
}

struct HostBrowserStatus: Equatable {
    let connected: Bool
}

struct HostComputerUseStatus: Equatable {
    let platformSupported: Bool
    let installed: Bool
    /// `nil` when the host could not tell.
    let ready: Bool?
}

struct HostMessagingChannel: Equatable, Identifiable {
    let id: String
    let name: String
    let state: String
}

struct HostRelayPlatform: Equatable, Identifiable {
    var id: String { platform }
    let platform: String
    let linkedAccounts: Int
}

struct HostDeviceStatusSnapshot: Equatable {
    var display: HostCapabilityState<HostDisplayStatus> = .unknown
    var browser: HostCapabilityState<HostBrowserStatus> = .unknown
    var computerUse: HostCapabilityState<HostComputerUseStatus> = .unknown
    var channels: HostCapabilityState<[HostMessagingChannel]> = .unknown
    var relay: HostCapabilityState<[HostRelayPlatform]> = .unknown
}

// MARK: - Parsing (pure)

enum HostStatusParser {
    /// JSON-RPC "method not found": the host predates the method.
    static let methodNotFound = -32601

    /// `nil` for a usable reply. A missing route means the host predates it.
    static func httpFailure(_ status: Int) -> HostReadFailure? {
        switch status {
        case 200: nil
        case 404, 405, 501: .unsupported
        default: .unavailable
        }
    }

    static func rpcFailure(_ error: Error) -> HostReadFailure {
        if let rpc = error as? HermesRPCError, rpc.code == methodNotFound { return .unsupported }
        return .unavailable
    }

    /// `display.status` reply. A reply naming another profile is dropped:
    /// it describes a different desktop than the one in scope.
    static func display(_ reply: [String: Any], profile: String) -> HostCapabilityState<HostDisplayStatus> {
        guard let supported = reply["supported"] as? Bool,
              let installed = reply["installed"] as? Bool,
              let running = reply["running"] as? Bool,
              let lease = reply["lease"] as? [String: Any],
              let holderName = lease["holder"] as? String else { return .unavailable }
        if let replyProfile = reply["profile"] as? String, !replyProfile.isEmpty,
           replyProfile != profile { return .unavailable }
        let holder: HostDisplayStatus.Holder = switch holderName {
        case "agent": .agent
        case "human": .human
        default: .unknown
        }
        if !supported { return .unsupported }
        return .ready(HostDisplayStatus(supported: supported, installed: installed,
                                        running: running, holder: holder))
    }

    /// `browser.manage` status reply. The CDP endpoint URL is intentionally
    /// discarded: it is a local control address, not something to display.
    static func browser(_ reply: [String: Any]) -> HostCapabilityState<HostBrowserStatus> {
        guard let connected = reply["connected"] as? Bool else { return .unavailable }
        return .ready(HostBrowserStatus(connected: connected))
    }

    static func computerUse(_ data: Data) -> HostCapabilityState<HostComputerUseStatus> {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let platformSupported = object["platform_supported"] as? Bool,
              let installed = object["installed"] as? Bool else { return .unavailable }
        if !platformSupported { return .unsupported }
        let ready = object["ready"] as? Bool
        return .ready(HostComputerUseStatus(platformSupported: platformSupported,
                                            installed: installed, ready: ready))
    }

    /// Channel runtime state only. Credential fields (`env_vars`, redacted
    /// previews, allow lists) are never read.
    static func channels(_ data: Data) -> HostCapabilityState<[HostMessagingChannel]> {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = object["platforms"] as? [Any] else { return .unavailable }
        var seen = Set<String>()
        var out: [HostMessagingChannel] = []
        for case let row as [String: Any] in rows {
            guard let id = row["id"] as? String, !id.isEmpty,
                  let enabled = row["enabled"] as? Bool,
                  let configured = row["configured"] as? Bool,
                  let state = row["state"] as? String else { return .unavailable }
            guard enabled || configured, seen.insert(id).inserted else { continue }
            let name = (row["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
            out.append(HostMessagingChannel(id: id, name: name, state: state))
        }
        return .ready(out)
    }

    /// Linked account counts per shared-bot platform. Account identifiers
    /// and bot links are not kept.
    static func relay(_ data: Data) -> HostCapabilityState<[HostRelayPlatform]> {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = object["platforms"] as? [Any] else { return .unavailable }
        var out: [HostRelayPlatform] = []
        for case let row as [String: Any] in rows {
            guard let platform = row["platform"] as? String, !platform.isEmpty,
                  let accounts = row["accounts"] as? [Any] else { return .unavailable }
            guard !out.contains(where: { $0.platform == platform }) else { continue }
            out.append(HostRelayPlatform(platform: platform, linkedAccounts: accounts.count))
        }
        return .ready(out)
    }

    /// Plain-language label for a host channel state.
    static func channelLabel(_ state: String) -> String {
        switch state {
        case "connected": "Connected"
        case "connecting": "Connecting"
        case "retrying": "Reconnecting"
        case "disconnected": "Disconnected"
        case "paused": "Paused"
        case "fatal": "Error"
        case "disabled": "Off"
        case "not_configured": "Not set up"
        case "pending_restart": "Restart needed"
        case "gateway_stopped": "Gateway stopped"
        case "startup_failed": "Failed to start"
        default: "Unknown"
        }
    }
}

enum HostReadFailure: Equatable { case unsupported, unavailable }

private extension HostCapabilityState {
    init(_ failure: HostReadFailure) {
        self = failure == .unsupported ? .unsupported : .unavailable
    }
}

// MARK: - Model

/// Loads the read-only snapshot for one scope (server, profile, sign-in
/// generation). A reply is published only if its scope is still current and
/// no newer load has started; otherwise it is discarded.
@MainActor
final class HostDeviceStatusModel: ObservableObject {
    struct Scope: Equatable {
        let server: String
        let profile: String
        let generation: UUID
    }

    @Published private(set) var snapshot = HostDeviceStatusSnapshot()
    @Published private(set) var loading = false

    private let transport: HostStatusTransport
    private let scope: @MainActor () -> Scope?
    private var shownScope: Scope?
    private var ticket = UUID()

    init(transport: HostStatusTransport, scope: @escaping @MainActor () -> Scope?) {
        self.transport = transport
        self.scope = scope
    }

    func reset() {
        ticket = UUID()
        shownScope = nil
        loading = false
        snapshot = HostDeviceStatusSnapshot()
    }

    /// Reads `reads` once. No polling and no retry.
    func refresh(_ reads: Set<HostStatusRead>) async {
        guard let current = scope() else { reset(); return }
        if shownScope != current { reset() }
        shownScope = current
        let request = UUID(); ticket = request
        loading = true
        defer { if ticket == request { loading = false } }
        for read in HostStatusRead.allCases where reads.contains(read) {
            guard isCurrent(request, current) else { return }
            switch read.transport {
            case .rpc:
                let outcome: Result<[String: Any], Error>
                do { outcome = .success(try await transport.rpc(read, profile: current.profile)) }
                catch { outcome = .failure(error) }
                guard isCurrent(request, current) else { return }
                apply(read, rpc: outcome, profile: current.profile)
            case .httpGet:
                let outcome: Result<(status: Int, body: Data), Error>
                do { outcome = .success(try await transport.get(read, profile: current.profile)) }
                catch { outcome = .failure(error) }
                guard isCurrent(request, current) else { return }
                apply(read, http: outcome)
            }
        }
    }

    private func isCurrent(_ request: UUID, _ current: Scope) -> Bool {
        !Task.isCancelled && ticket == request && scope() == current
    }

    private func apply(_ read: HostStatusRead, rpc outcome: Result<[String: Any], Error>, profile: String) {
        switch (read, outcome) {
        case (.displayStatus, .success(let reply)):
            snapshot.display = HostStatusParser.display(reply, profile: profile)
        case (.displayStatus, .failure(let error)):
            snapshot.display = .init(HostStatusParser.rpcFailure(error))
        case (.browserStatus, .success(let reply)):
            snapshot.browser = HostStatusParser.browser(reply)
        case (.browserStatus, .failure(let error)):
            snapshot.browser = .init(HostStatusParser.rpcFailure(error))
        default: break
        }
    }

    private func apply(_ read: HostStatusRead, http outcome: Result<(status: Int, body: Data), Error>) {
        let body: Data
        switch outcome {
        case .failure:
            set(read, unsupported: false); return
        case .success(let reply):
            if let failure = HostStatusParser.httpFailure(reply.status) {
                set(read, unsupported: failure == .unsupported); return
            }
            body = reply.body
        }
        switch read {
        case .messagingPlatforms: snapshot.channels = HostStatusParser.channels(body)
        case .messagingRelay: snapshot.relay = HostStatusParser.relay(body)
        case .computerUseStatus: snapshot.computerUse = HostStatusParser.computerUse(body)
        default: break
        }
    }

    private func set(_ read: HostStatusRead, unsupported: Bool) {
        switch read {
        case .messagingPlatforms: snapshot.channels = unsupported ? .unsupported : .unavailable
        case .messagingRelay: snapshot.relay = unsupported ? .unsupported : .unavailable
        case .computerUseStatus: snapshot.computerUse = unsupported ? .unsupported : .unavailable
        default: break
        }
    }
}

// MARK: - Live transport

/// Production transport. HTTP reads go through the signed GET path (no
/// method or body parameter is ever passed); socket reads go through the
/// chat store's fixed read-only RPC entry point.
@MainActor
final class LiveHostStatusTransport: HostStatusTransport {
    private weak var connection: HermesConnection?
    private weak var chat: HermesChat?

    init(connection: HermesConnection, chat: HermesChat) {
        self.connection = connection
        self.chat = chat
    }

    func get(_ read: HostStatusRead, profile: String) async throws -> (status: Int, body: Data) {
        guard let connection, let path = read.path else { throw HermesRPCError(code: -1, message: "Unavailable") }
        let query = read.sendsProfileQuery ? [URLQueryItem(name: "profile", value: profile)] : []
        let (data, response) = try await connection.signedRequest(path: path, query: query)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
    }

    func rpc(_ read: HostStatusRead, profile: String) async throws -> [String: Any] {
        guard let chat else { throw HermesRPCError(code: -1, message: "Unavailable") }
        return try await chat.readOnlyStatusRPC(read, profile: profile)
    }

    static func scope(of connection: HermesConnection) -> HostDeviceStatusModel.Scope? {
        guard connection.state == .connected, let server = connection.server else { return nil }
        // Length-prefixed so no two (address, user, install) triples collide.
        let parts = [server.address, server.username, server.installID ?? ""]
        return .init(server: parts.map { "\($0.utf8.count):\($0)" }.joined(separator: "|"),
                     profile: connection.currentProfile,
                     generation: connection.authenticationGeneration)
    }
}
