import Foundation

// MARK: - Routine records, worker isolation and run history
//
// Internal personalization worker schedules are script jobs owned by the
// personalization pipeline. They are identified by their *effective* host
// fields after every load (script basename, `no_agent`, `deliver`), never by
// display name or origin. The app refuses every mutation on them.

/// The effective host fields of one cron job, read from list/get responses.
struct RoutineRecord: Equatable {
    let id: String
    let name: String
    let prompt: String
    let scheduleKind: String?
    let cronExpression: String?
    let intervalMinutes: Int?
    let runAt: Date?
    let scheduleDisplay: String?
    let timeZoneID: String?
    let deliver: String
    let failureDeliver: String?
    let noAgent: Bool
    let script: String?
    let enabled: Bool
    let state: String?
    let lastRunAt: Date?
    let lastStatus: String?
    let lastError: String?
    let failureStreak: Int
    let nextRunAt: Date?
    let liveExecutionStatus: String?

    static func parse(_ row: [String: Any]) -> RoutineRecord? {
        let id: String
        if let text = row["id"] as? String, !text.isEmpty { id = text }
        else if let number = row["id"] as? Int { id = String(number) }
        else { return nil }
        var kind: String?
        var expr: String?
        var minutes: Int?
        var runAt: Date?
        var display = row["schedule_display"] as? String
        if let spec = row["schedule"] as? [String: Any] {
            kind = (spec["kind"] as? String)?.lowercased()
            expr = spec["expr"] as? String
            if let value = spec["minutes"] as? Int { minutes = value }
            else if let value = spec["minutes"] as? Double, value.isFinite, value.rounded() == value { minutes = Int(value) }
            runAt = HermesDate.parse(spec["run_at"])
            display = display ?? spec["display"] as? String
        } else if let text = row["schedule"] as? String {
            expr = text
            kind = text.split(whereSeparator: \.isWhitespace).count >= 5 ? "cron" : nil
        }
        let script = (row["script"] as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        let live = row["live_execution"] as? [String: Any]
        let enabled = (row["enabled"] as? Bool) ?? !((row["paused"] as? Bool) ?? false)
        return RoutineRecord(
            id: id, name: (row["name"] as? String) ?? "", prompt: (row["prompt"] as? String) ?? "",
            scheduleKind: kind, cronExpression: expr, intervalMinutes: minutes, runAt: runAt,
            scheduleDisplay: display, timeZoneID: row["timezone"] as? String,
            deliver: ((row["deliver"] as? String) ?? "local").lowercased(),
            failureDeliver: row["failure_deliver"] as? String,
            noAgent: (row["no_agent"] as? Bool) ?? false, script: script, enabled: enabled,
            state: (row["state"] as? String)?.lowercased(),
            lastRunAt: HermesDate.parse(row["last_run_at"]), lastStatus: (row["last_status"] as? String)?.lowercased(),
            lastError: row["last_error"] as? String, failureStreak: (row["failure_streak"] as? Int) ?? 0,
            nextRunAt: HermesDate.parse(row["next_run_at"] ?? row["next_run"]),
            liveExecutionStatus: (live?["status"] as? String)?.lowercased())
    }

    var scriptBasename: String? {
        script.map { ($0 as NSString).lastPathComponent.lowercased() }
    }

    var isTerminal: Bool { state == "completed" || state == "error" }
}

enum RoutineClassification: Equatable {
    /// An agent prompt routine the user may create and edit.
    case userRoutine
    /// A script job; listed with its existing controls but not prompt-editable.
    case scriptOnly
    /// An internal personalization worker; never shown as a routine, never mutated.
    case internalWorker
}

enum RoutineAction: String, Equatable {
    case create, edit, pause, resume, trigger, delete, cancel
}

enum RoutineGuardDecision: Equatable {
    case allowed
    case refused(String)

    var isAllowed: Bool { self == .allowed }
}

enum RoutineWorkerIsolation {
    static let internalScriptBasenames: Set<String> = ["coco_worker.py"]
    /// The only fields the native editor may ever send in an update.
    static let userEditableFields: Set<String> = ["name", "prompt", "schedule", "deliver", "timezone"]
    /// Fields that define how a job executes. The app never writes them.
    static let executionFields: Set<String> = ["script", "no_agent", "enabled_toolsets", "failure_deliver",
                                               "monitor_script", "monitor_url", "interpreter", "workdir"]

    static func classify(_ record: RoutineRecord) -> RoutineClassification {
        let basename = record.scriptBasename ?? ""
        if internalScriptBasenames.contains(basename) { return .internalWorker }
        if record.noAgent && record.deliver == "local" && basename.contains("personalization") {
            return .internalWorker
        }
        if record.noAgent || record.script != nil { return .scriptOnly }
        return .userRoutine
    }

    static func decide(_ action: RoutineAction, for classification: RoutineClassification) -> RoutineGuardDecision {
        switch classification {
        case .internalWorker:
            return .refused("This schedule belongs to Hermes' personalization worker and cannot be changed here.")
        case .scriptOnly where action == .edit:
            return .refused("Script routines run without the assistant and can only be edited on the Mac.")
        case .scriptOnly, .userRoutine:
            return .allowed
        }
    }

    static func decide(_ action: RoutineAction, for record: RoutineRecord) -> RoutineGuardDecision {
        decide(action, for: classify(record))
    }

    /// Rejects an update payload carrying anything outside the editor's fields.
    static func permitsUpdate(keys: Set<String>, for record: RoutineRecord) -> Bool {
        guard decide(.edit, for: record).isAllowed else { return false }
        return !keys.isEmpty && keys.isSubset(of: userEditableFields) && keys.isDisjoint(with: executionFields)
    }
}

// MARK: - Delivery targets

struct RoutineDeliveryTarget: Identifiable, Equatable {
    let id: String
    let name: String
    let homeTargetSet: Bool

    static let local = RoutineDeliveryTarget(id: "local", name: "Local (save only)", homeTargetSet: true)

    var isLocal: Bool { id == "local" }
    var label: String { isLocal ? "Save only, no message" : name }
    var warning: String? {
        homeTargetSet ? nil : "\(name) has no home channel set, so Hermes may not be able to deliver."
    }

    /// Accepts only `{"targets": [...]}`; `local` is always first and present.
    static func parse(_ data: Data) -> [RoutineDeliveryTarget]? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = object["targets"] as? [[String: Any]] else { return nil }
        var seen = Set<String>()
        var targets: [RoutineDeliveryTarget] = []
        for row in rows {
            guard let id = (row["id"] as? String)?.trimmingCharacters(in: .whitespaces), !id.isEmpty,
                  seen.insert(id.lowercased()).inserted else { continue }
            let name = (row["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
            targets.append(RoutineDeliveryTarget(id: id, name: name, homeTargetSet: (row["home_target_set"] as? Bool) ?? false))
        }
        targets.removeAll { $0.isLocal }
        return [.local] + targets
    }
}

// MARK: - Run history

enum RoutineRunStatus: Equatable {
    case running, completed, failed, cancelled, missed, deliveryFailed, unconfirmed

    var label: String {
        switch self {
        case .running: return "Running"
        case .completed: return "Completed"
        case .failed: return "Failed"
        case .cancelled: return "Cancelled"
        case .missed: return "Missed"
        case .deliveryFailed: return "Ran, delivery failed"
        case .unconfirmed: return "Outcome unconfirmed"
        }
    }

    var isFailure: Bool { self == .failed || self == .deliveryFailed || self == .missed }

    static func from(_ raw: String?) -> RoutineRunStatus? {
        switch raw?.trimmingCharacters(in: .whitespaces).lowercased().replacingOccurrences(of: " ", with: "_") {
        case "completed", "ok", "success", "succeeded": return .completed
        case "failed", "error": return .failed
        case "cancelled", "canceled": return .cancelled
        case "missed": return .missed
        case "delivery_failed": return .deliveryFailed
        case "running", "claimed": return .running
        default: return nil
        }
    }
}

enum RoutineDeliveryOutcome: Equatable {
    case delivered, queued, failed, notConfigured, savedOnly, other(String)

    static func from(_ raw: String?) -> RoutineDeliveryOutcome? {
        guard let raw = raw?.lowercased(), !raw.isEmpty else { return nil }
        switch raw {
        case "delivered": return .delivered
        case "queued": return .queued
        case "failed": return .failed
        case "not_configured": return .notConfigured
        case "suppressed", "suppressed_acked": return .savedOnly
        default: return .other(raw.replacingOccurrences(of: "_", with: " "))
        }
    }

    var label: String {
        switch self {
        case .delivered: return "Delivered"
        case .queued: return "Delivery queued"
        case .failed: return "Delivery failed"
        case .notConfigured: return "No delivery channel configured"
        case .savedOnly: return "Saved only, not sent"
        case .other(let text): return text.prefix(1).uppercased() + text.dropFirst()
        }
    }
}

struct RoutineRun: Identifiable, Equatable {
    enum Source: Equatable { case agentSession, scriptOutput, ledgerOnly, latestSummary }

    let id: String
    let startedAt: Date?
    let endedAt: Date?
    let status: RoutineRunStatus
    let delivery: RoutineDeliveryOutcome?
    let summary: String?
    let reason: String?
    let source: Source
}

struct RoutineRunHistory: Equatable {
    let runs: [RoutineRun]
    /// True when the host could only summarise the latest run (pruned or legacy history).
    let partial: Bool

    private static let separator = " · "

    /// Parses `{"runs": [...]}` from `GET /api/cron/jobs/{id}/runs`.
    static func parse(_ data: Data) -> RoutineRunHistory? {
        guard let object = try? JSONSerialization.jsonObject(with: data) else { return nil }
        let rows: [[String: Any]]
        if let dict = object as? [String: Any], let list = dict["runs"] as? [[String: Any]] { rows = list }
        else if let list = object as? [[String: Any]] { rows = list }
        else { return nil }
        let runs = rows.enumerated().map { index, row in run(row, index: index) }
        return RoutineRunHistory(runs: runs, partial: runs.contains { $0.source == .latestSummary })
    }

    static func run(_ row: [String: Any], index: Int) -> RoutineRun {
        let id = (row["id"] as? String) ?? "run-\(index)"
        let started = HermesDate.parse(row, keys: ["started_at", "claimed_at", "created_at"])
        let ended = HermesDate.parse(row, keys: ["ended_at", "finished_at"])
        let title = (row["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let preview = (row["preview"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let isOutputRow = (row["source"] as? String) == "cron_output" || id.hasPrefix("cron_output:")
        let source: RoutineRun.Source = !isOutputRow ? .agentSession
            : id.hasSuffix(":latest") ? .latestSummary
            : id.contains(":exec:") ? .ledgerOnly : .scriptOutput

        if isOutputRow {
            // The host encodes the ledger verdict as "STATUS · detail" in the
            // title of reconciled script rows; an unpaired output doc has no
            // status prefix and stays unconfirmed.
            var status = RoutineRunStatus.unconfirmed
            var detail = title
            if let title, let range = title.range(of: separator) {
                let prefix = String(title[..<range.lowerBound])
                if prefix == prefix.uppercased(), let parsed = RoutineRunStatus.from(prefix) {
                    status = parsed
                    detail = String(title[range.upperBound...])
                }
            } else if let title, title == title.uppercased(), let parsed = RoutineRunStatus.from(title) {
                status = parsed
                detail = nil
            }
            if (row["is_active"] as? Bool) == true { status = .running }
            // The host's generic placeholder is not output or a reason.
            if detail == "Script-only run" { detail = nil }
            let reason = status == .failed || status == .cancelled || status == .missed ? detail : nil
            let summary = preview?.isEmpty == false ? preview : (reason == nil ? detail : nil)
            return RoutineRun(id: id, startedAt: started, endedAt: ended, status: status, delivery: nil,
                              summary: summary == "Script-only run" ? nil : summary, reason: reason, source: source)
        }

        let outcome = row["execution_outcome"] as? [String: Any]
        var status = RoutineRunStatus.from(outcome?["status"] as? String)
            ?? RoutineRunStatus.from((row["status"] as? String) ?? (row["state"] as? String) ?? (row["result"] as? String))
            ?? .unconfirmed
        if (row["is_active"] as? Bool) == true, outcome == nil { status = .running }
        let delivery = RoutineDeliveryOutcome.from(outcome?["delivery_outcome"] as? String)
        var reason: String?
        if status == .cancelled, let title, let range = title.range(of: separator) {
            reason = String(title[range.upperBound...])
        }
        return RoutineRun(id: id, startedAt: started, endedAt: ended, status: status, delivery: delivery,
                          summary: preview?.isEmpty == false ? preview : nil, reason: reason, source: .agentSession)
    }
}

// MARK: - Trigger and write outcomes

enum RoutineTriggerOutcome: Equatable {
    /// The host accepted the request. This is not a completed run.
    case accepted
    /// The scheduler already holds a claim (409) or the gateway declined the claim.
    case alreadyRunning
    case gatewayUnavailable
    case rejected(String)
    case refused(String)
    /// A duplicate tap while a request for this job is already in flight.
    case duplicate
    /// The profile or connection changed before the reply arrived.
    case stale
    case transportFailed

    var isAccepted: Bool { self == .accepted }

    var message: String {
        switch self {
        case .accepted: return "Run request accepted. The result appears in run history when it finishes."
        case .alreadyRunning: return "This routine is already running or another scheduler claimed it."
        case .gatewayUnavailable: return "Hermes could not reach its gateway. Try again in a moment."
        case .rejected(let text): return text
        case .refused(let text): return text
        case .duplicate: return "A request for this routine is already in progress."
        case .stale: return "The profile changed before Hermes answered."
        case .transportFailed: return "Hermes didn't answer. The run may or may not have started; check run history."
        }
    }

    static func interpret(status: Int?, data: Data?) -> RoutineTriggerOutcome {
        guard let status else { return .transportFailed }
        let object = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        switch status {
        case 202: return .accepted
        case 200..<300:
            if let claimed = object?["claimed"] as? Bool, !claimed { return .alreadyRunning }
            return .accepted
        case 409: return .alreadyRunning
        case 503: return .gatewayUnavailable
        default: return .rejected(RoutineHostMessage.detail(data) ?? "Hermes didn't start it (HTTP \(status)).")
        }
    }
}

enum RoutineWriteOutcome: Equatable {
    case saved(id: String, active: Bool)
    /// The routine was saved but a follow-up lifecycle step failed.
    case savedWithWarning(id: String, active: Bool, message: String)
    case rejected(String)
    case conflict(String)
    case refused(String)
    case duplicate
    case stale
    case transportFailed

    var succeeded: Bool {
        switch self {
        case .saved, .savedWithWarning: return true
        default: return false
        }
    }
}

enum RoutineHostMessage {
    /// Reads FastAPI `detail` (string or validation list) without echoing payloads.
    static func detail(_ data: Data?) -> String? {
        guard let data, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let text = object["detail"] as? String, !text.isEmpty { return String(text.prefix(400)) }
        if let list = object["detail"] as? [[String: Any]] {
            let messages = list.compactMap { $0["msg"] as? String }
            return messages.isEmpty ? nil : String(messages.joined(separator: "; ").prefix(400))
        }
        if let text = object["error"] as? String, !text.isEmpty { return String(text.prefix(400)) }
        return nil
    }
}

// MARK: - Drafts, requests and execution

enum RoutineActivation: Equatable {
    /// The user explicitly confirmed activation.
    case activate
    /// Save without arming it. New routines are created paused.
    case keepPaused
}

struct RoutineDraft: Equatable {
    var name = ""
    var prompt = ""
    var schedule = RoutineSchedule()
    var timeZoneID = TimeZone.current.identifier
    var deliver = "local"

    enum Problem: Error, Equatable {
        case missingName, missingPrompt, unknownDeliveryTarget, schedule(RoutineScheduleError)

        var message: String {
            switch self {
            case .missingName: return "Give the routine a name."
            case .missingPrompt: return "Describe what Hermes should do."
            case .unknownDeliveryTarget: return "Choose a delivery destination Hermes offers."
            case .schedule(let error): return error.message
            }
        }
    }

    func validate(targets: [RoutineDeliveryTarget], now: Date = Date()) -> Result<RoutineScheduleSpec, Problem> {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .failure(.missingName) }
        if prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .failure(.missingPrompt) }
        if !targets.contains(where: { $0.id == deliver }) { return .failure(.unknownDeliveryTarget) }
        switch RoutineScheduleFormatter.validate(schedule, timeZoneID: timeZoneID, now: now) {
        case .success(let spec): return .success(spec)
        case .failure(let error): return .failure(.schedule(error))
        }
    }

    static func from(_ record: RoutineRecord, now: Date = Date()) -> RoutineDraft {
        let zoneID = record.timeZoneID.flatMap { RoutineScheduleFormatter.timeZone($0) == nil ? nil : $0 }
            ?? TimeZone.current.identifier
        let zone = RoutineScheduleFormatter.timeZone(zoneID) ?? .current
        return RoutineDraft(name: record.name, prompt: record.prompt,
                            schedule: RoutineScheduleFormatter.schedule(from: record, timeZone: zone, now: now),
                            timeZoneID: zoneID, deliver: record.deliver)
    }
}

struct RoutineRequest: Equatable {
    let method: String
    let path: String
    let profile: String
    let body: [String: AnyHashable]?
}

enum RoutineRequestPlan {
    /// A new routine. `paused` is sent explicitly so a draft is never armed.
    static func create(_ draft: RoutineDraft, spec: RoutineScheduleSpec, activation: RoutineActivation,
                       profile: String) -> [RoutineRequest] {
        let body: [String: AnyHashable] = [
            "name": draft.name.trimmingCharacters(in: .whitespacesAndNewlines),
            "prompt": draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines),
            "schedule": spec.hostSchedule,
            "timezone": spec.timeZoneID,
            "deliver": draft.deliver,
            "paused": activation != .activate,
        ]
        return [RoutineRequest(method: "POST", path: "api/cron/jobs", profile: profile, body: body)]
    }

    /// Changed user fields only, then an explicit lifecycle step. Returns nil
    /// when the guard refuses the job or the payload.
    static func update(_ record: RoutineRecord, original: RoutineDraft, draft: RoutineDraft,
                       spec: RoutineScheduleSpec, activation: RoutineActivation,
                       profile: String) -> [RoutineRequest]? {
        guard RoutineWorkerIsolation.decide(.edit, for: record).isAllowed else { return nil }
        var updates: [String: AnyHashable] = [:]
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if name != record.name { updates["name"] = name }
        if prompt != record.prompt { updates["prompt"] = prompt }
        // An untouched schedule is never re-sent: that would recompute the
        // next run and clear a pending slot. Schedule and zone travel together.
        if draft.schedule != original.schedule || draft.timeZoneID != original.timeZoneID {
            updates["schedule"] = spec.hostSchedule
            updates["timezone"] = draft.timeZoneID
        }
        if draft.deliver != record.deliver { updates["deliver"] = draft.deliver }
        var requests: [RoutineRequest] = []
        if !updates.isEmpty {
            guard RoutineWorkerIsolation.permitsUpdate(keys: Set(updates.keys), for: record) else { return nil }
            requests.append(RoutineRequest(method: "PUT", path: "api/cron/jobs/\(record.id)", profile: profile,
                                           body: ["updates": updates as AnyHashable]))
        }
        switch (activation, record.enabled) {
        case (.activate, false):
            requests.append(RoutineRequest(method: "POST", path: "api/cron/jobs/\(record.id)/resume", profile: profile, body: nil))
        case (.keepPaused, true):
            requests.append(RoutineRequest(method: "POST", path: "api/cron/jobs/\(record.id)/pause", profile: profile, body: nil))
        default: break
        }
        return requests
    }
}

/// Suppresses a second action for the same key while one is in flight.
struct RoutineActionGate {
    private(set) var inFlight: Set<String> = []

    mutating func begin(_ key: String) -> Bool { inFlight.insert(key).inserted }
    mutating func end(_ key: String) { inFlight.remove(key) }
    func isBusy(_ key: String) -> Bool { inFlight.contains(key) }
}

/// Runs a request plan step by step under a captured scope. A reply that
/// arrives after the scope changed is dropped and no follow-up step is sent.
@MainActor
struct RoutineExecutor<Scope: Equatable> {
    let currentScope: () -> Scope?
    let send: (RoutineRequest) async throws -> (Data, Int)

    func write(_ plan: [RoutineRequest], captured: Scope, activatesAtEnd: Bool) async -> RoutineWriteOutcome {
        guard !plan.isEmpty else { return .rejected("Nothing changed.") }
        var savedID: String?
        for (index, request) in plan.enumerated() {
            guard currentScope() == captured else { return .stale }
            let reply: (Data, Int)
            do { reply = try await send(request) } catch {
                guard currentScope() == captured else { return .stale }
                if let savedID {
                    return .savedWithWarning(id: savedID, active: false,
                                             message: "Saved, but Hermes didn't confirm the activation step.")
                }
                return .transportFailed
            }
            guard currentScope() == captured else { return .stale }
            let (data, status) = reply
            guard (200..<300).contains(status) else {
                let detail = RoutineHostMessage.detail(data)
                if let savedID {
                    return .savedWithWarning(id: savedID, active: !activatesAtEnd,
                                             message: detail ?? "Saved, but Hermes didn't accept the activation change.")
                }
                if status == 409 { return .conflict(detail ?? "Hermes refused that change for this routine's current state.") }
                return .rejected(detail ?? "Hermes didn't accept the routine (HTTP \(status)).")
            }
            if index == 0 {
                let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                savedID = (object?["id"] as? String) ?? request.path.split(separator: "/").dropFirst(3).first.map(String.init)
                    ?? (object?["job"] as? [String: Any])?["id"] as? String ?? "unknown"
            }
        }
        return .saved(id: savedID ?? "unknown", active: activatesAtEnd)
    }
}
