import SwiftUI
import CoreFoundation
import Network
import UIKit

// MARK: - Profile (blooms from the avatar)

/// The profile's five pages, in the order of the icon bar.
enum ProfileTab: String, CaseIterable, Identifiable {
    case activity, permissions, computer, scheduled, identity
    var id: Self { self }

    var title: String {
        switch self {
        case .activity: "Activity"
        case .permissions: "Permissions"
        case .computer: "Computer"
        case .scheduled: "Scheduled"
        case .identity: "Identity"
        }
    }

    var icon: String {
        switch self {
        case .activity: "list.bullet"
        case .permissions: "checkmark.shield"
        case .computer: "display"
        case .scheduled: "clock.arrow.circlepath"
        case .identity: "touchid"
        }
    }
}

// MARK: - Permission presentation metadata

/// A read-only view of the profile's configured command exceptions, not an
/// inventory of effective authorization. Missing/malformed data is not empty.
enum ConfiguredCommandRules: Equatable {
    case unavailable
    case rules([String])

    static func parse(_ reply: [String: Any]) -> Self {
        guard let config = reply["config"] as? [String: Any],
              let rules = config["command_allowlist"] as? [String],
              rules.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            return .unavailable
        }
        return .rules(rules)
    }
}

/// Version-one host grant inventory is deliberately partial and read-only.
enum HostCommandGrantScope: String, Equatable {
    case session, permanent
}

enum HostCommandGrantInventory: Equatable {
    struct Grant: Equatable, Identifiable {
        let id: String
        let label: String
    }

    case unavailable
    case listed(grants: [Grant], unsupported: Int, unsaved: Int?)

    private static func token(_ value: Any?) -> String? {
        guard let value = value as? String, value.utf8.count == 64,
              value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return value
    }

    private static func count(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let integer = number as? Int, integer >= 0 else { return nil }
        return integer
    }

    private static func isFalse(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
        return !number.boolValue
    }

    static func parse(_ reply: [String: Any], scope: HostCommandGrantScope) -> Self {
        let fence = scope == .session ? "session_fence" : "profile_fence"
        guard reply["outcome"] as? String == "listed", token(reply[fence]) != nil,
              isFalse(reply["effective_denial_verified"]),
              let inventory = reply["inventory"] as? [String: Any],
              count(inventory["schema"]) == 1, token(inventory["revision"]) != nil,
              isFalse(inventory["complete"]), isFalse(inventory["effective_denial_verified"]),
              let unsupported = count(inventory["unsupported_count"]),
              let rows = inventory["grants"] as? [[String: Any]] else { return .unavailable }

        let unsaved: Int?
        switch scope {
        case .session:
            guard inventory["coverage"] as? String == "direct_in_process_session_command_patterns" else {
                return .unavailable
            }
            unsaved = nil
        case .permanent:
            guard let count = count(inventory["unsaved_live_count"]) else { return .unavailable }
            unsaved = count
        }

        var grants: [Grant] = []
        var seen = Set<String>()
        for row in rows {
            guard row["scope"] as? String == scope.rawValue,
                  row["kind"] as? String == "command_pattern",
                  let id = token(row["id"]), seen.insert(id).inserted,
                  let label = row["label"] as? String,
                  !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  label.utf8.count <= 512,
                  !label.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                return .unavailable
            }
            grants.append(Grant(id: id, label: label))
        }
        // The display inventory never retains mutation credentials.
        return .listed(grants: grants, unsupported: unsupported, unsaved: unsaved)
    }
}

/// A negotiated mutation ticket is tied to one authoritative inventory and scope.
struct HostCommandGrantSnapshot: Equatable {
    let inventory: HostCommandGrantInventory
    let ticket: Ticket?

    struct Ticket: Equatable {
        let scope: HostCommandGrantScope
        let revision: String
        let fence: String
    }

    static let unavailable = Self(inventory: .unavailable, ticket: nil)

    /// Labels deliberately omit raw pattern keys. Two aliases can therefore
    /// look identical; do not ask the user to select an indistinguishable record.
    func canRemove(_ grant: HostCommandGrantInventory.Grant, scope: HostCommandGrantScope) -> Bool {
        guard ticket?.scope == scope, case .listed(let grants, _, _) = inventory,
              grants.contains(grant) else { return false }
        return grants.filter { $0.label == grant.label }.count == 1
    }

    static func parse(_ reply: [String: Any], scope: HostCommandGrantScope) -> Self {
        let inventory = HostCommandGrantInventory.parse(reply, scope: scope)
        guard case .listed = inventory else { return .unavailable }
        guard let flag = reply["revocation_supported"] as? NSNumber,
              CFGetTypeID(flag) == CFBooleanGetTypeID(), flag.boolValue,
              let raw = reply["inventory"] as? [String: Any],
              let revision = raw["revision"] as? String,
              let fence = reply[scope == .session ? "session_fence" : "profile_fence"] as? String else {
            return Self(inventory: inventory, ticket: nil)
        }
        // The inventory parser already validates these opaque tokens and all rows.
        return Self(inventory: inventory, ticket: Ticket(scope: scope, revision: revision, fence: fence))
    }
}

enum HostCommandGrantMutationOutcome: Equatable {
    case removed, conflict, unconfirmed, notSent

    static func parse(_ reply: [String: Any], scope: HostCommandGrantScope,
                      before: HostCommandGrantSnapshot, selected: HostCommandGrantInventory.Grant) -> Self {
        guard before.canRemove(selected, scope: scope), let ticket = before.ticket,
              case .listed(let oldGrants, _, _) = before.inventory else { return .unconfirmed }
        switch reply["outcome"] as? String {
        case "conflict", "unknown_grant": return .conflict
        case "removed_in_session_store" where scope == .session,
             "removed_in_permanent_store" where scope == .permanent:
            var inventoryReply = reply
            inventoryReply["outcome"] = "listed"
            let fenceKey = scope == .session ? "session_fence" : "profile_fence"
            guard reply[fenceKey] as? String == ticket.fence,
                  let raw = reply["inventory"] as? [String: Any],
                  let revision = raw["revision"] as? String, revision != ticket.revision,
                  case .listed(let newGrants, _, _) = HostCommandGrantInventory.parse(inventoryReply, scope: scope),
                  newGrants.map(\.label).sorted() == oldGrants.filter({ $0.id != selected.id }).map(\.label).sorted()
            else { return .unconfirmed }
            if scope == .permanent {
                guard let flag = reply["session_grants_unchanged"] as? NSNumber,
                      CFGetTypeID(flag) == CFBooleanGetTypeID(), flag.boolValue else { return .unconfirmed }
            }
            return .removed
        default: return .unconfirmed
        }
    }

    var message: String {
        switch self {
        case .removed: return "Host confirmed removal of the selected record. Other grants or bypass settings may still allow the command."
        case .conflict: return "The host inventory changed. Review the refreshed grants before trying again."
        case .unconfirmed: return "Removal could not be confirmed. Check the refreshed host inventory; the request was not retried."
        case .notSent: return "The session or connection changed, or another removal is in progress. No request was sent."
        }
    }
}

/// Presentation only: an absent historical decision never establishes permission.
struct PermissionDecisionPresentation: Equatable {
    enum Tone: Equatable { case positive, negative, waiting, neutral }

    let label: String
    let tone: Tone

    init(outcome: String?) {
        guard let value = outcome?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            label = "Decision unconfirmed"
            tone = .neutral
            return
        }
        label = value
        switch value.lowercased() {
        case "allowed", "allowed once", "allowed for session", "allowed for this session",
             "allowed this session", "always allowed", "allowed always", "answered", "sent":
            tone = .positive
        case "denied", "failed", "error", "stopped":
            tone = .negative
        case "waiting", "pending":
            tone = .waiting
        default:
            tone = .neutral
        }
    }

    var tint: Color {
        switch tone {
        case .positive: return .green
        case .negative: return .red
        case .waiting: return .orange
        case .neutral: return .secondary
        }
    }
}

/// Display metadata only: it never changes the host's approval scope.
struct PermissionTarget: Codable, Equatable {
    var category: String?
    var host: String?
    var fileName: String?
    var connector: String?

    static func from(params: [String: Any]) -> Self? {
        let kind = (params["kind"] as? String)?.lowercased()
        let raw = (params["website"] as? String) ?? (params["url"] as? String)
            ?? (params["domain"] as? String) ?? (params["host"] as? String)
        let host = raw.flatMap { value -> String? in
            guard value.count <= 2048 else { return nil }
            let url = URLComponents(string: value.contains("://") ? value : "https://" + value)
            guard let name = url?.host?.lowercased(), !name.isEmpty else { return nil }
            return String(name.prefix(253))
        }
        let path = (params["file_path"] as? String) ?? (params["path"] as? String)
        let fileName = path.flatMap { value -> String? in
            guard !value.isEmpty else { return nil }
            return String(URL(fileURLWithPath: value).lastPathComponent.prefix(120))
        }
        let rawConnector = (params["connector"] as? String) ?? (params["service"] as? String)
        let connector = rawConnector.flatMap { value -> String? in
            let key = value.lowercased().replacingOccurrences(of: " ", with: "_")
            guard !key.isEmpty, key.count <= 64, key.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-" }) else { return nil }
            return key
        }
        let category = ["access", "network", "command", "connector"].contains(kind ?? "") ? kind : nil
        guard category != nil || host != nil || fileName != nil || connector != nil else { return nil }
        return Self(category: category, host: host, fileName: fileName, connector: connector)
    }

    var brand: String? {
        if let connector, ["outlook", "outlook_email", "outlook_mail"].contains(connector) { return "outlook" }
        if let connector, ["gmail", "google_calendar", "google_drive", "github", "slack"].contains(connector) { return connector }
        guard let host else { return nil }
        switch host {
        case "mail.google.com", "gmail.com": return "gmail"
        case "outlook.com", "outlook.live.com", "outlook.office.com", "outlook.office365.com": return "outlook"
        case "calendar.google.com": return "google_calendar"
        case "drive.google.com", "docs.google.com": return "google_drive"
        case "github.com", "api.github.com": return "github"
        case "slack.com", "app.slack.com": return "slack"
        default: return host.hasSuffix(".slack.com") ? "slack" : nil
        }
    }

    var label: String? { host ?? fileName ?? connector?.replacingOccurrences(of: "_", with: " ") }

    /// The built-in fallback is display-only. Retain the original symbol
    /// API and existing authority semantics. A domain alone is not proof
    /// that this was a network or browser-action approval.
    enum FallbackArtwork: Equatable { case network, web, connector, file, command, generic }

    var fallbackArtwork: FallbackArtwork {
        switch category {
        case "network": return .network
        case "access": return .file
        case "command": return .command
        case "connector": return .connector
        default:
            if fileName != nil { return .file }
            if connector != nil { return .connector }
            if host != nil { return .web }
            return .generic
        }
    }

    var symbol: String? {
        if fileName != nil || category == "access" { return "folder" }
        if host != nil || category == "network" { return "globe" }
        if category == "command" { return "terminal" }
        if connector != nil || category == "connector" { return "puzzlepiece.extension" }
        return nil
    }
}

// MARK: - The activity record

/// One step of a piece of work: a tool call, with what it
/// was run on and what came back.
struct ProfileStep: Identifiable, Hashable, Codable {
    var id = UUID()
    /// The host's id for the tool call, so a completion is
    /// matched to its own step even when tools run in parallel.
    var toolID: String? = nil
    var title: String
    var detail: String
    var state: StepState = .done
    var command: String? = nil
    /// A remark Hermes made while working ("I'll read its contract first"),
    /// kept in the work's record instead of the conversation. Optional so
    /// records saved before it existed still load.
    var isNote: Bool? = nil
    /// The Short-form step title: past tense naming the object for a
    /// confirmed step ("Read launch.sh"), "<working label> failed" for a
    /// failed one, the working label while it runs. Optional so records
    /// saved before it existed still load; nil on notes.
    var headline: String? = nil
    /// One plain line of what the step found, or nil when the recorded
    /// result shows no finding (say less rather than invent). Never an
    /// exit code, a duration, a byte or line count, or a raw command.
    var finding: String? = nil

    enum StepState: String, Codable { case done, current, pending, failed }
}

/// What kind of thing an entry records — it decides the
/// icon, the tint and which page lists it.
enum ActivityKind: String, Codable {
    case chat, task, approval, question, credential, schedule, session, connection

    var symbol: String {
        switch self {
        case .chat: "bubble.left.and.text.bubble.right.fill"
        case .task: "sparkles"
        case .approval: "checkmark.shield.fill"
        case .question: "questionmark.bubble.fill"
        case .credential: "key.fill"
        case .schedule: "clock.arrow.circlepath"
        case .session: "text.bubble.fill"
        case .connection: "network"
        }
    }

    var tint: Color {
        switch self {
        case .chat: .blue
        case .task: .purple
        case .approval: .green
        case .question: .orange
        case .credential: .yellow
        case .schedule: .indigo
        case .session: .teal
        case .connection: .gray
        }
    }

    /// Requests from the host: they also make up the
    /// Permissions page's history.
    var isRequest: Bool { self == .approval || self == .question || self == .credential }
}

/// One entry in Hermes' record of what it did. Persisted on
/// the phone, so the history survives relaunches.
struct ProfileActivity: Identifiable, Equatable, Codable {
    var usesWeb: Bool { work?.calls.contains { $0.operationKind == .lookup || $0.iconKind == .web } == true }
    var id = UUID()
    var kind: ActivityKind = .task
    var title: String
    var summary: String
    var date = Date()
    var paragraph = ""
    var complete = true
    var steps: [ProfileStep] = []
    /// The live one-line report while this entry is the work
    /// being done right now ("Searching mail", "Writing").
    var liveLabel: String? = nil
    /// How it ended, in words: "Allowed once", "Denied",
    /// "Stopped", "Failed". Nil while open, or when plain.
    var outcome: String? = nil
    /// For a request from the host: its envelope id, so the
    /// answer settles this same entry.
    var requestEnvelope: String? = nil
    /// The local card is the identity of this observation. A bare envelope
    /// can be reused by another session and is not sufficient to settle it.
    var requestCardID: UUID? = nil
    /// Local relaunch cannot know whether the host is still waiting.
    var requestAwaitingReconciliation: Bool? = nil
    var permissionTarget: PermissionTarget? = nil
    /// For an approval: the literal command it asked to run.
    var command: String? = nil
    /// The conversation this work belongs to (its cache id), so work still
    /// running in one chat is never shown as live in another.
    var conversation: String? = nil
    var work: ActivityWork? = nil

    /// Decorative progress is attached to execution, not a lingering label.
    var showsActivityMotion: Bool {
        guard !complete, kind == .task || kind == .chat else { return false }
        if let work { return work.phase == .running || work.phase == .submitted }
        return liveLabel != nil
    }

    /// Positive, negative or neutral, for the outcome's colour.
    var outcomeTone: OutcomeTone {
        guard let outcome = outcome?.lowercased() else { return complete ? .neutral : .pending }
        if outcome.contains("denied") || outcome.contains("failed") || outcome.contains("error")
            || outcome.contains("skipped") || outcome.contains("stopped") { return .negative }
        if outcome.contains("allowed") || outcome.contains("answered") || outcome.contains("sent")
            || outcome.contains("done") || outcome.contains("ran") { return .positive }
        return .neutral
    }

    /// Steps the host reported as failed, and steps it never
    /// reported finished. These are kept apart from `outcome`,
    /// which is the host's word on the turn as a whole.
    var failedStepCount: Int { steps.filter { $0.state == .failed }.count }

    /// The mark a settled row wears. Failure outranks doubt; a row that is
    /// still working, or that succeeded, wears none. It reads every place a
    /// failure can be recorded: the outcome word, the steps, the recorded
    /// operations and the presentation's phases.
    enum RowStatusMark: Equatable { case failed, unconfirmed }

    /// The main turn may end while its delegated or background work is
    /// still pending. Keep these recorded outcomes separate from the
    /// turn's own step counts and outcome word.
    var dependentAttention: String? {
        guard complete, let work else { return nil }
        let children = Array(work.children.values)
        let processes = Array(work.processes.values)
        var parts: [String] = []
        func add(_ count: Int, _ singular: String, _ status: String) {
            guard count > 0 else { return }
            parts.append("\(count) \(singular)\(count == 1 ? "" : "s") \(status)")
        }
        add(children.filter { $0 == .failed }.count, "delegated task", "failed")
        add(processes.filter { $0 == .failed }.count, "background task", "failed")
        add(children.filter { $0 == .timedOut }.count, "delegated task", "timed out")
        add(children.filter { $0 == .interrupted }.count, "delegated task", "stopped")
        add(processes.filter { $0 == .interrupted }.count, "background task", "stopped")
        add(children.filter { $0 == .unknown }.count, "delegated task", "unconfirmed")
        add(processes.filter { $0 == .unknown }.count, "background task", "unconfirmed")
        add(children.filter { $0 == .requested || $0 == .running || $0 == .paused }.count,
            "delegated task", "pending")
        add(processes.filter { $0 == .launched || $0 == .running }.count,
            "background task", "pending")
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var rowStatusMark: RowStatusMark? {
        guard !showsActivityMotion else { return nil }
        let recorded = work?.calls.contains { $0.result?.verdict == .failed } == true
        let phaseFailed = presentation.phases.contains { $0.state == .failed }
        let dependentFailed = work?.children.values.contains(.failed) == true
            || work?.processes.values.contains(.failed) == true
        if outcomeTone == .negative || failedStepCount > 0 || recorded || phaseFailed
            || work?.phase == .failed || dependentFailed { return .failed }
        if unconfirmedStepCount > 0 || work?.phase == .unknown || dependentAttention != nil { return .unconfirmed }
        return nil
    }
    var unconfirmedStepCount: Int { complete ? steps.filter { $0.state == .pending || $0.state == .current }.count : 0 }

    /// "1 step failed", "2 steps unconfirmed", or both joined;
    /// nil when every step is accounted for.
    var stepQualifier: String? {
        func steps(_ n: Int) -> String { n == 1 ? "1 step" : "\(n) steps" }
        let failed = failedStepCount, unconfirmed = unconfirmedStepCount
        switch (failed, unconfirmed) {
        case (0, 0): return nil
        case (_, 0): return "\(steps(failed)) failed"
        case (0, _): return "\(steps(unconfirmed)) unconfirmed"
        default: return "\(steps(failed)) failed, \(unconfirmed) unconfirmed"
        }
    }

    /// Whether this entry belongs in the visible Activity history.
    /// A record with execution evidence decides for itself
    /// (ActivityWork.eligible); the entries without one — host
    /// requests, schedules, local runs, the older narrated history —
    /// were real events, except an empty conversational entry: the
    /// history is of work, not of talk.
    var isActivityEligible: Bool {
        if let work {
            // Older narrated entries that predate work records keep
            // their recorded content as evidence after a relaunch
            // synthesizes a work record for them.
            if !paragraph.isEmpty { return true }
            return work.eligible
        }
        if kind == .chat { return !paragraph.isEmpty || !steps.isEmpty || command != nil }
        return true
    }

    /// The host's turn outcome stands as it is. Only a turn the
    /// host ended plainly is qualified by its steps.
    var detailStatusText: String {
        if work?.phase == .paused { return "Paused" }
        guard complete else { return "In progress" }
        if let outcome { return outcome }
        guard let qualifier = stepQualifier else { return "Complete" }
        return "Complete · \(qualifier)"
    }

    static let amber = Color(red: 1.0, green: 0.70, blue: 0.0)

    /// Green only for work that finished with every step accounted
    /// for; amber when it finished but a step failed or is
    /// unconfirmed; red for a failed, denied or stopped ending;
    /// neutral for an interrupted one.
    var detailStatusColor: Color {
        switch outcomeTone {
        case .negative: return .red
        case .pending: return .orange
        case .positive: return .green
        case .neutral:
            if outcome != nil { return .secondary }
            return stepQualifier == nil && dependentAttention == nil ? .green : Self.amber
        }
    }

    enum OutcomeTone { case positive, negative, neutral, pending }
}

/// A question the host is holding open right now, as the
/// chat holds it: the Permissions page and the presence both
/// read this one list.
struct OpenRequest: Identifiable, Equatable {
    let messageID: UUID
    let request: PendingRequest
    let text: String
    var id: UUID { messageID }

    static func from(_ messages: [ChatMessage]) -> [Self] {
        messages.compactMap { message in
            guard let request = message.request, request.resolved == nil else { return nil }
            return Self(messageID: message.id, request: request, text: message.text)
        }
    }
}

// MARK: - Presence

/// What Hermes is, right now — one derived state every surface reads.
enum Presence: Equatable {
    case notSetUp, offline, connecting, idle, working, waiting
}

/// The agent's presence and its record of work. Presence is
/// derived from real conditions only (network path, the
/// connection, the live turn, open requests); nothing here
/// is tapped or faked.
@MainActor
final class PresenceStore: ObservableObject {
    @Published private(set) var online = true
    @Published private(set) var serverConfigured = false
    @Published private(set) var connectionState: HermesConnection.State = .notConfigured
    /// The gateway session is attached: the chat can talk.
    @Published var chatAttached = false
    /// The live step of a run in flight: "Thinking",
    /// "Searching mail", "Writing". Nil when nothing runs.
    @Published var liveStep: String? = nil
    /// The conversation on screen; live work of any other is not shown.
    @Published var shownConversation: String? = nil
    /// Names the host pushed for conversations while this app ran.
    var hostTitles: [String: String] = [:]
    /// Requests the host is waiting on him for.
    @Published var openRequests: [OpenRequest] = []

    /// The persisted record, newest first.
    @Published var activities: [ProfileActivity] = [] {
        didSet {
            let observations = activities.filter { $0.kind.isRequest }
            if observations != oldValue.filter({ $0.kind.isRequest }) {
                let merged = Self.mergeRequestRecords(requestRecords, with: observations)
                if requestRecords != merged { requestRecords = merged }
            }
            scheduleSave()
        }
    }

    /// Device-local request observations have their own bounded retention,
    /// independent of the general Activity log. Never a grant inventory.
    @Published private(set) var requestRecords: [ProfileActivity] = []
    static let requestHistoryLimit = 1000

    static func mergeRequestRecords(_ previous: [ProfileActivity],
                                    with activities: [ProfileActivity]) -> [ProfileActivity] {
        var byID: [UUID: ProfileActivity] = [:]
        for entry in previous where entry.kind.isRequest { byID[entry.id] = entry }
        for entry in activities where entry.kind.isRequest { byID[entry.id] = entry }
        // Keep unresolved observations before older finalized records.
        // Stable date/ID ordering avoids publishing on unrelated tool updates.
        return Array(byID.values.sorted { a, b in
            let aOpen = !a.complete || a.requestAwaitingReconciliation == true
            let bOpen = !b.complete || b.requestAwaitingReconciliation == true
            if aOpen != bOpen { return aOpen }
            if a.date != b.date { return a.date > b.date }
            return a.id.uuidString < b.id.uuidString
        }.prefix(requestHistoryLimit))
    }

    func requestHistoryEntry(_ id: UUID) -> ProfileActivity? {
        requestRecords.first { $0.id == id }
    }

    var requestHistory: [ProfileActivity] {
        let activeCards = Set(openRequests.map(\.messageID))
        let activeEnvelopes = Set(openRequests.map { $0.request.envelopeID })
        return requestRecords.filter { entry in
            guard entry.complete else { return false }
            if let card = entry.requestCardID { return !activeCards.contains(card) }
            return !(entry.requestEnvelope.map { activeEnvelopes.contains($0) } ?? false)
        }
    }

    /// Plan updates (todo.updated) that arrived before their work
    /// record existed, keyed by execution/turn — see
    /// PresenceStore.pendingPlanKey. In-memory only: a plan is live
    /// evidence, and a record created after a relaunch re-learns its
    /// plan from the host's next update or replay.
    var pendingActivityPlans: [String: ActivityWork.PendingPlan] = [:]
    /// Authoritative host work.intent frames (from plugin.coco-work-intent.work.intent)
    /// that arrived before their work record existed. Bounded and expiring, in-memory only.
    var pendingHostIntents: [String: ActivityWork.PendingHostIntent] = [:]
    /// Deduplication watermarks for plugin work.intent frames per conversation.
    var seenHostIntentSeq: [String: (epoch: String, seq: Int)] = [:]
    /// Reasoning-derived intent cues per open record (see
    /// `ActivityTransientEvidence`). In memory only, bounded, never saved
    /// with the history and never shown.
    var transientActivityEvidence: [UUID: ActivityTransientEvidence] = [:]

    /// The session's authoritative plan epoch per conversation.
    /// Established ONLY by the host snapshot on attach
    /// (restoreActivity) or by a non-plan execution frame (a start,
    /// a tool call, a completion — frames that themselves create or
    /// bind the execution). A plan event NEVER establishes or moves
    /// it: an incoming todo.updated must not establish its own
    /// authority, so a delayed update from an obsolete epoch cannot
    /// reclaim the plan after a legitimate session transition.
    /// Absent for legacy sessions, which keep their existing
    /// behavior. In-memory only, like the pending plans.
    var sessionPlanAuthority: [String: Int] = [:]
    /// Monotonic, send-armed foreground grace window smoothing transient
    /// connecting flashes immediately after a user send.
    private var foregroundGrace = ForegroundGrace()
    var isForegroundActive: Bool = true

    func armForegroundGrace(duration: Duration = ForegroundGrace.defaultDuration) {
        guard isForegroundActive, online else { return }
        foregroundGrace.arm(duration: duration)
    }

    func clearForegroundGrace() {
        foregroundGrace.clear()
    }

    private let monitor = NWPathMonitor()
    private var saveTask: Task<Void, Never>?
    private static let historyLimit = 300

    private let persistHistory: Bool

    init(persistHistory: Bool = true) {
        self.persistHistory = persistHistory
        if persistHistory, let saved = Self.loadHistory() {
            activities = Self.settledAfterRelaunch(saved.entries)
            requestRecords = Self.mergeRequestRecords(
                Self.settledAfterRelaunch(saved.requests ?? []), with: activities)
        }
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in self?.online = path.status == .satisfied }
        }
        monitor.start(queue: DispatchQueue(label: "hermes.presence"))
    }

    deinit { monitor.cancel() }

    func applyServer(configured: Bool, state: HermesConnection.State) {
        serverConfigured = configured
        connectionState = state
        if !configured || state == .disconnected || state == .notConfigured {
            foregroundGrace.clear()
        } else if case .failed = state {
            foregroundGrace.clear()
        }
    }

    // MARK: Derived state

    var state: Presence {
        if !openRequests.isEmpty { return .waiting }
        if liveStep != nil { return .working }
        if !serverConfigured { return .notSetUp }
        if !online { return .offline }
        switch connectionState {
        case .connecting:
            return foregroundGrace.isActive(inForeground: isForegroundActive) ? .idle : .connecting
        case .connected:
            if chatAttached { return .idle }
            return foregroundGrace.isActive(inForeground: isForegroundActive) ? .idle : .connecting
        case .disconnected, .failed, .notConfigured: return .offline
        }
    }

    /// The chat header pill's animated working indicator (checkpoint 4,
    /// A5): shown only while a run is actually in flight — never while
    /// waiting on him (his answer is the event, not motion), idle,
    /// connecting or offline. Purely presentational: it reads the same
    /// derived state as statusLine and touches no narration, dwell or
    /// precedence behavior. The glyph is the detail view's WorkingDots,
    /// the treatment the discrepancy list prescribed for the pill.
    var showsWorkingIndicator: Bool { state == .working }

    /// Kept for older call sites: the live label, if any.
    var workingStep: String? { liveStep }
    var isUnconfigured: Bool { !serverConfigured }

    /// The one line under the name in the chat header, in the
    /// header's own voice ("online", "is disconnected").
    var statusLine: String {
        switch state {
        case .notSetUp: return "not set up"
        case .offline:
            if !online { return "no internet" }
            if case .failed = connectionState { return "can't reach your Mac" }
            return "is disconnected"
        case .connecting: return "is connecting"
        case .idle: return "online"
        case .working: return liveStep ?? "is working"
        case .waiting:
            if openRequests.allSatisfy({ $0.request.kind == .clarify }) {
                return openRequests.count == 1 ? "waiting for your answer" : "\(openRequests.count) questions for you"
            }
            return openRequests.count == 1 ? "needs your OK" : "\(openRequests.count) things need you"
        }
    }

    var statusSymbol: String {
        switch state {
        case .notSetUp: "gearshape.fill"
        case .offline: "bolt.slash.fill"
        case .connecting: "antenna.radiowaves.left.and.right"
        case .idle: "bolt.fill"
        case .working: "sparkles"
        case .waiting: "hand.raised.fill"
        }
    }

    var statusTint: Color {
        switch state {
        case .notSetUp: .secondary
        case .offline: .red
        case .connecting: .orange
        case .idle: .green
        case .working: .purple
        case .waiting: .orange
        }
    }

    /// The portrait loop for the current presence: asleep when
    /// unreachable, at the laptop while working, the ordinary
    /// loop otherwise. Every surface reads this.
    var videoResource: String {
        switch state {
        case .offline, .notSetUp: "Sleep"
        case .working: liveStep == LiveStatus.collectingThoughts ? LiveStatus.paperOrbit : "Work"
        case .idle, .connecting, .waiting: "Avatar"
        }
    }

    // MARK: Recording

    /// Adds an entry at the head of the record.
    @discardableResult
    func log(_ kind: ActivityKind, title: String, summary: String, paragraph: String = "",
             outcome: String? = nil, complete: Bool = true, envelope: String? = nil,
             command: String? = nil, liveLabel: String? = nil, permissionTarget: PermissionTarget? = nil,
             requestCardID: UUID? = nil, conversation: String? = nil) -> UUID {
        let entry = ProfileActivity(kind: kind, title: title.truncated(to: 80), summary: summary,
                                    paragraph: paragraph, complete: complete, liveLabel: liveLabel,
                                    outcome: outcome, requestEnvelope: envelope, requestCardID: requestCardID,
                                    permissionTarget: permissionTarget, command: command, conversation: conversation)
        activities.insert(entry, at: 0)
        if activities.count > Self.historyLimit { activities.removeLast(activities.count - Self.historyLimit) }
        return entry.id
    }

    func update(_ id: UUID, _ mutate: (inout ProfileActivity) -> Void) {
        if let index = activities.firstIndex(where: { $0.id == id }) {
            var entry = activities[index]
            mutate(&entry)
            guard entry != activities[index] else { return }
            activities[index] = entry
        } else if let index = requestRecords.firstIndex(where: { $0.id == id }) {
            var entry = requestRecords[index]
            mutate(&entry)
            guard entry != requestRecords[index] else { return }
            requestRecords[index] = entry
            scheduleSave()
        }
    }

    func activity(_ id: UUID) -> ProfileActivity? { activities.first { $0.id == id } }

    /// The record as the reader sees it: finished work of every chat, and
    /// live work only of the chat that is open. An execution without work
    /// evidence — a greeting, a plain question, an empty run — is kept in
    /// the record for tracking and replay, but never listed: Activity is a
    /// work history, not a conversation history.
    var visibleActivities: [ProfileActivity] {
        activities.filter { entry in
            guard entry.isActivityEligible else { return false }
            return entry.complete || entry.conversation == nil || entry.conversation == shownConversation
        }
    }

    /// The entry recording a host request, if one exists yet.
    func requestEntry(envelope: String, cardID: UUID? = nil) -> ProfileActivity? {
        let matches = requestRecords.filter { $0.requestEnvelope == envelope
            && (cardID == nil || $0.requestCardID == cardID) }
        return matches.count == 1 ? matches.first : nil
    }

    func settleRequest(envelope: String, outcome: String, cardID: UUID? = nil) {
        guard let entry = requestEntry(envelope: envelope, cardID: cardID),
              !entry.complete || entry.requestAwaitingReconciliation == true else { return }
        update(entry.id) {
            $0.outcome = outcome
            $0.complete = true
            $0.requestAwaitingReconciliation = nil
            $0.date = Date()
        }
    }

    /// A replay of an actually open transcript card may repair provisional
    /// history from a relaunch; a finalized decision is never overwritten.
    func confirmRequestStillHeld(envelope: String, cardID: UUID? = nil) {
        guard let entry = requestEntry(envelope: envelope, cardID: cardID),
              entry.requestAwaitingReconciliation == true else { return }
        update(entry.id) {
            $0.complete = false
            $0.outcome = nil
            $0.requestAwaitingReconciliation = nil
        }
    }

    func clearHistory() {
        activities.removeAll { $0.complete }
        requestRecords.removeAll { $0.complete }
        scheduleSave()
    }

    /// This store contains one server's history. On identity replacement or
    /// removal, clear its rows and pending plan ownership, not just finished work.
    func clearServerHistory() {
        saveTask?.cancel()
        activities.removeAll()
        requestRecords.removeAll()
        saveTask?.cancel()
        pendingActivityPlans.removeAll()
        pendingHostIntents.removeAll()
        seenHostIntentSeq.removeAll()
        sessionPlanAuthority.removeAll()
        transientActivityEvidence.removeAll()
        // Another owner's history must never receive this owner's narration.
        ActivityNarrationRuntime.engine(for: self)?.resetScope()
        openRequests.removeAll()
        liveStep = nil
        shownConversation = nil
        try? FileManager.default.removeItem(at: Self.historyURL)
        try? FileManager.default.removeItem(at: Self.historyURL.deletingLastPathComponent().appendingPathComponent("hermes-activity-legacy.json"))
    }

    func finish(_ id: UUID, paragraph: String? = nil) {
        update(id) {
            $0.complete = true
            $0.liveLabel = nil
            if let paragraph { $0.paragraph = paragraph }
        }
        liveStep = nil
    }

    // MARK: Persistence

    private nonisolated static var historyURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("hermes-activity.json")
    }

    private struct HistoryOwner: Codable, Equatable {
        let address: String
        let username: String
        let installID: String?
    }

    private struct OwnedHistory: Codable {
        let owner: HistoryOwner
        let entries: [ProfileActivity]
        // Optional for the authenticated pre-ledger format.
        var requests: [ProfileActivity]? = nil
    }

    private static func currentHistoryOwner() -> HistoryOwner? {
        guard let raw = Keychain.string(forKey: "hermes.server"),
              let data = raw.data(using: .utf8),
              let server = try? JSONDecoder().decode(StoredHermesServer.self, from: data) else { return nil }
        return HistoryOwner(address: server.address, username: server.username, installID: server.installID)
    }

    /// Used only before an irreversible profile identity change. Check
    /// current memory and the durable file; neither is rewritten here.
    func hasProfileHistory(server: String, profile: String) throws -> Bool {
        let prefix = server + "|" + profile + "|"
        func refers(_ entry: ProfileActivity) -> Bool {
            entry.conversation?.hasPrefix(prefix) == true
        }
        if activities.contains(where: refers) || requestRecords.contains(where: refers) ||
            pendingActivityPlans.keys.contains(where: { $0.hasPrefix(prefix) }) ||
            sessionPlanAuthority.keys.contains(where: { $0.hasPrefix(prefix) }) { return true }
        do {
            let data = try Data(contentsOf: Self.historyURL)
            let history = try JSONDecoder().decode(OwnedHistory.self, from: data)
            return history.entries.contains(where: refers) || (history.requests ?? []).contains(where: refers)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain &&
            [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) {
            return false
        }
    }

    private static func loadHistory() -> OwnedHistory? {
        #if DEBUG
        // The UI harness seeds its own history and must neither read nor
        // overwrite the real one.
        if uiHarnessActive { return nil }
        #endif
        guard let owner = currentHistoryOwner(), let data = try? Data(contentsOf: historyURL),
              let saved = try? JSONDecoder().decode(OwnedHistory.self, from: data),
              saved.owner == owner else { return nil }
        var entries = saved.entries
        var requests = saved.requests
        let changedEntries = sanitizePersistedResultEvidence(&entries)
        var changedRequests = false
        if var values = requests {
            changedRequests = sanitizePersistedResultEvidence(&values)
            requests = values
        }
        guard changedEntries || changedRequests else { return saved }
        let sanitized = OwnedHistory(owner: saved.owner, entries: entries, requests: requests)
        // Rewrite the authenticated history atomically before displaying it.
        // On write failure the returned in-memory history is still clean;
        // the next load repeats this migration rather than trusting old text.
        if currentHistoryOwner() == owner, let data = try? JSONEncoder().encode(sanitized) {
            try? data.write(to: historyURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            ConversationCache.excludeFromBackup(historyURL)
        }
        return sanitized
    }

    @discardableResult
    static func sanitizePersistedResultEvidence(_ entries: inout [ProfileActivity]) -> Bool {
        var changed = false
        for index in entries.indices {
            guard var work = entries[index].work, work.removeLegacyResultEvidence() else { continue }
            var entry = entries[index]
            work.project(&entry)
            entry.work = work
            entries[index] = entry
            changed = true
        }
        return changed
    }

    /// Anything still open belonged to a run that ended with the
    /// app: it is settled, never left spinning, and never turned
    /// into a success. Recorded outcomes are kept as they were.
    static func settledAfterRelaunch(_ activities: [ProfileActivity]) -> [ProfileActivity] {
        var saved = activities
        for index in saved.indices {
            if saved[index].work == nil, saved[index].conversation != nil,
               saved[index].kind == .chat || saved[index].kind == .task {
                // Older turns may have assigned a result to the wrong step. Keep
                // the step identities, not the result text or unprovable verdicts.
                let entry = saved[index]
                var work = ActivityWork(intent: ActivityWork.intentTitle(entry.title), phase: .unknown)
                switch entry.outcome {
                case "Failed": work.phase = .failed
                case "Stopped", "Interrupted": work.phase = .interrupted
                case "Paused": work.phase = .paused
                default: break
                }
                var seen: Set<String> = []
                for step in entry.steps where step.isNote != true {
                    guard let id = step.toolID, !id.isEmpty, seen.insert(id).inserted else { continue }
                    work.calls.append(.init(row: step.id, id: id, title: "Tool operation"))
                }
                saved[index].work = work
            }
            if var work = saved[index].work {
                work.reduce(.disconnected)
                var entry = saved[index]
                work.project(&entry)
                entry.work = work
                saved[index] = entry
                continue
            }
            guard !saved[index].complete else { continue }
            saved[index].complete = true
            saved[index].liveLabel = nil
            if saved[index].kind.isRequest { saved[index].requestAwaitingReconciliation = true }
            if saved[index].outcome == nil {
                saved[index].outcome = saved[index].kind.isRequest ? "No longer needed" : "Interrupted"
            }
            for step in saved[index].steps.indices where saved[index].steps[step].state == .current {
                saved[index].steps[step].state = .pending
            }
        }
        return saved
    }

    private func scheduleSave() {
        guard persistHistory else { return }
        #if DEBUG
        if uiHarnessActive { return }
        #endif
        saveTask?.cancel()
        let snapshot = activities
        let requests = requestRecords
        let owner = Self.currentHistoryOwner()
        // A cancelled or foreign-account snapshot cannot reappear after
        // sign-out or a crash between Keychain and view-state updates.
        saveTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled, let owner, owner == Self.currentHistoryOwner(),
                  let data = try? JSONEncoder().encode(OwnedHistory(owner: owner, entries: snapshot, requests: requests)) else { return }
            let url = PresenceStore.historyURL
            // Preserve a pre-hardening unscoped history only as an offline
            // migration artifact. Never attribute it to a new account.
            if let old = try? Data(contentsOf: url),
               (try? JSONDecoder().decode([ProfileActivity].self, from: old)) != nil {
                let legacy = url.deletingLastPathComponent().appendingPathComponent("hermes-activity-legacy.json")
                if !FileManager.default.fileExists(atPath: legacy.path) {
                    try? old.write(to: legacy, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                    ConversationCache.excludeFromBackup(legacy)
                }
            }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            ConversationCache.excludeFromBackup(url)
        }
    }
}

/// The working glyph: four rings in a square and one filled
/// dot travelling counterclockwise around the corners. Still
/// under Reduce Motion.
/// The glyph uses eight discrete poses in 1.6s.
/// Sample at twice the pose rate rather than redrawing identical poses
/// at 30Hz.
enum WorkingDotsMotion {
    static let cycleDuration: TimeInterval = 1.6
    static let poses: [Set<Int>] = [[1], [0], [], [0, 3], [1, 2], [2], [], [3]]
    static let sampleInterval = cycleDuration / Double(poses.count * 2)

    static func phase(at time: TimeInterval) -> Int {
        guard time.isFinite else { return 0 }
        let remainder = time.truncatingRemainder(dividingBy: cycleDuration)
        let wrapped = remainder < 0 ? remainder + cycleDuration : remainder
        return min(poses.count - 1, Int(wrapped / cycleDuration * Double(poses.count)))
    }
}

struct WorkingDots: View {
    var color: Color = .secondary
    var size: CGFloat = 20
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        let paused = reduceMotion || scenePhase != .active
        TimelineView(.animation(minimumInterval: WorkingDotsMotion.sampleInterval, paused: paused)) { context in
            Canvas { g, sz in
                let phase = paused ? 0 : WorkingDotsMotion.phase(at: context.date.timeIntervalSinceReferenceDate)
                let d = sz.width * 0.32
                let lo = sz.width * 0.27, hi = sz.width * 0.73
                let pts = [CGPoint(x: lo, y: lo), CGPoint(x: hi, y: lo),
                           CGPoint(x: lo, y: hi), CGPoint(x: hi, y: hi)]
                let rising = phase >= 4
                let pair = rising ? (1, 2) : (0, 3)
                let filled = WorkingDotsMotion.poses[phase]
                var link = Path()
                let a = pts[pair.0], b = pts[pair.1]
                let length = hypot(b.x - a.x, b.y - a.y)
                let inset = d * 0.45 / max(length, 0.001)
                link.move(to: CGPoint(x: a.x + (b.x - a.x) * inset, y: a.y + (b.y - a.y) * inset))
                link.addLine(to: CGPoint(x: b.x - (b.x - a.x) * inset, y: b.y - (b.y - a.y) * inset))
                g.stroke(link, with: .color(color), style: StrokeStyle(lineWidth: d * 0.20, lineCap: .round))
                for (i, pt) in pts.enumerated() {
                    let rect = CGRect(x: pt.x - d/2, y: pt.y - d/2, width: d, height: d)
                    if filled.contains(i) {
                        g.fill(Path(ellipseIn: rect), with: .color(color))
                    } else {
                        g.stroke(Path(ellipseIn: rect), with: .color(color),
                                 style: StrokeStyle(lineWidth: d * 0.22))
                    }
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
