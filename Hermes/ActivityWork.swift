import Foundation

/// Durable facts about work, independent of the transcript and its reveal clock.
/// The enclosing entry's conversation ID scopes this record to server/profile/chat.
struct ActivityWork: Codable, Equatable {
    struct Execution: Codable, Equatable {
        let authority: Int
        let generation: Int
        let admission: String?

        func matches(_ other: Self) -> Bool {
            authority == other.authority && generation == other.generation
                && (admission == nil || other.admission == nil || admission == other.admission)
        }
    }

    enum Phase: String, Codable {
        case submitted, running, paused, complete, failed, interrupted, unknown
        var open: Bool { self == .submitted || self == .running || self == .paused }
        var confirmedEnd: Bool { self == .complete || self == .failed || self == .interrupted }
    }

    enum Verdict: String, Codable { case succeeded, failed, unknown }
    enum ChildState: String, Codable { case requested, running, completed, failed, interrupted, paused, unknown, timedOut }
    enum ProcessState: String, Codable { case launched, running, exited, failed, interrupted, unknown }

    enum OperationKind: String, Codable {
        case command, reading, editing, search, lookup, records, skill, memory, delegation, connected, other
    }

    enum IconKind: String, Codable { case web, mail, reminder, routine, artifact, message }

    enum TitleState: String, Codable, Equatable, Sendable {
        case awaitingIdentity, published, revisedBySteering, corrected
    }

    enum TitleOrigin: String, Codable, Equatable, Sendable {
        case hostIntent, agentPlan, semanticWriter, clientDerived, restoredHistory
    }

    struct TitleRevision: Codable, Equatable, Sendable {
        var at: Date
        var from: String?
        var to: String
        var origin: TitleOrigin
        var cause: String
    }

    struct SteeringRevision: Codable, Equatable, Sendable {
        var at: Date
        var previousObjective: String
        var instruction: String
        var revisedTitle: String?
    }

    struct HostIntentPayload: Equatable, Sendable {
        var workID: String?
        /// Contract 1 only. Contract 2 moved the agent's internal turn id to
        /// `agentTurnID`, which never equals `message.start`'s `turn_id`, so
        /// it is never used to match a record (the envelope execution is).
        var turnID: String?
        var title: String
        var plan: [PlanItem]?
        var planRevision: Int?
        var phase: String?
        var source: String?
        /// Contract 2 (coco-work-intent README). All optional so a contract 1
        /// frame parses exactly as before.
        var contract: Int? = nil
        var stage: String? = nil
        var agentTurnID: String? = nil
        /// The agent's own claim: "done", "partial" or "failed". Never
        /// stronger than the host's `message.complete`.
        var outcome: String? = nil
        var result: String? = nil
        var summary: String? = nil
        var toolsUsed: Int? = nil
        var toolsFailed: Int? = nil
        var chatOnly: Bool = false
    }

    struct PendingHostIntent {
        var intent: HostIntentPayload
        var sequence: Int?
        var epoch: String?
        var execution: Execution?
        var receivedAt: Date = Date()
    }

    static func isHostIntentEvent(_ type: String) -> Bool {
        type.hasPrefix("plugin.") && type.hasSuffix(".work.intent")
    }

    static func sanitizeHostIntentTitle(_ raw: String?) -> String? {
        guard var text = ActivityText.sanitize(raw, limit: 80) else { return nil }
        while let last = text.last, ".!?:;".contains(last) { text.removeLast() }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 3 else { return nil }
        return text
    }

    static func parseHostIntent(_ payload: [String: Any]) -> HostIntentPayload? {
        guard let title = sanitizeHostIntentTitle(payload["title"] as? String) else { return nil }
        let turnID = (payload["turn_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let workID = (payload["work_id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? turnID
        let planRevision = payload["plan_revision"] as? Int
        let phase = ActivityText.sanitize(payload["phase"] as? String, limit: 120)
        let source = payload["source"] as? String
        var planItems: [PlanItem]? = nil
        if let rawPlan = payload["plan"] as? [[String: Any]] {
            let mapped: [PlanItem] = rawPlan.prefix(50).compactMap { item in
                let text = (item["text"] as? String) ?? (item["content"] as? String) ?? (item["activeForm"] as? String)
                guard let clean = ActivityText.sanitize(text, limit: 140) else { return nil }
                let rawStatus = (item["status"] as? String ?? "pending").lowercased()
                let status: String
                switch rawStatus {
                case "in_progress", "in-progress", "active", "running": status = "in_progress"
                case "completed", "complete", "done": status = "completed"
                case "cancelled", "canceled", "skipped": status = "cancelled"
                default: status = "pending"
                }
                return PlanItem(content: clean, status: status)
            }
            if !mapped.isEmpty { planItems = mapped }
        }
        var parsed = HostIntentPayload(workID: workID, turnID: turnID, title: title,
                                       plan: planItems, planRevision: planRevision,
                                       phase: phase, source: source)
        parsed.contract = (payload["contract"] as? NSNumber)?.intValue
        if let stage = (payload["stage"] as? String)?.lowercased(), ["started", "progress", "ended"].contains(stage) {
            parsed.stage = stage
        }
        parsed.agentTurnID = (payload["agent_turn_id"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(200)) }
        if let outcome = (payload["outcome"] as? String)?.lowercased(), ["done", "partial", "failed"].contains(outcome) {
            parsed.outcome = outcome
        }
        parsed.result = CocoCopy.agentLine(payload["result"] as? String, limit: 120)
        parsed.summary = CocoCopy.agentParagraph(payload["summary"] as? String, limit: 320)
        func count(_ raw: Any?) -> Int? {
            guard let number = raw as? NSNumber, number.doubleValue.isFinite, number.doubleValue >= 0 else { return nil }
            return min(number.intValue, 10_000)
        }
        parsed.toolsUsed = count(payload["tools_used"])
        parsed.toolsFailed = count(payload["tools_failed"])
        parsed.chatOnly = payload["chat_only"] as? Bool == true
        return parsed
    }

    /// The agent's tool, possibly wrapped in the v1.1.1 `tool_call` bridge.
    static func isWorkIntentTool(name: String, args: [String: Any]?) -> Bool {
        if name == "declare_work_intent" || name.hasSuffix(":declare_work_intent") { return true }
        guard name == "tool_call", let args else { return false }
        if let calls = args["calls"] as? [[String: Any]], !calls.isEmpty {
            return calls.allSatisfy { ($0["name"] as? String).map { isWorkIntentTool(name: $0, args: nil) } == true }
        }
        if let inner = (args["name"] ?? args["tool"]) as? String { return isWorkIntentTool(name: inner, args: nil) }
        return false
    }

    /// Known tool identity, never an inferred accomplishment from task prose.
    /// The current Hermes bridge uses calls:[{name, arguments}]; older hosts
    /// send name/tool and arguments directly. A mixed batch is deliberately
    /// not interpreted as one successful specialized operation.
    static func iconKind(name: String, args: [String: Any]?) -> IconKind? {
        var tool = name.lowercased()
        var parameters = args
        if tool == "tool_call" {
            if let raw = args?["calls"] {
                guard let calls = raw as? [[String: Any]], calls.count == 1,
                      let inner = calls[0]["name"] as? String else { return nil }
                tool = inner.lowercased()
                parameters = iconArguments(calls[0]["arguments"])
            } else {
                guard let inner = (args?["name"] ?? args?["tool"]) as? String else { return nil }
                tool = inner.lowercased()
                parameters = iconArguments(args?["arguments"]) ?? args
            }
        }
        if ["web_search", "web_extract", "web_fetch", "browser_navigate",
            "browser_search", "browser_fetch"].contains(tool) { return .web }

        // These are exact registered file tool names from the pinned Hermes
        // host, not arbitrary tools whose names contain "write" or "patch".
        // A separate receipt check is required before displaying artwork.
        if ["write_file", "patch"].contains(tool) { return .artifact }
        // Some older/opt-in hosts can surface send_message. The current
        // pinned host does not register it as an agent-callable tool.
        if tool == "send_message", parameters?["action"] == nil || parameters?["action"] as? String == "send" {
            return .message
        }

        // Match the explicit provider and send verb; reading mail, drafting,
        // generic MCP tools and labels mentioning email are not sent mail.
        let parts = tool.components(separatedBy: "__")
        if parts.count == 3, ["mcp", "connectors"].contains(parts[0]),
           ["gmail", "outlook", "outlook_email", "icloud_mail"].contains(parts[1]),
           ["send_email", "send_message", "send_draft",
            "gmail_send_email", "gmail_send_message", "gmail_send_draft",
            "outlook_send_email", "outlook_send_message", "outlook_send_draft",
            "mail_send", "mail_send_email", "mail_send_message", "mail_send_draft"].contains(parts[2]) {
            return .mail
        }

        guard ["cronjob_manage", "cronjob", "cron_job", "cron"].contains(tool),
              parameters?["action"] as? String == "create" else { return nil }
        let kind: IconKind?
        if let schedule = parameters?["schedule"] as? [String: Any] {
            switch schedule["kind"] as? String {
            case "once": kind = .reminder
            case "interval", "cron", "calendar": kind = .routine
            default: kind = nil
            }
        } else if let raw = parameters?["schedule"] as? String {
            // Actual cronjob_manage schema: duration / cron / natural repeat,
            // "in <duration>" and ISO timestamp. Do not guess from the prompt.
            let schedule = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let duration = #"[0-9]+(?:\.[0-9]+)?\s*(?:s|m|h|d|seconds?|minutes?|hours?|days?)"#
            if schedule.range(of: "^in\\s+" + duration + "$", options: .regularExpression) != nil
                || schedule.range(of: #"^\d{4}-\d{2}-\d{2}[t ]\d{2}:\d{2}"#, options: .regularExpression) != nil {
                kind = .reminder
            } else if schedule.hasPrefix("every ") || schedule.hasPrefix("weekdays ")
                || schedule.hasPrefix("weekends ")
                || schedule.range(of: "^" + duration + "$", options: .regularExpression) != nil
                || (schedule.split(whereSeparator: \.isWhitespace).count == 5
                    && schedule.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "0123456789*,-/ ").contains($0) })) {
                kind = .routine
            } else {
                kind = nil
            }
        } else {
            kind = nil
        }
        // A recurring expression with an explicit one-run limit is a reminder.
        if kind != nil, parameters?["repeat"] as? Int == 1 { return .reminder }
        return kind
    }

    private static func iconArguments(_ raw: Any?) -> [String: Any]? {
        if let dictionary = raw as? [String: Any] { return dictionary }
        guard let text = raw as? String, text.utf8.count <= 65_536 else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
    }

    struct Operation: Equatable {
        let kind: OperationKind
        let label: String
        let specific: Bool
        /// Topical words extracted from THIS operation's own arguments (a
        /// file name, a search pattern, a query) — the only evidence that
        /// can ground a narrated description of the operation. Empty when
        /// the operation carries no object of its own: a bare wait or an
        /// unrecognized command is described deterministically or not at
        /// all, never from the overall task's vocabulary.
        var evidence: [String] = []
        /// True only for the plan bookkeeping operation itself
        /// (todo_list): its record is kept, but it is not work the
        /// user did or asked to see as a step.
        var planning: Bool = false
        /// True for the agent's own machinery: discovering tools,
        /// loading its instructions, recording its plan. The call
        /// stays in the record, but it is not evidence that this
        /// execution did work.
        var housekeeping: Bool = false
        var iconKind: IconKind? = nil
        /// True for a status check of work that already exists: polling,
        /// reading the log of, or waiting on a background process, or a
        /// shell line made only of process-status programs. The call is a
        /// step of its record, but it is not work of its own: a follow-up
        /// question that only checked on running work does not earn an
        /// Activity entry.
        var inspection: Bool = false
        /// The operation's own primary argument (a command line, a path, a
        /// pattern, a query), bounded and redacted, for the step detail on
        /// this device only. Never sent anywhere; never a title.
        var invocation: String? = nil
        /// Where it ran or looked (a working directory, a search folder).
        var location: String? = nil
    }

    /// One item of the agent's own stated plan, as the host's todo_list
    /// tool reports it. Plan state is intent, never accomplishment: it
    /// may name the current phase, and it is never counted as done work.
    struct PlanItem: Codable, Equatable {
        var content: String
        var status: String
    }

    /// The one plan parser for both wire shapes that carry the agent's
    /// plan: a todo_list result's todos and a todo.updated event's
    /// todos. Both reduce into the same record plan, so the two can
    /// never disagree about what the plan is.
    static func plan(fromTodos todos: [[String: Any]]) -> [PlanItem] {
        todos.prefix(50).compactMap { item in
            guard let raw = (item["content"] as? String) ?? (item["activeForm"] as? String),
                  !raw.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            return PlanItem(content: String(raw.prefix(120)),
                            status: item["status"] as? String ?? "pending")
        }
    }

    /// A plan update that arrived before its work record existed,
    /// retained by the store until the record for the same execution
    /// (or the same legacy turn) appears. It is keyed to that
    /// execution only: a plan is never carried into an unrelated one.
    struct PendingPlan {
        var plan: [PlanItem]
        var sequence: Int?
        var execution: Execution?
        var turn: String?
        /// When this update arrived. Pending plans expire: one whose
        /// record never appears is stale live evidence, not a fact to
        /// hold forever (see PresenceStore's pending-plan bounds).
        var receivedAt: Date = Date()
    }

    struct Result: Codable, Equatable {
        var verdict: Verdict
        var exitCode: Int?
        var processID: String?
        var returnedMatches: Int? = nil
        var plan: [PlanItem]? = nil
        var durationSeconds: Double? = nil
        /// Optional receipt-derived artwork; old records without this
        /// evidence deliberately keep the generic fallback. No paths,
        /// contents, recipients or message IDs are stored here.
        var confirmedArtwork: IconKind? = nil
        /// The host's own one-line summary of the result, when it sent one.
        var hostSummary: String? = nil
        /// A bounded, redacted excerpt of what the operation returned
        /// (`StepEvidence.excerptLimit`), kept on this device for the step
        /// detail and the on-device writer only.
        var excerpt: String? = nil
        /// Non-empty lines in the operation's output, when it had any.
        var outputLines: Int? = nil
        /// Older versions could persist raw receipt payloads. Only evidence
        /// produced by the reviewed decoder may survive history restoration.
        static let currentEvidenceFormatVersion = 1
        var evidenceFormatVersion: Int? = nil

        var summary: String {
            switch verdict {
            case .succeeded: return processID == nil ? "Completed" : "Background task launched"
            case .failed: return exitCode.flatMap { $0 == 0 ? nil : "Exited with code \($0)" } ?? "Failed"
            case .unknown: return "Outcome unconfirmed"
            }
        }

        static func decode(_ payload: [String: Any], legacyCompletion: Bool = false) -> Self {
            let raw = payload["result"]
            var object = raw as? [String: Any]
            if object == nil, let text = raw as? String, text.utf8.count <= 65_536 {
                object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
            }
            let code = object?["exit_code"] as? Int
            let explicit = payload["is_error"] as? Bool
            let status = (payload["status"] as? String)?.lowercased()
            // A successful transport/outer wrapper is not proof that the
            // operation inside it succeeded. Explicit failure wins.
            let name = payload["name"] as? String ?? ""
            let response = object?["response"] as? [String: Any]
            func hasError(_ value: Any?) -> Bool {
                value is String || value is [String: Any]
            }
            let batch = name == "tool_call" ? object?["results"] as? [[String: Any]] : nil
            let batchFailed = batch?.contains { hasError($0["error"]) } == true
                || (name == "tool_call" && (object?["error_count"] as? Int ?? 0) > 0)
            let batchSucceeded = name == "tool_call" && batch?.isEmpty == false
                && object?["success_count"] as? Int == batch?.count
                && object?["total_count"] as? Int == batch?.count
                && object?["error_count"] as? Int == 0
                && batch?.allSatisfy { $0["response"] != nil && !hasError($0["error"]) } == true
            let verdict: Verdict
            if explicit == true || hasError(payload["error"]) || payload["ok"] as? Bool == false
                || status == "error" || status == "failed" || object?["success"] as? Bool == false
                || hasError(object?["error"]) || object?["user_summary"] is String || (code ?? 0) != 0
                || response?["isError"] as? Bool == true || response?["success"] as? Bool == false
                || hasError(response?["error"]) || batchFailed {
                verdict = .failed
            } else if explicit == false || code == 0 || payload["ok"] as? Bool == true
                || object?["success"] as? Bool == true || batchSucceeded {
                verdict = .succeeded
            } else if legacyCompletion && raw == nil && status == nil {
                // The old dialect sent a bare exact-ID completion for success.
                verdict = .succeeded
            } else { verdict = .unknown }
            let process = (object?["session_id"] ?? object?["process_id"]) as? String
            // The host reports a search's yield either as a matches array
            // or as a total_count beside the matches text; read both.
            let matches = name == "search_files"
                ? ((object?["matches"] as? [Any])?.count ?? object?["total_count"] as? Int)
                : nil
            // A todo_list result carries the agent's plan as structured
            // data; keep it verbatim (bounded) so the record can show
            // the current phase without any inference.
            let plan: [PlanItem]? = name == "todo_list"
                ? (object?["todos"] as? [[String: Any]]).map { ActivityWork.plan(fromTodos: $0) }
                : nil
            let duration = (payload["duration_s"] as? Double).flatMap {
                $0.isFinite && $0 >= 0 && $0 <= 86_400 ? $0 : nil
            }
            // The pinned host's file result schema separates a verified write
            // from a success-shaped patch no-op. Likewise outbound send can
            // return success with skipped=true for duplicate cron delivery.
            // Never use a generic successful envelope as a mutation/delivery
            // receipt. Unrecognized or wrapped results stay generic.
            let artwork: IconKind?
            if verdict != .succeeded || object?["no_change"] as? Bool == true
                || object?["skipped"] as? Bool == true {
                artwork = nil
            } else if name == "write_file", object?["verified"] as? Bool == true,
                      let bytes = object?["bytes_written"] as? Int, bytes >= 0 {
                artwork = .artifact
            } else if name == "patch", object?["success"] as? Bool == true,
                      ["files_created", "files_modified"].contains(where: {
                          (object?[$0] as? [String])?.contains(where: { !$0.isEmpty }) == true
                      }) {
                artwork = .artifact
            } else if name == "send_message", object?["success"] as? Bool == true,
                      object?["media_delivered"] as? Bool == true
                      || (object?["message_id"] as? String)?.isEmpty == false
                      || (object?["message_id"] as? Int).map({ $0 > 0 }) == true {
                artwork = .message
            } else {
                artwork = nil
            }
            let output = StepEvidence.output(name: name, object: object, raw: raw, payload: payload)
            return Self(verdict: verdict, exitCode: code,
                        processID: name == "terminal" ? process : nil,
                        returnedMatches: matches, plan: plan, durationSeconds: duration,
                        confirmedArtwork: artwork,
                        hostSummary: StepEvidence.isReceiptOnly(name) ? nil : (payload["summary"] as? String).flatMap { ActivityRedaction.text($0, limit: 160) },
                        excerpt: StepEvidence.digest(name: name, object: object, output: output, exitCode: code),
                        outputLines: output.map { text in text.split(whereSeparator: \.isNewline).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.count },
                        evidenceFormatVersion: Self.currentEvidenceFormatVersion)
        }
    }

    struct Call: Codable, Equatable {
        var row = UUID()
        let id: String
        var title: String
        var operationKind: OperationKind? = nil
        var iconKind: IconKind? = nil
        var specific = false
        var evidence: [String] = []
        var narrated: String? = nil
        /// A retrospective description the on-device writer produced after
        /// the call finished, fenced to this call's confirmed outcome. The
        /// immediate structured description stands until and unless this
        /// lands; it never touches any other call.
        var enriched: String? = nil
        /// True for the plan bookkeeping call (todo_list). The call
        /// stays in the record; presentation (steps, summaries, the
        /// live line) skips it. Optional so older records decode.
        var planning: Bool? = nil
        /// True for the agent's internal machinery (tool discovery,
        /// skill loads, plan recording). The call is kept for
        /// tracking, but it is not evidence of work. Optional so
        /// older records decode.
        var housekeeping: Bool? = nil
        var started = false
        var startSequence: Int?
        var result: Result?
        var completionSequence: Int?
        var wireVerdict = false
        /// See `Operation.inspection`. Optional so older records decode.
        var inspection: Bool? = nil
        /// See `Operation.invocation` and `Operation.location`.
        var invocation: String? = nil
        var location: String? = nil
        /// The on-device writer's copy for this finished step, fenced to
        /// its completion. Optional so older records decode.
        var stepCopy: StepCopy? = nil
    }

    enum Action {
        case start
        case callStarted(String, String, operation: Operation? = nil)
        case callFinished(String, String, Result, wire: Bool, operation: Operation? = nil)
        case ending(Phase, userRow: String?)
        case idle
        case disconnected
        case child(String, ChildState)
        case process(String, ProcessState)
        case planUpdated([PlanItem])
        /// An internal continuation turn (a delegated child's
        /// completion callback, a background process's exit report)
        /// was resolved to this record. Its execution joins the
        /// record's identity so later frames of the wake reduce
        /// here, and a recorded end is no longer final while the
        /// wake runs.
        case continuing(Execution?)
    }

    var execution: Execution?
    var admission: String?
    var submission: String?
    var legacyTurn: String?
    var userRow: String?
    var intent: String?
    /// The established task title. Set once, by the on-device writer when it
    /// can run and the deterministic phrase is not enough, or by the
    /// deterministic derivation when it cannot. It survives continuations
    /// and background callbacks; a different execution never inherits it.
    var taskTitle: String? = nil
    /// Explicit title lifecycle state, provenance, lock, and revision audit trail.
    /// All optional so existing persisted records decode cleanly.
    var titleState: TitleState? = nil
    var titleOrigin: TitleOrigin? = nil
    var titleLocked: Bool? = nil
    var titleRevisions: [TitleRevision]? = nil
    /// Explicit mid-turn steering revisions from the user.
    var steeringRevisions: [SteeringRevision]? = nil
    /// Live phase text declared by the host work.intent plugin.
    var hostPhase: String? = nil
    var hostIntentWorkID: String? = nil
    var hostPlanRevision: Int? = nil
    /// Contract 2 words the agent wrote for this turn (coco-work-intent):
    /// a one-line past-tense result, a short first-person summary and its
    /// own outcome claim. Claims, never proof: the host's message.complete
    /// and the recorded steps decide how the entry ends. Optional so older
    /// records decode.
    var agentResult: String? = nil
    var agentSummary: String? = nil
    var agentOutcome: String? = nil
    var agentToolsUsed: Int? = nil
    var agentToolsFailed: Int? = nil
    /// The plugin's `chat_only`: the agent declared work but ran no real
    /// tool. Such a turn is a conversation, not an Activity entry.
    var agentChatOnly: Bool? = nil
    var hostIntentStage: String? = nil
    /// When this record first appeared in the Activity list with a real
    /// title. From then on the title is never replaced (publish once);
    /// before it, nobody has seen a title, so a better one may still land.
    var titleShownAt: Date? = nil
    /// The goal of the conversation's earlier work, for a follow-up whose
    /// own words name no goal ("the issue persists"). Context, not a guess
    /// about a new task: a request with its own goal never uses it.
    var contextTitle: String? = nil
    var narratedTitle: String? = nil
    /// Execution identities of internal continuation turns bound to
    /// this task: the wake a delegated child's completion or a
    /// background process's exit opens on the host. Persisted so the
    /// binding survives parking and cold restore; a late frame of a
    /// bound continuation still finds its parent and never opens a
    /// second entry. Optional so older records decode.
    var continuations: [Execution]? = nil
    /// The host's structured display kind when this record carries a
    /// completion the host reported itself (a finished delegation or
    /// background process). Optional so older records decode.
    var completionKind: String? = nil
    /// That completion's bounded report, for the detail disclosure.
    /// Parsed from the host's card, which strips the command line
    /// and the gateway's wrapper; never raw command text. Optional
    /// so older records decode.
    var completionReport: String? = nil
    /// Child and process ids whose completion the host has already
    /// reported into this record through a bound continuation. One
    /// wake per completion: an id listed here is no longer a
    /// candidate for a later binding. Optional so older records
    /// decode.
    var consumedCompletions: [String]? = nil
    /// The agent's latest stated plan for this task, when its todo_list
    /// tool reported one. Optional so records that predate it decode.
    var plan: [PlanItem]? = nil
    /// The wire sequence of the newest plan snapshot applied, from
    /// either source (todo_list result or todo.updated event). An
    /// older snapshot never overwrites a newer one. Optional so
    /// records that predate it decode.
    var planSequence: Int? = nil
    /// The authority epoch the newest plan snapshot arrived under.
    /// Wire sequences are only comparable within one epoch: a new
    /// epoch restarts ordering instead of being judged stale by the
    /// old epoch's numbers. Optional so older records decode.
    var planAuthority: Int? = nil
    /// True when an empty plan update cleared the live phase while
    /// the retained plan itself stays on the record. Optional so
    /// records that predate it decode.
    var planPhaseCleared: Bool? = nil
    /// The plan item the agent says it is on: the live phase. Stated,
    /// not verified — execution evidence elsewhere in the record is
    /// what actually happened.
    var currentPhase: String? {
        guard planPhaseCleared != true else { return nil }
        // Deterministic selection, in the agent's own plan order:
        // the FIRST in-progress item wins (when the host marks
        // several, the earliest unfinished objective). If nothing is
        // in progress, the FIRST pending item is the current
        // objective: the genuine host capture (checkpoint 4, Task 1)
        // showed the agent's opening snapshot is all-pending — it
        // only marks items at transitions — so without this fallback
        // the first stretch of a genuine plan had no phase at all and
        // the pill fell back to tool labels. This is presentation
        // only: the item's status is never rewritten to in_progress,
        // and a planned objective is never an accomplishment.
        // Completed and cancelled items are ignored; when every item
        // is settled there is no phase.
        if let active = plan?.first(where: { $0.status == "in_progress" }) { return active.content }
        return plan?.first { $0.status == "pending" }?.content
    }

    /// The plan rows the detail shows. While the work is open that is the
    /// whole plan. Once it has ended the recorded steps tell what was done,
    /// so only what the agent did not tick off stays: an item it dropped
    /// (with its reason) or left open must not vanish with the ending.
    var detailPlan: [PlanItem] {
        let items = plan ?? []
        guard !phase.open else { return items }
        return items.filter { !["completed", "done"].contains($0.status.lowercased()) }
    }

    /// The phase as the live status line may show it. A stopped,
    /// paused, completed, failed or otherwise settled execution has
    /// no live phase, however its retained plan reads: the record
    /// keeps currentPhase for inspection, but nothing live may be
    /// masked by — or presented as — an active phase that is over.
    var livePhase: String? {
        guard phase == .running || phase == .submitted else { return nil }
        if let hostPhase = ActivityText.sanitize(hostPhase, limit: 120) { return hostPhase }
        return currentPhase
    }

    var isTitleLocked: Bool {
        titleLocked == true || titleOrigin == .hostIntent
    }

    /// Applies an authoritative host work.intent frame. Locks the title to the
    /// host-declared identity, updates live phase, and routes any attached plan
    /// monotonically through the single plan reducer.
    mutating func applyHostIntent(_ intent: HostIntentPayload, sequence: Int? = nil,
                                  epoch: String? = nil, eventAuthority: Int? = nil,
                                  now: Date = Date()) {
        if let sequence, sequence > 0, let epoch, replayEpoch == nil || replayEpoch == epoch {
            replayEpoch = epoch
            replayFrom = min(replayFrom ?? sequence - 1, sequence - 1)
        }
        let cleanTitle = Self.sanitizeHostIntentTitle(intent.title) ?? intent.title
        let duplicateWork = hostIntentWorkID != nil && hostIntentWorkID == intent.workID && taskTitle == cleanTitle
        // The agent's title is the turn's goal and is fixed for the turn: the
        // first valid one wins. It replaces a client-derived title only while
        // nobody has seen that one; a title is published once. Only explicit
        // steering revises a visible title. This decides the title alone: the
        // same frame's phase, result and summary are always applied below.
        let steering = titleState == .revisedBySteering
        let acceptable = !WorkNarration.isConversational(cleanTitle)
        let mayTitle = acceptable && !duplicateWork
            && (steering || (titleOrigin != .hostIntent && titleShownAt == nil))
        if mayTitle {
            let previous = taskTitle
            let nextState: TitleState
            if steering {
                nextState = .revisedBySteering
            } else if previous != nil && previous != cleanTitle && titleOrigin == .clientDerived {
                nextState = .corrected
            } else {
                nextState = .published
            }
            if previous != cleanTitle {
                var history = titleRevisions ?? []
                history.append(TitleRevision(at: now, from: previous, to: cleanTitle,
                                             origin: .hostIntent,
                                             cause: nextState == .corrected ? "host_intent_correction" : "host_intent"))
                if history.count > 12 { history.removeFirst(history.count - 12) }
                titleRevisions = history
            }
            taskTitle = cleanTitle
            titleOrigin = .hostIntent
            titleState = nextState
            titleLocked = true
            if let workID = intent.workID { hostIntentWorkID = workID }
            if let turnID = intent.turnID, legacyTurn == nil { legacyTurn = turnID }
        } else if hostIntentWorkID == nil, let workID = intent.workID, titleOrigin == .hostIntent {
            hostIntentWorkID = workID
        }
        // Contract 2: the agent's own words about how the work went. Kept
        // on the record as claims; presentation qualifies them by the
        // host's ending and the recorded steps.
        if let stage = intent.stage { hostIntentStage = stage }
        if let outcome = intent.outcome { agentOutcome = outcome }
        if let result = intent.result { agentResult = result }
        if let summary = intent.summary { agentSummary = summary }
        if let used = intent.toolsUsed { agentToolsUsed = used }
        if let failed = intent.toolsFailed { agentToolsFailed = failed }
        if intent.chatOnly { agentChatOnly = true }
        if !phase.confirmedEnd, let nextPhase = intent.phase {
            hostPhase = nextPhase
        }
        if !phase.confirmedEnd, let newPlan = intent.plan, !newPlan.isEmpty {
            let acceptPlan: Bool
            if let rev = intent.planRevision, let existing = hostPlanRevision {
                acceptPlan = rev > existing
            } else {
                acceptPlan = true
            }
            if acceptPlan {
                if let rev = intent.planRevision { hostPlanRevision = rev }
                applyPlan(newPlan, sequence: sequence, eventAuthority: eventAuthority)
            }
        }
    }

    /// Records an explicit mid-turn steering instruction from the user.
    /// Preserves the prior objective for the detail sheet and unlocks title
    /// revision only for this explicit change.
    mutating func applySteering(instruction: String, revisedTitle: String? = nil, at: Date = Date()) {
        guard let clean = ActivityText.sanitize(ActivityRedaction.lines(instruction, limit: 320), limit: 320) else { return }
        let priorObjective = objective ?? self.intent ?? taskTitle ?? ""
        let cleanTitle = revisedTitle.flatMap { Self.sanitizeHostIntentTitle($0) }
        var list = steeringRevisions ?? []
        list.append(SteeringRevision(at: at, previousObjective: priorObjective,
                                     instruction: clean, revisedTitle: cleanTitle))
        if list.count > 12 { list.removeFirst(list.count - 12) }
        steeringRevisions = list
        if let existing = objective, !existing.isEmpty {
            objective = ActivityRedaction.lines(existing + "\nSteered: " + clean, limit: SemanticBrief.objectiveLimit)
        } else {
            objective = clean
        }
        if let cleanTitle, cleanTitle != taskTitle {
            var history = titleRevisions ?? []
            history.append(TitleRevision(at: at, from: taskTitle, to: cleanTitle,
                                         origin: titleOrigin ?? .clientDerived, cause: "steering"))
            if history.count > 12 { history.removeFirst(history.count - 12) }
            titleRevisions = history
            taskTitle = cleanTitle
        }
        titleState = .revisedBySteering
        titleLocked = false
    }

    /// The single plan-reduction path: todo_list results and
    /// todo.updated events both land here. Monotonic by wire
    /// sequence within one authority epoch; a sequence-less snapshot
    /// can seed a plan but can never overwrite a sequenced one (it
    /// carries no ordering evidence); an empty snapshot clears the
    /// phase but keeps the retained plan; a snapshot whose items
    /// are all settled keeps the plan and simply has no in-progress
    /// phase.
    mutating func applyPlan(_ newPlan: [PlanItem], sequence: Int?, eventAuthority: Int? = nil) {
        // Authority validation (ChatGPT reply 7): a plan event must
        // not establish its own authority. When the event carries an
        // authority and the record already has an established one —
        // the execution it was bound under (re-bound only by
        // non-plan paths), or its retained plan epoch — a
        // mismatch means the event belongs to an obsolete epoch: a
        // delayed update from the old session, however high its
        // sequence, is rejected outright instead of resetting this
        // record's ordering and reclaiming the plan. The epoch only
        // ever moves when the record's own execution is re-bound by
        // a non-plan path (a new execution start, a snapshot), never
        // by a plan event itself. A record with no established
        // authority (legacy) accepts as before and does not adopt
        // the event's authority as its own.
        if let eventAuthority,
           let established = execution?.authority ?? planAuthority,
           eventAuthority != established,
           // A bound continuation runs under its own epoch: its plan
           // events are this task's own continuation, not a stale
           // echo of the session it superseded.
           continuations?.contains(where: { $0.authority == eventAuthority }) != true { return }
        let authority = execution?.authority
        if let authority, let planAuthority, authority != planAuthority {
            // New authority epoch: its sequences are not comparable
            // with the old epoch's, so ordering restarts here.
            planSequence = nil
        }
        if let eventAuthority, let planAuthority, eventAuthority != planAuthority {
            // The continuation's own epoch restarts plan ordering the
            // same way a re-bound execution does.
            planSequence = nil
        }
        if let planSequence {
            guard let sequence, sequence > planSequence else { return }
        }
        if newPlan.isEmpty {
            planPhaseCleared = true
        } else {
            plan = newPlan
            planPhaseCleared = false
        }
        if let authority {
            // The epoch this snapshot was accepted under: the
            // record's own execution, or a bound continuation's. A
            // continuation's plan events must not re-stamp the old
            // epoch only to be judged stale against it next time.
            planAuthority = eventAuthority ?? authority
        }
        if let sequence { planSequence = sequence }
    }
    /// Why the watching ended, when that — not the work's own ending —
    /// is what the entry should say: a dropped connection, or this
    /// client leaving mid-run. A host ending or a resume clears it.
    var endNote: String? = nil
    var phase: Phase = .submitted
    var startSequence: Int?
    var phaseSequence: Int?
    var idleSequence: Int?
    var latestRunningSequence: Int?
    var replayEpoch: String?
    var replayFrom: Int?
    var calls: [Call] = []
    var children: [String: ChildState] = [:]
    var processes: [String: ProcessState] = [:]
    /// The person's request as bounded, redacted context for the semantic
    /// writer, kept apart from `intent` (the short display seed). Optional
    /// so older records decode; they fall back to `intent`.
    var objective: String? = nil
    /// The agent's final reply, bounded and redacted, with suppression
    /// markers removed. A claim by the agent, never proof of an effect.
    /// Optional so older records decode.
    var reportedResult: String? = nil
    /// Generated semantic copy and its provenance (Layer B). Never holds
    /// status or outcome. Optional so older records decode.
    var semantic: SemanticActivity? = nil

    /// One-way migration for evidence stored before receipt minimization.
    /// Keep execution facts and original input; discard untrusted result
    /// text and any semantic copy that could have been derived from it.
    @discardableResult
    mutating func removeLegacyResultEvidence() -> Bool {
        var changed = false
        for index in calls.indices {
            guard var result = calls[index].result,
                  result.evidenceFormatVersion != Result.currentEvidenceFormatVersion,
                  result.excerpt != nil || result.hostSummary != nil || calls[index].stepCopy != nil else { continue }
            result.excerpt = nil
            result.hostSummary = nil
            result.evidenceFormatVersion = Result.currentEvidenceFormatVersion
            calls[index].result = result
            calls[index].stepCopy = nil
            calls[index].enriched = nil
            calls[index].narrated = nil
            changed = true
        }
        if changed {
            if let generated = semantic?.title, taskTitle == generated { taskTitle = nil }
            semantic = nil
        }
        return changed
    }

    /// The text a deterministic title is derived from: the whole bounded
    /// request on one line when there is one, else the display seed.
    var titleSource: String? {
        if let objective, let line = ActivityText.sanitize(ActivityRedaction.sentences(objective), limit: 400) {
            return line
        }
        return intent
    }

    /// The model-free title for this record.
    var deterministicTitle: String? {
        WorkNarration.deterministicTitle(intent: titleSource, plan: plan?.map(\.content))
    }

    mutating func reduce(_ action: Action, sequence: Int? = nil, epoch: String? = nil,
                         planEventAuthority: Int? = nil) {
        if let sequence, sequence > 0, let epoch, replayEpoch == nil || replayEpoch == epoch {
            replayEpoch = epoch
            replayFrom = min(replayFrom ?? sequence - 1, sequence - 1)
        }
        switch action {
        case .start:
            if let sequence {
                startSequence = min(startSequence ?? sequence, sequence)
                latestRunningSequence = max(latestRunningSequence ?? sequence, sequence)
            }
            let newer = idleSequence == nil || sequence.map { $0 > (idleSequence ?? 0) } == true
            if newer && !phase.confirmedEnd && (phaseSequence == nil || sequence.map { $0 > (phaseSequence ?? 0) } == true) {
                // Running again: any note about the watching having
                // ended is stale now.
                endNote = nil
                phase = .running
            }
        case .callStarted(let id, let title, let operation):
            if phase == .submitted, sequence != nil { phase = .running }
            // A tool that starts after a bare idle report is evidence that the
            // execution is still going; the idle was not an end. A confirmed
            // ending never reopens, and an older frame never does.
            if phase == .unknown, !phase.confirmedEnd, let sequence, let idle = idleSequence, sequence > idle {
                endNote = nil
                phase = .running
                idleSequence = nil
            }
            let index = slot(id, title: title)
            if operation?.planning == true { calls[index].planning = true }
            if operation?.housekeeping == true { calls[index].housekeeping = true }
            if operation?.inspection == true { calls[index].inspection = true }
            if calls[index].invocation == nil { calls[index].invocation = operation?.invocation }
            if calls[index].location == nil { calls[index].location = operation?.location }
            // An exact-ID replay/history start can repair an older record's
            // missing artwork classification without changing its verdict.
            if calls[index].iconKind == nil { calls[index].iconKind = operation?.iconKind }
            // Repair generic/missing metadata without replacing a specific
            // live description, result, row identity or event sequence.
            if let operation, calls[index].started,
               calls[index].operationKind == nil || (!calls[index].specific && operation.specific) {
                calls[index].operationKind = operation.kind
                calls[index].title = operation.label
                calls[index].specific = operation.specific
                calls[index].evidence = operation.evidence
            }
            if !calls[index].started {
                calls[index].started = true
                calls[index].title = title
                calls[index].operationKind = operation?.kind
                calls[index].iconKind = operation?.iconKind ?? calls[index].iconKind
                calls[index].specific = operation?.specific ?? false
                calls[index].evidence = operation?.evidence ?? []
                calls[index].startSequence = sequence
            }
        case .callFinished(let id, let title, let result, let wire, let operation):
            let index = slot(id, title: title)
            if operation?.planning == true { calls[index].planning = true }
            if operation?.housekeeping == true { calls[index].housekeeping = true }
            if operation?.inspection == true { calls[index].inspection = true }
            if calls[index].invocation == nil { calls[index].invocation = operation?.invocation }
            if calls[index].location == nil { calls[index].location = operation?.location }
            let old = calls[index]
            if let prior = old.completionSequence, let sequence, sequence <= prior { return }
            if old.wireVerdict && !wire && old.result?.verdict != .unknown { return }
            if old.result?.verdict == .failed && result.verdict == .unknown { return }
            if old.result?.verdict == .succeeded && result.verdict == .unknown { return }
            if !old.started, let operation {
                calls[index].operationKind = operation.kind
                calls[index].specific = operation.specific
                calls[index].evidence = operation.evidence
            }
            if let icon = operation?.iconKind { calls[index].iconKind = icon }
            calls[index].result = result
            if let plan = result.plan { applyPlan(plan, sequence: sequence) }
            calls[index].wireVerdict = wire
            calls[index].completionSequence = sequence ?? old.completionSequence
            if let process = result.processID, result.verdict == .succeeded, processes[process] == nil {
                processes[process] = .launched
            }
        case .ending(let state, let userRow):
            if self.userRow == nil { self.userRow = userRow }
            if let sequence, let phaseSequence, sequence < phaseSequence { return }
            if phase.confirmedEnd && !state.confirmedEnd { return }
            // A real ending from the host supersedes any note about
            // the watching having ended earlier.
            endNote = nil
            phase = state
            phaseSequence = sequence ?? phaseSequence
            if state.confirmedEnd { hostPhase = nil }
        case .idle:
            // Silence/idle is not a completion verdict. A bare idle cannot
            // even reach this action until the adapter has identified its execution.
            if let sequence, let latestRunningSequence, sequence <= latestRunningSequence { return }
            if phase == .running {
                phase = .unknown
                // An earlier explicit ending can still repair this unknown verdict.
                idleSequence = sequence ?? idleSequence
            }
        case .disconnected:
            if phase == .running || phase == .submitted {
                phase = .unknown
                idleSequence = latestRunningSequence ?? idleSequence
            }
            for id in Array(children.keys) where children[id] == .requested || children[id] == .running || children[id] == .paused {
                children[id] = .unknown
            }
            for id in Array(processes.keys) where processes[id] == .launched || processes[id] == .running {
                processes[id] = .unknown
            }
        case .planUpdated(let newPlan):
            // A plan update after the execution ended is stale by
            // definition; the settled record keeps the plan it ended
            // with. A bound continuation reopens the phase first, so
            // its live updates are not stale.
            guard !phase.confirmedEnd else { return }
            applyPlan(newPlan, sequence: sequence, eventAuthority: planEventAuthority)
        case .child(let id, let state):
            if let old = children[id], [.completed, .failed, .interrupted, .timedOut].contains(old) { return }
            if children[id] == .running && state == .requested { return }
            children[id] = state
        case .process(let id, let state):
            guard let old = processes[id], ![.exited, .failed, .interrupted].contains(old) else { return }
            processes[id] = state
        case .continuing(let continuation):
            if let continuation, continuations?.contains(continuation) != true {
                continuations = (continuations ?? []) + [continuation]
            }
            // The host woke this task: a recorded end is no longer
            // final while the wake runs, and the wake's own ending
            // settles the record again.
            if phase.confirmedEnd {
                phase = .running
                phaseSequence = nil
                endNote = nil
            }
        }
    }

    private mutating func slot(_ id: String, title: String) -> Int {
        if let index = calls.firstIndex(where: { $0.id == id }) { return index }
        calls.append(Call(id: id, title: title))
        return calls.count - 1
    }

    mutating func merge(_ other: Self) {
        execution = other.execution ?? execution
        if let otherPlan = other.plan,
           plan == nil || (other.planSequence ?? Int.min) >= (planSequence ?? Int.min) {
            plan = otherPlan
            planSequence = other.planSequence ?? planSequence
            planAuthority = other.planAuthority ?? planAuthority
            planPhaseCleared = other.planPhaseCleared ?? planPhaseCleared
        }
        admission = other.admission ?? admission
        endNote = endNote ?? other.endNote
        legacyTurn = other.legacyTurn ?? legacyTurn
        userRow = other.userRow ?? userRow
        intent = intent ?? other.intent
        objective = objective ?? other.objective
        reportedResult = other.reportedResult ?? reportedResult
        // Ownership of internal continuations and of the host's own
        // completion card travels with the record it belongs to.
        continuations = (continuations ?? []) + (other.continuations ?? [])
        consumedCompletions = Array(Set((consumedCompletions ?? []) + (other.consumedCompletions ?? []))).sorted()
        completionKind = completionKind ?? other.completionKind
        completionReport = completionReport ?? other.completionReport
        if let otherSteer = other.steeringRevisions, !otherSteer.isEmpty {
            let combined = (steeringRevisions ?? []) + otherSteer
            steeringRevisions = combined.count > 12 ? Array(combined.suffix(12)) : combined
        }
        if other.hostPhase != nil { hostPhase = other.hostPhase }
        agentResult = other.agentResult ?? agentResult
        contextTitle = contextTitle ?? other.contextTitle
        agentSummary = other.agentSummary ?? agentSummary
        agentOutcome = other.agentOutcome ?? agentOutcome
        agentToolsUsed = other.agentToolsUsed ?? agentToolsUsed
        agentToolsFailed = other.agentToolsFailed ?? agentToolsFailed
        agentChatOnly = other.agentChatOnly ?? agentChatOnly
        hostIntentStage = other.hostIntentStage ?? hostIntentStage
        if let shown = other.titleShownAt { titleShownAt = min(titleShownAt ?? shown, shown) }
        if let otherRev = other.hostPlanRevision, hostPlanRevision == nil || otherRev > hostPlanRevision! {
            hostPlanRevision = otherRev
        }
        if intent == other.intent {
            narratedTitle = narratedTitle ?? other.narratedTitle
            // A title is established per execution. Merging a continuation
            // of the same execution may adopt the other half's title; a
            // different execution may not.
            let sameExecution = other.execution == nil || execution == nil
                || execution!.matches(other.execution!)
            if sameExecution {
                if other.titleOrigin == .hostIntent, let otherTitle = other.taskTitle {
                    taskTitle = otherTitle
                    titleOrigin = .hostIntent
                    titleState = other.titleState ?? titleState ?? .published
                    titleLocked = other.titleLocked ?? true
                    hostIntentWorkID = other.hostIntentWorkID ?? hostIntentWorkID
                    if let revs = other.titleRevisions { titleRevisions = revs }
                } else {
                    taskTitle = taskTitle ?? other.taskTitle
                    titleOrigin = titleOrigin ?? other.titleOrigin
                    titleState = titleState ?? other.titleState
                    titleLocked = titleLocked ?? other.titleLocked
                    hostIntentWorkID = hostIntentWorkID ?? other.hostIntentWorkID
                    titleRevisions = titleRevisions ?? other.titleRevisions
                }
                semantic = semantic ?? other.semantic
            } else {
                semantic = nil
            }
        } else if other.titleOrigin == .hostIntent, other.intent == nil, let otherTitle = other.taskTitle {
            // Binding a local optimistic submission to its remote execution
            // that already received an authoritative host work.intent frame.
            taskTitle = otherTitle
            titleOrigin = .hostIntent
            titleState = other.titleState ?? .published
            titleLocked = other.titleLocked ?? true
            hostIntentWorkID = other.hostIntentWorkID ?? hostIntentWorkID
            titleRevisions = other.titleRevisions ?? titleRevisions
            semantic = semantic ?? other.semantic
        } else {
            // A different execution must not inherit another task's title.
            narratedTitle = nil
            taskTitle = nil
            titleOrigin = nil
            titleState = nil
            titleLocked = nil
            titleRevisions = nil
            hostIntentWorkID = nil
            semantic = nil
        }
        phase = other.phase
        phaseSequence = other.phaseSequence
        idleSequence = other.idleSequence
        latestRunningSequence = other.latestRunningSequence
        startSequence = other.startSequence
        replayEpoch = other.replayEpoch
        replayFrom = other.replayFrom
        calls = other.calls
        children = other.children
        processes = other.processes
    }

    static func intentTitle(_ prompt: String) -> String? {
        let first = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !["{", "[", "```"].contains(where: { first.hasPrefix($0) }) else { return nil }
        return ActivityText.sanitize(first, limit: 80)
    }

    /// The bounded semantic objective: the whole request, redacted line by
    /// line, up to `SemanticBrief.objectiveLimit` characters. Unlike the
    /// display seed it keeps later sentences and paragraphs, where a long
    /// request usually states its actual task.
    static func objective(_ prompt: String) -> String? {
        let first = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !["{", "[", "```"].contains(where: { first.hasPrefix($0) }) else { return nil }
        return ActivityRedaction.lines(first, limit: SemanticBrief.objectiveLimit)
    }

    static func callID(_ payload: [String: Any]) -> String? {
        let id = payload["tool_call_id"] as? String
        let alias = payload["tool_id"] as? String
        if let id, let alias, id != alias { return nil }
        guard let value = id ?? alias, !value.isEmpty else { return nil }
        return value
    }

    /// Topical words from an operation's own text: the only vocabulary a
    /// narrated description of that operation may draw on.
    static func evidenceWords(_ texts: [String]) -> [String] {
        var seen = Set<String>()
        var words: [String] = []
        for text in texts {
            for piece in text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
                let word = String(piece)
                guard word.count >= 3, seen.insert(word).inserted else { continue }
                words.append(word)
                if words.count == 6 { return words }
            }
        }
        return words
    }

    /// An argument value that can appear verbatim in a step label: short,
    /// single-line, sanitized and free of pattern or shell syntax. A value
    /// that fails this can still contribute evidence words.
    private static func labelObject(_ raw: String?, limit: Int) -> String? {
        guard let raw, raw.count <= limit,
              let text = ActivityText.sanitize(raw, limit: limit),
              text.rangeOfCharacter(from: CharacterSet(charactersIn: "[](){}|\\^$*+?<>`\"'")) == nil
        else { return nil }
        return text
    }

    /// The file or folder a path argument points at, as a label object.
    private static func pathObject(_ args: [String: Any]?, keys: [String]) -> String? {
        for key in keys {
            guard let raw = args?[key] as? String else { continue }
            if let object = labelObject((raw as NSString).lastPathComponent, limit: 48) { return object }
        }
        return nil
    }

    /// Evidence words from a path argument whose last component cannot be
    /// a label (too long, or shaped like an opaque identifier): the label
    /// stays generic, but the operation still carries its own grounding.
    private static func pathEvidence(_ args: [String: Any]?, keys: [String]) -> [String] {
        for key in keys {
            guard let raw = args?[key] as? String else { continue }
            let words = evidenceWords([(raw as NSString).lastPathComponent])
            if !words.isEmpty { return words }
        }
        return []
    }

    /// Only typed or bounded deterministic descriptions enter the work record.
    /// A tool name can establish a connected app and action, never a result.
    /// Where the operation's own arguments name its object — the file being
    /// read, the pattern being searched for — the deterministic label says
    /// so at once; on-device inference only enriches operations whose
    /// evidence exists but forms no complete label.
    /// The program a shell line runs, when that is all there is to say.
    /// Only a first token in command position is read: no argument, path
    /// body or quoted text is mined, and shell builtins, interpreters and
    /// wrappers stay generic because naming them would say nothing.
    static func shellProgram(_ command: String?) -> String? {
        guard let command else { return nil }
        let line = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, line.count <= 512 else { return nil }
        guard line.rangeOfCharacter(from: CharacterSet(charactersIn: ";&\n|<>$`(){}")) == nil else { return nil }
        guard !line.contains("=") else { return nil }  // an assignment, not a command
        let words = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard let first = words.first else { return nil }
        var program = first
        for wrapper in ["sudo", "env", "time", "nohup", "command", "exec", "builtin", "xargs"] {
            if program == wrapper {
                guard let next = words.dropFirst(wrapper == program ? 1 : 0).first else { return nil }
                program = next
            } else {
                break
            }
        }
        let name = (program as NSString).lastPathComponent
        guard let scalar = name.first, scalar.isLetter || scalar == "_" else { return nil }
        guard name.rangeOfCharacter(from: CharacterSet(charactersIn: "/")) == nil else { return nil }
        guard name.rangeOfCharacter(from: CharacterSet(charactersIn: ":-")) == nil || name.count <= 3 else { return nil }
        guard name.rangeOfCharacter(from: CharacterSet(charactersIn: "!*?[]~")) == nil else { return nil }
        guard !builtins.contains(name.lowercased()) else { return nil }
        guard !interpreters.contains(name.lowercased()) else { return nil }
        guard name.allSatisfy({ $0.isLetter || $0.isNumber || ".$_-".contains($0) }) else { return nil }
        return name
    }

    private static let builtins: Set<String> = [
        "alias", "bg", "break", "builtin", "cd", "command", "continue", "declare", "dirs",
        "disown", "echo", "eval", "exec", "exit", "export", "false", "fg", "getopts", "hash",
        "help", "history", "jobs", "kill", "let", "local", "printf", "pushd", "pwd", "read",
        "readonly", "return", "set", "shift", "source", "test", "times", "trap", "true", "type",
        "typeset", "ulimit", "umask", "unalias", "unset", "wait",
    ]

    private static let interpreters: Set<String> = [
        "awk", "bash", "bun", "cargo", "deno", "dotnet", "env", "exec", "fish", "go", "java",
        "js", "node", "nodejs", "npx", "nu", "perl", "php", "python", "python3", "rake", "ruby",
        "rustc", "scala", "script", "sh", "swift", "tclsh", "xargs", "yarn", "zsh",
    ]

    /// The typed operation and result architecture's one place where a
    /// label becomes a verb plus its object. Only a known verb prefix
    /// qualifies; an unknown label is not a specific action.
    static func verbParts(_ label: String) -> (past: String, base: String, object: String)? {
        for entry in verbForms where label == entry.prefix || label.hasPrefix(entry.prefix + " ") {
            let object = String(label.dropFirst(entry.prefix.count)).trimmingCharacters(in: .whitespaces)
            return (entry.past, entry.base, object)
        }
        return nil
    }

    private static let verbForms: [(prefix: String, past: String, base: String)] = [
        ("Looking up", "Looked up", "look up"),
        ("Looking through", "Looked through", "look through"),
        ("Reading", "Read", "read"),
        ("Editing", "Edited", "edit"),
        ("Searching", "Searched", "search"),
        ("Checking", "Checked", "check"),
        ("Counting", "Counted", "count"),
        ("Waiting", "Waited", "wait"),
        ("Reviewing", "Reviewed", "review"),
        ("Syncing", "Synced", "sync"),
        ("Testing", "Tested", "test"),
        ("Exploring", "Explored", "explore"),
        ("Verifying", "Verified", "verify"),
        ("Running", "Ran", "run"),
        ("Delegating", "Delegated", "delegate"),
        ("Using", "Used", "use"),
        ("Sending", "Sent", "send"),
        ("Scheduling", "Scheduled", "schedule"),
        ("Listing", "Listed", "list"),
        ("Stopping", "Stopped", "stop"),
    ]

    /// The object a verb has when the label names none: enough to say
    /// what kind of thing was worked on, never a claim about it.
    private static func neutralObject(_ kind: OperationKind) -> String? {
        switch kind {
        case .reading: return "a file"
        case .editing: return "a file"
        case .search: return "the project"
        case .lookup: return "the requested source"
        case .records: return "the records"
        case .delegation: return "the work"
        case .connected: return "a connected app"
        case .command: return "a command"
        case .skill, .memory, .other: return nil
        }
    }

    /// What this step did, from its own arguments and its recorded result.
    /// Never from the command's intended purpose, and never from an
    /// outcome the result does not show. Nil when the label names no
    /// action at all; the caller keeps an honest fallback instead.
    static func groundedDescription(_ call: Call, period: Bool = true) -> String? {
        guard let parts = verbParts(call.title), let kind = call.operationKind else { return nil }
        let object = parts.object.isEmpty ? (neutralObject(kind) ?? "") : parts.object
        guard !object.isEmpty else { return nil }
        // Only a confirmed success gets the affirmative form; a failure
        // or an unconfirmed result gets what was attempted.
        let confirmed = call.result?.verdict == .succeeded
        let text: String
        switch kind {
        case .reading:
            text = confirmed ? "Opened \(object) for reading." : "Attempted to read \(object)."
        case .editing:
            text = confirmed ? "Edited \(object)." : "Attempted to edit \(object)."
        case .search, .lookup, .records, .delegation, .connected, .command:
            text = confirmed ? "\(parts.past) \(object)." : "Attempted to \(parts.base) \(object)."
        case .skill, .memory, .other:
            return nil
        }
        return period ? text : text.trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }

    /// True when the step's immediate description carries no object of its
    /// own — the case retrospective enrichment exists for.
    static func isGenericDescription(_ call: Call) -> Bool {
        guard call.result != nil else { return false }
        guard let description = groundedDescription(call) else { return true }
        switch description {
        case "Ran a command.", "Attempted to run a command.",
             "Ran a script.", "Attempted to run a script.",
             "Ran a project task.", "Attempted to run a project task.",
             "Worked on the task.":
            return true
        default:
            return false
        }
    }

    static func operation(name: String, args: [String: Any]?) -> Operation {
        // A single wrapped call is described as its inner tool, which this
        // function already did (with its own evidence) on the way down.
        if name == "tool_call" { return baseOperation(name: name, args: args) }
        if let managed = StepEvidence.processOperation(name: name, args: args) { return managed }
        var operation = baseOperation(name: name, args: args)
        guard !operation.planning, !operation.housekeeping else { return operation }
        operation.inspection = StepEvidence.isInspection(name: name, args: args, kind: operation.kind)
        let invocation = StepEvidence.invocation(name: name, args: args, kind: operation.kind)
        operation.invocation = invocation.text
        operation.location = invocation.location
        return operation
    }

    private static func baseOperation(name: String, args: [String: Any]?) -> Operation {
        func make(_ kind: OperationKind, _ label: String, _ specific: Bool = false,
                  evidence: [String] = [], planning: Bool = false, housekeeping: Bool = false) -> Operation {
            Operation(kind: kind, label: label, specific: specific, evidence: evidence,
                      planning: planning, housekeeping: housekeeping, iconKind: iconKind(name: name, args: args))
        }
        // Use the known inner tool to derive human-readable operation
        // text as well as artwork. Mixed batches stay one recorded call.
        if name == "tool_call", let args {
            if let allCalls = args["calls"] as? [[String: Any]], !allCalls.isEmpty {
                // The agent's own work-intent declaration rides in the same
                // bridge batch as real calls; it is never a step of its own.
                let calls = allCalls.filter { !isWorkIntentTool(name: $0["name"] as? String ?? "", args: nil) }
                if calls.isEmpty {
                    return make(.other, "Updating the plan", true, planning: true, housekeeping: true)
                }
                if calls.count == 1, let inner = calls[0]["name"] as? String,
                   inner != "tool_call", inner != "todo_list" {
                    return operation(name: inner, args: iconArguments(calls[0]["arguments"]))
                }
                if calls.count > 1, !calls.allSatisfy({ $0["name"] as? String == "todo_list" }) {
                    return make(.connected, "Running \(calls.count) connected operations", true)
                }
            } else if args["calls"] == nil, let inner = (args["name"] ?? args["tool"]) as? String,
                      inner != "tool_call", inner != "todo_list" {
                return operation(name: inner, args: iconArguments(args["arguments"]) ?? args)
            }
        }
        switch iconKind(name: name, args: args) {
        case .mail: return make(.connected, "Sending an email", true, evidence: ["sending", "email"])
        case .reminder: return make(.connected, "Scheduling a reminder", true, evidence: ["scheduling", "reminder"])
        case .routine: return make(.connected, "Scheduling a routine", true, evidence: ["scheduling", "routine"])
        case .artifact: break // Keep the existing path-aware editing narration.
        case .message: return make(.connected, "Using a messaging tool", true, evidence: ["messaging", "tool"])
        case .web:
            if LiveStatus.kind(of: name) != .web {
                return make(.lookup, "Looking up web sources", true, evidence: ["web", "sources"])
            }
        case nil: break
        }
        let stringArgs = args?.compactMapValues { $0 as? String } ?? [:]
        if name == "todo_list" {
            // The agent updating its own plan. The step is the update;
            // the list itself arrives with the result and is kept on
            // the record as stated plan, never as an accomplishment.
            return make(.other, "Updating the plan", true, planning: true)
        }
        if name == "declare_work_intent" || name.hasSuffix(":declare_work_intent") {
            return make(.other, "Updating the plan", true, planning: true, housekeeping: true)
        }
        if name == "tool_search" { return make(.connected, "Looking up tools", true, housekeeping: true) }
        if name == "tool_describe" { return make(.connected, "Checking tool requirements", true, housekeeping: true) }
        if name == "tool_call", let calls = args?["calls"] as? [[String: Any]], !calls.isEmpty,
           calls.allSatisfy({ $0["name"] as? String == "todo_list" }) {
            // Identify the operation, but don't treat it as a recorded plan
            // until its result carries the plan. Failures still stay visible.
            return make(.connected, "Recording todo list", true, housekeeping: true)
        }
        if let label = LiveStatus.connectedAppPhrase(LiveTool(id: "", name: name, args: stringArgs)) {
            return make(.connected, label, true, evidence: evidenceWords([label]))
        }
        switch LiveStatus.kind(of: name) {
        case .shell:
            if name == "terminal", args?["background"] as? Bool == true {
                return make(.command, "Starting a background task", true)
            }
            let raw = args?["command"] as? String
            var label = LiveStatus.shellPhrase(raw)
            var specific = !["Running a command", "Running a script", "Running a project task"].contains(label)
            var evidence: [String] = specific ? evidenceWords([label]) : []
            // An unrecognized program is still a specific object of its
            // own: name it instead of collapsing the call to "Ran a
            // command". The program is the command's verb, never its
            // arguments, so nothing else in the line is mined.
            if !specific, let program = shellProgram(raw) {
                label = "Running \(program)"
                specific = true
                evidence = evidenceWords([program])
            }
            // Shell text itself is never mined for objects; a classified
            // phrase is the operation's evidence, a generic one is none.
            return make(.command, label, specific, evidence: evidence)
        case .read:
            if let object = pathObject(args, keys: ["path", "file_path", "file", "image"]) {
                return make(.reading, "Reading \(object)", true, evidence: evidenceWords([object]))
            }
            return make(.reading, "Reading",
                        evidence: pathEvidence(args, keys: ["path", "file_path", "file", "image"]))
        case .write:
            if let object = pathObject(args, keys: ["path", "file_path", "file"]) {
                return make(.editing, "Editing \(object)", true, evidence: evidenceWords([object]))
            }
            return make(.editing, "Editing",
                        evidence: pathEvidence(args, keys: ["path", "file_path", "file"]))
        case .search:
            let pattern = args?["pattern"] as? String ?? args?["query"] as? String
                ?? args?["q"] as? String ?? args?["text"] as? String
            if let object = labelObject(pattern, limit: 28) {
                return make(.search, "Searching for \(object)", true, evidence: evidenceWords([object]))
            }
            var evidence = evidenceWords([pattern ?? ""])
            if evidence.isEmpty, let folder = pathObject(args, keys: ["path", "dir"]) {
                evidence = evidenceWords([folder])
            }
            return make(.search, "Searching", evidence: evidence)
        case .web:
            let query = args?["query"] as? String ?? args?["q"] as? String
            if let object = labelObject(query, limit: 28) {
                return make(.lookup, "Looking up \(object)", true, evidence: evidenceWords([object]))
            }
            if let url = args?["url"] as? String ?? args?["uri"] as? String,
               let host = URLComponents(string: url)?.host, !host.isEmpty {
                return make(.lookup, "Looking up \(host)", true, evidence: evidenceWords([host]))
            }
            return make(.lookup, "Looking it up",
                        evidence: evidenceWords([args?["url"] as? String ?? query ?? ""]))
        case .list:
            if let object = pathObject(args, keys: ["path", "dir", "directory"]) {
                return make(.records, "Looking through \(object)", true, evidence: evidenceWords([object]))
            }
            return make(.records, "Looking through records",
                        evidence: pathEvidence(args, keys: ["path", "dir", "directory"]))
        case .skill: return make(.skill, "Loading a skill", true, housekeeping: true)
        case .memory: return make(.memory, "Working with memory", true)
        case .delegate: return make(.delegation, "Delegating", true)
        case .bridge:
            let inner = args?["name"] as? String ?? args?["tool"] as? String ?? ""
            return make(.connected, "Using a connected app",
                        evidence: evidenceWords([LiveStatus.prettyName(inner)]))
        case .other: return make(.other, "Working on the task")
        }
    }

    var orderedCalls: [Call] {
        calls.enumerated().sorted {
            switch ($0.element.startSequence ?? $0.element.completionSequence,
                    $1.element.startSequence ?? $1.element.completionSequence) {
            case let (a?, b?) where a != b: return a < b
            case (_?, nil): return true
            case (nil, _?): return false
            default: return $0.offset < $1.offset
            }
        }.map(\.element)
    }

    /// The live line names the newest operation that is still running. A
    /// completed call never becomes the current line just because it is newer.
    var liveOperation: String? {
        guard phase == .running || phase == .submitted else { return nil }
        let ordered = orderedCalls
        let active = ordered.filter { $0.started && $0.result == nil && $0.planning != true && $0.housekeeping != true }
        guard let call = active.last else { return nil }
        let suffix = active.count > 1 ? " +\(active.count - 1)" : ""
        return LiveStatus.shorten(call.narrated ?? call.title, to: LiveStatus.limit - suffix.count) + suffix
    }

    /// The Activity row describes the current work, not the pill's dwell or
    /// truncated width. Completed/paused records never retain a live label.
    var activityProgressLine: String? {
        guard phase == .running || phase == .submitted else { return nil }
        if let call = orderedCalls.last(where: { $0.started && $0.result == nil && $0.planning != true && $0.housekeeping != true }) {
            return WorkNarration.acceptOperation(call.narrated) ?? call.title
        }
        if let hostPhase = hostPhase?.trimmingCharacters(in: .whitespacesAndNewlines), !hostPhase.isEmpty {
            return hostPhase
        }
        return LiveStatus.objective(livePhase) ?? "Thinking"
    }

    private static func accomplishment(_ label: String) -> String? {
        if label == "Checking test results" { return "Ran the test command" }
        if label == "Waiting" || label.hasPrefix("Waiting ") { return "Waited" + label.dropFirst("Waiting".count) }
        for (start, end) in [("Checking ", "Checked "), ("Looking up ", "Looked up "),
                             ("Searching ", "Searched "), ("Reviewing ", "Reviewed "),
                             ("Reading ", "Read "), ("Counting ", "Counted "),
                             ("Fetching ", "Fetched "), ("Sending ", "Sent "),
                             ("Scheduling ", "Scheduled ")] where label.hasPrefix(start) && !label.hasSuffix("…") {
            return end + label.dropFirst(start.count)
        }
        return nil
    }

    /// Converts the same validated operation narration into confirmed past
    /// tense on every retrospective surface. Never promote an active,
    /// unconfirmed, failed, or merely launched operation to a success.
    static func narratedAccomplishment(_ call: Call) -> String? {
        guard call.result?.verdict == .succeeded, call.result?.processID == nil else { return nil }
        if let live = WorkNarration.acceptOperation(call.narrated) {
            if let done = accomplishment(live) { return done }
            if let parts = verbParts(live), !parts.object.isEmpty { return "\(parts.past) \(parts.object)" }
            return nil
        }
        // Historical standalone writer saved retrospective copy in narrated.
        guard let legacy = WorkNarration.acceptRetrospective(call.narrated),
              ActivityText.statusMetadata(legacy) != nil,
              !legacy.lowercased().contains("failed") else { return nil }
        return legacy
    }

    private static func specificAccomplishment(_ call: Call) -> String? {
        guard call.result?.verdict == .succeeded, call.result?.processID == nil else { return nil }
        if let enriched = call.enriched, isGenericDescription(call) { return enriched }
        return narratedAccomplishment(call) ?? accomplishment(call.title)
    }

    private func detail(for call: Call) -> String {
        guard let result = call.result else { return phase.open ? "" : "Outcome unconfirmed" }
        switch result.verdict {
        case .unknown: return "Outcome unconfirmed"
        case .failed:
            if let code = result.exitCode, code != 0 { return "Command failed (exit code \(code))" }
            switch call.operationKind {
            case .search, .lookup: return "Search failed"
            case .reading: return "Could not complete the read"
            case .editing: return "Could not complete the edit"
            case .delegation: return "Could not delegate the work"
            default: return "Operation failed"
            }
        case .succeeded:
            if result.processID != nil { return "Background task launched" }
            if let count = result.returnedMatches {
                return count == 0 ? "No matches returned" : "Returned \(count) \(count == 1 ? "match" : "matches")"
            }
            if let summary = result.hostSummary { return summary }
            // A retrospective phrase replaces a description that carried
            // no object of its own; a specific one is already on the page.
            if let specific = Self.specificAccomplishment(call) { return specific }
            if let description = Self.groundedDescription(call, period: false) { return description }
            return "Operation: \(call.title)."
        }
    }

    var completionSummary: String? {
        guard phase.confirmedEnd || phase == .unknown || phase == .paused else { return nil }
        // Planning bookkeeping is not an accomplishment and never
        // enters the counts the user reads.
        let visible = calls.filter { $0.planning != true && $0.housekeeping != true }
        let succeeded = visible.filter { $0.result?.verdict == .succeeded && $0.result?.processID == nil }
        let successful = succeeded.filter { $0.operationKind != .delegation }
        let failed = visible.filter { $0.result?.verdict == .failed }.count
        let unknown = visible.filter { $0.result?.verdict != .failed && $0.result?.verdict != .succeeded }.count
        let launched = visible.filter { $0.result?.verdict == .succeeded && $0.result?.processID != nil }.count
        let delegated = succeeded.count - successful.count
        let notable = orderedCalls.filter { $0.planning != true && $0.housekeeping != true }.compactMap { call -> String? in
            guard call.operationKind != .delegation,
                  call.result?.verdict == .succeeded,
                  call.result?.processID == nil else { return nil }
            if let count = call.result?.returnedMatches {
                return count == 0 ? "No matches returned" : "\(count) \(count == 1 ? "match" : "matches") returned"
            }
            return Self.specificAccomplishment(call)
        }
        let generic = successful.filter { call in
            call.result?.returnedMatches == nil && Self.specificAccomplishment(call) == nil
        }.count
        // The same accomplishment said three times is one accomplishment:
        // name each distinct one once, then a single consolidated
        // remainder. The arithmetic must still account for every call:
        // each named phrase stands for one call, and every other
        // succeeded call — repeats of a named accomplishment included —
        // falls into the remainder, so named + remainder always equals
        // the number of succeeded calls.
        var seen = Set<String>()
        let distinct = notable.filter { seen.insert($0).inserted }
        var pieces: [String] = []
        if distinct.isEmpty {
            if generic > 0 { pieces.append("\(generic) completed") }
        } else {
            pieces.append(contentsOf: distinct.prefix(3))
            let remainder = (notable.count - min(3, distinct.count)) + generic
            if remainder > 0 {
                pieces.append(remainder == 1 ? "1 more completed" : "\(remainder) more completed")
            }
        }
        if failed > 0 { pieces.append("\(failed) failed") }
        if unknown > 0 && !phase.open { pieces.append("\(unknown) unconfirmed") }
        if delegated > 0 { pieces.append(delegated == 1 ? "Delegated work" : "\(delegated) delegation requests accepted") }
        if launched > 0 { pieces.append(launched == 1 ? "Started a background task" : "Started \(launched) background tasks") }
        if pieces.isEmpty { return phase == .complete ? "Finished" : nil }
        return pieces.joined(separator: " · ")
    }

    /// Whether this execution earned a place in the Activity history.
    /// Evidence: the agent's own stated plan, work it delegated, a
    /// background process it launched, or one recorded operation that
    /// is neither plan bookkeeping nor the agent's internal machinery.
    /// A turn that only exchanged words never qualifies on its own;
    /// since every entry path (foreground, parked, restored and
    /// externally initiated) reduces into this same record, the rule
    /// is one rule, and the record is promoted — not duplicated — the
    /// moment real work appears.
    var eligible: Bool {
        // The agent declared work but ran no real tool (contract 2's
        // chat_only): a conversation, not an entry.
        if agentChatOnly == true { return false }
        // A completion the host reported itself (a finished
        // delegation or background process) is work evidence even
        // when the wake itself ran no calls.
        if completionKind == DelegationCompletion.displayKind || completionKind == DelegationCompletion.processKind { return true }
        if !(plan ?? []).isEmpty { return true }
        if !children.isEmpty || !processes.isEmpty { return true }
        // A status check of work that already exists (polling a
        // background process, reading its log) answers a question about
        // that work; it is not work of its own.
        let substantive = calls.filter { $0.planning != true && $0.housekeeping != true && $0.inspection != true }
        guard !substantive.isEmpty else { return false }
        // A question answered only by read-only status probes ("is my Mac
        // arm64?" -> uname) is a chat answer, not a task. A question that
        // needed real research (a search, a read, the web, an edit) or a
        // request phrased as a task still counts.
        if CocoCopy.isQuestion(titleSource),
           substantive.allSatisfy({ $0.operationKind == .command && StepEvidence.isReadOnlyProbe($0.invocation) }) {
            return false
        }
        return true
    }

    /// Render old and new work records from their saved call evidence. Do not
    /// copy the assistant's reply, promote plan items, or infer missing results.
    var retrospective: String? {
        guard !phase.open else { return nil }
        let visible = orderedCalls.filter { $0.planning != true && $0.housekeeping != true }
        guard !visible.isEmpty else { return nil }
        var phrases: [String] = []
        var completed = 0, failed = 0, unconfirmed = 0, launched = 0
        for call in visible {
            switch call.result?.verdict {
            case .succeeded:
                if call.result?.processID != nil { launched += 1; continue }
                completed += 1
                let action: String?
                if call.operationKind == .delegation {
                    action = "delegated part of the work"
                } else if let count = call.result?.returnedMatches {
                    let search = Self.specificAccomplishment(call)
                    let yield = count == 0 ? "no matches" : "\(count) \(count == 1 ? "match" : "matches")"
                    action = search.map { Self.lowerFirst($0) + ", which returned " + yield }
                        ?? "ran a search that returned \(yield)"
                } else {
                    action = Self.accomplishedPhrase(call).map(Self.lowerFirst)
                }
                if let action, phrases.count < 2, !phrases.contains(action) { phrases.append(action) }
            case .failed: failed += 1
            case .unknown, nil: unconfirmed += 1
            }
        }
        var sentences: [String] = []
        if !phrases.isEmpty { sentences.append("I " + phrases.joined(separator: " and ") + ".") }
        let remainder = completed - phrases.count
        if remainder > 0 {
            let more = phrases.isEmpty ? "" : " more"
            sentences.append("I completed \(remainder)\(more) \(remainder == 1 ? "step" : "steps").")
        }
        if launched > 0 { sentences.append("I started \(launched == 1 ? "a background task" : "\(launched) background tasks").") }
        if failed > 0 { sentences.append(failed == 1 ? "One step failed." : "\(failed) steps failed.") }
        if phase == .interrupted {
            sentences.append(unconfirmed > 0 ? "The run stopped before every step was confirmed." : "The run was stopped.")
        } else if unconfirmed > 0 {
            sentences.append(unconfirmed == 1 ? "One step's outcome was not confirmed." : "\(unconfirmed) step outcomes were not confirmed.")
        }
        return sentences.joined(separator: " ")
    }

    private static func lowerFirst(_ text: String) -> String {
        // Keep acronyms and names that start with two capitals.
        if text.count > 1, text.dropFirst().first?.isUppercase == true { return text }
        return text.prefix(1).lowercased() + text.dropFirst()
    }

    /// What one confirmed step accomplished, in past tense: the writer's
    /// fenced step title, a validated narration, or the step's own
    /// specific object. Nil for a step that says nothing specific.
    static func accomplishedPhrase(_ call: Call) -> String? {
        guard call.result?.verdict == .succeeded, call.result?.processID == nil else { return nil }
        if let copy = call.stepCopy, copy.matches(call) { return copy.title }
        if let specific = specificAccomplishment(call) { return specific }
        guard !isGenericDescription(call) else { return nil }
        return groundedDescription(call, period: false)
    }

    /// The history row's outcome line: what the settled work confirmed,
    /// in past tense, from its own steps (at most two, then a count).
    /// Nil when no step names a specific accomplishment.
    var outcomeLine: String? {
        guard !phase.open else { return nil }
        let visible = orderedCalls.filter { $0.planning != true && $0.housekeeping != true }
        var phrases: [String] = []
        var others = 0
        for call in visible where call.result?.verdict == .succeeded && call.result?.processID == nil {
            let phrase: String?
            if let count = call.result?.returnedMatches, call.stepCopy?.matches(call) != true {
                let yield = count == 0 ? "found no matches" : "found \(count) \(count == 1 ? "match" : "matches")"
                phrase = Self.accomplishedPhrase(call).map { "\($0) and \(yield)" } ?? "Searched and \(yield)"
            } else {
                phrase = Self.accomplishedPhrase(call)
            }
            guard let phrase else { others += 1; continue }
            if phrases.contains(phrase) { continue }
            if phrases.count < 2 { phrases.append(phrase) } else { others += 1 }
        }
        guard let first = phrases.first else { return nil }
        var line = first
        if phrases.count > 1 { line += " and " + Self.lowerFirst(phrases[1]) }
        return line
    }

    /// What this exact MAIN row did and what the host confirmed. The first
    /// line comes from the operation's own arguments (or the retrospective
    /// writer's fenced phrase when the immediate one carried no object);
    /// the second only from the recorded result. Raw command arguments,
    /// tool output, and free-form host summaries are not detail copy.
    func stepExplanation(_ row: UUID) -> [String]? {
        guard let call = calls.first(where: { $0.row == row && $0.planning != true && $0.housekeeping != true }) else { return nil }
        guard call.result != nil else {
            // No result yet: say what was attempted, and whether the work
            // is still running or already stopped without confirming it.
            let description = call.enriched ?? Self.groundedDescription(call) ?? "Operation: \(call.title)."
            let outcome = (phase == .running && call.started)
                ? "This step is still in progress."
                : "No outcome was confirmed for this step."
            return [description, outcome]
        }
        let description = call.enriched ?? Self.groundedDescription(call) ?? "Operation: \(call.title)."
        return [description, outcomeLine(for: call)]
    }

    /// The step detail page: what was done (with commands and paths as
    /// inline code), what the result showed, and small metadata. The
    /// writer's fenced bullets when they exist; otherwise plain, truthful
    /// sentences from the recorded result. Raw output is never shown.
    func stepDetail(_ row: UUID) -> StepDetail? {
        guard let call = calls.first(where: { $0.row == row && $0.planning != true && $0.housekeeping != true }) else { return nil }
        let running = call.result == nil && phase.open && call.started
        let action = StepEvidence.action(for: call, running: running)
        var bullets: [String] = []
        if let copy = call.stepCopy, copy.matches(call) {
            bullets = copy.bullets
            if bullets.isEmpty, let result = copy.result { bullets = [result] }
        }
        if bullets.isEmpty { bullets = StepEvidence.resultBullets(for: call, running: running, workOpen: phase.open) }
        var metadata: [String] = []
        if let duration = call.result?.durationSeconds, let text = HermesFormat.activityDuration(duration) { metadata.append(text) }
        if call.operationKind == .command, let code = call.result?.exitCode { metadata.append("Exit code \(code)") }
        var detail = StepDetail(action: action, bullets: bullets, metadata: metadata.isEmpty ? nil : metadata.joined(separator: " · "))
        detail.explanation = CocoCopy.stepExplanation(call, running: running)
        if let copy = call.stepCopy, copy.matches(call), !copy.bullets.isEmpty {
            detail.findings = copy.bullets.compactMap { CocoCopy.agentLine($0, limit: 140) }
                .filter { CocoCopy.isPlainFinding($0) }
        }
        if detail.findings.isEmpty, let finding = CocoCopy.stepFinding(call, workOpen: phase.open) {
            detail.findings = [finding]
        }
        detail.command = call.invocation
        detail.location = call.location
        return detail
    }

    /// The confirmed outcome of one step, stated only from its result: an
    /// exit code, a search yield, a launched process, a duration. Never
    /// from what the command was meant to do.
    private func outcomeLine(for call: Call) -> String {
        let result = call.result
        let elapsed = result?.durationSeconds.flatMap { duration -> String? in
            HermesFormat.activityDuration(duration)
        }
        let timing = elapsed.map { " in \($0)" } ?? ""
        let outcome: String
        switch result?.verdict {
        case .succeeded:
            if result?.processID != nil {
                outcome = "The background task was launched\(timing). Its launch does not confirm that it finished."
            } else if let count = result?.returnedMatches {
                let matches = count == 0 ? "no matches" : "\(count) \(count == 1 ? "match" : "matches")"
                outcome = "The search returned \(matches)\(timing)."
            } else if call.operationKind == .delegation {
                outcome = "The delegation request was accepted\(timing)."
            } else if call.operationKind == .reading {
                outcome = "The read completed\(timing)."
            } else if call.operationKind == .command, result?.exitCode == 0 {
                outcome = "The command exited with code 0\(timing)."
            } else {
                outcome = "The step completed\(timing)."
            }
        case .failed:
            if let code = result?.exitCode, code != 0 {
                outcome = "The command exited with code \(code)\(timing)."
            } else {
                outcome = "The step failed\(timing)."
            }
        case .unknown:
            outcome = "No outcome was confirmed for this step."
        case nil:
            outcome = "No outcome was confirmed for this step."
        }
        return outcome
    }

    /// The confirmed outcome a retrospective description must agree with,
    /// stated from the recorded result only. Nil while nothing is
    /// confirmed, so an unconfirmed step is never enriched.
    static func confirmedOutcome(_ call: Call) -> String? {
        guard let result = call.result, result.verdict != .unknown else { return nil }
        switch result.verdict {
        case .failed:
            if let code = result.exitCode, code != 0 { return "failed, exit code \(code)" }
            return "failed"
        case .succeeded:
            if let count = result.returnedMatches {
                return "succeeded, \(count) \(count == 1 ? "match" : "matches")"
            }
            return "succeeded"
        case .unknown:
            return nil
        }
    }

    /// The retrospective request for one completed step, or nil when the
    /// step already says what it did, carries no evidence of its own, or
    /// has no confirmed outcome. The intent is the task's established or
    /// deterministic title, never a claim about how it ended.
    static func enrichmentRequest(work: ActivityWork, call: Call) -> WorkNarration.Request? {
        guard call.planning != true, call.housekeeping != true,
              call.enriched == nil,
              let outcome = confirmedOutcome(call),
              isGenericDescription(call),
              !call.evidence.isEmpty,
              let title = work.taskTitle ?? work.deterministicTitle
        else { return nil }
        return WorkNarration.Request(purpose: .operation,
                                     intent: title,
                                     operation: call.title,
                                     kind: call.operationKind?.rawValue ?? "",
                                     context: [],
                                     evidence: call.evidence,
                                     outcome: outcome,
                                     retrospective: true)
    }

    /// Whether a retrospective result may land on this call: same work
    /// execution, same call and completion order, and the same confirmed
    /// outcome. A later correction, a re-execution or a second writer
    /// answer leaves the structured description untouched.
    static func enrichmentIsFenced(current: ActivityWork, execution: Execution?, callID: String,
                                  completionSequence: Int?, verdict: Verdict, exitCode: Int?,
                                  matches: Int?, text: String?) -> Bool {
        guard let text, !text.isEmpty else { return false }
        if let execution {
            guard current.execution?.matches(execution) == true else { return false }
        } else if current.execution != nil {
            return false
        }
        guard let index = current.calls.firstIndex(where: { $0.id == callID }) else { return false }
        let call = current.calls[index]
        guard call.completionSequence == completionSequence,
              call.enriched == nil,
              let result = call.result,
              result.verdict == verdict,
              result.exitCode == exitCode,
              result.returnedMatches == matches
        else { return false }
        return true
    }

    var dependentSummaries: [String] {
        var lines = children.keys.sorted().compactMap { id -> String? in
            guard let state = children[id] else { return nil }
            return "Delegate: " + (state == .unknown ? "outcome unconfirmed" : state == .timedOut ? "timed out" : state.rawValue)
        }
        lines += processes.keys.sorted().compactMap { id in
            guard let state = processes[id] else { return nil }
            return "Background task: " + (state == .unknown ? "outcome unconfirmed" : state.rawValue)
        }
        return lines
    }

    var titleEvidence: [String] {
        Array(orderedCalls.lazy.filter {
            $0.planning != true && $0.housekeeping != true && $0.specific == true
        }.prefix(5).map { $0.narrated ?? $0.title })
    }

    /// A normalized task title built from the operations themselves (a
    /// verb and its object), for work whose request names no task: a
    /// question, a remark, or no words at all.
    var operationTitle: String? {
        let all = orderedCalls.filter { $0.planning != true && $0.housekeeping != true }
        let substantive = all.filter { $0.inspection != true }
        // A read is often just setup. Prefer a substantive action if it
        // becomes known, without guessing the user's request from a filename.
        let call = substantive.first { [.editing, .lookup, .records, .connected].contains($0.operationKind) }
            ?? substantive.first ?? all.first
        if call?.inspection == true { return "Check on background work" }
        switch call?.operationKind {
        case .editing: return "Update project files"
        case .reading: return "Review project files"
        case .delegation: return "Delegate the work"
        case .search:
            if let call, call.specific, let parts = Self.verbParts(call.title), !parts.object.isEmpty {
                return WorkNarration.titleCandidate(parts.base + " " + parts.object) ?? "Search project records"
            }
            return "Search project records"
        case .lookup:
            return call?.evidence.contains("weather") == true ? "Check the weather" : "Search the web"
        case .records, .connected, .command:
            if let call, call.specific == true, let parts = Self.verbParts(call.title) {
                return WorkNarration.titleCandidate(parts.base + " " + parts.object)
            }
            return nil
        default: return nil
        }
    }

    /// The feed gets one readable progress or result phrase. The full set
    /// of operations and counts stays on the Activity detail screen.
    var feedResult: String? {
        guard phase == .complete, endNote == nil else { return nil }
        let confirmed = orderedCalls.filter {
            $0.planning != true && $0.housekeeping != true && $0.result?.verdict == .succeeded
                && $0.result?.processID == nil && $0.operationKind != .delegation
        }
        let preferred = confirmed.last { [.editing, .lookup, .records, .connected].contains($0.operationKind) }
        for call in ([preferred].compactMap { $0 } + confirmed.reversed()) {
            if let phrase = Self.specificAccomplishment(call) { return phrase }
            if let phrase = Self.groundedDescription(call, period: false), !Self.isGenericDescription(call) {
                return phrase
            }
        }
        return confirmed.isEmpty ? nil : "Completed the recorded steps"
    }

    func project(_ entry: inout ProfileActivity) {
        // One title, published once: the agent's (contract 2), else the
        // established one, else a goal from the request, else the goal of
        // the conversation's earlier work for a follow-up. A neutral
        // placeholder until then, never a tool name or the raw message;
        // only a settled record that never got a goal is named from its
        // own work. See CocoCopy.displayTitle.
        entry.title = CocoCopy.displayTitle(self)
        // A turn whose only calls are plan bookkeeping is a chat
        // turn with a plan, not a task with steps.
        entry.kind = calls.contains { $0.planning != true && $0.housekeeping != true } ? .task : .chat
        entry.paragraph = ""
        entry.complete = !phase.open
        if phase == .running || phase == .submitted {
            // Kept for existing callers; the calm row line the views
            // should show is `presentation.result` (CocoCopy.liveLine).
            entry.liveLabel = activityProgressLine
        } else {
            entry.liveLabel = nil
        }
        switch phase {
        case .submitted, .running, .complete: entry.outcome = nil
        case .paused: entry.outcome = "Paused"
        case .failed: entry.outcome = "Failed"
        case .interrupted: entry.outcome = "Stopped"
        case .unknown: entry.outcome = "Outcome unconfirmed"
        }
        if let endNote { entry.outcome = endNote }
        entry.summary = completionSummary ?? entry.outcome
            ?? (calls.isEmpty ? (phase == .complete ? "Finished" : "Thinking") : "Thinking")
        // Planning operations keep their underlying records but
        // never appear as steps: the plan is intent, not work done.
        let steps = orderedCalls.filter { $0.planning != true && $0.housekeeping != true }.map { call in
            let state: ProfileStep.StepState
            switch call.result?.verdict {
            case .succeeded: state = .done
            case .failed: state = .failed
            case .unknown: state = .pending
            case nil: state = phase == .running && call.started ? .current : .pending
            }
            // While a call runs, its title is the working label. Once it
            // has succeeded, the step is titled by what it accomplished,
            // in past tense, when the label has a past-tense form — the
            // same form the completion summary uses. Failures and
            // unconfirmed outcomes keep the working label; the detail
            // line carries their verdict. A retrospective enrichment
            // replaces a label that carried no object of its own.
            let working = call.narrated ?? call.title
            let immediateGeneric = Self.isGenericDescription(call)
            let settled = call.result?.verdict == .succeeded || call.result?.verdict == .failed
            let title: String
            let copy = call.stepCopy.flatMap { $0.matches(call) ? $0 : nil }
            if let copy {
                title = copy.title
            } else if call.result?.processID != nil {
                title = "Starting a background task"
            } else if call.result?.verdict == .failed, call.title == "Running exit check" {
                title = "Exit check failed"
            } else if let enriched = call.enriched, immediateGeneric || call.result?.verdict == .failed {
                title = enriched
            } else if call.narrated != nil, settled,
                      call.result?.verdict == .succeeded {
                // Live copy describes ongoing work; completion changes tense.
                // Preserve validated retrospective copy from older records.
                title = Self.narratedAccomplishment(call)
                    ?? Self.groundedDescription(call, period: false) ?? "Operation completed"
            } else if !settled {
                // Still running (or unconfirmed): the working label, not
                // a past-tense claim about a result that does not exist.
                title = working
            } else if settled, call.result?.verdict != .failed, let done = Self.accomplishment(working) {
                title = done
            } else if let description = Self.groundedDescription(call, period: false) {
                title = description
            } else if let narrated = call.narrated {
                title = narrated
            } else {
                title = call.title
            }
            var step = ProfileStep(id: call.row, toolID: call.id, title: title,
                                   detail: copy?.result ?? detail(for: call), state: state)
            step.headline = CocoCopy.stepHeadline(call)
            let found = CocoCopy.stepFinding(call, workOpen: phase.open)
            step.finding = found ?? copy.flatMap { $0.result.flatMap { CocoCopy.agentLine($0, limit: 100) } }.flatMap { CocoCopy.isPlainFinding($0) ? $0 : nil }
            return step
        }
        // Keep authorized commentary ordering; replace the tool projection by exact ID.
        let notes = entry.steps.filter { $0.isNote == true }
        let layout = entry.steps
        var pendingNotes = notes
        var projected: [ProfileStep] = []
        for (index, step) in steps.enumerated() {
            let boundary = layout.firstIndex { $0.toolID == step.toolID && $0.isNote != true }
            if let boundary {
                let before = Set(layout.prefix(boundary).filter { $0.isNote == true }.map(\.id))
                projected.append(contentsOf: pendingNotes.filter { before.contains($0.id) })
                pendingNotes.removeAll { before.contains($0.id) }
            } else if index == steps.count - 1 {
                projected.append(contentsOf: pendingNotes)
                pendingNotes.removeAll()
            }
            projected.append(step)
        }
        projected.append(contentsOf: pendingNotes)
        entry.steps = projected
    }
}

/// The wire/history adapter is shared by the foreground and parked sockets.
/// Replay enters here only, not the streaming ledger, prompt or approval paths.
/// The app's narration engine, installed by RootView for its store. Tests
/// install a stub-backed engine for the store they are exercising; stores
/// without an engine assert the deterministic derivation instead.
enum ActivityNarrationRuntime {
    private struct Binding {
        let engine: ActivityNarrationEngine
        weak let store: PresenceStore?
    }

    private static var bindings: [ObjectIdentifier: Binding] = [:]

    static func install(_ engine: ActivityNarrationEngine, for store: PresenceStore) {
        bindings[ObjectIdentifier(store)] = Binding(engine: engine, store: store)
        bindings = bindings.filter { $0.value.store != nil }
    }

    @MainActor static func installIfNeeded(for store: PresenceStore, writer: WorkNarrationWriter = OnDeviceWorkNarrationWriter(),
                                           refinementInterval: Duration = ActivityNarrationEngine.defaultRefinementInterval) {
        guard engine(for: store) == nil else { return }
        let engine = ActivityNarrationEngine(writer: writer, refinementInterval: refinementInterval) { [weak store] id, change in
            store?.updateWork(id, change)
        }
        engine.evidence = store
        install(engine, for: store)
    }

    @MainActor static func remove(for store: PresenceStore) {
        bindings[ObjectIdentifier(store)]?.engine.shutdown()
        bindings[ObjectIdentifier(store)] = nil
    }

    static func engine(for store: PresenceStore) -> ActivityNarrationEngine? {
        guard let binding = bindings[ObjectIdentifier(store)], binding.store === store else { return nil }
        return binding.engine
    }
}

@MainActor
extension PresenceStore {
    func newActivityWork(conversation: String, prompt: String, submission: String?, legacy: Bool) -> UUID {
        var entry = ProfileActivity(kind: .chat, title: "", summary: "", complete: false, conversation: conversation)
        var work = ActivityWork(submission: submission, intent: ActivityWork.intentTitle(prompt))
        work.objective = ActivityWork.objective(prompt)
        if legacy && submission == nil { work.reduce(.start) }
        // The host waking the agent about its own background work carries on
        // the task that started it.
        let continues = prompt.hasPrefix("[IMPORTANT: Background process") || prompt.hasPrefix("[ASYNC DELEGATION")
        // A message that opens with an attachment shows no words of its own
        // but is still his request.
        let asked = !prompt.isEmpty && !["{", "[", "```"].contains { prompt.hasPrefix($0) }
        if work.intent != nil || asked || continues, GoalTitle.fromRequest(work.titleSource) == nil {
            work.contextTitle = conversationContextTitle(conversation: conversation, before: activities.startIndex)
                ?? hostTitle(conversation: conversation, request: work.titleSource)
        }
        work.project(&entry)
        entry.work = work
        insertWork(entry)
        ActivityNarrationRuntime.engine(for: self)?.reconcile(record: entry.id, work: work)
        return entry.id
    }

    /// The host names a conversation as its first turn starts and pushes that
    /// name. Work whose own request names no goal ("it's still doing it")
    /// takes it when no earlier work here names one, held to the same gate as
    /// any title, and never over a title that has been shown.
    func noteConversationTitle(_ title: String, conversation: String) {
        hostTitles[conversation] = title
        guard let entry = activities.first(where: { $0.conversation == conversation && $0.work != nil }), let work = entry.work,
              work.phase.open, work.intent != nil, work.contextTitle == nil, work.titleShownAt == nil,
              work.titleOrigin != .hostIntent, GoalTitle.fromRequest(work.titleSource) == nil,
              let goal = hostTitle(conversation: conversation, request: work.titleSource) else { return }
        updateWork(entry.id) { $0.contextTitle = goal }
    }

    private func hostTitle(conversation: String?, request: String?) -> String? {
        guard let conversation, let title = hostTitles[conversation] else { return nil }
        // The host's name is already a finished title; only one too long for
        // a row is shortened.
        return GoalTitle.accept(title, request: request) ?? GoalTitle.accept(GoalTitle.imperative(title), request: request)
    }

    /// The goal of the most recent earlier work in the same conversation
    /// that has one. `before` is the first index older than the record.
    func conversationContextTitle(conversation: String?, before start: Int) -> String? {
        guard start < activities.endIndex else { return nil }
        for entry in activities[start...] where entry.conversation == conversation {
            guard let work = entry.work, work.eligible else { continue }
            if let title = CocoCopy.establishedTitle(work) ?? (work.phase.open ? nil : CocoCopy.resultTitle(work) ?? CocoCopy.evidenceTitle(work)) {
                return title
            }
        }
        return nil
    }

    private func insertWork(_ entry: ProfileActivity) {
        activities.insert(entry, at: 0)
        if activities.count > 300, let index = activities.lastIndex(where: { $0.complete }) {
            activities.remove(at: index)
        }
    }

    func updateWork(_ id: UUID, _ change: (inout ActivityWork) -> Void) {
        guard let index = activities.firstIndex(where: { $0.id == id }), var work = activities[index].work else { return }
        let old = work
        change(&work)
        if work.contextTitle == nil, work.intent != nil, work.titleOrigin != .hostIntent, work.titleShownAt == nil,
           GoalTitle.fromRequest(work.titleSource) == nil {
            // A request that loaded late (history repair, a run started on
            // Desktop) may be a follow-up: titled by its conversation.
            work.contextTitle = conversationContextTitle(conversation: activities[index].conversation, before: index + 1)
        }
        work.markTitleShownIfVisible()
        guard work != old else { return }
        var entry = activities[index]
        work.project(&entry)
        entry.work = work
        activities[index] = entry
        ActivityNarrationRuntime.engine(for: self)?.reconcile(record: id, work: work)
    }

    func bindWork(conversation: String, submission: String, admission: String) -> UUID? {
        guard let local = activities.first(where: { $0.conversation == conversation && $0.work?.submission == submission }) else { return nil }
        let remote = activities.first {
            $0.conversation == conversation && $0.id != local.id && $0.work?.execution?.admission == admission
        }
        return bind(local: local.id, remote: remote?.id, admission: admission)
    }

    private func bind(local: UUID, remote: UUID?, admission: String?) -> UUID {
        let source = remote.flatMap { activity($0) }
        updateWork(local) { work in
            if let source = source?.work { work.merge(source) }
            if let admission { work.admission = admission }
        }
        if let source {
            let notes = source.steps.filter { $0.isNote == true }
            if !notes.isEmpty { update(local) { $0.steps.append(contentsOf: notes) } }
            activities.removeAll { $0.id == source.id }
        }
        return local
    }

    // MARK: Internal continuations — parent ownership

    /// The structured display kind when a `message.start` opens an
    /// internal continuation turn rather than a user's: the wake a
    /// delegated child's completion or a background process's exit
    /// opens on the host, or the host's own machinery. Recognised
    /// only by the host's own kinds, never by what the text says.
    static func continuationKind(_ payload: [String: Any]) -> String? {
        guard let kind = payload["display_kind"] as? String else { return nil }
        let known = DelegationCompletion.machineryKinds.union([DelegationCompletion.displayKind,
                                                               DelegationCompletion.processKind])
        return known.contains(kind) ? kind : nil
    }

    /// The record an internal continuation belongs to, resolved by
    /// ownership identity alone: the one record in this conversation
    /// that owns the delegated child (or the background process)
    /// whose completion the host is reporting and has not yet handed
    /// to a wake. One candidate or none — recency, titles and the
    /// open chat never associate work. A model switch is host
    /// machinery that belongs to no task and never binds.
    func continuationParent(conversation: String, kind: String, payload: [String: Any] = [:]) -> (record: UUID, consumed: [String])? {
        guard kind != "model_switch" else { return nil }
        let wantsProcess = kind == DelegationCompletion.processKind
        var candidates: [(UUID, [String])] = []
        // Lost track: after the app was backgrounded or the socket dropped,
        // a still-running child or process became .unknown (or stayed
        // live). Its completion still belongs to the record that owns it.
        var outstanding: [(UUID, [String])] = []
        var named: [(UUID, [String])] = []
        let report = ((payload["text"] as? String) ?? "") + " " + ((payload["display_text"] as? String) ?? "")
        for entry in activities where entry.conversation == conversation {
            guard let work = entry.work else { continue }
            let consumed = Set(work.consumedCompletions ?? [])
            let terminal: [String]
            let open: [String]
            if wantsProcess {
                terminal = work.processes.filter { [.exited, .failed, .interrupted].contains($0.value) }
                    .keys.filter { !consumed.contains("p:\($0)") }
                open = work.processes.filter { [.launched, .running, .unknown].contains($0.value) }
                    .keys.filter { !consumed.contains("p:\($0)") }
                // The host's report names the process it finished: exact
                // ownership, never a guess from recency or wording.
                let mentioned = (terminal + open).filter { $0.count >= 6 && report.contains($0) }
                if !mentioned.isEmpty { named.append((entry.id, mentioned.map { "p:\($0)" })) }
            } else {
                terminal = work.children.filter { [.completed, .failed, .interrupted, .timedOut].contains($0.value) }
                    .keys.filter { !consumed.contains($0) }
                open = work.children.filter { [.requested, .running, .paused, .unknown].contains($0.value) }
                    .keys.filter { !consumed.contains($0) }
            }
            if !terminal.isEmpty {
                candidates.append((entry.id, terminal.map { wantsProcess ? "p:\($0)" : $0 }))
            }
            if !open.isEmpty {
                outstanding.append((entry.id, open.map { wantsProcess ? "p:\($0)" : $0 }))
            }
        }
        if named.count == 1 { return (named[0].0, named[0].1) }
        if candidates.count == 1 { return (candidates[0].0, candidates[0].1) }
        // Exactly one record owns outstanding delegated work (or a
        // background process) and none owns an unreported finished one:
        // ownership, not guesswork. Two owners, or none, never bind.
        if candidates.isEmpty, named.isEmpty, outstanding.count == 1,
           [DelegationCompletion.displayKind, DelegationCompletion.processKind, "internal_notification"].contains(kind) {
            return (outstanding[0].0, outstanding[0].1)
        }
        return nil
    }

    /// Binds an internal continuation turn to the record that owns
    /// its completed child or process: the wake's execution joins the
    /// record's identity (so its later frames reduce here, across
    /// parking and restore), the consumed completion is recorded so
    /// one wake never binds twice, and the host's completion card is
    /// kept on the parent for its detail.
    func bindContinuation(_ execution: ActivityWork.Execution?, to record: UUID,
                          consuming ids: [String], kind: String, payload: [String: Any]) {
        updateWork(record) { work in
            work.reduce(.continuing(execution))
            let seen = Set(work.consumedCompletions ?? [])
            work.consumedCompletions = Array(seen.union(ids)).sorted()
            // A child or process we lost track of (backgrounded, dropped
            // socket) is settled only by the host's own card numbers:
            // an exit code, or a failed count of zero or all.
            guard let card = DelegationCompletion.from(start: payload) else { return }
            for id in ids {
                if id.hasPrefix("p:") {
                    let process = String(id.dropFirst(2))
                    if let code = card.exitCode { work.reduce(.process(process, code == 0 ? .exited : .failed)) }
                } else if card.process != true, let failed = card.failedCount,
                          let state = work.children[id], [.requested, .running, .paused, .unknown].contains(state) {
                    if failed == 0 { work.reduce(.child(id, .completed)) }
                    else if let total = card.taskCount, failed == total { work.reduce(.child(id, .failed)) }
                }
            }
        }
        stampCompletion(record, kind: kind, payload: payload)
    }

    /// A completion turn that no parent record owns — an
    /// independently initiated background job, or ownership evidence
    /// the host did not send — keeps its own entry: titled and
    /// reported by the host's structured card, never by a generic
    /// fallback, and marked as the work it is.
    func stampCompletion(_ record: UUID, kind: String, payload: [String: Any]) {
        let completion = DelegationCompletion.from(start: payload)
        updateWork(record) { work in
            work.completionKind = kind
            if work.completionReport == nil, let report = completion?.report {
                work.completionReport = String(report.prefix(2000))
            }
            // Only a genuine completion card titles anything, and only
            // a record with no task of its own: a parent keeps its own
            // intent and narration, and host machinery keeps the
            // generic presentation rather than borrowing a name.
            if work.narratedTitle == nil, work.intent == nil,
               kind == DelegationCompletion.displayKind || kind == DelegationCompletion.processKind {
                let honest = completion.flatMap { WorkNarration.acceptHostTitle($0.title) }
                    ?? (kind == DelegationCompletion.processKind ? "Background process finished"
                        : DelegationCompletion.fallbackTitle)
                work.narratedTitle = honest
            }
        }
    }

    /// Applies a single host frame. The preferred record is only a legacy
    /// connection's active turn fallback; canonical frames must name execution.
    @discardableResult
    func applyActivity(_ event: [String: Any], conversation: String, session: String?,
                       canonical: Bool, preferred: UUID?, replay: Bool = false) -> UUID? {
        guard let type = event["type"] as? String else { return nil }
        let eventSession = event["session_id"] as? String
        if let eventSession, eventSession != session { return nil }
        if canonical && eventSession == nil { return nil }
        let p = event["payload"] as? [String: Any] ?? [:]
        let seq = event["seq"] as? Int
        let epoch = event["replay_epoch"] as? String
        let authority = event["authority_epoch"] as? Int
        let generation = event["execution_generation"] as? Int ?? p["execution_generation"] as? Int
        let admission = event["admission_id"] as? String
        let execution: ActivityWork.Execution? = authority.flatMap { authority in
            generation.map { .init(authority: authority, generation: $0, admission: admission) }
        }
        // Session authority validation (ChatGPT reply 7): the
        // session's authoritative epoch is established by the host
        // snapshot on attach or by a message.start — the frame that
        // begins a (new) execution. A plan event is validated
        // against it and never establishes or moves it: a delayed
        // todo.updated from an obsolete epoch is rejected here,
        // however high its sequence, instead of being stored as
        // pending or applied. Legacy frames (canonical == false)
        // skip this entirely and keep their existing behavior.
        if canonical, let authority {
            if type == "todo.updated" {
                if let established = sessionPlanAuthority[conversation], established != authority {
                    return nil
                }
            } else if type == "message.start" {
                sessionPlanAuthority[conversation] = authority
            }
        }
        let receipt = p["persisted_turn"] as? [String: Any]
        let submission = receipt?["submission_id"] as? String
        let turn = p["turn_id"] as? String
        if ActivityWork.isHostIntentEvent(type) {
            if canonical, let authority, let established = sessionPlanAuthority[conversation], established != authority {
                return nil
            }
            if let seq, let epoch {
                if let seen = seenHostIntentSeq[conversation], seen.epoch == epoch, seq <= seen.seq {
                    return nil
                }
                seenHostIntentSeq[conversation] = (epoch, seq)
            }
            guard let hostIntent = ActivityWork.parseHostIntent(p) else { return nil }
            let scoped = activities.filter { $0.conversation == conversation && $0.work != nil }
            var intentTarget: UUID?
            if let execution {
                let identified = scoped.filter { entry in
                    guard let work = entry.work else { return false }
                    return work.execution?.matches(execution) == true
                        || work.continuations?.contains { $0.matches(execution) } == true
                }
                if identified.count == 1 { intentTarget = identified.first?.id }
            }
            if intentTarget == nil, let turnID = hostIntent.turnID ?? turn {
                intentTarget = scoped.first { $0.work?.legacyTurn == turnID }?.id
            }
            if intentTarget == nil, let preferred,
               let local = scoped.first(where: { $0.id == preferred }),
               let work = local.work, work.phase.open {
                intentTarget = preferred
            }
            if intentTarget == nil {
                let open = scoped.filter { $0.work?.phase.open == true }
                if open.count == 1 { intentTarget = open.first?.id }
            }
            if let intentTarget, let record = activity(intentTarget)?.work {
                if record.phase.confirmedEnd {
                    // Contract 2's ended frame carries the agent's words
                    // about how the turn went. It normally precedes
                    // message.complete, but a late one for the same
                    // execution may still add them; it never reopens or
                    // retitles the settled record.
                    let lateWords = hostIntent.stage == "ended" || hostIntent.result != nil || hostIntent.chatOnly
                    let allowReplayUpdate = replay && seq != nil && (record.phaseSequence == nil || seq! > record.phaseSequence!)
                    guard allowReplayUpdate || lateWords else { return nil }
                }
                updateWork(intentTarget) { work in
                    work.applyHostIntent(hostIntent, sequence: seq, epoch: epoch, eventAuthority: authority)
                }
                return intentTarget
            }
            if !replay {
                prunePendingHostIntents()
                pendingHostIntents[conversation] = ActivityWork.PendingHostIntent(
                    intent: hostIntent, sequence: seq, epoch: epoch, execution: execution
                )
            }
            return nil
        }
        let action: ActivityWork.Action
        switch type {
        case "message.start": action = .start
        case "todo.updated":
            action = .planUpdated(ActivityWork.plan(fromTodos: p["todos"] as? [[String: Any]] ?? []))
        case "tool.start", "tool.complete":
            guard let call = ActivityWork.callID(p) else { return nil }
            let operation = ActivityWork.operation(name: p["name"] as? String ?? "", args: p["args"] as? [String: Any])
            action = type == "tool.start" ? .callStarted(call, operation.label, operation: operation)
                : .callFinished(call, operation.label, .decode(p, legacyCompletion: !canonical), wire: true, operation: operation)
        case "session.info":
            if p["status"] as? String == "paused" || p["paused"] as? Bool == true {
                action = .ending(.paused, userRow: nil)
            } else {
                guard let running = p["running"] as? Bool else { return nil }
                action = running ? .start : .idle
            }
        case "message.complete":
            let status = (p["status"] as? String)?.lowercased()
            let phase: ActivityWork.Phase
            switch status {
            case "complete", "completed", "success": phase = p["paused"] as? Bool == true ? .paused : .complete
            case "error", "failed": phase = .failed
            case "interrupted", "cancelled", "canceled", "stopped": phase = .interrupted
            case "paused", "waiting": phase = .paused
            default: phase = p["paused"] as? Bool == true ? .paused : .unknown
            }
            let row = receipt?["user_row_id"].flatMap { HermesChat.rowIdentity(["row_id": $0]) }
            action = .ending(phase, userRow: row)
        case "error": action = .ending(.failed, userRow: nil)
        case "subagent.spawn_requested", "subagent.start", "subagent.complete":
            guard let child = p["subagent_id"] as? String, !child.isEmpty else { return nil }
            let state: ActivityWork.ChildState
            if type == "subagent.spawn_requested" { state = .requested }
            else if type == "subagent.start" { state = .running }
            else {
                switch ((p["status"] ?? p["outcome"]) as? String)?.lowercased() {
                case "completed", "complete", "success": state = .completed
                case "failed", "error": state = .failed
                case "timeout", "timed_out": state = .timedOut
                case "interrupted", "cancelled", "canceled": state = .interrupted
                case "paused": state = .paused
                default: state = .unknown
                }
            }
            action = .child(child, state)
        default: return nil
        }
        let scoped = activities.filter { $0.conversation == conversation && $0.work != nil }
        var target: UUID?
        if canonical && execution == nil {
            // A child can outlive its parent's execution. The host then deliberately
            // removes the execution stamp. Only its known child identity can join it.
            guard case .child(let child, _) = action else { return nil }
            let parents = scoped.filter { $0.work?.children[child] != nil }
            guard parents.count == 1 else { return nil }
            target = parents.first?.id
        } else if let execution {
            let identified = scoped.filter { entry in
                guard let work = entry.work else { return false }
                return work.execution?.matches(execution) == true
                    || work.continuations?.contains { $0.matches(execution) } == true
            }
            guard identified.count <= 1 else { return nil }
            let remote = identified.first
            let local = scoped.first {
                guard let work = $0.work else { return false }
                return (submission != nil && work.submission == submission)
                    || (admission != nil && work.admission == admission && work.execution == nil)
            }
            if let local, let existing = local.work?.execution, !existing.matches(execution) { return nil }
            if let local, let remote, local.id != remote.id {
                target = bind(local: local.id, remote: remote.id, admission: admission)
            } else { target = local?.id ?? remote?.id }
            if target == nil && replay {
                let owners = scoped.filter { entry in
                    guard let work = entry.work, work.execution == nil, work.submission == nil else { return false }
                    switch action {
                    case .callStarted(let id, _, _), .callFinished(let id, _, _, _, _): return work.calls.contains { $0.id == id }
                    case .ending(_, let user): return user != nil && work.userRow == user
                    default: return false
                    }
                }
                if owners.count == 1 { target = owners.first?.id }
            }
            if target == nil {
                // An internal continuation — a delegated child's
                // completion callback, a background process's exit
                // report, a wake — is not a new task. It belongs to
                // the record that owns the child or process whose
                // completion the host is reporting, and joins it by
                // that identity alone: one candidate or none, on
                // replay exactly as live.
                if type == "message.start", let kind = Self.continuationKind(p),
                   let parent = continuationParent(conversation: conversation, kind: kind, payload: p) {
                    bindContinuation(execution, to: parent.record, consuming: parent.consumed,
                                     kind: kind, payload: p)
                    target = parent.record
                } else {
                    // A stale/ambient status frame cannot create or settle work,
                    // and a plan update never creates a record either: it is
                    // retained as pending below until its record appears.
                    guard !replay, type != "session.info" else { return nil }
                    if type != "todo.updated" {
                        target = newActivityWork(conversation: conversation, prompt: "", submission: nil, legacy: false)
                        if let kind = Self.continuationKind(p) {
                            stampCompletion(target!, kind: kind, payload: p)
                        }
                    }
                }
            }
        } else {
            guard !replay else { return nil }
            if let turn { target = scoped.first { $0.work?.legacyTurn == turn && $0.work?.execution == nil }?.id }
            // A completion for a call this record already holds may land
            // after the turn's ending reduced the phase: while the session
            // still runs, the chat keeps this record as the preferred
            // target precisely so that exact finish counts. Once the chat
            // has closed the record (no preferred target), the same frame
            // stays ignored.
            let exactFinish: Bool = {
                guard case .callFinished(let id, _, _, _, _) = action,
                      let work = scoped.first(where: { $0.id == preferred })?.work else { return false }
                return work.calls.contains { $0.id == id && $0.result == nil }
            }()
            if target == nil, let preferred, let local = scoped.first(where: { $0.id == preferred }),
               let work = local.work, work.execution == nil, work.phase.open || exactFinish,
               turn == nil || work.legacyTurn == nil || work.legacyTurn == turn {
                // A pre-admission idle frame cannot settle the optimistic entry.
                if case .idle = action, work.phase == .submitted { return nil }
                target = preferred
            }
            if target == nil {
                guard type == "message.start" || type == "tool.start" else { return nil }
                if type == "message.start", let kind = Self.continuationKind(p),
                   let parent = continuationParent(conversation: conversation, kind: kind, payload: p) {
                    bindContinuation(nil, to: parent.record, consuming: parent.consumed,
                                     kind: kind, payload: p)
                    target = parent.record
                } else {
                    target = newActivityWork(conversation: conversation, prompt: "", submission: nil, legacy: true)
                    if type == "message.start", let kind = Self.continuationKind(p) {
                        stampCompletion(target!, kind: kind, payload: p)
                    }
                }
            }
        }
        // A plan update with no record yet is retained as pending,
        // keyed to its own execution (or legacy turn), and lands when
        // that record appears. It never creates a record and never
        // leaks into an unrelated execution.
        let pendingKey = Self.pendingPlanKey(conversation: conversation, execution: execution, turn: turn)
        if case .planUpdated(let newPlan) = action, target == nil {
            if let pendingKey {
                // Pending plans are bounded and expiring: an update
                // whose record never appears is live evidence with a
                // short life, not an accumulating archive.
                prunePendingActivityPlans()
                let pending = ActivityWork.PendingPlan(plan: newPlan, sequence: seq, execution: execution, turn: turn)
                if let existing = pendingActivityPlans[pendingKey],
                   let existingSeq = existing.sequence, let newSeq = seq, newSeq <= existingSeq {
                    // An older pending snapshot never overwrites a newer one.
                } else {
                    pendingActivityPlans[pendingKey] = pending
                    prunePendingActivityPlans()
                }
            }
            return nil
        }
        guard let target else { return nil }
        updateWork(target) { work in
            if let seq, let epoch, work.replayEpoch == epoch,
               case .idle = action, let start = work.startSequence, seq <= start { return }
            if let execution, work.execution == nil || (work.execution?.admission == nil && execution.admission != nil),
               // A bound continuation keeps the record's own execution
               // identity; its wake is already a member of the record.
               work.continuations?.contains(where: { $0.matches(execution) }) != true {
                // A plan event never binds an execution either: it
                // must not establish its own authority on a record
                // that has none yet. Non-plan frames bind as before.
                if case .planUpdated = action {
                    if work.execution != nil { work.execution = execution }
                } else {
                    work.execution = execution
                }
            }
            if execution == nil, work.legacyTurn == nil { work.legacyTurn = turn }
            if work.submission == nil { work.submission = submission }
            if case .ending(.complete, _) = action, let reported = Self.reportedResult(p) {
                // The agent's reply is evidence of what it claims, not of
                // what happened. Recorded before the ending so the final
                // narration sees both at once.
                work.reportedResult = reported
            }
            work.reduce(action, sequence: seq, epoch: epoch,
                        planEventAuthority: authority)
        }
        if let pendingKey, let pending = pendingActivityPlans[pendingKey] {
            if Date().timeIntervalSince(pending.receivedAt) >= Self.pendingPlanLifetime {
                // Expired before its record appeared: drop it rather
                // than landing a stale phase on a fresh execution.
                pendingActivityPlans.removeValue(forKey: pendingKey)
                return target
            }
            let record = activity(target)?.work
            let executionMatches = pending.execution == nil
                || (record?.execution.map { pending.execution!.matches($0) } ?? false)
            let turnMatches = pending.turn == nil || record?.legacyTurn == nil || record?.legacyTurn == pending.turn
            // A pending plan from an obsolete epoch can never drain
            // into the current session's execution, even if its key
            // somehow matches: the session's established authority
            // decides, not the pending update's own claim.
            let authorityMatches = pending.execution == nil
                || sessionPlanAuthority[conversation] == nil
                || sessionPlanAuthority[conversation] == pending.execution!.authority
            if executionMatches && turnMatches && authorityMatches {
                pendingActivityPlans.removeValue(forKey: pendingKey)
                if case .planUpdated = action {
                    // The live update just applied is at least as new.
                } else {
                    updateWork(target) { work in
                        work.reduce(.planUpdated(pending.plan), sequence: pending.sequence,
                                    planEventAuthority: pending.execution?.authority)
                    }
                }
            } else if !authorityMatches {
                pendingActivityPlans.removeValue(forKey: pendingKey)
            }
        }
        if let pendingIntent = pendingHostIntents[conversation] {
            if Date().timeIntervalSince(pendingIntent.receivedAt) >= Self.pendingPlanLifetime {
                pendingHostIntents.removeValue(forKey: conversation)
            } else if let record = activity(target)?.work, !record.phase.confirmedEnd {
                let executionMatches = pendingIntent.execution == nil
                    || (record.execution.map { pendingIntent.execution!.matches($0) } ?? false)
                let turnMatches = pendingIntent.intent.turnID == nil
                    || record.legacyTurn == nil
                    || record.legacyTurn == pendingIntent.intent.turnID
                let authorityMatches = pendingIntent.execution == nil
                    || sessionPlanAuthority[conversation] == nil
                    || sessionPlanAuthority[conversation] == pendingIntent.execution!.authority
                if executionMatches && turnMatches && authorityMatches {
                    pendingHostIntents.removeValue(forKey: conversation)
                    updateWork(target) { work in
                        work.applyHostIntent(pendingIntent.intent,
                                             sequence: pendingIntent.sequence,
                                             epoch: pendingIntent.epoch,
                                             eventAuthority: pendingIntent.execution?.authority)
                    }
                } else if !authorityMatches {
                    pendingHostIntents.removeValue(forKey: conversation)
                }
            }
        }
        return target
    }

    func recordSteering(for id: UUID, instruction: String, revisedTitle: String? = nil) {
        updateWork(id) { work in
            work.applySteering(instruction: instruction, revisedTitle: revisedTitle)
        }
    }

    func prunePendingHostIntents(now: Date = Date()) {
        pendingHostIntents = pendingHostIntents.filter {
            now.timeIntervalSince($0.value.receivedAt) < Self.pendingPlanLifetime
        }
        while pendingHostIntents.count > Self.pendingPlanLimit,
              let oldest = pendingHostIntents.min(by: { $0.value.receivedAt < $1.value.receivedAt })?.key {
            pendingHostIntents.removeValue(forKey: oldest)
        }
    }

    /// The bounded, redacted final reply of a completed turn, or nil when
    /// the host withheld it (a suppression marker, an internal turn).
    static func reportedResult(_ payload: [String: Any]) -> String? {
        guard let text = payload["text"] as? String,
              let visible = SilenceProjection.final(text, origin: SilenceProjection.origin(from: payload)) else { return nil }
        return ActivityRedaction.text(visible, limit: 320)
    }

    /// A pending plan lives at most ten minutes and the store holds
    /// at most twenty of them (oldest evicted first): unmatched
    /// updates must never accumulate indefinitely.
    static let pendingPlanLifetime: TimeInterval = 600
    static let pendingPlanLimit = 20

    func prunePendingActivityPlans(now: Date = Date()) {
        pendingActivityPlans = pendingActivityPlans.filter {
            now.timeIntervalSince($0.value.receivedAt) < Self.pendingPlanLifetime
        }
        while pendingActivityPlans.count > Self.pendingPlanLimit,
              let oldest = pendingActivityPlans.min(by: { $0.value.receivedAt < $1.value.receivedAt })?.key {
            pendingActivityPlans.removeValue(forKey: oldest)
        }
    }

    static func pendingPlanKey(conversation: String, execution: ActivityWork.Execution?, turn: String?) -> String? {
        if let execution {
            return "\(conversation)|exec|\(execution.authority)|\(execution.generation)|\(execution.admission ?? "")"
        }
        if let turn { return "\(conversation)|turn|\(turn)" }
        return "\(conversation)|legacy"
    }

    /// Host history is a repair source, not a second Activity ledger. Join by
    /// durable user row or exact call IDs. Never refill a turn by position alone.
    func reconcileActivityHistory(_ rows: [[String: Any]], conversation: String) {
        struct Group {
            var user: String?
            var intent: String?
            var objective: String? = nil
            var ids: [String] = []
            var starts: [String: [String: Any]] = [:]
            var results: [String: [String: Any]] = [:]
            var ambiguous: Set<String> = []
            mutating func add(_ id: String) { if !ids.contains(id) { ids.append(id) } }
        }
        var groups = [Group()]
        for row in rows {
            switch row["role"] as? String {
            case "user":
                // Internal follow-ups are scope boundaries, never user intent.
                let ordinary = row["display_kind"] == nil || row["display_kind"] as? String == "user"
                let text = (row["display_content"] ?? row["content"] ?? row["text"]) as? String
                groups.append(Group(user: HermesChat.rowIdentity(row), intent: ordinary ? text.flatMap(ActivityWork.intentTitle) : nil,
                                    objective: ordinary ? text.flatMap(ActivityWork.objective) : nil))
            case "assistant":
                for call in row["tool_calls"] as? [[String: Any]] ?? [] {
                    guard let id = call["id"] as? String, !id.isEmpty,
                          let fn = call["function"] as? [String: Any] else { continue }
                    groups[groups.count - 1].add(id)
                    if groups[groups.count - 1].starts[id] != nil {
                        groups[groups.count - 1].ambiguous.insert(id)
                    }
                    groups[groups.count - 1].starts[id] = fn
                }
            case "tool":
                if let id = row["tool_call_id"] as? String, !id.isEmpty {
                    groups[groups.count - 1].add(id)
                    if groups[groups.count - 1].results[id] != nil {
                        groups[groups.count - 1].ambiguous.insert(id)
                    }
                    groups[groups.count - 1].results[id] = row
                }
            default: break
            }
        }
        // Count ownership across the entire conversation and supplied
        // history, not just the candidate records. Reused IDs are ambiguous.
        var historyOwners: [String: Int] = [:]
        var userOwners: [String: Int] = [:]
        for group in groups {
            for id in group.ids { historyOwners[id, default: 0] += 1 }
            if let user = group.user { userOwners[user, default: 0] += 1 }
        }
        for group in groups {
            let ids = Set(group.ids.filter { historyOwners[$0] == 1 && !group.ambiguous.contains($0) })
            let scoped = activities.filter { $0.conversation == conversation && $0.work != nil }
            var occupancy: [String: Int] = [:]
            for match in scoped {
                for call in match.work?.calls ?? [] { occupancy[call.id, default: 0] += 1 }
            }
            let direct = scoped.filter { group.user != nil && $0.work?.userRow == group.user }
            if direct.count > 1 || (group.user.map { userOwners[$0] != 1 } ?? false) { continue }
            let matches = direct.isEmpty ? scoped.filter { entry in
                guard let work = entry.work, group.user == nil || work.userRow == nil else { return false }
                return work.calls.contains { ids.contains($0.id) && occupancy[$0.id] == 1 }
            } : direct
            for entry in matches {
                updateWork(entry.id) { work in
                    let existing = Set(work.calls.map(\.id))
                    let ownsGroup = matches.count == 1 && group.user != nil
                    if ownsGroup {
                        work.userRow = work.userRow ?? group.user
                        work.intent = work.intent ?? group.intent
                        work.objective = work.objective ?? group.objective
                    }
                    for id in group.ids where ids.contains(id) {
                        // An existing call needs unique ownership. A new
                        // call can join only a uniquely matched user turn
                        // and must not already belong to another record.
                        guard existing.contains(id) ? occupancy[id] == 1
                              : (ownsGroup && occupancy[id] == nil) else { continue }
                        let fn = group.starts[id]
                        let name = fn?["name"] as? String ?? ""
                        let args = (fn?["arguments"] as? String).flatMap { text -> [String: Any]? in
                            guard text.utf8.count <= 65_536 else { return nil }
                            return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
                        }
                        let operation = ActivityWork.operation(name: name, args: args ?? fn?["arguments"] as? [String: Any])
                        if fn != nil { work.reduce(.callStarted(id, operation.label, operation: operation)) }
                        if let row = group.results[id] {
                            var result = row
                            if !name.isEmpty { result["name"] = name }
                            result["result"] = row["result"] ?? row["content"]
                            work.reduce(.callFinished(id, operation.label, .decode(result), wire: false,
                                                      operation: fn == nil ? nil : operation))
                        }
                    }
                }
            }
        }
    }

    func activityReplayCursors(conversation: String, epoch: String, through: Int) -> [Int] {
        let records = activities.filter { $0.conversation == conversation }.compactMap(\.work)
        let anchors = records.compactMap { work -> Int? in
            guard work.phase.open || work.phase == .unknown || work.calls.contains(where: { $0.result?.verdict != .succeeded && $0.result?.verdict != .failed })
                    || work.children.values.contains(where: { $0 == .running || $0 == .requested || $0 == .unknown }) else { return nil }
            if work.replayEpoch == epoch, let first = work.replayFrom, first < through { return first }
            if work.execution == nil { return 0 }
            return nil
        }
        guard let first = anchors.min(), let last = anchors.max() else { return [] }
        return first == last ? [first] : [first, last]
    }

    func reconcileActivityReplay(_ events: [[String: Any]], conversation: String, session: String) {
        let ordered = events.sorted { ($0["seq"] as? Int ?? 0) < ($1["seq"] as? Int ?? 0) }
        // A later receipt can identify a local submission even when its start was missed.
        for event in ordered where event["type"] as? String == "message.complete" {
            applyActivity(event, conversation: conversation, session: session, canonical: true, preferred: nil, replay: true)
        }
        for event in ordered {
            applyActivity(event, conversation: conversation, session: session, canonical: true, preferred: nil, replay: true)
        }
    }

    func activityAtSnapshot(conversation: String, authority: Int, generation: Int,
                            running: Bool, epoch: String?, sequence: Int?) -> UUID? {
        // The snapshot comes from the host's session reply on
        // attach — the authoritative source for the session's
        // current epoch. This (and a message.start) is what
        // establishes the authority plan events are validated
        // against; reconnection/restoration re-establish it here.
        sessionPlanAuthority[conversation] = authority
        let candidate = ActivityWork.Execution(authority: authority, generation: generation, admission: nil)
        let matches = activities.filter { $0.conversation == conversation && $0.work?.execution?.matches(candidate) == true }
        guard matches.count <= 1 else { return nil }
        if let known = matches.first {
            updateWork(known.id) { work in
                guard work.replayEpoch == nil || work.replayEpoch == epoch else { return }
                if running, work.phase == .unknown || work.phase == .submitted {
                    if (work.latestRunningSequence ?? 0) <= (sequence ?? 0),
                       (work.phaseSequence ?? 0) <= (sequence ?? 0), (work.idleSequence ?? 0) <= (sequence ?? 0) {
                        work.idleSequence = nil
                        work.phaseSequence = nil
                        work.reduce(.start, sequence: sequence, epoch: epoch)
                    }
                } else if !running, work.phase == .running,
                          (work.startSequence ?? 0) <= (sequence ?? 0) {
                    work.reduce(.idle, sequence: sequence, epoch: epoch)
                }
            }
            return known.id
        }
        guard running else { return nil }
        let id = newActivityWork(conversation: conversation, prompt: "", submission: nil, legacy: false)
        updateWork(id) { work in
            work.execution = candidate
            work.reduce(.start, sequence: sequence, epoch: epoch)
        }
        return id
    }

    func hasLiveActivityDependents(in conversation: String) -> Bool {
        activities.contains { entry in
            guard entry.conversation == conversation, let work = entry.work else { return false }
            return work.children.values.contains { $0 == .requested || $0 == .running || $0 == .paused }
                || work.processes.values.contains { $0 == .launched || $0 == .running }
        }
    }

    func reconcileActivityChildren(_ rows: [[String: Any]], conversation: String) {
        let roster = rows.compactMap { row -> (String, ActivityWork.ChildState)? in
            guard let id = row["subagent_id"] as? String else { return nil }
            let phase: ActivityWork.ChildState
            switch DelegatedTask.State(host: row["status"] as? String) {
            case .queued: phase = .requested
            case .running: phase = .running
            case .completed: phase = .completed
            case .failed: phase = .failed
            case .timedOut: phase = .timedOut
            case .interrupted: phase = .interrupted
            default: phase = row["status"] as? String == "paused" ? .paused : .unknown
            }
            return (id, phase)
        }
        let listed = Set(roster.map(\.0))
        for entry in activities where entry.conversation == conversation && entry.work?.children.isEmpty == false {
            updateWork(entry.id) { work in
                for (id, state) in roster where work.children[id] != nil { work.reduce(.child(id, state)) }
                // The host's roster is the only history it keeps: a child held
                // as live that it no longer lists is unconfirmed, never done.
                for (id, state) in work.children where !listed.contains(id)
                    && (state == .requested || state == .running || state == .paused) {
                    work.reduce(.child(id, .unknown))
                }
            }
        }
    }

    /// The connection dropped: nothing a record still waits on can be
    /// vouched for. Closed records keep their phase; only their live
    /// children and processes become unconfirmed.
    func disconnectActivityDependents(in conversation: String) {
        for entry in activities where entry.conversation == conversation {
            guard let work = entry.work,
                  work.children.values.contains(where: { $0 == .requested || $0 == .running || $0 == .paused })
                    || work.processes.values.contains(where: { $0 == .launched || $0 == .running }) else { continue }
            updateWork(entry.id) { $0.reduce(.disconnected) }
        }
    }

    func reconcileActivityProcesses(_ rows: [[String: Any]], conversation: String) {
        for entry in activities where entry.conversation == conversation && entry.work?.processes.isEmpty == false {
            updateWork(entry.id) { work in
                for id in Array(work.processes.keys) {
                    guard let row = rows.first(where: { $0["session_id"] as? String == id }) else {
                        work.reduce(.process(id, .unknown))
                        continue
                    }
                    switch (row["status"] as? String ?? "running").lowercased() {
                    case "running": work.reduce(.process(id, .running))
                    case "exited":
                        let state: ActivityWork.ProcessState = (row["exit_code"] as? Int).map { $0 == 0 ? .exited : .failed } ?? .unknown
                        work.reduce(.process(id, state))
                    case "failed": work.reduce(.process(id, .failed))
                    case "killed", "cancelled", "interrupted": work.reduce(.process(id, .interrupted))
                    default: work.reduce(.process(id, .unknown))
                    }
                }
            }
        }
    }
}

/// Checkpoint 3 added stored fields to `Call` (`specific`, plus the optional
/// `operationKind` and `narrated`). Synthesized decoding would reject every
/// checkpoint-2 record for the missing non-optional `specific` key, and the
/// store's all-or-nothing load would silently drop the whole Activity
/// history. Decode tolerantly: a field the record predates takes its default.
extension ActivityWork.Call {
    private enum LegacyKeys: String, CodingKey {
        case row, id, title, operationKind, specific, evidence, narrated, enriched, started,
             startSequence, result, completionSequence, wireVerdict, planning, housekeeping, iconKind,
             inspection, invocation, location, stepCopy
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: LegacyKeys.self)
        row = try container.decodeIfPresent(UUID.self, forKey: .row) ?? UUID()
        id = try container.decode(String.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        operationKind = try container.decodeIfPresent(ActivityWork.OperationKind.self, forKey: .operationKind)
        iconKind = try container.decodeIfPresent(ActivityWork.IconKind.self, forKey: .iconKind)
        specific = try container.decodeIfPresent(Bool.self, forKey: .specific) ?? false
        evidence = try container.decodeIfPresent([String].self, forKey: .evidence) ?? []
        narrated = try container.decodeIfPresent(String.self, forKey: .narrated)
        enriched = try container.decodeIfPresent(String.self, forKey: .enriched)
        planning = try container.decodeIfPresent(Bool.self, forKey: .planning)
        housekeeping = try container.decodeIfPresent(Bool.self, forKey: .housekeeping)
        started = try container.decodeIfPresent(Bool.self, forKey: .started) ?? false
        startSequence = try container.decodeIfPresent(Int.self, forKey: .startSequence)
        result = try container.decodeIfPresent(ActivityWork.Result.self, forKey: .result)
        completionSequence = try container.decodeIfPresent(Int.self, forKey: .completionSequence)
        wireVerdict = try container.decodeIfPresent(Bool.self, forKey: .wireVerdict) ?? false
        inspection = try container.decodeIfPresent(Bool.self, forKey: .inspection)
        invocation = try container.decodeIfPresent(String.self, forKey: .invocation)
        location = try container.decodeIfPresent(String.self, forKey: .location)
        stepCopy = try? container.decodeIfPresent(StepCopy.self, forKey: .stepCopy)
    }
}

// MARK: - Short-form copy (titles, results, summary, steps, outcome badge)
//
// One deterministic place for the words the Activity row, detail and step
// pages show. Sources, strongest first: the agent's own contract 2 words
// (coco-work-intent: title, result, summary, outcome), the agent's own
// final reply, then what the recorded steps prove. The on-device writer
// can only offer a title before anyone has seen one, and only one that
// passes `GoalTitle.accept`; it never writes the row result or the
// paragraph, so its run-to-run variance cannot make published copy worse.

/// The outcome badge on the detail sheet (and a row mark if the views want
/// one). `label` is final copy; `tone` picks the colour.
struct ActivityOutcomeBadge: Equatable, Sendable {
    enum Tone: String, Equatable, Sendable { case success, partial, failure, neutral, pending }
    var label: String
    var tone: Tone
}

enum GoalTitle {
    /// Imperative verbs a goal title may open with (base form).
    static let verbs: Set<String> = [
        "add", "analyze", "analyse", "answer", "build", "check", "clean", "compare", "configure", "create",
        "debug", "delete", "describe", "design", "diagnose", "disable", "draft", "enable", "explain",
        "explore", "find", "fix", "get", "install", "inspect", "investigate", "list", "look", "make",
        "merge", "migrate", "monitor", "move", "organize", "plan", "prepare", "read", "rebuild", "recover",
        "refactor", "remove", "rename", "repair", "reply", "research", "reset", "restart", "restore",
        "review", "run", "scan", "schedule", "search", "send", "set", "show", "start", "stop", "summarize",
        "summarise", "sync", "test", "track", "translate", "update", "upgrade", "verify", "watch", "write",
        "count", "convert", "deploy", "download", "upload", "open", "close", "kill", "launch", "edit",
        "identify", "determine", "estimate", "measure", "map", "trace", "profile", "evaluate", "audit",
        "collect", "gather", "export", "import", "backup", "archive", "unblock", "resolve",
        "change", "replace", "commit", "push", "pull", "release", "publish", "turn", "free", "help",
        "improve", "optimize", "polish", "reorganize", "rewrite", "split", "combine", "share", "book",
        "remind", "email", "message", "text", "call", "bring",
    ]

    /// Verbs whose past tense only says the work was done, never that it
    /// succeeded. Achievement verbs (fix, restore, merge...) are absent on
    /// purpose: their past tense would claim an outcome.
    static let effortPast: [String: String] = [
        "check": "Checked", "review": "Reviewed", "investigate": "Investigated", "inspect": "Inspected",
        "explain": "Explained", "compare": "Compared", "search": "Searched", "research": "Researched",
        "summarize": "Summarized", "summarise": "Summarised", "analyze": "Analyzed", "analyse": "Analysed",
        "explore": "Explored", "list": "Listed", "count": "Counted", "scan": "Scanned", "read": "Read",
        "look up": "Looked up", "look into": "Looked into", "look through": "Looked through",
        "find": "Looked for", "test": "Tested", "verify": "Checked", "determine": "Checked",
        "diagnose": "Looked into", "identify": "Looked into", "monitor": "Monitored", "watch": "Watched",
        "describe": "Described", "answer": "Answered", "audit": "Audited", "evaluate": "Evaluated",
        "trace": "Traced", "measure": "Measured", "estimate": "Estimated", "plan": "Planned",
    ]

    static let gerundOverrides: [String: String] = [
        "run": "Running", "set": "Setting", "get": "Getting", "stop": "Stopping", "plan": "Planning",
        "map": "Mapping", "audit": "Auditing", "scan": "Scanning", "begin": "Beginning", "make": "Making",
        "write": "Writing", "merge": "Merging", "move": "Moving", "remove": "Removing", "restore": "Restoring",
        "update": "Updating", "upgrade": "Upgrading", "create": "Creating", "configure": "Configuring",
        "prepare": "Preparing", "compare": "Comparing", "close": "Closing", "share": "Sharing",
        "rename": "Renaming", "replace": "Replacing", "change": "Changing", "release": "Releasing",
        "analyze": "Analyzing", "analyse": "Analysing", "organize": "Organizing", "summarize": "Summarizing",
        "summarise": "Summarising", "optimize": "Optimizing", "improve": "Improving", "trace": "Tracing",
        "measure": "Measuring", "estimate": "Estimating", "evaluate": "Evaluating", "translate": "Translating",
        "diagnose": "Diagnosing", "describe": "Describing", "determine": "Determining", "free": "Freeing",
        "combine": "Combining", "rewrite": "Rewriting", "upload": "Uploading", "debug": "Debugging",
        "use": "Using", "investigate": "Investigating", "explore": "Exploring", "migrate": "Migrating",
        "resolve": "Resolving", "archive": "Archiving", "commit": "Committing", "schedule": "Scheduling",
        "save": "Saving", "polish": "Polishing", "email": "Emailing", "message": "Messaging",
        "fix": "Fixing", "bring": "Bringing",
    ]

    /// Words a title may never end on: they leave it dangling.
    static let dangling: Set<String> = [
        "a", "an", "the", "my", "your", "our", "his", "her", "their", "its", "this", "that", "these", "those",
        "to", "of", "for", "in", "on", "at", "by", "with", "from", "into", "onto", "about", "over", "under",
        "and", "or", "but", "so", "if", "then", "than", "as", "is", "are", "was", "were", "be", "been",
        "it", "them", "me", "us", "you", "i", "we", "they", "some", "any", "all", "no", "not", "very",
        "currently", "now", "just", "also", "please", "here", "there", "out", "up", "like", "why", "how",
        "what", "when", "where", "which", "who", "whether", "can", "could", "would", "should", "will",
        "do", "does", "did", "other", "more", "each", "every", "via", "per", "without", "within", "between",
    ]

    static let determiners: Set<String> = ["the", "a", "an", "my", "your", "our", "this", "these", "those", "some", "any"]
    static let pronounObjects: Set<String> = ["it", "this", "that", "them", "these", "those", "everything", "something",
                                              "stuff", "things", "anything", "one", "me", "us", "him", "her"]
    static let genericNouns: Set<String> = ["issue", "problem", "thing", "things", "stuff", "error", "errors",
                                            "task", "request", "work", "question", "it"]
    /// Words that end the object phrase: a new clause, a relative clause or
    /// a coordinated second task begins.
    static let boundaries: Set<String> = [
        "and", "then", "so", "because", "but", "since", "while", "after", "before", "when", "if", "unless",
        "which", "who", "that", "like", "e.g", "eg", "i", "we", "you", "please", "using", "via", "without",
        "currently", "now", "again", "too", "also", "maybe", "perhaps", "asap", "thanks", "thank",
    ]
    static let fillers: Set<String> = ["ok", "okay", "so", "now", "and", "also", "hey", "hi", "hello", "alright",
                                       "right", "well", "please", "kindly", "just", "then", "yo", "um", "uh"]
    static let leadIns: [String] = [
        "i would like you to", "i'd like you to", "i need you to", "i want you to", "can you please",
        "could you please", "would you please", "can you help me", "could you help me", "please can you",
        "can you", "could you", "would you", "will you", "please help me", "help me to", "help me",
        "i need to", "i want to", "i'd like to", "i would like to", "we need to", "let's", "lets",
        "go ahead and", "try to", "have an assistant", "have a helper", "get an assistant to",
        "ask an assistant to", "never mind", "nevermind", "do me a favor and", "do me a favour and",
    ]
    static let acronyms: [String: String] = [
        "pr": "PR", "prs": "PRs", "pi": "Pi", "mac": "Mac", "macs": "Macs", "ai": "AI", "ip": "IP",
        "mcp": "MCP", "mcps": "MCPs", "ps5": "PS5", "ps4": "PS4", "ssh": "SSH", "api": "API", "apis": "APIs",
        "url": "URL", "ios": "iOS", "macos": "macOS", "iphone": "iPhone", "ipad": "iPad", "icloud": "iCloud",
        "github": "GitHub", "tcp": "TCP", "udp": "UDP", "gb": "GB", "mb": "MB", "cpu": "CPU", "gpu": "GPU",
        "usb": "USB", "vpn": "VPN", "dns": "DNS", "nas": "NAS", "xcode": "Xcode", "json": "JSON", "csv": "CSV",
        "pdf": "PDF", "ui": "UI", "ux": "UX", "llm": "LLM", "wifi": "Wi-Fi", "wi-fi": "Wi-Fi", "os": "OS",
        "hermes": "Hermes", "coco": "Coco", "tailscale": "Tailscale", "outlook": "Outlook", "gmail": "Gmail",
    ]

    static func words(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init).filter { !$0.isEmpty }
    }

    static func bare(_ word: String) -> String {
        word.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?\"'()[]“”‘’"))
    }

    /// The request without attached context, mentions and links, as plain
    /// sentences. Internal host notices yield nothing.
    static func requestText(_ raw: String?) -> String? {
        guard var text = raw?.replacingOccurrences(of: "’", with: "'") else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("[") || trimmed.hasPrefix("{") || trimmed.hasPrefix("```") { return nil }
        if let cut = text.range(of: "--- Attached Context") { text = String(text[..<cut.lowerBound]) }
        let kept = text.split(whereSeparator: \.isNewline).map { line -> String in
            words(String(line)).filter { word in
                let lower = word.lowercased()
                return !(lower.hasPrefix("@file:") || lower.hasPrefix("@url:") || lower.hasPrefix("@")
                         || lower.contains("://") || lower.hasPrefix("`http"))
            }.joined(separator: " ")
        }.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let joined = kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !joined.isEmpty, !SecretMasker.carriesSecret(joined) else { return nil }
        return joined
    }

    static func sentences(_ text: String) -> [String] {
        var out: [String] = []
        var current = ""
        let chars = Array(text)
        for (i, ch) in chars.enumerated() {
            if ch == "\n" { out.append(current); current = ""; continue }
            current.append(ch)
            if "?!".contains(ch) { out.append(current); current = ""; continue }
            if ch == ".", i + 1 < chars.count, chars[i + 1] == " " {
                // "notes.txt" and "1.7" keep their dot; a dot before a space ends a sentence.
                out.append(current); current = ""
            }
        }
        out.append(current)
        let trimmed = out.map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.contains(where: \.isLetter) }
        // "What is. my ps4 ip?": a two-word fragment ended by a stray dot
        // belongs to the next sentence.
        var merged: [String] = []
        var carry = ""
        for unit in trimmed {
            let joined = carry.isEmpty ? unit : carry + " " + unit
            if words(joined).count <= 2, joined.hasSuffix("."), unit != trimmed.last {
                carry = String(joined.dropLast())
            } else {
                merged.append(joined)
                carry = ""
            }
        }
        if !carry.isEmpty { merged.append(carry) }
        return merged
    }

    private static func stripLeading(_ sentence: String) -> String {
        var text = sentence.trimmingCharacters(in: CharacterSet(charactersIn: " ,.-–—:;"))
        var changed = true
        while changed {
            changed = false
            let lower = text.lowercased()
            if let lead = leadIns.first(where: { lower == $0 || lower.hasPrefix($0 + " ") || lower.hasPrefix($0 + ",") }) {
                text = String(text.dropFirst(lead.count)).trimmingCharacters(in: CharacterSet(charactersIn: " ,.-:;"))
                changed = true; continue
            }
            if let first = words(text).first, fillers.contains(bare(first)) {
                text = String(text.dropFirst(first.count)).trimmingCharacters(in: CharacterSet(charactersIn: " ,.-:;"))
                changed = true
            }
        }
        return text
    }

    static func styled(_ word: String) -> String {
        let core = bare(word)
        if let acronym = acronyms[core] { return acronym }
        return word.trimmingCharacters(in: CharacterSet(charactersIn: ",;:!?\"“”()[]"))
    }

    /// Verb plus a short object phrase, cut at the first clause boundary,
    /// never ending on a dangling word, at most `maxWords` words.
    private static func compose(verb: String, object rawObject: [String], maxWords: Int = 6, allowAnd: Bool = false) -> String? {
        var object: [String] = []
        for (index, word) in rawObject.enumerated() {
            let b = bare(word)
            if index > 0, boundaries.contains(b), !(allowAnd && b == "and") { break }
            if index == 0, ["that", "which", "like"].contains(b) { break }
            // A participle after a noun starts a reduced relative clause
            // ("MCPs on the Pi needing to be updated").
            // "game not launching" is the object itself, not such a clause.
            if index > 1, bare(rawObject[index - 1]) != "not", b.hasSuffix("ing"), b.count > 5, !["thing", "something", "anything", "everything", "string"].contains(b) { break }
            object.append(word)
            if word.hasSuffix(",") || word.hasSuffix(";") || word.hasSuffix(":") { break }
        }
        // Determiners after the verb or a preposition read as prose in a title.
        // A short request that is already a goal keeps its own wording.
        let wholeRequest = object.count == rawObject.count && words(verb).count + object.count <= 7
        var cleaned: [String] = []
        for (index, word) in object.enumerated() {
            let b = bare(word)
            let afterPreposition = index > 0 && ["to", "for", "in", "on", "from", "of", "with", "at", "into", "about"].contains(bare(object[index - 1]))
            if !(wholeRequest && b == "the"), determiners.contains(b), index == 0 || afterPreposition { continue }
            if ["currently", "online", "really", "quickly", "anymore", "again"].contains(b) { continue }
            cleaned.append(word)
        }
        if cleaned.count == 1, object.count >= 2, ["my", "our"].contains(bare(object[0])) { cleaned = Array(object.prefix(2)) }
        let verbWords = words(verb).count
        var budget = max(1, (wholeRequest ? 7 : maxWords) - verbWords)
        if cleaned.count > budget {
            // Cut at the last preposition inside the budget so the object
            // stays whole ("Find free trial offers" not "... for AI").
            let preps: Set<String> = ["for", "in", "on", "from", "of", "with", "at", "about", "over", "into", "to"]
            if let cut = (1..<(budget + 1)).reversed().first(where: { $0 < cleaned.count && preps.contains(bare(cleaned[$0])) }) {
                budget = cut
            }
            cleaned = Array(cleaned.prefix(budget))
        }
        while let last = cleaned.last, dangling.contains(bare(last)) { cleaned.removeLast() }
        let content = cleaned.map(bare).filter { $0.count > 1 && !dangling.contains($0) }
        guard !content.isEmpty else { return nil }
        if content.allSatisfy({ pronounObjects.contains($0) || genericNouns.contains($0) }) { return nil }
        let title = ([verb] + cleaned.map(styled)).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " ,.;:!?-"))
        return accept(title, request: nil)
    }

    private static func verbForm(_ raw: String, next: String?) -> (verb: String, consumed: Int)? {
        let b = bare(raw)
        if b == "look", let n = next.map(bare), ["up", "into", "through", "for", "at"].contains(n) {
            return (n == "for" || n == "at" ? "Look for" : "Look \(n)", 2)
        }
        if b == "find", next.map(bare) == "out" { return ("Find out", 2) }
        if b == "set", next.map(bare) == "up" { return ("Set up", 2) }
        if b == "clean", next.map(bare) == "up" { return ("Clean up", 2) }
        if b == "bring" || b == "get", next.map(bare) == "back" { return ("Restore", 2) }
        if b == "turn", let n = next.map(bare), ["on", "off"].contains(n) { return ("Turn \(n)", 2) }
        if verbs.contains(b), !["look", "turn", "help", "bring", "get"].contains(b) { return (b.prefix(1).uppercased() + b.dropFirst(), 1) }
        if let base = ActivityText.baseVerb(b), verbs.contains(base) { return (base.prefix(1).uppercased() + base.dropFirst(), 1) }
        return nil
    }

    /// One sentence as an imperative goal, or nil.
    static func imperative(_ sentence: String) -> String? {
        var text = stripLeading(sentence)
        // "OK can you now merge the PRs ...": leading discourse words are
        // not part of the goal.
        while let first = words(text).first, ["ok", "okay", "hey", "so", "and", "just", "please"].contains(bare(first)) {
            text = String(text.dropFirst(first.count)).trimmingCharacters(in: .whitespaces)
        }
        let w = words(text)
        guard let first = w.first, let form = verbForm(first, next: w.dropFirst().first) else { return nil }
        var rest = Array(w.dropFirst(form.consumed))
        if form.verb == "Restore" { rest = Array(rest.drop(while: { pronounObjects.contains(bare($0)) })) }
        // "check if there are (any other) MCPs on the Pi" -> "Check for MCPs on Pi"
        let lowerRest = rest.map(bare)
        if ["Check", "Look for", "Find out"].contains(form.verb), lowerRest.count > 3,
           ["if", "whether"].contains(lowerRest[0]), lowerRest[1] == "there", ["are", "is"].contains(lowerRest[2]) {
            let tail = Array(rest.dropFirst(3)).drop(while: { ["any", "other", "some", "more"].contains(bare($0)) })
            return compose(verb: "Check for", object: Array(tail))
        }
        if form.verb == "Find out" { return compose(verb: "Find out", object: rest, maxWords: 6) }
        return compose(verb: form.verb, object: rest)
    }

    /// A question turned into the goal it asks for, or nil.
    static func question(_ sentence: String) -> String? {
        let text = stripLeading(sentence).trimmingCharacters(in: CharacterSet(charactersIn: " ?!."))
        let lower = text.lowercased()
        func tail(after pattern: String) -> [String]? {
            guard let range = lower.range(of: pattern, options: .regularExpression), range.lowerBound == lower.startIndex else { return nil }
            return words(String(text[range.upperBound...]))
        }
        if let rest = tail(after: #"^what(?:'s| is| are)? (?:the )?differences? between "#) { return compose(verb: "Compare", object: rest, allowAnd: true) }
        if let rest = tail(after: #"^(?:how(?:'s| is) the |what(?:'s| is) the )weather "#) { return compose(verb: "Check weather", object: rest) }
        if lower.range(of: #"^(?:how(?:'s| is)|what(?:'s| is)) the weather$"#, options: .regularExpression) != nil { return "Check the weather" }
        if let rest = tail(after: #"^what(?:'s| is) new (?:in|with) "#) { return compose(verb: "Look up news on", object: rest) }
        // "what architecture is this mac" -> "Check Mac architecture"
        if let m = lower.range(of: #"^what ([a-z0-9 ]{2,30}?) (?:is|are|does|do) (?:this|my|the|our) ([a-z0-9 ]{2,30})$"#, options: .regularExpression), m.lowerBound == lower.startIndex {
            let parts = lower.replacingOccurrences(of: #"^what "#, with: "", options: .regularExpression)
                .components(separatedBy: CharacterSet(charactersIn: " "))
            if let split = parts.firstIndex(where: { ["is", "are", "does", "do"].contains($0) }), split + 2 <= parts.count {
                let noun = parts[..<split]
                let owner = parts[(split + 2)...]
                return compose(verb: "Check", object: Array(owner) + Array(noun))
            }
        }
        if let rest = tail(after: #"^what(?:'s| is| are) (?:my|our) "#) { return compose(verb: "Find", object: rest) }
        if let rest = tail(after: #"^(?:where|how) (?:can|do|should) (?:i|we) find "#) { return compose(verb: "Find", object: rest) }
        if let rest = tail(after: #"^how (?:do|can|should|would) (?:i|we|you) "#) { return compose(verb: "Explain how to", object: rest, maxWords: 7) }
        if let rest = tail(after: #"^what(?:'s| is| are) (?:a |an |the )?"#), rest.count <= 4 { return compose(verb: "Explain", object: rest) }
        if let rest = tail(after: #"^(?:tell me about|explain) "#) { return compose(verb: "Explain", object: rest) }
        return nil
    }

    /// "The cleanup job deleted a file off my pi ... bring it back" -> "Restore file from Pi".
    private static func restoreFromContext(_ units: [String]) -> String? {
        guard units.contains(where: { $0.lowercased().range(of: #"\b(?:bring|get) (?:it|them|this|that) back\b|\brecover (?:it|them)\b|\brestore (?:it|them)\b|\bundelete\b"#, options: .regularExpression) != nil }) else { return nil }
        for unit in units {
            let lower = unit.lowercased()
            guard let range = lower.range(of: #"\b(?:deleted|removed|lost|wiped|erased)\s+"#, options: .regularExpression) else { continue }
            var object = words(String(unit[range.upperBound...]))
            object = object.map { ["off", "from"].contains(bare($0)) ? "from" : $0 }
            if let restored = compose(verb: "Restore", object: object.prefix(while: { !["without", "by", "yesterday", "today", "earlier", "accidentally"].contains(bare($0)) }).map { $0 }) {
                return restored.replacingOccurrences(of: "Restore file ", with: "Restore deleted file ")
                    .replacingOccurrences(of: "Restore file", with: "Restore deleted file")
            }
        }
        return nil
    }

    /// A short imperative goal from the request: never the request itself,
    /// never cut mid-clause, never ending on a dangling word. Nil when the
    /// request names no goal (a remark, a follow-up, an unclear question).
    static func fromRequest(_ raw: String?) -> String? {
        guard let text = requestText(raw) else { return nil }
        let units = sentences(text)
        guard !units.isEmpty else { return nil }
        if let restored = restoreFromContext(units) { return restored }
        for unit in units.prefix(4) {
            if let title = imperative(unit) ?? question(unit) { return title }
            // "Checkpoint two: check system status": the label is not the goal.
            if let colon = unit.range(of: ": "), words(String(unit[..<colon.lowerBound])).count <= 5,
               let title = imperative(String(unit[colon.upperBound...])) { return title }
        }
        return nil
    }

    /// The single gate every title candidate passes (deterministic, the
    /// on-device writer's, a restored one). Imperative verb first, 2 to 7
    /// words, no dangling end, no question, no prose, no payload syntax.
    static func accept(_ raw: String?, request: String?) -> String? {
        guard let text = WorkNarration.acceptTitle(raw) else { return nil }
        let w = words(text)
        guard (2...7).contains(w.count), let first = w.first else { return nil }
        let b = bare(first)
        guard verbs.contains(b) || b == "look" || b == "turn" else { return nil }
        guard let last = w.last, !dangling.contains(bare(last)) else { return nil }
        guard !text.contains(where: { "?!…\"“”".contains($0) }) else { return nil }
        if let request, let clean = requestText(request) {
            // A long request is never its own title, nor its first sentence.
            let norm = { (s: String) in s.lowercased().filter { $0.isLetter || $0.isNumber || $0 == " " } }
            let first = sentences(clean).first.map(norm) ?? ""
            if words(clean).count > 7, norm(text) == norm(clean) || (words(first).count > 7 && norm(text) == first) { return nil }
        }
        return text
    }

    /// "Check Mac architecture" -> "Checking Mac architecture".
    static func gerund(_ title: String) -> String? {
        let w = words(title)
        guard let first = w.first else { return nil }
        let b = bare(first)
        let gerund: String
        if let fixed = gerundOverrides[b] { gerund = fixed }
        else if let known = ActivityText.line(fromTask: b + " x").flatMap({ words($0).first }), known.lowercased().hasSuffix("ing") { gerund = known }
        else if b.hasSuffix("e"), !b.hasSuffix("ee") { gerund = b.prefix(1).uppercased() + b.dropFirst().dropLast() + "ing" }
        else { gerund = b.prefix(1).uppercased() + b.dropFirst() + "ing" }
        return ([gerund] + w.dropFirst()).joined(separator: " ")
    }

    /// "Restore deleted file" -> "Find deleted file": a step on the way put
    /// in place of what was asked for.
    static func weakens(_ title: String, from current: String?) -> Bool {
        guard let current, effortLine(current) == nil, words(current).count >= 2 else { return false }
        return effortLine(title) != nil
    }

    /// The past tense of a goal whose verb only states effort, or nil.
    static func effortLine(_ title: String) -> String? {
        let w = words(title)
        guard w.count >= 2 else { return nil }
        let two = (bare(w[0]) + " " + bare(w[1]))
        if let past = effortPast[two] { return ([past] + w.dropFirst(2)).joined(separator: " ") }
        if bare(w[0]) == "look", bare(w[1]) == "for" { return (["Looked for"] + w.dropFirst(2)).joined(separator: " ") }
        guard let past = effortPast[bare(w[0])] else { return nil }
        return ([past] + w.dropFirst()).joined(separator: " ")
    }
}

enum CocoCopy {
    static let pendingTitle = "New task"
    static let untitled = "Untitled task"
    static let workingLine = "Working on it"

    // MARK: Agent words (contract 2 and the final reply)

    /// One line the agent wrote for the user, redacted like a host title:
    /// addresses, links, home paths and secrets never pass. Rejected whole
    /// (never cut) when it is too long or carries payload syntax.
    static func agentLine(_ raw: String?, limit: Int) -> String? {
        guard let raw else { return nil }
        let flat = raw.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "")
        guard var text = ActivityText.sanitize(flat, limit: 400) else { return nil }
        while let last = text.last, ".!;:,".contains(last) { text.removeLast() }
        text = text.trimmingCharacters(in: .whitespaces)
        guard text.count >= 3, text.count <= limit, text.contains(where: \.isLetter),
              !text.contains(where: { "`|{}<>".contains($0) }), !text.lowercased().contains("://"),
              !SecretMasker.carriesSecret(text) else { return nil }
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    /// Up to two sentences the agent wrote for the user, as one paragraph.
    static func agentParagraph(_ raw: String?, limit: Int) -> String? {
        guard let raw else { return nil }
        var lines: [String] = []
        for line in raw.split(whereSeparator: \.isNewline) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { if !lines.isEmpty { break } else { continue } }
            // Headings, tables, lists and code are not a paragraph.
            if t.hasPrefix("#") || t.hasPrefix("|") || t.hasPrefix("```") || t.hasPrefix("- ") || t.hasPrefix("* ")
                || (t.hasPrefix("**") && t.hasSuffix("**") && lines.isEmpty)
                || t.range(of: #"^\d+[.)] "#, options: .regularExpression) != nil {
                if lines.isEmpty { return nil } else { break }
            }
            lines.append(t)
        }
        let flat = lines.joined(separator: " ").replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
        guard let clean = ActivityText.sanitize(flat, limit: 2000), !SecretMasker.carriesSecret(clean),
              !clean.contains(where: { "|{}<>".contains($0) }), !clean.lowercased().contains("://"),
              !ActivityRedaction.inlineMarkers.contains(where: { clean.uppercased().contains($0) }) else { return nil }
        let units = GoalTitle.sentences(clean)
        var out = ""
        for unit in units.prefix(2) {
            let next = out.isEmpty ? unit : out + " " + unit
            if next.count > limit { break }
            out = next
        }
        guard GoalTitle.words(out).count >= 4 else { return nil }
        if let last = out.last, !".!?".contains(last) { out += "." }
        return out
    }

    static let pastVerbs: Set<String> = [
        "checked", "found", "fixed", "merged", "restored", "stopped", "disabled", "enabled", "updated", "created",
        "added", "removed", "deleted", "moved", "renamed", "ran", "read", "reviewed", "searched", "looked",
        "installed", "started", "sent", "scheduled", "compared", "explained", "summarized", "summarised",
        "listed", "counted", "confirmed", "verified", "tested", "built", "rebuilt", "replaced", "changed",
        "wrote", "drafted", "set", "cleaned", "killed", "restarted", "reset", "recovered", "copied", "downloaded",
        "uploaded", "pushed", "pulled", "committed", "resolved", "identified", "traced", "investigated",
        "inspected", "scanned", "turned", "opened", "closed", "configured", "migrated", "upgraded", "planned",
        "collected", "gathered", "measured", "booked", "replied", "shared", "published", "released", "saved",
        "couldn't", "could", "didn't", "wasn't", "weren't", "handed", "asked", "delegated", "got",
    ]

    /// The final reply's opening as a result line, or nil: what the agent did
    /// ("Merged the branch"), or the answer it gives ("Your server is at
    /// 10.0.0.4"). The plugin does the first server-side.
    static func replyLead(_ reply: String?) -> String? {
        guard let paragraph = agentParagraph(reply, limit: 400) else { return nil }
        let sentences = GoalTitle.sentences(paragraph)
        guard let first = sentences.first else { return nil }
        if let done = pastLead(first) {
            // "Checked the server." alone says nothing; what was found does.
            if GoalTitle.words(done).count <= 4, effortForms.contains(where: { done.hasPrefix($0.past + " ") }),
               sentences.count > 1, let answer = statedAnswer(sentences[1]), done.count + answer.count <= 98 {
                return done + "; " + answer
            }
            return done
        }
        return passiveLead(first) ?? statedAnswer(first)
    }

    static func isAnswer(_ line: String) -> Bool {
        if line.contains("; ") { return statedAnswer(String(line[line.range(of: "; ")!.upperBound...])) != nil }
        return pastLead(line) == nil && passiveLead(line) == nil && statedAnswer(line) != nil
    }

    private static func pastLead(_ sentence: String) -> String? {
        var w = GoalTitle.words(sentence.trimmingCharacters(in: CharacterSet(charactersIn: " .!")))
        if w.first.map(GoalTitle.bare) == "i", w.count > 2 { w.removeFirst() }
        if w.first.map(GoalTitle.bare) == "done", w.count > 2 { w.removeFirst() }
        guard let lead = w.first.map(GoalTitle.bare), pastVerbs.contains(lead) else { return nil }
        if lead == "could", w.dropFirst().first.map(GoalTitle.bare) != "not" { return nil }
        var line = w.joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: ":, "))
        // What the reply goes on to offer is talk, not part of the result.
        if let offer = line.range(of: ", but here's ") ?? line.range(of: ", but here is "), !mentionsFailure(String(line[offer.upperBound...])) {
            line = String(line[..<offer.lowerBound])
        }
        return mainClause(line, limit: 100).flatMap { agentLine($0, limit: 100) }
    }

    /// A sentence too long for a row, cut where its first clause ends. Never
    /// when what would go is bad news the first clause does not carry.
    private static func mainClause(_ line: String, limit: Int) -> String? {
        if line.count <= limit { return line }
        for joint in [": ", "; ", " — ", ", but ", ", and ", ", so ", ", because "] {
            guard let range = line.range(of: joint) else { continue }
            let kept = String(line[..<range.lowerBound])
            guard GoalTitle.words(kept).count >= 3, kept.count <= limit else { continue }
            if mentionsFailure(String(line[range.upperBound...])), !mentionsFailure(kept) { return nil }
            return kept
        }
        return nil
    }

    private static let answer = try! NSRegularExpression(pattern: #"^(?:The|Your|All|Both|[A-Z0-9][\w.'-]*)(?: [\w.'-]+){0,5}? (?:is|are|was|were|has|have|shows?|needs?|runs?|uses?|fails?|failed|stopped|works?) "#)

    /// A plain statement of fact that answers the request, short enough to be
    /// the row's line. Hedged, vague, first-person and offering sentences are
    /// conversation, not a result.
    private static func statedAnswer(_ sentence: String) -> String? {
        guard !sentence.contains("?"), !sentence.contains("\u{2026}"),
              let line = mainClause(sentence.trimmingCharacters(in: CharacterSet(charactersIn: " .!")), limit: 80) else { return nil }
        // The first clause alone is the answer when it stands on its own.
        var text = line
        for joint in [": ", ", and "] {
            guard let range = text.range(of: joint) else { continue }
            let kept = String(text[..<range.lowerBound]), rest = String(text[range.upperBound...])
            if GoalTitle.words(kept).count >= 4, mentionsFailure(kept) || !mentionsFailure(rest) { text = kept }
        }
        guard GoalTitle.words(text).count >= 4,
              answer.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil else { return nil }
        let words = text.lowercased().split(whereSeparator: { !$0.isLetter && $0 != "'" }).map(String.init)
        let hedges: Set<String> = ["if", "once", "until", "when", "unless", "will", "should", "would", "might", "may", "could", "seems", "probably", "possibly", "likely", "i", "i'm", "i'll", "i've", "we", "let"]
        let vague: Set<String> = ["it", "this", "that", "there", "these", "those", "they", "what", "here", "here's", "nothing", "none", "no", "yes", "you", "sorry"]
        guard !words.contains(where: hedges.contains), let head = words.first, !vague.contains(head) else { return nil }
        return agentLine(text, limit: 80)
    }

    static let passive = try! NSRegularExpression(pattern: #"^(.{2,60}?) (?:is|are|was|were|has been|have been) (?:now |all |both )?([a-z]+)\b"#)

    /// "All six approved PRs are merged: #166, ..." reads as a result too,
    /// when it states something done, unhedged and about a named thing.
    private static func passiveSentence(_ sentence: String) -> (line: String, subject: String, verb: String)? {
        let line = String(sentence.prefix(while: { $0 != ":" })).trimmingCharacters(in: CharacterSet(charactersIn: " .!,"))
        let range = NSRange(line.startIndex..., in: line)
        guard let match = passive.firstMatch(in: line, range: range),
              let subject = Range(match.range(at: 1), in: line).map({ String(line[$0]) }),
              let verb = Range(match.range(at: 2), in: line).map({ String(line[$0]) }), pastVerbs.contains(verb) else { return nil }
        let words = line.lowercased().split(whereSeparator: { !$0.isLetter && $0 != "'" }).map(String.init)
        let hedges: Set<String> = ["if", "once", "until", "when", "unless", "not", "will", "should", "would", "might", "may", "none", "nothing", "no", "but"]
        let vague: Set<String> = ["i", "you", "we", "it", "this", "that", "there", "these", "those", "they", "what", "here"]
        guard !words.contains(where: hedges.contains), let head = words.first, !vague.contains(head) else { return nil }
        return (line, subject, verb)
    }

    private static func passiveLead(_ sentence: String) -> String? {
        passiveSentence(sentence).flatMap { agentLine($0.line, limit: 100) }
    }

    private static let baseForms: [String: String] = [
        "fixed": "Fix", "merged": "Merge", "restored": "Restore", "stopped": "Stop", "disabled": "Disable", "enabled": "Enable",
        "updated": "Update", "created": "Create", "added": "Add", "removed": "Remove", "deleted": "Delete", "moved": "Move",
        "renamed": "Rename", "installed": "Install", "sent": "Send", "scheduled": "Schedule", "compared": "Compare",
        "tested": "Test", "built": "Build", "replaced": "Replace", "configured": "Configure", "recovered": "Recover",
        "checked": "Check", "reviewed": "Review", "found": "Find", "verified": "Verify", "downloaded": "Download",
        "published": "Publish", "booked": "Book", "cleaned": "Clean", "restarted": "Restart", "resolved": "Resolve",
    ]

    /// The goal a finished record reached, read from its own stated result:
    /// "Found and disabled the background process that ..." is "Disable
    /// background process". For records whose request names no goal, this
    /// beats naming the last file they happened to touch.
    static func resultTitle(_ work: ActivityWork) -> String? {
        guard work.phase == .complete, work.agentOutcome != "failed", work.agentOutcome != "partial" else { return nil }
        let sentence = work.agentResult ?? replyLead(work.reportedResult)
        guard let sentence, !mentionsFailure(sentence) else { return nil }
        if let done = passiveSentence(sentence), let base = baseForms[done.verb] {
            return GoalTitle.imperative(base + " " + done.subject)
        }
        var words = GoalTitle.words(sentence)
        if words.count > 3, GoalTitle.bare(words[1]) == "and", baseForms[GoalTitle.bare(words[2])] != nil { words.removeFirst(2) }
        guard let first = words.first, let base = baseForms[GoalTitle.bare(first)] else { return nil }
        return GoalTitle.imperative(([base] + words.dropFirst()).joined(separator: " "))
    }

    /// A finding line carries no raw execution metadata.
    static func isPlainFinding(_ text: String) -> Bool {
        let lower = text.lowercased()
        if ["exit code", "exited with", "[redacted]", "structured output", "not kept", "bytes", "printed"].contains(where: { lower.contains($0) }) { return false }
        if lower.range(of: #"\b\d+(?:\.\d+)? ?(?:ms|s|sec|seconds)\b"#, options: .regularExpression) != nil { return false }
        if lower.range(of: #"\b\d+ (?:lines?|matches?) (?:returned|of output)\b"#, options: .regularExpression) != nil { return false }
        return true
    }

    static func mentionsFailure(_ text: String) -> Bool {
        let lower = text.lowercased()
        return ["fail", "couldn't", "could not", "can't", "cannot", "unable", "not merge", "error", "didn't", "wasn't", "not found", "no ", "but "]
            .contains { lower.contains($0) }
    }

    static func lowerFirst(_ text: String) -> String {
        guard let first = text.first else { return text }
        if text.dropFirst().first?.isUppercase == true { return text }
        let firstWord = GoalTitle.words(text).first.map(GoalTitle.bare) ?? ""
        if GoalTitle.acronyms[firstWord] != nil { return text }
        return first.lowercased() + text.dropFirst()
    }

    // MARK: Questions

    static func isQuestion(_ raw: String?) -> Bool {
        guard let text = GoalTitle.requestText(raw) else { return false }
        let units = GoalTitle.sentences(text)
        guard let first = units.first else { return false }
        if GoalTitle.imperative(first) != nil { return false }
        if units.contains(where: { GoalTitle.imperative($0) != nil }) { return false }
        if text.contains("?") { return true }
        let head = GoalTitle.words(first).first.map(GoalTitle.bare) ?? ""
        return ["is", "are", "was", "were", "does", "do", "did", "can", "could", "would", "will", "should",
                "what", "what's", "whats", "why", "how", "where", "when", "which", "who", "isn't", "doesn't"].contains(head)
    }

    // MARK: Titles

    /// The title shown for this record, or nil while none is established.
    static func establishedTitle(_ work: ActivityWork) -> String? {
        if work.titleOrigin == .hostIntent, let host = work.taskTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty {
            return host
        }
        if let saved = work.taskTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !saved.isEmpty {
            // Shown once means kept; steering is the user's own revision.
            if work.titleShownAt != nil || work.titleState == .revisedBySteering { return saved }
            if GoalTitle.accept(saved, request: work.titleSource) != nil { return saved }
        }
        if let goal = GoalTitle.fromRequest(work.titleSource) { return goal }
        if let context = work.contextTitle { return context }
        if let narrated = work.narratedTitle {
            // The host's own completion card titles a wake-only record.
            if work.intent == nil, work.completionKind != nil { return narrated }
            if let accepted = GoalTitle.accept(narrated, request: work.titleSource) { return accepted }
        }
        return nil
    }

    static func displayTitle(_ work: ActivityWork) -> String {
        if let title = establishedTitle(work) { return title }
        // Never a tool name while the request may still arrive (a run
        // started on Desktop loads its prompt a moment later): a neutral
        // placeholder until a goal exists. Only a settled record that
        // never got one is named from its own work.
        if work.phase.open {
            // A run whose request never came with it says what kind of work
            // it is; one whose request is known but names no goal stays neutral.
            return work.intent == nil ? kindTitle(work) ?? pendingTitle : pendingTitle
        }
        return resultTitle(work) ?? evidenceTitle(work) ?? untitled
    }

    /// The kind of project work a record opened with, when nothing names it
    /// better. Only for reading and searching, where it is true as it stands.
    static func kindTitle(_ work: ActivityWork) -> String? {
        let first = work.orderedCalls.first { $0.planning != true && $0.housekeeping != true && $0.inspection != true }
        switch first?.operationKind {
        case .reading?: return "Review project files"
        case .search?: return "Search project records"
        default: return nil
        }
    }

    /// A neutral goal from what the work actually did, for a settled record
    /// that never had a title. Only verb + object labels; never a tool name.
    static func evidenceTitle(_ work: ActivityWork) -> String? {
        let visible = work.orderedCalls.filter { $0.planning != true && $0.housekeeping != true && $0.inspection != true }
        // A question settled only by searching, then opening what the search
        // found, is about the search and not about the file it happened to open.
        if isQuestion(work.titleSource) || work.titleSource.map(WorkNarration.isConversational) == true,
           let first = visible.first, first.operationKind == .search, !first.specific,
           visible.allSatisfy({ $0.operationKind == .search || $0.operationKind == .reading }) {
            return kindTitle(work)
        }
        let rank: [ActivityWork.OperationKind: Int] = [.editing: 0, .connected: 1, .lookup: 2, .delegation: 3, .command: 4, .search: 5, .records: 6, .reading: 7]
        let ordered = visible.sorted { (rank[$0.operationKind ?? .other] ?? 9) < (rank[$1.operationKind ?? .other] ?? 9) }
        for call in ordered {
            guard call.specific, let parts = ActivityWork.verbParts(call.title), !parts.object.isEmpty else { continue }
            let generic = ["a command", "a script", "a project task", "records", "files", "the project", "information",
                           "web sources", "a background task", "a connected app", "tools"]
            if generic.contains(parts.object.lowercased()) { continue }
            // "Run du" names a tool, not a purpose.
            if call.operationKind == .command, parts.base == "run", !parts.object.contains(" ") { continue }
            let verb: String
            switch call.operationKind {
            case .editing: verb = "Update"
            case .reading: verb = "Review"
            case .lookup: verb = "Look up"
            case .search: verb = "Search for"
            default: verb = parts.base.prefix(1).uppercased() + parts.base.dropFirst()
            }
            let object = parts.object.hasPrefix("for ") ? String(parts.object.dropFirst(4)) : parts.object
            if let title = GoalTitle.accept(verb + " " + object, request: nil) { return title }
        }
        if visible.contains(where: { $0.operationKind == .delegation }) || !work.children.isEmpty { return "Hand work to a helper" }
        if visible.contains(where: { $0.operationKind == .lookup }) { return "Search the web" }
        return nil
    }

    // MARK: Row result line

    static func liveLine(_ work: ActivityWork) -> String {
        if work.phase == .paused { return "Paused" }
        if let phase = ActivityText.sanitize(work.hostPhase, limit: 60), WorkNarration.acceptOperation(phase) != nil || phase.split(separator: " ").count <= 6 {
            return phase
        }
        if let plan = work.currentPhase.flatMap({ ActivityText.line(fromTask: $0) }) { return plan }
        if let title = establishedTitle(work), let gerund = GoalTitle.gerund(title), gerund.count <= 60 { return gerund }
        return workingLine
    }

    /// The first failed step, said in words: "merging pull request #15 failed".
    static func failureClause(_ work: ActivityWork) -> String? {
        let failed = work.orderedCalls.filter { $0.planning != true && $0.housekeeping != true && $0.result?.verdict == .failed }
        if let call = failed.first { return stepHeadline(call) }
        let children = Array(work.children.values)
        if children.contains(.failed) || children.contains(.timedOut) { return "A helper's task failed" }
        if work.processes.values.contains(.failed) { return "A background task failed" }
        return nil
    }

    static func evidenceLine(_ work: ActivityWork) -> String? {
        let visible = work.orderedCalls.filter { $0.planning != true && $0.housekeeping != true && $0.result?.verdict == .succeeded && $0.result?.processID == nil }
        let weight: [ActivityWork.OperationKind: Int] = [.editing: 0, .connected: 1, .command: 2, .lookup: 3, .delegation: 4, .search: 5, .records: 6, .reading: 7]
        var phrases: [(Int, Int, String)] = []
        for (index, call) in visible.enumerated() {
            let phrase = stepHeadline(call)
            guard ActivityWork.verbParts(call.title) != nil || call.enriched != nil || call.narrated != nil || namedCommand(call) != nil,
                  !["Ran a command", "Ran a script", "Ran a project task", "Operation completed", "Searched the project",
                    "Looked through records", "Looked it up", "Worked on the task"].contains(phrase),
                  !phrases.contains(where: { $0.2 == phrase }) else { continue }
            phrases.append((weight[call.operationKind ?? .other] ?? 9, index, phrase))
        }
        let chosen = phrases.sorted { $0.0 < $1.0 }.prefix(2).sorted { $0.1 < $1.1 }.map(\.2)
        guard let first = chosen.first else { return nil }
        // "Looked for files remotely and looked for files" says it twice.
        if chosen.count > 1, chosen[0].hasPrefix(chosen[1]) || chosen[1].hasPrefix(chosen[0]) {
            return chosen.max { $0.count < $1.count }
        }
        return chosen.count > 1 ? first + " and " + lowerFirst(chosen[1]) : first
    }

    static func hasFailures(_ work: ActivityWork) -> Bool {
        work.calls.contains { $0.planning != true && $0.housekeeping != true && $0.result?.verdict == .failed }
            || work.children.values.contains { $0 == .failed || $0 == .timedOut }
            || work.processes.values.contains(.failed)
    }

    static func resultLine(_ entry: ProfileActivity, work: ActivityWork) -> String {
        if work.phase.open { return liveLine(work) }
        let title = displayTitle(work)
        let done = evidenceLine(work)
        switch work.phase {
        case .interrupted:
            let last = work.orderedCalls.last { $0.planning != true && $0.housekeeping != true && $0.result?.verdict == .succeeded }
            return last.map { "Stopped after " + lowerFirst(working($0)) } ?? "Stopped before finishing"
        case .failed:
            return failureClause(work).map { $0.prefix(1).uppercased() + $0.dropFirst() } ?? "Ended with an error"
        case .unknown:
            return work.endNote ?? "Couldn't confirm how this ended"
        case .paused:
            return "Paused"
        default: break
        }
        if work.agentOutcome == "failed" {
            return work.agentResult ?? failureClause(work).map { $0.prefix(1).uppercased() + $0.dropFirst() } ?? "Couldn't finish this"
        }
        // An answer the reply states stands by itself: a probe that failed on
        // the way to it stays visible on its own step and in the detail.
        if work.agentResult == nil, work.agentOutcome != "partial", let lead = replyLead(work.reportedResult), isAnswer(lead) { return lead }
        var line = work.agentResult ?? replyLead(work.reportedResult)
            ?? (title == pendingTitle || title == untitled ? nil : GoalTitle.effortLine(title))
            ?? done ?? "Finished"
        if hasFailures(work), work.agentOutcome != "partial", !mentionsFailure(line), let clause = failureClause(work) {
            let joined = line + "; " + lowerFirst(clause)
            if joined.count <= 110 { line = joined }
        }
        return line
    }

    // MARK: Detail paragraph

    static func paragraph(_ entry: ProfileActivity, work: ActivityWork, fallback: String) -> String {
        if work.phase.open {
            if work.phase == .paused { return fallback }
            let live = liveLine(work)
            return live == workingLine ? "I'm still working on this." : "I'm still working on this. Right now: \(lowerFirst(live))."
        }
        var text: String
        if work.phase == .complete, let summary = work.agentSummary ?? agentParagraph(work.reportedResult, limit: 320) {
            text = summary
        } else if work.phase == .interrupted {
            let done = evidenceLine(work)
            text = done.map { "You stopped this before it finished. Before that, I \(lowerFirst($0))." } ?? "You stopped this before any step finished."
        } else {
            text = fallback
        }
        if hasFailures(work), !mentionsFailure(text), let clause = failureClause(work) {
            text += " " + clause.prefix(1).uppercased() + clause.dropFirst() + "."
        }
        return text
    }

    // MARK: Outcome badge

    static func badge(_ entry: ProfileActivity) -> ActivityOutcomeBadge {
        guard let work = entry.work else {
            if !entry.complete { return .init(label: "In progress", tone: .pending) }
            if let outcome = entry.outcome {
                let tone: ActivityOutcomeBadge.Tone = entry.outcomeTone == .negative ? .failure : entry.outcomeTone == .positive ? .success : .neutral
                return .init(label: outcome, tone: tone)
            }
            return entry.failedStepCount > 0 ? .init(label: "Completed with errors", tone: .partial) : .init(label: "Complete", tone: .success)
        }
        switch work.phase {
        case .submitted, .running: return .init(label: "In progress", tone: .pending)
        case .paused: return .init(label: "Paused", tone: .neutral)
        case .interrupted: return .init(label: "Stopped", tone: .neutral)
        case .failed: return .init(label: "Failed", tone: .failure)
        case .unknown: return .init(label: work.endNote ?? "Outcome unconfirmed", tone: .neutral)
        case .complete: break
        }
        if let note = work.endNote { return .init(label: note, tone: .neutral) }
        if work.agentOutcome == "failed" { return .init(label: "Failed", tone: .failure) }
        if work.agentOutcome == "partial" { return .init(label: "Partly done", tone: .partial) }
        if hasFailures(work) || (work.agentToolsFailed ?? 0) > 0 { return .init(label: "Completed with errors", tone: .partial) }
        let children = Array(work.children.values), processes = Array(work.processes.values)
        if children.contains(where: { [.requested, .running, .paused].contains($0) }) || processes.contains(where: { [.launched, .running].contains($0) }) {
            return .init(label: "Still running in background", tone: .pending)
        }
        if children.contains(.unknown) || children.contains(.interrupted) || processes.contains(.unknown) || processes.contains(.interrupted)
            || work.calls.contains(where: { $0.planning != true && $0.housekeeping != true && ($0.result == nil || $0.result?.verdict == .unknown) }) {
            return .init(label: "Partly unconfirmed", tone: .partial)
        }
        return .init(label: "Complete", tone: .success)
    }

    // MARK: Steps

    /// Plain words for common programs the shell phrase left as "Running
    /// <program>": (in progress, done).
    static let programWords: [String: (String, String)] = [
        "rm": ("Deleting files", "Deleted files"), "ls": ("Listing files", "Listed files"),
        "ssh": ("Connecting over SSH", "Connected over SSH"), "scp": ("Copying files over SSH", "Copied files over SSH"),
        "rsync": ("Syncing files", "Synced files"), "curl": ("Fetching a web address", "Fetched a web address"),
        "wget": ("Downloading a file", "Downloaded a file"), "mkdir": ("Creating a folder", "Created a folder"),
        "cp": ("Copying files", "Copied files"), "mv": ("Moving files", "Moved files"),
        "find": ("Searching for files", "Searched for files"), "mdfind": ("Searching with Spotlight", "Searched with Spotlight"),
        "grep": ("Searching text", "Searched text"), "rg": ("Searching text", "Searched text"),
        "du": ("Measuring disk usage", "Measured disk usage"), "df": ("Checking disk space", "Checked disk space"),
        "ps": ("Checking running processes", "Checked running processes"), "kill": ("Stopping a process", "Stopped a process"),
        "pkill": ("Stopping a process", "Stopped a process"), "launchctl": ("Managing a background service", "Managed a background service"),
        "brew": ("Running Homebrew", "Ran Homebrew"), "ping": ("Pinging a device", "Pinged a device"),
        "arp": ("Listing network devices", "Listed network devices"), "tar": ("Packing files", "Packed files"),
        "unzip": ("Unpacking an archive", "Unpacked an archive"), "osascript": ("Running an AppleScript", "Ran an AppleScript"),
        "open": ("Opening an app", "Opened an app"), "mdls": ("Reading file details", "Read file details"),
        "tailscale": ("Checking Tailscale", "Checked Tailscale"), "uname": ("Checking the system", "Checked the system"),
        "sysctl": ("Checking the system", "Checked the system"), "xcodebuild": ("Building with Xcode", "Built with Xcode"),
        "gh": ("Using GitHub", "Used GitHub"), "docker": ("Using Docker", "Used Docker"),
    ]

    static func programPhrase(_ call: ActivityWork.Call) -> (String, String)? {
        guard call.title.hasPrefix("Running "), call.operationKind == .command else { return nil }
        return programWords[String(call.title.dropFirst("Running ".count)).lowercased()]
    }

    static func working(_ call: ActivityWork.Call) -> String {
        if let phrase = programPhrase(call) { return phrase.0 }
        return WorkNarration.acceptOperation(call.narrated) ?? namedCommand(call) ?? call.title
    }

    /// Verbs that only state effort. An outcome ("Merged", "Restored") is
    /// never read off a command line: a compound command can end well
    /// without that part having worked.
    private static let effortForms: [(live: String, past: String)] = [
        ("Checking", "Checked"), ("Reading", "Read"), ("Looking", "Looked"), ("Searching", "Searched"),
        ("Finding", "Looked for"), ("Counting", "Counted"), ("Listing", "Listed"), ("Reviewing", "Reviewed"),
        ("Fetching", "Fetched"), ("Comparing", "Compared"), ("Querying", "Queried"), ("Running", "Ran"),
        ("Working", "Worked"), ("Testing", "Tested"),
    ]

    /// The chat pill's name for an operation whose own label says nothing, so
    /// the pill and the step call the same operation by the same name.
    static func namedCommand(_ call: ActivityWork.Call) -> String? {
        let named: LiveStatus.PillOperation
        switch (call.operationKind, call.title) {
        case (.command, "Running a command"), (.command, "Running a script"), (.command, "Running a project task"),
             (.command, "Looking through files"), (.search, "Looking through files"), (.reading, "Looking through files"),
             (.records, "Looking through files"):
            named = LiveStatus.pillShell(call.invocation)
        case (.search, "Searching the project"), (.search, "Searching"):
            guard let pattern = call.invocation else { return nil }
            var args = ["pattern": pattern]
            args["path"] = call.location
            guard let pill = LiveStatus.pillOperation(for: LiveTool(id: call.id, name: "search_files", args: args)),
                  pill.text != "Searching files" else { return nil }
            named = .init(text: pill.text, specific: true)
        case (.lookup, "Looking it up"):
            guard let query = call.invocation, !query.contains("://"),
                  let pill = LiveStatus.pillOperation(for: LiveTool(id: call.id, name: "web_search", args: ["query": query])) else { return nil }
            named = pill
        default: return nil
        }
        guard named.specific, effortForms.contains(where: { named.text.hasPrefix($0.live + " ") }) else { return nil }
        return named.text
    }

    static func effortPast(_ label: String) -> String? {
        if label == "Looking it up" { return "Looked it up" }
        guard let form = effortForms.first(where: { label.hasPrefix($0.live + " ") }) else { return nil }
        return form.past + label.dropFirst(form.live.count)
    }

    /// A command nothing else can name still says what it worked with. It
    /// claims no outcome.
    static func familyHeadline(_ call: ActivityWork.Call) -> String? {
        LiveStatus.commandSubject(call.invocation).map { $0.search ? "Searched " + $0.text : "Worked on " + $0.text }
    }

    static func stepHeadline(_ call: ActivityWork.Call) -> String {
        let line = plainStepHeadline(call)
        // "Checked a service" over a command that stopped one is wrong, not
        // just vague: only a look is called one.
        if ["Checked a service", "Reviewed repository changes"].contains(line), call.narrated == nil, call.enriched == nil,
           case let named = LiveStatus.pillShell(call.invocation), named.specific,
           !effortForms.contains(where: { named.text.hasPrefix($0.live + " ") }) {
            return familyHeadline(call) ?? line
        }
        return ["Ran a command", "Ran a script"].contains(line) ? familyHeadline(call) ?? line : line
    }

    private static func plainStepHeadline(_ call: ActivityWork.Call) -> String {
        let label = working(call)
        switch call.result?.verdict {
        case nil, .unknown?:
            return label
        case .failed?:
            if call.title == "Running exit check" { return "Exit check failed" }
            let generic: [String: String] = ["Running a command": "A command failed", "Running a script": "A script failed",
                                             "Running a project task": "A project task failed", "Working on the task": "A step failed",
                                             "Using a connected app": "A connected app step failed", "Reading": "Reading a file failed",
                                             "Editing": "Editing a file failed", "Searching": "A search failed",
                                             "Looking it up": "A web lookup failed", "Looking through records": "Listing files failed"]
            return generic[label] ?? label + " failed"
        case .succeeded?:
            if call.result?.processID != nil { return "Started a background task" }
            if let phrase = programPhrase(call) { return phrase.1 }
            if let enriched = call.enriched, ActivityWork.isGenericDescription(call) { return enriched }
            if let done = ActivityWork.narratedAccomplishment(call) { return done }
            if namedCommand(call) != nil || label == "Looking it up", let done = effortPast(label) { return done }
            if let parts = ActivityWork.verbParts(label) {
                if parts.object.isEmpty {
                    return ActivityWork.groundedDescription(call, period: false) ?? parts.past
                }
                return parts.past + " " + parts.object
            }
            return ActivityWork.groundedDescription(call, period: false) ?? label
        }
    }

    static let findingWords = try! NSRegularExpression(pattern:
        #"(?i)\b(passed|failed|failing|error|warning|merged|created|deleted|removed|not found|no such|denied|succeeded|success|up to date|installed|already|stopped|restarted|running|pushed|ok)\b"#)

    private static func cleanOutputLine(_ raw: String) -> String? {
        var line = raw.trimmingCharacters(in: .whitespaces)
        line = line.replacingOccurrences(of: #"\u{1B}\[[0-9;]*m"#, with: "", options: .regularExpression)
        line = line.replacingOccurrences(of: #"^(?:[✓✔✗✘xX•*>-]|==+|--+)\s+"#, with: "", options: .regularExpression)
        line = line.replacingOccurrences(of: #"\s*[\(\[]?\b(?:in|after|took)?\s*\d+(?:\.\d+)?\s?(?:ms|s|sec|secs|seconds|m|min)\b[\)\]]?\s*$"#, with: "", options: .regularExpression)
        line = line.replacingOccurrences(of: #"^(?:error|fatal|warning|err)\s*:\s*"#, with: "", options: [.regularExpression, .caseInsensitive])
        // "ls: build.log: No such file or directory" -> the message.
        if let range = line.range(of: #"^[A-Za-z0-9_.\-/~]+:\s+(?:[^:]{1,60}:\s+)?"#, options: .regularExpression),
           GoalTitle.words(String(line[range.upperBound...])).count >= 2 {
            line = String(line[range.upperBound...])
        }
        // "ModuleNotFoundError: No module named 'yaml'. Did you mean: ...?"
        line = line.replacingOccurrences(of: #"^[A-Za-z]+(?:Error|Exception): "#, with: "", options: .regularExpression)
        if let hint = line.range(of: " Did you mean") { line = String(line[..<hint.lowerBound]) }
        line = line.trimmingCharacters(in: CharacterSet(charactersIn: " .;:"))
        // Usage hints and bare protocol status lines are not findings.
        if line.range(of: #"^(?:(?:To|Use|Try|See|Hint|Usage|Note)\b|(?:HTTP\S* )?\d{3} [A-Za-z ]{2,20}$)"#, options: [.regularExpression, .caseInsensitive]) != nil { return nil }
        guard let clean = ActivityText.sanitize(line, limit: 200), clean.count <= 100, clean.contains(where: \.isLetter),
              !clean.hasPrefix("{"), !clean.hasPrefix("["), !clean.contains("\":"),
              clean.filter({ $0 == "/" }).count <= 1, !SecretMasker.carriesSecret(clean) else { return nil }
        guard !looksLikeMachineOutput(raw) else { return nil }
        let lower = clean.lowercased()
        if lower.hasPrefix("exit code") || lower.hasPrefix("no exit code") || lower.contains("structured output") { return nil }
        if lower == "no such file or directory" { return "File or folder not found" }
        return clean
    }

    /// Table rows, diff lines, code, assignments and timestamps: a program
    /// wrote them for a program, so they are not a finding.
    static func looksLikeMachineOutput(_ raw: String) -> Bool {
        let line = raw.trimmingCharacters(in: .whitespaces)
        if line.contains("\t") || line.contains(" = ") || line.contains("::") || line.contains("->") || line.contains("()") { return true }
        if let first = line.first, "+@#|<$%".contains(first) { return true }
        if line.contains(where: { "{}|`\\".contains($0) }) { return true }
        return [#"\d{4}-\d{2}-\d{2}[T ]\d{2}:"#, #"\w\.\w+\("#, #"%[sd]\b"#, #"\w=\S"#, #" {3,}"#]
            .contains { line.range(of: $0, options: .regularExpression) != nil }
    }

    private static func outputLines(_ excerpt: String?) -> [String] {
        guard let excerpt else { return [] }
        let lines = excerpt.split(whereSeparator: \.isNewline).map(String.init)
        return lines.filter { line in
            let lower = line.lowercased()
            return !(lower.hasPrefix("exit code") || lower.hasPrefix("no exit code") || lower.hasPrefix("file read:")
                     || lower.hasPrefix("search returned") || lower.hasPrefix("top files:"))
        }
    }

    /// A line of output that reads as a sentence, not a file name or a
    /// listing row.
    static func isProse(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard GoalTitle.words(t).count >= 2, !t.hasPrefix("!"), !t.hasPrefix("-rw"), !t.hasPrefix("drw"), !t.hasPrefix("total ") else { return false }
        if t.range(of: #"\.[A-Za-z][A-Za-z0-9]{0,5}\)?$"#, options: .regularExpression) != nil { return false }
        return true
    }

    static func stepFinding(_ call: ActivityWork.Call, workOpen: Bool) -> String? {
        guard let result = call.result else { return workOpen ? nil : "Not confirmed" }
        switch result.verdict {
        case .unknown:
            return "Not confirmed"
        case .failed:
            let lines = outputLines(result.excerpt)
            let range = { (s: String) in NSRange(s.startIndex..., in: s) }
            let failure = try! NSRegularExpression(pattern: #"(?i)(cannot|could not|couldn't|unable|permission|denied|not found|no such|error|fatal|refused|timed out|timeout|failed|missing|invalid|not mergeable|required|not allowed)"#)
            let pick = lines.last(where: { isProse($0) && (findingWords.firstMatch(in: $0, range: range($0)) != nil || failure.firstMatch(in: $0, range: range($0)) != nil) })
                ?? (lines.count == 1 && GoalTitle.words(lines[0]).count >= 3 && isProse(lines[0]) ? lines[0] : nil)
            if let pick, let clean = cleanOutputLine(pick) { return clean.prefix(1).uppercased() + clean.dropFirst() }
            if let summary = result.hostSummary.flatMap({ agentLine($0, limit: 100) }), !summary.lowercased().contains("exit") { return summary }
            switch call.operationKind {
            case .reading: return "The file couldn't be read"
            case .editing: return "The change couldn't be made"
            case .search, .lookup: return "The search didn't complete"
            case .delegation: return "Couldn't hand this to a helper"
            case .command: return "The command reported an error"
            default: return "This step didn't succeed"
            }
        case .succeeded:
            if result.processID != nil { return "Running in the background" }
            if let count = result.returnedMatches {
                if count == 0 { return "No matches found" }
                if let top = result.excerpt?.range(of: "Top files: ") {
                    let names = result.excerpt![top.upperBound...].split(separator: "\n").first.map(String.init)?
                        .trimmingCharacters(in: CharacterSet(charactersIn: ". ")) ?? ""
                    let list = names.components(separatedBy: ", ").filter { !$0.isEmpty && $0.count <= 45 }.prefix(2)
                    if !list.isEmpty { return "Found matches in " + list.joined(separator: " and ") }
                }
                return "Found matches"
            }
            if let summary = result.hostSummary.flatMap({ agentLine($0, limit: 100) }),
               !summary.lowercased().contains("exit code"), summary.range(of: #"\d+ ms"#, options: .regularExpression) == nil {
                return summary
            }
            switch call.operationKind {
            case .delegation: return "Handed to a helper"
            case .editing: return result.confirmedArtwork == .artifact ? "Saved the change" : nil
            case .command:
                let lines = outputLines(result.excerpt)
                if lines.count == 1, let only = lines.first, only.count <= 40, let clean = cleanOutputLine(only),
                   findingWords.firstMatch(in: clean, range: NSRange(clean.startIndex..., in: clean)) == nil {
                    return "Returned " + clean
                }
                let range = { (s: String) in NSRange(s.startIndex..., in: s) }
                if let pick = lines.last(where: { isProse($0) && findingWords.firstMatch(in: $0, range: range($0)) != nil }),
                   let clean = cleanOutputLine(pick) { return clean.prefix(1).uppercased() + clean.dropFirst() }
                return nil
            default:
                return nil
            }
        }
    }

    static func stepExplanation(_ call: ActivityWork.Call, running: Bool) -> String {
        let headline = stepHeadline(call)
        let place = call.location.flatMap { ActivityText.sanitize(($0 as NSString).lastPathComponent, limit: 40) }
        let suffix = place.map { call.operationKind == .command ? " in \($0)" : (call.operationKind == .search ? " in \($0)" : "") } ?? ""
        if running { return headline + suffix + "." }
        switch call.result?.verdict {
        case .failed?:
            if let parts = ActivityWork.verbParts(working(call)) {
                let object = parts.object.isEmpty ? "it" : parts.object
                return "Tried to \(parts.base) \(object)\(suffix), but it didn't succeed."
            }
            return headline + "."
        case .succeeded?: return headline + suffix + "."
        default: return working(call) + suffix + ". The outcome wasn't confirmed."
        }
    }
}

extension ActivityWork {
    /// Stamps the moment a real title first became visible. From then on
    /// it is kept (see CocoCopy.establishedTitle).
    mutating func markTitleShownIfVisible(now: Date = Date()) {
        guard titleShownAt == nil, eligible, phase != .submitted || !calls.isEmpty,
              CocoCopy.establishedTitle(self) != nil else { return }
        titleShownAt = now
    }
}
