import Foundation

// One-time, idempotent move from the single `hermes.server` Keychain record to
// the multi-installation registry. Non-destructive: the legacy record is kept
// (the active connection still reads it), credentials are copied verbatim,
// and no conversation, outbox entry or approval is relabeled, replayed or
// retargeted. Work that does not belong exactly to the migrated owner is
// reported as quarantined and left where it is.

/// Pending work that must survive migration unchanged.
struct PendingWorkItem: Equatable, Sendable {
    enum Kind: String, Sendable { case message, approval }
    let id: UUID
    let kind: Kind
    let target: OutgoingTarget
    let delivery: OutgoingDelivery
}

/// What migration decided for one pending item. There is deliberately no
/// "retarget" or "replay" case.
enum PendingWorkDisposition: Equatable, Sendable {
    /// Belongs exactly to the migrated installation and profile; kept as is.
    case retained
    /// Delivery was in flight or uncertain; kept as unconfirmed evidence and
    /// never resent automatically.
    case keptUnconfirmed
    /// Belongs to the same account but another profile on the same host;
    /// kept under its own profile, untouched.
    case retainedOtherProfile
    /// Owner differs (another host, another account or another installation).
    /// Left in place and reported; never moved into this installation.
    case quarantined
}

struct InstallationMigrationReport: Equatable {
    enum Outcome: Equatable {
        case nothingToMigrate
        case migrated(UUID)
        case alreadyMigrated(UUID)
        case failed(String)
    }
    var outcome: Outcome
    var dispositions: [UUID: PendingWorkDisposition] = [:]

    var installationID: UUID? {
        switch outcome {
        case .migrated(let id), .alreadyMigrated(let id): id
        case .nothingToMigrate, .failed: nil
        }
    }
    var quarantinedCount: Int { dispositions.values.filter { $0 == .quarantined }.count }
    var unconfirmedCount: Int { dispositions.values.filter { $0 == .keptUnconfirmed }.count }
}

@MainActor
enum InstallationMigration {
    static let legacyKey = "hermes.server"

    /// Reads the legacy record from the vault and migrates it.
    static func run(vault: InstallationVault, store: InstallationStore,
                    pending: [PendingWorkItem] = []) -> InstallationMigrationReport {
        let legacy: StoredHermesServer?
        do {
            legacy = try vault.string(forKey: legacyKey)
                .flatMap { $0.data(using: .utf8) }
                .flatMap { try? JSONDecoder().decode(StoredHermesServer.self, from: $0) }
        } catch {
            // Keychain locked: never treat that as "no server" and never
            // overwrite anything.
            return InstallationMigrationReport(outcome: .failed("Keychain is unavailable."))
        }
        return migrate(legacy: legacy, into: store, pending: pending)
    }

    static func migrate(legacy: StoredHermesServer?, into store: InstallationStore,
                        pending: [PendingWorkItem] = []) -> InstallationMigrationReport {
        guard let legacy else { return InstallationMigrationReport(outcome: .nothingToMigrate) }
        let outcome: InstallationMigrationReport.Outcome
        if let existing = store.record(matching: legacy) {
            outcome = .alreadyMigrated(existing.id)
        } else {
            do {
                let record = try store.add(
                    address: legacy.address, username: legacy.username, password: legacy.password,
                    profile: legacy.profile, installID: legacy.installID, version: legacy.version,
                    select: store.selected == nil)
                outcome = .migrated(record.id)
            } catch let error as InstallationStoreError {
                return InstallationMigrationReport(outcome: .failed(error.message))
            } catch {
                return InstallationMigrationReport(outcome: .failed("Could not migrate the saved server."))
            }
        }
        var report = InstallationMigrationReport(outcome: outcome)
        for item in pending { report.dispositions[item.id] = disposition(item, for: legacy) }
        return report
    }

    /// Classifies without mutating. Exact owner match is required to retain;
    /// an uncertain delivery is never promoted, replayed or moved.
    static func disposition(_ item: PendingWorkItem, for server: StoredHermesServer) -> PendingWorkDisposition {
        guard item.target.server == server.address, item.target.username == server.username,
              item.target.installID == server.installID else { return .quarantined }
        guard item.target.profile == server.profileName else { return .retainedOtherProfile }
        switch item.delivery {
        case .sending, .unconfirmed: return .keptUnconfirmed
        case .waiting, .accepted: return .retained
        }
    }

    /// Pending outbox records as migration input, read from the owner-scoped
    /// index. Reading only: nothing is rewritten.
    static func pendingOutbox() -> [PendingWorkItem] {
        guard let index = try? ConversationCache.shared.outgoingIndex() else { return [] }
        return index.filter { $0.delivery.isPending }.map {
            PendingWorkItem(id: $0.id, kind: .message, target: $0.target, delivery: $0.delivery)
        }
    }
}
