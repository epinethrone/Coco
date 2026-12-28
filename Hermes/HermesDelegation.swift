import Foundation

/// One delegated child as the host reported it. Everything here comes
/// from a `subagent.*` frame or a `subagent.list` snapshot; nothing is
/// inferred from the parent turn ending, because the host lets a child
/// outlive the turn that started it.
struct DelegatedTask: Identifiable, Equatable {
    enum State: Equatable {
        case queued, running
        case completed, failed, timedOut, interrupted
        /// The phone lost sight of it (connection dropped, or the host's
        /// roster no longer lists it) before any terminal word arrived.
        case unknown

        var isTerminal: Bool {
            switch self {
            case .completed, .failed, .timedOut, .interrupted: return true
            case .queued, .running, .unknown: return false
            }
        }
        var isLive: Bool { self == .queued || self == .running }

        /// The host's own status words. Anything else says nothing.
        init?(host word: String?) {
            switch word?.lowercased() {
            case "queued": self = .queued
            case "running": self = .running
            case "completed": self = .completed
            case "failed", "error": self = .failed
            case "timeout": self = .timedOut
            case "interrupted": self = .interrupted
            default: return nil
            }
        }
    }

    let id: String
    var subagentID: String?
    var delegationID: String?
    var batch: Int
    var taskIndex: Int
    var taskCount: Int
    var parentID: String?
    var depth: Int
    var goal: String
    var model: String?
    var state: State
    var toolCount: Int?
    var lastTool: String?
    var summary: String?
    var duration: Double?
    var startedAt: Date
    /// The chat message the card sits under, and the activity entry of
    /// the turn that started it.
    var anchorMessage: UUID?
    var activity: UUID?
}

/// The delegated children of one conversation. A plain value so every
/// rule can be tested without a connection.
struct DelegationLedger: Equatable {
    private(set) var tasks: [DelegatedTask] = []
    private var batch = 0
    private var serial = 0

    var isEmpty: Bool { tasks.isEmpty }

    func tasks(under message: UUID) -> [DelegatedTask] {
        Self.ordered(tasks.filter { $0.anchorMessage == message })
    }

    func tasks(in activity: UUID) -> [DelegatedTask] {
        Self.ordered(tasks.filter { $0.activity == activity })
    }

    // MARK: Live frames

    mutating func apply(_ type: String, payload: [String: Any], now: Date = Date(),
                        anchor: UUID?, activity: UUID?) {
        guard type.hasPrefix("subagent.") else { return }
        let kind = String(type.dropFirst("subagent.".count))
        guard ["spawn_requested", "start", "progress", "thinking", "tool", "complete"].contains(kind) else { return }

        let index = Self.int(payload["task_index"]) ?? 0
        let subagentID = Self.text(payload["subagent_id"])
        let delegationID = Self.text(payload["delegation_id"])
        var at = find(subagentID: subagentID, delegationID: delegationID, index: index)

        if at == nil {
            // A task seen for the first time. A new batch starts when this
            // index is already taken in the current one or the host names
            // a different delegation: indexes only count within a batch.
            if startsNewBatch(index: index, delegationID: delegationID) { batch += 1 }
            serial += 1
            tasks.append(DelegatedTask(
                id: subagentID ?? "task-\(serial)", subagentID: subagentID, delegationID: delegationID,
                batch: batch, taskIndex: index, taskCount: max(1, Self.int(payload["task_count"]) ?? 1),
                parentID: Self.text(payload["parent_id"]), depth: max(0, Self.int(payload["depth"]) ?? 0),
                goal: Self.goal(payload["goal"]), model: Self.text(payload["model"]),
                state: .queued, toolCount: nil, lastTool: nil, summary: nil, duration: nil,
                startedAt: now, anchorMessage: anchor, activity: activity))
            at = tasks.count - 1
        }
        guard let i = at else { return }
        // A finished task stays as it ended.
        if tasks[i].state.isTerminal { return }

        if tasks[i].subagentID == nil, let subagentID { tasks[i].subagentID = subagentID }
        if tasks[i].delegationID == nil, let delegationID { tasks[i].delegationID = delegationID }
        if let count = Self.int(payload["tool_count"]), count >= 0 { tasks[i].toolCount = count }
        if let model = Self.text(payload["model"]) { tasks[i].model = model }

        switch kind {
        case "spawn_requested":
            break
        case "start", "progress", "thinking":
            tasks[i].state = .running
        case "tool":
            tasks[i].state = .running
            if let name = Self.text(payload["tool_name"]) { tasks[i].lastTool = name }
        case "complete":
            tasks[i].duration = Self.double(payload["duration_seconds"])
            tasks[i].summary = Self.summary(payload["summary"])
            // Only the host's own word ends a task; without one the outcome is unknown.
            tasks[i].state = DelegatedTask.State(host: payload["status"] as? String).flatMap { $0.isTerminal ? $0 : nil } ?? .unknown
        default:
            break
        }
    }

    /// After a reload the message identities change: a card whose message
    /// is gone moves under `target`, so a finished card is not lost.
    mutating func reanchor(keeping present: Set<UUID>, to target: UUID?) {
        guard let target else { return }
        for i in tasks.indices {
            if let anchor = tasks[i].anchorMessage, present.contains(anchor) { continue }
            tasks[i].anchorMessage = target
        }
    }

    // MARK: Losing sight of children

    /// The connection dropped: nothing live can be vouched for.
    mutating func connectionLost() {
        for i in tasks.indices where tasks[i].state.isLive { tasks[i].state = .unknown }
    }

    /// The host's roster for this session after an attach. A live child
    /// it lists is live; one it lists with a terminal word ends as that
    /// word; one we held as live that it no longer lists is unknown.
    /// Children we never saw are adopted under `anchor`.
    mutating func reconcile(roster: [[String: Any]], now: Date = Date(), anchor: UUID?) {
        var listed = Set<String>()
        for row in roster {
            guard let id = Self.text(row["subagent_id"]) else { continue }
            listed.insert(id)
            let host = DelegatedTask.State(host: row["status"] as? String)
            if let i = tasks.firstIndex(where: { $0.subagentID == id }) {
                if tasks[i].state.isTerminal { continue }
                if let host { tasks[i].state = host }
                else if tasks[i].state == .unknown { tasks[i].state = .running }
                if let count = Self.int(row["tool_count"]) { tasks[i].toolCount = count }
                if let tool = Self.text(row["last_tool"]) { tasks[i].lastTool = tool }
            } else {
                let started = HermesDate.parse(row["started_at"]) ?? now
                let rowDelegation = Self.text(row["delegation_id"])
                if startsNewBatch(index: -1, delegationID: rowDelegation) { batch += 1 }
                serial += 1
                tasks.append(DelegatedTask(
                    id: id, subagentID: id, delegationID: rowDelegation, batch: batch, taskIndex: tasks.count,
                    taskCount: 1, parentID: Self.text(row["parent_id"]), depth: max(0, Self.int(row["depth"]) ?? 0),
                    goal: Self.goal(row["goal"]), model: Self.text(row["model"]),
                    state: host ?? .running, toolCount: Self.int(row["tool_count"]),
                    lastTool: Self.text(row["last_tool"]), summary: nil, duration: nil,
                    startedAt: started, anchorMessage: anchor, activity: nil))
            }
        }
        for i in tasks.indices where tasks[i].state.isLive {
            guard let id = tasks[i].subagentID else { tasks[i].state = .unknown; continue }
            if !listed.contains(id) { tasks[i].state = .unknown }
        }
    }

    // MARK: Identity

    private func find(subagentID: String?, delegationID: String?, index: Int) -> Int? {
        if let subagentID { return tasks.firstIndex { $0.subagentID == subagentID } }
        // No id from the host: the delegation id plus the index inside
        // it, else the index inside the current batch. Never the index alone.
        if let delegationID {
            return tasks.lastIndex { $0.subagentID == nil && $0.delegationID == delegationID && $0.taskIndex == index }
        }
        return tasks.lastIndex { $0.subagentID == nil && $0.batch == batch && $0.taskIndex == index
            && !$0.state.isTerminal }
    }

    private func startsNewBatch(index: Int, delegationID: String?) -> Bool {
        let current = tasks.filter { $0.batch == batch }
        guard !current.isEmpty else { return false }
        if let delegationID, let known = current.compactMap(\.delegationID).first { return known != delegationID }
        return index >= 0 && current.contains { $0.taskIndex == index }
    }

    // MARK: Reading

    /// Batches in the order they began; inside a batch, parents before
    /// their children, otherwise by index.
    static func ordered(_ list: [DelegatedTask]) -> [DelegatedTask] {
        var result: [DelegatedTask] = []
        for number in Set(list.map(\.batch)).sorted() {
            let group = list.filter { $0.batch == number }.sorted { $0.taskIndex < $1.taskIndex }
            let ids = Set(group.compactMap(\.subagentID))
            var seen = Set<String>()
            func add(_ task: DelegatedTask) {
                guard seen.insert(task.id).inserted else { return }
                result.append(task)
                for child in group where child.parentID != nil && child.parentID == task.subagentID { add(child) }
            }
            for task in group where task.parentID == nil || !ids.contains(task.parentID ?? "") { add(task) }
            for task in group { add(task) }
        }
        return result
    }

    /// "2 subagents working · 14s", or how it ended.
    static func header(_ list: [DelegatedTask], now: Date = Date()) -> String {
        func plural(_ n: Int) -> String { n == 1 ? "1 subagent" : "\(n) subagents" }
        let live = list.filter { $0.state.isLive }
        if !live.isEmpty {
            let start = live.map(\.startedAt).min() ?? now
            let seconds = max(0, Int(now.timeIntervalSince(start) + 0.5))
            return seconds > 0 ? "\(plural(live.count)) working · \(seconds)s" : "\(plural(live.count)) working"
        }
        let failed = list.filter { $0.state == .failed }.count
        let timedOut = list.filter { $0.state == .timedOut }.count
        let interrupted = list.filter { $0.state == .interrupted }.count
        let unknown = list.filter { $0.state == .unknown }.count
        var parts: [String] = []
        if failed > 0 { parts.append("\(failed) failed") }
        if timedOut > 0 { parts.append("\(timedOut) timed out") }
        if interrupted > 0 { parts.append("\(interrupted) interrupted") }
        if unknown > 0 { parts.append("\(unknown) outcome unknown") }
        if parts.isEmpty { return "\(plural(list.count)) finished" }
        return "\(plural(list.count)) ended · " + parts.joined(separator: ", ")
    }

    /// The word for a row's state.
    static func word(_ state: DelegatedTask.State) -> String {
        switch state {
        case .queued: return "Waiting to start"
        case .running: return "Working"
        case .completed: return "Completed"
        case .failed: return "Failed"
        case .timedOut: return "Timed out"
        case .interrupted: return "Interrupted"
        case .unknown: return "Outcome unknown"
        }
    }

    /// A row's second line: only what the host said.
    static func subtitle(_ task: DelegatedTask) -> String? {
        switch task.state {
        case .queued: return nil
        case .running: return task.lastTool.map { "Using \($0)" }
        case .completed:
            if let summary = task.summary { return summary }
            return task.duration.map(HermesFormat.compactDuration)
        case .failed, .timedOut, .interrupted:
            let base = word(task.state)
            return task.duration.map { base + String(format: " · %.1fs", $0) } ?? base
        case .unknown: return "Lost contact before it reported an outcome"
        }
    }

    // MARK: Value helpers

    private static func text(_ value: Any?) -> String? {
        guard let s = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s
    }
    private static func int(_ value: Any?) -> Int? {
        if let n = value as? Int { return n }
        if let n = value as? NSNumber { return n.intValue }
        return nil
    }
    private static func double(_ value: Any?) -> Double? {
        if let n = value as? Double { return n }
        if let n = value as? NSNumber { return n.doubleValue }
        return nil
    }
    private static func goal(_ value: Any?) -> String {
        guard let s = text(value) else { return "Delegated task" }
        return s.count > 120 ? String(s.prefix(120)) + "…" : s
    }
    private static func summary(_ value: Any?) -> String? {
        guard let s = text(value)?.replacingOccurrences(of: "\n", with: " ") else { return nil }
        return s.count > 140 ? String(s.prefix(140)) + "…" : s
    }
}

/// The host's own notice that a background delegation finished. It is
/// recognised only by the structured `display_kind` the host stamps on
/// the row (or on `message.start`), never by what the text says. The
/// text is the model-facing report: it is kept whole for the details
/// disclosure and is never shown as something he wrote.
struct DelegationCompletion: Equatable, Codable {
    static let displayKind = "async_delegation_complete"
    static let fallbackTitle = "Background delegation finished"

    var title: String
    var report: String
    var delegationID: String? = nil
    var taskCount: Int? = nil
    var completedCount: Int? = nil
    var failedCount: Int? = nil
    var duration: Double? = nil
    /// Set for a finished background process rather than a delegation.
    /// `exitCode` is how the process ended, not whether what it ran
    /// (a test suite, a build) succeeded: that is in the output.
    var process: Bool? = nil
    var exitCode: Int? = nil

    /// Display kinds the host stamps on rows it wrote for itself. None of
    /// them is something he typed, so none becomes his bubble.
    static let processKind = "process_complete"
    static let machineryKinds: Set<String> = ["internal_notification", "auto_continue", "model_switch"]

    /// A transcript row, or nil when it is anything else.
    static func from(row: [String: Any]) -> DelegationCompletion? {
        let kind = row["display_kind"] as? String
        guard kind == displayKind || kind == processKind else { return nil }
        let meta = row["display_metadata"] as? [String: Any] ?? [:]
        var report = ""
        for key in ["text", "content"] {
            if let text = row[key] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { report = text; break }
            if let parts = row[key] as? [[String: Any]] {
                report = parts.compactMap { ($0["type"] as? String) == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
                if !report.isEmpty { break }
            }
        }
        if kind == processKind { return process(title: meta["display_text"] as? String, text: report) }
        return make(title: meta["display_text"] as? String, report: report, meta: meta)
    }

    /// A finished background process. The host's title names the command;
    /// only the outcome word is kept, so a command line (which can carry
    /// tokens or paths) never becomes the status. The output stays behind
    /// the disclosure, minus the command and the gateway's own wrapper.
    static func process(title: String?, text: String) -> DelegationCompletion {
        let head = (title ?? "").split(separator: ":", maxSplits: 1).first.map(String.init) ?? ""
        let cleaned = head.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        let code = text.range(of: #"exit code (-?\d+)"#, options: .regularExpression)
            .flatMap { Int(text[$0].dropFirst("exit code ".count)) }
        var report = text
        if let marker = text.range(of: "\nOutput:") {
            report = String(text[marker.upperBound...])
        } else { report = "" }
        report = report.trimmingCharacters(in: .whitespacesAndNewlines)
        if report.hasSuffix("]") { report.removeLast() }
        if let footer = report.range(of: "[INTERNAL NOTIFICATION") { report = String(report[..<footer.lowerBound]) }
        report = String(report.trimmingCharacters(in: .whitespacesAndNewlines).suffix(4000))
        return DelegationCompletion(
            title: cleaned.lowercased().hasPrefix("background process") ? cleaned : "Background process finished",
            report: report, process: true, exitCode: code)
    }

    /// The `message.start` frame of the turn the host opens for it.
    static func from(start payload: [String: Any]) -> DelegationCompletion? {
        let kind = payload["display_kind"] as? String
        let meta = payload["display_metadata"] as? [String: Any] ?? [:]
        if kind == processKind {
            return process(title: (payload["display_text"] as? String) ?? (meta["display_text"] as? String),
                           text: payload["text"] as? String ?? "")
        }
        guard kind == displayKind else { return nil }
        return make(title: (payload["display_text"] as? String) ?? (meta["display_text"] as? String),
                    report: payload["text"] as? String ?? "", meta: meta)
    }

    private static func make(title: String?, report: String, meta: [String: Any]) -> DelegationCompletion {
        func count(_ v: Any?) -> Int? {
            guard let n = (v as? NSNumber)?.doubleValue, n.isFinite, n >= 0, n.rounded() == n else { return nil }
            return Int(min(n, 999))
        }
        let cleaned = (title ?? "").split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        let id = (meta["delegation_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let seconds = (meta["duration_seconds"] as? NSNumber)?.doubleValue
        return DelegationCompletion(
            title: cleaned.isEmpty ? fallbackTitle : cleaned,
            report: report.trimmingCharacters(in: .whitespacesAndNewlines),
            delegationID: (id?.isEmpty ?? true) ? nil : id,
            taskCount: count(meta["task_count"]), completedCount: count(meta["completed_count"]),
            failedCount: count(meta["failed_count"]),
            duration: (seconds?.isFinite ?? false) && seconds! >= 0 ? seconds : nil)
    }

    /// "2 tasks · 1 failed · 12s", only from what the host sent.
    var summary: String? {
        if process == true { return exitCode.map { "Exited with code \($0)" } }
        var parts: [String] = []
        if let n = taskCount { parts.append(n == 1 ? "1 task" : "\(n) tasks") }
        if let f = failedCount, f > 0 { parts.append("\(f) failed") }
        if let d = duration { parts.append(HermesFormat.compactDuration(d)) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

extension DelegationLedger {
    /// True when the sub-agent cards already show this delegation, so
    /// the notice does not repeat its counts.
    func shows(delegation id: String?) -> Bool {
        guard let id else { return false }
        return tasks.contains { $0.delegationID == id }
    }
}
