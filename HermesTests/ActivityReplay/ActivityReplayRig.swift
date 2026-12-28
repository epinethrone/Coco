import Foundation
#if !COCO_REPLAY_CLI
@testable import Hermes
#endif

// MARK: - Activity replay rig
//
// Feeds recorded, host-shaped gateway frames through the production path the
// app uses: HermesChat.submit -> HermesChat.handleEvent -> PresenceStore
// (applyActivity, liveStep, activities) -> ActivityNarrationEngine (installed
// exactly as RootView installs it, with the production default refinement
// interval). Only the socket is replaced: ReplayGateway answers RPCs with the
// admission the host gave and records nothing else.
//
// Every visible surface is sampled at ~120 Hz for the whole replay and every
// change is logged with a timestamp relative to the session start:
//   PILL      what TopChrome passes to the chat header pill on the chat tab
//             (presence.statusLine while working/waiting, otherwise "")
//   PILL-SEEN the pill after StatusGlass's own queue (200 ms transitions,
//             snaps for urgent/empty lines), reproduced from
//             StatusPillPresentation. This is a model of the view, labelled.
//   AVATAR    presence.videoResource (Work / Avatar / paper orbit)
//   ROW       each visible Activity row: title | subtitle | status
//   DETAIL    the Activity detail summary and status text
//   STEPS     the step list (count and newest step title)
// At the end of each session the final row, detail summary and each step's
// title / result line / detail (action, bullets, metadata) are dumped.
//
// The same file builds into the HermesTests bundle (real app on device or on
// the Mac) and into the macOS swiftc fallback (COCO_REPLAY_CLI), which links
// the unmodified Foundation-only app sources.

struct ReplayEvent {
    let tMs: Double
    let event: [String: Any]
    var type: String { event["type"] as? String ?? "?" }
}

struct ReplayTurn {
    let prompt: String
    let label: String
    let events: [ReplayEvent]
}

struct ReplaySession {
    let name: String
    let title: String
    let origin: String
    let turns: [ReplayTurn]

    static func load(_ url: URL) throws -> ReplaySession {
        let data = try Data(contentsOf: url)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "replay", code: 1, userInfo: [NSLocalizedDescriptionKey: "not an object: \(url.lastPathComponent)"])
        }
        let turns = (root["turns"] as? [[String: Any]] ?? []).map { turn -> ReplayTurn in
            let events = (turn["events"] as? [[String: Any]] ?? []).compactMap { item -> ReplayEvent? in
                guard let event = item["event"] as? [String: Any] else { return nil }
                return ReplayEvent(tMs: (item["t_ms"] as? NSNumber)?.doubleValue ?? 0, event: event)
            }
            return ReplayTurn(prompt: turn["prompt"] as? String ?? "", label: turn["label"] as? String ?? "", events: events)
        }
        return ReplaySession(name: root["name"] as? String ?? url.deletingPathExtension().lastPathComponent,
                             title: root["title"] as? String ?? "", origin: root["origin"] as? String ?? "",
                             turns: turns)
    }
}

/// The only stand-in: the socket. RPCs succeed with the host's admission.
final class ReplayGateway: HermesGateway {
    var reply: [String: Any] = [:]
    private(set) var methods: [String] = []
    override func call(_ method: String, _ params: [String: Any] = [:], timeout: TimeInterval = 30) async throws -> [String: Any] {
        methods.append(method)
        return reply
    }
}

/// A writer that never answers, for runs that measure the deterministic path.
struct SilentNarrationWriter: WorkNarrationWriter {
    func write(_ request: WorkNarration.Request) async -> String? { nil }
    func writeActivity(_ brief: SemanticBrief) async -> SemanticDraft? { nil }
    func writeStep(_ brief: StepBrief) async -> StepDraft? { nil }
}

struct ReplayOptions {
    /// Real gaps longer than this are shortened to it (ms).
    var maxGapMs: Double = 8000
    /// Multiplies every (capped) gap. 1 = real time.
    var timeScale: Double = 1
    /// Quiet time after each turn's last frame, so dwell timers and
    /// narration land before the next prompt (ms).
    var settleMs: Double = 3000
    /// Pause between turns in addition to settle (ms).
    var interTurnMs: Double = 1500
    /// "production" = OnDeviceWorkNarrationWriter (what the app installs),
    /// "silent" = no writer answers.
    var writer: String = "production"
    var sampleMs: UInt64 = 8
    /// Assumed delay from the first prompt to the host's conversation title.
    var hostTitleMs: Double = 3000

    static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> ReplayOptions {
        var o = ReplayOptions()
        if let v = env["COCO_REPLAY_MAX_GAP_MS"].flatMap(Double.init) { o.maxGapMs = v }
        if let v = env["COCO_REPLAY_TIME_SCALE"].flatMap(Double.init) { o.timeScale = v }
        if let v = env["COCO_REPLAY_SETTLE_MS"].flatMap(Double.init) { o.settleMs = v }
        if let v = env["COCO_REPLAY_WRITER"] { o.writer = v }
        return o
    }
}

// MARK: - Observation

struct ReplayRow: Equatable {
    var id: UUID
    var title: String
    var subtitle: String
    var status: String
    var kind: String
    /// Short-form row line (`presentation.result`), logged as RESULT.
    var result: String = ""
}

struct ReplaySample: Equatable {
    var pill: String
    var presenceState: String
    var avatar: String
    var rows: [ReplayRow]
    var detailSummary: String
    var detailStatus: String
    var stepSignature: String
}

struct ReplayLogLine {
    let ms: Int
    let kind: String
    let text: String
}

/// StatusGlass's queue, reproduced from its source (Chrome.swift) with the
/// production StatusPillPresentation constants. The view itself is private;
/// this is a model, never reported as rendered evidence.
struct PillGlassModel {
    private(set) var current: String = ""
    private var target: String?
    private var transitionEnds: Double = 0
    private var latest: String = ""

    /// Returns the text that became visible, if any, at `now` (ms).
    mutating func update(_ value: String, now: Double) -> [(Double, String)] {
        var shown: [(Double, String)] = []
        latest = value
        shown += advance(now: now)
        if StatusPillPresentation.shouldSnap(from: current, to: value, reduceMotion: false) {
            target = nil
            if current != value { current = value; shown.append((now, value)) }
        } else if target == nil, value != current {
            target = value
            transitionEnds = now + StatusPillPresentation.transitionDuration * 1000
            shown.append((now, value))
        }
        return shown
    }

    mutating func advance(now: Double) -> [(Double, String)] {
        guard let pending = target, now >= transitionEnds else { return [] }
        current = pending
        target = nil
        if latest != current {
            let end = transitionEnds
            return update(latest, now: max(now, end))
        }
        return []
    }
}

@MainActor
final class ReplayRecorder {
    private let presence: PresenceStore
    private let start: ContinuousClock.Instant
    private(set) var lines: [ReplayLogLine] = []
    private var last: ReplaySample?
    private var glass = PillGlassModel()
    /// (ms, visible text) of the modeled pill.
    private(set) var seen: [(ms: Double, text: String)] = []
    /// (ms, source text) of the pill string TopChrome receives.
    private(set) var source: [(ms: Double, text: String)] = []
    private(set) var avatar: [(ms: Double, text: String)] = []
    /// Title/subtitle history per row id: (ms, value).
    private(set) var titles: [UUID: [(Double, String)]] = [:]
    private(set) var subtitles: [UUID: [(Double, String)]] = [:]
    /// Short-form result line history per row id (additive, 27 Dec).
    private(set) var results: [UUID: [(Double, String)]] = [:]
    /// Turn windows (submit ms, message.complete ms).
    var turnWindows: [(start: Double, end: Double?)] = []

    init(presence: PresenceStore, start: ContinuousClock.Instant) {
        self.presence = presence
        self.start = start
    }

    var nowMs: Double {
        let d = ContinuousClock.now - start
        return Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
    }

    func note(_ kind: String, _ text: String) {
        lines.append(.init(ms: Int(nowMs.rounded()), kind: kind, text: text))
    }

    static func describe(_ p: Presence) -> String {
        switch p {
        case .notSetUp: "notSetUp"
        case .offline: "offline"
        case .connecting: "connecting"
        case .idle: "idle"
        case .working: "working"
        case .waiting: "waiting"
        }
    }

    func sample() {
        let now = nowMs
        let state = presence.state
        let pill = (state == .working || state == .waiting) ? presence.statusLine : ""
        let rows = presence.visibleActivities.map { entry -> ReplayRow in
            let shown = entry.presentation
            var status = entry.complete ? (entry.outcome ?? "complete") : "live"
            if let mark = entry.rowStatusMark { status += "/\(mark)" }
            return ReplayRow(id: entry.id, title: shown.title, subtitle: shown.visibleResult, status: status, kind: entry.kind.rawValue,
                             result: shown.result)
        }
        let head = presence.visibleActivities.first
        let detail = head?.presentation
        let steps = head?.steps ?? []
        let sample = ReplaySample(
            pill: pill, presenceState: Self.describe(state), avatar: presence.videoResource, rows: rows,
            detailSummary: detail?.summary ?? "", detailStatus: detail?.statusText ?? "",
            stepSignature: "\(steps.count) \(steps.last?.title ?? "")")
        for (at, text) in glass.advance(now: now) { seen.append((at, text)); lines.append(.init(ms: Int(at), kind: "PILL-SEEN", text: text)) }
        defer { last = sample }
        guard sample != last else { return }
        let previous = last
        if previous?.pill != sample.pill || previous?.presenceState != sample.presenceState {
            note("PILL", "\(quote(sample.pill)) [\(sample.presenceState)]")
            if previous?.pill != sample.pill {
                source.append((now, sample.pill))
                for (at, text) in glass.update(sample.pill, now: now) {
                    seen.append((at, text)); lines.append(.init(ms: Int(at), kind: "PILL-SEEN", text: text))
                }
            }
        }
        if previous?.avatar != sample.avatar { avatar.append((now, sample.avatar)); note("AVATAR", sample.avatar) }
        let before = Dictionary(uniqueKeysWithValues: (previous?.rows ?? []).map { ($0.id, $0) })
        for row in sample.rows {
            let old = before[row.id]
            if old == nil { note("ROW+", "\(short(row.id)) \(row.kind) \(quote(row.title)) | \(quote(row.subtitle)) | \(row.status)") }
            if old?.title != row.title {
                titles[row.id, default: []].append((now, row.title))
                if old != nil { note("TITLE", "\(short(row.id)) \(quote(old!.title)) -> \(quote(row.title))") }
            }
            if old?.subtitle != row.subtitle {
                subtitles[row.id, default: []].append((now, row.subtitle))
                if old != nil { note("SUBTITLE", "\(short(row.id)) \(quote(old!.subtitle)) -> \(quote(row.subtitle))") }
            }
            if old?.result != row.result {
                results[row.id, default: []].append((now, row.result))
                note("RESULT", "\(short(row.id)) \(quote(old?.result ?? "")) -> \(quote(row.result))")
            }
            if let old, old.status != row.status { note("STATUS", "\(short(row.id)) \(old.status) -> \(row.status)") }
        }
        for gone in before.keys where !sample.rows.contains(where: { $0.id == gone }) { note("ROW-", short(gone)) }
        if previous?.detailSummary != sample.detailSummary { note("DETAIL", quote(sample.detailSummary, 160)) }
        if previous?.detailStatus != sample.detailStatus { note("DETAIL-STATUS", sample.detailStatus) }
        if previous?.stepSignature != sample.stepSignature { note("STEPS", sample.stepSignature) }
    }

    func short(_ id: UUID) -> String { String(id.uuidString.prefix(4)) }

    func quote(_ text: String, _ limit: Int = 90) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ⏎ ")
        return "\"" + (flat.count > limit ? String(flat.prefix(limit - 1)) + "…" : flat) + "\""
    }
}

// MARK: - Replay

@MainActor
final class ActivityReplayRunner {
    let session: ReplaySession
    let options: ReplayOptions
    let gateway = ReplayGateway()
    let chat: HermesChat
    let presence = PresenceStore(persistHistory: false)
    let connection = HermesConnection(loadSavedServer: false)
    let conversation: String
    let runtime = "replay-runtime"
    private(set) var recorder: ReplayRecorder!
    private(set) var messages: [ChatMessage] = []
    private(set) var writerDescription = ""
    /// Called after every dispatched frame (frame index, type). Rendering hooks.
    var onFrame: ((Int, String) async -> Void)?

    init(session: ReplaySession, options: ReplayOptions, cacheDirectory: URL) {
        self.session = session
        self.options = options
        self.conversation = "replay-\(session.name)"
        gateway.canonical = true
        chat = HermesChat(gateway: gateway, cache: ConversationCache(directory: cacheDirectory))
    }

    func prepare() {
        chat.configure(connection: connection, presence: presence,
                       append: { [weak self] in self?.messages.append($0) },
                       update: { [weak self] id, change in
                           guard let self, let i = self.messages.firstIndex(where: { $0.id == id }) else { return }
                           change(&self.messages[i])
                       },
                       replaceAll: { [weak self] in self?.messages = $0 },
                       remove: { [weak self] id in self?.messages.removeAll { $0.id == id } },
                       provide: { [weak self] in self?.messages ?? [] })
        chat.runtimeID = runtime
        chat.storedKey = runtime
        chat.shownID = conversation
        chat.attachForSubmissionTest()
        presence.shownConversation = conversation
        presence.applyServer(configured: true, state: .connected)
        presence.chatAttached = true
        let writer: WorkNarrationWriter
        if options.writer == "silent" {
            writer = SilentNarrationWriter()
            writerDescription = "silent (no writer answers)"
        } else {
            writer = OnDeviceWorkNarrationWriter()
            writerDescription = "OnDeviceWorkNarrationWriter (production), model available=\(OnDeviceWorkNarrationWriter.isAvailable)"
        }
        ActivityNarrationRuntime.installIfNeeded(for: presence, writer: writer)
    }

    func shutdown() {
        ActivityNarrationRuntime.remove(for: presence)
    }

    private func sleep(ms: Double) async {
        guard ms > 0 else { return }
        try? await Task.sleep(for: .milliseconds(Int(ms.rounded())))
    }

    private func scoped(_ event: [String: Any], admission: String) -> [String: Any] {
        var e = event
        if let s = e["session_id"] as? String, !s.isEmpty { e["session_id"] = runtime }
        if e["admission_id"] != nil { e["admission_id"] = admission }
        if var payload = e["payload"] as? [String: Any] {
            if payload["admission_id"] != nil { payload["admission_id"] = admission }
            if let s = payload["session_id"] as? String, !s.isEmpty { payload["session_id"] = runtime }
            e["payload"] = payload
        }
        return e
    }

    func run() async -> ReplayResult {
        prepare()
        let start = ContinuousClock.now
        recorder = ReplayRecorder(presence: presence, start: start)
        recorder.note("META", "session=\(session.name) origin=\(session.origin) turns=\(session.turns.count) writer=\(writerDescription) maxGapMs=\(Int(options.maxGapMs)) scale=\(options.timeScale)")
        let sampler = Task { @MainActor [recorder] in
            while !Task.isCancelled {
                recorder?.sample()
                try? await Task.sleep(for: .milliseconds(Int(options.sampleMs)))
            }
        }
        var frameIndex = 0
        var hostTitleSent = false
        for (turnIndex, turn) in session.turns.enumerated() {
            let admission = (turn.events.lazy.compactMap { $0.event["admission_id"] as? String }.first) ?? "adm-\(turnIndex + 1)"
            gateway.reply = ["admission_id": admission, "status": "queued", "sequence": turnIndex + 1]
            recorder.note("SUBMIT", "turn \(turnIndex + 1) [\(turn.label)] \(recorder.quote(turn.prompt, 120))")
            recorder.turnWindows.append((recorder.nowMs, nil))
            let submitted = await chat.submit(text: turn.prompt, attachments: [])
            if !submitted { recorder.note("ERROR", "submit refused") }
            recorder.sample()
            let t0 = recorder.nowMs
            var schedule = 0.0
            var previous = 0.0
            for item in turn.events {
                let gap = max(0, item.tMs - previous)
                previous = item.tMs
                schedule += min(gap, options.maxGapMs) * options.timeScale
                await sleep(ms: t0 + schedule - recorder.nowMs)
                let event = scoped(item.event, admission: admission)
                let payload = event["payload"] as? [String: Any]
                if item.type == "message.complete", payload?["status"] as? String == "interrupted" {
                    recorder.note("ACTION", "chat.stop() (the user pressed Stop)")
                    chat.stop()
                    await sleep(ms: 300)
                }
                frameIndex += 1
                recorder.note("FRAME", frameLabel(item.type, payload))
                chat.handleEvent(event)
                // Stored sessions keep the host's title but not when it was
                // pushed. The host sends it as the first turn starts, so it is
                // replayed `hostTitleMs` after that: an assumed delay.
                if turnIndex == 0, !hostTitleSent, !session.title.isEmpty, recorder.nowMs - t0 >= options.hostTitleMs {
                    hostTitleSent = true
                    recorder.note("FRAME", "session.title (assumed time)")
                    chat.handleEvent(["type": "session.title", "session_id": runtime,
                                      "payload": ["session_id": runtime, "title": session.title]])
                }
                recorder.sample()
                if item.type == "message.complete" {
                    recorder.turnWindows[recorder.turnWindows.count - 1].end = recorder.nowMs
                }
                await onFrame?(frameIndex, item.type)
            }
            await sleep(ms: options.settleMs)
            if turnIndex < session.turns.count - 1 { await sleep(ms: options.interTurnMs) }
        }
        recorder.sample()
        sampler.cancel()
        return ReplayResult.make(runner: self)
    }

    private func frameLabel(_ type: String, _ payload: [String: Any]?) -> String {
        var label = type
        if let name = payload?["name"] as? String { label += " \(name)" }
        if let ctx = payload?["context"] as? String, !ctx.isEmpty { label += " · " + String(ctx.prefix(60)) }
        if let running = payload?["running"] as? Bool { label += " running=\(running)" }
        if let status = payload?["status"] as? String { label += " status=\(status)" }
        return label
    }
}

// MARK: - Result and metrics

struct ReplayResult {
    var name: String
    var title: String
    var log: String
    var finalDump: String
    var metrics: [String: String]

    static let genericPills: Set<String> = [
        "Thinking", "Thinking…", "is working", "Working", "Running a command", "Running command",
        "Using tool", "Using a connected app", "Running a script", "Running a project task",
        "Following plan", "Looking up information", "Reading file", "Editing file", "Searching files",
        "Checking records", "Delegating", "Delegating work",
    ]

    static let rawStepPattern = try! NSRegularExpression(
        pattern: #"(?i)(exit(ed)? (with )?code|exit code \d|\bin \d+ ?ms\b|\d+ ms\b|\d+ matches? returned|^\s*\{|\"output\"|returned \d+)"#)

    @MainActor
    static func make(runner: ActivityReplayRunner) -> ReplayResult {
        let r = runner.recorder!
        let presence = runner.presence
        var log = r.lines.sorted { $0.ms < $1.ms }.map { String(format: "%7d ms  %-13@ %@", $0.ms, $0.kind as NSString, $0.text as NSString) }
        log.insert("== replay \(runner.session.name): \(runner.session.title) ==", at: 0)

        func inTurn(_ ms: Double) -> Bool {
            r.turnWindows.contains { ms >= $0.start && ms <= ($0.end ?? .infinity) }
        }
        // Pill metrics over the modeled visible pill, inside open turns.
        let seen = r.seen
        let pillChanges = seen.filter { inTurn($0.ms) }.count
        var falseIdle = 0
        for (i, s) in r.source.enumerated() where s.text.isEmpty && i > 0 {
            if r.turnWindows.contains(where: { s.ms > $0.start + 1 && $0.end.map { s.ms < $0 - 1 } ?? true }) { falseIdle += 1 }
        }
        var avatarStops = 0
        for (i, a) in r.avatar.enumerated() where i > 0 && r.avatar[i - 1].text == "Work" && a.text != "Work" {
            if r.turnWindows.contains(where: { a.ms > $0.start && $0.end.map { a.ms < $0 - 1 } ?? true }) { avatarStops += 1 }
        }
        var genericMs = 0.0, workingMs = 0.0, respondingMs = 0.0
        var dwells: [(Double, String)] = []
        for (i, s) in seen.enumerated() {
            let end = i + 1 < seen.count ? seen[i + 1].ms : r.nowMs
            guard !s.text.isEmpty, inTurn(s.ms) else { continue }
            let span = end - s.ms
            workingMs += span
            if genericPills.contains(s.text) { genericMs += span }
            if s.text == LiveStatus.responding { respondingMs += span }
            if i + 1 < seen.count, !seen[i + 1].text.isEmpty { dwells.append((span, s.text)) }
        }
        let shortest = dwells.min { $0.0 < $1.0 }
        // Title and subtitle replacements per row after the first non-empty value.
        func replacements(_ history: [UUID: [(Double, String)]]) -> Int {
            history.values.reduce(0) { total, values in
                let nonEmpty = values.filter { !$0.1.isEmpty }
                return total + max(0, nonEmpty.count - 1)
            }
        }
        let titleRepl = replacements(r.titles)
        let subtitleRepl = replacements(r.subtitles)
        let rows = presence.visibleActivities
        var dump: [String] = ["== final state \(runner.session.name) =="]
        dump.append("visible rows: \(rows.count)")
        var worst: [String] = []
        var referenceWorst: [String] = []
        for entry in rows {
            let shown = entry.presentation
            dump.append("ROW \(entry.kind.rawValue) complete=\(entry.complete) outcome=\(entry.outcome ?? "-") mark=\(entry.rowStatusMark.map { "\($0)" } ?? "-") time=\(entry.date)")
            dump.append("  title:    \(shown.title)")
            dump.append("  subtitle: \(shown.visibleResult)")
            dump.append("  status:   \(shown.statusText)  generation=\(shown.generation.rawValue)")
            dump.append("  summary:  \(shown.summary)")
            dump.append("  result:    \(shown.result)")
            dump.append("  paragraph: \(shown.paragraph)")
            dump.append("  badge:     \(shown.badge.label) [\(shown.badge.tone.rawValue)]\(shown.titlePending ? "  (title pending)" : "")")
            if !shown.highlights.isEmpty { dump.append("  highlights: \(shown.highlights.count)") }
            if !shown.phases.isEmpty { dump.append("  phases: " + shown.phases.map { "\($0.title)[\($0.state.rawValue)]" }.joined(separator: ", ")) }
            if !shown.deliverables.isEmpty { dump.append("  deliverables: " + shown.deliverables.map(\.name).joined(separator: ", ")) }
            for (n, step) in entry.steps.enumerated() {
                dump.append("  STEP \(n + 1) [\(step.state.rawValue)]\(step.isNote == true ? " note" : "") title: \(step.title)")
                dump.append("         result: \(step.detail)")
                if let headline = step.headline { dump.append("         headline: \(headline)") }
                if step.isNote != true { dump.append("         finding: \(step.finding ?? "-")") }
                if let detail = entry.work?.stepDetail(step.id) {
                    dump.append("         action: \(detail.action)")
                    for bullet in detail.bullets { dump.append("         • \(bullet)") }
                    if let meta = detail.metadata { dump.append("         meta: \(meta)") }
                    dump.append("         explanation: \(detail.explanation)")
                    for finding in detail.findings { dump.append("         ◦ \(finding)") }
                    if let command = detail.command { dump.append("         [disclosure] \(command)\(detail.location.map { " @ \($0)" } ?? "")") }
                }
                let referenceJoined = [step.headline ?? "", step.finding ?? ""].joined(separator: " ")
                let referenceRange = NSRange(referenceJoined.startIndex..., in: referenceJoined)
                if step.isNote != true, rawStepPattern.firstMatch(in: referenceJoined, range: referenceRange) != nil, referenceWorst.count < 2 {
                    referenceWorst.append("\(step.headline ?? "") / \(step.finding ?? "")")
                }
                // The two lines the step row draws.
                let line = step.headline ?? step.title
                let under = step.headline == nil ? step.detail : (step.finding ?? "")
                let joined = [line, under].joined(separator: " ")
                let range = NSRange(joined.startIndex..., in: joined)
                if rawStepPattern.firstMatch(in: joined, range: range) != nil, worst.count < 2 {
                    worst.append("\(line) / \(under)")
                }
            }
        }
        let head = rows.first?.presentation
        let metrics: [String: String] = [
            "session": runner.session.name,
            "turns": "\(runner.session.turns.count)",
            "final_title": head?.title ?? "",
            "final_subtitle": head?.visibleResult ?? "",
            "visible_rows": "\(rows.count)",
            "row_titles": rows.map { $0.presentation.title }.joined(separator: " ‖ "),
            "title_replacements": "\(titleRepl)",
            "subtitle_replacements": "\(subtitleRepl)",
            "pill_changes": "\(pillChanges)",
            "false_idles": "\(falseIdle)",
            "avatar_stops": "\(avatarStops)",
            "generic_pill_share": workingMs > 0 ? String(format: "%.0f%%", genericMs / workingMs * 100) : "-",
            "responding_share": workingMs > 0 ? String(format: "%.0f%%", respondingMs / workingMs * 100) : "-",
            "shortest_dwell": shortest.map { String(format: "%.0f ms (%@)", $0.0, $0.1 as NSString) } ?? "-",
            "worst_steps": worst.joined(separator: " ‖ "),
            "final_result": head?.result ?? "",
            "result_replacements": "\(replacements(r.results))",
            "row_results": rows.map { $0.presentation.result }.joined(separator: " ‖ "),
            "reference_worst_steps": referenceWorst.joined(separator: " ‖ "),
            "writer": runner.writerDescription,
        ]
        return ReplayResult(name: runner.session.name, title: runner.session.title,
                            log: log.joined(separator: "\n"), finalDump: dump.joined(separator: "\n"), metrics: metrics)
    }

    static func table(_ results: [ReplayResult]) -> String {
        var out = "| session | title | title repl | subtitle repl | pill changes | false idles | avatar stops | generic pill | shortest dwell | rows | subtitle | worst step lines | result repl | result | muse worst steps |\n"
        out += "|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|\n"
        for r in results {
            let m = r.metrics
            func cell(_ k: String) -> String { (m[k] ?? "").replacingOccurrences(of: "|", with: "/").replacingOccurrences(of: "\n", with: " ") }
            out += "| \(cell("session")) | \(cell("final_title")) | \(cell("title_replacements")) | \(cell("subtitle_replacements")) | \(cell("pill_changes")) | \(cell("false_idles")) | \(cell("avatar_stops")) | \(cell("generic_pill_share")) | \(cell("shortest_dwell")) | \(cell("visible_rows")) | \(cell("final_subtitle")) | \(cell("worst_steps")) | \(cell("result_replacements")) | \(cell("final_result")) | \(cell("reference_worst_steps")) |\n"
        }
        return out
    }
}

// MARK: - Driver shared by the test and the CLI

enum ActivityReplayDriver {
    /// Finds *.session.json in the input directory, replays each, writes
    /// <name>.log.txt, <name>.final.txt and baseline.md / metrics.json to out.
    @MainActor
    static func runAll(input: URL, output: URL, options: ReplayOptions,
                       configure: ((ActivityReplayRunner) -> Void)? = nil,
                       finished: ((ActivityReplayRunner, ReplayResult) async -> Void)? = nil) async throws -> [ReplayResult] {
        let fm = FileManager.default
        try fm.createDirectory(at: output, withIntermediateDirectories: true)
        let only = ProcessInfo.processInfo.environment["COCO_REPLAY_ONLY"]
            .map { Set($0.split(separator: ",").map(String.init)) }.flatMap { $0.isEmpty ? nil : $0 }
        let files = try fm.contentsOfDirectory(at: input, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasSuffix(".session.json") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var results: [ReplayResult] = []
        for file in files {
            let session = try ReplaySession.load(file)
            if let only, !only.contains(session.name) { continue }
            let cache = fm.temporaryDirectory.appendingPathComponent("coco-replay-cache-\(UUID().uuidString)")
            try fm.createDirectory(at: cache, withIntermediateDirectories: true)
            let runner = ActivityReplayRunner(session: session, options: options, cacheDirectory: cache)
            configure?(runner)
            let result = await runner.run()
            await finished?(runner, result)
            runner.shutdown()
            try? fm.removeItem(at: cache)
            try result.log.write(to: output.appendingPathComponent("\(session.name).log.txt"), atomically: true, encoding: .utf8)
            try result.finalDump.write(to: output.appendingPathComponent("\(session.name).final.txt"), atomically: true, encoding: .utf8)
            results.append(result)
            print("REPLAY \(session.name): " + (result.metrics.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")))
        }
        let table = ReplayResult.table(results)
        try table.write(to: output.appendingPathComponent("baseline.md"), atomically: true, encoding: .utf8)
        let json = try JSONSerialization.data(withJSONObject: results.map(\.metrics), options: [.prettyPrinted, .sortedKeys])
        try json.write(to: output.appendingPathComponent("metrics.json"))
        print(table)
        return results
    }
}
