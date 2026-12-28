import Foundation

/// The life of one durable composer submission, projected from evidence the
/// phone already holds. It never upgrades on matching words or elapsed time.
///
/// - `localAdmitted`: saved in the outbox and never handed to the network.
///   The only state the outbox may send without a new explicit action.
/// - `ambiguous`: the network boundary was crossed (or is being crossed)
///   without a positive receipt. Never sent again automatically.
/// - `hostAccepted`: a positive admission receipt, a persisted-turn receipt,
///   or a stored host row naming this exact submission.
/// - `executing`: accepted, and the bound Activity work is still open.
/// - `verifiedComplete`: accepted, and the bound work reported completion.
///   A failed, interrupted or unknown ending stays `hostAccepted`: delivery
///   was proven, a successful outcome was not.
enum SubmissionReceiptState: String, Equatable, CaseIterable {
    case localAdmitted, hostAccepted, executing, ambiguous, verifiedComplete

    /// Only a definite, never-sent record may leave without a new tap.
    var allowsAutomaticSend: Bool { self == .localAdmitted }

    /// - Parameters:
    ///   - delivery: the outbox's durable (or in-flight display) state.
    ///   - phase: the Activity phase bound to this exact submission, if any.
    ///   - hostReceipt: exact host evidence for this submission id
    ///     (persisted-turn receipt or a stored row's `submission_id`).
    static func project(delivery: OutgoingDelivery?, phase: ActivityWork.Phase?,
                        hostReceipt: Bool = false) -> SubmissionReceiptState? {
        let accepted: Bool
        switch delivery {
        case .waiting?:
            // A waiting record has not crossed the network boundary, so a
            // host receipt for it would be contradictory evidence.
            return hostReceipt ? .ambiguous : .localAdmitted
        case .sending?, .unconfirmed?:
            accepted = hostReceipt
            if !accepted { return .ambiguous }
        case .accepted?:
            accepted = true
        case nil:
            accepted = hostReceipt
            if !accepted { return nil }
        }
        guard accepted else { return .ambiguous }
        switch phase {
        case .submitted?, .running?, .paused?: return .executing
        case .complete?: return .verifiedComplete
        case .failed?, .interrupted?, .unknown?, nil: return .hostAccepted
        }
    }
}

/// How a `session.events.since` answer may be used. The host answers with
/// `truncated == snapshot_required == true` and no events when the replay
/// epoch changed, the cursor is ahead of the latest stamped sequence, or the
/// ring evicted frames after the cursor. A client must then refetch durable
/// history instead of trusting a replay with holes.
enum ReplayWindow: Equatable {
    case contiguous(count: Int)
    case refetch(Reason)

    enum Reason: String, Equatable {
        /// No answer (timeout, transport failure, old host).
        case noAnswer
        /// The host process restarted or the epoch otherwise moved.
        case epochChanged
        /// Frames after the cursor were evicted, or never retained.
        case truncated
        /// The cursor is beyond what this epoch has stamped.
        case cursorAhead
        /// The answer did not have the documented shape.
        case malformed
    }

    var isContiguous: Bool {
        if case .contiguous = self { return true }
        return false
    }

    static func classify(_ reply: [String: Any]?, expectedEpoch: String, cursor: Int) -> ReplayWindow {
        guard let reply else { return .refetch(.noAnswer) }
        // The canonical answer names its `replay_epoch`; the legacy process
        // `epoch` has different semantics and is not accepted in its place.
        guard let epoch = reply["replay_epoch"] as? String else { return .refetch(.malformed) }
        if epoch != expectedEpoch { return .refetch(.epochChanged) }
        if reply["snapshot_required"] as? Bool != false || reply["truncated"] as? Bool != false {
            if let latest = (reply["last_sequence"] as? Int) ?? (reply["latest_seq"] as? Int), cursor > latest {
                return .refetch(.cursorAhead)
            }
            return .refetch(.truncated)
        }
        guard let events = reply["events"] as? [[String: Any]] else { return .refetch(.malformed) }
        return .contiguous(count: events.count)
    }
}

/// Exact submission identities named by stored host rows.
///
/// The host persists the canonical admission's `submission_id` in a user
/// row's `display_metadata`, so a client can match a send whose
/// acknowledgement it never received to its stored row. Both
/// `session.resume` snapshots and `/api/sessions/{id}/messages` pages carry
/// that metadata. Matching text is never used.
enum HistorySubmissionReceipts {
    static func acceptedSubmissionIDs(in rows: [[String: Any]]) -> Set<UUID> {
        var ids = Set<UUID>()
        for row in rows where (row["role"] as? String) == "user" && hasDurableIdentity(row) {
            guard let raw = HostRow.metadata(row)["submission_id"] as? String,
                  let id = UUID(uuidString: raw) else { continue }
            ids.insert(id)
        }
        return ids
    }

    /// A stored row: the display projection's `messageId`/`row_id` (the
    /// same identities `HermesChat.rowIdentity` reads), or the REST wire
    /// row's integer `id`.
    static func hasDurableIdentity(_ row: [String: Any]) -> Bool {
        if let id = row["messageId"] as? String, !id.isEmpty { return true }
        if let id = row["row_id"] as? NSNumber, CFGetTypeID(id) != CFBooleanGetTypeID() { return true }
        if let id = row["row_id"] as? String, !id.isEmpty { return true }
        if let id = row["id"] as? NSNumber, CFGetTypeID(id) != CFBooleanGetTypeID() { return id.intValue > 0 }
        return false
    }
}

/// Per-conversation memory of submissions that failed before
/// `prompt.submit` was attempted: an attachment upload was refused, lost,
/// or the route changed while staging. The durable record stays
/// `unconfirmed` (fail closed across relaunch); this in-memory evidence only
/// lets the same app session offer one explicit retry for that exact record.
@MainActor
final class ChatReliabilityCoordinator {
    struct PreSubmitFailure: Equatable {
        enum Cause: String, Equatable {
            /// The host answered that the upload was not attached.
            case attachmentRefused
            /// No answer for an upload (timeout or transport failure).
            case attachmentUnanswered
            /// The conversation, socket or account changed while staging.
            case routeChanged
        }
        let id: UUID
        let conversation: String
        let cause: Cause
        /// Every staged image was detached, or none was staged. When false a
        /// staged upload may still sit in the host session, so a retry could
        /// carry a duplicate; only discard or review is offered.
        let stagingClean: Bool

        /// The prompt was never submitted, so the only retry risk is a
        /// leftover staged picture. A file reference only travels inside the
        /// prompt text, so an unanswered file upload cannot leak into a turn.
        var allowsExplicitRetry: Bool { stagingClean }
    }

    static let capacity = 64
    private(set) var failures: [PreSubmitFailure] = []

    nonisolated init() {}

    func notePreSubmitFailure(_ failure: PreSubmitFailure) {
        failures.removeAll { $0.id == failure.id }
        failures.append(failure)
        if failures.count > Self.capacity { failures.removeFirst(failures.count - Self.capacity) }
    }

    /// Scoped lookup: a record in another conversation never answers.
    func failure(for id: UUID, conversation: String) -> PreSubmitFailure? {
        failures.last { $0.id == id && $0.conversation == conversation }
    }

    func clear(_ id: UUID) {
        failures.removeAll { $0.id == id }
    }

    static func cause(of error: Error) -> PreSubmitFailure.Cause {
        if error is CancellationError { return .routeChanged }
        if let rpc = error as? HermesRPCError, rpc.code == -1 { return .attachmentRefused }
        return .attachmentUnanswered
    }
}
