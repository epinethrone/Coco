import Foundation
import Testing
@testable import Hermes

/// Semantic Activity: evidence (Layer A), the versioned semantic record and
/// its migration (Layer B), and unified on-device narration with lifecycle,
/// fencing and fallbacks (Layer C). Every model answer here comes from an
/// injected fake writer; these tests say nothing about real model quality.
@MainActor
@Suite(.serialized)
struct ActivitySemanticTests {
    // MARK: - Fakes and fixtures

    /// Records every semantic brief the production engine sends and answers
    /// with a scripted draft, or holds the answer until the test releases it.
    @MainActor
    final class FakeSemanticWriter: WorkNarrationWriter {
        var briefs: [SemanticBrief] = []
        var labelRequests: [WorkNarration.Request] = []
        var hold = false
        var pending: [(brief: SemanticBrief, resume: CheckedContinuation<SemanticDraft?, Never>)] = []
        var respond: (SemanticBrief) -> SemanticDraft? = { _ in nil }

        func write(_ request: WorkNarration.Request) async -> String? {
            labelRequests.append(request)
            return nil
        }

        func writeActivity(_ brief: SemanticBrief) async -> SemanticDraft? {
            briefs.append(brief)
            if hold { return await withCheckedContinuation { pending.append((brief, $0)) } }
            return respond(brief)
        }

        func answer(_ index: Int, _ draft: SemanticDraft?) { pending[index].resume.resume(returning: draft) }
    }

    func waitUntil(_ timeout: Duration = .seconds(3), _ condition: @MainActor () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func settle() async { try? await Task.sleep(for: .milliseconds(150)) }

    func store(_ writer: WorkNarrationWriter?) -> PresenceStore {
        let presence = PresenceStore(persistHistory: false)
        if let writer {
            ActivityNarrationRuntime.installIfNeeded(for: presence, writer: writer, refinementInterval: .zero)
        }
        return presence
    }

    func call(_ id: String, _ operation: ActivityWork.Operation, _ verdict: ActivityWork.Verdict? = .succeeded,
              exitCode: Int? = nil, sequence: Int? = nil) -> ActivityWork.Call {
        ActivityWork.Call(id: id, title: operation.label, operationKind: operation.kind, iconKind: operation.iconKind,
                          specific: operation.specific, evidence: operation.evidence, started: true,
                          startSequence: sequence, result: verdict.map { ActivityWork.Result(verdict: $0, exitCode: exitCode) },
                          completionSequence: sequence.map { $0 + 1 })
    }

    func op(_ name: String, _ args: [String: Any]) -> ActivityWork.Operation { ActivityWork.operation(name: name, args: args) }

    func entry(_ work: ActivityWork, conversation: String = "srv|default|c") -> ProfileActivity {
        var entry = ProfileActivity(kind: .task, title: "", summary: "", complete: false, conversation: conversation)
        work.project(&entry)
        entry.work = work
        return entry
    }

    func canonical(_ type: String, generation: Int, seq: Int, authority: Int = 1,
                   payload: [String: Any] = [:]) -> [String: Any] {
        ["type": type, "session_id": "rt", "authority_epoch": authority, "execution_generation": generation,
         "admission_id": "adm-\(generation)", "seq": seq, "replay_epoch": "epoch-1", "payload": payload]
    }

    // MARK: - 1. Long, multi-objective requests keep their task context

    @Test func longMultiObjectiveRequestKeepsItsTaskContext() async throws {
        let writer = FakeSemanticWriter()
        let presence = store(writer)
        defer { ActivityNarrationRuntime.remove(for: presence) }
        let prompt = """
        Quick context first: I've been using the app all week and something feels off with the chat.

        Please investigate why background reminders appear as chat bubbles, fix the notification filter, \
        and add a regression test for the marker handling. Afterwards, update the release notes.
        """
        let id = presence.newActivityWork(conversation: "srv|default|long", prompt: prompt, submission: "s1", legacy: false)
        let work = try #require(presence.activity(id)?.work)
        // The display seed is short and stops in the framing sentence; the
        // objective keeps the actual tasks from the second paragraph.
        #expect((work.intent ?? "").count <= 80)
        #expect(work.intent?.contains("regression") != true)
        let objective = try #require(work.objective)
        #expect(objective.contains("background reminders appear as chat bubbles"))
        #expect(objective.contains("regression test"))
        #expect(objective.contains("release notes"))
        await waitUntil { !writer.briefs.isEmpty }
        let brief = try #require(writer.briefs.first)
        #expect(brief.objective?.contains("fix the notification filter") == true)
        #expect(brief.objective?.contains("release notes") == true)
        #expect(brief.prompt.contains("REQUEST:"))
        #expect(brief.prompt.contains("add a regression test"))
    }

    // MARK: - 2. The first todo item cannot title the whole activity

    @Test func firstTodoItemCannotDominateTheTitle() async throws {
        let plan = ["Read the notification code", "Patch the filter", "Run the tests"]
        let title = try #require(WorkNarration.deterministicTitle(
            intent: "Fix the notification filter so background reminders stay out of chat", plan: plan))
        #expect(title != "Read the notification code")
        #expect(title.lowercased().contains("notification filter"), "got: \(title)")

        // A writer that answers with the first plan step is rejected, and
        // the request-derived title stays.
        let writer = FakeSemanticWriter()
        writer.respond = { $0.plan.isEmpty ? nil : SemanticDraft(title: "Read the notification code") }
        let presence = store(writer)
        defer { ActivityNarrationRuntime.remove(for: presence) }
        let id = presence.newActivityWork(conversation: "srv|default|todo", prompt: "Fix the notification filter so background reminders stay out of chat",
                                          submission: "s2", legacy: false)
        presence.updateWork(id) { work in
            work.reduce(.start)
            work.plan = plan.map { .init(content: $0, status: "pending") }
        }
        await waitUntil { writer.briefs.contains { $0.wantsTitle && !$0.plan.isEmpty } }
        await settle()
        #expect(writer.briefs.contains { $0.wantsTitle && $0.plan.count == 3 })
        #expect(presence.activity(id)?.title != "Read the notification code")
        #expect(presence.activity(id)?.title.lowercased().contains("notification filter") == true)
    }

    // MARK: - 3. Permitted reasoning-derived intent reaches the production writer

    @Test func reasoningIntentReachesTheProductionWriterThroughChatRouting() async throws {
        let h = ChatHarness()
        let writer = FakeSemanticWriter()
        ActivityNarrationRuntime.installIfNeeded(for: h.presence, writer: writer, refinementInterval: .zero)
        defer { ActivityNarrationRuntime.remove(for: h.presence) }
        h.chat.handleEvent(["type": "message.start"])
        // Streamed in arbitrary chunks, as the host sends it.
        for chunk in ["The user wants the reminder fil", "ter fixed. I'll trace how background no",
                      "tices reach the chat before changing anything. Hmm"] {
            h.chat.handleEvent(["type": "reasoning.delta", "payload": ["text": chunk]])
        }
        h.chat.handleEvent(["type": "tool.start",
                            "payload": ["name": "read_file", "tool_id": "r1", "args": ["path": "Notifications.swift"]]])
        await waitUntil { writer.briefs.contains { !$0.intentCues.isEmpty } }
        let brief = try #require(writer.briefs.last { !$0.intentCues.isEmpty })
        #expect(brief.intentCues.contains { $0.contains("trace how background notices reach the chat") })
        #expect(brief.intentCues.contains { $0.contains("reminder filter fixed") })
        #expect(brief.prompt.contains("INTENT (unverified"))
        // An unfinished fragment is never a cue.
        #expect(!brief.intentCues.contains { $0.contains("Hmm") })
        // The reasoning never became chat content.
        #expect(!h.messages.contains { $0.text.contains("trace how background") })
    }

    // MARK: - 4. Raw reasoning and sensitive payloads are not persisted, logged or displayed

    @Test func rawReasoningAndSecretsNeverReachStorageOrDisplay() async throws {
        let h = ChatHarness()
        let writer = FakeSemanticWriter()
        // A writer that tries to echo the private reasoning back.
        writer.respond = { brief in
            SemanticDraft(subtitle: "I'll trace how background notices reach the chat before changing anything",
                          summary: brief.intentCues.first,
                          highlights: [.init(text: "I'll trace how background notices reach the chat before changing anything", basis: "intended")])
        }
        ActivityNarrationRuntime.installIfNeeded(for: h.presence, writer: writer, refinementInterval: .zero)
        defer { ActivityNarrationRuntime.remove(for: h.presence) }
        h.chat.handleEvent(["type": "message.start"])
        h.chat.handleEvent(["type": "reasoning.delta", "payload": ["text": "I'll trace how background notices reach the chat before changing anything. "]])
        h.chat.handleEvent(["type": "reasoning.delta", "payload": ["text": "I need to use the api_key sk-abcdefghijklmnop1234 from the config. "]])
        let record = try #require(h.presence.activities.first?.id)
        let cues = h.presence.semanticContext(for: record).intentCues
        #expect(cues.count == 1)
        #expect(!cues.contains { $0.contains("sk-") || $0.lowercased().contains("api_key") })
        h.chat.handleEvent(["type": "tool.start",
                            "payload": ["name": "read_file", "tool_id": "r1", "args": ["path": "Notifications.swift"]]])
        h.chat.handleEvent(["type": "tool.complete",
                            "payload": ["name": "read_file", "tool_id": "r1", "result": ["content": "ok"]]])
        h.chat.handleEvent(["type": "message.complete", "payload": ["status": "complete", "text": "I looked at the notification code."]])
        await waitUntil { writer.briefs.contains { $0.purpose == .final } }
        await settle()
        let entry = try #require(h.presence.activity(record))
        // Never stored with the record.
        let stored = String(decoding: try JSONEncoder().encode(h.presence.activities), as: UTF8.self)
        #expect(!stored.contains("trace how background notices"))
        #expect(!stored.contains("sk-abcdefghijklmnop1234"))
        // Never displayed: the echo was rejected by validation.
        let shown = entry.presentation
        for text in [shown.title, shown.subtitle, shown.summary] + shown.highlights.map(\.text) + entry.steps.map(\.title) {
            #expect(!text.contains("trace how background notices"))
        }
        // Released once the final narration ran.
        #expect(h.presence.transientActivityEvidence[record] == nil)
        // A settled record takes no more reasoning.
        h.presence.noteReasoning("I'll do something else entirely now. ", record: record)
        #expect(h.presence.transientActivityEvidence[record] == nil)
    }

    // MARK: - 5. Meaningful new evidence refines a provisional title

    @Test func meaningfulEvidenceRefinesAProvisionalTitleWithoutFlicker() async throws {
        let writer = FakeSemanticWriter()
        writer.respond = { brief in
            guard brief.wantsTitle, brief.operations.contains(where: { $0.label.contains("Sidebar") }) else { return nil }
            return SemanticDraft(title: "Investigate sidebar layout")
        }
        let presence = store(writer)
        defer { ActivityNarrationRuntime.remove(for: presence) }
        let id = presence.newActivityWork(conversation: "srv|default|refine", prompt: "Look at the sidebar thing", submission: "s5", legacy: false)
        let provisional = try #require(presence.activity(id)?.title)
        await waitUntil { writer.briefs.count == 1 }
        #expect(presence.activity(id)?.title == provisional)
        let read = op("read_file", ["path": "SidebarLayout.swift"])
        presence.updateWork(id) { work in
            work.reduce(.start)
            work.reduce(.callStarted("r1", read.label, operation: read))
        }
        await waitUntil { presence.activity(id)?.title == "Investigate sidebar layout" }
        #expect(presence.activity(id)?.title == "Investigate sidebar layout")
        // More work does not re-ask for, or change, an established title.
        let asked = writer.briefs.filter(\.wantsTitle).count
        for index in 0..<4 {
            let more = op("search_files", ["pattern": "offset\(index)"])
            presence.updateWork(id) { $0.reduce(.callStarted("q\(index)", more.label, operation: more)) }
        }
        await settle()
        #expect(writer.briefs.filter(\.wantsTitle).count == asked)
        #expect(presence.activity(id)?.title == "Investigate sidebar layout")
    }

    // MARK: - 6. Late answers cannot overwrite newer revisions or resurrect work

    @Test func lateAnswersCannotOverwriteNewerEvidenceOrResurrectFinishedWork() async throws {
        let writer = FakeSemanticWriter()
        writer.hold = true
        let presence = store(writer)
        defer { ActivityNarrationRuntime.remove(for: presence) }
        let id = presence.newActivityWork(conversation: "srv|default|late", prompt: "Investigate the sidebar layout jump",
                                          submission: "s6", legacy: false)
        await waitUntil { writer.pending.count == 1 }
        let read = op("read_file", ["path": "SidebarLayout.swift"])
        presence.updateWork(id) { work in
            work.reduce(.start)
            work.reduce(.callStarted("r1", read.label, operation: read))
        }
        await waitUntil { writer.pending.count == 2 }
        try #require(writer.pending.count == 2)
        #expect(writer.pending[0].brief.revision != writer.pending[1].brief.revision)
        writer.answer(1, SemanticDraft(subtitle: "Reading the sidebar layout code",
                                       summary: "Looking into why the sidebar layout jumps by reading its layout code."))
        await waitUntil { presence.activity(id)?.work?.semantic?.summary != nil }
        writer.answer(0, SemanticDraft(title: "Review stale sidebar notes", subtitle: "Stale sidebar layout copy",
                                       summary: "Stale sidebar layout summary."))
        await settle()
        #expect(presence.activity(id)?.work?.semantic?.summary == "Looking into why the sidebar layout jumps by reading its layout code.")
        #expect(presence.activity(id)?.title != "Review stale sidebar notes")
        #expect(presence.activity(id)?.presentation.generation == .generated)

        // A live answer that arrives after the run settled is rejected and
        // never reopens the record.
        presence.updateWork(id) { $0.reduce(.callFinished("r1", read.label, .init(verdict: .succeeded), wire: true, operation: read)) }
        await waitUntil { writer.pending.count == 3 }
        presence.updateWork(id) { $0.reduce(.ending(.complete, userRow: nil)) }
        await waitUntil { writer.pending.count == 4 }
        try #require(writer.pending.count == 4)
        #expect(writer.pending[3].brief.purpose == .final)
        writer.answer(2, SemanticDraft(summary: "Still reading the sidebar layout code."))
        await settle()
        let settled = try #require(presence.activity(id))
        #expect(settled.complete)
        #expect(settled.work?.phase == .complete)
        #expect(settled.work?.semantic?.summary != "Still reading the sidebar layout code.")
        #expect(settled.presentation.generation == .outdated)
        writer.answer(3, SemanticDraft(summary: "Read the sidebar layout code to look into the jump; no change was made."))
        await waitUntil { settled.work?.semantic?.summary != presence.activity(id)?.work?.semantic?.summary }
        #expect(presence.activity(id)?.work?.semantic?.provenance.purpose == .final)
        #expect(presence.activity(id)?.presentation.summary == "Read the sidebar layout code to look into the jump; no change was made.")
    }

    // MARK: - 7. Parallel, parked and resumed activities stay isolated

    @Test func parallelParkedAndResumedActivitiesStayIsolated() async throws {
        let writer = FakeSemanticWriter()
        let presence = store(writer)
        defer { ActivityNarrationRuntime.remove(for: presence) }
        let conversation = "srv|default|parallel"
        let a = try #require(presence.applyActivity(canonical("message.start", generation: 1, seq: 1),
                                                    conversation: conversation, session: "rt", canonical: true, preferred: nil))
        let b = try #require(presence.applyActivity(canonical("message.start", generation: 2, seq: 2),
                                                    conversation: conversation, session: "rt", canonical: true, preferred: nil))
        #expect(a != b)
        presence.noteReasoning("I'll compare the two sidebar layouts side by side. ", record: a)
        presence.noteReasoning("I need to check the weather for Saturday morning. ", record: b)
        _ = presence.applyActivity(canonical("tool.start", generation: 1, seq: 3,
                                             payload: ["tool_call_id": "a1", "name": "read_file", "args": ["path": "Sidebar.swift"]]),
                                   conversation: conversation, session: "rt", canonical: true, preferred: nil)
        _ = presence.applyActivity(canonical("tool.start", generation: 2, seq: 4,
                                             payload: ["tool_call_id": "b1", "name": "web_search", "args": ["query": "weather Saturday"]]),
                                   conversation: conversation, session: "rt", canonical: true, preferred: nil)
        await waitUntil { writer.briefs.contains { $0.record == a && !$0.operations.isEmpty } && writer.briefs.contains { $0.record == b && !$0.operations.isEmpty } }
        let briefA = try #require(writer.briefs.last { $0.record == a })
        let briefB = try #require(writer.briefs.last { $0.record == b })
        #expect(briefA.operations.map(\.label) == ["Reading Sidebar.swift"])
        #expect(briefB.operations.map(\.label).allSatisfy { !$0.contains("Sidebar") })
        #expect(briefA.intentCues.allSatisfy { !$0.contains("weather") })
        #expect(briefB.intentCues.allSatisfy { !$0.contains("sidebar") })
        #expect(presence.activity(a)?.work?.calls.map(\.id) == ["a1"])
        #expect(presence.activity(b)?.work?.calls.map(\.id) == ["b1"])

        // A different conversation never sees either record's evidence.
        let other = presence.newActivityWork(conversation: "srv|default|other", prompt: "Tidy the downloads folder", submission: "o1", legacy: false)
        #expect(presence.semanticContext(for: other).intentCues.isEmpty)

        // Resumed under a new execution: cues from the parked one are dropped.
        presence.updateWork(a) { $0.execution = ActivityWork.Execution(authority: 2, generation: 1, admission: "adm-r") }
        #expect(presence.semanticContext(for: a).intentCues.isEmpty)
        presence.noteReasoning("I'll finish the sidebar comparison now. ", record: a)
        #expect(presence.semanticContext(for: a).intentCues == ["I'll finish the sidebar comparison now"])
        #expect(presence.semanticContext(for: b).intentCues.allSatisfy { !$0.contains("sidebar") })
    }

    // MARK: - 8. Replay and reconnection neither duplicate nor contaminate

    @Test func replayAndReconnectionDoNotDuplicateOrContaminate() async throws {
        let writer = FakeSemanticWriter()
        writer.respond = { brief in
            brief.purpose == .final
                ? SemanticDraft(summary: "Searched the project for the cache limit and read the cache settings.")
                : SemanticDraft(summary: "Searching the project for the cache limit.")
        }
        let presence = store(writer)
        defer { ActivityNarrationRuntime.remove(for: presence) }
        let conversation = "srv|default|replay"
        let events: [[String: Any]] = [
            canonical("message.start", generation: 3, seq: 1),
            canonical("tool.start", generation: 3, seq: 2, payload: ["tool_call_id": "s1", "name": "search_files", "args": ["pattern": "cacheLimit"]]),
            canonical("tool.complete", generation: 3, seq: 3, payload: ["tool_call_id": "s1", "name": "search_files", "result": ["matches": [["path": "Cache.swift"]]]]),
            canonical("message.complete", generation: 3, seq: 4, payload: ["status": "complete", "text": "The cache limit is 64 MiB."]),
        ]
        for event in events {
            presence.applyActivity(event, conversation: conversation, session: "rt", canonical: true, preferred: nil)
        }
        await waitUntil { presence.activities.first?.work?.semantic?.provenance.purpose == .final }
        let before = try #require(presence.activities.first)
        let askedBefore = writer.briefs.count
        #expect(presence.activities.count == 1)
        #expect(before.work?.reportedResult == "The cache limit is 64 MiB.")

        presence.reconcileActivityReplay(events, conversation: conversation, session: "rt")
        _ = presence.activityAtSnapshot(conversation: conversation, authority: 1, generation: 3,
                                        running: false, epoch: "epoch-1", sequence: 4)
        await settle()
        let after = try #require(presence.activities.first)
        #expect(presence.activities.count == 1)
        #expect(after.id == before.id)
        #expect(after.work?.calls.count == 1)
        #expect(after.work?.semantic == before.work?.semantic)
        #expect(writer.briefs.count == askedBefore)
        // Another execution's replay cannot land here.
        presence.reconcileActivityReplay([canonical("tool.start", generation: 9, seq: 9,
                                                    payload: ["tool_call_id": "x9", "name": "read_file", "args": ["path": "Other.swift"]])],
                                         conversation: conversation, session: "rt")
        #expect(presence.activity(before.id)?.work?.calls.map(\.id) == ["s1"])
    }

    // MARK: - 9. Historical records decode without losing identity, status or detail

    static let historicalRecord = """
    {"id":"6F1C2A6E-0000-4000-8000-000000000001","kind":"task","title":"Fix background task grouping",
     "summary":"Read FilterPipeline.swift · 1 failed","date":787000000,"paragraph":"","complete":true,
     "conversation":"srv|default|s1",
     "steps":[{"id":"6F1C2A6E-0000-4000-8000-0000000000A1","toolID":"r1","title":"Read FilterPipeline.swift","detail":"Succeeded","state":"done"},
              {"id":"6F1C2A6E-0000-4000-8000-0000000000A2","toolID":"t1","title":"Checking test results","detail":"Failed","state":"failed"},
              {"id":"6F1C2A6E-0000-4000-8000-0000000000A3","title":"I'll read its contract first","detail":"","state":"done","isNote":true}],
     "work":{"submission":"sub1","intent":"Fix background task grouping","taskTitle":"Fix background task grouping",
             "execution":{"authority":3,"generation":7,"admission":"adm-7"},"phase":"complete",
             "calls":[{"row":"6F1C2A6E-0000-4000-8000-0000000000A1","id":"r1","title":"Reading FilterPipeline.swift","operationKind":"reading",
                       "specific":true,"evidence":["filterpipeline","swift"],"started":true,"startSequence":3,
                       "result":{"verdict":"succeeded"},"completionSequence":4,"wireVerdict":true},
                      {"row":"6F1C2A6E-0000-4000-8000-0000000000A2","id":"t1","title":"Checking test results","operationKind":"command",
                       "specific":true,"evidence":["test","results"],"started":true,"startSequence":5,
                       "result":{"verdict":"failed","exitCode":1},"completionSequence":6}],
             "children":{},"processes":{}}}
    """

    @Test func historicalRecordsDecodeWithoutLosingIdentityStatusOrDetail() throws {
        let decoded = try JSONDecoder().decode(ProfileActivity.self, from: Data(Self.historicalRecord.utf8))
        #expect(decoded.id == UUID(uuidString: "6F1C2A6E-0000-4000-8000-000000000001"))
        #expect(decoded.date == Date(timeIntervalSinceReferenceDate: 787000000))
        #expect(decoded.steps.map(\.state) == [.done, .failed, .done])
        #expect(decoded.steps.map(\.toolID) == ["r1", "t1", nil])
        let work = try #require(decoded.work)
        #expect(work.execution == ActivityWork.Execution(authority: 3, generation: 7, admission: "adm-7"))
        #expect(work.phase == .complete)
        #expect(work.calls.map(\.result?.verdict) == [.succeeded, .failed])
        #expect(work.calls[1].result?.exitCode == 1)
        #expect(work.objective == nil && work.reportedResult == nil && work.semantic == nil)
        #expect(work.titleSource == "Fix background task grouping")

        // The record still presents, deterministically, from its ledger.
        let shown = decoded.presentation
        #expect(shown.generation == .deterministic)
        #expect(shown.subtitle == "1 step failed")
        #expect(shown.phases.flatMap(\.stepIDs) == work.calls.map(\.row))
        #expect(shown.summary.contains("failed"))

        // Relaunch settling and a round trip keep identity and outcomes.
        let settled = try #require(PresenceStore.settledAfterRelaunch([decoded]).first)
        #expect(settled.id == decoded.id && settled.date == decoded.date)
        #expect(settled.steps.filter { $0.isNote != true }.map(\.state) == [.done, .failed])
        #expect(settled.steps.contains { $0.isNote == true })
        var upgraded = settled
        upgraded.work?.semantic = SemanticActivity(provenance: .init(revision: "r", purpose: .final, execution: work.execution,
                                                                      generatedAt: Date(timeIntervalSinceReferenceDate: 0), usedIntentCues: false))
        upgraded.work?.semantic?.summary = "Summary"
        let roundTrip = try JSONDecoder().decode(ProfileActivity.self, from: JSONEncoder().encode(upgraded))
        #expect(roundTrip == upgraded)

        // A semantic record from a newer version, or missing optional
        // fields, still decodes instead of dropping the history.
        let future = """
        {"version":9,"provenance":{"revision":"abc","purpose":"live","generatedAt":0,"usedIntentCues":true},"futureField":1}
        """
        let semantic = try JSONDecoder().decode(SemanticActivity.self, from: Data(future.utf8))
        #expect(semantic.version == 9 && semantic.highlights.isEmpty && semantic.summary == nil)
    }

    // MARK: - 10. Intention, agent-reported claims and confirmed outcomes stay distinct

    @Test func summariesDistinguishIntentionClaimsAndConfirmedOutcomes() async throws {
        let h = ChatHarness()
        let writer = FakeSemanticWriter()
        writer.respond = { brief in
            guard brief.purpose == .final else { return nil }
            return SemanticDraft(subtitle: "Fixed the filter and all tests passed",
                                 summary: "Fixed the notification filter and all tests passed.",
                                 highlights: [.init(text: "The notification filter is fixed", basis: "confirmed"),
                                              .init(text: "The agent reported the filter is fixed", basis: "reported")])
        }
        ActivityNarrationRuntime.installIfNeeded(for: h.presence, writer: writer, refinementInterval: .zero)
        defer { ActivityNarrationRuntime.remove(for: h.presence) }
        h.chat.handleEvent(["type": "message.start"])
        h.chat.handleEvent(["type": "tool.start", "payload": ["name": "read_file", "tool_id": "r1", "args": ["path": "FilterPipeline.swift"]]])
        h.chat.handleEvent(["type": "tool.complete", "payload": ["name": "read_file", "tool_id": "r1", "result": ["content": "..."]]])
        h.chat.handleEvent(["type": "message.complete",
                            "payload": ["status": "complete", "text": "I fixed the filter. All tests pass now."]])
        await waitUntil { writer.briefs.contains { $0.purpose == .final } }
        await settle()
        let final = try #require(writer.briefs.last { $0.purpose == .final })
        #expect(final.reportedResult == "I fixed the filter. All tests pass now.")
        #expect(final.prompt.contains("FINAL REPLY (assistant's claim, not proof)"))
        let entry = try #require(h.presence.activities.first)
        let shown = entry.presentation
        // Only a read was confirmed: the unattributed success claims are
        // rejected; the attributed one survives as reported.
        #expect(!shown.summary.contains("all tests passed"))
        #expect(shown.summary.contains("not confirmed"))
        #expect(!shown.highlights.contains { $0.basis == .confirmed && $0.text.contains("fixed") })
        #expect(shown.highlights.contains { $0.basis == .reported })

        // The validator accepts the same claim when it is attributed.
        #expect(SemanticValidator.prose("The agent reported that the filter is fixed after reading the filter pipeline.",
                                        brief: final, limit: 480) != nil)
        #expect(SemanticValidator.prose("Fixed the notification filter.", brief: final, limit: 480) == nil)
        // An intention is never an outcome.
        #expect(SemanticValidator.highlight(text: "Fixed the filter", basis: "intended", brief: final) == nil)
    }

    // MARK: - 11. Failed or unconfirmed actions stay visible and truthful

    @Test func failedOrUnconfirmedActionsStayVisibleAndTruthful() async throws {
        let draft = op("write_file", ["path": "/Users/someone/Drafts/note-to-sam.md", "content": "Hi"])
        let send = op("mcp__gmail__send_email", ["to": "sam@example.com"])
        var work = ActivityWork(submission: "s11", intent: "Email Sam the meeting notes")
        work.plan = [.init(content: "Draft the email", status: "completed"), .init(content: "Send it", status: "completed")]
        work.calls = [call("w1", draft, .succeeded, sequence: 1), call("m1", send, .failed, sequence: 3)]
        work.phase = .complete
        let item = entry(work)
        let shown = item.presentation
        #expect(shown.category == .email)
        #expect(shown.subtitle == "1 step failed")
        #expect(shown.summary.contains("failed"))
        #expect(shown.highlights.contains { $0.basis == .failed })
        #expect(shown.deliverables.map(\.name) == ["note-to-sam.md"])
        #expect(item.steps.map(\.state) == [.done, .failed])

        let brief = SemanticBrief.make(record: item.id, work: work, context: SemanticContext(), wantsTitle: false, currentTitle: item.title)
        #expect(SemanticValidator.prose("Drafted the note and sent the email to Sam.", brief: brief, limit: 480) == nil)
        #expect(SemanticValidator.prose("Email sent", brief: brief, limit: 110) == nil)
        #expect(SemanticValidator.prose("Drafted the note to Sam, but sending the email failed.", brief: brief, limit: 480) != nil)

        // Through the production engine: false success copy never lands.
        let writer = FakeSemanticWriter()
        writer.respond = { _ in SemanticDraft(subtitle: "Email sent to Sam", summary: "Prepared and sent the meeting notes email.") }
        let presence = store(writer)
        defer { ActivityNarrationRuntime.remove(for: presence) }
        let id = presence.newActivityWork(conversation: "srv|default|mail", prompt: "Email Sam the meeting notes", submission: "s11", legacy: false)
        presence.updateWork(id) { record in
            record.reduce(.start)
            record.calls = work.calls
            record.reduce(.ending(.complete, userRow: nil))
        }
        await waitUntil { writer.briefs.contains { $0.purpose == .final } }
        await settle()
        let landed = try #require(presence.activity(id)?.presentation)
        #expect(landed.subtitle == "1 step failed")
        #expect(!landed.summary.contains("sent the meeting notes"))
        #expect(landed.summary.contains("failed"))

        // An unconfirmed run says so.
        var unknown = ActivityWork(submission: "u", intent: "Restart the media server")
        unknown.calls = [call("c1", op("terminal", ["command": "systemctl restart jellyfin"]), nil, sequence: 1)]
        unknown.phase = .unknown
        let unsure = entry(unknown).presentation
        #expect(unsure.summary.contains("couldn't confirm"))
        let unsureBrief = SemanticBrief.make(record: UUID(), work: unknown, context: SemanticContext(), wantsTitle: false, currentTitle: nil)
        #expect(SemanticValidator.prose("Restarted the media server.", brief: unsureBrief, limit: 480) == nil)
    }

    // MARK: - 12. Related operations form phases without losing records

    @Test func relatedOperationsFormPhasesWithoutLosingRecords() throws {
        var work = ActivityWork(submission: "s12", intent: "Fix the sidebar offset bug")
        work.calls = [
            call("r1", op("read_file", ["path": "Sidebar.swift"]), sequence: 1),
            call("q1", op("search_files", ["pattern": "offset"]), sequence: 3),
            call("r2", op("read_file", ["path": "SidebarDepth.swift"]), sequence: 5),
            call("e1", op("patch", ["path": "Sidebar.swift"]), sequence: 7),
            call("e2", op("write_file", ["path": "SidebarDepth.swift"]), .failed, sequence: 9),
            call("t1", op("terminal", ["command": "swift test"]), sequence: 11),
        ]
        work.phase = .complete
        let item = entry(work)
        let phases = item.presentation.phases
        #expect(phases.map(\.kind) == [.investigation, .implementation, .validation])
        #expect(phases.map(\.stepIDs.count) == [3, 2, 1])
        #expect(phases.flatMap(\.toolIDs) == ["r1", "q1", "r2", "e1", "e2", "t1"])
        #expect(phases.flatMap(\.stepIDs) == item.steps.map(\.id))
        #expect(phases.map(\.state) == [.done, .failed, .done])
        // The underlying operation records and their statuses are untouched.
        #expect(item.steps.count == 6)
        #expect(item.steps.map(\.state) == [.done, .done, .done, .done, .failed, .done])
        #expect(item.presentation.summary.hasPrefix("I "))
        #expect(item.presentation.summary.contains("failed"))
    }

    // MARK: - 13. No Foundation Models: usable deterministic presentation

    @Test func missingFoundationModelsProducesUsableDeterministicPresentation() async throws {
        for writer in [nil, FakeSemanticWriter()] as [FakeSemanticWriter?] {
            let presence = store(writer)
            defer { ActivityNarrationRuntime.remove(for: presence) }
            let id = presence.newActivityWork(conversation: "srv|default|nofm", prompt: "Check the backup status of the NAS",
                                              submission: "s13", legacy: false)
            let command = op("terminal", ["command": "uptime"])
            presence.updateWork(id) { work in
                work.reduce(.start)
                work.reduce(.callStarted("c1", command.label, operation: command))
                work.reduce(.callFinished("c1", command.label, .init(verdict: .succeeded, exitCode: 0), wire: true, operation: command))
                work.reduce(.ending(.complete, userRow: nil))
            }
            await settle()
            let shown = try #require(presence.activity(id)?.presentation)
            #expect(shown.title == "Check the backup status of the NAS")
            #expect(!shown.subtitle.isEmpty && shown.subtitle != shown.title)
            #expect(shown.summary == "I checked uptime.")
            #expect(!shown.summary.contains("Set out to"))
            #expect(shown.generation == .deterministic)
            #expect(shown.statusText == "Complete")
        }
        // The real writer declines cleanly where the model is unavailable.
        if !OnDeviceWorkNarrationWriter.isAvailable {
            let work = ActivityWork(submission: "x", intent: "Check the backup status")
            let brief = SemanticBrief.make(record: UUID(), work: work, context: SemanticContext(), wantsTitle: true, currentTitle: nil)
            #expect(await OnDeviceWorkNarrationWriter().writeActivity(brief) == nil)
        }
    }

    // MARK: - 14. Suppression markers never enter Activity copy

    @Test func suppressionMarkersNeverEnterActivityCopy() async throws {
        let h = ChatHarness()
        let writer = FakeSemanticWriter()
        writer.respond = { _ in SemanticDraft(subtitle: "NO_REPLY", summary: "[SILENT] Checked the feed.") }
        ActivityNarrationRuntime.installIfNeeded(for: h.presence, writer: writer, refinementInterval: .zero)
        defer { ActivityNarrationRuntime.remove(for: h.presence) }
        h.chat.handleEvent(["type": "message.start"])
        h.chat.handleEvent(["type": "tool.start", "payload": ["name": "web_search", "tool_id": "w1", "args": ["query": "feed updates"]]])
        h.chat.handleEvent(["type": "tool.complete", "payload": ["name": "web_search", "tool_id": "w1", "result": ["results": []]]])
        h.chat.handleEvent(["type": "message.complete", "payload": ["status": "complete", "text": "Nothing new.\n[SILENT]"]])
        await waitUntil { writer.briefs.contains { $0.purpose == .final } }
        await settle()
        let item = try #require(h.presence.activities.first)
        #expect(item.work?.reportedResult == nil)
        let shown = item.presentation
        for text in [shown.title, shown.subtitle, shown.summary] + shown.highlights.map(\.text) {
            #expect(!text.contains("SILENT") && !text.contains("NO_REPLY"))
        }
        // Prompts and replies are scrubbed before they become evidence.
        let objective = try #require(ActivityWork.objective("Please review the feed NO_REPLY sources\n[SILENT]\n[background process] exit 0\nAuthorization: Bearer abc"))
        #expect(objective == "Please review the feed sources")
        #expect(PresenceStore.reportedResult(["text": "NO_REPLY"]) == nil)
        #expect(!ActivityRedaction.isClean("Checked it [SILENT]"))
        // A link keeps only its host, so the token in its query is gone while
        // the rest of the sentence keeps its context.
        #expect(ActivityRedaction.text("See /Users/someone/Projects/app/Notes.md and https://example.com/x?token=1", limit: 200)
                == "See Notes.md and example.com")
        #expect(ActivityRedaction.text("See /Users/someone/Projects/app/Notes.md on example", limit: 200) == "See Notes.md on example")
    }

    // MARK: - Validator: numbers only the reply supplies are claims

    @Test func reportedNumbersNeverReadAsConfirmed() throws {
        var work = ActivityWork(submission: "n1", intent: "Review the failing build")
        work.calls = [call("t1", op("terminal", ["command": "swift test"]), .succeeded, exitCode: 0, sequence: 1)]
        work.reportedResult = "All 42 tests pass and 3 warnings remain."
        work.phase = .complete
        let item = entry(work)
        let brief = SemanticBrief.make(record: item.id, work: work, context: SemanticContext(), wantsTitle: false,
                                       currentTitle: item.title)
        // A confirmed highlight whose count only the reply has becomes the
        // agent's claim; one whose count nothing has is dropped.
        let downgraded = try #require(SemanticValidator.highlight(text: "42 tests passed in the build", basis: "confirmed", brief: brief))
        #expect(downgraded.basis == .reported)
        #expect(SemanticValidator.highlight(text: "17 tests passed in the build", basis: "confirmed", brief: brief) == nil)
        #expect(SemanticValidator.highlight(text: "The build tests passed", basis: "confirmed", brief: brief)?.basis == .confirmed)
        // Unattributed summary counts from the reply are rejected; the same
        // count attributed to the agent survives.
        #expect(SemanticValidator.prose("Ran the build tests and 42 tests passed.", brief: brief, limit: 480) == nil)
        #expect(SemanticValidator.prose("Ran the build tests. The agent reported that 42 tests pass.", brief: brief, limit: 480) != nil)
        // A record count is the record's own number.
        #expect(SemanticValidator.prose("Ran 1 build test command.", brief: brief, limit: 480) != nil)

        // Through validate: the downgraded point is shown as reported.
        let accepted = SemanticValidator.validate(SemanticDraft(highlights: [.init(text: "42 tests passed in the build", basis: "confirmed")]),
                                                  brief: brief)
        #expect(accepted.highlights.map(\.basis) == [.reported])
    }

    // MARK: - Validator: an omitted failure is repaired, not dropped

    @Test func omittedFailureIsRepairedNotDropped() async throws {
        let draft = op("write_file", ["path": "/Users/someone/Drafts/note-to-sam.md", "content": "Hi"])
        let send = op("mcp__gmail__send_email", ["to": "sam@example.com"])
        var work = ActivityWork(submission: "r1", intent: "Email Sam the meeting notes")
        work.calls = [call("w1", draft, .succeeded, sequence: 1), call("m1", send, .failed, sequence: 3)]
        work.phase = .complete
        let item = entry(work)
        let brief = SemanticBrief.make(record: item.id, work: work, context: SemanticContext(), wantsTitle: false,
                                       currentTitle: item.title)
        let clause = try #require(SemanticValidator.truthClause(brief))
        #expect(clause.contains("failed"))

        let accepted = SemanticValidator.validate(SemanticDraft(subtitle: "Drafted the meeting notes email to Sam",
                                                               summary: "Wrote the meeting notes for Sam as a draft email."),
                                                  brief: brief)
        let subtitle = try #require(accepted.subtitle)
        #expect(subtitle.hasPrefix("Drafted the meeting notes email to Sam, but "))
        #expect(subtitle.hasSuffix(clause))
        let summary = try #require(accepted.summary)
        #expect(summary.hasPrefix("Wrote the meeting notes for Sam as a draft email. "))
        #expect(summary.contains("failed"))
        // A contradicted success claim is still never repaired into copy.
        let contradicted = SemanticValidator.validate(SemanticDraft(subtitle: "Email sent to Sam"), brief: brief)
        #expect(contradicted.subtitle == nil)

        // An unconfirmed step is named too.
        var unsure = ActivityWork(submission: "r2", intent: "Restart the media server")
        unsure.calls = [call("c1", op("read_file", ["path": "server.conf"]), .succeeded, sequence: 1),
                        call("c2", op("terminal", ["command": "systemctl restart jellyfin"]), nil, sequence: 3)]
        unsure.phase = .complete
        let unsureBrief = SemanticBrief.make(record: UUID(), work: unsure, context: SemanticContext(), wantsTitle: false, currentTitle: nil)
        let repaired = try #require(SemanticValidator.validate(SemanticDraft(subtitle: "Reviewed the media server configuration"),
                                                               brief: unsureBrief).subtitle)
        #expect(repaired.contains("unconfirmed"))

        // Through the production engine: repaired copy lands on the record.
        let writer = FakeSemanticWriter()
        writer.respond = { brief in
            brief.purpose == .final ? SemanticDraft(subtitle: "Drafted the meeting notes email to Sam",
                                                    summary: "Wrote the meeting notes for Sam as a draft email.") : nil
        }
        let presence = store(writer)
        defer { ActivityNarrationRuntime.remove(for: presence) }
        let id = presence.newActivityWork(conversation: "srv|default|repair", prompt: "Email Sam the meeting notes", submission: "r1", legacy: false)
        presence.updateWork(id) { record in
            record.reduce(.start)
            record.calls = work.calls
            record.reduce(.ending(.complete, userRow: nil))
        }
        await waitUntil { writer.briefs.contains { $0.purpose == .final } }
        await settle()
        let landed = try #require(presence.activity(id)?.presentation)
        #expect(landed.generation == .generated)
        #expect(landed.subtitle.hasPrefix("Drafted the meeting notes email to Sam, but "))
        #expect(landed.subtitle.contains("failed"))
    }

    // MARK: - Presentation: one MAIN timeline, every step with its exact status

    @Test func detailTimelineListsEveryStepInMainWithExactStatus() throws {
        var work = ActivityWork(submission: "p1", intent: "Fix the sidebar offset bug")
        work.calls = [
            call("r1", op("read_file", ["path": "Sidebar.swift"]), sequence: 1),
            call("q1", op("search_files", ["pattern": "offset"]), sequence: 3),
            call("e1", op("patch", ["path": "Sidebar.swift"]), sequence: 5),
            call("e2", op("write_file", ["path": "SidebarDepth.swift"]), .failed, sequence: 7),
            call("t1", op("terminal", ["command": "swift test"]), nil, sequence: 9),
        ]
        work.phase = .complete
        let item = entry(work)
        // Files are steps like any other, in recorded order; the failed
        // write is a failed step and the unconfirmed run stays unconfirmed.
        #expect(item.steps.map(\.toolID) == ["r1", "q1", "e1", "e2", "t1"])
        #expect(item.steps.map(\.state) == [.done, .done, .done, .failed, .pending])
        #expect(item.steps[3].title.contains("SidebarDepth.swift"))
        // The summary paragraph is first person and names the failure.
        let shown = item.presentation
        #expect(shown.summary.hasPrefix("I "))
        #expect(shown.summary.contains("failed"))
        #expect(!shown.summary.contains("Set out to"))
        // The subtitle line is not repeated when it says the same as the paragraph.
        #expect(ActivityDetail.subtitleLine(shown: shown, account: shown.subtitle) == nil)
    }

    // MARK: - Artwork follows the semantic category; success needs a receipt

    @Test func artworkFollowsCategoryAndNeedsConfirmedSuccess() throws {
        var research = ActivityWork(submission: "a1", intent: "Read the release notes")
        research.calls = [call("r1", op("read_file", ["path": "NOTES.md"]), sequence: 1)]
        research.phase = .complete
        let localItem = entry(research)
        #expect(localItem.presentation.category == .research)
        // Local investigation keeps the general artwork; looking things up
        // shows the research artwork.
        #expect(ActivityArtwork.settledKind(for: localItem) == .task)
        research.calls.append(call("w1", op("web_search", ["query": "release notes"]), sequence: 3))
        let researchItem = entry(research)
        #expect(researchItem.presentation.category == .research)
        #expect(ActivityArtwork.settledKind(for: researchItem) == .web)

        var mail = ActivityWork(submission: "a2", intent: "Email Sam")
        mail.calls = [call("m1", op("mcp__gmail__send_email", ["to": "sam@example.com"]), .failed, sequence: 1)]
        mail.phase = .complete
        let failedMail = entry(mail)
        #expect(failedMail.presentation.category == .email)
        #expect(ActivityArtwork.settledKind(for: failedMail) == .task)
        mail.calls[0].result = .init(verdict: .succeeded)
        #expect(ActivityArtwork.settledKind(for: entry(mail)) == .mail)
        for category in [ActivityCategory.development, .email, .scheduling, .messaging, .sourceControl, .delegation, .background, .general] {
            #expect(ActivityArtwork.neutralKind(for: category) == .task)
        }
    }
}
