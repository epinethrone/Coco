import SwiftUI

// MARK: - Scheduled jobs

enum JobKind: Equatable {
    case interval, calendar, once, unknown

    /// Presentation classification only. Never infer a schedule from its title.
    static func classify(_ value: Any?) -> JobKind {
        if let spec = value as? [String: Any] {
            switch (spec["kind"] as? String)?.lowercased() {
            case "once": return .once
            case "interval": return .interval
            case "daily", "weekly", "monthly", "yearly", "calendar": return .calendar
            case "cron": return classify(spec["expr"])
            default: return .unknown
            }
        }
        guard let raw = value as? String else { return .unknown }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let duration = #"[0-9]+(?:\.[0-9]+)?\s*(?:s|m|h|d|seconds?|minutes?|hours?|days?)"#
        if text.range(of: "^in\\s+" + duration + "$", options: .regularExpression) != nil
            || text.range(of: #"^\d{4}-\d{2}-\d{2}[t ]\d{2}:\d{2}"#, options: .regularExpression) != nil {
            return .once
        }
        if text.range(of: "^(?:every\\s+)?" + duration + "$", options: .regularExpression) != nil {
            return .interval
        }
        let fields = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard fields.count == 5,
              fields.allSatisfy({ $0.range(of: #"^[0-9*,/-]+$"#, options: .regularExpression) != nil }) else {
            return .unknown
        }
        // Only unrestricted, unambiguous fixed intervals get clock artwork.
        // Restricted hours/dates remain calendar schedules.
        if fields[2...4].allSatisfy({ $0 == "*" }) {
            if fields[1] == "*" && (fields[0] == "*" || fields[0].range(of: #"^\*/[1-9][0-9]*$"#, options: .regularExpression) != nil) {
                return .interval
            }
            if Int(fields[0]).map({ (0...59).contains($0) }) == true,
               fields[1] == "*" || fields[1].range(of: #"^\*/[1-9][0-9]*$"#, options: .regularExpression) != nil {
                return .interval
            }
        }
        return .calendar
    }
}

struct ScheduledJob: Identifiable, Equatable {
    let id: String
    let name: String
    let next: String
    let cadence: String
    let kind: JobKind
    var enabled: Bool = true
    var isReal: Bool = true
    var nextRunAt: Date? = nil
    /// Effective host fields, re-read and re-classified on every load.
    var record: RoutineRecord? = nil
    var classification: RoutineClassification = .userRoutine

    func permits(_ action: RoutineAction) -> RoutineGuardDecision {
        guard isReal else { return .refused("This row is not a live Hermes routine.") }
        return RoutineWorkerIsolation.decide(action, for: classification)
    }

    static func ordered(_ jobs: [ScheduledJob], enabled: Bool) -> [ScheduledJob] {
        jobs.filter { $0.enabled == enabled }.sorted { lhs, rhs in
            if enabled, lhs.nextRunAt != rhs.nextRunAt {
                if let a = lhs.nextRunAt, let b = rhs.nextRunAt { return a < b }
                return lhs.nextRunAt != nil
            }
            if lhs.name.lowercased() != rhs.name.lowercased() {
                return lhs.name.lowercased() < rhs.name.lowercased()
            }
            return lhs.id < rhs.id
        }
    }
}

/// The host's real cron jobs for the Scheduled page.
/// Loads over the same signed session as everything else;
/// a failed load keeps the last good list and says so.
@MainActor
final class CronJobsStore: ObservableObject {
    @Published private(set) var jobs: [ScheduledJob] = []
    @Published private(set) var loaded = false
    @Published private(set) var failed = false
    @Published private(set) var scope: ProfileView.IdentityScope?
    @Published private(set) var pendingJobs: Set<String> = []
    /// Internal personalization worker schedules found in the loaded profile.
    /// They are never listed or mutated as routines.
    @Published private(set) var internalWorkerCount = 0
    @Published private(set) var creating = false
    private weak var connection: HermesConnection?
    private var loadID = UUID()
    private var gate = RoutineActionGate()

    func visibleJobs(in target: ProfileView.IdentityScope) -> [ScheduledJob] {
        // The offline UI harness owns its synthetic rows. They never
        // authorize mutations or stand in for live host data.
        if scope == nil, !target.connected { return jobs.filter { !$0.isReal } }
        return scope == target ? jobs : []
    }

    private func isCurrent(_ expected: ProfileView.IdentityScope, connection: HermesConnection) -> Bool {
        !Task.isCancelled && self.connection === connection
            && expected.permitsWrite(loaded: scope, opened: ProfileView.IdentityScope(connection))
    }

    private func mutationTarget(_ job: ScheduledJob, expected: ProfileView.IdentityScope,
                                action: RoutineAction = .trigger) -> (HermesConnection, StoredHermesServer)? {
        guard job.isReal, let connection, let server = connection.server,
              isCurrent(expected, connection: connection),
              let current = jobs.first(where: { $0.id == job.id }),
              current.permits(action).isAllowed,
              !pendingJobs.contains(job.id) else { return nil }
        return (connection, server)
    }

    init() {
        #if DEBUG
        if uiHarnessActive && UserDefaults.standard.string(forKey: "harnessScenario") == "profileDetailParity" {
            jobs = [ScheduledJob(id: "fixture-profile-job", name: "Review tomorrow's tasks",
                                 next: "Tomorrow 9am", cadence: "One time", kind: .once, isReal: false)]
            loaded = true
        }
        #endif
    }

    func load(connection: HermesConnection) async {
        let target = ProfileView.IdentityScope(connection)
        if !target.connected, scope == nil, jobs.contains(where: { !$0.isReal }) { return }
        self.connection = connection
        let id = UUID()
        loadID = id
        if scope != target {
            jobs = []
            pendingJobs = []
            internalWorkerCount = 0
            loaded = false
            failed = false
            scope = target
        }
        guard target.connected, let server = connection.server else { return }
        do {
            let (data, response) = try await connection.signedRequest(
                path: "api/cron/jobs",
                query: [URLQueryItem(name: "profile", value: target.profile)], stored: server)
            guard loadID == id, isCurrent(target, connection: connection) else { return }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let rows = Self.rows(from: data) else { failed = true; return }
            // Do not overwrite an in-flight optimistic mutation.
            guard pendingJobs.isEmpty else { return }
            let parsed = rows.compactMap(Self.job(from:))
            jobs = parsed.filter { $0.classification != .internalWorker }
            internalWorkerCount = parsed.count - jobs.count
            loaded = true
            failed = false
        } catch {
            if loadID == id, isCurrent(target, connection: connection) { failed = true }
        }
    }

    private static func rows(from data: Data) -> [[String: Any]]? {
        guard let object = try? JSONSerialization.jsonObject(with: data) else { return nil }
        if let rows = object as? [[String: Any]] { return rows }
        if let dict = object as? [String: Any] {
            for key in ["jobs", "items", "results"] {
                if let rows = dict[key] as? [[String: Any]] { return rows }
            }
        }
        return nil
    }

    static func job(from row: [String: Any]) -> ScheduledJob? {
        let id: String?
        if let text = row["id"] as? String { id = text }
        else if let number = row["id"] as? Int { id = String(number) }
        else { id = nil }
        guard let id else { return nil }
        let name = (row["name"] as? String) ?? "Untitled job"
        let repeatCount = (row["repeat"] as? [String: Any])?["times"] as? Int
            ?? row["repeat"] as? Int
        let classified = JobKind.classify(row["schedule"])
        let kind: JobKind = repeatCount == 1 && classified != .unknown ? .once : classified
        var cadence = "Scheduled"
        if let expr = row["schedule"] as? String {
            cadence = kind == .once ? "One time" : humanCron(expr)
        } else if let spec = row["schedule"] as? [String: Any] {
            switch spec["kind"] as? String {
            case "interval":
                if let minutes = (spec["minutes"] as? Double) ?? (spec["minutes"] as? Int).map(Double.init) {
                    cadence = Self.intervalLabel(seconds: minutes * 60)
                } else if let seconds = (spec["seconds"] as? Double) ?? (spec["seconds"] as? Int).map(Double.init) {
                    cadence = Self.intervalLabel(seconds: seconds)
                }
            case "once":
                cadence = "One time"
            default:
                if let expr = spec["expr"] as? String { cadence = humanCron(expr) }
            }
        }
        if kind == .once && classified != .once {
            cadence = "One time"
        }
        let enabled = (row["enabled"] as? Bool) ?? !((row["paused"] as? Bool) ?? false)
        let rawNext = row["next_run_at"] ?? row["next_run"] ?? row["next"]
        let record = RoutineRecord.parse(row)
        return ScheduledJob(id: id, name: name, next: formatNext(rawNext), cadence: cadence,
                            kind: kind, enabled: enabled, isReal: true, nextRunAt: HermesDate.parse(rawNext),
                            record: record,
                            // A row whose fields cannot be read is never treated as editable.
                            classification: record.map(RoutineWorkerIsolation.classify) ?? .scriptOnly)
    }

    private static func intervalLabel(seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0, seconds < Double(Int.max),
              seconds.rounded() == seconds else { return "Scheduled" }
        let count = Int(seconds)
        let (value, unit): (Int, String)
        if count % 3600 == 0 { (value, unit) = (count / 3600, "hour") }
        else if count % 60 == 0 { (value, unit) = (count / 60, "minute") }
        else { (value, unit) = (count, "second") }
        return "Every \(value) \(unit)\(value == 1 ? "" : "s")"
    }

    /// "*/15 8-21 * * *" → "Every 15 minutes, 08:00–21:00";
    /// "15 16 * * 1-5" → "Weekdays at 4:15pm". Anything
    /// unrecognised stays as the raw expression.
    private static func humanCron(_ expr: String) -> String {
        let parts = expr.split(separator: " ").map(String.init)
        guard parts.count == 5 else { return expr }
        let (minute, hour, dom, month, dow) = (parts[0], parts[1], parts[2], parts[3], parts[4])
        guard dom == "*", month == "*" else { return expr }
        if minute.hasPrefix("*/"), hour == "*", dow == "*" {
            return "Every \(minute.dropFirst(2)) minutes"
        }
        if minute.hasPrefix("*/"), hour.contains("-"), dow == "*" {
            let bounds = hour.split(separator: "-")
            if bounds.count == 2 {
                return "Every \(minute.dropFirst(2)) minutes, \(pad(bounds[0])):00–\(pad(bounds[1])):00"
            }
            return "Every \(minute.dropFirst(2)) minutes"
        }
        if let m = Int(minute), let h = Int(hour), (0...59).contains(m), (0...23).contains(h) {
            let clock = clockString(hour: h, minute: m)
            switch dow {
            case "*": return "Daily at \(clock)"
            case "1-5": return "Weekdays at \(clock)"
            case "0", "7": return "Weekly on Sunday at \(clock)"
            case "6": return "Weekly on Saturday at \(clock)"
            case "1": return "Weekly on Monday at \(clock)"
            case "2": return "Weekly on Tuesday at \(clock)"
            case "3": return "Weekly on Wednesday at \(clock)"
            case "4": return "Weekly on Thursday at \(clock)"
            case "5": return "Weekly on Friday at \(clock)"
            default: return "At \(clock) on days \(dow)"
            }
        }
        return expr
    }

    private static func pad(_ text: Substring) -> String {
        text.count == 1 ? "0\(text)" : String(text)
    }

    private static func clockString(hour: Int, minute: Int) -> String {
        var components = DateComponents()
        components.hour = hour
        components.minute = minute
        let date = Calendar.current.date(from: components) ?? Date()
        let formatter = DateFormatter()
        formatter.dateFormat = "h:mma"
        return formatter.string(from: date).lowercased()
    }

    private static func formatNext(_ value: Any?) -> String {
        let date = HermesDate.parse(value)
        guard let date else { return "—" }
        let time = DateFormatter()
        time.dateFormat = "h:mma"
        let clock = time.string(from: date).lowercased()
        if Calendar.current.isDateInToday(date) { return clock }
        if Calendar.current.isDateInTomorrow(date) { return "Tomorrow \(clock)" }
        let day = DateFormatter()
        day.dateFormat = "EEE"
        return "\(day.string(from: date)) \(clock)"
    }

    /// One mutation per job. Every request carries the captured profile
    /// and stored server, and its reply is discarded after a scope switch.
    @discardableResult
    func setEnabled(_ job: ScheduledJob, _ enabled: Bool, expected: ProfileView.IdentityScope) async -> Bool {
        guard let (connection, server) = mutationTarget(job, expected: expected, action: enabled ? .resume : .pause),
              let index = jobs.firstIndex(where: { $0.id == job.id }) else { return false }
        let previous = jobs[index].enabled
        pendingJobs.insert(job.id)
        loadID = UUID()
        jobs[index].enabled = enabled
        let ok = await Self.succeeded(try? await connection.signedRequest(
            path: "api/cron/jobs/\(job.id)/\(enabled ? "resume" : "pause")", method: "POST",
            query: [URLQueryItem(name: "profile", value: expected.profile)], stored: server))
        guard isCurrent(expected, connection: connection) else { return false }
        pendingJobs.remove(job.id)
        if !ok, let index = jobs.firstIndex(where: { $0.id == job.id }) {
            jobs[index].enabled = previous
        }
        return ok
    }

    @discardableResult
    func runNow(_ job: ScheduledJob, expected: ProfileView.IdentityScope) async -> Bool {
        await trigger(job, expected: expected).isAccepted
    }

    /// Requests a run. Acceptance is only a claim; completion is read later
    /// from run history. A 409 means the scheduler already holds a claim.
    func trigger(_ job: ScheduledJob, expected: ProfileView.IdentityScope) async -> RoutineTriggerOutcome {
        if case .refused(let reason) = job.permits(.trigger) { return .refused(reason) }
        if pendingJobs.contains(job.id) { return .duplicate }
        guard let (connection, server) = mutationTarget(job, expected: expected, action: .trigger) else { return .stale }
        pendingJobs.insert(job.id)
        loadID = UUID()
        let reply = try? await connection.signedRequest(
            path: "api/cron/jobs/\(job.id)/trigger", method: "POST",
            query: [URLQueryItem(name: "profile", value: expected.profile)], stored: server)
        guard isCurrent(expected, connection: connection) else { return .stale }
        pendingJobs.remove(job.id)
        let outcome = RoutineTriggerOutcome.interpret(
            status: (reply?.1 as? HTTPURLResponse)?.statusCode, data: reply?.0)
        // The trigger can consume a one-shot or change its next run.
        if outcome.isAccepted || outcome == .alreadyRunning { await load(connection: connection) }
        return isCurrent(expected, connection: connection) ? outcome : .stale
    }

    @discardableResult
    func delete(_ job: ScheduledJob, expected: ProfileView.IdentityScope) async -> Bool {
        guard let (connection, server) = mutationTarget(job, expected: expected, action: .delete) else { return false }
        pendingJobs.insert(job.id)
        loadID = UUID()
        let ok = await Self.succeeded(try? await connection.signedRequest(
            path: "api/cron/jobs/\(job.id)", method: "DELETE",
            query: [URLQueryItem(name: "profile", value: expected.profile)], stored: server))
        guard isCurrent(expected, connection: connection) else { return false }
        pendingJobs.remove(job.id)
        if ok { jobs.removeAll { $0.id == job.id } }
        return ok
    }

    // MARK: Create, edit, delivery targets and run history

    private func executor(_ connection: HermesConnection, server: StoredHermesServer,
                          expected: ProfileView.IdentityScope) -> RoutineExecutor<ProfileView.IdentityScope> {
        RoutineExecutor(
            currentScope: { [weak self, weak connection] in
                guard let self, let connection, self.connection === connection else { return nil }
                let current = ProfileView.IdentityScope(connection)
                return expected.permitsWrite(loaded: self.scope, opened: current) ? current : nil
            },
            send: { request in
                let (data, response) = try await connection.signedRequest(
                    path: request.path, method: request.method, json: request.body,
                    query: [URLQueryItem(name: "profile", value: request.profile)], stored: server)
                return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
            })
    }

    /// Creates a routine. Without explicit activation it is created paused.
    /// Create is not idempotent on the host, so a second tap is suppressed.
    func create(_ draft: RoutineDraft, spec: RoutineScheduleSpec, activation: RoutineActivation,
                expected: ProfileView.IdentityScope) async -> RoutineWriteOutcome {
        guard let connection, let server = connection.server, isCurrent(expected, connection: connection) else { return .stale }
        guard gate.begin("create") else { return .duplicate }
        creating = true
        loadID = UUID()
        defer { gate.end("create"); creating = false }
        let plan = RoutineRequestPlan.create(draft, spec: spec, activation: activation, profile: expected.profile)
        let outcome = await executor(connection, server: server, expected: expected)
            .write(plan, captured: expected, activatesAtEnd: activation == .activate)
        if outcome != .stale, isCurrent(expected, connection: connection) { await load(connection: connection) }
        return isCurrent(expected, connection: connection) ? outcome : .stale
    }

    /// Edits a user routine. Only changed editor fields are sent; a paused
    /// routine stays paused unless activation was explicitly confirmed.
    func update(_ job: ScheduledJob, original: RoutineDraft, draft: RoutineDraft, spec: RoutineScheduleSpec,
                activation: RoutineActivation, expected: ProfileView.IdentityScope) async -> RoutineWriteOutcome {
        if case .refused(let reason) = job.permits(.edit) { return .refused(reason) }
        guard let record = jobs.first(where: { $0.id == job.id })?.record,
              RoutineWorkerIsolation.decide(.edit, for: record).isAllowed else {
            return .refused("This routine changed on the host. Reopen it before editing.")
        }
        if pendingJobs.contains(job.id) { return .duplicate }
        guard let (connection, server) = mutationTarget(job, expected: expected, action: .edit) else { return .stale }
        guard let plan = RoutineRequestPlan.update(record, original: original, draft: draft, spec: spec,
                                                   activation: activation, profile: expected.profile) else {
            return .refused("Hermes routines of this kind cannot be edited here.")
        }
        pendingJobs.insert(job.id)
        loadID = UUID()
        let outcome = await executor(connection, server: server, expected: expected)
            .write(plan, captured: expected,
                   activatesAtEnd: activation == .activate || (record.enabled && activation != .keepPaused))
        guard isCurrent(expected, connection: connection) else { return .stale }
        pendingJobs.remove(job.id)
        // Re-read and re-classify: the host may have changed effective fields.
        await load(connection: connection)
        return isCurrent(expected, connection: connection) ? outcome : .stale
    }

    /// Host-offered delivery destinations for the opened profile.
    func deliveryTargets(expected: ProfileView.IdentityScope) async -> [RoutineDeliveryTarget]? {
        guard let connection, let server = connection.server, isCurrent(expected, connection: connection),
              let (data, response) = try? await connection.signedRequest(
                path: "api/cron/delivery-targets",
                query: [URLQueryItem(name: "profile", value: expected.profile)], stored: server),
              isCurrent(expected, connection: connection),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return RoutineDeliveryTarget.parse(data)
    }

    /// Reconciled run history. Nil means unavailable, not "never ran".
    func runHistory(_ job: ScheduledJob, expected: ProfileView.IdentityScope, limit: Int = 50) async -> RoutineRunHistory? {
        guard job.isReal, let connection, let server = connection.server,
              isCurrent(expected, connection: connection),
              let (data, response) = try? await connection.signedRequest(
                path: "api/cron/jobs/\(job.id)/runs",
                query: [URLQueryItem(name: "profile", value: expected.profile),
                        URLQueryItem(name: "limit", value: String(max(1, min(limit, 100))))], stored: server),
              isCurrent(expected, connection: connection),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return RoutineRunHistory.parse(data)
    }

    private static func succeeded(_ result: (Data, URLResponse)?) async -> Bool {
        guard let code = (result?.1 as? HTTPURLResponse)?.statusCode else { return false }
        return (200..<300).contains(code)
    }
}
