import Foundation
import Security

// Multi-installation registry. The registry itself carries no secrets: each
// installation's password lives in its own Keychain item, stored with
// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` (see `Keychain.set`), so
// it never syncs or migrates to another device. Every operation here is local:
// unlinking forgets this iPhone's saved connection and never deletes anything
// on a host.

/// Where storage values live. Keychain in the app; memory in tests.
protocol InstallationVault: AnyObject {
    func string(forKey key: String) throws -> String?
    @discardableResult func set(_ value: String?, forKey key: String) -> Bool
}

/// The app's own Keychain service, device-only after first unlock.
final class KeychainInstallationVault: InstallationVault {
    /// The accessibility class every installation secret is written with.
    static let accessibility = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    func string(forKey key: String) throws -> String? { try Keychain.checkedString(forKey: key) }
    @discardableResult func set(_ value: String?, forKey key: String) -> Bool { Keychain.set(value, forKey: key) }
}

/// Memory-only storage for tests and fixtures. Never touches Keychain.
final class InMemoryInstallationVault: InstallationVault {
    private(set) var values: [String: String] = [:]
    var failWrites = false
    init(_ values: [String: String] = [:]) { self.values = values }
    func string(forKey key: String) throws -> String? { values[key] }
    @discardableResult func set(_ value: String?, forKey key: String) -> Bool {
        guard !failWrites else { return false }
        values[key] = value
        return true
    }
}

/// How this iPhone reaches an installation.
enum InstallationKind: String, Codable, CaseIterable, Sendable {
    /// A host on this network (loopback, private address, Tailscale).
    case local
    /// A host reached over the public internet or a tunnel.
    case remote
    /// A Hermes Cloud machine.
    case cloud

    var label: String {
        switch self {
        case .local: "On this network"
        case .remote: "Remote"
        case .cloud: "Cloud"
        }
    }

    var icon: String {
        switch self {
        case .local: "desktopcomputer"
        case .remote: "network"
        case .cloud: "cloud"
        }
    }

    /// Classified from the address only when the user has not chosen.
    static func inferred(from url: URL) -> InstallationKind {
        guard let host = url.host?.lowercased() else { return .remote }
        if url.scheme?.lowercased() == "http" { return .local }
        if host.hasSuffix(".local") || host.hasSuffix(".localhost") || host == "localhost" || !host.contains(".") {
            return .local
        }
        return .remote
    }
}

enum InstallationReachability: String, Codable, Sendable { case unknown, reachable, unreachable }
enum InstallationAuthState: String, Codable, Sendable { case unknown, signedIn, refused, unsupported }
enum InstallationCompatibility: String, Codable, Sendable {
    case unknown, supported, unsupportedVersion, identityMismatch, missingIdentity
}

/// One saved installation on this iPhone. `id` is local and immutable; the
/// host's own identity is `installID`, learned once and never overwritten.
struct InstallationRecord: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    var kind: InstallationKind
    var label: String
    var address: String
    var username: String
    var installID: String?
    var version: String?
    var profile: String?
    var addedAt: Date
    var reachability: InstallationReachability = .unknown
    var auth: InstallationAuthState = .unknown
    var compatibility: InstallationCompatibility = .unknown
    var lastCheckedAt: Date?
    var lastFailure: String?
    /// The user chose Disconnect; nothing reconnects until they choose Reconnect.
    var manuallyDisconnected = false

    var profileName: String { profile ?? "default" }
    var hostLabel: String { URL(string: address)?.host ?? address }
    var identity: HostIdentity {
        HostIdentity(address: address, username: username, installID: InstallationID(installID), hostVersion: version)
    }

    func server(password: String) -> StoredHermesServer {
        StoredHermesServer(address: address, username: username, password: password,
                           installID: installID, version: version, profile: profile)
    }

    /// Same configured account at the same address. Installation identity
    /// must be nil-or-equal; a proved different install is a different host.
    func matches(_ server: StoredHermesServer) -> Bool {
        address == server.address && username == server.username
            && (installID == nil || server.installID == nil || installID == server.installID)
    }
}

/// A local unlink, kept so the UI can explain why a row went away.
struct InstallationUnlinkReceipt: Equatable, Sendable {
    let recordID: UUID
    let hostLabel: String
    /// Always zero: unlinking never contacts a host or deletes a profile.
    let remoteMutations: Int
}

struct InstallationRegistry: Codable, Equatable {
    static let currentVersion = 1
    var version = currentVersion
    var installations: [InstallationRecord] = []
    var selectedID: UUID?
}

enum InstallationStoreError: Error, Equatable {
    case invalidAddress
    case duplicate(UUID)
    case notFound
    case storageUnavailable
    case pendingWork(Int)
    case identityMismatch

    var message: String {
        switch self {
        case .invalidAddress: "Use a valid HTTPS address, or explicit HTTP for a trusted local/private address."
        case .duplicate: "This installation is already saved on this iPhone."
        case .notFound: "That installation is no longer saved on this iPhone."
        case .storageUnavailable: "Could not update Keychain. Unlock the device and try again."
        case .pendingWork(let count):
            "\(count) pending item\(count == 1 ? "" : "s") still belong\(count == 1 ? "s" : "") to this installation. Review them first, or choose to remove local data."
        case .identityMismatch: "Hermes could not prove the saved installation identity. Verify the server before reconnecting."
        }
    }
}

@MainActor
final class InstallationStore: ObservableObject {
    static let registryKey = "hermes.installations.v1"
    static func secretKey(_ id: UUID) -> String { "hermes.installations.v1.secret." + id.uuidString.lowercased() }

    @Published private(set) var registry = InstallationRegistry()
    private let vault: InstallationVault
    private let now: () -> Date

    init(vault: InstallationVault, now: @escaping () -> Date = Date.init) {
        self.vault = vault
        self.now = now
        if let text = try? vault.string(forKey: Self.registryKey), let data = text.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(InstallationRegistry.self, from: data) {
            registry = decoded
        }
    }

    var installations: [InstallationRecord] { registry.installations }
    var selected: InstallationRecord? { registry.selectedID.flatMap(record) }

    func record(_ id: UUID) -> InstallationRecord? { registry.installations.first { $0.id == id } }

    func record(matching server: StoredHermesServer) -> InstallationRecord? {
        registry.installations.first { $0.matches(server) }
    }

    /// The full connection record, password from this installation's own item.
    func server(for id: UUID) throws -> StoredHermesServer {
        guard let record = record(id) else { throw InstallationStoreError.notFound }
        let password: String
        do { password = try vault.string(forKey: Self.secretKey(id)) ?? "" }
        catch { throw InstallationStoreError.storageUnavailable }
        return record.server(password: password)
    }

    // MARK: - Adding and editing

    @discardableResult
    func add(address raw: String, username: String, password: String,
             kind: InstallationKind? = nil, label: String? = nil, profile: String? = nil,
             installID: String? = nil, version: String? = nil, select: Bool = false) throws -> InstallationRecord {
        guard let url = try? HermesAddress.parse(raw) else { throw InstallationStoreError.invalidAddress }
        let normalizedUser = username.trimmingCharacters(in: .whitespaces)
        let probe = StoredHermesServer(address: url.absoluteString, username: normalizedUser, password: "",
                                       installID: installID, version: version, profile: profile)
        if let existing = record(matching: probe) { throw InstallationStoreError.duplicate(existing.id) }
        let trimmedLabel = label?.trimmingCharacters(in: .whitespacesAndNewlines)
        let record = InstallationRecord(
            id: UUID(), kind: kind ?? InstallationKind.inferred(from: url),
            label: (trimmedLabel?.isEmpty == false ? trimmedLabel : nil) ?? (url.host ?? url.absoluteString),
            address: url.absoluteString, username: normalizedUser, installID: InstallationID(installID)?.rawValue,
            version: version, profile: profile, addedAt: now())
        // Secret first: a crash between writes leaves an orphan secret, never
        // a registry row without its credential.
        guard vault.set(password, forKey: Self.secretKey(record.id)) else { throw InstallationStoreError.storageUnavailable }
        var next = registry
        next.installations.append(record)
        if select || next.selectedID == nil { next.selectedID = record.id }
        guard commit(next) else {
            vault.set(nil, forKey: Self.secretKey(record.id))
            throw InstallationStoreError.storageUnavailable
        }
        return record
    }

    /// Keeps the registry in step with the single active connection record.
    /// Matches by address and account; updates credentials and profile in
    /// place without ever replacing a proved installation identity.
    @discardableResult
    func upsertActive(_ server: StoredHermesServer, kind: InstallationKind? = nil) -> InstallationRecord? {
        if var existing = record(matching: server) {
            existing.profile = server.profile
            if existing.installID == nil { existing.installID = InstallationID(server.installID)?.rawValue }
            existing.version = server.version ?? existing.version
            existing.manuallyDisconnected = false
            guard vault.set(server.password, forKey: Self.secretKey(existing.id)) else { return nil }
            var next = registry
            replace(existing, in: &next)
            next.selectedID = existing.id
            return commit(next) ? existing : nil
        }
        return try? add(address: server.address, username: server.username, password: server.password,
                        kind: kind, profile: server.profile, installID: server.installID,
                        version: server.version, select: true)
    }

    func rename(_ id: UUID, to label: String) throws {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try update(id) { $0.label = String(trimmed.prefix(64)) }
    }

    func setKind(_ id: UUID, _ kind: InstallationKind) throws { try update(id) { $0.kind = kind } }

    func setProfile(_ id: UUID, _ profile: String) throws { try update(id) { $0.profile = profile } }

    // MARK: - Selection and lifecycle (all local)

    /// Selecting never moves data between installations; the caller fences.
    @discardableResult
    func select(_ id: UUID) throws -> StoredHermesServer {
        let server = try server(for: id)
        var next = registry
        next.selectedID = id
        if var record = record(id) { record.manuallyDisconnected = false; replace(record, in: &next) }
        guard commit(next) else { throw InstallationStoreError.storageUnavailable }
        return server
    }

    func disconnect(_ id: UUID) throws { try update(id) { $0.manuallyDisconnected = true } }

    func reconnect(_ id: UUID) throws {
        try update(id) { $0.manuallyDisconnected = false; $0.lastFailure = nil }
    }

    /// Removes this iPhone's saved connection and its secret. Never contacts
    /// the host and never deletes a remote profile. Refuses while pending
    /// outbox or approvals belong to it unless local data removal is chosen.
    @discardableResult
    func unlink(_ id: UUID, pendingCount: Int, removeLocalData: Bool) throws -> InstallationUnlinkReceipt {
        guard let record = record(id) else { throw InstallationStoreError.notFound }
        if pendingCount > 0 && !removeLocalData { throw InstallationStoreError.pendingWork(pendingCount) }
        var next = registry
        next.installations.removeAll { $0.id == id }
        if next.selectedID == id { next.selectedID = next.installations.first?.id }
        guard commit(next) else { throw InstallationStoreError.storageUnavailable }
        vault.set(nil, forKey: Self.secretKey(id))
        return InstallationUnlinkReceipt(recordID: id, hostLabel: record.hostLabel, remoteMutations: 0)
    }

    // MARK: - Verification results

    /// Applies a public status read. The first proved identity is kept; a
    /// later different one marks a mismatch and does not overwrite.
    func recordStatus(_ id: UUID, status: HermesStatus) throws {
        try update(id) { record in
            record.reachability = .reachable
            record.lastCheckedAt = now()
            let reported = InstallationID(status.installID)?.rawValue
            if let saved = record.installID {
                guard reported == saved else {
                    record.compatibility = .identityMismatch
                    record.lastFailure = InstallationStoreError.identityMismatch.message
                    return
                }
            } else if let reported {
                record.installID = reported
            }
            if let version = status.version {
                record.version = version
                record.compatibility = HermesVersion.isSupported(version) ? .supported : .unsupportedVersion
            } else {
                record.compatibility = record.installID == nil ? .missingIdentity : .supported
            }
            if record.installID == nil { record.compatibility = .missingIdentity }
            if record.compatibility == .supported { record.lastFailure = nil }
        }
    }

    func recordSignedIn(_ id: UUID) throws {
        try update(id) { $0.auth = .signedIn; $0.reachability = .reachable; $0.lastFailure = nil; $0.lastCheckedAt = now() }
    }

    func recordAuthFailure(_ id: UUID, message: String) throws {
        try update(id) { $0.auth = .refused; $0.lastFailure = message; $0.lastCheckedAt = now() }
    }

    func recordUnreachable(_ id: UUID, message: String?) throws {
        try update(id) { $0.reachability = .unreachable; $0.lastFailure = message; $0.lastCheckedAt = now() }
    }

    // MARK: - Storage

    func update(_ id: UUID, _ change: (inout InstallationRecord) -> Void) throws {
        guard var record = record(id) else { throw InstallationStoreError.notFound }
        change(&record)
        var next = registry
        replace(record, in: &next)
        guard commit(next) else { throw InstallationStoreError.storageUnavailable }
    }

    private func replace(_ record: InstallationRecord, in registry: inout InstallationRegistry) {
        if let index = registry.installations.firstIndex(where: { $0.id == record.id }) {
            registry.installations[index] = record
        }
    }

    /// Publishes only after Keychain accepted the write.
    private func commit(_ next: InstallationRegistry) -> Bool {
        guard let data = try? JSONEncoder().encode(next), let text = String(data: data, encoding: .utf8),
              vault.set(text, forKey: Self.registryKey) else { return false }
        registry = next
        return true
    }
}
