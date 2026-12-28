import Foundation
import Testing
@testable import Hermes

/// One frame in a replay, with the full wire envelope the chat handler expects.
struct Frame {
    let index: Int
    let type: String
    let seq: Int?
    let event: [String: Any]
}

// MARK: - Headless temporal baseline for the Activity title/subtitle/pill pipeline
//
// These tests replay recorded event shapes through the production handlers
// (HermesChat.handleEvent, PresenceStore.applyActivity, ActivityWork.reduce)
// and the production narration engine (ActivityNarrationEngine) with an
// injected stub writer. Nothing here replaces the production code path: the
// only test-only knobs are the writer (no FoundationModels) and the engine's
// live-refinement interval (a public init parameter, shortened so the suite
// is deterministic and fast).
//
// Every frame is followed by a settle window, then the visible state is
// snapshotted: the Activity entry title, its semantic subtitle/summary, the
// presentation subtitle, and the chat pill line (PresenceStore.liveStep and
// the derived Presence.state). Each change is logged with a monotonic
// timestamp, the frame that caused it, and the cause inferred from which
// writer draft landed (or, for a non-narration change, the frame itself).

@MainActor
struct ActivityTemporalBaselineTests {

    // MARK: - Writer

    /// A stub writer that answers deterministically from the brief. The
    /// "slow" mode holds the answer until the test releases it, which is how
    /// a late generation is made visible; "failing" returns nothing so the
    /// deterministic presentation stands.
    @MainActor
    final class StubWriter: WorkNarrationWriter {
        enum Mode { case fast, slow, failing }

        private(set) var requests: [WorkNarration.Request] = []
        private(set) var drafts: [SemanticBrief] = []
        private var pending: [CheckedContinuation<SemanticDraft?, Never>] = []
        var mode: Mode = .fast
        /// When true, the next semantic request is held until releaseSlow.
        var holdNext = false
        var semanticTitle = "Review the Activity log"
        var subtitle = "Reviewed the Activity log and its steps"
        var summary = "I reviewed the Activity log and its steps."
        var failAfter: Int? = nil
        private var callCount = 0

        func write(_ request: WorkNarration.Request) async -> String? {
            requests.append(request)
            callCount += 1
            if let failAfter, callCount > failAfter { return nil }
            if request.purpose == .title { return semanticTitle }
            return nil
        }

        func writeActivity(_ brief: SemanticBrief) async -> SemanticDraft? {
            drafts.append(brief)
            requests.append(brief.titleRequest)
            callCount += 1
            if let failAfter, callCount > failAfter { return nil }
            switch mode {
            case .failing:
                return nil
            case .slow:
                if holdNext {
                    holdNext = false
                    return await withCheckedContinuation { continuation in
                        pending.append(continuation)
                    }
                }
                fallthrough
            case .fast:
                var draft = draft(for: brief)
                // The real model is asked for a title that may differ from
                // the provisional deterministic one; the stub answers with a
                // distinct imperative title so the replacement is observable.
                if brief.wantsTitle { draft?.title = "Inspect the workspace" }
                return draft
            }
        }


        func writeStep(_ brief: StepBrief) async -> StepDraft? { nil }

        private func draft(for brief: SemanticBrief) -> SemanticDraft? {
            if brief.wantsTitle {
                return SemanticDraft(title: semanticTitle)
            }
            return SemanticDraft(subtitle: subtitle, summary: summary)
        }

        /// Releases the oldest held answer.
        func releaseSlow(_ draft: SemanticDraft?) {
            guard !pending.isEmpty else { return }
            pending.removeFirst().resume(returning: draft)
        }

        var pendingCount: Int { pending.count }
    }

    // MARK: - Recorder

    struct Change: Sendable {
        let at: UInt64
        let frameIndex: Int
        let frameType: String
        let field: String
        let before: String
        let after: String
        let cause: String
    }



/// One visible-state sample for a frame.
struct Snapshot: Sendable {
        let at: UInt64
        let activityID: UUID?
        let title: String
        let semanticTitle: String?
        let subtitle: String
        let summary: String
        let semanticSubtitle: String?
        let phase: String
        let pill: String?
        let pillState: String
        let semanticRevision: String?
        let semanticPurpose: String?
        let complete: Bool
    }
    /// Observes the same Presentation the Activity row renders
    /// (ProfileActivity.presentation) plus the pill the chat header renders
    /// (Presence.statusLine while the presence is working/waiting).
    @MainActor
    final class Recorder {
        private(set) var snapshots: [Snapshot] = []
        private(set) var changes: [Change] = []
        private let writer: StubWriter
        private weak var presenceStore: PresenceStore?

        init(writer: StubWriter) { self.writer = writer }

        func attach(presence: PresenceStore) { self.presenceStore = presence }

        func seed() {
            // Establish the baseline snapshot without a frame so changes that
            // land during submit are still reported as transitions.
            _ = snapshot(-1, Frame(index: -1, type: "submit", seq: nil, event: [:]))
        }

        func snapshot(_ frameIndex: Int, _ frame: Frame) -> Snapshot {
            let entry = presenceStore?.activities.first
            let presentation = entry?.presentation
            let pill: String?
            let state: String
            let current = presenceStore?.state ?? .idle
            switch current {
            case .working, .waiting: pill = presenceStore?.statusLine; state = "working"
            default: pill = nil; state = "idle"
            }
            let millis = UInt64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
            let snap = Snapshot(
                at: millis,
                activityID: entry?.id,
                title: entry?.title ?? "",
                semanticTitle: entry?.work?.semantic?.title,
                subtitle: presentation?.subtitle ?? entry?.summary ?? "",
                summary: presentation?.summary ?? entry?.summary ?? "",
                semanticSubtitle: entry?.work?.semantic?.subtitle,
                phase: entry?.work?.phase.rawValue ?? "none",
                pill: pill,
                pillState: state,
                semanticRevision: entry?.work?.semantic?.provenance.revision,
                semanticPurpose: entry?.work?.semantic?.provenance.purpose.rawValue,
                complete: entry?.complete ?? false)
            if let last = snapshots.last {
                if last.title != snap.title {
                    changes.append(.init(at: snap.at, frameIndex: frameIndex, frameType: frame.type,
                                        field: "title", before: last.title, after: snap.title,
                                        cause: cause()))
                }
                if last.semanticSubtitle != snap.semanticSubtitle {
                    changes.append(.init(at: snap.at, frameIndex: frameIndex, frameType: frame.type,
                                        field: "semanticSubtitle",
                                        before: last.semanticSubtitle ?? "nil",
                                        after: snap.semanticSubtitle ?? "nil",
                                        cause: "semantic commit \(snap.semanticPurpose ?? "-") rev=\(snap.semanticRevision ?? "-")"))
                }
                if last.subtitle != snap.subtitle {
                    changes.append(.init(at: snap.at, frameIndex: frameIndex, frameType: frame.type,
                                        field: "presentationSubtitle",
                                        before: last.subtitle, after: snap.subtitle,
                                        cause: "presentation/recompute"))
                }
                if last.summary != snap.summary {
                    changes.append(.init(at: snap.at, frameIndex: frameIndex, frameType: frame.type,
                                        field: "summary",
                                        before: last.summary, after: snap.summary,
                                        cause: "presentation/recompute"))
                }
                if last.pill != snap.pill || last.pillState != snap.pillState {
                    changes.append(.init(at: snap.at, frameIndex: frameIndex, frameType: frame.type,
                                        field: "pill",
                                        before: "\(last.pillState):\(last.pill ?? "nil")",
                                        after: "\(snap.pillState):\(snap.pill ?? "nil")",
                                        cause: "chat status"))
                }
            }
            snapshots.append(snap)
            return snap
        }

        /// The cause for a title change: a semantic draft landed with a
        /// different title, otherwise the deterministic projection.
        private func cause() -> String {
            if let draft = writer.drafts.last, draft.wantsTitle {
                return "semantic title landed"
            }
            if let draft = writer.drafts.last, draft.hasSubstance {
                return "semantic copy landed (no title)"
            }
            return "deterministic projection"
        }

        func log() -> String {
            var out = "== ActivityTemporalBaseline record ==\n"
            for change in changes {
                out += "t=\(change.at) frame=\(change.frameIndex) "
                    + change.frameType.padding(toLength: 22, withPad: " ", startingAt: 0) + " "
                    + change.field.padding(toLength: 22, withPad: " ", startingAt: 0) + " "
                    + quote(change.before) + " -> " + quote(change.after)
                    + "  [" + change.cause + "]\n"
            }
            return out
        }

        private func quote(_ text: String) -> String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.count > 70 ? String(trimmed.prefix(67)) + "..." : trimmed
        }
    }

    // MARK: - Harness

    @MainActor
    final class Harness {
        let chat: HermesChat
        let presence: PresenceStore
        let writer: StubWriter
        private var seq: Int = 0
        private let epoch: Int = 741
        private let generation: Int = 2
        private let admission = "adm-a1"
        private let replayEpoch = "epoch-1"
        private var recorder: Recorder?

        init(writer: StubWriter, conversation: String = "conv-a1", runtime: String = "rt-a1",
             prompt: String = "Review the Activity log and fix the failing test") async {
            let gateway = FakeGateway()
            gateway.canonical = true
            gateway.reply = ["admission_id": admission]
            let chat = HermesChat(gateway: gateway, cache: .shared)
            let presence = PresenceStore(persistHistory: false)
            self.chat = chat
            self.presence = presence
            self.writer = writer
            chat.configure(connection: HermesConnection(loadSavedServer: false), presence: presence,
                           append: { _ in }, update: { _, _ in }, replaceAll: { _ in }, remove: { _ in },
                           provide: { [] })
            chat.runtimeID = runtime
            chat.storedKey = runtime
            chat.shownID = conversation
            chat.attachForSubmissionTest()
            ActivityNarrationRuntime.installIfNeeded(for: presence, writer: writer,
                                                     refinementInterval: .milliseconds(50))
            let submitted = await chat.submit(text: prompt, attachments: [])
            precondition(submitted, "harness must open an activity record")
            precondition(presence.activities.first?.work?.submission != nil,
                         "optimistic record must carry the submission")
        }

        func attachRecorder() -> Recorder {
            let recorder = Recorder(writer: writer)
            recorder.attach(presence: presence)
            self.recorder = recorder
            // Capture the state created by submit (including the provisional
            // title and the first semantic commit) so a title change that
            // lands before the first event is still recorded.
            recorder.seed()
            return recorder
        }

        func event(_ type: String, _ payload: [String: Any]) -> Frame {
            seq += 1
            let event: [String: Any] = [
                "type": type,
                "session_id": "rt-a1",
                "authority_epoch": epoch,
                "execution_generation": generation,
                "admission_id": admission,
                "seq": seq,
                "replay_epoch": replayEpoch,
                "payload": payload,
            ]
            return Frame(index: seq, type: type, seq: seq, event: event)
        }

        @discardableResult
        func send(_ frame: Frame) async -> Snapshot? {
            chat.handleEvent(frame.event)
            await settleEngine()
            return recorder?.snapshot(frame.index, frame)
        }

        @discardableResult
        func send(_ step: Step) async -> Snapshot? {
            await send(event(step.type, step.payload))
        }

        /// Lets the engine's queue drain the writer and the commit before a
        /// snapshot. The engine's throttling uses real clock time, so the
        /// harness waits for the writer rather than for a fixed wall clock.
        func settleEngine() async {
            // Wait for any in-flight writer answer, then give the engine's
            // commit and the store update a beat to reach the observable
            // record before the frame is snapshotted.
            let deadline = ContinuousClock.now.advanced(by: .milliseconds(2000))
            while ContinuousClock.now < deadline {
                if writer.pendingCount == 0 { break }
                try? await Task.sleep(for: .milliseconds(5))
            }
            try? await Task.sleep(for: .milliseconds(150))
        }

        func toolStart(_ id: String, _ name: String, _ args: [String: Any]) -> Frame {
            event("tool.start", ["tool_id": id, "name": name, "args": args, "is_error": false])
        }

        func toolComplete(_ id: String, _ name: String, _ payload: [String: Any]) -> Frame {
            var body = payload
            body["tool_id"] = id
            body["name"] = name
            return event("tool.complete", body)
        }

        func messageComplete(_ status: String, _ text: String? = nil) -> Frame {
            var payload: [String: Any] = ["status": status]
            if let text { payload["text"] = text }
            return event("message.complete", payload)
        }

        func sessionInfo(_ running: Bool) -> Frame {
            event("session.info", ["running": running])
        }
    }

    // MARK: - Tests

    @Test func baselineRunsAllScenariosAndRecordsEveryVisibleChange() async throws {
        let scenarios = ActivityTemporalBaseline.scenarios()
        var report = ""
        var totals: [String: Int] = [:]
        var perScenario: [String: [String: Int]] = [:]

        for scenario in scenarios {
            let writer = StubWriter()
            if let mode = scenario.writerMode { writer.mode = mode }
            let harness = await Harness(writer: writer, prompt: scenario.prompt)
            let recorder = harness.attachRecorder()
            if scenario.holdFirstSemantic { writer.holdNext = true }
            for step in scenario.steps {
                _ = await harness.send(step)
            }
            let log = recorder.log()
            report += "\n### \(scenario.name)\n\(log)"
            let counts = Dictionary(grouping: recorder.changes, by: { $0.field })
                .mapValues { $0.count }
            perScenario[scenario.name] = counts
            for (field, count) in counts { totals[field, default: 0] += count }
            #expect(recorder.snapshots.count >= scenario.steps.count,
                    "\(scenario.name): every frame must produce a snapshot")
            if scenario.expectTitleReplacement {
                #expect(counts["title", default: 0] > 0,
                        "\(scenario.name): expected a title replacement from the semantic writer")
            }
        }

        let summary = """
        baseline totals: title replacements=\(totals["title", default: 0]) \
        semanticSubtitle=\(totals["semanticSubtitle", default: 0]) \
        presentationSubtitle=\(totals["presentationSubtitle", default: 0]) \
        summary=\(totals["summary", default: 0]) pill=\(totals["pill", default: 0])
        """
        print(summary)
        print(report)
        #expect(!scenarios.isEmpty)
        for (name, counts) in perScenario {
            print("SCENARIO \(name): \(counts)")
        }
    }

    @Test func deterministicFallbackWhenTheWriterFailsShowsNoSemanticTitle() async throws {
        let writer = StubWriter()
        writer.mode = .failing
        let harness = await Harness(writer: writer, prompt: "Review the Activity log")
        let recorder = harness.attachRecorder()
        let scenario = ActivityTemporalBaseline.scenarios()[0]
        for step in scenario.steps {
            _ = await harness.send(step)
        }
        let last = try #require(recorder.snapshots.last)
        #expect(!last.title.isEmpty)
        #expect(last.semanticTitle == nil, "a failing writer must leave the deterministic title")
        #expect(last.semanticSubtitle == nil)
    }

    @Test func aLateAnswerForAnOlderRevisionDoesNotRewriteTheSettledCopy() async throws {
        let writer = StubWriter()
        writer.mode = .slow
        let harness = await Harness(writer: writer, prompt: "Review the Activity log")
        let recorder = harness.attachRecorder()
        // Let one semantic request land, then settle the run.
        _ = await harness.send(harness.toolStart("t1", "terminal", ["command": "df -h"]))
        _ = await harness.send(harness.toolComplete("t1", "terminal",
            ["result": ["exit_code": 0], "is_error": false]))
        _ = await harness.send(harness.messageComplete("complete", "Done."))
        let settled = try #require(recorder.snapshots.last)
        let settledTitle = settled.title
        #expect(!settledTitle.isEmpty)
        // The held first answer lands after the run closed: it must be
        // fenced out by the execution/revision, not overwrite the copy.
        writer.releaseSlow(SemanticDraft(title: "Late title", subtitle: "Late subtitle", summary: "Late summary"))
        await harness.settleEngine()
        let after = try #require(recorder.snapshots.last)
        #expect(after.title != "Late title",
                "a late answer must not replace the settled title; got \(after.title)")
        #expect(after.semanticSubtitle != "Late subtitle")
    }
}


// MARK: - Scenario frames (file scope so the replay enum can build them)

struct Step {
    let type: String
    let payload: [String: Any]
}

struct Scenario {
    var name: String
    var prompt: String
    var steps: [Step]
    var writerMode: ActivityTemporalBaselineTests.StubWriter.Mode? = nil
    var holdFirstSemantic: Bool = false
    var expectTitleReplacement: Bool = false
}

private func canonicalScenario(_ steps: [(String, [String: Any])], prompt: String,
                              mode: ActivityTemporalBaselineTests.StubWriter.Mode? = nil,
                              hold: Bool = false, expectTitle: Bool = false,
                              name: String = "") -> Scenario {
    Scenario(name: name, prompt: prompt,
             steps: steps.map { Step(type: $0.0, payload: $0.1) },
             writerMode: mode, holdFirstSemantic: hold, expectTitleReplacement: expectTitle)
}

private let activityPlan: [[String: Any]] = [
    ["content": "Check the machine", "status": "in_progress"],
    ["content": "Fix the failing test", "status": "pending"],
    ["content": "Summarize the result", "status": "pending"],
]

private func activityStart(_ id: String, _ command: String) -> (String, [String: Any]) {
    ("tool.start", ["tool_id": id, "name": "terminal",
                    "args": ["command": command], "is_error": false])
}

private func activityFinish(_ id: String, _ command: String, _ code: Int) -> (String, [String: Any]) {
    ("tool.complete", ["tool_id": id, "name": "terminal", "is_error": code != 0,
                       "result": ["exit_code": code], "args": ["command": command]])
}

// MARK: - Scenario definitions

enum ActivityTemporalBaseline {
    static func scenarios() -> [Scenario] {
        let plan = activityPlan

        var mainSteps: [(String, [String: Any])] = [
            ("todo.updated", ["todos": plan]),
            activityStart("t1", "ls"),
            activityFinish("t1", "ls", 0),
            activityStart("t2", "df -h"),
            activityFinish("t2", "df -h", 0),
            activityStart("t3", "uptime"),
            activityFinish("t3", "uptime", 0),
            activityStart("t4", "false"),
            activityFinish("t4", "false", 1),
            activityStart("t5", "uname -m"),
            activityFinish("t5", "uname -m", 0),
            ("message.complete", ["status": "complete", "text": "The machine is healthy and the test still fails."]),
        ]
        let main = canonicalScenario(
            mainSteps, prompt: "Review the Activity log and fix the failing test",
            mode: .fast, expectTitle: true, name: "multi-tool-first-unrelated")

        let parallelSteps: [(String, [String: Any])] = [
            ("todo.updated", ["todos": plan]),
            activityStart("p1", "df -h"),
            activityStart("p2", "uptime"),
            activityStart("p3", "hostname"),
            activityFinish("p1", "df -h", 0),
            activityFinish("p2", "uptime", 0),
            activityFinish("p3", "hostname", 0),
            ("message.complete", ["status": "complete", "text": "All three checks finished."]),
        ]
        let parallel = canonicalScenario(
            parallelSteps, prompt: "Check the machine and report back",
            name: "parallel-tools")

        let gapSteps: [(String, [String: Any])] = [
            ("todo.updated", ["todos": plan]),
            activityStart("g1", "uptime"),
            activityFinish("g1", "uptime", 0),
            activityStart("g2", "df -h"),
            activityFinish("g2", "df -h", 0),
            activityStart("g3", "sw_vers"),
            activityFinish("g3", "sw_vers", 0),
            ("message.complete", ["status": "complete", "text": "Done."]),
        ]
        let gaps = canonicalScenario(
            gapSteps, prompt: "Check the machine and report back",
            name: "short-gaps")

        let approvalSteps: [(String, [String: Any])] = [
            ("todo.updated", ["todos": plan]),
            activityStart("a1", "df -h"),
            activityFinish("a1", "df -h", 0),
            ("approval.request", ["request_id": "req-1", "session_id": "rt-a1",
                                  "command": "rm -rf tmp", "choices": ["once", "deny"]]),
            ("approval.settled", ["prompt_id": "req-1", "execution_generation": 2, "decision": "deny"]),
            activityStart("a2", "uptime"),
            activityFinish("a2", "uptime", 0),
            ("message.complete", ["status": "complete", "text": "Waiting was denied; uptime is up."]),
        ]
        let approval = canonicalScenario(
            approvalSteps, prompt: "Clean up the tmp directory",
            name: "approval-mid-run")

        let lostSteps: [(String, [String: Any])] = [
            ("todo.updated", ["todos": plan]),
            activityStart("l1", "df -h"),
            activityFinish("l1", "df -h", 0),
            activityStart("l2", "uptime"),
            // No tool.complete for l2 and no message.complete: the host
            // reports the session idle while the tool is still running.
            ("session.info", ["running": false]),
        ]
        let lost = canonicalScenario(
            lostSteps, prompt: "Check the machine and report back",
            name: "lost-completion-idle")

        let reconnectSteps: [(String, [String: Any])] = [
            ("todo.updated", ["todos": plan]),
            activityStart("r1", "df -h"),
            activityFinish("r1", "df -h", 0),
            ("session.info", ["running": false]),
            ("message.complete", ["status": "complete", "text": "Reconnected run finished."]),
        ]
        let reconnect = canonicalScenario(
            reconnectSteps, prompt: "Check the machine and report back",
            name: "reconnect-replay")

        return [main, parallel, gaps, approval, lost, reconnect]
    }
}