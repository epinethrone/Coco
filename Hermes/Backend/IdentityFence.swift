import Foundation

// Shared identity and scope contract for host lifecycle work.
//
// - `InstallationID` is the opaque install identity a host reports in
//   `/api/status` (`install_id`). It is never derived from an address and
//   never minted on this device.
// - `HostIdentity` says which host this app is talking to. A profile is a
//   scope inside one installation, not part of host identity.
// - `OwnerKey` is the collision-free key for local durable data. It requires
//   an installation identity: when the host has not proved one, there is no
//   owner and callers must fail closed rather than merge or adopt data.
// - `GenerationFence` advances on every installation switch and every
//   profile switch, so a reply, socket event or callback captured under an
//   earlier scope can be recognised and dropped before it publishes state.

/// The host's own installation identity. Opaque, trimmed, never empty.
struct InstallationID: Hashable, Codable, Sendable, CustomStringConvertible {
    let rawValue: String

    /// Returns nil for a missing or blank value. Never invents one.
    init?(_ raw: String?) {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty,
              !value.contains(where: { $0.isNewline || $0 == "\0" }) else { return nil }
        rawValue = value
    }

    init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let value = InstallationID(text) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "Empty installation identity"))
        }
        self = value
    }

    func encode(to encoder: Encoder) throws {
        var box = encoder.singleValueContainer()
        try box.encode(rawValue)
    }

    var description: String { rawValue }
}

/// Which host, as this app knows it. Passwords are deliberately absent.
struct HostIdentity: Hashable, Codable, Sendable {
    let address: String
    let username: String
    let installID: InstallationID?
    let hostVersion: String?

    init(address: String, username: String, installID: InstallationID?, hostVersion: String?) {
        self.address = address
        self.username = username.trimmingCharacters(in: .whitespaces)
        self.installID = installID
        self.hostVersion = hostVersion
    }

    init(_ server: StoredHermesServer) {
        self.init(address: server.address, username: server.username,
                  installID: InstallationID(server.installID), hostVersion: server.version)
    }

    /// Same host only when both sides carry a proved, equal installation
    /// identity and the same account. Unknown identity never matches.
    func isSameHost(as other: HostIdentity) -> Bool {
        guard let mine = installID, let theirs = other.installID else { return false }
        return mine == theirs && address == other.address && username == other.username
    }
}

/// A profile inside one installation.
struct ProfileScope: Hashable, Codable, Sendable {
    let installation: InstallationID
    let profile: String

    init(installation: InstallationID, profile: String?) {
        self.installation = installation
        let trimmed = profile?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.profile = trimmed.isEmpty ? "default" : trimmed
    }
}

/// Local durable data key. Every field is length-prefixed, so no pair of
/// distinct (installation, username, profile) tuples can serialise to the
/// same key. Identical profile names on two installations stay separate.
struct OwnerKey: Hashable, Sendable, CustomStringConvertible {
    static let version = "owner-v1"

    let scope: ProfileScope
    let username: String
    /// Personalization owner (a canonical UUID) carried as data scope only.
    /// It never substitutes for installation identity.
    let personalizationOwner: UUID?

    /// Fails closed: without a proved installation identity there is no owner.
    init?(host: HostIdentity, profile: String?, personalizationOwner: String? = nil) {
        guard let installation = host.installID else { return nil }
        scope = ProfileScope(installation: installation, profile: profile)
        username = host.username
        if let personalizationOwner {
            // A present but non-canonical owner is a scope error, not "no owner".
            guard let owner = Self.canonicalOwner(personalizationOwner) else { return nil }
            self.personalizationOwner = owner
        } else {
            self.personalizationOwner = nil
        }
    }

    init?(server: StoredHermesServer, personalizationOwner: String? = nil) {
        self.init(host: HostIdentity(server), profile: server.profileName,
                  personalizationOwner: personalizationOwner)
    }

    /// Accepts only the canonical lowercase hyphenated UUID form, matching
    /// the host worker's `str(uuid.UUID(value)) == value` rule.
    static func canonicalOwner(_ text: String) -> UUID? {
        guard let uuid = UUID(uuidString: text), uuid.uuidString.lowercased() == text else { return nil }
        return uuid
    }

    var rawValue: String {
        func field(_ value: String) -> String { "\(value.utf8.count):\(value)" }
        var out = Self.version + ":" + field(scope.installation.rawValue) + field(username) + field(scope.profile)
        if let personalizationOwner { out += "u" + field(personalizationOwner.uuidString.lowercased()) }
        return out
    }

    var description: String { rawValue }
}

/// The captured scope of one async operation.
struct FenceToken: Equatable, Sendable {
    let installation: InstallationID?
    let profile: String
    let generation: UInt64
}

/// Advances on installation and profile switches. Thread-safe so socket
/// delegates and REST completions can check it from any executor.
final class GenerationFence: @unchecked Sendable {
    private let lock = NSLock()
    private var token: FenceToken

    init(installation: InstallationID? = nil, profile: String = "default") {
        token = FenceToken(installation: installation, profile: profile, generation: 0)
    }

    var current: FenceToken { lock.withLock { token } }

    func capture() -> FenceToken { current }

    /// Any change of installation or profile, or an explicit invalidation,
    /// yields a new generation. Returns the new token.
    @discardableResult
    func advance(installation: InstallationID?, profile: String) -> FenceToken {
        lock.withLock {
            token = FenceToken(installation: installation, profile: profile, generation: token.generation &+ 1)
            return token
        }
    }

    /// Invalidates in-flight work without changing scope (for example after
    /// failed authentication).
    @discardableResult
    func invalidate() -> FenceToken {
        lock.withLock {
            token = FenceToken(installation: token.installation, profile: token.profile,
                               generation: token.generation &+ 1)
            return token
        }
    }

    func isCurrent(_ captured: FenceToken) -> Bool { current == captured }

    func require(_ captured: FenceToken) throws {
        guard isCurrent(captured), !Task.isCancelled else { throw CancellationError() }
    }
}

/// Runs work under a captured fence and refuses to publish a stale result.
struct ScopedRequestGuard: Sendable {
    let fence: GenerationFence

    func run<T: Sendable>(_ operation: @Sendable (FenceToken) async throws -> T) async throws -> T {
        let token = fence.capture()
        try fence.require(token)
        let value = try await operation(token)
        try fence.require(token)
        return value
    }

    /// Socket events and late callbacks carry the token captured when their
    /// subscription began. A stale one is dropped, never applied.
    func accept(_ token: FenceToken) -> Bool { fence.isCurrent(token) }
}
