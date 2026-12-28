import AuthenticationServices
import SwiftUI
import UIKit

// MARK: - Wire values

/// One requested connection as the host tracks it.
struct ConnectorOperation: Equatable, Identifiable {
    enum State: String {
        case pending, initiated, connected, skipped, failed, expired
        case notConnected = "not_connected"
    }
    struct Target: Equatable {
        let name: String
        let kind: String
        var state: State
        var url: URL?
        var connectionID: String?
    }

    let id: String
    private(set) var sequence: Int
    private(set) var settled: Bool
    private(set) var targets: [Target]

    init?(_ payload: [String: Any]) {
        guard let id = payload["op_id"] as? String, !id.isEmpty,
              let sequence = payload["seq"] as? Int,
              let rows = payload["targets"] as? [[String: Any]] else { return nil }
        self.id = id
        self.sequence = sequence
        settled = payload["settled"] as? Bool ?? false
        targets = rows.compactMap { row in
            guard let name = row["name"] as? String,
                  let state = (row["state"] as? String).flatMap(State.init(rawValue:)) else { return nil }
            return Target(name: name, kind: row["kind"] as? String ?? "connector", state: state,
                          url: (row["connect_url"] as? String).flatMap(Self.signInURL),
                          connectionID: row["connection_id"] as? String)
        }
    }

    func target(_ name: String) -> Target? { targets.first { $0.name == name } }

    /// The newest word wins. An older frame, or one for another request, moves
    /// nothing; a later frame that leaves the link out does not take it away.
    func merging(_ next: ConnectorOperation) -> ConnectorOperation {
        guard next.id == id, next.sequence >= sequence else { return self }
        var merged = next
        merged.settled = settled || next.settled
        for index in merged.targets.indices where merged.targets[index].url == nil {
            merged.targets[index].url = target(merged.targets[index].name)?.url
        }
        return merged
    }

    /// Only an ordinary HTTPS page is ever opened for a sign-in.
    static func signInURL(_ raw: String) -> URL? {
        guard raw.count <= 4096, let url = URL(string: raw), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return nil }
        return url
    }
}

/// One account the host holds for a service.
struct ConnectorAccount: Equatable, Identifiable {
    enum Status: String { case pending, active, failed, expired, revoked, inactive }
    let id: String
    let connector: String
    let status: Status
    let label: String
    let retired: Bool

    init?(_ row: [String: Any]) {
        guard let id = row["connection_id"] as? String, !id.isEmpty,
              let connector = row["connector"] as? String,
              let status = (row["status"] as? String).flatMap(Status.init(rawValue:)) else { return nil }
        self.id = id
        self.connector = connector
        self.status = status
        let given = (row["alias"] as? String) ?? (row["label"] as? String) ?? ""
        // Without a name of its own an account is labelled with a generated
        // identifier that starts with the service's; nobody should read that.
        label = given.hasPrefix(connector) ? "" : given
        retired = row["disabled"] as? Bool ?? false
    }

    /// A sign-in that was started and never finished is not an account.
    var isShown: Bool { !retired && status != .pending }
    var needsReconnect: Bool { [.failed, .expired, .revoked].contains(status) }
}

/// Everything the app may ask the host about connected accounts. The owner is
/// always the signed-in account: a chat-owned request can only retry a card
/// that chat already has open, so it can never start a connection.
enum ConnectorRequest: Equatable {
    case catalog, list, accounts
    case connect(slug: String, repairing: String?)
    case status(operation: String), wake(operation: String)
    case remove(account: String)

    var method: String {
        switch self {
        case .catalog: "connectors.catalog"
        case .list: "connectors.list"
        case .accounts: "connectors.accounts"
        case .connect: "connectors.connect"
        case .status: "connectors.operation.status"
        case .wake: "connectors.operation.wake"
        case .remove: "connectors.accounts.remove"
        }
    }

    /// The host itself waits up to 31 seconds for the provider's link.
    var timeout: TimeInterval { if case .connect = self { 40 } else { 15 } }

    func parameters(profile: String) -> [String: Any] {
        var out: [String: Any] = ["profile": profile]
        switch self {
        case .catalog, .accounts: break
        case .list: out["owner"] = ["type": "account"]
        case .connect(let slug, let repairing):
            out["owner"] = ["type": "account"]
            out["connectors"] = [slug]
            if let repairing { out["reconnect"] = true; out["connection_id"] = repairing }
        case .status(let operation), .wake(let operation):
            out["owner"] = ["type": "account"]
            out["op_id"] = operation
        case .remove(let account): out["connection_id"] = account
        }
        return out
    }

    static func isSlug(_ value: String) -> Bool {
        value.count <= 100 && value.range(of: "^[a-z0-9][a-z0-9_-]*$", options: .regularExpression) != nil
    }
}

enum ConnectorProblem {
    /// Plain words for a refusal; the host's own wording never reaches the page.
    static func text(_ error: Error) -> String {
        guard let error = error as? HermesRPCError else {
            return "Coco lost touch with your Hermes computer. Check the connection and try again."
        }
        switch error.data?["reason"] as? String {
        case "NEEDS_NOUS_AUTH": return "Sign in to Nous on your Hermes computer first, then try again."
        case "ORG_REQUIRED", "ORG_ACCESS_DENIED", "FORBIDDEN_SCOPE":
            return "Your Nous account doesn't have access to connectors."
        case "CONNECTOR_NOT_FOUND": return "This service is no longer offered."
        case "TOOLS_UNAVAILABLE", "CONNECTORS_UNAVAILABLE": return "Connectors are turned off on your Hermes computer."
        default: break
        }
        if error.code == -32601 { return "Update Hermes on your computer to use connectors." }
        return "Hermes couldn't reach this service. Try again in a moment."
    }
}

// MARK: - Sign-in window

/// The system sign-in window. It shares Safari's sign-ins, shows the real
/// address, and closes by itself when the provider hands back to the app.
@MainActor
final class ConnectorBrowser: NSObject, ASWebAuthenticationPresentationContextProviding {
    enum Ending { case returned, dismissed, unavailable }
    private var session: ASWebAuthenticationSession?
    private var continuation: CheckedContinuation<Ending, Never>?
    private var ticket = UUID()

    func open(_ url: URL) async -> Ending {
        close()
        guard UIApplication.shared.connectedScenes.contains(where: { $0 is UIWindowScene }) else { return .unavailable }
        let ticket = UUID()
        self.ticket = ticket
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: "hermes") { [weak self] callback, _ in
                // A late word from a window already replaced must not close the new one.
                Task { @MainActor in
                    guard let self, self.ticket == ticket else { return }
                    self.finish(callback == nil ? .dismissed : .returned)
                }
            }
            session.presentationContextProvider = self
            self.session = session
            if !session.start() { finish(.unavailable) }
        }
    }

    func close() {
        session?.cancel()
        finish(.dismissed)
    }

    private func finish(_ ending: Ending) {
        session = nil
        let waiting = continuation
        continuation = nil
        waiting?.resume(returning: ending)
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = (scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)?.windows ?? []
        if let window = windows.first(where: \.isKeyWindow) ?? windows.first { return window }
        // `open` refuses to start without a scene, so there is always one here.
        return ASPresentationAnchor(windowScene: scenes[0])
    }
}

/// How long to keep asking after the sign-in window closed. A returned sign-in
/// gets time to register; a closed window only a moment, in case it had
/// finished just before it was closed.
struct ConnectorPatience {
    private(set) var deadline: Date
    init(now: Date = .now) { deadline = now.addingTimeInterval(600) }
    mutating func windowClosed(_ ending: ConnectorBrowser.Ending, now: Date = .now) {
        deadline = min(deadline, now.addingTimeInterval(ending == .returned ? 30 : 6))
    }
    func isOver(now: Date = .now) -> Bool { now >= deadline }
}
