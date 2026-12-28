import Foundation

// MARK: - Scope

/// The installation and profile a notification pairing belongs to.
/// Built only from the host's opaque install ID: a missing or blank
/// install ID fails closed rather than falling back to the address.
struct NotificationScope: Hashable, Codable, Sendable {
    let installationID: String
    let profileID: String

    init?(installationID: String?, profileID: String?) {
        guard let installationID = installationID?.trimmingCharacters(in: .whitespacesAndNewlines),
              let profileID = profileID?.trimmingCharacters(in: .whitespacesAndNewlines),
              NotificationIdentifier.isValid(installationID),
              NotificationIdentifier.isValid(profileID) else { return nil }
        self.installationID = installationID
        self.profileID = profileID
    }

    init?(server: StoredHermesServer?) {
        guard let server else { return nil }
        self.init(installationID: server.installID, profileID: server.profileName)
    }

    /// Length-prefixed so no pair of components can collide with another.
    var key: String {
        "\(installationID.utf8.count):\(installationID)|\(profileID.utf8.count):\(profileID)"
    }
}

/// Identifiers that arrive from a payload or URL are opaque, bounded and
/// restricted to a conservative character set before they are trusted.
enum NotificationIdentifier {
    static let maximumLength = 128
    private static let allowed = CharacterSet(charactersIn:
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.:")

    static func isValid(_ value: String?) -> Bool {
        guard let value, !value.isEmpty, value.count <= maximumLength else { return false }
        return value.unicodeScalars.allSatisfy(allowed.contains)
    }
}

// MARK: - Preferences

enum NotificationCategoryKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case taskCompletion, pendingApprovals, clarificationRequests, scheduledRoutines
    var id: Self { self }

    var title: String {
        switch self {
        case .taskCompletion: "Task completion"
        case .pendingApprovals: "Pending approvals"
        case .clarificationRequests: "Questions from your agent"
        case .scheduledRoutines: "Scheduled routines"
        }
    }

    var detail: String {
        switch self {
        case .taskCompletion: "When a reply or task finishes."
        case .pendingApprovals: "When your agent needs approval. Approving always happens in Coco."
        case .clarificationRequests: "When your agent asks you a question."
        case .scheduledRoutines: "When a scheduled routine runs."
        }
    }
}

/// How much a notification reveals on the lock screen.
enum LockScreenPrivacyMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case redacted, titleOnly, full
    var id: Self { self }

    var label: String {
        switch self {
        case .redacted: "Hidden"
        case .titleOnly: "Title only"
        case .full: "Full preview"
        }
    }
}

struct NotificationPreferences: Codable, Equatable, Sendable {
    var enabledCategories: Set<NotificationCategoryKind> = Set(NotificationCategoryKind.allCases)
    var lockScreenPrivacy: LockScreenPrivacyMode = .redacted

    func allows(_ category: NotificationCategoryKind) -> Bool { enabledCategories.contains(category) }
}

// MARK: - Token and pairing

enum APNsEnvironment: String, Codable, Sendable { case sandbox, production }

struct APNsDeviceToken: Codable, Equatable, Sendable {
    let hex: String
    let environment: APNsEnvironment

    /// APNs tokens are opaque bytes; anything outside 16...256 bytes is rejected.
    init?(data: Data, environment: APNsEnvironment) {
        guard (16...256).contains(data.count) else { return nil }
        hex = data.map { String(format: "%02x", $0) }.joined()
        self.environment = environment
    }
}

enum APNsTokenChange: Equatable, Sendable {
    case first, unchanged, rotated, environmentChanged, invalid
}

/// One opt-in pairing between this device and one installation/profile.
/// Holds only what the host returned and the token it was last given.
struct NotificationPairing: Codable, Equatable, Sendable {
    let scope: NotificationScope
    let pairingID: String
    let pairedAt: Date
    var pluginVersion: String?
    var registeredToken: APNsDeviceToken?
}

// MARK: - Durable state

struct NotificationStoreState: Codable, Equatable, Sendable {
    struct SeenEvent: Codable, Equatable, Sendable {
        let key: String
        let seenAt: Date
    }
    var deviceToken: APNsDeviceToken?
    var pairings: [String: NotificationPairing] = [:]
    var preferences: [String: NotificationPreferences] = [:]
    var seenEvents: [SeenEvent] = []
}

/// Storage for the pairing document; Keychain-backed in the app,
/// in-memory in tests.
protocol NotificationSecureStorage: AnyObject {
    func load() -> Data?
    @discardableResult func save(_ data: Data?) -> Bool
}

final class KeychainNotificationStorage: NotificationSecureStorage {
    static let account = "coco.notifications.pairing.v1"
    func load() -> Data? { Keychain.string(forKey: Self.account).flatMap { Data(base64Encoded: $0) } }
    @discardableResult func save(_ data: Data?) -> Bool {
        Keychain.set(data?.base64EncodedString(), forKey: Self.account)
    }
}

final class InMemoryNotificationStorage: NotificationSecureStorage {
    private(set) var data: Data?
    private(set) var saveCount = 0
    init(data: Data? = nil) { self.data = data }
    func load() -> Data? { data }
    @discardableResult func save(_ data: Data?) -> Bool { self.data = data; saveCount += 1; return true }
}

// MARK: - Store

@MainActor
final class NotificationPairingStore: ObservableObject {
    static let dedupeCapacity = 256
    static let dedupeLifetime: TimeInterval = 7 * 24 * 60 * 60

    @Published private(set) var state: NotificationStoreState
    private let storage: NotificationSecureStorage

    init(storage: NotificationSecureStorage = KeychainNotificationStorage()) {
        self.storage = storage
        if let data = storage.load(),
           let decoded = try? JSONDecoder().decode(NotificationStoreState.self, from: data) {
            state = decoded
        } else {
            state = NotificationStoreState()
        }
    }

    // MARK: Preferences

    func preferences(for scope: NotificationScope) -> NotificationPreferences {
        state.preferences[scope.key] ?? NotificationPreferences()
    }

    func setPreferences(_ preferences: NotificationPreferences, for scope: NotificationScope) {
        state.preferences[scope.key] = preferences
        persist()
    }

    func setCategory(_ category: NotificationCategoryKind, enabled: Bool, for scope: NotificationScope) {
        var value = preferences(for: scope)
        if enabled { value.enabledCategories.insert(category) } else { value.enabledCategories.remove(category) }
        setPreferences(value, for: scope)
    }

    func setPrivacy(_ mode: LockScreenPrivacyMode, for scope: NotificationScope) {
        var value = preferences(for: scope)
        value.lockScreenPrivacy = mode
        setPreferences(value, for: scope)
    }

    // MARK: Device token

    /// Records the token iOS delivered and reports how it changed.
    @discardableResult
    func recordDeviceToken(_ data: Data, environment: APNsEnvironment) -> APNsTokenChange {
        guard let token = APNsDeviceToken(data: data, environment: environment) else { return .invalid }
        let previous = state.deviceToken
        state.deviceToken = token
        persist()
        guard let previous else { return .first }
        if previous == token { return .unchanged }
        return previous.hex == token.hex ? .environmentChanged : .rotated
    }

    /// iOS reported the token unusable (for example after unregistering).
    func invalidateDeviceToken() {
        state.deviceToken = nil
        persist()
    }

    /// Pairings whose host still holds an old token, a token from another
    /// APNs environment, or no token. They must be re-registered before
    /// any delivery claim; stale tokens are never reused.
    func staleRegistrations() -> [NotificationScope] {
        state.pairings.values
            .filter { $0.registeredToken == nil || $0.registeredToken != state.deviceToken }
            .map(\.scope)
            .sorted { $0.key < $1.key }
    }

    /// Only the exact token the host confirmed is recorded.
    func markRegistered(_ token: APNsDeviceToken, for scope: NotificationScope) {
        guard var pairing = state.pairings[scope.key], token == state.deviceToken else { return }
        pairing.registeredToken = token
        state.pairings[scope.key] = pairing
        persist()
    }

    // MARK: Pairing

    func pairing(for scope: NotificationScope?) -> NotificationPairing? {
        guard let scope else { return nil }
        return state.pairings[scope.key]
    }

    func isPaired(_ scope: NotificationScope) -> Bool { state.pairings[scope.key] != nil }

    @discardableResult
    func pair(scope: NotificationScope, pairingID: String, pluginVersion: String?, now: Date = Date()) -> NotificationPairing? {
        guard NotificationIdentifier.isValid(pairingID) else { return nil }
        let pairing = NotificationPairing(scope: scope, pairingID: pairingID, pairedAt: now,
                                          pluginVersion: pluginVersion, registeredToken: nil)
        state.pairings[scope.key] = pairing
        persist()
        return pairing
    }

    /// Removes this scope's pairing and its deduplication history. Other
    /// installations and profiles are untouched. Returns the removed pairing
    /// so the caller can ask the host to revoke it.
    @discardableResult
    func unpair(_ scope: NotificationScope) -> NotificationPairing? {
        let removed = state.pairings.removeValue(forKey: scope.key)
        let prefix = scope.key + "#"
        state.seenEvents.removeAll { $0.key.hasPrefix(prefix) }
        persist()
        return removed
    }

    // MARK: Deduplication

    /// True the first time an event ID is seen for a scope within the TTL.
    /// Invalid IDs are refused rather than shown without deduplication.
    func admit(eventID: String, scope: NotificationScope, now: Date = Date()) -> Bool {
        guard NotificationIdentifier.isValid(eventID) else { return false }
        prune(now: now)
        let key = scope.key + "#" + eventID
        if state.seenEvents.contains(where: { $0.key == key }) { return false }
        state.seenEvents.append(.init(key: key, seenAt: now))
        if state.seenEvents.count > Self.dedupeCapacity {
            state.seenEvents.removeFirst(state.seenEvents.count - Self.dedupeCapacity)
        }
        persist()
        return true
    }

    private func prune(now: Date) {
        state.seenEvents.removeAll { now.timeIntervalSince($0.seenAt) > Self.dedupeLifetime }
    }

    private func persist() {
        storage.save(try? JSONEncoder().encode(state))
    }
}
